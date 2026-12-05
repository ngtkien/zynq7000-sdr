#!/usr/bin/env python3
"""HD 720p MJPEG live video streaming over 2-board PlutoSky hybrid OFDM link.

Supports:
  - Headless benchmark mode (`--headless --duration 15`) saving JSON metrics and
    a decoded 1280x720 PNG frame.
  - PyQt5 GUI mode (default without `--headless`) with live 720p video display,
    real-time equalized constellation scatter plot, and link/HW CSR telemetry.
  - Roles: `--role both` (default 2-board local bench), `--role tx`, `--role rx`.
"""
import argparse
import collections
import io
import json
import math
import os
import queue
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

_PIL_LANCZOS = Image.Resampling.LANCZOS if hasattr(Image, 'Resampling') else Image.LANCZOS
_HANN_512 = np.hanning(512).astype(np.float32)
_HANN_512_NORM = max(1e-6, float(np.sum(_HANN_512)))


def _compute_spec_512(z_c64: np.ndarray) -> np.ndarray:
    """Compute 512-pt Hann-windowed FFT power spectrum in dBFS (fftshifted)."""
    if len(z_c64) >= 512:
        seg = z_c64[:512]
    else:
        seg = np.zeros(512, dtype=np.complex64)
        if len(z_c64) > 0:
            seg[:len(z_c64)] = z_c64
    spec = np.fft.fftshift(np.fft.fft(seg * _HANN_512, 512))
    return (20.0 * np.log10(np.abs(spec) / _HANN_512_NORM + 1e-6)).astype(np.float32)


def _ideal_constellation_pts(rate_mbps: int) -> tuple[str, np.ndarray]:
    """Return (modulation_label, complex64_points) matching IEEE 802.11a / 256-QAM normalization."""
    if rate_mbps in (6, 9):
        return 'BPSK', np.array([-1.0 + 0j, 1.0 + 0j], dtype=np.complex64)
    if rate_mbps in (12, 18):
        lv = np.array([-1.0, 1.0], dtype=np.float32) / math.sqrt(2.0)
        re, im = np.meshgrid(lv, lv)
        return 'QPSK', (re.ravel() + 1j * im.ravel()).astype(np.complex64)
    if rate_mbps in (24, 36):
        lv = np.array([-3.0, -1.0, 1.0, 3.0], dtype=np.float32) / math.sqrt(10.0)
        re, im = np.meshgrid(lv, lv)
        return '16-QAM', (re.ravel() + 1j * im.ravel()).astype(np.complex64)
    if rate_mbps in (48, 54):
        lv = np.array([-7.0, -5.0, -3.0, -1.0, 1.0, 3.0, 5.0, 7.0], dtype=np.float32) / math.sqrt(42.0)
        re, im = np.meshgrid(lv, lv)
        return '64-QAM', (re.ravel() + 1j * im.ravel()).astype(np.complex64)
    if rate_mbps == 72:
        lv = np.array(
            [-15.0, -13.0, -11.0, -9.0, -7.0, -5.0, -3.0, -1.0,
              1.0,   3.0,   5.0,  7.0,  9.0, 11.0, 13.0, 15.0],
            dtype=np.float32,
        ) / math.sqrt(170.0)
        re, im = np.meshgrid(lv, lv)
        return '256-QAM', (re.ravel() + 1j * im.ravel()).astype(np.complex64)
    raise ValueError(f'Unsupported rate_mbps: {rate_mbps}')

import iio_burst_link as link
import ofdm_phy_host as phy

OVID_MAGIC = b'OVID'
OVID_DATA = 1
OVID_FEC = 2
OVID_HDR = struct.Struct('!4sBBHIIHH')  # 20 bytes
VIDEO_CHUNK_BYTES = 1176  # 20 + 1176 + 4 FCS = 1200B PSDU
FIXED_VIDEO_PAYLOAD = 20 + VIDEO_CHUNK_BYTES  # 1196B
MAX_OVID_CHUNKS = 128
MAX_OVID_FRAMED_BYTES = MAX_OVID_CHUNKS * VIDEO_CHUNK_BYTES  # 150,528B
MAX_OVID_JPEG_BYTES = MAX_OVID_FRAMED_BYTES - 4  # 150,524B
DEFAULT_FEC_RATIO = 0.16

_SAMPLES_MP4 = Path(__file__).resolve().parents[3] / 'samples' / 'sample.mp4'
_QPSK_MP4 = Path(__file__).resolve().parents[1] / 'qpsk-live-video' / 'TX' / 'sample.mp4'
DEFAULT_VIDEO = str(_SAMPLES_MP4 if _SAMPLES_MP4.is_file() else _QPSK_MP4)


def packetize_jpeg(jpeg_bytes: bytes, session_id: int, frame_seq: int, use_fec: bool = True, fec_ratio: float = DEFAULT_FEC_RATIO):
    """Split a JPEG frame into fixed-length OVID payloads + GF(256) Cauchy MDS FEC."""
    frame_crc = zlib.crc32(jpeg_bytes) & 0xFFFFFFFF
    k_chunks = max(1, (len(jpeg_bytes) + VIDEO_CHUNK_BYTES - 1) // VIDEO_CHUNK_BYTES)
    if k_chunks > MAX_OVID_CHUNKS:
        raise ValueError(f'OVID payload too large: {len(jpeg_bytes)} B requires k={k_chunks} > {MAX_OVID_CHUNKS}')
    m_parity = max(4, int(math.ceil(k_chunks * fec_ratio))) if use_fec else 0
    if k_chunks + m_parity > 255:
        m_parity = max(0, 255 - k_chunks)

    data_arr = np.zeros((k_chunks, VIDEO_CHUNK_BYTES), dtype=np.uint8)
    for idx in range(k_chunks):
        raw_chunk = jpeg_bytes[idx * VIDEO_CHUNK_BYTES:(idx + 1) * VIDEO_CHUNK_BYTES]
        data_arr[idx, :len(raw_chunk)] = np.frombuffer(raw_chunk, dtype=np.uint8)

    pkts = []
    for idx in range(k_chunks):
        hdr = OVID_HDR.pack(
            OVID_MAGIC, OVID_DATA, m_parity & 0xFF, session_id & 0xFFFF, frame_seq, frame_crc, idx, k_chunks
        )
        pkts.append(hdr + data_arr[idx].tobytes())

    if m_parity > 0:
        parity_arr = phy.gf256_encode(data_arr, m_parity)
        for r in range(m_parity):
            hdr = OVID_HDR.pack(
                OVID_MAGIC, OVID_FEC, m_parity & 0xFF, session_id & 0xFFFF, frame_seq, frame_crc, k_chunks + r, k_chunks
            )
            pkts.append(hdr + parity_arr[r].tobytes())
    return pkts


def encode_jpeg_frame_payload(jpeg_bytes: bytes) -> bytes:
    """Prepend 4-byte uint32 exact JPEG byte length so zero-padded tail trims cleanly."""
    return struct.pack('!I', len(jpeg_bytes)) + jpeg_bytes


def encode_capped_jpeg(
    im: Image.Image,
    target_quality: int = 80,
    max_bytes: int = MAX_OVID_JPEG_BYTES,
) -> bytes:
    """JPEG-encode *im*, adapting quality/scale so OVID k <= 128 always holds."""
    def _encode(img: Image.Image, q: int) -> bytes:
        buf = io.BytesIO()
        img.save(buf, format='JPEG', quality=int(q), optimize=True)
        return buf.getvalue()

    q_init = max(1, min(98, int(target_quality)))
    data = _encode(im, q_init)
    if len(data) <= max_bytes:
        return data

    # Binary search JPEG quality down to 1 before considering downscaling
    lo, hi = 1, q_init - 1
    best = None
    while lo <= hi:
        mid = (lo + hi) // 2
        cand = _encode(im, mid)
        if len(cand) <= max_bytes:
            best = cand
            lo = mid + 1
        else:
            hi = mid - 1
    if best is not None:
        return best

    # Fallback for incompressible frames: downscale progressively until size <= max_bytes
    w, h = im.size
    for scale in (0.75, 0.5, 0.35, 0.25, 0.15):
        nw, nh = max(64, int(round(w * scale))), max(36, int(round(h * scale)))
        scaled = im.resize((nw, nh), _PIL_LANCZOS)
        lo, hi = 1, min(60, q_init)
        while lo <= hi:
            mid = (lo + hi) // 2
            cand = _encode(scaled, mid)
            if len(cand) <= max_bytes:
                best = cand
                lo = mid + 1
            else:
                hi = mid - 1
        if best is not None:
            return best
    return _encode(im.resize((64, 36), _PIL_LANCZOS), 1)


class VideoFrameAssembler:
    """Reassembles OVID video + GF(256) Cauchy MDS erasure chunks into verified JPEGs."""

    def __init__(self, max_pending: int = 6):
        self.max_pending = max_pending
        self.pending = collections.OrderedDict()
        self.last_completed_seq = -1
        self.session = None
        self.frames_ok = 0
        self.frames_crc_err = 0
        self.frames_dropped = 0
        self.fec_recoveries = 0
        self.data_chunks_rx = 0
        self.fec_chunks_rx = 0

    def feed(self, payload: bytes):
        if len(payload) < OVID_HDR.size + VIDEO_CHUNK_BYTES:
            return None
        magic, ptype, m_parity, sess, fseq, fcrc, cidx, k_cnt = OVID_HDR.unpack_from(payload, 0)
        if magic != OVID_MAGIC or k_cnt == 0 or k_cnt > MAX_OVID_CHUNKS:
            return None

        if self.session is None:
            self.session = sess
        elif sess != self.session:
            self.session = sess
            self.pending.clear()
            self.last_completed_seq = -1

        if fseq <= self.last_completed_seq:
            return None

        entry = self.pending.get(fseq)
        if entry is None:
            while len(self.pending) >= self.max_pending:
                old_seq, _ = self.pending.popitem(last=False)
                if old_seq > self.last_completed_seq:
                    self.frames_dropped += 1
            entry = {
                'crc': fcrc,
                'k': k_cnt,
                'm': m_parity,
                'pkts': {},
            }
            self.pending[fseq] = entry

        if m_parity > entry['m']:
            entry['m'] = m_parity

        body = payload[OVID_HDR.size:OVID_HDR.size + VIDEO_CHUNK_BYTES]
        if ptype == OVID_DATA and cidx < k_cnt:
            self.data_chunks_rx += 1
            if cidx not in entry['pkts']:
                entry['pkts'][cidx] = body
        elif ptype == OVID_FEC and k_cnt <= cidx < k_cnt + entry['m']:
            self.fec_chunks_rx += 1
            if cidx not in entry['pkts']:
                entry['pkts'][cidx] = body

        if len(entry['pkts']) >= k_cnt:
            has_all_sys = all(i in entry['pkts'] for i in range(k_cnt))
            if has_all_sys:
                raw = b''.join(entry['pkts'][i] for i in range(k_cnt))
            else:
                ids = sorted(entry['pkts'].keys())[:k_cnt]
                missing_sys = sum(1 for i in range(k_cnt) if i not in entry['pkts'])
                rx_mat = np.stack([np.frombuffer(entry['pkts'][i], dtype=np.uint8) for i in ids], axis=0)
                try:
                    rec_mat = phy.gf256_decode(rx_mat, ids, k_cnt, entry['m'])
                    self.fec_recoveries += missing_sys
                    raw = rec_mat.tobytes()
                except Exception:
                    return None

            self.pending.pop(fseq, None)
            stale = [s for s in self.pending if s < fseq]
            for s in stale:
                self.pending.pop(s, None)
                if s > self.last_completed_seq:
                    self.frames_dropped += 1
            if len(raw) < 4:
                return None
            jlen = struct.unpack_from('!I', raw, 0)[0]
            framed = raw[:4 + jlen]
            if len(framed) == 4 + jlen and (zlib.crc32(framed) & 0xFFFFFFFF) == entry['crc']:
                self.last_completed_seq = fseq
                self.frames_ok += 1
                return fseq, framed[4:]
            self.frames_crc_err += 1
        return None


class MjpegVideoSource:
    """Streams 1280x720 RGB frames from MP4 via ffmpeg and JPEG-encodes at Q=80."""

    def __init__(self, video_path: str, width: int = 1280, height: int = 720, fps: float = 15.0, quality: int = 80):
        self.video_path = str(video_path)
        self.width = int(width)
        self.height = int(height)
        self.fps = float(fps)
        self.quality = int(quality)
        self._frame_bytes = self.width * self.height * 3
        self._proc = None
        self._frame_idx = 0

    def start(self):
        if os.path.isfile(self.video_path) and shutil.which('ffmpeg'):
            cmd = [
                'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'quiet',
                '-stream_loop', '-1',
                '-i', self.video_path,
                '-vf', f'scale={self.width}:{self.height}',
                '-r', f'{self.fps:.3f}',
                '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1',
            ]
            self._proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
            )

    def read_jpeg(self) -> bytes:
        rgb = None
        proc = self._proc
        if proc is not None and proc.stdout is not None:
            buf_rgb = bytearray()
            need = self._frame_bytes
            try:
                while len(buf_rgb) < need:
                    chunk = proc.stdout.read(min(262144, need - len(buf_rgb)))
                    if not chunk:
                        break
                    buf_rgb.extend(chunk)
            except Exception:
                buf_rgb.clear()
            if len(buf_rgb) == need:
                rgb = bytes(buf_rgb)
        if rgb is not None:
            im = Image.frombytes('RGB', (self.width, self.height), rgb)
        else:
            # Fallback animated 720p test pattern
            arr = np.zeros((self.height, self.width, 3), dtype=np.uint8)
            x = np.linspace(0, 255, self.width, dtype=np.uint8)
            arr[:, :, 0] = x[None, :]
            arr[:, :, 2] = 255 - x[None, :]
            bx = (self._frame_idx * 24) % max(1, self.width - 160)
            arr[260:460, bx:bx + 160] = [255, 220, 40]
            im = Image.fromarray(arr, mode='RGB')
        self._frame_idx += 1
        return encode_capped_jpeg(im, self.quality)

    def close(self):
        proc = self._proc
        self._proc = None
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=0.5)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=0.5)
                except Exception:
                    pass
            try:
                if proc.stdout is not None:
                    proc.stdout.close()
            except Exception:
                pass


