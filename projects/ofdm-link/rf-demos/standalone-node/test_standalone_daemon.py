#!/usr/bin/env python3
"""Deterministic host unittest suite for pluto_ofdm_rx_daemon.c and pluto_ofdm_tx_daemon.c.

Compiles both daemons into a temporary directory and exercises --mmio-file
mock CSR/mailbox behavior, TX->RX roundtrips, 72 Mbps (0x5) telemetry,
--udp-listen -> TX BRAM, and OFTA SHA-256 file transfer + path-traversal
rejection without touching hardware or repo binaries.
"""

import collections
import hashlib
import json
import mmap
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
RX_SRC = HERE / "pluto_ofdm_rx_daemon.c"
TX_SRC = HERE / "pluto_ofdm_tx_daemon.c"

MAGIC_DFE1 = 0x44464531
VER_V4_1 = 0x00040102
VER_V4_2 = 0x00040202
VER_V5_0 = 0x00050002
VER_V5_1 = 0x00050103

REG_MAGIC_ID = 0x00
REG_VERSION = 0x04
REG_OFDM_LSIG_CNT = 0x74
REG_OFDM_FCS_OK_CNT = 0x78
REG_OFDM_FCS_BAD_CNT = 0x7C
REG_OFDM_LAST_SIG = 0x80
REG_OFDM_PKT_FIFO_STATUS = 0x84
REG_OFDM_SFO_STATUS = 0x88
REG_OFDM_TX_CTRL = 0x90
REG_OFDM_TX_LEN = 0x94
REG_OFDM_TX_STATUS = 0x98
REG_OFDM_MIMO_CTRL = 0xA0
REG_OFDM_RX1_PWR = 0xA4
REG_OFDM_MIMO_SNR = 0xA8
REG_PKT_MAILBOX_BASE = 0x800

OFTA_HDR_STRUCT = struct.Struct("!4sBBHIIIHH")
OFTA_MAGIC = b"OFTA"
OFTA_PKT_DATA = 1
OFTA_PKT_META = 2
OFTA_PKT_BEACON = 3
OFTA_MAX_CHUNK = 1172
OFTA_FIXED_PAYLOAD_LEN = 24 + OFTA_MAX_CHUNK


def append_ieee_fcs(payload: bytes) -> bytes:
    crc = zlib.crc32(payload) & 0xFFFFFFFF
    return payload + crc.to_bytes(4, "little")


def verify_ieee_fcs(psdu: bytes) -> bool:
    if len(psdu) < 4:
        return False
    expected = zlib.crc32(psdu[:-4]) & 0xFFFFFFFF
    actual = int.from_bytes(psdu[-4:], "little")
    return expected == actual


def make_ofta_meta_psdu(
    session_id: int, total_bytes: int, total_chunks: int, sha256_digest: bytes, raw_name: bytes
) -> bytes:
    body = sha256_digest + raw_name
    hdr = OFTA_HDR_STRUCT.pack(
        OFTA_MAGIC, OFTA_PKT_META, 0, session_id & 0xFFFF, total_bytes, total_chunks, 0, len(body), 0
    )
    payload = (hdr + body).ljust(OFTA_FIXED_PAYLOAD_LEN, b"\x00")
    return append_ieee_fcs(payload)


def make_ofta_data_psdu(
    session_id: int, total_bytes: int, total_chunks: int, chunk_idx: int, chunk_data: bytes
) -> bytes:
    hdr = OFTA_HDR_STRUCT.pack(
        OFTA_MAGIC,
        OFTA_PKT_DATA,
        0,
        session_id & 0xFFFF,
        total_bytes,
        total_chunks,
        chunk_idx,
        len(chunk_data),
        0,
    )
    payload = (hdr + chunk_data).ljust(OFTA_FIXED_PAYLOAD_LEN, b"\x00")
    return append_ieee_fcs(payload)


def pack_fifo_status(
    psdu_len: int,
    avail_cnt: int,
    rate_code: int = 0x9,
    fcs_ok: bool = True,
    he_flag: bool = False,
    overflow: bool = False,
) -> int:
    """Encode 0x84 OFDM_PKT_FIFO_STATUS matching ofdm_rx_decoder.v:275-276."""
    val = psdu_len & 0xFFF
    val |= (avail_cnt & 0x7) << 20
    if overflow:
        val |= 1 << 23
    val |= (rate_code & 0xF) << 24
    if he_flag:
        val |= 1 << 30
    if fcs_ok:
        val |= 1 << 31
    return val


def pack_sfo_status(total_slips: int, last_net_slips: int, last_omega_q26: int) -> int:
    """Encode 0x88 OFDM_SFO_STATUS matching ofdm_rx_decoder.v:116."""
    return (
        ((total_slips & 0xFF) << 24)
        | ((last_net_slips & 0xFF) << 16)
        | (last_omega_q26 & 0xFFFF)
    )


