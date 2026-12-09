#!/usr/bin/env python3
"""OTA file transfer (>= 256 KB) over PlutoSky 2-board hybrid FPGA+Host OFDM link.

Protocol (`OFTA`, 24-byte header + up to 1172-byte chunk -> 1200-byte PSDU):
  - pkt_type 1 (DATA): chunk_idx, chunk_len, chunk payload
  - pkt_type 2 (META): full 32-byte SHA-256 + UTF-8 filename
  - pkt_type 3 (BEACON/EOF): lightweight flush beacon so gated RX DMA flushes immediately

Supports both `--mode both` (single-host 2-board bench with live RX reassembly
and automatic carousel repeat until 100% SHA-256 match) and split `--mode tx` /
`--mode rx` processes.
"""
import argparse
import hashlib
import json
import os
import struct
import threading
import time
from pathlib import Path

import numpy as np

import iio_burst_link as link
import ofdm_phy_host as phy

MAGIC = b'OFTA'
PKT_DATA = 1
PKT_META = 2
HDR_STRUCT = struct.Struct('!4sBBHIIIHH')  # 24 bytes
MAX_CHUNK = 1172  # 24 + 1172 + 4 FCS = 1200B PSDU
FIXED_PAYLOAD_LEN = 24 + MAX_CHUNK  # 1196 bytes -> 1200B PSDU


def make_meta_payload(session_id: int, total_bytes: int, total_chunks: int, sha256_digest: bytes, filename: str) -> bytes:
    name_b = filename.encode('utf-8')[:MAX_CHUNK - 32]
    body = sha256_digest + name_b
    hdr = HDR_STRUCT.pack(MAGIC, PKT_META, 0, session_id & 0xFFFF, total_bytes, total_chunks, 0, len(body), 0)
    return (hdr + body).ljust(FIXED_PAYLOAD_LEN, b'\x00')


def make_data_payload(session_id: int, total_bytes: int, total_chunks: int, chunk_idx: int, chunk_data: bytes) -> bytes:
    hdr = HDR_STRUCT.pack(
        MAGIC, PKT_DATA, 0, session_id & 0xFFFF, total_bytes, total_chunks, chunk_idx, len(chunk_data), 0
    )
    return (hdr + chunk_data).ljust(FIXED_PAYLOAD_LEN, b'\x00')


def parse_ofta_payload(payload: bytes):
    if len(payload) < HDR_STRUCT.size:
        return None
    magic, pkt_type, _, sess, total_bytes, total_chunks, chunk_idx, chunk_len, _ = HDR_STRUCT.unpack_from(payload, 0)
    if magic != MAGIC:
        return None
    body = payload[HDR_STRUCT.size:HDR_STRUCT.size + chunk_len]
    if len(body) != chunk_len:
        return None
    return {
        'type': pkt_type,
        'session': sess,
        'total_bytes': total_bytes,
        'total_chunks': total_chunks,
        'chunk_idx': chunk_idx,
        'chunk_len': chunk_len,
        'body': body,
    }


def sanitize_basename(raw_name: str) -> str | None:
    """Validate an untrusted META filename and return a safe basename, or None if invalid."""
    if not isinstance(raw_name, str) or '\x00' in raw_name:
        return None
    stripped = raw_name.strip()
    if not stripped:
        return None
    parts = stripped.replace('\\', '/').split('/')
    if '..' in parts:
        return None
    base = parts[-1].strip()
    if base in ('', '.', '..') or '..' in base:
        return None
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in base):
        return None
    return base