class OfdmVideoEngine:
    """Coordinates TX and/or RX threads for 720p MJPEG over OFDM."""

    def __init__(
        self,
        role: str = 'both',
        tx_ip: str = link.DEFAULT_TX_IP,
        rx_ip: str = link.DEFAULT_RX_IP,
        sample_rate: int = 10_000_000,
        freq_hz: float = 2.45e9,
        rate_mbps: int = 24,
        tx_atten_db: float = 10.0,
        rx_gain_db: float = 35.0,
        gain_mode: str = 'manual',
        video_path: str = DEFAULT_VIDEO,
        target_fps: float = 15.0,
        jpeg_quality: int = 80,
        use_fec: bool = True,
        fec_ratio: float = DEFAULT_FEC_RATIO,
        udp_rx_port: int | None = None,
        on_frame_cb=None,
    ):
        self.role = role
        self.tx_ip = tx_ip
        self.rx_ip = rx_ip
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.rate_mbps = int(rate_mbps)
        self.tx_atten_db = float(tx_atten_db)
        self.rx_gain_db = float(rx_gain_db)
        self.gain_mode = str(gain_mode)
        self.video_path = video_path
        self.target_fps = float(target_fps)
        self.jpeg_quality = int(jpeg_quality)
        self.use_fec = bool(use_fec)
        self.fec_ratio = float(fec_ratio)
        self.udp_rx_port = int(udp_rx_port) if udp_rx_port is not None else None
        self.on_frame_cb = on_frame_cb

        self.pre_ltf = 160
        self.frame_samples = phy.compute_frame_samples(FIXED_VIDEO_PAYLOAD + 4, self.rate_mbps)
        self.rx_buf_samples = 65536 if self.sample_rate >= 20_000_000 else 32768

        self.tx = None
        self.rx = None
        self.udp_sock = None
        self.udp_bind_port = None
        self.source = None
        self.reasm = VideoFrameAssembler()
        self.stop_ev = threading.Event()
        self._threads = []
        self._jpeg_q = queue.Queue(maxsize=4)
        self._rx_pkt_q = queue.Queue(maxsize=256)
        self._lock = threading.Lock()
        self._rx_cfg_lock = threading.Lock()

        self.tx_frames = 0
        self.tx_packets = 0
        self.tx_bytes = 0
        self.rx_packets_ok = 0
        self.rx_bad_fcs = 0
        self.rx_beacons = 0
        self.rx_bytes = 0
        self.evms = collections.deque(maxlen=200)
        self.cfos = collections.deque(maxlen=200)
        self.dec_ms = collections.deque(maxlen=200)
        self.rx_frame_times = collections.deque(maxlen=120)
        self.tx_frame_times = collections.deque(maxlen=120)
        self.last_eq_syms = None
        self.last_eq_rate = self.rate_mbps
        self.last_rx_ch_db = None
        self.last_rx_wave = None
        self.last_rx_spec_db = None
        self.last_tx_wave = None
        self.last_tx_spec_db = None
        self.last_tx_rate = self.rate_mbps
        self.last_tx_jpeg = None
        self.last_tx_seq = -1
        self.last_rx_jpeg = None
        self.last_rx_seq = -1
        self._last_tx_snap_ts = 0.0
        self._last_rx_snap_ts = 0.0
        self.start_ts = 0.0

    def set_jpeg_quality(self, quality: int):
        q = int(max(40, min(98, quality)))
        self.jpeg_quality = q
        if self.source is not None:
            self.source.quality = q

    def set_tx_atten(self, tx_atten_db: float):
        self.tx_atten_db = float(tx_atten_db)
        if self.tx is not None:
            self.tx.set_tx_atten(self.tx_atten_db)

    def set_rx_gain(self, rx_gain_db: float, gain_mode: str | None = None):
        if gain_mode is not None:
            self.gain_mode = str(gain_mode)
        self.rx_gain_db = float(rx_gain_db)
        if self.rx is not None:
            self.rx.set_rx_gain(self.rx_gain_db, gain_mode=self.gain_mode)

    def set_rate_mbps(self, rate_mbps: int):
        rate = int(rate_mbps)
        if rate not in phy.RATE_PARAMETERS:
            raise ValueError(f'Unsupported rate: {rate}')
        self.rate_mbps = rate
        self.frame_samples = phy.compute_frame_samples(FIXED_VIDEO_PAYLOAD + 4, rate)
        if self.rx is not None:
            with self._rx_cfg_lock:
                self.rx.reconfigure_frame_cfg(self.pre_ltf, self.frame_samples, clear_stats=False)

    def start(self):
        self.stop_ev.clear()
        self._threads.clear()
        self.start_ts = time.monotonic()

        try:
            if self.role in ('rx', 'both'):
                if self.udp_rx_port is not None:
                    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    try:
                        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024 * 1024)
                    except OSError:
                        pass
                    sock.settimeout(0.1)
                    sock.bind(('0.0.0.0', self.udp_rx_port))
                    self.udp_sock = sock
                    self.udp_bind_port = int(sock.getsockname()[1])
                    t_udp = threading.Thread(target=self._udp_rx_loop, name='rx-udp', daemon=True)
                    self._threads.append(t_udp)
                    t_udp.start()
                else:
                    self.rx = link.OfdmBurstRx(
                        board_ip=self.rx_ip,
                        sample_rate=self.sample_rate,
                        freq_hz=self.freq_hz,
                        rx_gain_db=self.rx_gain_db,
                        gain_mode=self.gain_mode,
                        pre_ltf_samples=self.pre_ltf,
                        frame_samples=self.frame_samples,
                        rx_buf_samples=self.rx_buf_samples,
                    )
                    t_rx_io = threading.Thread(target=self._rx_io_loop, name='rx-io', daemon=True)
                    t_rx_dec = threading.Thread(target=self._rx_decode_loop, name='rx-dec', daemon=True)
                    self._threads.extend([t_rx_io, t_rx_dec])
                    t_rx_io.start()
                    t_rx_dec.start()

            if self.role in ('tx', 'both'):
                self.tx = link.OfdmBurstTx(
                    board_ip=self.tx_ip,
                    sample_rate=self.sample_rate,
                    freq_hz=self.freq_hz,
                    tx_atten_db=self.tx_atten_db,
                    tx_buf_samples=63488,
                )
                self.source = MjpegVideoSource(
                    self.video_path, width=1280, height=720, fps=self.target_fps, quality=self.jpeg_quality
                )
                self.source.start()
                t_enc = threading.Thread(target=self._tx_encode_loop, name='tx-enc', daemon=True)
                t_tx = threading.Thread(target=self._tx_radio_loop, name='tx-radio', daemon=True)
                self._threads.extend([t_enc, t_tx])
                t_enc.start()
                t_tx.start()
        except Exception:
            self.stop()
            raise

    def _tx_encode_loop(self):
        session_id = int(time.time()) & 0xFFFF
        seq = 0
        period = 1.0 / max(1.0, self.target_fps)
        next_t = time.monotonic()
        while not self.stop_ev.is_set():
            now = time.monotonic()
            if now < next_t:
                time.sleep(min(0.01, next_t - now))
                continue
            next_t += period
            if now - next_t > 0.2:
                next_t = now + period

            jpeg = self.source.read_jpeg()
            with self._lock:
                self.last_tx_jpeg = jpeg
                self.last_tx_seq = seq
            framed = encode_jpeg_frame_payload(jpeg)
            pkts = packetize_jpeg(framed, session_id, seq, use_fec=self.use_fec, fec_ratio=self.fec_ratio)
            cur_rate = self.rate_mbps
            waveforms = [
                phy.build_frame(pl, rate=cur_rate, with_fcs=True)[1]
                for pl in pkts
            ]
            item = (seq, cur_rate, len(jpeg), waveforms)
            seq += 1
            try:
                self._jpeg_q.put(item, timeout=0.05)
            except queue.Full:
                try:
                    self._jpeg_q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    self._jpeg_q.put_nowait(item)
                except queue.Full:
                    pass

    def _tx_radio_loop(self):
        beacons = {}
        while not self.stop_ev.is_set():
            try:
                seq, tx_rate, jpeg_len, waveforms = self._jpeg_q.get(timeout=0.05)
            except queue.Empty:
                # 20 Hz keepalive beacon so RX DMA never stalls during idle periods
                b_rate = self.rate_mbps
                if b_rate not in beacons:
                    beacons[b_rate] = phy.build_frame(b'OFDM_FLUSH_BEACON', rate=b_rate, with_fcs=True)[1]
                try:
                    self.tx.push_samples(beacons[b_rate], trailing_zeros=1024)
                except Exception:
                    pass
                continue

            now = time.monotonic()
            if waveforms and (now - self._last_tx_snap_ts >= 0.10):
                wf0 = waveforms[0]
                z_tx = (wf0[:, 0].astype(np.float32) + 1j * wf0[:, 1].astype(np.float32)) / 32768.0
                tx_wave = z_tx[:min(len(z_tx), 640)].copy()
                spec_seg = z_tx[160:160 + 512] if len(z_tx) >= 672 else z_tx
                tx_spec_db = _compute_spec_512(spec_seg)
                with self._lock:
                    self.last_tx_wave = tx_wave
                    self.last_tx_spec_db = tx_spec_db
                    self.last_tx_rate = tx_rate
                self._last_tx_snap_ts = now

            self.tx.send_frames_packed(waveforms, inter_frame_gap=512, pace=True)
            with self._lock:
                self.tx_frames += 1
                self.tx_packets += len(waveforms)
                self.tx_bytes += jpeg_len
                self.tx_frame_times.append(time.monotonic())

        # Emit EOF flush beacons so the final video frame flushes from RX DMA immediately
        try:
            self.tx.send_flush_beacons(
                rate=self.rate_mbps,
                rx_buf_samples=self.rx_buf_samples,
                frame_samples=self.frame_samples,
                pre_ltf_samples=self.pre_ltf,
            )
        except Exception:
            pass

    def _rx_io_loop(self):
        while not self.stop_ev.is_set():
            try:
                pkts = self.rx.refill_once()
            except Exception:
                if self.stop_ev.is_set():
                    break
                continue
            if not pkts:
                continue
            for item in pkts:
                try:
                    self._rx_pkt_q.put_nowait(item)
                except queue.Full:
                    try:
                        self._rx_pkt_q.get_nowait()
                    except queue.Empty:
                        pass
                    try:
                        self._rx_pkt_q.put_nowait(item)
                    except queue.Full:
                        pass

    def _feed_reasm_locked(self, payload: bytes):
        """Feed one OVID payload to VideoFrameAssembler (caller must hold self._lock)."""
        done = self.reasm.feed(payload)
        if done is None:
            return None
        fseq, jpeg = done
        self.rx_bytes += len(jpeg)
        self.last_rx_jpeg = jpeg
        self.last_rx_seq = fseq
        self.rx_frame_times.append(time.monotonic())
        if self.on_frame_cb is not None:
            return self.on_frame_cb, (fseq, jpeg)
        return None

    @staticmethod
    def _dispatch_frame_cb(cb_info, tag: str = 'RX'):
        """Invoke frame callback outside self._lock."""
        if cb_info is None:
            return
        cb, cb_args = cb_info
        try:
            cb(*cb_args)
        except Exception as exc:
            print(f'[{tag}] on_frame_cb error: {exc}', file=sys.stderr, flush=True)

    @staticmethod
    def _parse_udp_psdu(pkt: bytes):
        """Classify a UDP datagram as ('beacon', None), ('ovid', payload), ('bad_fcs', None), or ('ignore', None)."""
        beacon = b'OFDM_FLUSH_BEACON'
        if pkt == beacon or (len(pkt) == len(beacon) + 4 and pkt[:-4] == beacon):
            return 'beacon', None
        if len(pkt) == FIXED_VIDEO_PAYLOAD and pkt[:4] == OVID_MAGIC:
            return 'ovid', pkt
        if len(pkt) >= FIXED_VIDEO_PAYLOAD + 4 and pkt[:4] == OVID_MAGIC:
            calc_crc = zlib.crc32(pkt[:-4]) & 0xFFFFFFFF
            rx_crc = int.from_bytes(pkt[-4:], 'little')
            if calc_crc != rx_crc:
                return 'bad_fcs', None
            return 'ovid', pkt[:-4]
        return 'ignore', None

    def _rx_decode_loop(self):
        while not self.stop_ev.is_set() or not self._rx_pkt_q.empty():
            try:
                tag, iq = self._rx_pkt_q.get(timeout=0.05)
            except queue.Empty:
                continue
            now = time.monotonic()
            want_const = (now - self._last_rx_snap_ts) >= 0.10
            res = phy.decode_gated_frame(
                iq,
                pre_ltf_samples=tag['pre_ltf_samples'],
                cfo_comp_done=tag['cfo_comp_en'],
                return_constellation=want_const,
            )
            if not res:
                continue

            snap_ch = snap_wave = snap_spec = eq_syms = None
            eq_rate = None
            if res.get('fcs_ok') and res['payload'] != b'OFDM_FLUSH_BEACON' and want_const and 'eq_syms' in res:
                pre = int(tag['pre_ltf_samples'])
                z_rx = (iq[:, 0].astype(np.float32) + 1j * iq[:, 1].astype(np.float32)) / 2048.0
                snap_wave = z_rx[:min(len(z_rx), 640)].copy()
                spec_seg = z_rx[pre:pre + 512] if len(z_rx) >= pre + 512 else z_rx
                snap_spec = _compute_spec_512(spec_seg)
                if len(z_rx) >= pre + 128:
                    ltf_avg = 0.5 * (z_rx[pre:pre + 64] + z_rx[pre + 64:pre + 128])
                    h_sub = np.fft.fft(ltf_avg, 64)[phy.SUB_BINS] * phy.LTS_REF_ARR
                    mag = np.abs(h_sub)
                    mean_mag = max(1e-9, float(np.mean(mag)))
                    snap_ch = (20.0 * np.log10(np.maximum(mag, 1e-6) / mean_mag)).astype(np.float32)
                eq_syms = res['eq_syms'][:12].reshape(-1).copy()
                eq_rate = int(res.get('rate', self.rate_mbps))
                self._last_rx_snap_ts = now

            cb_info = None
            with self._lock:
                self.cfos.append(tag['cfo_hz'])
                if res.get('fcs_ok'):
                    pl = res['payload']
                    if pl == b'OFDM_FLUSH_BEACON':
                        self.rx_beacons += 1
                        continue
                    self.rx_packets_ok += 1
                    self.evms.append(res['evm_pct'])
                    self.dec_ms.append(res['decode_ms'])
                    if eq_syms is not None:
                        self.last_eq_syms = eq_syms
                        self.last_eq_rate = eq_rate
                        self.last_rx_ch_db = snap_ch
                        self.last_rx_wave = snap_wave
                        self.last_rx_spec_db = snap_spec
                    cb_info = self._feed_reasm_locked(pl)
                else:
                    self.rx_bad_fcs += 1
            self._dispatch_frame_cb(cb_info, 'RX')

    def _udp_rx_loop(self):
        """Receive raw 1196 B OVID payloads or 1200 B OVID+FCS PSDUs over UDP."""
        sock = self.udp_sock
        if sock is None:
            return
        while not self.stop_ev.is_set():
            try:
                pkt, _addr = sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break

            if not pkt:
                continue
            kind, payload = self._parse_udp_psdu(pkt)
            if kind == 'beacon':
                with self._lock:
                    self.rx_beacons += 1
                continue
            if kind == 'bad_fcs':
                with self._lock:
                    self.rx_bad_fcs += 1
                continue
            if kind != 'ovid':
                continue

            with self._lock:
                self.rx_packets_ok += 1
                cb_info = self._feed_reasm_locked(payload)
            self._dispatch_frame_cb(cb_info, 'UDP RX')

    def get_stats(self, include_dsp: bool = True) -> dict:
        now = time.monotonic()
        elapsed = max(1e-3, now - self.start_ts)
        with self._lock:
            rx_times = [t for t in self.rx_frame_times if now - t <= 3.0]
            tx_times = [t for t in self.tx_frame_times if now - t <= 3.0]
            rx_fps_inst = (len(rx_times) - 1) / max(1e-3, rx_times[-1] - rx_times[0]) if len(rx_times) >= 2 else (self.reasm.frames_ok / elapsed)
            tx_fps_inst = (len(tx_times) - 1) / max(1e-3, tx_times[-1] - tx_times[0]) if len(tx_times) >= 2 else (self.tx_frames / elapsed)
            mean_evm = float(np.mean(self.evms)) if self.evms else 0.0
            mean_cfo = float(np.mean(self.cfos)) if self.cfos else 0.0
            mean_dec = float(np.mean(self.dec_ms)) if self.dec_ms else 0.0
            total_pkts = self.rx_packets_ok + self.rx_bad_fcs
            per = float(self.rx_bad_fcs) / max(1, total_pkts)
            out = {
                'elapsed_s': round(elapsed, 2),
                'rate_mbps': self.rate_mbps,
                'sample_rate_hz': self.sample_rate,
                'tx_frames': self.tx_frames,
                'tx_packets': self.tx_packets,
                'tx_fps_avg': round(self.tx_frames / elapsed, 2),
                'tx_fps_inst': round(rx_fps_inst if self.role == 'rx' else tx_fps_inst, 2),
                'rx_frames_ok': self.reasm.frames_ok,
                'rx_frames_dropped': self.reasm.frames_dropped,
                'rx_frames_crc_err': self.reasm.frames_crc_err,
                'rx_fec_recoveries': self.reasm.fec_recoveries,
                'rx_fps_avg': round(self.reasm.frames_ok / elapsed, 2),
                'rx_fps_inst': round(rx_fps_inst, 2),
                'rx_packets_ok': self.rx_packets_ok,
                'rx_bad_fcs': self.rx_bad_fcs,
                'per': round(per, 4),
                'mean_evm_pct': round(mean_evm, 2),
                'mean_evm_db': round(20.0 * math.log10(max(1e-6, mean_evm / 100.0)), 2) if mean_evm > 0 else -99.0,
                'mean_cfo_hz': round(mean_cfo, 1),
                'mean_decode_ms': round(mean_dec, 3),
                'goodput_mbps': round((self.rx_bytes * 8.0 / elapsed) / 1e6, 3),
                'tx_goodput_mbps': round((self.tx_bytes * 8.0 / elapsed) / 1e6, 3),
            }
            if include_dsp:
                out['eq_pts'] = self.last_eq_syms.copy() if self.last_eq_syms is not None else None
                out['eq_rate_mbps'] = self.last_eq_rate
                out['rx_ch_db'] = self.last_rx_ch_db.copy() if self.last_rx_ch_db is not None else None
                out['rx_wave'] = self.last_rx_wave.copy() if self.last_rx_wave is not None else None
                out['rx_spec_db'] = self.last_rx_spec_db.copy() if self.last_rx_spec_db is not None else None
                out['tx_wave'] = self.last_tx_wave.copy() if self.last_tx_wave is not None else None
                out['tx_spec_db'] = self.last_tx_spec_db.copy() if self.last_tx_spec_db is not None else None
                out['tx_rate_active'] = self.last_tx_rate
                out['last_rx_jpeg'] = self.last_rx_jpeg
                out['last_rx_seq'] = self.last_rx_seq
                out['last_tx_jpeg'] = self.last_tx_jpeg
                out['last_tx_seq'] = self.last_tx_seq
                out['jpeg_quality'] = self.jpeg_quality
                out['tx_atten_db'] = self.tx_atten_db
            return out

    def stop(self):
        self.stop_ev.set()
        if self.udp_sock is not None:
            try:
                self.udp_sock.close()
            except OSError:
                pass
            self.udp_sock = None
        for t in self._threads:
            if t.name not in ('rx-io', 'rx-dec'):
                t.join(timeout=2.0)
        if self.rx is not None:
            time.sleep(0.05)
            for t in self._threads:
                if t.name == 'rx-io' and t.is_alive():
                    self.rx.cancel()
                    t.join(timeout=2.0)
            for t in self._threads:
                if t.name == 'rx-dec' and t.is_alive():
                    t.join(timeout=2.0)
        self._threads.clear()

        csr_stats = None
        if self.rx is not None:
            try:
                csr_stats = self.rx.csr.read_ofdm_stats(sample_rate_hz=self.sample_rate)
            except Exception:
                pass
            self.rx.close(restore_csr=True)
            self.rx = None
        if self.tx is not None:
            self.tx.close()
            self.tx = None
        if self.source is not None:
            self.source.close()
            self.source = None
        return csr_stats


