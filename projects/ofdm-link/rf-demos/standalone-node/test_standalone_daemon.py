#!/usr/bin/env python3
"""Deterministic host unittest suite for pluto_ofdm_rx_daemon.c.

Compiles pluto_ofdm_rx_daemon.c into a temporary directory and exercises
--mmio-file mock CSR/mailbox behavior without touching hardware or repo binaries.
"""

import collections
import json
import mmap
import os
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
C_SRC = HERE / "pluto_ofdm_rx_daemon.c"

MAGIC_DFE1 = 0x44464531
VER_V4_1 = 0x00040102
VER_V4_2 = 0x00040202

REG_MAGIC_ID = 0x00
REG_VERSION = 0x04
REG_OFDM_LSIG_CNT = 0x74
REG_OFDM_FCS_OK_CNT = 0x78
REG_OFDM_FCS_BAD_CNT = 0x7C
REG_OFDM_LAST_SIG = 0x80
REG_OFDM_PKT_FIFO_STATUS = 0x84
REG_OFDM_SFO_STATUS = 0x88
REG_PKT_MAILBOX_BASE = 0x800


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
    """Emulates the 4-slot 0x84/0x800 hardware mailbox over a 4 KiB MMIO file."""

    def __init__(self, mmio_path: Path, version: int, slots: list[dict], sfo_status: int = 0):
        self.mmio_path = mmio_path
        self.slots = collections.deque(slots)
        self.pops_observed = 0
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
        self._load_head_locked()

    def _write_u32(self, offset: int, value: int) -> None:
        self._mm[offset : offset + 4] = struct.pack("<I", value & 0xFFFFFFFF)

    def _read_u32(self, offset: int) -> int:
        return struct.unpack("<I", self._mm[offset : offset + 4])[0]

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


class StandaloneDaemonTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmpdir_obj = tempfile.TemporaryDirectory(prefix="pspl_node_test_")
        cls.tmpdir = Path(cls._tmpdir_obj.name)
        cls.bin_path = cls.tmpdir / "pluto_ofdm_rx_daemon"
        cc = os.environ.get("CC", "gcc")
        cmd = [
            cc,
            "-std=c99",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-o",
            str(cls.bin_path),
            str(C_SRC),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise AssertionError(f"Compile failed ({proc.returncode}):\n{proc.stderr}")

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
            [str(self.bin_path), "--mmio-file", str(mmio), "--once"],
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
            [str(self.bin_path), "--mmio-file", str(mmio), "--once"],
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
                str(self.bin_path),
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

        # Cover unaligned lengths, min 4 B, and max 2044 B PSDU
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
                        str(self.bin_path),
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
                        str(self.bin_path),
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

        # Case A: total_slips=5, last_net_slips=-3, last_omega_q26=+4194 (~+50.00 ppm)
        sfo_pos = pack_sfo_status(total_slips=5, last_net_slips=-3, last_omega_q26=4194)
        with MockHardwareRing(mmio, VER_V4_2, [], sfo_status=sfo_pos):
            res_pos = subprocess.run(
                [str(self.bin_path), "--mmio-file", str(mmio), "--once"],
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

        # Case B: total_slips=7, last_net_slips=+4, last_omega_q26=-8389 (~-100.00 ppm)
        sfo_neg = pack_sfo_status(total_slips=7, last_net_slips=4, last_omega_q26=-8389)
        with MockHardwareRing(mmio, VER_V4_2, [], sfo_status=sfo_neg):
            res_neg = subprocess.run(
                [str(self.bin_path), "--mmio-file", str(mmio), "--once"],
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