class MockHardwareRing:
    """Emulates the 4-slot 0x84/0x800 hardware RX mailbox over a 4 KiB MMIO file."""

    def __init__(self, mmio_path: Path, version: int, slots: list[dict], sfo_status: int = 0):
        self.mmio_path = mmio_path
        self.slots = collections.deque(slots)
        self.pops_observed = 0
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = None

        init_buf = bytearray(4096)
        struct.pack_into("<I", init_buf, REG_MAGIC_ID, MAGIC_DFE1)
        struct.pack_into("<I", init_buf, REG_VERSION, version)
        struct.pack_into("<I", init_buf, REG_OFDM_SFO_STATUS, sfo_status)
        ok_cnt = sum(1 for s in slots if s.get("fcs_ok", True))
        bad_cnt = sum(1 for s in slots if not s.get("fcs_ok", True))
        struct.pack_into("<I", init_buf, REG_OFDM_LSIG_CNT, len(slots))
        struct.pack_into("<I", init_buf, REG_OFDM_FCS_OK_CNT, ok_cnt)
        struct.pack_into("<I", init_buf, REG_OFDM_FCS_BAD_CNT, bad_cnt)
        mmio_path.write_bytes(init_buf)

        self._fd = os.open(mmio_path, os.O_RDWR)
        self._mm = mmap.mmap(self._fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
        with self._lock:
            self._load_head_locked()

    def _write_u32(self, offset: int, value: int) -> None:
        self._mm[offset : offset + 4] = struct.pack("<I", value & 0xFFFFFFFF)

    def _read_u32(self, offset: int) -> int:
        return struct.unpack("<I", self._mm[offset : offset + 4])[0]

    def push_slot(self, slot: dict) -> None:
        with self._lock:
            was_empty = len(self.slots) == 0
            self.slots.append(slot)
            lsig = self._read_u32(REG_OFDM_LSIG_CNT) + 1
            self._write_u32(REG_OFDM_LSIG_CNT, lsig)
            if slot.get("fcs_ok", True):
                okc = self._read_u32(REG_OFDM_FCS_OK_CNT) + 1
                self._write_u32(REG_OFDM_FCS_OK_CNT, okc)
            else:
                badc = self._read_u32(REG_OFDM_FCS_BAD_CNT) + 1
                self._write_u32(REG_OFDM_FCS_BAD_CNT, badc)
            if was_empty:
                self._load_head_locked()

    def _load_head_locked(self) -> None:
        if not self.slots:
            self._write_u32(REG_OFDM_PKT_FIFO_STATUS, 0)
            return
        head = self.slots[0]
        psdu = head["psdu"]
        psdu_len = head.get("psdu_len", len(psdu))
        padded = psdu + bytes((-len(psdu)) % 4)
        self._mm[REG_PKT_MAILBOX_BASE : REG_PKT_MAILBOX_BASE + len(padded)] = padded
        status = pack_fifo_status(
            psdu_len=psdu_len,
            avail_cnt=min(4, len(self.slots)),
            rate_code=head.get("rate_code", 0x9),
            fcs_ok=head.get("fcs_ok", True),
            he_flag=head.get("he_flag", False),
            overflow=head.get("overflow", False),
        )
        self._write_u32(REG_OFDM_LAST_SIG, status)
        self._write_u32(REG_OFDM_PKT_FIFO_STATUS, status)

    def _run(self) -> None:
        while not self._stop.is_set():
            with self._lock:
                val = self._read_u32(REG_OFDM_PKT_FIFO_STATUS)
                if val == 0x00000001:
                    self.pops_observed += 1
                    if self.slots:
                        self.slots.popleft()
                    self._load_head_locked()
            self._stop.wait(0.0002)

    def __enter__(self):
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        self._mm.close()
        os.close(self._fd)


class MockTxHardware:
    """Emulates 0x90/0x94/0x98/0x800 HW TX mailbox and optional bridge to MockHardwareRing."""

    def __init__(self, mmio_path: Path, version: int = VER_V5_0, rx_ring: MockHardwareRing | None = None):
        self.mmio_path = mmio_path
        self.rx_ring = rx_ring
        self.captured: list[dict] = []
        self._stop = threading.Event()
        self._thread = None

        init_buf = bytearray(4096)
        struct.pack_into("<I", init_buf, REG_MAGIC_ID, MAGIC_DFE1)
        struct.pack_into("<I", init_buf, REG_VERSION, version)
        struct.pack_into("<I", init_buf, REG_OFDM_TX_CTRL, 0x04005D24)
        struct.pack_into("<I", init_buf, REG_OFDM_TX_LEN, 0x02000040)
        struct.pack_into("<I", init_buf, REG_OFDM_TX_STATUS, 0x00000000)
        mmio_path.write_bytes(init_buf)

        self._fd = os.open(mmio_path, os.O_RDWR)
        self._mm = mmap.mmap(self._fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)

    def _write_u32(self, offset: int, value: int) -> None:
        self._mm[offset : offset + 4] = struct.pack("<I", value & 0xFFFFFFFF)

    def _read_u32(self, offset: int) -> int:
        return struct.unpack("<I", self._mm[offset : offset + 4])[0]

    def read_tx_ctrl(self) -> int:
        return self._read_u32(REG_OFDM_TX_CTRL)

    def _run(self) -> None:
        done_cnt = 0
        while not self._stop.is_set():
            ctrl = self._read_u32(REG_OFDM_TX_CTRL)
            if (ctrl & 0x2) != 0:
                tx_len_reg = self._read_u32(REG_OFDM_TX_LEN)
                psdu_len = tx_len_reg & 0xFFF
                gap_smp = (tx_len_reg >> 16) & 0xFFF
                rate_code = (ctrl >> 2) & 0xF
                scram_seed = (ctrl >> 8) & 0x7F
                gain_q10 = (ctrl >> 16) & 0xFFF
                tx_phy_en = ctrl & 0x1

                # Mark tx_busy=1 while consuming BRAM
                self._write_u32(REG_OFDM_TX_STATUS, (done_cnt << 16) | 0x1)
                nwords = (psdu_len + 3) // 4
                raw_bytes = bytes(self._mm[REG_PKT_MAILBOX_BASE : REG_PKT_MAILBOX_BASE + nwords * 4])
                psdu = raw_bytes[:psdu_len]

                pkt_info = {
                    "psdu": psdu,
                    "psdu_len": psdu_len,
                    "gap_smp": gap_smp,
                    "rate_code": rate_code,
                    "scram_seed": scram_seed,
                    "gain_q10": gain_q10,
                    "tx_phy_en": tx_phy_en,
                    "fcs_ok": verify_ieee_fcs(psdu),
                }
                self.captured.append(pkt_info)

                if self.rx_ring is not None:
                    self.rx_ring.push_slot(
                        {
                            "psdu": psdu,
                            "rate_code": rate_code,
                            "fcs_ok": pkt_info["fcs_ok"],
                        }
                    )

                done_cnt = (done_cnt + 1) & 0xFFFF
                # Clear W1P tx_start bit and tx_busy
                self._write_u32(REG_OFDM_TX_CTRL, ctrl & ~0x2)
                self._write_u32(REG_OFDM_TX_STATUS, (done_cnt << 16))
            self._stop.wait(0.0002)

    def __enter__(self):
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        self._mm.close()
        os.close(self._fd)


class StandaloneDaemonTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmpdir_obj = tempfile.TemporaryDirectory(prefix="pspl_node_test_")
        cls.tmpdir = Path(cls._tmpdir_obj.name)
        cls.rx_bin = cls.tmpdir / "pluto_ofdm_rx_daemon"
        cls.tx_bin = cls.tmpdir / "pluto_ofdm_tx_daemon"
        cc = os.environ.get("CC", "gcc")
        for bin_path, src_path in ((cls.rx_bin, RX_SRC), (cls.tx_bin, TX_SRC)):
            cmd = [
                cc,
                "-std=c99",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-o",
                str(bin_path),
                str(src_path),
                "-lm",
            ]
            proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
            if proc.returncode != 0:
                raise AssertionError(f"Compile failed for {src_path.name} ({proc.returncode}):\n{proc.stderr}")

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmpdir_obj.cleanup()

    def _make_work_dir(self, name: str) -> Path:
        d = self.tmpdir / name
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir(parents=True, exist_ok=True)
        return d

    def test_01_magic_and_version_validation(self) -> None:
        work = self._make_work_dir("t01")
        mmio = work / "mmio.bin"

        bad_magic = bytearray(4096)
        struct.pack_into("<II", bad_magic, REG_MAGIC_ID, 0xDEADBEEF, VER_V4_2)
        mmio.write_bytes(bad_magic)
        res = subprocess.run(
            [str(self.rx_bin), "--mmio-file", str(mmio), "--once"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("MAGIC_ID", res.stderr)

        bad_ver = bytearray(4096)
        struct.pack_into("<II", bad_ver, REG_MAGIC_ID, MAGIC_DFE1, 0x00030002)
        mmio.write_bytes(bad_ver)
        res = subprocess.run(
            [str(self.rx_bin), "--mmio-file", str(mmio), "--once"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("VERSION", res.stderr)

    def test_02_once_static_mmio_file_and_out_dir(self) -> None:
        work = self._make_work_dir("t02")
        mmio = work / "mmio.bin"
        out_dir = work / "out"
        payload = bytes((i * 17 + 3) & 0xFF for i in range(139))

        buf = bytearray(4096)
        struct.pack_into("<I", buf, REG_MAGIC_ID, MAGIC_DFE1)
        struct.pack_into("<I", buf, REG_VERSION, VER_V4_1)
        struct.pack_into(
            "<I",
            buf,
            REG_OFDM_PKT_FIFO_STATUS,
            pack_fifo_status(len(payload), avail_cnt=1, rate_code=0x9, fcs_ok=True, he_flag=True),
        )
        buf[REG_PKT_MAILBOX_BASE : REG_PKT_MAILBOX_BASE + len(payload)] = payload
        mmio.write_bytes(buf)

        res = subprocess.run(
            [
                str(self.rx_bin),
                "--mmio-file",
                str(mmio),
                "--out-dir",
                str(out_dir),
                "--once",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        status = json.loads(res.stdout)
        self.assertEqual(status["magic_id"], "0x44464531")
        self.assertEqual(status["version"], "0x00040102")
        self.assertEqual(status["polls"], 1)
        self.assertEqual(status["packets_ok"], 1)
        self.assertEqual(status["files_written"], 1)
        self.assertEqual(status["last_rate_mbps"], 24)
        self.assertTrue(status["last_he_flag"])
        self.assertIsNone(status["sfo"])
        self.assertEqual((out_dir / "pkt_000000.bin").read_bytes(), payload)

        after = mmio.read_bytes()
        pop_word = struct.unpack_from("<I", after, REG_OFDM_PKT_FIFO_STATUS)[0]
        self.assertEqual(pop_word, 0x00000001)

    def test_03_multi_packet_burst_pop_and_udp_reception(self) -> None:
        work = self._make_work_dir("t03")
        mmio = work / "mmio.bin"
        out_dir = work / "out"

        packets = [
            {"psdu": b"ABCD", "rate_code": 0xB, "fcs_ok": True},
            {"psdu": bytes((i * 31) & 0xFF for i in range(139)), "rate_code": 0x9, "fcs_ok": True},
            {"psdu": bytes((255 - (i % 251)) for i in range(513)), "rate_code": 0xD, "fcs_ok": True},
            {"psdu": bytes(((i * 7) ^ 0xA5) & 0xFF for i in range(2044)), "rate_code": 0xC, "fcs_ok": True},
        ]

        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("127.0.0.1", 0))
        sock.settimeout(2.0)
        port = sock.getsockname()[1]

        try:
            with MockHardwareRing(mmio, VER_V4_2, packets) as ring:
                res = subprocess.run(
                    [
                        str(self.rx_bin),
                        "--mmio-file",
                        str(mmio),
                        "--udp-dest",
                        f"127.0.0.1:{port}",
                        "--out-dir",
                        str(out_dir),
                        "--poll-us",
                        "1000",
                        "--max-polls",
                        "120",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=True,
                )
                self.assertEqual(ring.pops_observed, len(packets))

            received = []
            for _ in range(len(packets)):
                dgram, _ = sock.recvfrom(4096)
                received.append(dgram)
        finally:
            sock.close()

        self.assertEqual(received, [p["psdu"] for p in packets])
        for idx, p in enumerate(packets):
            self.assertEqual((out_dir / f"pkt_{idx:06d}.bin").read_bytes(), p["psdu"])

        status = json.loads(res.stdout)
        self.assertEqual(status["packets_ok"], 4)
        self.assertEqual(status["packets_dropped_fcs"], 0)
        self.assertEqual(status["udp_sent"], 4)
        self.assertEqual(status["files_written"], 4)
        self.assertEqual(status["bytes_forwarded"], sum(len(p["psdu"]) for p in packets))
        self.assertEqual(status["last_rate_mbps"], 54)
        self.assertEqual(status["last_psdu_len"], 2044)

    def test_04_fcs_bad_rejection_and_overflow_pop(self) -> None:
        work = self._make_work_dir("t04")
        mmio = work / "mmio.bin"
        out_dir = work / "out"

        good_psdu = bytes(((i * 13 + 9) & 0xFF) for i in range(257))
        slots = [
            {"psdu": b"BAD_PKT_0", "rate_code": 0xB, "fcs_ok": False, "overflow": True},
            {"psdu": good_psdu, "rate_code": 0xA, "fcs_ok": True, "overflow": False},
            {"psdu": b"BAD_PKT_2", "rate_code": 0xC, "fcs_ok": False, "overflow": False},
        ]

        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("127.0.0.1", 0))
        sock.settimeout(0.5)
        port = sock.getsockname()[1]

        try:
            with MockHardwareRing(mmio, VER_V4_2, slots) as ring:
                res = subprocess.run(
                    [
                        str(self.rx_bin),
                        "--mmio-file",
                        str(mmio),
                        "--udp-dest",
                        f"127.0.0.1:{port}",
                        "--out-dir",
                        str(out_dir),
                        "--poll-us",
                        "1000",
                        "--max-polls",
                        "80",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=True,
                )
                self.assertEqual(ring.pops_observed, 3)

            dgram, _ = sock.recvfrom(4096)
            self.assertEqual(dgram, good_psdu)
            with self.assertRaises(socket.timeout):
                sock.recvfrom(4096)
        finally:
            sock.close()

        status = json.loads(res.stdout)
        self.assertEqual(status["packets_ok"], 1)
        self.assertEqual(status["packets_dropped_fcs"], 2)
        self.assertEqual(status["udp_sent"], 1)
        self.assertEqual(status["files_written"], 1)
        self.assertTrue(status["overflow_seen"])
        self.assertEqual(status["overflow_events"], 1)
        self.assertEqual(status["last_rate_mbps"], 12)
        self.assertEqual(sorted(p.name for p in out_dir.iterdir()), ["pkt_000000.bin"])
        self.assertEqual((out_dir / "pkt_000000.bin").read_bytes(), good_psdu)

    def test_05_v42_sfo_status_telemetry_decoding(self) -> None:
        work = self._make_work_dir("t05")
        mmio = work / "mmio.bin"

        sfo_pos = pack_sfo_status(total_slips=5, last_net_slips=-3, last_omega_q26=4194)
        with MockHardwareRing(mmio, VER_V4_2, [], sfo_status=sfo_pos):
            res_pos = subprocess.run(
                [str(self.rx_bin), "--mmio-file", str(mmio), "--once"],
                capture_output=True,
                text=True,
                timeout=5,
                check=True,
            )
        st_pos = json.loads(res_pos.stdout)
        self.assertIsNotNone(st_pos["sfo"])
        self.assertEqual(st_pos["sfo"]["total_slips"], 5)
        self.assertEqual(st_pos["sfo"]["last_net_slips"], -3)
        self.assertEqual(st_pos["sfo"]["last_omega_q26"], 4194)
        self.assertAlmostEqual(st_pos["sfo"]["ppm_est"], 4194 / 83886080.0 * 1e6, places=4)

        sfo_neg = pack_sfo_status(total_slips=7, last_net_slips=4, last_omega_q26=-8389)
        with MockHardwareRing(mmio, VER_V4_2, [], sfo_status=sfo_neg):
            res_neg = subprocess.run(
                [str(self.rx_bin), "--mmio-file", str(mmio), "--once"],
                capture_output=True,
                text=True,
                timeout=5,
                check=True,
            )
        st_neg = json.loads(res_neg.stdout)
        self.assertEqual(st_neg["sfo"]["total_slips"], 7)
        self.assertEqual(st_neg["sfo"]["last_net_slips"], 4)
        self.assertEqual(st_neg["sfo"]["last_omega_q26"], -8389)
        self.assertAlmostEqual(st_neg["sfo"]["ppm_est"], -8389 / 83886080.0 * 1e6, places=4)

    def test_06_rx_72mbps_rate_code_0x5_telemetry(self) -> None:
        work = self._make_work_dir("t06")
        mmio = work / "mmio.bin"
        psdu = append_ieee_fcs(b"256QAM_72MBPS_PROBE_PAYLOAD")

        with MockHardwareRing(mmio, VER_V5_0, [{"psdu": psdu, "rate_code": 0x5, "fcs_ok": True}]):
            res = subprocess.run(
                [str(self.rx_bin), "--mmio-file", str(mmio), "--once"],
                capture_output=True,
                text=True,
                timeout=5,
                check=True,
            )
        st = json.loads(res.stdout)
        self.assertEqual(st["packets_ok"], 1)
        self.assertEqual(st["last_rate_code"], 5)
        self.assertEqual(st["last_rate_mbps"], 72)

    def test_07_tx_validation_rates_and_tx_phy_en_restore(self) -> None:
        work = self._make_work_dir("t07")
        mmio = work / "mmio.bin"

        bad_ver = bytearray(4096)
        struct.pack_into("<II", bad_ver, REG_MAGIC_ID, MAGIC_DFE1, VER_V4_2)
        mmio.write_bytes(bad_ver)
        res_bad = subprocess.run(
            [str(self.tx_bin), "--mmio-file", str(mmio)],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertNotEqual(res_bad.returncode, 0)
        self.assertIn("VERSION", res_bad.stderr)

        # Default restores tx_phy_en=0 cleanly on exit
        with MockTxHardware(mmio, VER_V5_0) as tx_hw:
            res_default = subprocess.run(
                [
                    str(self.tx_bin),
                    "--mmio-file",
                    str(mmio),
                    "--rate",
                    "72",
                    "--gain-q10",
                    "1536",
                    "--gap-smp",
                    "640",
                    "--bench-frames",
                    "2",
                ],
                capture_output=True,
                text=True,
                timeout=5,
                check=True,
            )
            ctrl_after = tx_hw.read_tx_ctrl()
            self.assertEqual(ctrl_after & 0x1, 0)
            self.assertEqual((ctrl_after >> 2) & 0xF, 0x5)
            self.assertEqual((ctrl_after >> 16) & 0xFFF, 1536)
            self.assertEqual(len(tx_hw.captured), 2)
            self.assertEqual(tx_hw.captured[0]["tx_phy_en"], 1)
            self.assertEqual(tx_hw.captured[0]["rate_code"], 0x5)
            self.assertEqual(tx_hw.captured[0]["gap_smp"], 640)

        st_default = json.loads(res_default.stdout)
        self.assertFalse(st_default["tx_phy_en_on_exit"])
        self.assertEqual(st_default["rate_mbps"], 72)
        self.assertEqual(st_default["rate_code"], 5)
        self.assertEqual(st_default["tx_pkt_done_cnt"], 2)

        # With --tx-phy-en, tx_phy_en=1 stays asserted on exit
        with MockTxHardware(mmio, VER_V5_0) as tx_hw:
            res_keep = subprocess.run(
                [
                    str(self.tx_bin),
                    "--mmio-file",
                    str(mmio),
                    "--rate",
                    "54",
                    "--tx-phy-en",
                    "--bench-frames",
                    "1",
                ],
                capture_output=True,
                text=True,
                timeout=5,
                check=True,
            )
            self.assertEqual(tx_hw.read_tx_ctrl() & 0x1, 1)

        st_keep = json.loads(res_keep.stdout)
        self.assertTrue(st_keep["tx_phy_en_on_exit"])

    def test_08_tx_to_rx_bench_frames_mmio_roundtrip(self) -> None:
        work = self._make_work_dir("t08")
        tx_mmio = work / "tx_mmio.bin"
        rx_mmio = work / "rx_mmio.bin"
        out_dir = work / "rx_out"

        udp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp_sock.bind(("127.0.0.1", 0))
        udp_sock.settimeout(2.0)
        udp_port = udp_sock.getsockname()[1]

        try:
            with MockHardwareRing(rx_mmio, VER_V5_0, []) as rx_ring:
                with MockTxHardware(tx_mmio, VER_V5_0, rx_ring=rx_ring) as tx_hw:
                    rx_proc = subprocess.Popen(
                        [
                            str(self.rx_bin),
                            "--mmio-file",
                            str(rx_mmio),
                            "--out-dir",
                            str(out_dir),
                            "--udp-dest",
                            f"127.0.0.1:{udp_port}",
                            "--poll-us",
                            "1000",
                            "--max-polls",
                            "250",
                        ],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        text=True,
                    )
                    tx_res = subprocess.run(
                        [
                            str(self.tx_bin),
                            "--mmio-file",
                            str(tx_mmio),
                            "--rate",
                            "72",
                            "--bench-frames",
                            "5",
                            "--bench-len",
                            "96",
                        ],
                        capture_output=True,
                        text=True,
                        timeout=10,
                        check=True,
                    )
                    rx_stdout, rx_stderr = rx_proc.communicate(timeout=10)
                    self.assertEqual(rx_proc.returncode, 0, rx_stderr)
                    self.assertEqual(len(tx_hw.captured), 5)
                    expected_psdus = [c["psdu"] for c in tx_hw.captured]

            rx_dgrams = []
            for _ in range(5):
                d, _ = udp_sock.recvfrom(4096)
                rx_dgrams.append(d)
        finally:
            udp_sock.close()

        tx_st = json.loads(tx_res.stdout)
        rx_st = json.loads(rx_stdout)
        self.assertEqual(tx_st["packets_tx"], 5)
        self.assertEqual(rx_st["packets_ok"], 5)
        self.assertEqual(rx_st["packets_dropped_fcs"], 0)
        self.assertEqual(rx_st["last_rate_code"], 5)
        self.assertEqual(rx_st["last_rate_mbps"], 72)
        self.assertEqual(rx_dgrams, expected_psdus)
        for idx, psdu in enumerate(expected_psdus):
            self.assertTrue(verify_ieee_fcs(psdu))
            self.assertTrue(psdu.startswith(f"BENCH:{idx:06d}:".encode("ascii")))
            self.assertEqual((out_dir / f"pkt_{idx:06d}.bin").read_bytes(), psdu)

    def test_09_tx_udp_listen_to_bram_and_fcs(self) -> None:
        work = self._make_work_dir("t09")
        tx_mmio = work / "tx_mmio.bin"

        # Reserve an ephemeral loopback UDP port
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.bind(("127.0.0.1", 0))
        listen_port = probe.getsockname()[1]
        probe.close()

        payloads = [
            b"X",
            bytes((i * 19 + 5) & 0xFF for i in range(139)),
            bytes((i * 7 + 11) & 0xFF for i in range(2040)),
        ]
        oversized = b"Z" * 2041

        with MockTxHardware(tx_mmio, VER_V5_0) as tx_hw:
            tx_proc = subprocess.Popen(
                [
                    str(self.tx_bin),
                    "--mmio-file",
                    str(tx_mmio),
                    "--udp-listen",
                    f"127.0.0.1:{listen_port}",
                    "--rate",
                    "36",
                    "--max-packets",
                    "4",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            time.sleep(0.05)

            sender = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                for p in payloads:
                    sender.sendto(p, ("127.0.0.1", listen_port))
                    time.sleep(0.01)
                sender.sendto(oversized, ("127.0.0.1", listen_port))
            finally:
                sender.close()

            tx_stdout, tx_stderr = tx_proc.communicate(timeout=10)
            self.assertEqual(tx_proc.returncode, 0, tx_stderr)

            self.assertEqual(len(tx_hw.captured), len(payloads))
            for idx, p in enumerate(payloads):
                cap = tx_hw.captured[idx]
                self.assertEqual(cap["rate_code"], 0xD)
                self.assertTrue(cap["fcs_ok"])
                self.assertEqual(cap["psdu"][:-4], p)
                self.assertEqual(cap["psdu"], append_ieee_fcs(p))

        tx_st = json.loads(tx_stdout)
        self.assertEqual(tx_st["mode"], "udp")
        self.assertEqual(tx_st["udp_rx_packets"], 4)
        self.assertEqual(tx_st["udp_rx_dropped"], 1)
        self.assertEqual(tx_st["packets_tx"], 3)
        self.assertFalse(tx_st["tx_phy_en_on_exit"])

    def test_10_ofta_send_file_to_rx_reassemble_sha256_roundtrip(self) -> None:
        work = self._make_work_dir("t10")
        tx_mmio = work / "tx_mmio.bin"
        rx_mmio = work / "rx_mmio.bin"
        reasm_dir = work / "reassembled"
        src_file = work / "payload_4096.bin"

        src_data = bytes(((i * 29 + (i >> 8) * 13) & 0xFF) for i in range(4096))
        src_file.write_bytes(src_data)
        expected_sha_hex = hashlib.sha256(src_data).hexdigest()

        with MockHardwareRing(rx_mmio, VER_V5_0, []) as rx_ring:
            with MockTxHardware(tx_mmio, VER_V5_0, rx_ring=rx_ring) as tx_hw:
                rx_proc = subprocess.Popen(
                    [
                        str(self.rx_bin),
                        "--mmio-file",
                        str(rx_mmio),
                        "--reassemble-dir",
                        str(reasm_dir),
                        "--poll-us",
                        "1000",
                        "--max-polls",
                        "400",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                tx_res = subprocess.run(
                    [
                        str(self.tx_bin),
                        "--mmio-file",
                        str(tx_mmio),
                        "--send-file",
                        str(src_file),
                        "--rate",
                        "72",
                        "--repeats",
                        "2",
                        "--eof-beacons",
                        "2",
                        "--session-id",
                        "1234",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=True,
                )
                rx_stdout, rx_stderr = rx_proc.communicate(timeout=15)
                self.assertEqual(rx_proc.returncode, 0, rx_stderr)

                # Verify wire compatibility with ofdm_file_transfer.py HDR_STRUCT
                self.assertEqual(len(tx_hw.captured), 2 * (2 + 4 + 2))
                for cap in tx_hw.captured:
                    self.assertTrue(cap["fcs_ok"])
                    payload = cap["psdu"][:-4]
                    magic, ptype, _, sess, tb, tc, idx, clen, _ = OFTA_HDR_STRUCT.unpack_from(payload, 0)
                    self.assertEqual(magic, OFTA_MAGIC)
                    self.assertEqual(sess, 1234)
                    self.assertEqual(tb, 4096)
                    self.assertEqual(tc, 4)
                    if ptype in (OFTA_PKT_META, OFTA_PKT_DATA):
                        self.assertEqual(len(payload), OFTA_FIXED_PAYLOAD_LEN)
                    else:
                        self.assertEqual(ptype, OFTA_PKT_BEACON)
                        self.assertEqual(clen, 0)

        tx_st = json.loads(tx_res.stdout)
        rx_st = json.loads(rx_stdout)

        self.assertEqual(tx_st["mode"], "file")
        self.assertEqual(tx_st["ofta_session_id"], 1234)
        self.assertEqual(tx_st["ofta_file_bytes"], 4096)
        self.assertEqual(tx_st["ofta_total_chunks"], 4)
        self.assertEqual(tx_st["ofta_sha256"], expected_sha_hex)
        self.assertEqual(tx_st["ofta_meta_tx"], 4)
        self.assertEqual(tx_st["ofta_data_tx"], 8)
        self.assertEqual(tx_st["ofta_beacons_tx"], 4)

        self.assertEqual(rx_st["files_reassembled"], 1)
        self.assertTrue(rx_st["sha256_ok"])
        self.assertEqual(rx_st["sha256_fail"], 0)
        self.assertEqual(rx_st["unsafe_filenames_rejected"], 0)
        self.assertEqual(rx_st["ofta_meta_rx"], 4)
        self.assertEqual(rx_st["ofta_data_rx"], 8)
        self.assertEqual(rx_st["ofta_dup_rx"], 4)
        self.assertEqual(rx_st["ofta_beacons_rx"], 4)

        out_file = reasm_dir / "payload_4096.bin"
        self.assertTrue(out_file.is_file())
        self.assertEqual(out_file.read_bytes(), src_data)

    def test_11_ofta_rx_path_traversal_and_bad_sha256_rejection(self) -> None:
        work = self._make_work_dir("t11")
        mmio_trav = work / "mmio_trav.bin"
        reasm_trav = work / "reasm_trav"
        reasm_trav.mkdir()

        payload = b"TRAVERSAL_TEST_DATA_" * 80
        digest = hashlib.sha256(payload).digest()
        total_chunks = (len(payload) + OFTA_MAX_CHUNK - 1) // OFTA_MAX_CHUNK

        bad_names = [
            b"../../etc/passwd",
            b"a/../evil.bin",
            b"a\\..\\evil.bin",
            b"foo\x00bar.bin",
            b"bad\nname.bin",
            b"x..y",
            b"..",
        ]
        slots = [
            {
                "psdu": make_ofta_meta_psdu(77, len(payload), total_chunks, digest, nm),
                "rate_code": 0x5,
                "fcs_ok": True,
            }
            for nm in bad_names
        ]
        for idx in range(total_chunks):
            chunk = payload[idx * OFTA_MAX_CHUNK : (idx + 1) * OFTA_MAX_CHUNK]
            slots.append(
                {
                    "psdu": make_ofta_data_psdu(77, len(payload), total_chunks, idx, chunk),
                    "rate_code": 0x5,
                    "fcs_ok": True,
                }
            )
        slots.append({"psdu": append_ieee_fcs(b"OFDM_FLUSH_BEACON"), "rate_code": 0xB, "fcs_ok": True})

        with MockHardwareRing(mmio_trav, VER_V5_0, slots):
            res_trav = subprocess.run(
                [
                    str(self.rx_bin),
                    "--mmio-file",
                    str(mmio_trav),
                    "--reassemble-dir",
                    str(reasm_trav),
                    "--poll-us",
                    "1000",
                    "--max-polls",
                    "120",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )

        st_trav = json.loads(res_trav.stdout)
        self.assertEqual(st_trav["unsafe_filenames_rejected"], len(bad_names))
        self.assertEqual(st_trav["files_reassembled"], 1)
        self.assertTrue(st_trav["sha256_ok"])
        self.assertEqual(st_trav["ofta_beacons_rx"], 1)
        self.assertEqual(sorted(p.name for p in reasm_trav.iterdir()), ["received.bin"])
        self.assertEqual((reasm_trav / "received.bin").read_bytes(), payload)
        self.assertFalse((work / "evil.bin").exists())

        # Corrupt SHA-256 digest must NOT write output file and must report sha256_ok=False
        mmio_bad = work / "mmio_bad.bin"
        reasm_bad = work / "reasm_bad"
        wrong_digest = bytes(b ^ 0xFF for b in digest)
        bad_slots = [
            {
                "psdu": make_ofta_meta_psdu(88, len(payload), total_chunks, wrong_digest, b"corrupt.bin"),
                "rate_code": 0x9,
                "fcs_ok": True,
            }
        ]
        for idx in range(total_chunks):
            chunk = payload[idx * OFTA_MAX_CHUNK : (idx + 1) * OFTA_MAX_CHUNK]
            bad_slots.append(
                {
                    "psdu": make_ofta_data_psdu(88, len(payload), total_chunks, idx, chunk),
                    "rate_code": 0x9,
                    "fcs_ok": True,
                }
            )

        with MockHardwareRing(mmio_bad, VER_V5_0, bad_slots):
            res_bad = subprocess.run(
                [
                    str(self.rx_bin),
                    "--mmio-file",
                    str(mmio_bad),
                    "--reassemble-dir",
                    str(reasm_bad),
                    "--poll-us",
                    "1000",
                    "--max-polls",
                    "80",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )

        st_bad = json.loads(res_bad.stdout)
        self.assertEqual(st_bad["files_reassembled"], 0)
        self.assertFalse(st_bad["sha256_ok"])
        self.assertEqual(st_bad["sha256_fail"], 1)
        self.assertFalse((reasm_bad / "corrupt.bin").exists())

    def test_dual_tx_requires_explicit_profile_and_standard_rate(self):
        mmio = self._make_work_dir("dual") / "mmio.bin"
        for version, args, success in (
            (0x00060004, [], False),
            (VER_V5_0, ["--alamouti"], False),
            (VER_V5_1, ["--alamouti"], False),
            (0x00060004, ["--alamouti", "--rate", "72"], False),
            (0x00060004, ["--alamouti", "--rate", "6"], True),
        ):
            buf = bytearray(4096)
            struct.pack_into("<II", buf, REG_MAGIC_ID, MAGIC_DFE1, version)
            mmio.write_bytes(buf)
            proc = subprocess.run([str(self.tx_bin), "--mmio-file", str(mmio), *args],
                                  capture_output=True, timeout=5)
            self.assertEqual(proc.returncode == 0, success, (version, args, proc.stderr))

    def test_12_tx_rejects_mimo_profile_0x03(self) -> None:
        work = self._make_work_dir("t12")
        mmio = work / "mmio_mimo.bin"
        buf = bytearray(4096)
        struct.pack_into("<II", buf, REG_MAGIC_ID, MAGIC_DFE1, VER_V5_1)
        mmio.write_bytes(buf)

        proc = subprocess.run(
            [str(self.tx_bin), "--mmio-file", str(mmio)],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("profile 0x02", proc.stderr)
        self.assertIn("0x00050103", proc.stderr)

    def test_13_rx_tcp_listen_framed_stream_and_mimo_telemetry(self) -> None:
        work = self._make_work_dir("t13")
        mmio = work / "mmio_rx_tcp.bin"
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()

        pkts = [append_ieee_fcs(f"LR_PKT_{i}_PAYLOAD".encode("ascii")) for i in range(4)]

        with MockHardwareRing(mmio, VER_V5_1, []) as ring:
            struct.pack_into("<I", ring._mm, REG_OFDM_MIMO_CTRL, 0x00000005)
            struct.pack_into("<I", ring._mm, REG_OFDM_RX1_PWR, 321)
            struct.pack_into("<I", ring._mm, REG_OFDM_MIMO_SNR, (386 << 16) | 540)

            proc = subprocess.Popen(
                [
                    str(self.rx_bin),
                    "--mmio-file",
                    str(mmio),
                    "--tcp-listen",
                    f"127.0.0.1:{port}",
                    "--poll-us",
                    "5000",
                    "--max-polls",
                    "160",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            rx_frames = []
            try:
                sock = None
                deadline = time.monotonic() + 3.0
                while time.monotonic() < deadline:
                    try:
                        sock = socket.create_connection(("127.0.0.1", port), timeout=0.5)
                        break
                    except OSError:
                        time.sleep(0.02)
                self.assertIsNotNone(sock, "Failed to connect to RX daemon --tcp-listen")
                # Let the daemon run one poll cycle so accept() finishes before slots arrive.
                time.sleep(0.03)
                for p in pkts:
                    ring.push_slot({"psdu": p, "rate_code": 0xA, "fcs_ok": True})
                with sock:
                    sock.settimeout(3.0)
                    buf = bytearray()
                    while len(rx_frames) < len(pkts):
                        chunk = sock.recv(4096)
                        if not chunk:
                            break
                        buf.extend(chunk)
                        while len(buf) >= 2:
                            flen = struct.unpack_from("!H", buf, 0)[0]
                            if len(buf) < 2 + flen:
                                break
                            rx_frames.append(bytes(buf[2 : 2 + flen]))
                            del buf[: 2 + flen]
                out, err = proc.communicate(timeout=5)
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=2)

        self.assertEqual(proc.returncode, 0, msg=err)
        self.assertEqual(rx_frames, pkts)
        st = json.loads(out)
        self.assertEqual(st["tcp_sent"], len(pkts))
        self.assertEqual(st["tcp_errors"], 0)
        self.assertIsNotNone(st["mimo"])
        self.assertEqual(st["mimo"]["mrc_gain_q8"], 386)
        self.assertEqual(st["mimo"]["ch1_h_pwr_avg"], 540)
        self.assertEqual(st["mimo"]["rx1_pwr_avg"], 321)
        self.assertAlmostEqual(st["mimo"]["mrc_gain_db"], 1.78, places=1)

    def test_14_tx_daemon_loop_olrv(self) -> None:
        work = self._make_work_dir("t14")
        mmio = work / "mmio_tx_olrv.bin"
        olrv_file = work / "loop.olrv"
        olrv_hdr = struct.Struct("!4sBBHIIHH")

        # Build 2 blocks x 2 packets (K=1, M=1) = 4 x 1148 B OLRV packets
        raw_pkts = bytearray()
        for bseq in (10, 11):
            body = bytes(((bseq * 17 + i) & 0xFF for i in range(1128)))
            bcrc = zlib.crc32(body) & 0xFFFFFFFF
            for idx, ptype in ((0, 1), (1, 2)):
                hdr = olrv_hdr.pack(b"OLRV", ptype, 1, 0x1234, bseq, bcrc, idx, 1)
                raw_pkts.extend(hdr + body)
        olrv_file.write_bytes(bytes(raw_pkts))

        with MockTxHardware(mmio, VER_V5_0) as hw:
            res = subprocess.run(
                [
                    str(self.tx_bin),
                    "--mmio-file",
                    str(mmio),
                    "--rate",
                    "6",
                    "--gap-smp",
                    "128",
                    "--loop-olrv",
                    str(olrv_file),
                    "--max-packets",
                    "10",
                    "--session-id",
                    "0x0920",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )

        st = json.loads(res.stdout)
        self.assertEqual(st["mode"], "olrv_loop")
        self.assertEqual(st["packets_tx"], 10)
        self.assertEqual(st["bytes_tx"], 10 * 1152)
        self.assertEqual(len(hw.captured), 10)

        expected_bseqs = [0, 0, 1, 1, 2, 2, 3, 3, 4, 4]
        observed_bseqs = []
        for idx, cap in enumerate(hw.captured):
            self.assertEqual(cap["psdu_len"], 1152)
            self.assertEqual(cap["rate_code"], 0xB)
            self.assertTrue(cap["fcs_ok"])
            magic, _ptype, m_par, sess, bseq, _bcrc, cidx, k_cnt = olrv_hdr.unpack_from(cap["psdu"], 0)
            self.assertEqual(magic, b"OLRV")
            self.assertEqual(m_par, 1)
            self.assertEqual(sess, 0x0920)
            self.assertEqual(k_cnt, 1)
            self.assertEqual(cidx, idx % 2)
            observed_bseqs.append(bseq)
        self.assertEqual(observed_bseqs, expected_bseqs)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires FFmpeg")
class ClipVerificationTest(unittest.TestCase):
    def test_short_two_pass_clip(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.check_output([
                sys.executable, str(HERE / "build_olrv_clip.py"),
                "--duration", "3", "--fps", "15", "--verify-loop",
                "--output", str(Path(tmp) / "loop.bin"),
            ])
        summary = json.loads(result)
        self.assertEqual(summary["verify_frames_decoded"], 90)
        self.assertEqual(summary["verify_blocks_ok"], 2 * summary["blocks"])
        self.assertEqual(summary["verify_blocks_dropped"], 0)
        self.assertEqual(summary["verify_blocks_crc_err"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