def run_headless(args):
    """Run headless 720p streaming for *args.duration* seconds, saving JSON + PNG."""
    engine = OfdmVideoEngine(
        role=args.role,
        tx_ip=args.tx_ip,
        rx_ip=args.rx_ip,
        sample_rate=args.sample_rate,
        freq_hz=args.freq,
        rate_mbps=args.rate,
        tx_atten_db=args.tx_atten,
        rx_gain_db=args.rx_gain,
        gain_mode=args.gain_mode,
        video_path=args.video_file,
        target_fps=args.fps,
        jpeg_quality=args.quality,
        fec_ratio=args.fec_ratio,
        udp_rx_port=getattr(args, 'udp_rx_port', None),
    )
    stopping = False

    def _sig(_s, _f):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGINT, _sig)
    signal.signal(signal.SIGTERM, _sig)

    engine.start()
    t_end = time.monotonic() + float(args.duration)
    try:
        while not stopping and time.monotonic() < t_end:
            time.sleep(1.0)
            st = engine.get_stats(include_dsp=False)
            print(
                f'[{st["elapsed_s"]:5.1f}s] TX={st["tx_frames"]} ({st["tx_fps_avg"]:.1f} fps) '
                f'RX={st["rx_frames_ok"]} ({st["rx_fps_avg"]:.1f} fps) '
                f'FEC={st["rx_fec_recoveries"]} PER={st["per"]:.4f} '
                f'EVM={st["mean_evm_pct"]:.2f}% CFO={st["mean_cfo_hz"]:.1f}Hz '
                f'Goodput={st["goodput_mbps"]:.2f}Mbps',
                flush=True,
            )
    finally:
        stats = engine.get_stats(include_dsp=False)
        last_jpeg = engine.last_rx_jpeg
        csr_stats = engine.stop()
        if csr_stats is not None:
            stats['gate_duty_ratio'] = round(csr_stats['gate_duty_ratio'], 5)
            stats['rx_csr_stats'] = csr_stats

    png_saved = None
    if last_jpeg and args.save_png:
        im = Image.open(io.BytesIO(last_jpeg))
        png_p = Path(args.save_png)
        png_p.parent.mkdir(parents=True, exist_ok=True)
        im.save(png_p, format='PNG')
        png_saved = str(png_p)
        stats['decoded_png'] = png_saved
        stats['decoded_resolution'] = f'{im.width}x{im.height}'

    if args.metrics_json:
        mp = Path(args.metrics_json)
        mp.parent.mkdir(parents=True, exist_ok=True)
        mp.write_text(json.dumps(stats, indent=2) + '\n')

    print(json.dumps(stats, indent=2))
    if args.role in ('rx', 'both') and stats['rx_frames_ok'] == 0:
        raise SystemExit(1)