class FileReassembler:
    """Reassembles OFTA chunks and validates full-file SHA-256."""

    def __init__(self, out_dir: Path):
        self.out_dir = Path(out_dir)
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.session = None
        self.total_bytes = 0
        self.total_chunks = 0
        self.expected_sha256 = None
        self.filename = 'received.bin'
        self.chunks = {}
        self.meta_rx = 0
        self.data_rx = 0
        self.dup_rx = 0
        self.out_path = None
        self.verified = False
        self.actual_sha256 = None

    def feed_payload(self, payload: bytes) -> bool:
        pkt = parse_ofta_payload(payload)
        if pkt is None:
            return False

        if self.session is None:
            self.session = pkt['session']
            self.total_bytes = pkt['total_bytes']
            self.total_chunks = pkt['total_chunks']
        elif pkt['session'] != self.session:
            return False

        if pkt['type'] == PKT_META:
            self.meta_rx += 1
            if len(pkt['body']) >= 32:
                self.expected_sha256 = pkt['body'][:32]
                name = pkt['body'][32:].decode('utf-8', errors='replace')
                safe_name = sanitize_basename(name)
                if safe_name is not None:
                    self.filename = safe_name
        elif pkt['type'] == PKT_DATA:
            self.data_rx += 1
            idx = pkt['chunk_idx']
            if 0 <= idx < self.total_chunks:
                if idx in self.chunks:
                    self.dup_rx += 1
                else:
                    self.chunks[idx] = pkt['body']
        return self.check_complete()

    def missing_indices(self):
        if self.total_chunks <= 0:
            return []
        return [i for i in range(self.total_chunks) if i not in self.chunks]

    def check_complete(self) -> bool:
        if self.verified:
            return True
        if self.total_chunks <= 0 or len(self.chunks) < self.total_chunks or self.expected_sha256 is None:
            return False
        data = b''.join(self.chunks[i] for i in range(self.total_chunks))[:self.total_bytes]
        digest = hashlib.sha256(data).digest()
        self.actual_sha256 = digest.hex()
        if digest == self.expected_sha256:
            safe_name = sanitize_basename(self.filename) or 'received.bin'
            out_dir_resolved = self.out_dir.resolve()
            out_p = (out_dir_resolved / safe_name).resolve()
            if out_p.parent != out_dir_resolved:
                raise ValueError(f'Refusing to write outside out_dir: {safe_name!r}')
            out_p.write_bytes(data)
            self.out_path = str(out_p)
            self.verified = True
            return True
        return False