def create_ofdm_window(args, shared_engine=None):
    """Build and return (MainWindow, start_link_fn) for TX, RX, or combined GUI."""
    from PyQt5 import QtCore, QtGui, QtWidgets

    class HiDpiVideoWidget(QtWidgets.QLabel):
        """HiDPI-aware Pillow Lanczos + optional UnsharpMask 720p video display."""

        def __init__(self, placeholder: str, enable_sharpness: bool = True, parent=None):
            super().__init__(placeholder, parent)
            self.setAlignment(QtCore.Qt.AlignCenter)
            self.setMinimumSize(780, 440)
            self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Expanding)
            self.setStyleSheet('background:#0b0f14; color:#94a3b8; font-size:15px; border:1px solid #1e293b; border-radius:6px;')
            self._pil_img = None
            self._seq = -1
            self._render_key = None
            self.sharpness_enabled = bool(enable_sharpness)

        def set_sharpness(self, enabled: bool):
            self.sharpness_enabled = bool(enabled)
            self._render_current()

        def set_jpeg(self, jpeg_bytes: bytes, seq: int):
            if jpeg_bytes is None or seq == self._seq:
                return
            try:
                im = Image.open(io.BytesIO(jpeg_bytes))
                if im.mode != 'RGB':
                    im = im.convert('RGB')
                self._pil_img = im
                self._seq = seq
                self._render_current()
            except Exception:
                pass

        def _render_current(self):
            if self._pil_img is None:
                return
            w, h = self.width(), self.height()
            if w <= 2 or h <= 2:
                return
            dpr = max(1.0, float(self.devicePixelRatioF()))
            key = (self._seq, w, h, round(dpr, 3), self.sharpness_enabled)
            if key == self._render_key:
                return
            src_w, src_h = self._pil_img.size
            scale = min(float(w) / max(1, src_w), float(h) / max(1, src_h))
            log_w = max(1, int(round(src_w * scale)))
            log_h = max(1, int(round(src_h * scale)))
            phys_w = max(1, int(round(log_w * dpr)))
            phys_h = max(1, int(round(log_h * dpr)))
            rendered = self._pil_img if (phys_w, phys_h) == (src_w, src_h) else self._pil_img.resize((phys_w, phys_h), _PIL_LANCZOS)
            if self.sharpness_enabled:
                rendered = rendered.filter(ImageFilter.UnsharpMask(radius=1.1, percent=95, threshold=2))
            rgb = rendered.tobytes('raw', 'RGB')
            qimg = QtGui.QImage(rgb, rendered.width, rendered.height, rendered.width * 3, QtGui.QImage.Format_RGB888)
            pix = QtGui.QPixmap.fromImage(qimg)
            pix.setDevicePixelRatio(dpr)
            self.setPixmap(pix)
            self._render_key = key

        def resizeEvent(self, ev):
            super().resizeEvent(ev)
            self._render_current()

    class ConstellationWidget(QtWidgets.QWidget):
        def __init__(self, parent=None):
            super().__init__(parent)
            self.setMinimumSize(280, 250)
            self.pts = None
            self.rate_mbps = int(args.rate)
            self.evm_pct = 0.0

        def set_snapshot(self, pts, rate_mbps: int, evm_pct: float):
            self.pts = pts
            self.rate_mbps = int(rate_mbps)
            self.evm_pct = float(evm_pct)
            self.update()

        def paintEvent(self, _ev):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
            cx, cy = w * 0.5, h * 0.52
            sc = min(w, h) * 0.32
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
            p.drawRect(int(cx - sc * 1.25), int(cy - sc * 1.25), int(sc * 2.5), int(sc * 2.5))
            p.drawLine(0, int(cy), w, int(cy))
            p.drawLine(int(cx), 0, int(cx), h)

            mod_name, ref_pts = _ideal_constellation_pts(self.rate_mbps)
            p.setPen(QtGui.QPen(QtGui.QColor('#f59e0b'), 1.3))
            arm = 2 if len(ref_pts) >= 256 else 4
            for z in ref_pts:
                rx = int(cx + float(z.real) * sc)
                ry = int(cy - float(z.imag) * sc)
                p.drawLine(rx - arm, ry, rx + arm, ry)
                p.drawLine(rx, ry - arm, rx, ry + arm)

            if self.pts is not None and len(self.pts) > 0:
                p.setPen(QtGui.QPen(QtGui.QColor('#38bdf8'), 2.2))
                for z in self.pts[:320]:
                    x = cx + float(z.real) * sc
                    y = cy - float(z.imag) * sc
                    if 0 <= x < w and 0 <= y < h:
                        p.drawPoint(int(x), int(y))

            p.setPen(QtGui.QColor('#e2e8f0'))
            p.setFont(QtGui.QFont('monospace', 9))
            p.drawText(8, 16, f'Constellation: {mod_name} ({self.rate_mbps} Mbps) | EVM {self.evm_pct:.2f}%')

    def _draw_polyline(p: QtGui.QPainter, xs, ys, color: str, width: float = 1.6):
        if len(xs) < 2:
            return
        p.setPen(QtGui.QPen(QtGui.QColor(color), width))
        poly = QtGui.QPolygonF([QtCore.QPointF(float(x), float(y)) for x, y in zip(xs, ys)])
        p.drawPolyline(poly)

    class ChannelSpectrumWidget(QtWidgets.QWidget):
        """Dual stacked plot: 52-subcarrier LTF |H[k]| (dB) + 512-pt Spectrum (dBFS)."""

        def __init__(self, sample_rate_hz: int, parent=None):
            super().__init__(parent)
            self.setMinimumSize(280, 260)
            self.sample_rate_hz = int(sample_rate_hz)
            self.ch_db = None
            self.spec_db = None

        def set_snapshot(self, ch_db, spec_db):
            self.ch_db = ch_db
            self.spec_db = spec_db
            self.update()

        def paintEvent(self, _ev):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

            pad_x, pad_t, gap, pad_b = 10, 20, 24, 10
            box_w = max(20, w - 2 * pad_x)
            box_h = max(30, (h - pad_t - gap - pad_b) // 2)
            y0_top = pad_t
            y0_bot = pad_t + box_h + gap

            # Top box: LTF Channel |H[k]| [-15..+15 dB]
            p.fillRect(pad_x, y0_top, box_w, box_h, QtGui.QColor('#111827'))
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
            p.drawRect(pad_x, y0_top, box_w, box_h)
            mid_y = y0_top + box_h * 0.5
            p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
            p.drawLine(pad_x, int(mid_y), pad_x + box_w, int(mid_y))
            p.drawLine(pad_x + box_w // 2, y0_top, pad_x + box_w // 2, y0_top + box_h)
            p.setPen(QtGui.QColor('#cbd5e1'))
            p.setFont(QtGui.QFont('monospace', 9))
            ch_hdr = 'LTF Channel |H[k]| (-26..+26 SC, +/-15 dB)'
            if self.ch_db is not None and len(self.ch_db) == 52:
                spread = float(np.max(self.ch_db) - np.min(self.ch_db))
                ch_hdr += f'  spread {spread:.1f} dB'
                xs = [pad_x + ((k + 26.0) / 52.0) * box_w for k in phy.SUBCARRIERS]
                ys = [
                    y0_top + (0.5 - max(-15.0, min(15.0, float(v))) / 30.0) * box_h
                    for v in self.ch_db
                ]
                _draw_polyline(p, xs[:26], ys[:26], '#22d3ee', 1.8)
                _draw_polyline(p, xs[26:], ys[26:], '#22d3ee', 1.8)
            p.setPen(QtGui.QColor('#cbd5e1'))
            p.drawText(pad_x + 4, y0_top - 4, ch_hdr)

            # Bottom box: 512-pt RX Spectrum [-90..0 dBFS]
            p.fillRect(pad_x, y0_bot, box_w, box_h, QtGui.QColor('#111827'))
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
            p.drawRect(pad_x, y0_bot, box_w, box_h)
            fs_mhz = self.sample_rate_hz / 1e6
            spec_hdr = f'RX Spectrum (512-pt Hann, +/-{fs_mhz/2:.1f} MHz, -90..0 dBFS)'
            if self.spec_db is not None and len(self.spec_db) > 0:
                pk_db = float(np.max(self.spec_db))
                spec_hdr += f'  pk {pk_db:.1f} dBFS'
                n = len(self.spec_db)
                xs = np.linspace(pad_x, pad_x + box_w, n)
                clipped = np.clip(self.spec_db, -90.0, 0.0)
                ys = y0_bot + (-clipped / 90.0) * box_h
                _draw_polyline(p, xs, ys, '#38bdf8', 1.4)
            p.setPen(QtGui.QColor('#cbd5e1'))
            p.drawText(pad_x + 4, y0_bot - 4, spec_hdr)

    class SpectrumScopeWidget(QtWidgets.QWidget):
        """512-pt Hann FFT OFDM Power Spectrum scope (dBFS)."""

        def __init__(self, sample_rate_hz: int, title: str = 'TX OFDM Spectrum', parent=None):
            super().__init__(parent)
            self.setMinimumSize(280, 220)
            self.sample_rate_hz = int(sample_rate_hz)
            self.title = title
            self.spec_db = None

        def set_spectrum(self, spec_db):
            self.spec_db = spec_db
            self.update()

        def paintEvent(self, _ev):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
            pad_x, pad_t, pad_b = 10, 22, 10
            box_w, box_h = max(20, w - 2 * pad_x), max(30, h - pad_t - pad_b)
            p.fillRect(pad_x, pad_t, box_w, box_h, QtGui.QColor('#111827'))
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
            p.drawRect(pad_x, pad_t, box_w, box_h)
            for db in (-20, -40, -60, -80):
                gy = int(pad_t + (-db / 90.0) * box_h)
                p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
                p.drawLine(pad_x, gy, pad_x + box_w, gy)
            fs_mhz = self.sample_rate_hz / 1e6
            hdr = f'{self.title} (+/-{fs_mhz/2:.1f} MHz, -90..0 dBFS)'
            if self.spec_db is not None and len(self.spec_db) > 0:
                hdr += f'  pk {float(np.max(self.spec_db)):.1f}'
                n = len(self.spec_db)
                xs = np.linspace(pad_x, pad_x + box_w, n)
                ys = pad_t + (-np.clip(self.spec_db, -90.0, 0.0) / 90.0) * box_h
                _draw_polyline(p, xs, ys, '#34d399', 1.6)
            p.setPen(QtGui.QColor('#e2e8f0'))
            p.setFont(QtGui.QFont('monospace', 9))
            p.drawText(pad_x + 4, pad_t - 6, hdr)

    class WaveformScopeWidget(QtWidgets.QWidget):
        """Time-domain TX/RX burst I/Q waveform scope (normalized DAC [-1, +1])."""

        def __init__(self, title: str = 'TX Burst I/Q Waveform', parent=None):
            super().__init__(parent)
            self.setMinimumSize(280, 220)
            self.title = title
            self.wave = None

        def set_waveform(self, wave):
            self.wave = wave
            self.update()

        def paintEvent(self, _ev):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
            pad_x, pad_t, pad_b = 10, 22, 10
            box_w, box_h = max(20, w - 2 * pad_x), max(30, h - pad_t - pad_b)
            p.fillRect(pad_x, pad_t, box_w, box_h, QtGui.QColor('#111827'))
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
            p.drawRect(pad_x, pad_t, box_w, box_h)
            mid_y = pad_t + box_h * 0.5
            p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
            p.drawLine(pad_x, int(mid_y), pad_x + box_w, int(mid_y))
            hdr = f'{self.title} (I=blue, Q=pink)'
            if self.wave is not None and len(self.wave) > 0:
                pk = float(np.max(np.abs(self.wave)))
                hdr += f'  pk {pk:.2f}'
                n = len(self.wave)
                xs = np.linspace(pad_x, pad_x + box_w, n)
                yi = mid_y - np.clip(self.wave.real, -1.0, 1.0) * (box_h * 0.46)
                yq = mid_y - np.clip(self.wave.imag, -1.0, 1.0) * (box_h * 0.46)
                _draw_polyline(p, xs, yi, '#38bdf8', 1.3)
                _draw_polyline(p, xs, yq, '#f472b6', 1.3)
            p.setPen(QtGui.QColor('#e2e8f0'))
            p.setFont(QtGui.QFont('monospace', 9))
            p.drawText(pad_x + 4, pad_t - 6, hdr)

    class _CsrPoller:
        """1 Hz background SSH devmem poller for Tab 3 (persistent ControlMaster)."""

        def __init__(self, board_ip: str, sample_rate_hz: int):
            self.board_ip = board_ip
            self.sample_rate_hz = int(sample_rate_hz)
            self.csr = link.BoardCSR(self.board_ip)
            self._lock = threading.Lock()
            self._stop_ev = threading.Event()
            self._clear_req = threading.Event()
            self._latest = None
            self._error = None
            self._thread = threading.Thread(target=self._loop, name='csr-poller', daemon=True)
            self._thread.start()

        def request_clear(self):
            self._clear_req.set()

        def get_snapshot(self):
            with self._lock:
                return (dict(self._latest) if self._latest is not None else None), self._error

        def _loop(self):
            while not self._stop_ev.is_set():
                try:
                    if self._clear_req.is_set():
                        self._clear_req.clear()
                        self.csr.clear_stats()
                    snap = self.csr.read_ofdm_stats(sample_rate_hz=self.sample_rate_hz)
                    with self._lock:
                        self._latest = snap
                        self._error = None
                except Exception as exc:
                    with self._lock:
                        self._error = str(exc)
                self._stop_ev.wait(1.0)

        def stop(self):
            self._stop_ev.set()
            if self._thread.is_alive():
                self._thread.join(timeout=2.0)
            self.csr.close()

    class MainWindow(QtWidgets.QMainWindow):
        _start_done = QtCore.pyqtSignal(int, object, object)
        _stop_done = QtCore.pyqtSignal(int, object)

        def __init__(self, engine=None):
            super().__init__()
            role_titles = {
                'rx': f'PlutoSky OFDM OTA RX ({args.rx_ip}, 720p Hybrid)',
                'tx': f'PlutoSky OFDM OTA TX ({args.tx_ip}, 720p Hybrid)',
                'both': f'PlutoSky OFDM OTA ({args.tx_ip} -> {args.rx_ip}, 720p Hybrid)',
            }
            self.setWindowTitle(role_titles[args.role])
            self.resize(1420, 820)
            self.setStyleSheet('QMainWindow { background:#090d14; color:#e2e8f0; }')
            self.engine = engine
            self._owns_engine = (engine is None)
            self._link_state = 'running' if engine is not None else 'idle'
            self._op_seq = 0
            self._closing = False
            self._lifecycle_thread = None
            self._start_done.connect(self._on_start_done)
            self._stop_done.connect(self._on_stop_done)
            self._ctrl_q = queue.Queue()
            self._ctrl_stop = threading.Event()
            self._ctrl_thread = threading.Thread(target=self._ctrl_worker, name='rf-ctrl', daemon=True)
            self._ctrl_thread.start()

            csr_ip = args.tx_ip if args.role == 'tx' else args.rx_ip
            self.csr_poller = _CsrPoller(csr_ip, args.sample_rate)

            central = QtWidgets.QWidget()
            self.setCentralWidget(central)
            root = QtWidgets.QHBoxLayout(central)
            root.setContentsMargins(8, 8, 8, 8)
            root.setSpacing(8)

            # Left: crisp HiDPI 720p canvas + banner
            left_box = QtWidgets.QVBoxLayout()
            left_box.setSpacing(4)
            placeholder = (
                'Waiting for outgoing 720p TX preview...'
                if args.role == 'tx'
                else 'Waiting for 720p OFDM RX frames...'
            )
            self.video_w = HiDpiVideoWidget(placeholder, enable_sharpness=(args.role != 'tx'))
            left_box.addWidget(self.video_w, stretch=1)
            self.video_bar_lbl = QtWidgets.QLabel(
                f'Role: {args.role.upper()} | {args.freq/1e9:.3f} GHz @ {args.sample_rate/1e6:.0f} MSPS'
            )
            self.video_bar_lbl.setStyleSheet(
                'font-family:monospace; font-size:11px; color:#94a3b8; '
                'background:#0f172a; padding:4px 8px; border-radius:4px;'
            )
            left_box.addWidget(self.video_bar_lbl)
            root.addLayout(left_box, stretch=3)

            # Right: 3-Tab Multi-Stage Inspector
            self.tabs = QtWidgets.QTabWidget()
            self.tabs.setMinimumWidth(420)
            self.tabs.setStyleSheet(
                'QTabWidget::pane { border:1px solid #1e293b; background:#0b1018; border-radius:4px; }'
                'QTabBar::tab { background:#111827; color:#94a3b8; padding:6px 10px; border:1px solid #1e293b; margin-right:2px; font-size:11px; }'
                'QTabBar::tab:selected { background:#1e293b; color:#f8fafc; font-weight:700; }'
            )
            root.addWidget(self.tabs, stretch=1)

            # --- Tab 1: PHY & Scopes ---
            tab1 = QtWidgets.QWidget()
            t1_lay = QtWidgets.QVBoxLayout(tab1)
            t1_lay.setSpacing(6)
            if args.role in ('rx', 'both'):
                self.const_w = ConstellationWidget()
                self.ch_spec_w = ChannelSpectrumWidget(args.sample_rate)
                self.tx_spec_w = None
                self.tx_wave_w = None
                t1_lay.addWidget(self.const_w, stretch=1)
                t1_lay.addWidget(self.ch_spec_w, stretch=1)
            else:
                self.const_w = None
                self.ch_spec_w = None
                self.tx_spec_w = SpectrumScopeWidget(args.sample_rate, 'TX OFDM Spectrum (512-pt Hann)')
                self.tx_wave_w = WaveformScopeWidget('TX Burst I/Q Waveform')
                t1_lay.addWidget(self.tx_spec_w, stretch=1)
                t1_lay.addWidget(self.tx_wave_w, stretch=1)
            self.tabs.addTab(tab1, 'PHY && Scopes')

            # --- Tab 2: RF & Link Controls ---
            tab2 = QtWidgets.QWidget()
            t2_lay = QtWidgets.QVBoxLayout(tab2)
            ctrl_box = QtWidgets.QGroupBox('RF & MCS Controls')
            ctrl_box.setStyleSheet(
                'QGroupBox { background:#111827; color:#e2e8f0; border:1px solid #2a3648; border-radius:6px; margin-top:8px; padding-top:10px; font-weight:600; }'
                'QGroupBox::title { subcontrol-origin:margin; left:10px; color:#93c5fd; }'
            )
            form = QtWidgets.QFormLayout(ctrl_box)

            btn_row = QtWidgets.QHBoxLayout()
            self.start_btn = QtWidgets.QPushButton('Start')
            self.stop_btn = QtWidgets.QPushButton('Stop')
            self.stop_btn.setEnabled(False)
            btn_row.addWidget(self.start_btn)
            btn_row.addWidget(self.stop_btn)
            form.addRow(btn_row)

            self.rate_cb = QtWidgets.QComboBox()
            for r in phy.ALL_RATES:
                mod_tag = _ideal_constellation_pts(r)[0]
                self.rate_cb.addItem(f'{r} Mbps ({mod_tag})', r)
            idx = self.rate_cb.findData(args.rate)
            if idx >= 0:
                self.rate_cb.setCurrentIndex(idx)
            self.rate_cb.currentIndexChanged.connect(self._on_rate_changed)
            form.addRow('Data Rate:', self.rate_cb)

            self.atten_slider = None
            self.atten_lbl = None
            self.qual_slider = None
            self.qual_lbl = None
            if args.role in ('tx', 'both'):
                self.atten_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
                self.atten_slider.setRange(0, 40)
                self.atten_slider.setValue(int(round(args.tx_atten)))
                self.atten_lbl = QtWidgets.QLabel(f'{args.tx_atten:.0f} dB')
                att_row = QtWidgets.QHBoxLayout()
                att_row.addWidget(self.atten_slider, 1)
                att_row.addWidget(self.atten_lbl)
                self.atten_slider.valueChanged.connect(self._on_tx_atten_changed)
                form.addRow('TX Atten:', att_row)

                self.qual_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
                self.qual_slider.setRange(50, 95)
                self.qual_slider.setValue(int(args.quality))
                self.qual_lbl = QtWidgets.QLabel(f'Q={args.quality}')
                q_row = QtWidgets.QHBoxLayout()
                q_row.addWidget(self.qual_slider, 1)
                q_row.addWidget(self.qual_lbl)
                self.qual_slider.valueChanged.connect(self._on_quality_changed)
                form.addRow('JPEG Quality:', q_row)

            self.gain_slider = None
            self.gain_lbl = None
            self.agc_chk = None
            self.sharp_chk = None
            if args.role in ('rx', 'both'):
                self.gain_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
                self.gain_slider.setRange(0, 70)
                self.gain_slider.setValue(int(round(args.rx_gain)))
                self.gain_lbl = QtWidgets.QLabel('AGC' if args.gain_mode == 'slow_attack' else f'{args.rx_gain:.0f} dB')
                g_row = QtWidgets.QHBoxLayout()
                g_row.addWidget(self.gain_slider, 1)
                g_row.addWidget(self.gain_lbl)
                self.gain_slider.setEnabled(args.gain_mode == 'manual')
                self.gain_slider.valueChanged.connect(self._on_rx_gain_changed)
                form.addRow('RX Gain:', g_row)

                self.agc_chk = QtWidgets.QCheckBox('Auto RF Gain (slow_attack AGC)')
                self.agc_chk.setChecked(args.gain_mode == 'slow_attack')
                self.agc_chk.toggled.connect(self._on_agc_toggled)
                form.addRow(self.agc_chk)

                self.sharp_chk = QtWidgets.QCheckBox('Sharpness Boost (UnsharpMask)')
                self.sharp_chk.setChecked(True)
                self.sharp_chk.toggled.connect(self.video_w.set_sharpness)
                form.addRow(self.sharp_chk)

            t2_lay.addWidget(ctrl_box)

            self.stats_lbl = QtWidgets.QLabel('Idle')
            self.stats_lbl.setWordWrap(True)
            self.stats_lbl.setAlignment(QtCore.Qt.AlignTop | QtCore.Qt.AlignLeft)
            self.stats_lbl.setStyleSheet(
                'font-family:monospace; font-size:12px; padding:10px; '
                'background:#0f172a; color:#e2e8f0; border:1px solid #1e293b; border-radius:6px;'
            )
            t2_lay.addWidget(self.stats_lbl, stretch=1)
            self.tabs.addTab(tab2, 'RF && Link Controls')

            # --- Tab 3: FPGA ofdm_phy CSR ---
            tab3 = QtWidgets.QWidget()
            t3_lay = QtWidgets.QVBoxLayout(tab3)
            csr_hdr = QtWidgets.QHBoxLayout()
            self.csr_title_lbl = QtWidgets.QLabel(f'Board {csr_ip} @ 0x{link.CSR_BASE:08X} (1 Hz poll)')
            self.csr_title_lbl.setStyleSheet('font-family:monospace; font-size:11px; color:#93c5fd; font-weight:700;')
            self.clear_csr_btn = QtWidgets.QPushButton('Clear Stats')
            self.clear_csr_btn.clicked.connect(self._on_clear_csr)
            csr_hdr.addWidget(self.csr_title_lbl, 1)
            csr_hdr.addWidget(self.clear_csr_btn)
            t3_lay.addLayout(csr_hdr)

            self.csr_lbl = QtWidgets.QLabel('Polling FPGA CSRs over SSH...')
            self.csr_lbl.setWordWrap(True)
            self.csr_lbl.setAlignment(QtCore.Qt.AlignTop | QtCore.Qt.AlignLeft)
            self.csr_lbl.setStyleSheet(
                'font-family:monospace; font-size:11px; padding:10px; '
                'background:#0f172a; color:#e2e8f0; border:1px solid #1e293b; border-radius:6px;'
            )
            t3_lay.addWidget(self.csr_lbl, stretch=1)
            self.tabs.addTab(tab3, 'FPGA ofdm_phy CSR')

            self.start_btn.clicked.connect(self.start_link)
            self.stop_btn.clicked.connect(self.stop_link)
            if not self._owns_engine:
                self.start_btn.setEnabled(False)
                self.stop_btn.setEnabled(True)

            self._last_seq_shown = -1
            self._last_hb_ts = time.monotonic()
            self.timer = QtCore.QTimer(self)
            self.timer.timeout.connect(self._poll_ui)
            self.timer.start(40)

            if self._owns_engine and not getattr(args, 'no_autostart', False):
                QtCore.QTimer.singleShot(100, self.start_link)
            if getattr(args, 'gui_smoke_seconds', 0.0) > 0:
                QtCore.QTimer.singleShot(int(args.gui_smoke_seconds * 1000.0), self.close)

        def _ctrl_worker(self):
            while not self._ctrl_stop.is_set():
                try:
                    fn, val = self._ctrl_q.get(timeout=0.1)
                except queue.Empty:
                    continue
                # Drain queued updates of the same kind so fast slider drags coalesce cleanly
                latest = {fn: val}
                while True:
                    try:
                        f2, v2 = self._ctrl_q.get_nowait()
                        latest[f2] = v2
                    except queue.Empty:
                        break
                for f_call, v_arg in latest.items():
                    try:
                        f_call(v_arg)
                    except Exception as exc:
                        print(f'[CTRL] worker error: {exc}', file=sys.stderr, flush=True)

        def _on_clear_csr(self):
            try:
                self.csr_poller.request_clear()
            except Exception as exc:
                print(f'[UI] clear CSR error: {exc}', file=sys.stderr, flush=True)

        def _on_rate_changed(self, _idx):
            try:
                rate = int(self.rate_cb.currentData())
                if self.engine is not None:
                    self._ctrl_q.put((self.engine.set_rate_mbps, rate))
            except Exception as exc:
                print(f'[UI] rate change error: {exc}', file=sys.stderr, flush=True)

        def _on_tx_atten_changed(self, val: int):
            try:
                if self.atten_lbl is not None:
                    self.atten_lbl.setText(f'{val} dB')
                if self.engine is not None:
                    self._ctrl_q.put((self.engine.set_tx_atten, float(val)))
            except Exception as exc:
                print(f'[UI] tx atten change error: {exc}', file=sys.stderr, flush=True)

        def _on_quality_changed(self, val: int):
            try:
                if self.qual_lbl is not None:
                    self.qual_lbl.setText(f'Q={val}')
                if self.engine is not None:
                    self._ctrl_q.put((self.engine.set_jpeg_quality, int(val)))
            except Exception as exc:
                print(f'[UI] quality change error: {exc}', file=sys.stderr, flush=True)

        def _on_rx_gain_changed(self, val: int):
            try:
                if self.agc_chk is not None and not self.agc_chk.isChecked():
                    self.gain_lbl.setText(f'{val} dB')
                    if self.engine is not None:
                        self._ctrl_q.put((lambda g: self.engine.set_rx_gain(g, 'manual'), float(val)))
            except Exception as exc:
                print(f'[UI] rx gain change error: {exc}', file=sys.stderr, flush=True)

        def _on_agc_toggled(self, checked: bool):
            try:
                mode = 'slow_attack' if checked else 'manual'
                g = float(self.gain_slider.value()) if self.gain_slider is not None else float(args.rx_gain)
                if self.gain_slider is not None:
                    self.gain_slider.setEnabled(not checked)
                if self.gain_lbl is not None:
                    self.gain_lbl.setText('AGC' if checked else f'{int(round(g))} dB')
                if self.engine is not None:
                    self._ctrl_q.put((lambda m: self.engine.set_rx_gain(g, m), mode))
            except Exception as exc:
                print(f'[UI] AGC toggle error: {exc}', file=sys.stderr, flush=True)

        def start_link(self):
            try:
                if self._link_state != 'idle' or self.engine is not None or not self._owns_engine:
                    return
                rate = int(self.rate_cb.currentData())
                tx_att = float(self.atten_slider.value()) if self.atten_slider is not None else float(args.tx_atten)
                qual = int(self.qual_slider.value()) if self.qual_slider is not None else int(args.quality)
                rx_gain = float(self.gain_slider.value()) if self.gain_slider is not None else float(args.rx_gain)
                g_mode = 'slow_attack' if (self.agc_chk is not None and self.agc_chk.isChecked()) else args.gain_mode
                eng = OfdmVideoEngine(
                    role=args.role,
                    tx_ip=args.tx_ip,
                    rx_ip=args.rx_ip,
                    sample_rate=args.sample_rate,
                    freq_hz=args.freq,
                    rate_mbps=rate,
                    tx_atten_db=tx_att,
                    rx_gain_db=rx_gain,
                    gain_mode=g_mode,
                    video_path=args.video_file,
                    target_fps=args.fps,
                    jpeg_quality=qual,
                    fec_ratio=args.fec_ratio,
                    udp_rx_port=getattr(args, 'udp_rx_port', None),
                )
                self._link_state = 'starting'
                self._op_seq += 1
                op_id = self._op_seq
                self.start_btn.setEnabled(False)
                self.stop_btn.setEnabled(False)
                self.stats_lbl.setText('Starting OFDM link...')

                def _bg_start():
                    err = None
                    try:
                        eng.start()
                    except Exception as exc:
                        err = str(exc)
                        try:
                            eng.stop()
                        except Exception:
                            pass
                    self._start_done.emit(op_id, None if err else eng, err)

                th = threading.Thread(target=_bg_start, name='link-start', daemon=True)
                self._lifecycle_thread = th
                th.start()
            except Exception as exc:
                self._link_state = 'idle'
                self.start_btn.setEnabled(True)
                self.stop_btn.setEnabled(False)
                self.stats_lbl.setText(f'Start error: {exc}')
                print(f'[UI] start_link error: {exc}', file=sys.stderr, flush=True)

        def _on_start_done(self, op_id: int, eng, err):
            try:
                if err is not None or eng is None:
                    self._link_state = 'idle'
                    self.start_btn.setEnabled(not self._closing)
                    self.stop_btn.setEnabled(False)
                    self.stats_lbl.setText(f'Start failed: {err}')
                    print(f'[UI] engine start failed: {err}', file=sys.stderr, flush=True)
                    return
                if self._closing or op_id != self._op_seq:
                    def _bg_abort():
                        try:
                            eng.stop()
                        except Exception:
                            pass
                    th = threading.Thread(target=_bg_abort, name='link-abort', daemon=True)
                    self._lifecycle_thread = th
                    th.start()
                    return
                self.engine = eng
                self._link_state = 'running'
                self.start_btn.setEnabled(False)
                self.stop_btn.setEnabled(True)
            except Exception as exc:
                print(f'[UI] _on_start_done error: {exc}', file=sys.stderr, flush=True)

        def stop_link(self):
            try:
                if not self._owns_engine:
                    self.engine = None
                    self._link_state = 'idle'
                    self.start_btn.setEnabled(True)
                    self.stop_btn.setEnabled(False)
                    return
                if self._link_state != 'running' or self.engine is None:
                    return
                eng = self.engine
                self.engine = None
                self._link_state = 'stopping'
                self._op_seq += 1
                op_id = self._op_seq
                self.start_btn.setEnabled(False)
                self.stop_btn.setEnabled(False)
                self.stats_lbl.setText('Stopping OFDM link...')

                def _bg_stop():
                    err = None
                    try:
                        eng.stop()
                    except Exception as exc:
                        err = str(exc)
                    self._stop_done.emit(op_id, err)

                th = threading.Thread(target=_bg_stop, name='link-stop', daemon=True)
                self._lifecycle_thread = th
                th.start()
            except Exception as exc:
                self._link_state = 'idle'
                self.start_btn.setEnabled(True)
                self.stop_btn.setEnabled(False)
                print(f'[UI] stop_link error: {exc}', file=sys.stderr, flush=True)

        def _on_stop_done(self, _op_id: int, err):
            try:
                self._link_state = 'idle'
                self.start_btn.setEnabled(not self._closing)
                self.stop_btn.setEnabled(False)
                if err:
                    self.stats_lbl.setText(f'Stop warning: {err}')
                    print(f'[UI] engine stop error: {err}', file=sys.stderr, flush=True)
                else:
                    self.stats_lbl.setText('Idle')
            except Exception as exc:
                print(f'[UI] _on_stop_done error: {exc}', file=sys.stderr, flush=True)

        def _update_csr_tab(self):
            snap, err = self.csr_poller.get_snapshot()
            if snap is None:
                if err:
                    self.csr_lbl.setText(f'CSR poll error: {err}')
                return
            ver_val = int(snap['version'], 16)
            ver_tag = 'v4.0 HW DEC' if ver_val >= link.V4_DEC_MIN_VERSION else 'v3.2'
            sig_state = 'FCS_OK' if snap['last_sig_fcs_ok'] else 'FCS_BAD'
            rate_mbps = snap['last_sig_rate_mbps'] or phy.RATE_CODE_TO_MBPS.get(snap['last_sig_rate_code'], 0)
            sig_rate = f"{rate_mbps}M" if rate_mbps else f"c=0x{snap['last_sig_rate_code']:X}"
            self.csr_lbl.setText(
                f"MAGIC / VERSION : {snap['magic']} / {snap['version']} ({ver_tag})\n"
                f"CTRL / OFDM_CTRL: {snap['ctrl']} / {snap['ofdm_ctrl']}\n"
                f"FRAME_CFG / STAT: {snap['ofdm_frame_cfg']} / {snap['ofdm_status']}\n"
                f"------------------------------------------\n"
                f"RX_SAMPLE_CNT   : {snap['rx_sample_cnt']:,} (raw {snap['rx_sample_cnt_raw']:,})\n"
                f"TX_SAMPLE_CNT   : {snap['tx_sample_cnt']:,}\n"
                f"RX / TX PWR_AVG : {snap['rx_pwr_avg']:,} / {snap['tx_pwr_avg']:,}\n"
                f"STF / LTS / HE  : {snap['stf_cnt']:,} / {snap['lts_cnt']:,} / {snap['he_cnt']:,}\n"
                f"OUT_SMP / DUTY  : {snap['out_smp_cnt']:,} ({snap['gate_duty_ratio']:.5f})\n"
                f"LAST_CFO        : {snap['last_cfo_hz']:+.1f} Hz (bam {snap['last_cfo_bam20']})\n"
                f"------------------------------------------\n"
                f"v4.0 L-SIG CNT  : {snap['lsig_cnt']:,}\n"
                f"v4.0 FCS OK/BAD : {snap['fcs_ok_cnt']:,} / {snap['fcs_bad_cnt']:,}\n"
                f"v4.0 LAST_SIG   : {snap['last_sig_hex']} ({sig_rate}, {snap['last_sig_psdu_len']}B, {sig_state})"
            )

        def _poll_ui(self):
            try:
                self._update_csr_tab()
                if self.engine is None:
                    return
                st = self.engine.get_stats(include_dsp=True)

                if args.role in ('rx', 'both'):
                    if self.const_w is not None and st['eq_pts'] is not None:
                        self.const_w.set_snapshot(st['eq_pts'], st['eq_rate_mbps'], st['mean_evm_pct'])
                    if self.ch_spec_w is not None and (st['rx_ch_db'] is not None or st['rx_spec_db'] is not None):
                        self.ch_spec_w.set_snapshot(st['rx_ch_db'], st['rx_spec_db'])
                    if st['last_rx_jpeg'] is not None and st['last_rx_seq'] != self._last_seq_shown:
                        self._last_seq_shown = st['last_rx_seq']
                        self.video_w.set_jpeg(st['last_rx_jpeg'], self._last_seq_shown)
                    self.video_bar_lbl.setText(
                        f"RX 1280x720 | Seq #{self._last_seq_shown} | {st['rx_fps_inst']:.1f} fps | "
                        f"EVM {st['mean_evm_pct']:.1f}% | {st['goodput_mbps']:.2f} Mbps"
                    )
                else:
                    if self.tx_spec_w is not None and st['tx_spec_db'] is not None:
                        self.tx_spec_w.set_spectrum(st['tx_spec_db'])
                    if self.tx_wave_w is not None and st['tx_wave'] is not None:
                        self.tx_wave_w.set_waveform(st['tx_wave'])
                    if st['last_tx_jpeg'] is not None and st['last_tx_seq'] != self._last_seq_shown:
                        self._last_seq_shown = st['last_tx_seq']
                        self.video_w.set_jpeg(st['last_tx_jpeg'], self._last_seq_shown)
                    self.video_bar_lbl.setText(
                        f"TX PREVIEW 1280x720 | Seq #{self._last_seq_shown} | {st['tx_fps_inst']:.1f} fps | "
                        f"{st['rate_mbps']} Mbps | Q={st['jpeg_quality']}"
                    )

                self.stats_lbl.setText(
                    f"Role      : {args.role.upper()} | Elapsed {st['elapsed_s']:.1f}s\n"
                    f"RF / Rate : {args.freq/1e9:.3f} GHz | {st['rate_mbps']} Mbps @ {st['sample_rate_hz']/1e6:.0f} MSPS\n"
                    f"TX Frames : {st['tx_frames']:,} ({st['tx_fps_inst']:.1f} fps | {st['tx_goodput_mbps']:.2f} Mbps)\n"
                    f"RX Frames : {st['rx_frames_ok']:,} ({st['rx_fps_inst']:.1f} fps | drop {st['rx_frames_dropped']})\n"
                    f"GF(256)FEC: {st['rx_fec_recoveries']:,} pkt recoveries\n"
                    f"Pkt OK/Bad: {st['rx_packets_ok']:,} / {st['rx_bad_fcs']:,} (PER {st['per']:.4f})\n"
                    f"EVM / CFO : {st['mean_evm_pct']:.2f}% ({st['mean_evm_db']:.1f} dB) | {st['mean_cfo_hz']:+.1f} Hz\n"
                    f"Decode    : {st['mean_decode_ms']:.3f} ms | RX Goodput {st['goodput_mbps']:.2f} Mbps"
                )

                now = time.monotonic()
                if now - self._last_hb_ts >= 2.0:
                    self._last_hb_ts = now
                    if args.role == 'tx':
                        print(
                            f'[GUI TX] t={st["elapsed_s"]:5.1f}s rate={st["rate_mbps"]}Mbps '
                            f'frames={st["tx_frames"]} ({st["tx_fps_inst"]:.1f} fps) '
                            f'q={st["jpeg_quality"]} atten={st["tx_atten_db"]:.1f}dB '
                            f'goodput={st["tx_goodput_mbps"]:.2f}Mbps',
                            flush=True,
                        )
                    else:
                        print(
                            f'[GUI RX] t={st["elapsed_s"]:5.1f}s rate={st["rate_mbps"]}Mbps '
                            f'rx={st["rx_frames_ok"]} ({st["rx_fps_inst"]:.1f} fps) '
                            f'pkt={st["rx_packets_ok"]}/{st["rx_bad_fcs"]} evm={st["mean_evm_pct"]:.2f}% '
                            f'cfo={st["mean_cfo_hz"]:.1f}Hz goodput={st["goodput_mbps"]:.2f}Mbps',
                            flush=True,
                        )
            except Exception as exc:
                print(f'[UI] poll error: {exc}', file=sys.stderr, flush=True)

        def closeEvent(self, ev):
            try:
                self._closing = True
                self.timer.stop()
                self._ctrl_stop.set()
                if self._ctrl_thread.is_alive():
                    self._ctrl_thread.join(timeout=1.5)
                if self._lifecycle_thread is not None and self._lifecycle_thread.is_alive():
                    self._lifecycle_thread.join(timeout=4.0)
                if self.engine is not None:
                    if self._owns_engine:
                        try:
                            self.engine.stop()
                        except Exception as exc:
                            print(f'[UI] close stop error: {exc}', file=sys.stderr, flush=True)
                    self.engine = None
                self.csr_poller.stop()
            except Exception as exc:
                print(f'[UI] closeEvent error: {exc}', file=sys.stderr, flush=True)
            super().closeEvent(ev)

    win = MainWindow(engine=shared_engine)
    return win, win.start_link


def run_gui(args):
    """Launch PyQt5 multi-tab DSP/FPGA inspector GUI for 720p Hybrid OFDM OTA."""
    from PyQt5 import QtWidgets

    app = QtWidgets.QApplication(sys.argv)
    win, _start_fn = create_ofdm_window(args, shared_engine=None)
    win.show()
    signal.signal(signal.SIGINT, lambda *_: win.close())
    sys.exit(app.exec_())


def main():
    ap = argparse.ArgumentParser(description='720p MJPEG live video over 2-board OFDM link.')
    ap.add_argument('--role', choices=['both', 'tx', 'rx'], default='both')
    ap.add_argument('--tx-ip', default=link.DEFAULT_TX_IP)
    ap.add_argument('--rx-ip', default=link.DEFAULT_RX_IP)
    ap.add_argument('--sample-rate', type=int, default=20_000_000, choices=[10_000_000, 20_000_000])
    ap.add_argument('--freq', type=float, default=2.495e9)
    ap.add_argument('--rate', type=int, default=24, choices=phy.ALL_RATES)
    ap.add_argument('--tx-atten', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--gain-mode', choices=['manual', 'slow_attack'], default='manual')
    ap.add_argument('--video-file', default=DEFAULT_VIDEO)
    ap.add_argument('--fps', type=float, default=13.5)
    ap.add_argument('--quality', type=int, default=80)
    ap.add_argument('--fec-ratio', type=float, default=DEFAULT_FEC_RATIO)
    ap.add_argument('--duration', type=float, default=15.0)
    ap.add_argument('--headless', action='store_true')
    ap.add_argument('--no-autostart', action='store_true')
    ap.add_argument('--gui-smoke-seconds', type=float, default=0.0)
    ap.add_argument('--udp-rx-port', type=int, default=None,
                    help='Bind UDP port for OVID PSDUs from pluto_ofdm_rx_daemon (no host RX libiio buffer)')
    ap.add_argument('--metrics-json', default='projects/ofdm-link/results/ofdm-ota/live-video-720p-metrics.json')
    ap.add_argument('--save-png', '--save-frame', dest='save_png',
                    default='projects/ofdm-link/results/ofdm-ota/live-video-720p-frame.png')
    args = ap.parse_args()

    if args.headless:
        run_headless(args)
    else:
        run_gui(args)


if __name__ == '__main__':
    main()