def run_transfer(
    file_path: str | None,
    out_dir: str,
    mode: str = 'both',
    tx_ip: str = link.DEFAULT_TX_IP,
    rx_ip: str = link.DEFAULT_RX_IP,
    sample_rate: int = 10_000_000,
    freq_hz: float = 2.45e9,
    rate_mbps: int = 24,
    tx_atten_db: float = 10.0,
    rx_gain_db: float = 35.0,
    max_rounds: int = 16,
    timeout_s: float = 30.0,
    metrics_json: str | None = None,
):
    """Run OTA file transfer in 'both', 'tx', or 'rx' mode."""
    pre_ltf = 160
    # +32 trailing guard samples accommodates positive cur_cp_len=17 SFO sample slips
    frame_samples = phy.compute_frame_samples(FIXED_PAYLOAD_LEN + 4, rate_mbps) + 32
    rx_buf_samples = 16384

    if mode in ('tx', 'both'):
        if not file_path or not os.path.isfile(file_path):
            raise FileNotFoundError(f'Input file not found: {file_path}')
        raw_bytes = Path(file_path).read_bytes()
        total_bytes = len(raw_bytes)
        sha256_bytes = hashlib.sha256(raw_bytes).digest()
        sha256_hex = sha256_bytes.hex()
        filename = os.path.basename(file_path)
        total_chunks = max(1, (total_bytes + MAX_CHUNK - 1) // MAX_CHUNK)
        session_id = int(time.time()) & 0xFFFF

        meta_pl = make_meta_payload(session_id, total_bytes, total_chunks, sha256_bytes, filename)
        _, meta_i16, _, _ = phy.build_frame(meta_pl, rate=rate_mbps, with_fcs=True)

        chunk_frames = []
        for idx in range(total_chunks):
            chunk = raw_bytes[idx * MAX_CHUNK:(idx + 1) * MAX_CHUNK]
            pl = make_data_payload(session_id, total_bytes, total_chunks, idx, chunk)
            _, f_i16, _, _ = phy.build_frame(pl, rate=rate_mbps, with_fcs=True)
            chunk_frames.append(f_i16)
    else:
        raw_bytes = b''
        total_bytes = 0
        sha256_hex = ''
        total_chunks = 0
        meta_i16 = None
        chunk_frames = []

    rx = None
    tx = None
    reasm = FileReassembler(Path(out_dir))
    evms = []
    cfos = []
    dec_ms = []
    bad_fcs = 0
    beacons = 0
    rx_done_ev = threading.Event()
    rx_stop_ev = threading.Event()
    rx_lock = threading.Lock()

    try:
        if mode in ('rx', 'both'):
            rx = link.OfdmBurstRx(
                board_ip=rx_ip,
                sample_rate=sample_rate,
                freq_hz=freq_hz,
                rx_gain_db=rx_gain_db,
                pre_ltf_samples=pre_ltf,
                frame_samples=frame_samples,
                rx_buf_samples=rx_buf_samples,
            )

        if mode in ('tx', 'both'):
            tx = link.OfdmBurstTx(
                board_ip=tx_ip,
                sample_rate=sample_rate,
                freq_hz=freq_hz,
                tx_atten_db=tx_atten_db,
            )

        def rx_worker():
            nonlocal bad_fcs, beacons
            while not rx_stop_ev.is_set():
                try:
                    pkts = rx.refill_once()
                except Exception:
                    if rx_stop_ev.is_set():
                        break
                    continue
                if pkts is None:
                    continue
                for tag, iq in pkts:
                    res = phy.decode_gated_frame(
                        iq,
                        pre_ltf_samples=tag['pre_ltf_samples'],
                        cfo_comp_done=tag['cfo_comp_en'],
                    )
                    if not res:
                        continue
                    with rx_lock:
                        cfos.append(tag['cfo_hz'])
                        if res.get('fcs_ok'):
                            pl = res['payload']
                            if pl == b'OFDM_FLUSH_BEACON':
                                beacons += 1
                            else:
                                evms.append(res['evm_pct'])
                                dec_ms.append(res['decode_ms'])
                                if reasm.feed_payload(pl):
                                    rx_done_ev.set()
                        else:
                            bad_fcs += 1

        rx_thread = None
        if rx is not None:
            rx_thread = threading.Thread(target=rx_worker, daemon=True)
            rx_thread.start()

        t_start = time.monotonic()
        rounds_used = 0
        frames_tx = 0

        if tx is not None:
            # First round sends META + all DATA chunks + flush beacons
            for rnd in range(max_rounds):
                rounds_used = rnd + 1
                if rnd == 0:
                    batch = [meta_i16, meta_i16] + chunk_frames
                elif mode == 'both':
                    with rx_lock:
                        indices = reasm.missing_indices()
                    if not indices and reasm.expected_sha256 is not None:
                        break
                    # Duplicate missing tail chunks for resilience against 2.45 GHz interference
                    rep = 2 if len(indices) <= 32 else 1
                    batch = [meta_i16, meta_i16] + [chunk_frames[i] for i in indices for _ in range(rep)]
                else:
                    batch = [meta_i16, meta_i16] + chunk_frames

                tx.send_frames_packed(batch, inter_frame_gap=512)
                frames_tx += len(batch)
                tx.send_flush_beacons(
                    rate=rate_mbps,
                    rx_buf_samples=rx_buf_samples,
                    frame_samples=frame_samples,
                    pre_ltf_samples=pre_ltf,
                )
                if mode == 'both':
                    if rx_done_ev.wait(timeout=0.6):
                        break
                else:
                    time.sleep(0.05)

        if rx is not None:
            if mode == 'rx':
                rx_done_ev.wait(timeout=timeout_s)
            else:
                rx_done_ev.wait(timeout=2.0)
            rx_stop_ev.set()
            rx.cancel()
            rx_thread.join(timeout=3.0)

        elapsed_s = max(1e-3, time.monotonic() - t_start)
        rx_stats = rx.csr.read_ofdm_stats(sample_rate_hz=sample_rate) if rx else None

        goodput_bps = (reasm.total_bytes * 8.0 / elapsed_s) if reasm.verified else 0.0
        result = {
            'mode': mode,
            'tx_ip': tx_ip if tx else None,
            'rx_ip': rx_ip if rx else None,
            'sample_rate_hz': sample_rate,
            'rate_mbps': rate_mbps,
            'file_size_bytes': total_bytes or reasm.total_bytes,
            'total_chunks': total_chunks or reasm.total_chunks,
            'rounds_used': rounds_used,
            'frames_tx': frames_tx,
            'rx_chunks_unique': len(reasm.chunks),
            'rx_bad_fcs': bad_fcs,
            'beacons_rx': beacons,
            'sha256_expected': sha256_hex or (reasm.expected_sha256.hex() if reasm.expected_sha256 else None),
            'sha256_actual': reasm.actual_sha256,
            'sha256_match': bool(reasm.verified),
            'output_file': reasm.out_path,
            'elapsed_s': round(elapsed_s, 3),
            'goodput_kbps': round(goodput_bps / 1e3, 1),
            'mean_evm_pct': round(float(np.mean(evms)), 2) if evms else None,
            'mean_evm_db': round(20.0 * float(np.log10(max(1e-6, np.mean(evms) / 100.0))), 2) if evms else None,
            'mean_cfo_hz': round(float(np.mean(cfos)), 1) if cfos else None,
            'mean_decode_ms': round(float(np.mean(dec_ms)), 3) if dec_ms else None,
            'gate_duty_ratio': round(rx_stats['gate_duty_ratio'], 5) if rx_stats else None,
            'rx_csr_stats': rx_stats,
        }
        if metrics_json:
            mp = Path(metrics_json)
            mp.parent.mkdir(parents=True, exist_ok=True)
            mp.write_text(json.dumps(result, indent=2) + '\n')
        print(json.dumps(result, indent=2))
        if mode in ('rx', 'both') and not reasm.verified:
            raise SystemExit(1)
        return result
    finally:
        rx_stop_ev.set()
        if tx is not None:
            tx.close()
        if rx is not None:
            rx.close(restore_csr=True)


def main():
    ap = argparse.ArgumentParser(description='OTA file transfer over PlutoSky OFDM link.')
    ap.add_argument('--mode', choices=['tx', 'rx'], required=True, help='Transfer role: tx or rx')
    ap.add_argument('--file', default=None, help='File to transmit (>=256 KB recommended)')
    ap.add_argument('--out-dir', default='/tmp/ofdm_ota_rx')
    ap.add_argument('--tx-ip', default=link.DEFAULT_TX_IP)
    ap.add_argument('--rx-ip', default=link.DEFAULT_RX_IP)
    ap.add_argument('--sample-rate', type=int, default=10_000_000, choices=[10_000_000, 20_000_000])
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--rate', type=int, default=24, choices=phy.ALL_RATES)
    ap.add_argument('--tx-atten', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--repeats', type=int, default=16)
    ap.add_argument('--timeout', type=float, default=30.0)
    ap.add_argument('--metrics-json', default=None)
    args = ap.parse_args()

    run_transfer(
        file_path=args.file,
        out_dir=args.out_dir,
        mode=args.mode,
        tx_ip=args.tx_ip,
        rx_ip=args.rx_ip,
        sample_rate=args.sample_rate,
        freq_hz=args.freq,
        rate_mbps=args.rate,
        tx_atten_db=args.tx_atten,
        rx_gain_db=args.rx_gain,
        max_rounds=args.repeats,
        timeout_s=args.timeout,
        metrics_json=args.metrics_json,
    )


if __name__ == '__main__':
    main()
