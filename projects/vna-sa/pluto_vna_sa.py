#!/usr/bin/env python3
"""Standalone PlutoSky 7020 Spectrum Analyzer & 2R2T Vector Network Analyzer.

Runs over Gigabit Ethernet (libiio) on stock PlutoSky vendor firmware v0.38
using one PlutoSky 7020 board (RX1 + RX2 + TX1) as either:
  - `sa` : 70 MHz - 6 GHz Spectrum Analyzer (real-time Low-IF or stitched wideband sweep)
  - `s21`: 2-Port Vector Transmission (S21 Gain / Phase / Group Delay via 2R2T V_RX2/V_RX1)
  - `s11`: 1-Port Vector Reflection (S11 Return Loss / VSWR / Smith Chart Z with 3-term SOL cal)

Includes --simulate for offline verification without hardware connected.
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import json
import math
import os
import random
import re
import signal
import socket
import stat
import subprocess
import struct
import sys
import threading
import time
import zlib
from pathlib import Path

import numpy as np

RF_SAMPLE_RATE = 2_400_000  # Above stock AD9361 2.083334 MSPS floor without FIR tables
VNA_STIM_IF_HZ = 100_000.0  # Desired stimulus sits at +100 kHz in RX1/RX2 baseband
VNA_TX_NCO_HZ = -250_000.0  # TXLO = f + 250 kHz, TX NCO = -250 kHz -> tone at f, LO leak +250 kHz away
SA_LOW_IF_OFFSET_HZ = 650_000.0  # Places AD9361 DC spike outside +/-500 kHz spans while staying inside 1.8 MHz BW
DEFAULT_CAL_OFFSET_DB = 1.0  # Nominal AD9361 0 dBFS SMA reference at 0 dB RX gain


def ip_from_env(ip_var: str, uri_var: str, fallback: str) -> str:
    """Resolve board IP from environment without hardcoding inside scripts."""
    val = os.environ.get(ip_var, '').strip()
    if val:
        return val[3:] if val.startswith('ip:') else val
    uri = os.environ.get(uri_var, '').strip()
    if uri:
        return uri[3:] if uri.startswith('ip:') else uri
    return fallback


def resolve_board_uri(board: str, explicit_uri: str = '') -> str:
    """Resolve target PlutoSky libiio URI from --uri or --board {rx,tx}."""
    if explicit_uri:
        return explicit_uri if ':' in explicit_uri else f'ip:{explicit_uri}'
    if board == 'tx':
        ip = ip_from_env('TX_IP', 'TX_URI', '192.168.5.201')
    else:
        ip = ip_from_env('RX_IP', 'RX_URI', '192.168.5.200')
    return f'ip:{ip}'


def ensure_pl_bypass(uri_or_ip: str, user: str = 'root', password: str | None = None) -> bool:
    """Optionally force custom fpga-platform OFDM slot into raw bypass mode via SSH."""
    ip = uri_or_ip[3:] if uri_or_ip.startswith('ip:') else uri_or_ip
    if ':' in ip:
        return False
    cmd = (
        'mag=$(devmem 0x43C00000 2>/dev/null || echo 0); '
        'case "$mag" in 0x44464531) '
        'devmem 0x43C0000C 32 0x00000083; '
        'devmem 0x43C00050 32 0x00000001; '
        'devmem 0x43C00090 32 0x00000000 2>/dev/null || true;; '
        '*) exit 42;; esac'
    )
    helper = Path(__file__).resolve().parents[1] / 'fpga-platform' / 'scripts' / 'board-ssh.sh'
    env = dict(os.environ, BOARD_IP=ip, BOARD_USER=user, FPGA_SSH_TIMEOUT='4')
    if password is not None:
        env['BOARD_PASS'] = password
    subprocess.run(
        ['bash', str(helper), cmd], env=env, capture_output=True, timeout=6.0, check=True,
    )
    return True



# ---------------------------------------------------------------------------
# Calibration & Touchstone math (pure NumPy, testable offline)
# ---------------------------------------------------------------------------

def solve_sol_error_terms(
    gamma_short: np.ndarray,
    gamma_open: np.ndarray,
    gamma_load: np.ndarray,
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Solve 1-port 3-term SOL Möbius error coefficients `(e00, e11, delta_e)`.

    Error model:
      Gamma_meas = (e00 - delta_e * Gamma_dut) / (1 - e11 * Gamma_dut)
    Ideal standards: Short=-1, Open=+1, Load=0.
    """
    gs = np.asarray(gamma_short, dtype=np.complex128)
    go = np.asarray(gamma_open, dtype=np.complex128)
    gl = np.asarray(gamma_load, dtype=np.complex128)
    denom = go - gs
    denom = np.where(np.abs(denom) < 1e-12, 1e-12 + 0j, denom)
    e00 = gl
    e11 = (go + gs - 2.0 * gl) / denom
    delta_e = (2.0 * go * gs - gl * (go + gs)) / denom
    return e00, e11, delta_e


def apply_sol_calibration(
    gamma_meas: np.ndarray,
    e00: np.ndarray,
    e11: np.ndarray,
    delta_e: np.ndarray,
) -> np.ndarray:
    """Invert 3-term SOL error model to recover true DUT complex reflection Gamma."""
    gm = np.asarray(gamma_meas, dtype=np.complex128)
    num = gm - e00
    den = e11 * gm - delta_e
    den = np.where(np.abs(den) < 1e-12, 1e-12 + 0j, den)
    return num / den


def apply_s21_calibration(
    raw_meas: np.ndarray,
    thru_cal: np.ndarray | None = None,
    iso_cal: np.ndarray | None = None,
    scalar_only: bool = False,
) -> np.ndarray:
    """Apply Thru + Isolation response calibration for S21."""
    rm = np.asarray(raw_meas, dtype=np.complex128)
    if scalar_only:
        mag_m = np.abs(rm)
        if iso_cal is not None:
            mag_m = np.maximum(mag_m - np.abs(np.asarray(iso_cal, dtype=np.complex128)), 1e-9)
        if thru_cal is not None:
            mag_t = np.maximum(np.abs(np.asarray(thru_cal, dtype=np.complex128)), 1e-9)
            mag_m = mag_m / mag_t
        return mag_m.astype(np.complex128)

    iso = np.zeros_like(rm) if iso_cal is None else np.asarray(iso_cal, dtype=np.complex128)
    thru = np.ones_like(rm) if thru_cal is None else np.asarray(thru_cal, dtype=np.complex128)
    den = thru - iso
    den = np.where(np.abs(den) < 1e-12, 1e-12 + 0j, den)
    return (rm - iso) / den


def gamma_to_impedance(gamma: np.ndarray, z0: float = 50.0) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Convert complex reflection Gamma -> `(Z_complex, vswr, return_loss_db)`."""
    g = np.asarray(gamma, dtype=np.complex128)
    one_minus = 1.0 - g
    one_minus = np.where(np.abs(one_minus) < 1e-9, 1e-9 + 0j, one_minus)
    z = float(z0) * (1.0 + g) / one_minus
    mag = np.abs(g)
    vswr = (1.0 + mag) / np.maximum(1.0 - mag, 1e-4)
    rl_db = 20.0 * np.log10(np.maximum(mag, 1e-9))
    return z, vswr, rl_db


def write_touchstone(
    path: str | Path,
    freqs_hz: np.ndarray,
    s11: np.ndarray | None = None,
    s21: np.ndarray | None = None,
):
    """Export Touchstone v1.1 (`# Hz S RI R 50`) `.s1p` or `.s2p` file."""
    out = Path(path)
    out.parent.mkdir(parents=True, exist_ok=True)
    f = np.asarray(freqs_hz, dtype=np.float64)
    is_s2p = (s21 is not None) or (out.suffix.lower() == '.s2p')
    if s11 is None and s21 is None:
        raise ValueError('A measured S11 or S21 trace is required')
    header = '! PlutoSky 7020 VNA export'
    if is_s2p:
        missing = [name for name, data in (('S11', s11), ('S21', s21)) if data is None]
        missing.extend(['S12', 'S22'])
        header += ' | Unmeasured zero placeholders for ' + ', '.join(missing)
    lines = [header, '# Hz S RI R 50']
    if not is_s2p:
        g = np.zeros(len(f), dtype=np.complex128) if s11 is None else np.asarray(s11, dtype=np.complex128)
        for fi, gi in zip(f, g):
            lines.append(f'{fi:.1f} {gi.real:.8e} {gi.imag:.8e}')
    else:
        g11 = np.zeros(len(f), dtype=np.complex128) if s11 is None else np.asarray(s11, dtype=np.complex128)
        g21 = np.zeros(len(f), dtype=np.complex128) if s21 is None else np.asarray(s21, dtype=np.complex128)
        for fi, a11, a21 in zip(f, g11, g21):
            lines.append(
                f'{fi:.1f} {a11.real:.8e} {a11.imag:.8e} '
                f'{a21.real:.8e} {a21.imag:.8e} 0.0 0.0 0.0 0.0'
            )
    out.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def save_calibration_file(path: str | Path, cal_data: dict):
    """Serialize complex calibration arrays as JSON."""
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    ser = {'freqs_hz': [float(x) for x in cal_data.get('freqs_hz', [])]}
    for key in ('thru', 'iso', 'short', 'open', 'load'):
        if key in cal_data and cal_data[key] is not None:
            arr = np.asarray(cal_data[key], dtype=np.complex128)
            ser[key] = [[float(z.real), float(z.imag)] for z in arr]
    p.write_text(json.dumps(ser, indent=2) + '\n', encoding='utf-8')


def load_calibration_file(path: str | Path) -> dict:
    """Load complex calibration arrays from JSON."""
    raw = json.loads(Path(path).read_text(encoding='utf-8'))
    out = {'freqs_hz': np.array(raw.get('freqs_hz', []), dtype=np.float64)}
    for key in ('thru', 'iso', 'short', 'open', 'load'):
        if key in raw:
            pairs = raw[key]
            out[key] = np.array([complex(a, b) for a, b in pairs], dtype=np.complex128)
    return out


# ---------------------------------------------------------------------------
# Hardware libiio driver & coherent tone / wideband FFT capture
# ---------------------------------------------------------------------------

class _LibIIO:
    def __init__(self):
        lib_path = ctypes.util.find_library('iio') or 'libiio.so.0'
        try:
            self.lib = ctypes.CDLL(lib_path)
        except OSError:
            self.lib = ctypes.CDLL('libiio.so')

        vp = ctypes.c_void_p
        cp = ctypes.c_char_p
        self.lib.iio_create_context_from_uri.argtypes = [cp]
        self.lib.iio_create_context_from_uri.restype = vp
        self.lib.iio_context_destroy.argtypes = [vp]
        self.lib.iio_context_destroy.restype = None
        self.lib.iio_context_set_timeout.argtypes = [vp, ctypes.c_uint]
        self.lib.iio_context_set_timeout.restype = ctypes.c_int
        self.lib.iio_context_find_device.argtypes = [vp, cp]
        self.lib.iio_context_find_device.restype = vp
        self.lib.iio_device_find_channel.argtypes = [vp, cp, ctypes.c_bool]
        self.lib.iio_device_find_channel.restype = vp
        self.lib.iio_channel_attr_write.argtypes = [vp, cp, cp]
        self.lib.iio_channel_attr_write.restype = ctypes.c_ssize_t
        self.lib.iio_channel_attr_write_longlong.argtypes = [vp, cp, ctypes.c_longlong]
        self.lib.iio_channel_attr_write_longlong.restype = ctypes.c_int
        self.lib.iio_channel_attr_write_bool.argtypes = [vp, cp, ctypes.c_bool]
        self.lib.iio_channel_attr_write_bool.restype = ctypes.c_int
        self.lib.iio_channel_attr_write_double.argtypes = [vp, cp, ctypes.c_double]
        self.lib.iio_channel_attr_write_double.restype = ctypes.c_int
        self.lib.iio_channel_enable.argtypes = [vp]
        self.lib.iio_channel_enable.restype = None
        self.lib.iio_channel_disable.argtypes = [vp]
        self.lib.iio_channel_disable.restype = None
        self.lib.iio_device_set_kernel_buffers_count.argtypes = [vp, ctypes.c_uint]
        self.lib.iio_device_set_kernel_buffers_count.restype = ctypes.c_int
        self.lib.iio_device_create_buffer.argtypes = [vp, ctypes.c_size_t, ctypes.c_bool]
        self.lib.iio_device_create_buffer.restype = vp
        self.lib.iio_buffer_destroy.argtypes = [vp]
        self.lib.iio_buffer_destroy.restype = None
        self.lib.iio_buffer_refill.argtypes = [vp]
        self.lib.iio_buffer_refill.restype = ctypes.c_ssize_t
        self.lib.iio_buffer_push.argtypes = [vp]
        self.lib.iio_buffer_push.restype = ctypes.c_ssize_t
        self.lib.iio_buffer_start.argtypes = [vp]
        self.lib.iio_buffer_start.restype = vp
        self.lib.iio_buffer_step.argtypes = [vp]
        self.lib.iio_buffer_step.restype = ctypes.c_ssize_t
        self.lib.iio_buffer_cancel.argtypes = [vp]
        self.lib.iio_buffer_cancel.restype = None
        self.lib.iio_channel_attr_read.argtypes = [vp, cp, cp, ctypes.c_size_t]
        self.lib.iio_channel_attr_read.restype = ctypes.c_ssize_t


_IIO = None
_IIO_LOCK = threading.Lock()


def get_libiio() -> _LibIIO:
    global _IIO
    if _IIO is None:
        with _IIO_LOCK:
            if _IIO is None:
                _IIO = _LibIIO()
    return _IIO


def _chk(rc: int, what: str):
    if rc < 0:
        raise RuntimeError(f'libiio {what} failed (rc={rc})')


def rx_stream_channels(two_rx: bool, rx_sel: int) -> list[bytes]:
    """cf-ad9361-lpc channels to enable for the selected RX path."""
    if two_rx:
        return [b'voltage0', b'voltage1', b'voltage2', b'voltage3']
    return [b'voltage0', b'voltage1'] if int(rx_sel) == 1 else [b'voltage2', b'voltage3']


class PlutoInstrumentDevice:
    """Single-board PlutoSky 7020 AD9361 2R2T instrument controller over libiio."""

    def __init__(
        self,
        uri: str,
        two_rx: bool = True,
        enable_tx: bool = True,
        rx_gain_db: float = 35.0,
        tx_atten_db: float = 30.0,
        sample_rate: int = RF_SAMPLE_RATE,
        rx_buf_samples: int = 4096,
        timeout_ms: int = 4000,
        tx2: bool = False,
        rx_sel: int = 1,
        passive: bool = False,
    ):
        self.uri = str(uri)
        self.two_rx = bool(two_rx)
        self.rx_sel = int(rx_sel) if int(rx_sel) in (1, 2) else 1
        self.passive = bool(passive)
        self.enable_tx = False if self.passive else bool(enable_tx)
        self.tx2 = bool(tx2)
        self.sample_rate = int(sample_rate)
        self.rx_gain_db = float(rx_gain_db)
        self.tx_atten_db = abs(float(tx_atten_db))
        self.rx_buf_samples = int(rx_buf_samples)
        self._lock = threading.Lock()

        lib = get_libiio().lib
        self.ctx = lib.iio_create_context_from_uri(self.uri.encode())
        if not self.ctx:
            raise RuntimeError(f'Failed to connect to PlutoSky at {self.uri}')

        self.rx_buf = None
        self.tx_buf = None
        try:
            lib.iio_context_set_timeout(self.ctx, int(timeout_ms))
            phy = lib.iio_context_find_device(self.ctx, b'ad9361-phy')
            if not phy:
                raise RuntimeError('ad9361-phy not found')
            self._rx0 = lib.iio_device_find_channel(phy, b'voltage0', False)
            self._rx1 = lib.iio_device_find_channel(phy, b'voltage1', False)
            self._tx0 = lib.iio_device_find_channel(phy, b'voltage0', True)
            self._tx1 = lib.iio_device_find_channel(phy, b'voltage1', True)
            self._rx_lo = lib.iio_device_find_channel(phy, b'altvoltage0', True)
            self._tx_lo = lib.iio_device_find_channel(phy, b'altvoltage1', True)
            if not self._rx_lo or not self._tx_lo:
                raise RuntimeError('ad9361-phy RX_LO/TX_LO channels not found')

            self.rx_gain_max = 73.0
            rx_ch = self._rx0 if self.rx_sel == 1 else self._rx1
            gbuf = ctypes.create_string_buffer(64)
            if lib.iio_channel_attr_read(rx_ch, b'hardwaregain_available', gbuf, 64) > 0:
                try:
                    self.rx_gain_max = float(gbuf.value.decode().split()[-1])
                except (ValueError, IndexError):
                    pass

            if self.passive:
                def _read_attr(ch, attr: bytes) -> str:
                    abuf = ctypes.create_string_buffer(64)
                    rc_rd = lib.iio_channel_attr_read(ch, attr, abuf, 64)
                    if rc_rd <= 0:
                        raise RuntimeError(f'Failed to read {attr.decode()} in passive mode (rc={rc_rd})')
                    return abuf.value.decode().strip()

                self.sample_rate = int(round(float(_read_attr(rx_ch, b'sampling_frequency'))))
                self._rx_lo_hz = int(round(float(_read_attr(self._rx_lo, b'frequency'))))
                self.rx_gain_db = float(_read_attr(rx_ch, b'hardwaregain').split()[0])
            else:
                lib.iio_channel_attr_write_bool(rx_ch, b'filter_fir_en', False)
                lib.iio_channel_attr_write_bool(self._tx0, b'filter_fir_en', False)
                _chk(lib.iio_channel_attr_write_longlong(rx_ch, b'sampling_frequency', self.sample_rate), 'rx fs')
                _chk(lib.iio_channel_attr_write_longlong(self._tx0, b'sampling_frequency', self.sample_rate), 'tx fs')
                _chk(lib.iio_channel_attr_write_longlong(rx_ch, b'rf_bandwidth', 1_800_000), 'rx rf_bw')
                _chk(lib.iio_channel_attr_write_longlong(self._tx0, b'rf_bandwidth', 1_800_000), 'tx rf_bw')

                self.set_rx_gain(self.rx_gain_db)
                if self._tx1:
                    lib.iio_channel_attr_write_double(self._tx1, b'hardwaregain', -self.tx_atten_db if self.tx2 else -89.75)
                self.set_tx_atten(self.tx_atten_db if self.enable_tx else 89.75)

            rx_dev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-lpc')
            if not rx_dev:
                raise RuntimeError('cf-ad9361-lpc not found')
            ch_names = rx_stream_channels(self.two_rx, self.rx_sel)
            for idx, nm in enumerate((b'voltage0', b'voltage1', b'voltage2', b'voltage3')):
                ch = lib.iio_device_find_channel(rx_dev, nm, False)
                if ch:
                    if nm in ch_names:
                        lib.iio_channel_enable(ch)
                    else:
                        lib.iio_channel_disable(ch)
                elif idx < len(ch_names):
                    raise RuntimeError(f'Missing {nm.decode()} on cf-ad9361-lpc')

            lib.iio_device_set_kernel_buffers_count(rx_dev, 2)
            self.rx_buf = lib.iio_device_create_buffer(rx_dev, self.rx_buf_samples, False)
            if not self.rx_buf:
                raise RuntimeError('Failed to create RX IIO buffer (another process/IIO client may hold the buffer -EBUSY)')

            if self.enable_tx:
                tx_dev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-dds-core-lpc')
                if not tx_dev:
                    raise RuntimeError('cf-ad9361-dds-core-lpc not found')
                tx_cols = 4 if self.tx2 else 2
                for idx in range(4):
                    ch = lib.iio_device_find_channel(tx_dev, f'voltage{idx}'.encode(), True)
                    if ch:
                        if idx < tx_cols:
                            lib.iio_channel_enable(ch)
                        else:
                            lib.iio_channel_disable(ch)
                n_tx = 2400  # Exact 250 cycles of -250 kHz @ 2.4 MSPS
                self.tx_buf = lib.iio_device_create_buffer(tx_dev, n_tx, True)
                if not self.tx_buf:
                    raise RuntimeError('Failed to create cyclic TX IIO buffer (another process/IIO client may hold the buffer -EBUSY)')
                t = np.arange(n_tx, dtype=np.float64) / float(self.sample_rate)
                tone = 0.70 * np.exp(1j * 2.0 * np.pi * VNA_TX_NCO_HZ * t)
                ptr = lib.iio_buffer_start(self.tx_buf)
                arr_t = ctypes.c_int16 * (n_tx * tx_cols)
                tx_view = np.ctypeslib.as_array(arr_t.from_address(ptr)).reshape(n_tx, tx_cols)
                i12 = np.clip(np.rint(tone.real * 2047.0), -2047, 2047).astype(np.int16) << 4
                q12 = np.clip(np.rint(tone.imag * 2047.0), -2047, 2047).astype(np.int16) << 4
                tx_view[:, 0] = i12
                tx_view[:, 1] = q12
                if self.tx2:
                    tx_view[:, 2] = i12
                    tx_view[:, 3] = q12
                _chk(lib.iio_buffer_push(self.tx_buf), 'cyclic tx push')
        except Exception:
            self.close()
            raise

    def set_rx_gain(self, rx_gain_db: float):
        if self.passive:
            return
        with self._lock:
            self.rx_gain_db = min(getattr(self, 'rx_gain_max', 73.0), max(-3.0, float(rx_gain_db)))
            lib = get_libiio().lib
            for ch in (self._rx0, self._rx1):
                if ch:
                    lib.iio_channel_attr_write(ch, b'gain_control_mode', b'manual')
                    lib.iio_channel_attr_write_double(ch, b'hardwaregain', self.rx_gain_db)

    def set_tx_atten(self, tx_atten_db: float):
        if self.passive:
            return
        with self._lock:
            self.tx_atten_db = min(89.75, max(0.0, abs(float(tx_atten_db))))
            if self._tx0:
                get_libiio().lib.iio_channel_attr_write_double(self._tx0, b'hardwaregain', -self.tx_atten_db)

    def set_rx_lo(self, freq_hz: float) -> bool:
        """Write RX LO only when it changes; returns True if a retune happened."""
        if self.passive:
            return False
        lo = max(70_000_000, min(6_000_000_000, int(round(freq_hz))))
        if getattr(self, '_rx_lo_hz', None) == lo:
            return False
        _chk(get_libiio().lib.iio_channel_attr_write_longlong(self._rx_lo, b'frequency', lo), 'rx lo')
        self._rx_lo_hz = lo
        return True

    def set_tx_lo(self, freq_hz: float) -> bool:
        if self.passive:
            return False
        lo = max(70_000_000, min(6_000_000_000, int(round(freq_hz))))
        if getattr(self, '_tx_lo_hz', None) == lo:
            return False
        _chk(get_libiio().lib.iio_channel_attr_write_longlong(self._tx_lo, b'frequency', lo), 'tx lo')
        self._tx_lo_hz = lo
        return True

    def read_rx_block(self) -> tuple[np.ndarray, np.ndarray | None]:
        lib = get_libiio().lib
        n_bytes = lib.iio_buffer_refill(self.rx_buf)
        if n_bytes < 0:
            raise RuntimeError(f'iio_buffer_refill failed (rc={n_bytes})')
        ptr = lib.iio_buffer_start(self.rx_buf)
        raw = ctypes.string_at(ptr, int(n_bytes))
        cols = 4 if self.two_rx else 2
        arr = np.frombuffer(raw, dtype='<i2').reshape(-1, cols)
        c0 = (arr[:, 0].astype(np.float32) + 1j * arr[:, 1].astype(np.float32)) / 2048.0
        c1 = ((arr[:, 2].astype(np.float32) + 1j * arr[:, 3].astype(np.float32)) / 2048.0) if self.two_rx else None
        return c0, c1

    def measure_tone_point(self, freq_hz: float, n_avg: int = 2) -> tuple[complex, complex | None, float]:
        """Measure complex RX1/RX2 phasors at stimulus `freq_hz` using heterodyne LO planning."""
        self.set_tx_lo(freq_hz - VNA_TX_NCO_HZ)
        self.set_rx_lo(freq_hz - VNA_STIM_IF_HZ)
        time.sleep(0.004)
        self.read_rx_block()  # Flush stale pre-retune DMA buffer

        n = self.rx_buf_samples
        win = np.hanning(n)
        w_sum = float(np.sum(win))
        t = np.arange(n, dtype=np.float64) / float(self.sample_rate)
        lo_sig = win * np.exp(-1j * 2.0 * np.pi * VNA_STIM_IF_HZ * t) / w_sum
        lo_noise = win * np.exp(-1j * 2.0 * np.pi * 160_000.0 * t) / w_sum

        ratios = []
        v1_mags = []
        v2_samples = []
        noise_pows = []
        for _ in range(max(1, int(n_avg))):
            c0, c1 = self.read_rx_block()
            z0 = complex(np.dot(c0, lo_sig))
            v1_mags.append(abs(z0))
            noise_pows.append(abs(complex(np.dot(c0, lo_noise))) ** 2)
            if c1 is not None:
                z1 = complex(np.dot(c1, lo_sig))
                v2_samples.append(z1)
                if abs(z0) > 1e-9:
                    ratios.append(z1 / z0)

        noise_db = 10.0 * math.log10(max(float(np.mean(noise_pows)), 1e-20))
        if self.two_rx and ratios:
            ratio_mean = complex(np.mean(ratios))
            return ratio_mean, complex(np.mean(np.abs(v2_samples))), noise_db
        return complex(float(np.mean(v1_mags)), 0.0), None, noise_db

    def close(self):
        lib = get_libiio().lib
        if getattr(self, 'tx_buf', None):
            try:
                if self._tx0:
                    lib.iio_channel_attr_write_double(self._tx0, b'hardwaregain', -89.75)
                if self._tx1:
                    lib.iio_channel_attr_write_double(self._tx1, b'hardwaregain', -89.75)
            except Exception:
                pass
            lib.iio_buffer_cancel(self.tx_buf)
            lib.iio_buffer_destroy(self.tx_buf)
            self.tx_buf = None
        if getattr(self, 'rx_buf', None):
            lib.iio_buffer_cancel(self.rx_buf)
            lib.iio_buffer_destroy(self.rx_buf)
            self.rx_buf = None
        if getattr(self, 'ctx', None):
            lib.iio_context_destroy(self.ctx)
            self.ctx = None


# ---------------------------------------------------------------------------
# Simulated RF Channel / DUTs for --simulate and unit tests
# ---------------------------------------------------------------------------

def _rrc_taps(beta: float, span: int, sps: int) -> np.ndarray:
    t = np.arange(-span * sps, span * sps + 1, dtype=np.float64) / sps
    h = np.empty_like(t)
    for i, ti in enumerate(t):
        if ti == 0.0:
            h[i] = 1.0 - beta + 4.0 * beta / math.pi
        elif abs(abs(ti) - 1.0 / (4.0 * beta)) < 1e-9:
            h[i] = (beta / math.sqrt(2.0)) * (
                (1.0 + 2.0 / math.pi) * math.sin(math.pi / (4.0 * beta))
                + (1.0 - 2.0 / math.pi) * math.cos(math.pi / (4.0 * beta))
            )
        else:
            h[i] = (math.sin(math.pi * ti * (1.0 - beta)) + 4.0 * beta * ti * math.cos(math.pi * ti * (1.0 + beta))) / (
                math.pi * ti * (1.0 - (4.0 * beta * ti) ** 2)
            )
    return h / np.sqrt(np.sum(h ** 2))


def _gauss_taps(bt: float, span: int, sps: int) -> np.ndarray:
    t = np.arange(-span * sps, span * sps + 1, dtype=np.float64) / sps
    sigma = math.sqrt(math.log(2.0)) / (2.0 * math.pi * bt)
    g = np.exp(-(t ** 2) / (2.0 * sigma ** 2))
    return g / np.sum(g)


def make_mod_iq(kind: str, n: int, fs: float, sym_rate: float, rng) -> np.ndarray:
    """Unit-average-power complex baseband waveform for SA modulation tests."""
    if kind == 'cw':
        return np.ones(n, dtype=np.complex128)
    if kind in ('bpsk', 'qpsk', 'qam16'):
        sps = max(2, int(round(fs / sym_rate)))
        taps = _rrc_taps(0.35, 6, sps)
        nsym = n // sps + 14
        if kind == 'bpsk':
            sym = rng.choice([-1.0, 1.0], nsym).astype(np.complex128)
        elif kind == 'qpsk':
            sym = (rng.choice([-1.0, 1.0], nsym) + 1j * rng.choice([-1.0, 1.0], nsym)) / math.sqrt(2.0)
        else:
            lv = np.array([-3.0, -1.0, 1.0, 3.0])
            sym = (rng.choice(lv, nsym) + 1j * rng.choice(lv, nsym)) / math.sqrt(10.0)
        up = np.zeros(nsym * sps, dtype=np.complex128)
        up[::sps] = sym
        iq = np.convolve(up, taps, 'same')[:n]
    elif kind == 'ofdm':
        nfft, cp = 128, 32
        used = np.concatenate([np.arange(-26, 0), np.arange(1, 27)]) % nfft
        blocks = []
        total = 0
        while total < n:
            q = (rng.choice([-1.0, 1.0], 52) + 1j * rng.choice([-1.0, 1.0], 52)) / math.sqrt(2.0)
            grid = np.zeros(nfft, dtype=np.complex128)
            grid[used] = q
            sym = np.fft.ifft(grid) * math.sqrt(nfft)
            blk = np.concatenate([sym[-cp:], sym])
            blocks.append(blk)
            total += len(blk)
        iq = np.concatenate(blocks)[:n]
    elif kind == 'fm':
        t = np.arange(n, dtype=np.float64) / fs
        phase = 2.0 * math.pi * (75.0e3 / fs) * np.cumsum(np.sin(2.0 * math.pi * 1.0e3 * t))
        iq = np.exp(1j * phase)
    elif kind == 'gmsk':
        sps = max(2, int(round(fs / sym_rate)))
        nsym = n // sps + 8
        nrz = np.repeat(rng.choice([-1.0, 1.0], nsym), sps)
        f = np.convolve(nrz, _gauss_taps(0.3, 3, sps), 'same')
        iq = np.exp(1j * (math.pi / 2.0) / sps * np.cumsum(f))[:n]
    else:
        raise ValueError(f'unknown modulation: {kind}')
    iq = np.asarray(iq, dtype=np.complex128)[:n]
    return iq / math.sqrt(max(float(np.mean(np.abs(iq) ** 2)), 1e-12))


class SimulatedInstrumentBackend:
    """Offline calibrated RF model for Spectrum Analyzer, S21 BPF, and S11 Antenna+Bridge."""

    def __init__(self, center_hz: float = 433.92e6, rx_gain_db: float = 35.0, cal_offset_db: float = DEFAULT_CAL_OFFSET_DB, seed: int = 2026):
        self.center_hz = float(center_hz)
        self.rx_gain_db = float(rx_gain_db)
        self.cal_offset_db = float(cal_offset_db)
        self.rng = np.random.default_rng(seed)
        self.modulation = 'cw'
        self.sig_dbm = -80.0
        self.sym_rate = 200.0e3
        self.snr_db: float | None = None
        self.noise_bw_hz = float(RF_SAMPLE_RATE)
        self.burst_duty = 1.0
        self.burst_rate_hz = 40.0
        self._sim_t = 0.0

    def sa_capture(self, lo_hz: float, n_samples: int = 4096) -> np.ndarray:
        """Synthesize `self.modulation` at `self.sig_dbm` + noise (thermal NF=4 dB, or set SNR) + DC spike."""
        t = np.arange(n_samples, dtype=np.float64) / float(RF_SAMPLE_RATE)
        f_off = self.center_hz - float(lo_hz)
        sig = np.zeros(n_samples, dtype=np.complex128)
        sig_dbfs = self.sig_dbm + self.rx_gain_db - self.cal_offset_db
        if abs(f_off) < 0.45 * RF_SAMPLE_RATE:
            amp = 10.0 ** (sig_dbfs / 20.0)
            base = make_mod_iq(self.modulation, n_samples, float(RF_SAMPLE_RATE), self.sym_rate, self.rng)
            sig = amp * base * np.exp(1j * 2.0 * np.pi * f_off * t)
            if self.burst_duty < 1.0:
                t_abs = self._sim_t + t
                sig = sig * (((t_abs * self.burst_rate_hz) % 1.0) < self.burst_duty)
        self._sim_t += n_samples / float(RF_SAMPLE_RATE)

        if self.snr_db is None:
            noise_dbm = -174.0 + 10.0 * math.log10(float(RF_SAMPLE_RATE)) + 4.0
        else:
            noise_dbm = self.sig_dbm - self.snr_db + 10.0 * math.log10(float(RF_SAMPLE_RATE) / self.noise_bw_hz)
        noise_dbfs = noise_dbm + self.rx_gain_db - self.cal_offset_db
        n_std = (10.0 ** (noise_dbfs / 20.0)) / math.sqrt(2.0)
        noise = n_std * (self.rng.standard_normal(n_samples) + 1j * self.rng.standard_normal(n_samples))
        dc = (10.0 ** (-75.0 / 20.0)) * (0.7 - 0.5j)
        return (sig + noise + dc).astype(np.complex64)

    def true_s21_dut(self, freqs_hz: np.ndarray) -> np.ndarray:
        """2nd-order coupled bandpass filter centered at mid-span."""
        bw = max(5.0e6, self.center_hz * 0.08)
        x = (freqs_hz - self.center_hz) / (0.5 * bw)
        # Butterworth 2-pole response with realistic transmission line delay (8 ns)
        h = 1.0 / (1.0 - x * x + 1j * math.sqrt(2.0) * x)
        delay = np.exp(-1j * 2.0 * np.pi * freqs_hz * 8.0e-9)
        return (0.94 * h * delay).astype(np.complex128)

    def raw_s21(self, freqs_hz: np.ndarray, state: str = 'dut') -> np.ndarray:
        """Observe S21 through simulated coupler imbalance & isolation leakage."""
        tracking = 0.55 * np.exp(-1j * (0.4 + 2.0 * np.pi * freqs_hz * 12.0e-9))
        leakage = 1e-3 * np.exp(1j * (0.9 + 2.0 * np.pi * freqs_hz * 3.0e-9))
        if state == 'thru':
            s = np.ones_like(freqs_hz, dtype=np.complex128)
        elif state == 'iso':
            s = np.zeros_like(freqs_hz, dtype=np.complex128)
        else:
            s = self.true_s21_dut(freqs_hz)
        return s * tracking + leakage

    def true_s11_dut(self, freqs_hz: np.ndarray) -> np.ndarray:
        """Resonant RLC dipole antenna model centered at `self.center_hz` (Z_res = 48 Ohm)."""
        q_ant = 14.0
        f0 = self.center_hz
        z_r = 48.0
        z_ant = z_r + 1j * z_r * q_ant * (freqs_hz / f0 - f0 / np.maximum(freqs_hz, 1.0))
        return ((z_ant - 50.0) / (z_ant + 50.0)).astype(np.complex128)

    def raw_s11(self, freqs_hz: np.ndarray, state: str = 'dut') -> np.ndarray:
        """Observe S11 through an imperfect directional bridge (22 dB directivity)."""
        e00 = 0.08 * np.exp(1j * (0.4 - 2.0 * np.pi * freqs_hz * 2.0e-9))
        e11 = 0.12 * np.exp(1j * (-0.3 + 2.0 * np.pi * freqs_hz * 1.5e-9))
        t_track = 0.48 * np.exp(1j * (0.7 - 2.0 * np.pi * freqs_hz * 10.0e-9))
        if state == 'short':
            g = -np.ones_like(freqs_hz, dtype=np.complex128)
        elif state == 'open':
            g = np.ones_like(freqs_hz, dtype=np.complex128)
        elif state == 'load':
            g = np.zeros_like(freqs_hz, dtype=np.complex128)
        else:
            g = self.true_s11_dut(freqs_hz)
        return e00 + (t_track * g) / (1.0 - e11 * g)


# ---------------------------------------------------------------------------
# Instrument measurement engine
# ---------------------------------------------------------------------------

class VnaSaEngine:
    """Thread-safe Spectrum Analyzer & VNA sweep worker."""

    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.mode = args.mode
        self.uri = resolve_board_uri(args.board, args.uri)
        self.rx_gain_db = float(args.rx_gain)
        self.tx_atten_db = float(args.tx_atten)
        self.cal_offset_db = float(args.cal_offset_db)
        self.center_hz = float(args.center_freq)
        self.span_hz = float(args.span)
        self.req_center_hz = self.center_hz
        self.req_span_hz = self.span_hz
        self.pl_cal = load_pl_cal(args.pl_cal) if getattr(args, 'pl_cal', '') else None
        self.start_hz = float(args.start_freq if args.start_freq is not None else max(70e6, self.center_hz - self.span_hz * 0.5))
        self.stop_hz = float(args.stop_freq if args.stop_freq is not None else min(6000e6, self.center_hz + self.span_hz * 0.5))
        self.points = int(args.points)
        self.n_avg = int(args.avg)
        self.ch_bw_hz = float(args.ch_bw)
        self.scalar_rx1 = bool(args.scalar_rx1)
        self.loopback = bool(getattr(args, 'loopback', False))
        if self.loopback:
            self.mode = 's21'
            self.scalar_rx1 = False
        self.source = str(getattr(args, 'source', 'iio'))
        self.sa_rx = int(getattr(args, 'sa_rx', 1))
        self.passive = bool(getattr(args, 'passive', False))
        if self.passive and (self.mode != 'sa' or self.source != 'iio'):
            raise ValueError('--passive requires --mode sa --source iio')
        self.burst_monitor = bool(getattr(args, 'burst_monitor', False))

        self.cal_data: dict = {}
        if args.cal_file and Path(args.cal_file).is_file():
            self.cal_data = load_calibration_file(args.cal_file)

        fft = int(getattr(args, 'fft_size', 4096))
        self.fft_size = fft if fft in (1024, 2048, 4096, 8192) else 4096
        self.max_decay_db = float(getattr(args, 'max_decay', 0.0))
        self.zero_span = bool(getattr(args, 'zero_span', False))
        self.trig_level_db = getattr(args, 'trig_level', None)
        self.trig_edge = getattr(args, 'trig_edge', 'rise')
        self.detector = str(getattr(args, 'detector', 'rms'))
        self.detector_frames = max(1, int(getattr(args, 'detector_frames', 3)))
        self.avg_count = int(getattr(args, 'avg_count', 0))
        self.smooth_bins = int(getattr(args, 'smooth_bins', 1))
        self.pl_fs_in = int(getattr(args, 'pl_fs_in', 61440000))
        self.pl_decim = int(getattr(args, 'pl_decim', 6))
        self._pl_cfg_key = None
        self.dev: PlutoInstrumentDevice | None = None
        self.sim: SimulatedInstrumentBackend | None = None
        if args.simulate:
            sim_center = 0.5 * (self.start_hz + self.stop_hz) if self.mode in ('s21', 's11') else self.center_hz
            self.sim = SimulatedInstrumentBackend(center_hz=sim_center, rx_gain_db=self.rx_gain_db, cal_offset_db=self.cal_offset_db)
            self.sim.modulation = getattr(args, 'sim_mod', 'cw')
            self.sim.burst_duty = min(1.0, max(0.0, float(getattr(args, 'sim_duty', 100.0)) / 100.0))
            self.sim.burst_rate_hz = max(1.0, float(getattr(args, 'sim_rate', 40.0)))
            if getattr(args, 'sim_snr', None) is not None:
                self.sim.snr_db = float(args.sim_snr)
                self.sim.noise_bw_hz = float(args.ch_bw)
            if self.mode == 's21' and not self.loopback and 'thru' not in self.cal_data:
                freqs = np.linspace(self.start_hz, self.stop_hz, self.points)
                self.cal_data = {
                    'freqs_hz': freqs,
                    'thru': self.sim.raw_s21(freqs, 'thru'),
                    'iso': self.sim.raw_s21(freqs, 'iso'),
                }
            elif self.mode == 's11' and not all(k in self.cal_data for k in ('short', 'open', 'load')):
                freqs = np.linspace(self.start_hz, self.stop_hz, self.points)
                self.cal_data = {
                    'freqs_hz': freqs,
                    'short': self.sim.raw_s11(freqs, 'short'),
                    'open': self.sim.raw_s11(freqs, 'open'),
                    'load': self.sim.raw_s11(freqs, 'load'),
                }
        else:
            if args.ensure_pl_bypass:
                ensure_pl_bypass(self.uri)
            self._open_device()
            if self.passive and self.dev is not None:
                self.center_hz = float(self.dev._rx_lo_hz)
                self.rx_gain_db = float(self.dev.rx_gain_db)
                self.span_hz = min(float(self.span_hz), float(self.dev.sample_rate))
                self.req_center_hz = self.center_hz
                self.req_span_hz = self.span_hz
            if self.source == 'pl' and self.dev is not None:
                # The ADI ADC core only streams while an IIO buffer is active;
                # prime it once and keep the context/buffer alive so the PL
                # DDC sees samples even though the host reads frames over UDP.
                try:
                    self.dev.read_rx_block()
                except Exception:
                    pass

        self.pl_reader = None
        if self.source == 'pl' and not args.simulate:
            self.pl_reader = PlSpectrumReader(getattr(args, 'pl_host', '192.168.5.200'), int(getattr(args, 'pl_port', 9902)))
            if getattr(args, 'pl_hold', False):
                self.pl_reader.set_hold(True)
        self._lock = threading.Lock()
        self._io_lock = threading.Lock()
        self._stop = threading.Event()
        self._continuous = True
        self._single_trigger = threading.Event()
        self._single_trigger.set()
        self._thread: threading.Thread | None = None
        self._error: str | None = None
        self._sa_max_hold: np.ndarray | None = None
        self._sa_avg_hold: np.ndarray | None = None
        self._sa_min_hold: np.ndarray | None = None
        self._sa_last_t = time.monotonic()
        self._paused = False
        self._sweep_count = 0
        self._burst_last_t = 0.0
        self._burst_latest: dict = {}
        self._latest: dict = {'mode': self.mode, 'sweeps': 0}

    def _sa_sample_rate(self) -> float:
        if self.passive and self.dev is not None:
            return float(self.dev.sample_rate)
        return float(RF_SAMPLE_RATE)

    def _open_device(self):
        if self.dev is not None:
            self.dev.close()
        two_rx = (self.mode in ('s21', 's11')) and (not self.scalar_rx1)
        enable_tx = self.mode in ('s21', 's11')
        self.dev = PlutoInstrumentDevice(
            uri=self.uri,
            two_rx=two_rx,
            enable_tx=enable_tx,
            rx_gain_db=self.rx_gain_db,
            tx_atten_db=self.tx_atten_db,
            rx_buf_samples=self.fft_size if self.mode == 'sa' else 4096,
            tx2=self.loopback,
            rx_sel=self.sa_rx if self.mode == 'sa' else 1,
            sample_rate=(self.pl_fs_in if self.source == 'pl' else RF_SAMPLE_RATE),
            passive=self.passive,
        )

    def _fft_chunk_dbm(self, iq: np.ndarray, lo_hz: float) -> tuple[np.ndarray, np.ndarray]:
        n = len(iq)
        fs = self._sa_sample_rate()
        win = np.hanning(n)
        norm = float(np.sum(win ** 2) * n)
        spec = np.fft.fftshift(np.fft.fft(iq * win, n=n))
        freqs = np.fft.fftshift(np.fft.fftfreq(n, d=1.0 / fs)) + float(lo_hz)
        pwr_dbfs = 10.0 * np.log10(np.maximum((np.abs(spec) ** 2) / norm, 1e-14))
        pwr_dbm = pwr_dbfs - self.rx_gain_db + self.cal_offset_db
        return freqs, pwr_dbm

    def _sa_result_from_psd(self, f_out, p_out, rbw_hz):
        if self.smooth_bins > 1:
            p_out = smooth_trace(p_out, self.smooth_bins)

        now_hold = time.monotonic()
        if self._sa_max_hold is None or len(self._sa_max_hold) != len(p_out):
            self._sa_max_hold = p_out.copy()
            self._sa_avg_hold = p_out.copy()
            self._sa_min_hold = p_out.copy()
            self._sa_last_t = now_hold
        else:
            dt_hold = max(1e-3, now_hold - self._sa_last_t)
            self._sa_last_t = now_hold
            if self.max_decay_db > 0.0:
                self._sa_max_hold = np.maximum(self._sa_max_hold - self.max_decay_db * dt_hold, p_out)
            else:
                self._sa_max_hold = np.maximum(self._sa_max_hold, p_out)
            alpha = (1.0 / self.avg_count) if self.avg_count > 0 else 0.25
            self._sa_avg_hold = (1.0 - alpha) * self._sa_avg_hold + alpha * p_out
            self._sa_min_hold = np.minimum(self._sa_min_hold, p_out)

        # Burst-aware metrics from the accumulated max-hold trace: intermittent
        # signals show up here even when the per-sweep average lands on noise.
        lin_mh = 10.0 ** (self._sa_max_hold / 10.0)
        dw = np.gradient(f_out) if len(f_out) > 1 else np.ones_like(f_out)
        dw = np.maximum(dw, 0.0)
        noise_bin_mh = float(np.percentile(lin_mh, 10)) if lin_mh.size else 1e-14
        obw_hold_hz = None
        ch_pwr_hold_dbm = None
        if lin_mh.size and float(np.max(lin_mh)) >= 3.0 * max(noise_bin_mh, 1e-14):
            sig_mh = np.maximum(lin_mh - noise_bin_mh, 0.0)
            in_span_mh = np.abs(f_out - self.center_hz) <= 0.5 * self.span_hz
            if np.any(in_span_mh):
                w = sig_mh[in_span_mh] * dw[in_span_mh]
                wsum = float(np.sum(w))
                if wsum > 0.0:
                    csum = np.cumsum(w)
                    f_span = f_out[in_span_mh]
                    lo_i = min(int(np.searchsorted(csum, 0.005 * wsum)), len(f_span) - 1)
                    hi_i = min(int(np.searchsorted(csum, 0.995 * wsum)), len(f_span) - 1)
                    obw_hold_hz = float(abs(f_span[hi_i] - f_span[lo_i]))
            ch_mask_mh = np.abs(f_out - self.center_hz) <= (0.5 * self.ch_bw_hz)
            if np.any(ch_mask_mh):
                ch_pwr_hold_dbm = 10.0 * math.log10(max(float(np.sum(sig_mh[ch_mask_mh])), 1e-15))

        obw_live_hz = None
        lin_live = 10.0 ** (p_out / 10.0)
        noise_live = float(np.percentile(lin_live, 10))
        sig_live = np.maximum(lin_live - noise_live, 0.0)
        in_span_live = np.abs(f_out - self.center_hz) <= 0.5 * self.span_hz
        if np.any(in_span_live):
            wl = sig_live[in_span_live] * dw[in_span_live]
            wlsum = float(np.sum(wl))
            if wlsum > 0.0:
                csum_l = np.cumsum(wl)
                fl = f_out[in_span_live]
                lo_l = min(int(np.searchsorted(csum_l, 0.005 * wlsum)), len(fl) - 1)
                hi_l = min(int(np.searchsorted(csum_l, 0.995 * wlsum)), len(fl) - 1)
                obw_live_hz = float(abs(fl[hi_l] - fl[lo_l]))

        measured = self._sa_max_hold
        acpr_res = acpr(f_out, measured, self.ch_bw_hz, center=self.center_hz, noise_bin_mw=noise_bin_mh)
        bw3_res = bandwidth_at_dbc(f_out, measured, 3.0, center=self.center_hz)
        snr_res = snr_db(f_out, measured, self.ch_bw_hz, center=self.center_hz, noise_bin_mw=noise_bin_mh)
        spur_rows = find_spurs(f_out, measured, float(np.max(measured)), noise_bin_mw=noise_bin_mh, min_dbc=60.0, max_n=10)
        rbw_local = self._sa_sample_rate() / float(self.fft_size) * 1.5
        if obw_hold_hz and obw_hold_hz > 10.0 * rbw_local:
            guard = max(0.5 * obw_hold_hz, 5e3)
            spur_rows = [s for s in spur_rows if abs(s['freq_hz'] - self.center_hz) > guard]

        lin = 10.0 ** (p_out / 10.0)  # Parseval-normalized mW per FFT bin
        ch_mask = np.abs(f_out - self.center_hz) <= (0.5 * self.ch_bw_hz)
        ch_mw = float(np.sum(lin[ch_mask])) if np.any(ch_mask) else 1e-15
        # Censored-exponential fixed point: unbiased noise mean even when a wide
        # modulation fills a large fraction of the span (median/ln2 is not).
        noise_bin_mw = float(np.percentile(lin, 10)) / (-math.log(0.9))
        trunc = (1.0 - 4.0 * math.exp(-3.0)) / (1.0 - math.exp(-3.0))
        for _ in range(6):
            sel = lin[lin < 3.0 * noise_bin_mw]
            if sel.size == 0:
                break
            noise_bin_mw = float(np.mean(sel)) / trunc
        if len(f_out) > 1:
            bin_hz = float(np.median(np.diff(f_out)))
        else:
            bin_hz = self._sa_sample_rate() / float(self.fft_size)
        n_bins_ch = max(1.0, self.ch_bw_hz / max(bin_hz, 1e-9))
        noise_ch_mw = noise_bin_mw * n_bins_ch
        ch_sig_mw = max(ch_mw - noise_ch_mw, ch_mw if ch_mw <= 1.25 * noise_ch_mw else 1e-15)

        ch_pwr_dbm = 10.0 * math.log10(max(ch_sig_mw, 1e-15))
        noise_floor_dbm = 10.0 * math.log10(max(noise_ch_mw, 1e-15))
        cnr_db = 10.0 * math.log10(max(ch_mw - noise_ch_mw, 1e-15) / max(noise_ch_mw, 1e-15))
        pk_idx = int(np.argmax(p_out)) if len(p_out) else 0

        if self.burst_monitor and (self.sim is not None or self.source != 'pl'):
            now = time.monotonic()
            if not self._burst_latest or now - self._burst_last_t >= 0.25:
                self._burst_latest = self._measure_burst_stats()
                self._burst_last_t = now

        self._sweep_count += 1
        return {
            'mode': 'sa',
            'source': self.source,
            'sweeps': self._sweep_count,
            'freqs_hz': f_out,
            'psd_dbm': p_out,
            'max_hold_dbm': self._sa_max_hold.copy(),
            'avg_dbm': self._sa_avg_hold.copy(),
            'min_hold_dbm': self._sa_min_hold.copy(),
            'peak_freq_hz': float(f_out[pk_idx]) if len(f_out) else self.center_hz,
            'peak_dbm': float(p_out[pk_idx]) if len(p_out) else -120.0,
            'ch_pwr_dbm': ch_pwr_dbm,
            'noise_floor_dbm': noise_floor_dbm,
            'cnr_db': cnr_db,
            'rbw_hz': rbw_hz,
            'obw_hold_hz': obw_hold_hz,
            'obw_live_hz': obw_live_hz,
            'ch_pwr_hold_dbm': ch_pwr_hold_dbm,
            'acpr_db': None if acpr_res is None else acpr_res['acpr_db'],
            'acpr_adj_dbm': None if acpr_res is None else acpr_res['adj_dbm'],
            'bw3db_hz': None if bw3_res is None else bw3_res['width_hz'],
            'snr_db': snr_res,
            'spurs': spur_rows,
            **self._burst_latest,
        }

    def _measure_burst_stats(self, blocks: int = 64) -> dict:
        """Envelope statistics of intermittent signals captured at the center LO."""
        n = self.fft_size
        captures = []
        if self.sim is not None:
            self.sim.rx_gain_db = self.rx_gain_db
            self.sim.cal_offset_db = self.cal_offset_db
            for _ in range(blocks):
                captures.append(self.sim.sa_capture(self.center_hz, n))
        else:
            self.dev.set_rx_lo(self.center_hz)
            time.sleep(0.003)
            self.dev.read_rx_block()  # discard stale pre-retune DMA buffer
            for _ in range(blocks):
                iq, _ = self.dev.read_rx_block()
                captures.append(iq)

        sub = max(64, n // 8)
        env = []
        for iq in captures:
            usable = len(iq) // sub * sub
            if usable == 0:
                continue
            x = iq[:usable].reshape(-1, sub)
            env.extend((20.0 * np.log10(np.sqrt(np.mean(np.abs(x) ** 2, axis=1)) + 1e-15)).tolist())
        if not env:
            return {}
        e = np.asarray(env)
        floor_db = float(np.percentile(e, 20))
        peak_db = float(np.percentile(e, 95))
        thr = float(np.median(e)) + max(8.0, 0.4 * (peak_db - float(np.median(e))))

        above = e > thr
        state = False
        up = down = 0
        states = np.zeros_like(above)
        for i, a in enumerate(above):
            if a:
                up += 1
                down = 0
                if up >= 2:
                    state = True
            else:
                down += 1
                up = 0
                if down >= 3:
                    state = False
            states[i] = state

        fs = self._sa_sample_rate()
        duration = len(e) * sub / fs
        edges = np.flatnonzero(states & ~np.r_[False, states[:-1]])
        if len(edges) >= 2:
            rate_hz = 1.0 / float(np.median(np.diff(edges) * sub / fs))
        else:
            rate_hz = len(edges) / duration if duration > 0 else 0.0
        return {
            'burst_duty_pct': 100.0 * float(np.mean(above)),
            'burst_rate_hz': rate_hz,
            'burst_peak_dbm': peak_db - self.rx_gain_db + self.cal_offset_db,
            'burst_floor_dbm': floor_db - self.rx_gain_db + self.cal_offset_db,
        }

    def _pl_tune_and_frame(self, center_hz, wait_s=0.6, tune=True):
        """Retune + configure the daemon for one tile and return a matching frame."""
        if tune:
            if self.dev is not None:
                self.dev.set_rx_lo(center_hz)
            self.pl_reader.configure(center_hz, self.span_hz, self.pl_decim, self.pl_fs_in)
            # AD9361 LO retune + daemon frame commit settle before the first
            # tile frame; require two consecutive frames at the new center so
            # pre-retune FFT data can never be stitched in.
            time.sleep(0.12)
        deadline = time.monotonic() + wait_s + 0.12
        last = None
        matched = 0
        while time.monotonic() < deadline:
            fr = self.pl_reader.read_frame()
            if fr is None:
                if last is not None:
                    break
                continue
            if abs(float(fr['center_hz']) - center_hz) < 1.0:
                last = fr
                matched += 1
                if matched >= 2:
                    return fr
        return last

    def _measure_sa_pl(self) -> dict:
        """PL spectrum: single tile when the span fits, LO-step stitching above it."""
        center = float(getattr(self, 'req_center_hz', self.center_hz))
        span = float(getattr(self, 'req_span_hz', self.span_hz))
        fs_dec = float(self.pl_fs_in) / float(1 << self.pl_decim)
        if span > 1.05 * fs_dec:
            return self._measure_sa_pl_stitched(center, span, fs_dec)

        cfg_key = (int(center), int(span))
        new_cfg = cfg_key != self._pl_cfg_key
        if new_cfg:
            if self.dev is not None and self.dev.set_rx_lo(center):
                time.sleep(0.003)
                try:
                    self.dev.read_rx_block()
                except Exception:
                    pass
            self.pl_reader.configure(center, span, self.pl_decim, self.pl_fs_in)
            self._pl_cfg_key = cfg_key
            time.sleep(0.12)
        frame = None
        if new_cfg:
            for _ in range(2):
                f2 = self.pl_reader.read_frame()
                if f2 is not None and abs(float(f2['center_hz']) - center) < 1.0:
                    frame = f2
        else:
            frame = self.pl_reader.read_frame()
        if frame is None:
            return dict(self._latest) if self._latest else {'mode': 'sa', 'sweeps': self._sweep_count}
        self.center_hz = float(frame['center_hz'])
        self.span_hz = float(frame['span_hz'])
        f_fr = np.asarray(frame['freqs_hz'], dtype=np.float64)
        p_out = apply_pl_cal(f_fr, np.asarray(frame['psd_dbfs'], dtype=np.float64), self.pl_cal) - self.rx_gain_db + self.cal_offset_db
        return self._sa_result_from_psd(f_fr, p_out, float(frame['rbw_hz']))

    def _measure_sa_pl_stitched(self, center, span, fs_dec):
        """Step the AD9361 LO and combine overlapping PL frames into one trace."""
        f_lo = max(70.0e6, center - 0.5 * span)
        f_hi = min(6000.0e6, center + 0.5 * span)
        half_use = 0.38 * fs_dec
        step = 0.70 * fs_dec
        if (f_hi - f_lo) <= 2.0 * half_use:
            tiles = [0.5 * (f_lo + f_hi)]
        else:
            tiles = []
            t = f_lo + half_use
            while t <= f_hi - half_use + 1.0:
                tiles.append(t)
                t += step
            if tiles and (tiles[-1] + half_use) < (f_hi - 1.0):
                tiles.append(f_hi - half_use)
        freqs_all, psd_all = [], []
        rbw = None
        for tc in tiles:
            fr = self._pl_tune_and_frame(tc)
            if fr is None:
                fr = self._pl_tune_and_frame(tc, tune=False, wait_s=0.4)
            if fr is None:
                continue
            if rbw is None:
                rbw = float(fr['rbw_hz'])
            f = np.asarray(fr['freqs_hz'], dtype=np.float64)
            p = apply_pl_cal(f, np.asarray(fr['psd_dbfs'], dtype=np.float64), self.pl_cal) - self.rx_gain_db + self.cal_offset_db
            mask = (np.abs(f - tc) <= half_use) & (f >= f_lo) & (f <= f_hi)
            if np.any(mask):
                freqs_all.append(f[mask])
                psd_all.append(p[mask])
        self._pl_cfg_key = None
        if not freqs_all:
            return dict(self._latest) if self._latest else {'mode': 'sa', 'sweeps': self._sweep_count}
        f = np.concatenate(freqs_all)
        p = np.concatenate(psd_all)
        order = np.argsort(f)
        f, p = f[order], p[order]
        self.center_hz = center
        self.span_hz = span
        return self._sa_result_from_psd(f, p, rbw if rbw else fs_dec / 4096.0)

    def measure_sa_sweep(self) -> dict:
        """Perform either real-time single-LO or stitched wideband SA sweep (or read PL frames)."""
        if self.source == 'pl' and self.pl_reader is not None:
            return self._measure_sa_pl()
        fs = self._sa_sample_rate()
        if self.passive and self.dev is not None:
            lo_hz = float(self.dev._rx_lo_hz)
            self.center_hz = lo_hz
            f_lo = max(lo_hz - 0.5 * fs, self.center_hz - 0.5 * min(self.span_hz, fs))
            f_hi = min(lo_hz + 0.5 * fs, self.center_hz + 0.5 * min(self.span_hz, fs))
            frames = []
            freqs = None
            frames_n = self.detector_frames if self.detector in ('peak', 'avg') else 1
            for _ in range(frames_n):
                iq, _ = self.dev.read_rx_block()
                f_c, p_c = self._fft_chunk_dbm(iq, lo_hz)
                if freqs is None:
                    freqs = f_c
                frames.append(p_c)
            pwr_dbm = combine_detector(frames, self.detector)
            mask = (freqs >= f_lo) & (freqs <= f_hi)
            f_out, p_out = freqs[mask], pwr_dbm[mask]
            rbw_hz = fs / float(self.fft_size) * 1.5
            return self._sa_result_from_psd(f_out, p_out, rbw_hz)

        f_lo = max(70.0e6, self.center_hz - 0.5 * self.span_hz)
        f_hi = min(6000.0e6, self.center_hz + 0.5 * self.span_hz)
        span = max(200e3, f_hi - f_lo)

        if span <= 1_800_000.0:
            # Low-IF dodge of AD9361 DC spike when span <= 1.2 MHz
            lo_hz = self.center_hz - (SA_LOW_IF_OFFSET_HZ if span <= 1_200_000.0 else 0.0)
            if self.sim is None and self.dev.set_rx_lo(lo_hz):
                time.sleep(0.003)
                self.dev.read_rx_block()  # discard stale pre-retune DMA buffer
            frames = []
            freqs = None
            frames_n = self.detector_frames if self.detector in ('peak', 'avg') else 1
            for _ in range(frames_n):
                if self.sim is not None:
                    self.sim.rx_gain_db = self.rx_gain_db
                    self.sim.cal_offset_db = self.cal_offset_db
                    iq = self.sim.sa_capture(lo_hz, self.fft_size)
                else:
                    iq, _ = self.dev.read_rx_block()
                f_c, p_c = self._fft_chunk_dbm(iq, lo_hz)
                if freqs is None:
                    freqs = f_c
                frames.append(p_c)
            pwr_dbm = combine_detector(frames, self.detector)
            mask = (freqs >= f_lo) & (freqs <= f_hi)
            f_out, p_out = freqs[mask], pwr_dbm[mask]
        else:
            step_hz = 1_600_000.0
            # Dither the sweep phase so tile timing does not stay locked to a
            # burst repetition rate (otherwise some tiles always miss bursts).
            if self.burst_monitor and self.sim is None:
                time.sleep(random.uniform(0.0, 0.025))
            los = np.arange(f_lo + step_hz * 0.5, f_hi + step_hz * 0.49, step_hz)
            f_parts, p_parts = [], []
            frames_n = self.detector_frames if self.detector in ('peak', 'avg') else 1
            for lo_c in los:
                if self.sim is None:
                    self.dev.set_rx_lo(float(lo_c))
                    time.sleep(0.002)
                    self.dev.read_rx_block()
                frames = []
                f_c = None
                for _ in range(frames_n):
                    if self.sim is not None:
                        self.sim.rx_gain_db = self.rx_gain_db
                        self.sim.cal_offset_db = self.cal_offset_db
                        iq = self.sim.sa_capture(float(lo_c), self.fft_size)
                    else:
                        iq, _ = self.dev.read_rx_block()
                    fc, pc = self._fft_chunk_dbm(iq, float(lo_c))
                    if f_c is None:
                        f_c = fc
                    frames.append(pc)
                p_c = combine_detector(frames, self.detector)
                # Excise central +/-2 kHz DC spike and keep flat +/-800 kHz subband
                dc_ok = np.abs(f_c - float(lo_c)) > 2_000.0
                keep = dc_ok & (f_c >= float(lo_c) - 0.5 * step_hz) & (f_c <= float(lo_c) + 0.5 * step_hz)
                f_parts.append(f_c[keep])
                p_parts.append(p_c[keep])
            f_out = np.concatenate(f_parts)
            p_out = np.concatenate(p_parts)
            in_span = (f_out >= f_lo) & (f_out <= f_hi)
            f_out, p_out = f_out[in_span], p_out[in_span]

        rbw_hz = self._sa_sample_rate() / float(self.fft_size) * 1.5  # Hann ENBW = 1.5 bins
        return self._sa_result_from_psd(f_out, p_out, rbw_hz)

    def measure_zero_span(self, blocks: int = 256) -> dict:
        """Power-vs-time capture at the center LO with level/edge trigger."""
        n = self.fft_size
        captures = []
        if self.sim is not None:
            self.sim.rx_gain_db = self.rx_gain_db
            self.sim.cal_offset_db = self.cal_offset_db
            for _ in range(blocks):
                captures.append(self.sim.sa_capture(self.center_hz, n))
        else:
            self.dev.set_rx_lo(self.center_hz)
            time.sleep(0.003)
            self.dev.read_rx_block()
            for _ in range(blocks):
                iq, _ = self.dev.read_rx_block()
                captures.append(iq)
        sub = max(64, n // 8)
        env = []
        for iq in captures:
            usable = len(iq) // sub * sub
            if usable == 0:
                continue
            x = iq[:usable].reshape(-1, sub)
            env.extend((20.0 * np.log10(np.sqrt(np.mean(np.abs(x) ** 2, axis=1)) + 1e-15)).tolist())
        if not env:
            return {'mode': 'sa', 'zero_span': True, 'sweeps': self._sweep_count,
                    'time_s': np.zeros(0), 'env_dbm': np.zeros(0)}
        env_db = np.asarray(env, dtype=np.float64) - self.rx_gain_db + self.cal_offset_db
        t = np.arange(len(env_db)) * sub / self._sa_sample_rate()
        thr = float(self.trig_level_db) if self.trig_level_db is not None else 0.5 * (
            float(np.percentile(env_db, 20)) + float(np.percentile(env_db, 95)))
        edges = detect_edges(env_db, thr, self.trig_edge, 2.0)
        trig = int(edges[0]) if edges.size else 0
        lo = max(0, trig - len(env_db) // 4)
        hi = min(len(env_db), trig + len(env_db) // 2)
        sl = slice(lo, hi)
        pulse = pulse_metrics(t[sl], env_db[sl], thr)
        self._sweep_count += 1
        return {
            'mode': 'sa', 'zero_span': True, 'sweeps': self._sweep_count,
            'time_s': t[sl], 'env_dbm': env_db[sl],
            'trigger_s': float(t[trig]) if edges.size else None,
            'trigger_level_dbm': float(thr), 'trigger_edge': self.trig_edge,
            'pulse': pulse,
        }

    def measure_harmonics(self, f0: float, count: int = 5) -> list:
        """Measure the fundamental and harmonics by retuning to k*f0 (hardware only)."""
        if self.mode != 'sa' or self.sim is not None or self.passive:
            return []
        rows = []
        with self._io_lock:
            for k in range(1, int(count) + 1):
                f = float(f0) * k
                if f > 6.0e9:
                    break
                lo = f - 100_000.0
                self.dev.set_rx_lo(lo)
                time.sleep(0.003)
                self.dev.read_rx_block()
                iq, _ = self.dev.read_rx_block()
                freqs, dbm = self._fft_chunk_dbm(iq, lo)
                m = np.abs(freqs - f) <= 50_000.0
                if np.any(m):
                    fm, dm = freqs[m], dbm[m]
                    j = int(np.argmax(dm))
                    rows.append((k, float(fm[j]), float(dm[j])))
                else:
                    j = int(np.argmax(dbm))
                    rows.append((k, float(freqs[j]), float(dbm[j])))
        return rows

    def clear_traces(self):
        with self._io_lock:
            self._sa_max_hold = None
            self._sa_avg_hold = None
            self._sa_min_hold = None

    def set_paused(self, paused: bool):
        self._paused = bool(paused)

    def measure_raw_vna_sweep(self, freqs_hz: np.ndarray, sim_state: str = 'dut') -> tuple[np.ndarray, float]:
        """Sweep TX/RX across `freqs_hz` and return raw complex ratios + median noise floor."""
        if self.sim is not None:
            if self.loopback:
                raw = (10.0 ** (10.0 / 20.0)) * np.exp(1j * 0.9) * np.ones_like(freqs_hz, dtype=np.complex128)
            else:
                raw = self.sim.raw_s21(freqs_hz, sim_state) if self.mode == 's21' else self.sim.raw_s11(freqs_hz, sim_state)
            return raw, -95.0
        vals = []
        noises = []
        for f in freqs_hz:
            if self._stop.is_set():
                break
            r, _, ndb = self.dev.measure_tone_point(float(f), n_avg=self.n_avg)
            vals.append(r)
            noises.append(ndb)
        return np.array(vals, dtype=np.complex128), float(np.median(noises)) if noises else -95.0

    def measure_vna_sweep(self) -> dict:
        """Run S21 or S11 sweep and apply stored Thru/Iso or 3-term SOL calibration."""
        freqs = np.linspace(self.start_hz, self.stop_hz, self.points)
        raw, noise_db = self.measure_raw_vna_sweep(freqs, 'dut')
        if len(raw) != len(freqs):
            return {'mode': self.mode, 'sweeps': self._sweep_count}

        cal_f = self.cal_data.get('freqs_hz')
        cal_match = (cal_f is not None) and (len(cal_f) == len(freqs)) and np.allclose(cal_f, freqs, rtol=0, atol=1e3)
        self._sweep_count += 1

        if self.mode == 's21':
            thru = self.cal_data.get('thru') if (cal_match and not self.loopback) else None
            iso = self.cal_data.get('iso') if (cal_match and not self.loopback) else None
            s21 = apply_s21_calibration(raw, thru_cal=thru, iso_cal=iso, scalar_only=self.scalar_rx1)
            mag_db = 20.0 * np.log10(np.maximum(np.abs(s21), 1e-9))
            phase_deg = np.degrees(np.angle(s21))
            unwrapped = np.unwrap(np.angle(s21))
            df = float(freqs[1] - freqs[0]) if len(freqs) > 1 else 1.0
            gd_ns = -np.gradient(unwrapped, df) / (2.0 * np.pi) * 1e9 if len(freqs) > 2 else np.zeros_like(freqs)
            pk = int(np.argmax(mag_db))
            return {
                'mode': 's21',
                'sweeps': self._sweep_count,
                'calibrated': bool(cal_match and thru is not None),
                'freqs_hz': freqs,
                's21': s21,
                'mag_db': mag_db,
                'phase_deg': phase_deg,
                'group_delay_ns': gd_ns,
                'peak_freq_hz': float(freqs[pk]),
                'peak_db': float(mag_db[pk]),
                'min_db': float(np.min(mag_db)),
                'noise_floor_db': noise_db,
            }

        # mode == 's11'
        sol_ready = cal_match and all(k in self.cal_data for k in ('short', 'open', 'load'))
        if sol_ready:
            e00, e11, delta_e = solve_sol_error_terms(self.cal_data['short'], self.cal_data['open'], self.cal_data['load'])
            gamma = apply_sol_calibration(raw, e00, e11, delta_e)
        else:
            gamma = raw
        z, vswr, rl_db = gamma_to_impedance(gamma, z0=50.0)
        phase_deg = np.degrees(np.angle(gamma))
        best = int(np.argmin(rl_db))
        return {
            'mode': 's11',
            'sweeps': self._sweep_count,
            'calibrated': bool(sol_ready),
            'freqs_hz': freqs,
            's11': gamma,
            'mag_db': rl_db,
            'phase_deg': phase_deg,
            'vswr': vswr,
            'z_complex': z,
            'best_freq_hz': float(freqs[best]),
            'best_rl_db': float(rl_db[best]),
            'best_vswr': float(vswr[best]),
            'best_z_ohm': complex(z[best]),
            'noise_floor_db': noise_db,
        }

    def capture_cal_standard(self, step_name: str, cal_file: str = '') -> dict:
        """Sweep a calibration standard (`thru`, `iso`, `short`, `open`, `load`) and store it."""
        freqs = np.linspace(self.start_hz, self.stop_hz, self.points)
        with self._io_lock:
            raw, _ = self.measure_raw_vna_sweep(freqs, step_name)
            if self.cal_data.get('freqs_hz') is None or len(self.cal_data['freqs_hz']) != len(freqs) or not np.allclose(self.cal_data['freqs_hz'], freqs, rtol=0, atol=1e3):
                self.cal_data = {'freqs_hz': freqs}
            self.cal_data[step_name] = raw
            if cal_file:
                save_calibration_file(cal_file, self.cal_data)
        return self.cal_data

    def step_once(self) -> dict:
        with self._io_lock:
            if self.mode == 'sa':
                res = self.measure_zero_span() if self.zero_span else self.measure_sa_sweep()
            else:
                res = self.measure_vna_sweep()
        self._latest = res
        return res

    def reconfigure(self, mode: str, center_hz: float, span_hz: float, start_hz: float, stop_hz: float, rx_gain_db: float, tx_atten_db: float):
        """Stop the worker, apply new config, reopen hardware, restart. GUI-thread safe."""
        self._stop.set()
        self._single_trigger.set()
        if self._thread is not None:
            self._thread.join(timeout=3.0)
            self._thread = None
        with self._lock:
            self.mode = mode
            self.center_hz = center_hz
            self.span_hz = span_hz
            self.start_hz = start_hz
            self.stop_hz = stop_hz
            self.rx_gain_db = rx_gain_db
            self.tx_atten_db = tx_atten_db
            self._sa_max_hold = None
            self._sa_avg_hold = None
            self._sa_min_hold = None
            self._sa_last_t = time.monotonic()
            self._burst_latest = {}
            self._burst_last_t = 0.0
            if self.dev is not None:
                self._open_device()
            elif self.sim is not None:
                self.sim.rx_gain_db = rx_gain_db
        self._stop.clear()
        self._thread = threading.Thread(target=self._run_loop, daemon=True, name='VnaSaWorker')
        self._thread.start()

    def start(self, continuous: bool = True):
        self._continuous = bool(continuous)
        self._stop.clear()
        self._thread = threading.Thread(target=self._run_loop, daemon=True, name='VnaSaWorker')
        self._thread.start()

    def _run_loop(self):
        try:
            while not self._stop.is_set():
                if self._paused:
                    time.sleep(0.05)
                    continue
                if not self._continuous:
                    if not self._single_trigger.wait(timeout=0.1):
                        continue
                    self._single_trigger.clear()
                self.step_once()
                if self.sim is not None:
                    time.sleep(0.03)
        except Exception as exc:
            self._error = str(exc)

    def snapshot(self) -> dict:
        # _latest is rebound atomically by the worker; no lock needed to read it.
        return dict(self._latest)

    def close(self):
        self._stop.set()
        self._single_trigger.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        if self.dev is not None:
            self.dev.close()
            self.dev = None
        if getattr(self, 'pl_reader', None) is not None:
            self.pl_reader.close()
            self.pl_reader = None


# ---------------------------------------------------------------------------
# PyQt5 GUI (Spectrum Analyzer Waterfall + VNA S21 + Smith Chart S11)
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# GUI data model & chart registry (Qt-free, unit-testable)
# ---------------------------------------------------------------------------

CHARTS = {
    'sa': {
        'spectrum': {'title': 'Spectrum Analyzer PSD', 'kind': 'curve', 'ylim': (-125.0, -10.0)},
        'waterfall': {'title': 'Waterfall', 'kind': 'waterfall'},
        'zero_span_time': {'title': 'Zero Span (Power vs Time)', 'kind': 'time', 'ylim': (-120.0, -10.0), 'x_unit': 'ms'},
    },
    's21': {
        's21_mag': {'title': 'S21 Log Magnitude [dB]', 'kind': 'curve', 'ylim': (-60.0, 10.0)},
        's21_phase': {'title': 'S21 Phase [deg]', 'kind': 'curve', 'ylim': (-185.0, 185.0)},
        's21_gd': {'title': 'S21 Group Delay [ns]', 'kind': 'curve', 'ylim': (-50.0, 500.0)},
    },
    's11': {
        's11_rl': {'title': 'S11 Return Loss [dB]', 'kind': 'curve', 'ylim': (-45.0, 2.0)},
        's11_vswr': {'title': 'VSWR', 'kind': 'curve', 'ylim': (1.0, 10.0)},
        's11_smith': {'title': 'Smith Chart (Z0 = 50 Ohm)', 'kind': 'smith'},
    },
}

DEFAULT_LAYOUTS = {
    'sa': ['spectrum', 'waterfall'],
    's21': ['s21_mag', 's21_phase', 's21_gd'],
    's11': ['s11_rl', 's11_vswr', 's11_smith'],
}

MARKER_COLORS = ('#f87171', '#facc15')

MODE_HELP = {
    'sa': (
        '<h3>Spectrum Analyzer (SA)</h3>'
        '<p>Use SA to <b>listen</b> to any RF signal: OFDM links, FM, CW carriers, spurs.</p>'
        '<ul><li>Connect the signal to <b>RX1</b> (default) or RX2 with <code>--sa-rx 2</code>.</li>'
        '<li>No VNA stimulus is used; TX is muted in this mode.</li>'
        '<li>For bursty links enable <code>--burst-monitor</code> and read the amber max-hold trace.</li>'
        '<li>Channel power / OBW come from <code>--ch-bw</code> and the max-hold spectrum.</li></ul>'
    ),
    's21': (
        '<h3>2-Port S21 VNA</h3>'
        '<p>Use S21 to measure gain, phase and group delay of a <b>2-port DUT</b> '
        '(filter, amplifier, cable). It transmits its own stimulus from TX1; it does <b>not</b> analyze an external transmitter.</p>'
        '<p><b>Vector wiring:</b></p><pre>TX1 \u2192 pad \u2192 splitter \u2192 RX1 (reference)\n'
        '                     \u2514\u2192 DUT \u2192 RX2 (measurement)</pre>'
        '<p>Capture <b>Thru</b> and <b>Iso</b> in the Calibration dialog, then connect the DUT.</p>'
        '<p><b>Scalar:</b> <code>--scalar-rx1</code> with TX1 \u2192 pad \u2192 DUT \u2192 RX1 and a Thru capture.</p>'
    ),
    's11': (
        '<h3>1-Port S11 VNA</h3>'
        '<p>Use S11 to measure antenna/filter <b>impedance, return loss and VSWR</b>.</p>'
        '<p><b>Wiring:</b></p><pre>TX1 \u2192 pad \u2192 directional coupler/bridge\n'
        '               \u251c forward   \u2192 RX1\n'
        '               \u251c reflected \u2192 RX2\n'
        '               \u2514 DUT       \u2192 Short / Open / 50 \u03a9 \u2192 antenna</pre>'
        '<p>Capture <b>Short</b>, <b>Open</b> and <b>Load</b> (SOL), then connect the DUT.</p>'
        '<p>Without a coupler and SOL the trace is raw leakage, not impedance.</p>'
    ),
}


def engine_cal_ready(mode: str, cal_data: dict) -> bool:
    if mode == 's21':
        return 'thru' in cal_data
    if mode == 's11':
        return all(k in cal_data for k in ('short', 'open', 'load'))
    return True


def mode_warning(mode: str, calibrated: bool, loopback: bool = False) -> str:
    if mode == 's21' and not calibrated and not loopback:
        return ('S21 is uncalibrated: wire TX1 \u2192 pad \u2192 splitter \u2192 RX1 ref / DUT \u2192 RX2 '
                'and capture Thru + Iso. Click ? for wiring.')
    if mode == 's11' and not calibrated:
        return ('S11 is uncalibrated: wire a directional coupler/bridge and capture Short/Open/Load. '
                'Raw data is leakage. Click ? for wiring.')
    return ''


# ---------------------------------------------------------------------------
# Spectrum measurement helpers (Qt-free, unit-testable)
# ---------------------------------------------------------------------------

SA_UNITS = ('dBm', 'dBmV', 'dBuV', 'Vrms')
SA_BANDS = (
    ('FM broadcast', 88.0e6, 108.0e6),
    ('2 m ham', 144.0e6, 148.0e6),
    ('70 cm ham', 430.0e6, 440.0e6),
    ('2.4 GHz ISM', 2400.0e6, 2483.5e6),
    ('5 GHz ISM', 5150.0e6, 5850.0e6),
)


def dbm_to_unit(dbm: float, unit: str = 'dBm') -> float:
    if unit == 'dBm':
        return float(dbm)
    vrms = math.sqrt(max(10.0 ** (dbm / 10.0), 1e-30) * 1e-3 * 50.0)
    if unit == 'dBmV':
        return 20.0 * math.log10(max(vrms * 1e3, 1e-15))
    if unit == 'dBuV':
        return 20.0 * math.log10(max(vrms * 1e6, 1e-15))
    if unit == 'Vrms':
        return vrms
    return float(dbm)


def unit_label(unit: str) -> str:
    return 'dB\u00b5V' if unit == 'dBuV' else unit


def _local_peak_indices(y):
    y = np.asarray(y, dtype=np.float64)
    if y.size < 3:
        return np.array([], dtype=int)
    return np.flatnonzero((y[1:-1] > y[:-2]) & (y[1:-1] >= y[2:])) + 1


def marker_search(freqs, dbm, hz=None, kind='peak', direction='right'):
    """Peak/min or next local max/min; returns a frequency in Hz (or None)."""
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    if f.size < 2:
        return None
    if kind == 'peak':
        return float(f[int(np.argmax(y))])
    if kind == 'min':
        return float(f[int(np.argmin(y))])
    idx = int(np.clip(np.searchsorted(f, float(hz)), 0, len(f) - 1))
    if kind == 'max':
        cand = _local_peak_indices(y)
    else:
        cand = np.flatnonzero((y[1:-1] < y[:-2]) & (y[1:-1] <= y[2:])) + 1
    if cand.size == 0:
        return None
    if direction == 'right':
        cand = cand[cand > idx]
        return float(f[cand[0]]) if cand.size else None
    cand = cand[cand < idx]
    return float(f[cand[-1]]) if cand.size else None


def noise_marker_dbmhz(freqs, dbm, hz, rbw_hz):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    if f.size < 2 or rbw_hz <= 0:
        return None
    i = int(np.clip(np.searchsorted(f, float(hz)), 0, len(f) - 1))
    sel = y[max(0, i - 5):min(len(y), i + 6)]
    if sel.size == 0:
        return None
    return 10.0 * math.log10(max(float(np.mean(10.0 ** (sel / 10.0))), 1e-30)) - 10.0 * math.log10(rbw_hz)


def find_spurs(freqs, dbm, peak_dbm, noise_bin_mw=None, min_dbc=60.0, max_n=20):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    if f.size < 5:
        return []
    if noise_bin_mw is None:
        noise_bin_mw = float(np.percentile(10.0 ** (y / 10.0), 10))
    floor_dbm = 10.0 * math.log10(max(noise_bin_mw, 1e-30))
    thr = max(floor_dbm + 6.0, float(peak_dbm) - min_dbc)
    ys = np.convolve(y, np.ones(5, dtype=np.float64) / 5.0, mode='same')
    peaks = _local_peak_indices(ys)
    peaks = peaks[np.argsort(y[peaks])[::-1]] if peaks.size else peaks
    carrier_idx = int(np.argmax(y))
    bin_hz = abs(float(f[1] - f[0])) if f.size > 1 else 0.0
    carrier = float(f[carrier_idx])
    guard = max(10.0 * bin_hz, 5e3)
    out = []
    for j in peaks:
        if j == carrier_idx or y[j] < thr:
            continue
        fj = float(f[j])
        if abs(fj - carrier) < guard:
            continue
        window = y[max(0, j - 20):min(len(y), j + 21)]
        if y[j] - float(np.median(window)) < 6.0:
            continue
        if any(abs(fj - s['freq_hz']) < max(5.0 * bin_hz, 1.0) for s in out):
            continue
        out.append({
            'freq_hz': fj,
            'level_dbm': float(y[j]),
            'dbc': float(peak_dbm - y[j]),
            'delta_hz': fj - carrier,
        })
        if len(out) >= max_n:
            break
    return out


def harmonic_rows(f0, measured):
    """measured: list of (k, freq_hz, dbm) including k=1."""
    fund = next((dbm for k, _f, dbm in measured if k == 1), None)
    rows = []
    for k, freq, dbm in measured:
        rows.append({'k': int(k), 'freq_hz': float(freq), 'level_dbm': float(dbm),
                     'dbc': None if fund is None else float(dbm - fund)})
    thd_db = None
    if fund is not None and len(measured) > 1:
        thd_db = 10.0 * math.log10(max(sum(10.0 ** ((dbm - fund) / 10.0) for k, _f, dbm in measured if k > 1), 1e-30))
    return rows, thd_db


def acpr(freqs, dbm, ch_bw, center=None, spacing=None, noise_bin_mw=None):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    lin = 10.0 ** (y / 10.0)
    if center is None:
        center = float(f[int(np.argmax(y))])
    center = float(center)
    spacing = float(spacing if spacing is not None else 1.5 * ch_bw)

    def band(c):
        m = np.abs(f - c) <= 0.5 * ch_bw
        p = float(np.sum(lin[m])) if np.any(m) else 0.0
        if noise_bin_mw is not None:
            p = max(p - float(noise_bin_mw) * int(np.sum(m)), 0.0)
        return p

    pm = band(center)
    pa = max(band(center - spacing), band(center + spacing))
    if pm <= 0:
        return None
    return {
        'main_dbm': 10.0 * math.log10(pm),
        'adj_dbm': 10.0 * math.log10(max(pa, 1e-30)),
        'acpr_db': 10.0 * math.log10(max(pa, 1e-30) / pm),
    }


def bandwidth_at_dbc(freqs, dbm, dbc=3.0, center=None):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    if f.size < 3:
        return None
    if (f[-1] - f[0]) > 2e6:
        y = smooth_trace(y, 9)
    i = int(np.argmax(y)) if center is None else int(np.clip(np.searchsorted(f, float(center)), 0, len(f) - 1))
    peak = float(y[i])
    thr = peak - float(dbc)
    li = i
    while li > 0 and y[li - 1] >= thr:
        li -= 1
    ri = i
    while ri < len(y) - 1 and y[ri + 1] >= thr:
        ri += 1

    def cross(idx_in, idx_out):
        if idx_out < 0 or idx_out >= len(y):
            return float(f[idx_in])
        y0, y1 = float(y[idx_in]), float(y[idx_out])
        if y1 == y0:
            return float(f[idx_in])
        return float(f[idx_in] + (thr - y0) / (y1 - y0) * (f[idx_out] - f[idx_in]))

    left = cross(li, li - 1) if li > 0 else float(f[0])
    right = cross(ri, ri + 1) if ri < len(y) - 1 else float(f[-1])
    return {'width_hz': right - left, 'low_hz': left, 'high_hz': right, 'peak_dbm': peak}


def snr_db(freqs, dbm, ch_bw, center=None, noise_bin_mw=None):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    lin = 10.0 ** (y / 10.0)
    if noise_bin_mw is None:
        noise_bin_mw = float(np.percentile(lin, 10))
    center = float(center if center is not None else f[int(np.argmax(y))])
    m = np.abs(f - center) <= 0.5 * ch_bw
    if not np.any(m):
        return None
    signal = float(np.sum(lin[m])) - float(noise_bin_mw) * int(np.sum(m))
    noise = float(noise_bin_mw) * int(np.sum(m))
    if noise <= 0:
        return None
    return 10.0 * math.log10(max(signal, 1e-30) / noise)


def trigger_states(env, thr, hyst=1.0):
    e = np.asarray(env, dtype=np.float64)
    state = False
    states = np.zeros(e.size, dtype=bool)
    for i, v in enumerate(e):
        if not state and v > thr + 0.5 * hyst:
            state = True
        elif state and v < thr - 0.5 * hyst:
            state = False
        states[i] = state
    return states


def detect_edges(env, thr, edge='rise', hyst=1.0):
    states = trigger_states(env, thr, hyst)
    if edge == 'fall':
        return np.flatnonzero(~states & np.r_[True, states[:-1]])
    return np.flatnonzero(states & ~np.r_[False, states[:-1]])


def pulse_metrics(time_s, env, thr=None, hyst=1.0):
    t = np.asarray(time_s, dtype=np.float64)
    e = np.asarray(env, dtype=np.float64)
    if t.size < 2 or e.size != t.size:
        return None
    if thr is None:
        thr = 0.5 * (float(np.percentile(e, 20)) + float(np.percentile(e, 95)))
    states = trigger_states(e, thr, hyst)
    rises = np.flatnonzero(states & ~np.r_[False, states[:-1]])
    falls = np.flatnonzero(~states & np.r_[True, states[:-1]])
    widths = []
    for r in rises:
        f_after = falls[falls > r]
        if f_after.size:
            widths.append(float(t[f_after[0]] - t[r]))
    periods = np.diff(t[rises]).astype(float) if rises.size > 1 else np.array([])
    return {
        'threshold_db': float(thr),
        'pulse_width_s': float(np.median(widths)) if widths else None,
        'period_s': float(np.median(periods)) if periods.size else None,
        'duty_pct': 100.0 * float(np.mean(states)),
        'edges': int(rises.size),
    }


def eval_limit_line(freqs, dbm, points):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)
    if f.size < 2 or not points:
        return None
    pts = sorted(points, key=lambda p: float(p[0]))
    pf = np.array([float(p[0]) for p in pts])
    pl = np.array([float(p[1]) for p in pts])
    limit = np.interp(f, pf, pl)
    margin = limit - y
    j = int(np.argmin(margin))
    return {
        'pass': bool(np.all(margin >= 0.0)),
        'worst_margin_db': float(margin[j]),
        'worst_freq_hz': float(f[j]),
        'worst_level_dbm': float(y[j]),
        'limit_dbm': float(limit[j]),
    }


def dbm_to_unit_array(values, unit: str = 'dBm'):
    v = np.asarray(values, dtype=np.float64)
    if unit == 'dBm':
        return v
    vrms = np.sqrt(np.maximum(10.0 ** (v / 10.0) * 1e-3 * 50.0, 1e-30))
    if unit == 'dBmV':
        return 20.0 * np.log10(np.maximum(vrms * 1e3, 1e-15))
    if unit == 'dBuV':
        return 20.0 * np.log10(np.maximum(vrms * 1e6, 1e-15))
    if unit == 'Vrms':
        return vrms
    return v


def imd3_db(freqs, dbm, f1, f2, tol=100e3):
    f = np.asarray(freqs, dtype=np.float64)
    y = np.asarray(dbm, dtype=np.float64)

    def peak(fc):
        m = np.abs(f - float(fc)) <= tol
        return float(np.max(y[m])) if np.any(m) else None

    p1, p2 = peak(f1), peak(f2)
    p3, p4 = peak(2.0 * f1 - f2), peak(2.0 * f2 - f1)
    if None in (p1, p2, p3, p4):
        return None
    carrier = max(p1, p2)
    imd = max(p3, p4)
    return {
        'carrier_dbm': carrier,
        'imd_dbm': imd,
        'imd_dbc': imd - carrier,
        'oip3_dbm': carrier + 0.5 * (carrier - imd),
    }


def sa_reading(snap, unit='dBm', spurs=None, acpr_db=None, bw3db_hz=None, snr=None, noise_dbmhz=None):
    rows = []
    if 'peak_freq_hz' in snap:
        rows.append(f"Strongest {snap['peak_freq_hz']/1e6:.4f} MHz  {dbm_to_unit(snap['peak_dbm'], unit):+.1f} {unit_label(unit)}")
    if snap.get('cnr_db') is not None:
        rows.append(f"C/N {snap['cnr_db']:.1f} dB")
    obw = snap.get('obw_hold_hz') if snap.get('burst_duty_pct') else snap.get('obw_live_hz')
    if obw:
        rows.append(f"OBW99 {obw/1e6:.3f} MHz")
    if bw3db_hz:
        rows.append(f"-3 dB BW {bw3db_hz/1e3:.1f} kHz")
    if acpr_db is not None:
        rows.append(f"ACPR {acpr_db:+.1f} dBc")
    if snr is not None:
        rows.append(f"SNR {snr:.1f} dB")
    if noise_dbmhz is not None:
        rows.append(f"Noise {noise_dbmhz:+.1f} dBm/Hz")
    if spurs:
        worst = min(spurs, key=lambda s: s['dbc'])
        rows.append(f"Spurs {len(spurs)}  worst {worst['dbc']:+.1f} dBc @ {worst['freq_hz']/1e6:.3f} MHz")
    if 'burst_duty_pct' in snap:
        rows.append(f"Burst {snap['burst_duty_pct']:.0f}% @ {snap['burst_rate_hz']:.0f}/s")
    if snap.get('peak_dbm', -200.0) > -5.0:
        rows.append('Hint: level high - add attenuation or lower RX gain.')
    if snap.get('cnr_db', 99.0) < 10.0:
        rows.append('Hint: C/N low - raise RX gain or add a preamp.')
    if snap.get('burst_duty_pct') and snap['burst_duty_pct'] < 50.0:
        rows.append('Hint: bursty signal - read the max-hold trace.')
    return rows


def combine_detector(frames_dbm, mode='rms'):
    """Combine per-frame PSDs into one trace: rms/sample=last, peak=max, avg=mean power."""
    if not frames_dbm:
        return None
    lin = [10.0 ** (np.asarray(f, dtype=np.float64) / 10.0) for f in frames_dbm]
    if mode == 'peak':
        out = np.max(np.stack(lin), axis=0)
    elif mode == 'avg':
        out = np.mean(np.stack(lin), axis=0)
    else:
        out = lin[-1]
    return 10.0 * np.log10(np.maximum(out, 1e-30))


def smooth_trace(values, bins):
    """VBW-style moving average over an odd number of bins (edge-padded)."""
    v = np.asarray(values, dtype=np.float64)
    n = max(1, int(bins))
    if n <= 1 or v.size < n:
        return v
    if n % 2 == 0:
        n += 1
    pad = n // 2
    vp = np.pad(v, (pad, pad), mode='edge')
    return np.convolve(vp, np.ones(n, dtype=np.float64) / n, mode='valid')


PL_FRAME_MAGIC = 0x53414646
PL_FRAME_VERSION = 1
PL_HEADER_WORDS = 16
PL_DETECTORS = ('rms', 'peak', 'avg', 'sample')


def pack_pl_frame(seq, bins_dbfs, fs_dec, rbw_hz, center_hz, span_hz, detector='rms',
                  peak_bin=0, peak_level_db=0.0, trigger_ts=0, drops=0, flags=0,
                  time_step_ns=0):
    """Pack one `sa_fft` spectrum frame: 16 u32 header words + N int16 0.01 dB bins."""
    bins = np.rint(np.asarray(bins_dbfs, dtype=np.float64) * 100.0).astype('<i2')
    n_used = int(bins.size)
    det_i = PL_DETECTORS.index(detector) if detector in PL_DETECTORS else 0
    crc = zlib.crc32(bins.tobytes()) & 0xFFFFFFFF
    header = struct.pack(
        '<16I',
        PL_FRAME_MAGIC,
        (PL_FRAME_VERSION << 16) | PL_HEADER_WORDS,
        int(seq) & 0xFFFFFFFF,
        n_used,
        n_used,
        int(fs_dec) & 0xFFFFFFFF,
        int(rbw_hz) & 0xFFFFFFFF,
        int(center_hz) & 0xFFFFFFFF,
        (int(center_hz) >> 32) & 0xFFFFFFFF,
        int(span_hz) & 0xFFFFFFFF,
        ((det_i & 0xF) << 8) | (flags & 0xFF),
        (int(round(peak_level_db * 100.0)) & 0xFFFF) | ((int(peak_bin) & 0xFFFF) << 16),
        int(trigger_ts) & 0xFFFFFFFF,
        int(drops) & 0xFFFFFFFF,
        crc,
        int(time_step_ns) & 0xFFFFFFFF,
    )
    return header + bins.tobytes()


def load_pl_cal(path):
    """Load a frequency-dependent PL calibration file: {"freqs_hz": [...], "offset_db": [...]}
    or [[freq_hz, offset_db], ...]. Returns (freqs, offsets) arrays or None."""
    try:
        with open(path, 'r', encoding='utf-8') as fh:
            data = json.load(fh)
    except Exception:
        return None
    if isinstance(data, dict):
        fr, off = data.get('freqs_hz'), data.get('offset_db')
    elif isinstance(data, list):
        fr = [row[0] for row in data if len(row) >= 2]
        off = [row[1] for row in data if len(row) >= 2]
    else:
        return None
    if not fr or not off or len(fr) != len(off):
        return None
    return np.asarray(fr, dtype=np.float64), np.asarray(off, dtype=np.float64)


def apply_pl_cal(freqs_hz, psd, cal):
    if cal is None:
        return psd
    fr, off = cal
    order = np.argsort(fr)
    return np.asarray(psd, dtype=np.float64) + np.interp(
        np.asarray(freqs_hz, dtype=np.float64), fr[order], off[order])


def parse_pl_frame(payload):
    """Parse/validate one `sa_fft` frame; returns a dict or None on magic/CRC/size errors."""
    if payload is None or len(payload) < PL_HEADER_WORDS * 4:
        return None
    words = struct.unpack('<16I', payload[:PL_HEADER_WORDS * 4])
    if words[0] != PL_FRAME_MAGIC:
        return None
    version = words[1] >> 16
    hdr_words = words[1] & 0xFFFF
    if version != PL_FRAME_VERSION or hdr_words != PL_HEADER_WORDS:
        return None
    seq, n_fft, n_used, fs_dec, rbw_hz = words[2:7]
    center_hz = (words[8] << 32) | words[7]
    span_hz = words[9]
    det_i = (words[10] >> 8) & 0xF
    _pk = words[11] & 0xFFFF
    peak_level_db = (_pk - 65536 if _pk >= 32768 else _pk) / 100.0
    peak_bin = (words[11] >> 16) & 0xFFFF
    trigger_ts, drops, crc = words[12], words[13], words[14]
    need = hdr_words * 4 + n_used * 2
    if n_used == 0 or len(payload) < need:
        return None
    raw_bins = payload[hdr_words * 4:need]
    if zlib.crc32(raw_bins) & 0xFFFFFFFF != crc:
        return None
    bins = np.frombuffer(raw_bins, dtype='<i2').astype(np.float64) / 100.0
    flags = words[10] & 0xFF
    hash = words[15]
    zero_span = bool(flags & 1)
    if not zero_span and fs_dec and n_used:
        # The wire rbw field is an integer; restore the exact fs_dec/N spacing
        # when it matches the rounded value (PL frames always do).
        exact_rbw = float(fs_dec) / float(n_used)
        if abs(float(rbw_hz) - exact_rbw) < 1.0:
            rbw_hz = exact_rbw
    out = {
        'seq': seq, 'n_fft': n_fft, 'n_used': n_used, 'fs_dec': fs_dec,
        'rbw_hz': float(rbw_hz), 'center_hz': float(center_hz), 'span_hz': float(span_hz),
        'detector': PL_DETECTORS[det_i] if det_i < len(PL_DETECTORS) else 'rms',
        'peak_bin': peak_bin, 'peak_level_db': peak_level_db,
        'trigger_ts': trigger_ts, 'drops': drops, 'flags': flags,
        'zero_span': zero_span, 'time_step_ns': hash,
        'psd_dbfs': bins,
    }
    if zero_span:
        step_s = hash * 1e-9 if hash else (1.0 / float(rbw_hz) if rbw_hz else 0.0)
        out['time_step_s'] = step_s
        out['sample_rate_hz'] = float(rbw_hz)
        out['times_s'] = np.arange(n_used, dtype=np.float64) * step_s
        out['freqs_hz'] = np.full(n_used, float(center_hz))
        out['trigger_time_s'] = (trigger_ts * 1e-9) if (trigger_ts and trigger_ts != 0xFFFFFFFF) else None
    else:
        out['freqs_hz'] = center_hz + (np.arange(n_used, dtype=np.float64) - 0.5 * n_used) * float(rbw_hz)
    return out


def open_pl_rx_device(host, center_hz, fs_in=61440000.0, rx_gain_db=35.0):
    """Prime the RX AD9361 so the PL DDC sees ADC samples (PL source path).

    The ADC core only streams while an IIO RX buffer is active, so terminal
    tools hold one open for the duration of the measurement. Returns
    ``(device, '')`` or ``(None, reason)`` when another client already owns
    the buffer or libiio is unavailable (the existing owner keeps it stream).
    """
    try:
        dev = PlutoInstrumentDevice(f'ip:{host}', two_rx=False, enable_tx=False,
                                    rx_gain_db=float(rx_gain_db),
                                    sample_rate=int(fs_in))
    except Exception as exc:
        return None, str(exc)
    try:
        dev.set_rx_lo(float(center_hz))
        dev.read_rx_block()
    except Exception as exc:
        dev.close()
        return None, str(exc)
    return dev, ''


class PlSpectrumReader:
    """UDP client for the on-board `sa_daemon`; resynchronizes on magic/CRC."""

    def __init__(self, host='192.168.5.200', port=9902, timeout=0.5):
        self.addr = (host, int(port))
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(float(timeout))
        self.drops = 0
        self.last_seq = None
        try:
            self.sock.sendto(b'SAFFSUB', self.addr)
        except OSError:
            pass

    def read_frame(self):
        deadline = time.monotonic() + self.sock.gettimeout()
        while time.monotonic() < deadline:
            try:
                payload, _ = self.sock.recvfrom(65535)
            except socket.timeout:
                return None
            except OSError:
                return None
            frame = parse_pl_frame(payload)
            if frame is None:
                self.drops += 1
                continue
            if self.last_seq is not None and frame['seq'] != ((self.last_seq + 1) & 0xFFFFFFFF):
                self.drops += (frame['seq'] - self.last_seq - 1) & 0xFFFFFFFF
            self.last_seq = frame['seq']
            return frame
        return None

    def set_hold(self, enabled=True):
        """Enable/disable the PL max-hold trace."""
        try:
            self.sock.sendto(f"SAFFHOLD {1 if enabled else 0}".encode(), self.addr)
        except OSError:
            pass

    def clear_hold(self):
        """Clear the PL max-hold trace (hold setting is preserved)."""
        try:
            self.sock.sendto(b"SAFFHCLR", self.addr)
        except OSError:
            pass

    def set_zerospan(self, enabled=True, deem=6):
        """Switch the PL between spectrum frames and zero-span power traces."""
        try:
            self.sock.sendto(f"SAFFZS {1 if enabled else 0} {int(deem)}".encode(), self.addr)
        except OSError:
            pass

    def set_trigger(self, enabled=True, edge='rise', level_db=-50.0):
        """PL zero-span trigger: rise/fall crossing at level_db (0.01 dBFS in PL)."""
        e = 1 if (edge in ('fall', 1, True)) else 0
        lvl = int(round(float(level_db) * 100.0))
        try:
            self.sock.sendto(
                f"SAFFTRIG {1 if enabled else 0} {e} {lvl}".encode(), self.addr)
        except OSError:
            pass

    def configure(self, center_hz, span_hz, decim_log2=4, fs_in=61440000):
        """Ask sa_daemon to update the PL DDC/FFT configuration."""
        try:
            msg = f"SAFFCFG {int(center_hz)} {int(span_hz)} {int(decim_log2)} {int(fs_in)}".encode()
            self.sock.sendto(msg, self.addr)
        except OSError:
            pass

    def close(self):
        try:
            self.sock.sendto(b'SAFFSTOP', self.addr)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


def build_tx_waveform(kind, n, fs, f_bb=100e3, spacing=50e3, mod_freq=1e3,
                      mod_depth=0.8, deviation=25e3, pulse_period=0.1, pulse_width=0.01):
    """Unit-sum cyclic baseband waveform; tones are snapped to FFT bins for seamless loops."""
    n = int(n)
    t = np.arange(n, dtype=np.float64) / float(fs)

    def bin_hz(f):
        return round(float(f) / fs * n) * fs / n

    f = bin_hz(f_bb)
    if kind == 'cw':
        w = np.exp(1j * 2.0 * np.pi * f * t)
    elif kind == 'two-tone':
        d = max(bin_hz(spacing), fs / n)
        w = 0.5 * (np.exp(1j * 2.0 * np.pi * (f - d / 2.0) * t) + np.exp(1j * 2.0 * np.pi * (f + d / 2.0) * t))
    elif kind == 'am':
        w = (1.0 + float(mod_depth) * np.sin(2.0 * np.pi * bin_hz(mod_freq) * t)) * np.exp(1j * 2.0 * np.pi * f * t)
    elif kind == 'fm':
        w = np.exp(1j * (2.0 * np.pi * f * t + (float(deviation) / max(bin_hz(mod_freq), 1.0)) * np.sin(2.0 * np.pi * bin_hz(mod_freq) * t)))
    elif kind == 'pulse':
        gate = ((t % float(pulse_period)) < float(pulse_width)).astype(np.float64)
        w = gate * np.exp(1j * 2.0 * np.pi * f * t)
    else:
        raise ValueError(f'unsupported TX waveform: {kind}')
    peak = float(np.max(np.abs(w))) or 1.0
    return (0.70 * w / peak).astype(np.complex64)


def interp_at(freqs, values, hz):
    """Interpolate a real or complex series at `hz`; None outside a valid band."""
    if freqs is None or values is None or hz is None:
        return None
    f = np.asarray(freqs, dtype=np.float64)
    if f.size < 2 or hz < f[0] or hz > f[-1]:
        return None
    if np.iscomplexobj(values):
        v = np.asarray(values)
        return complex(np.interp(hz, f, v.real), np.interp(hz, f, v.imag))
    return float(np.interp(hz, f, np.asarray(values, dtype=np.float64)))


def _primary_value(mode: str, snap: dict, hz):
    if 'freqs_hz' not in snap or hz is None:
        return None
    f = snap['freqs_hz']
    if mode == 'sa':
        return interp_at(f, snap.get('max_hold_dbm'), hz)
    if mode == 's21':
        return interp_at(f, snap.get('mag_db'), hz)
    return interp_at(f, snap.get('mag_db'), hz)


def marker_rows(mode: str, snap: dict, hz, unit: str = 'dBm') -> list[tuple[str, str]]:
    """Human-readable marker readout rows for the current mode."""
    rows: list[tuple[str, str]] = [('Freq', '--' if hz is None else f'{hz / 1e6:.4f} MHz')]
    if 'freqs_hz' not in snap or hz is None:
        return rows
    f = snap['freqs_hz']
    if mode == 'sa':
        mh = interp_at(f, snap.get('max_hold_dbm'), hz)
        live = interp_at(f, snap.get('psd_dbm'), hz)
        if mh is not None:
            rows.append(('MaxHold', f'{dbm_to_unit(mh, unit):+.1f} {unit_label(unit)}'))
        if live is not None:
            rows.append(('Live', f'{dbm_to_unit(live, unit):+.1f} {unit_label(unit)}'))
    elif mode == 's21':
        mag = interp_at(f, snap.get('mag_db'), hz)
        ph = interp_at(f, snap.get('phase_deg'), hz)
        gd = interp_at(f, snap.get('group_delay_ns'), hz)
        if mag is not None:
            rows.append(('|S21|', f'{mag:+.2f} dB'))
        if ph is not None:
            rows.append(('Phase', f'{ph:+.2f} deg'))
        if gd is not None:
            rows.append(('Group delay', f'{gd:.2f} ns'))
    else:
        rl = interp_at(f, snap.get('mag_db'), hz)
        vswr = interp_at(f, snap.get('vswr'), hz)
        gamma = interp_at(f, snap.get('s11'), hz)
        if rl is not None:
            rows.append(('Return loss', f'{rl:.2f} dB'))
        if vswr is not None:
            rows.append(('VSWR', f'{vswr:.2f}'))
        if gamma is not None:
            rows.append(('|Gamma|', f'{abs(gamma):.3f}'))
            if abs(1.0 - gamma) > 1e-9:
                z = 50.0 * (1.0 + gamma) / (1.0 - gamma)
                rows.append(('Z', f'{z.real:.1f}{z.imag:+.1f}j Ohm'))
    return rows


class MarkerModel:
    """Per-mode marker state (two markers, active index, delta flag)."""

    MODES = ('sa', 's21', 's11')

    def __init__(self):
        self._d = {m: {'hz': [None, None], 'on': [True, False], 'active': 0, 'delta': False} for m in self.MODES}

    def state(self, mode: str) -> dict:
        return self._d[mode]

    def ensure(self, mode: str, center_hz: float):
        s = self._d[mode]
        if s['hz'][0] is None:
            s['hz'][0] = float(center_hz)

    def set_hz(self, mode: str, idx: int, hz: float):
        s = self._d[mode]
        s['hz'][idx] = float(hz)
        s['on'][idx] = True

    def widgets(self, mode: str) -> list[dict]:
        s = self._d[mode]
        out = []
        for i in range(2):
            if s['on'][i] and s['hz'][i] is not None:
                out.append({'hz': s['hz'][i], 'on': True, 'active': i == s['active'], 'color': MARKER_COLORS[i]})
        return out

    def delta(self, mode: str, snap: dict) -> list[tuple[str, str]]:
        s = self._d[mode]
        if not s['delta'] or not s['on'][0] or not s['on'][1]:
            return []
        a, b = s['hz'][0], s['hz'][1]
        if a is None or b is None:
            return []
        rows = [('Delta f', f'{(b - a) / 1e6:+.4f} MHz')]
        va, vb = _primary_value(mode, snap, a), _primary_value(mode, snap, b)
        if va is not None and vb is not None:
            unit = 'dBm' if mode == 'sa' else 'dB'
            rows.append(('Delta level', f'{vb - va:+.2f} {unit}'))
        return rows


class RefStore:
    """Per-mode captured reference traces drawn dimmed behind live data."""

    KEYS = {
        'sa': ('psd_dbm',),
        's21': ('mag_db', 'phase_deg', 'group_delay_ns'),
        's11': ('mag_db', 'vswr', 's11'),
    }

    def __init__(self):
        self._d: dict = {}

    def set_from_snapshot(self, mode: str, snap: dict) -> bool:
        if 'freqs_hz' not in snap:
            return False
        series = {}
        for key in self.KEYS.get(mode, ()):
            if snap.get(key) is not None:
                series[key] = np.asarray(snap[key]).copy()
        if not series:
            return False
        self._d[mode] = {'freqs_hz': np.asarray(snap['freqs_hz'], dtype=np.float64).copy(), 'series': series}
        return True

    def get(self, mode: str):
        return self._d.get(mode)

    def clear(self, mode: str):
        self._d.pop(mode, None)


class MemorySettings:
    """Dict-backed QSettings stand-in for tests and --no-settings."""

    def __init__(self):
        self._v: dict = {}

    def value(self, key, default=None, type=None):  # noqa: A002 - QSettings API
        v = self._v.get(key, default)
        if type is list and isinstance(v, str):
            return [x for x in v.split(',') if x]
        return v

    def setValue(self, key, value):
        self._v[key] = value

    def sync(self):
        pass


def make_settings(args):
    if getattr(args, 'no_settings', False) or os.environ.get('VNA_SA_NO_SETTINGS'):
        return MemorySettings()
    from PyQt5 import QtCore
    return QtCore.QSettings('PlutoSky', 'vna-sa')


def snap_to_jsonable(snap: dict) -> dict:
    out = {}
    for k, v in snap.items():
        if isinstance(v, np.ndarray):
            if np.iscomplexobj(v):
                out[k] = [[float(z.real), float(z.imag)] for z in v]
            else:
                out[k] = [float(x) for x in v]
        elif isinstance(v, complex):
            out[k] = [float(v.real), float(v.imag)]
        else:
            out[k] = v
    return out


def _auto_configure_qt_platform():
    """Discover Wayland/X11 sockets even when QT_QPA_PLATFORM is preset in the shell."""
    if sys.platform == 'darwin':
        return

    uid = os.getuid()
    xdg = os.environ.get('XDG_RUNTIME_DIR', '').strip()
    if not xdg:
        cand_xdg = f'/run/user/{uid}'
        if os.path.isdir(cand_xdg):
            xdg = cand_xdg
            os.environ['XDG_RUNTIME_DIR'] = xdg

    if xdg and os.path.isdir(xdg):
        if not os.environ.get('HYPRLAND_INSTANCE_SIGNATURE'):
            hypr_dir = Path(xdg) / 'hypr'
            if hypr_dir.is_dir():
                cands = sorted(
                    [p for p in hypr_dir.iterdir() if p.is_dir()],
                    key=lambda p: p.stat().st_mtime,
                    reverse=True,
                )
                if cands:
                    os.environ['HYPRLAND_INSTANCE_SIGNATURE'] = cands[0].name

        if not os.environ.get('WAYLAND_DISPLAY'):
            wl_socks = []
            try:
                for entry in Path(xdg).iterdir():
                    if re.fullmatch(r'wayland-\d+', entry.name):
                        try:
                            if stat.S_ISSOCK(entry.stat().st_mode):
                                wl_socks.append(entry.name)
                        except OSError:
                            continue
            except OSError:
                pass
            if wl_socks:
                wl_socks.sort()
                os.environ['WAYLAND_DISPLAY'] = wl_socks[0]

    if not os.environ.get('DISPLAY'):
        x11_dir = Path('/tmp/.X11-unix')
        if x11_dir.is_dir():
            user_socks, other_socks = [], []
            try:
                for entry in x11_dir.iterdir():
                    m = re.fullmatch(r'X(\d+)', entry.name)
                    if not m:
                        continue
                    try:
                        st = entry.stat()
                        if not stat.S_ISSOCK(st.st_mode):
                            continue
                    except OSError:
                        continue
                    disp = f':{m.group(1)}'
                    if st.st_uid == uid:
                        user_socks.append((int(m.group(1)), disp))
                    else:
                        other_socks.append((int(m.group(1)), disp))
            except OSError:
                pass
            if user_socks:
                user_socks.sort()
                os.environ['DISPLAY'] = user_socks[0][1]
            elif other_socks:
                other_socks.sort()
                os.environ['DISPLAY'] = other_socks[0][1]

    preset = os.environ.get('QT_QPA_PLATFORM', '')
    if not preset:
        if os.environ.get('WAYLAND_DISPLAY'):
            os.environ['QT_QPA_PLATFORM'] = 'wayland'
        elif os.environ.get('DISPLAY'):
            os.environ['QT_QPA_PLATFORM'] = 'xcb'
        else:
            print(
                '[vna-sa] WARNING: no Wayland or X11 display socket found; falling back to offscreen Qt.',
                file=sys.stderr,
            )
            os.environ['QT_QPA_PLATFORM'] = 'offscreen'
    elif not os.environ.get('WAYLAND_DISPLAY') and not os.environ.get('DISPLAY') and (
            'wayland' in preset or 'xcb' in preset):
        print(
            f'[vna-sa] WARNING: QT_QPA_PLATFORM={preset!r} but no display socket was found; '
            'falling back to offscreen Qt. Export WAYLAND_DISPLAY or DISPLAY for a visible window.',
            file=sys.stderr,
        )
        os.environ['QT_QPA_PLATFORM'] = 'offscreen'


class TxSignalSource:
    """Cyclic DMA signal generator on a PlutoSky TX board (TX1)."""

    def __init__(self, uri: str, freq_hz: float, atten_db: float = 30.0, kind: str = 'cw', **params):
        self.uri = str(uri)
        self.freq_hz = float(freq_hz)
        self.atten_db = max(20.0, min(89.75, float(atten_db)))
        self.kind = kind
        self.params = params
        self.ctx = None
        self.buf = None
        self.tx0 = None
        self.tx1 = None
        self._start()

    def _start(self):
        lib = get_libiio().lib
        self.ctx = lib.iio_create_context_from_uri(self.uri.encode())
        if not self.ctx:
            raise RuntimeError(f'TX generator: cannot connect to {self.uri}')
        try:
            phy = lib.iio_context_find_device(self.ctx, b'ad9361-phy')
            self.tx0 = lib.iio_device_find_channel(phy, b'voltage0', True)
            self.tx1 = lib.iio_device_find_channel(phy, b'voltage1', True)
            tx_lo = lib.iio_device_find_channel(phy, b'altvoltage1', True)
            for ch in (self.tx0, self.tx1):
                if ch:
                    lib.iio_channel_attr_write_bool(ch, b'filter_fir_en', False)
                    lib.iio_channel_attr_write_double(ch, b'hardwaregain', -self.atten_db)
            lib.iio_channel_attr_write_longlong(self.tx0, b'sampling_frequency', RF_SAMPLE_RATE)
            lib.iio_channel_attr_write_longlong(self.tx0, b'rf_bandwidth', 1_800_000)
            lib.iio_channel_attr_write_longlong(tx_lo, b'frequency', int(self.freq_hz - 100_000.0))
            txdev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-dds-core-lpc')
            for nm in (b'voltage0', b'voltage1'):
                lib.iio_channel_enable(lib.iio_device_find_channel(txdev, nm, True))
            for nm in (b'voltage2', b'voltage3'):
                ch = lib.iio_device_find_channel(txdev, nm, True)
                if ch:
                    lib.iio_channel_disable(ch)
            n = int(RF_SAMPLE_RATE * (0.1 if self.kind == 'pulse' else 0.01))
            self.buf = lib.iio_device_create_buffer(txdev, n, True)
            if not self.buf:
                raise RuntimeError('TX generator: buffer creation failed')
            iq = build_tx_waveform(self.kind, n, RF_SAMPLE_RATE, **self.params)
            ptr = lib.iio_buffer_start(self.buf)
            arr = np.ctypeslib.as_array((ctypes.c_int16 * (n * 2)).from_address(ptr)).reshape(n, 2)
            arr[:, 0] = np.clip(np.rint(iq.real * 2047), -2047, 2047).astype(np.int16) << 4
            arr[:, 1] = np.clip(np.rint(iq.imag * 2047), -2047, 2047).astype(np.int16) << 4
            _chk(lib.iio_buffer_push(self.buf), 'tx generator push')
        except Exception:
            self.stop()
            raise

    def stop(self):
        lib = get_libiio().lib
        try:
            for ch in (self.tx0, self.tx1):
                if ch:
                    lib.iio_channel_attr_write_double(ch, b'hardwaregain', -89.75)
        except Exception:
            pass
        if self.buf is not None:
            try:
                lib.iio_buffer_cancel(self.buf)
                lib.iio_buffer_destroy(self.buf)
            except Exception:
                pass
            self.buf = None
        if self.ctx is not None:
            try:
                lib.iio_context_destroy(self.ctx)
            except Exception:
                pass
            self.ctx = None


def _launch_gui(engine: VnaSaEngine, args: argparse.Namespace) -> int:
    _auto_configure_qt_platform()
    target_desc = 'SIM' if args.simulate else engine.uri
    print(
        f"[vna-sa] Connected to {target_desc} | Qt={os.environ.get('QT_QPA_PLATFORM', '<default>')} "
        f"(WAYLAND_DISPLAY={os.environ.get('WAYLAND_DISPLAY', '')} DISPLAY={os.environ.get('DISPLAY', '')})",
        flush=True,
    )
    from PyQt5 import QtCore, QtGui, QtWidgets

    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv)
    app.setStyle('Fusion')
    pal = QtGui.QPalette()
    pal.setColor(QtGui.QPalette.Window, QtGui.QColor('#090d14'))
    pal.setColor(QtGui.QPalette.WindowText, QtGui.QColor('#e2e8f0'))
    pal.setColor(QtGui.QPalette.Base, QtGui.QColor('#111824'))
    pal.setColor(QtGui.QPalette.Text, QtGui.QColor('#f8fafc'))
    pal.setColor(QtGui.QPalette.Button, QtGui.QColor('#1e293b'))
    pal.setColor(QtGui.QPalette.ButtonText, QtGui.QColor('#f8fafc'))
    app.setPalette(pal)

    class CurveWidget(QtWidgets.QWidget):
        marker_moved = QtCore.pyqtSignal(float)

        def __init__(self, title: str, y_range: tuple[float, float]):
            super().__init__()
            self.title = title
            self.y_min, self.y_max = y_range
            self._traces: list[tuple[np.ndarray, np.ndarray, str]] = []
            self._static = None
            self._static_key = None
            self.line_width = 1.6
            self.marker_size = 9
            self.marker_labels = True
            self.markers: list[dict] = []
            self._dragging = False
            self.x_unit = 'MHz'
            self.y_unit = 'dBm'
            self.bands: list = []
            self.setMinimumHeight(210)

        def set_traces(self, traces, y_range=None):
            self._traces = traces
            if y_range is not None:
                self.y_min, self.y_max = y_range
            self.update()

        def set_style(self, line_width=None, marker_size=None, marker_labels=None):
            if line_width is not None:
                self.line_width = float(line_width)
                self._static_key = None
            if marker_size is not None:
                self.marker_size = int(marker_size)
            if marker_labels is not None:
                self.marker_labels = bool(marker_labels)
            self.update()

        def set_markers(self, markers: list[dict]):
            self.markers = list(markers)
            self.update()

        def set_x_unit(self, unit: str):
            self.x_unit = str(unit)
            self.update()

        def set_y_unit(self, unit: str):
            if self.y_unit != str(unit):
                self.y_unit = str(unit)
                self._static_key = None
                self.update()

        def set_bands(self, bands: list):
            bands = list(bands)
            if self.bands != bands:
                self.bands = bands
                self.update()

        @staticmethod
        def _plot_rect(w: int, h: int) -> tuple[int, int, int, int]:
            return 50, 24, max(20, w - 62), max(20, h - 46)

        def _hz_at(self, x: float):
            if not self._traces:
                return None
            xs = self._traces[0][0]
            if len(xs) < 2:
                return None
            pl, _pt, pw, _ph = self._plot_rect(self.width(), self.height())
            frac = min(1.0, max(0.0, (x - pl) / max(1.0, pw)))
            return float(xs[0] + frac * (float(xs[-1]) - float(xs[0]))) * 1e6

        def mousePressEvent(self, e):
            if e.button() == QtCore.Qt.LeftButton:
                hz = self._hz_at(e.pos().x())
                if hz is not None:
                    self._dragging = True
                    self.marker_moved.emit(hz)

        def mouseMoveEvent(self, e):
            if self._dragging:
                hz = self._hz_at(e.pos().x())
                if hz is not None:
                    self.marker_moved.emit(hz)

        def mouseReleaseEvent(self, _e):
            self._dragging = False

        def _static_layer(self, w: int, h: int) -> QtGui.QPixmap:
            key = (w, h, self.y_min, self.y_max)
            if self._static_key != key:
                if w < 2 or h < 2:
                    return QtGui.QPixmap(1, 1)
                pm = QtGui.QPixmap(w, h)
                pm.fill(QtGui.QColor('#0b1018'))
                p = QtGui.QPainter(pm)
                p.setPen(QtGui.QColor('#263244'))
                p.drawRect(0, 0, w - 1, h - 1)
                pl, _pr, pt, _pb = self._plot_rect(w, h)
                pw, ph = max(20, w - pl - 12), max(20, h - pt - 22)
                p.setPen(QtGui.QColor('#93c5fd'))
                p.setFont(QtGui.QFont('Sans', 9, QtGui.QFont.Bold))
                p.drawText(pl, 16, self.title)
                p.setFont(QtGui.QFont('Monospace', 8))
                for k in range(5):
                    frac = k / 4.0
                    y = pt + frac * ph
                    p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
                    p.drawLine(pl, int(y), pl + pw, int(y))
                    val = self.y_max - frac * (self.y_max - self.y_min)
                    p.setPen(QtGui.QColor('#94a3b8'))
                    p.drawText(4, int(y) + 4, f'{val:6.1f}')
                p.setPen(QtGui.QColor('#93c5fd'))
                p.setFont(QtGui.QFont('Monospace', 8))
                p.drawText(w - 55, 16, self.y_unit)
                p.end()
                self._static = pm
                self._static_key = key
            return self._static

        def paintEvent(self, _e):
            w, h = self.width(), self.height()
            if w < 2 or h < 2:
                return
            p = QtGui.QPainter(self)
            p.drawPixmap(0, 0, self._static_layer(w, h))
            pl, pt, pw, ph = self._plot_rect(w, h)
            x_lo, x_hi = 0.0, 1.0
            for xs, _, _ in self._traces:
                if len(xs) >= 2:
                    x_lo, x_hi = float(xs[0]), float(xs[-1])
                    break
            dx = max(1e-9, x_hi - x_lo)
            dy = max(1e-9, self.y_max - self.y_min)
            for _name, lo, hi in self.bands:
                bx0 = pl + ((lo / 1e6 - x_lo) / dx) * pw
                bx1 = pl + ((hi / 1e6 - x_lo) / dx) * pw
                if bx1 >= pl and bx0 <= pl + pw:
                    p.fillRect(QtCore.QRectF(max(pl, bx0), pt, max(1.0, min(pl + pw, bx1) - max(pl, bx0)), ph), QtGui.QColor(56, 189, 248, 28))
            for xs, ys, col in self._traces:
                if len(xs) < 2:
                    continue
                step = max(1, len(xs) // 500)
                xs_s, ys_s = xs[::step], ys[::step]
                pxs = pl + ((xs_s - x_lo) / dx) * pw
                pys = pt + ((self.y_max - np.clip(ys_s, self.y_min, self.y_max)) / dy) * ph
                poly = QtGui.QPolygonF([QtCore.QPointF(float(a), float(b)) for a, b in zip(pxs, pys)])
                p.setPen(QtGui.QPen(QtGui.QColor(col), self.line_width))
                p.drawPolyline(poly)
            for mk in self.markers:
                hz = mk.get('hz')
                if hz is None:
                    continue
                hz_mhz = hz / 1e6
                if hz_mhz < x_lo or hz_mhz > x_hi:
                    continue
                col = QtGui.QColor(mk.get('color', MARKER_COLORS[0]))
                x = pl + ((hz_mhz - x_lo) / dx) * pw
                p.setPen(QtGui.QPen(col, 1.8 if mk.get('active') else 1.0, QtCore.Qt.DashLine))
                p.drawLine(QtCore.QPointF(x, pt), QtCore.QPointF(x, pt + ph))
                size = max(4, self.marker_size)
                tri = QtGui.QPolygonF([
                    QtCore.QPointF(x, pt),
                    QtCore.QPointF(x - size * 0.5, pt - size),
                    QtCore.QPointF(x + size * 0.5, pt - size),
                ])
                p.setPen(QtCore.Qt.NoPen)
                p.setBrush(col)
                p.drawPolygon(tri)
                p.setBrush(QtCore.Qt.NoBrush)
                if self.marker_labels:
                    p.setPen(col)
                    p.setFont(QtGui.QFont('Monospace', 8))
                    p.drawText(int(x) + 6, pt + 12, f'{hz / 1e6:.3f}')
            p.setPen(QtGui.QColor('#94a3b8'))
            p.setFont(QtGui.QFont('Monospace', 8))
            p.drawText(pl, h - 5, f'{x_lo:.3f} {self.x_unit}')
            p.drawText(pl + pw - 75, h - 5, f'{x_hi:.3f} {self.x_unit}')

    class WaterfallWidget(QtWidgets.QWidget):
        def __init__(self):
            super().__init__()
            self.buf = None
            self._rgb = None
            self._img = None
            self._fresh = True
            self.lo, self.hi = -125.0, -30.0
            n = np.arange(256, dtype=np.float64) / 255.0
            self._lut = np.stack([
                np.clip((n - 0.5) * 2.0 * 255.0, 0, 255),
                np.clip(np.sin(n * math.pi) * 220.0, 0, 255),
                np.clip((1.0 - n) * 180.0 + 30.0, 0, 255),
            ], axis=1).astype(np.uint8)
            self.setMinimumHeight(140)

        def _ensure(self, w: int, h: int):
            if self.buf is None or self.buf.shape != (h, w):
                self.buf = np.full((h, w), self.lo, dtype=np.float32)
                self._rgb = self._lut[np.zeros((h, w), dtype=np.uint8)].copy()
                self._img = None
                self._fresh = True

        def _colorize(self, rows: np.ndarray) -> np.ndarray:
            span = max(1e-6, self.hi - self.lo)
            norm = np.clip((rows - self.lo) / span, 0.0, 1.0)
            return self._lut[(norm * 255.0).astype(np.uint8)]

        def set_range(self, lo: float, hi: float):
            if (float(lo), float(hi)) != (self.lo, self.hi):
                self.lo, self.hi = float(lo), float(hi)
                if self.buf is not None:
                    self._rgb = self._colorize(self.buf)
                    self._img = None

        def push_row(self, psd_dbm: np.ndarray):
            if len(psd_dbm) < 2:
                return
            w, h = self.width(), self.height()
            if w < 2 or h < 1:
                return
            self._ensure(w, h)
            idx = np.linspace(0, len(psd_dbm) - 1, w)
            row = np.interp(idx, np.arange(len(psd_dbm)), psd_dbm).astype(np.float32)
            if self._fresh:
                self.buf[:] = row
                self._rgb[:] = self._colorize(row)
                self._fresh = False
            else:
                self.buf[1:] = self.buf[:-1]
                self.buf[0] = row
                self._rgb[1:] = self._rgb[:-1]
                self._rgb[0] = self._colorize(row)
            self._img = None
            self.update()

        def paintEvent(self, _e):
            w, h = self.width(), self.height()
            if w < 2 or h < 2:
                return
            self._ensure(w, h)
            if self._img is None:
                self._img = QtGui.QImage(
                    self._rgb.data, w, h, w * 3, QtGui.QImage.Format_RGB888
                )
            p = QtGui.QPainter(self)
            p.drawImage(0, 0, self._img)

    class SmithChartWidget(QtWidgets.QWidget):
        marker_moved = QtCore.pyqtSignal(float)

        def __init__(self):
            super().__init__()
            self._gamma = np.zeros(0, dtype=np.complex128)
            self._best_idx = 0
            self._static = None
            self._static_key = None
            self._freqs = None
            self._ref = None
            self.markers: list[dict] = []
            self.marker_size = 10
            self.y_unit = ''
            self._dragging = False
            self.setMinimumSize(260, 260)

        def set_gamma(self, gamma: np.ndarray, best_idx: int = 0, freqs=None):
            self._gamma = np.asarray(gamma, dtype=np.complex128)
            self._best_idx = int(best_idx)
            self._freqs = None if freqs is None else np.asarray(freqs, dtype=np.float64)
            self.update()

        def set_reference(self, gamma):
            self._ref = None if gamma is None else np.asarray(gamma, dtype=np.complex128).copy()
            self.update()

        def set_markers(self, markers: list[dict]):
            self.markers = list(markers)
            self.update()

        def set_x_unit(self, unit: str):
            self.x_unit = str(unit)
            self.update()

        def set_y_unit(self, unit: str):
            if self.y_unit != str(unit):
                self.y_unit = str(unit)
                self._static_key = None
                self.update()

        def set_bands(self, bands: list):
            bands = list(bands)
            if self.bands != bands:
                self.bands = bands
                self.update()

        @staticmethod
        def _geom(w: int, h: int) -> tuple[float, float, float]:
            return w * 0.5, (h + 18) * 0.5, max(40.0, min(w, h - 24) * 0.43)

        def _nearest_hz(self, x: float, y: float):
            if self._freqs is None or len(self._gamma) == 0:
                return None
            cx, cy, rad = self._geom(self.width(), self.height())
            dx = cx + self._gamma.real * rad - x
            dy = cy - self._gamma.imag * rad - y
            idx = int(np.argmin(dx * dx + dy * dy))
            return float(self._freqs[min(idx, len(self._freqs) - 1)])

        def mousePressEvent(self, e):
            if e.button() == QtCore.Qt.LeftButton:
                hz = self._nearest_hz(e.pos().x(), e.pos().y())
                if hz is not None:
                    self._dragging = True
                    self.marker_moved.emit(hz)

        def mouseMoveEvent(self, e):
            if self._dragging:
                hz = self._nearest_hz(e.pos().x(), e.pos().y())
                if hz is not None:
                    self.marker_moved.emit(hz)

        def mouseReleaseEvent(self, _e):
            self._dragging = False

        def _static_layer(self, w: int, h: int) -> QtGui.QPixmap:
            key = (w, h)
            if self._static_key != key:
                if w < 2 or h < 2:
                    return QtGui.QPixmap(1, 1)
                pm = QtGui.QPixmap(w, h)
                pm.fill(QtGui.QColor('#0b1018'))
                p = QtGui.QPainter(pm)
                p.setRenderHint(QtGui.QPainter.Antialiasing, True)
                p.setPen(QtGui.QColor('#263244'))
                p.drawRect(0, 0, w - 1, h - 1)
                cx, cy, rad = self._geom(w, h)
                p.setPen(QtGui.QColor('#93c5fd'))
                p.setFont(QtGui.QFont('Sans', 9, QtGui.QFont.Bold))
                p.drawText(10, 16, 'Smith Chart (Z0 = 50 Ohm)')
                p.setClipPath(self._circle_path(cx, cy, rad + 1))
                # Constant resistance circles
                for r in (0.0, 0.2, 0.5, 1.0, 2.0, 5.0):
                    ccx = cx + (r / (1.0 + r)) * rad
                    cr = (1.0 / (1.0 + r)) * rad
                    p.setPen(QtGui.QPen(QtGui.QColor('#1e293b' if r > 0 else '#475569'), 1))
                    p.drawEllipse(QtCore.QPointF(ccx, cy), cr, cr)
                # Constant reactance circles
                for x in (0.2, -0.2, 0.5, -0.5, 1.0, -1.0, 2.0, -2.0):
                    ccx = cx + rad
                    ccy = cy - (1.0 / x) * rad
                    cr = abs(1.0 / x) * rad
                    p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
                    p.drawEllipse(QtCore.QPointF(ccx, ccy), cr, cr)
                p.setPen(QtGui.QColor('#334155'))
                p.drawLine(int(cx - rad), int(cy), int(cx + rad), int(cy))
                # VSWR circles (NanoVNA-Saver style)
                for swr, col in ((2.0, '#7f1d1d'), (5.0, '#5b2333')):
                    g = (swr - 1.0) / (swr + 1.0)
                    rr = g * rad
                    p.setPen(QtGui.QPen(QtGui.QColor(col), 1, QtCore.Qt.DotLine))
                    p.drawEllipse(QtCore.QPointF(cx, cy), rr, rr)
                    p.setFont(QtGui.QFont('Monospace', 7))
                    p.drawText(int(cx) + 4, int(cy - rr) + 9, f'SWR {swr:g}')
                p.setClipping(False)
                p.setPen(QtGui.QColor('#93c5fd'))
                p.setFont(QtGui.QFont('Monospace', 8))
                p.drawText(w - 55, 16, self.y_unit)
                p.end()
                self._static = pm
                self._static_key = key
            return self._static

        def paintEvent(self, _e):
            w, h = self.width(), self.height()
            if w < 2 or h < 2:
                return
            p = QtGui.QPainter(self)
            p.drawPixmap(0, 0, self._static_layer(w, h))
            p.setRenderHint(QtGui.QPainter.Antialiasing, True)
            cx, cy, rad = self._geom(w, h)

            if self._ref is not None and len(self._ref) >= 2:
                rpath = QtGui.QPainterPath()
                rpath.moveTo(cx + float(self._ref[0].real) * rad, cy - float(self._ref[0].imag) * rad)
                for g in self._ref[1:]:
                    rpath.lineTo(cx + float(g.real) * rad, cy - float(g.imag) * rad)
                p.setPen(QtGui.QPen(QtGui.QColor(148, 163, 184, 90), 1.0, QtCore.Qt.DashLine))
                p.drawPath(rpath)

            if len(self._gamma) >= 2:
                path = QtGui.QPainterPath()
                px = cx + float(self._gamma[0].real) * rad
                py = cy - float(self._gamma[0].imag) * rad
                path.moveTo(px, py)
                for g in self._gamma[1:]:
                    path.lineTo(cx + float(g.real) * rad, cy - float(g.imag) * rad)
                p.setPen(QtGui.QPen(QtGui.QColor('#38bdf8'), 2.0))
                p.drawPath(path)
                bi = min(len(self._gamma) - 1, max(0, self._best_idx))
                bg = self._gamma[bi]
                p.setBrush(QtGui.QColor('#22c55e'))
                p.setPen(QtGui.QColor('#090d14'))
                p.drawEllipse(QtCore.QPointF(cx + float(bg.real) * rad, cy - float(bg.imag) * rad), 5.0, 5.0)

            if self._freqs is not None and len(self._gamma):
                for mk in self.markers:
                    hz = mk.get('hz')
                    g = interp_at(self._freqs, self._gamma, hz)
                    if g is None:
                        continue
                    col = QtGui.QColor(mk.get('color', MARKER_COLORS[0]))
                    mx, my = cx + float(g.real) * rad, cy - float(g.imag) * rad
                    p.setBrush(col)
                    p.setPen(QtGui.QColor('#090d14'))
                    size = max(4, self.marker_size)
                    p.drawEllipse(QtCore.QPointF(mx, my), size * 0.5, size * 0.5)
                    if mk.get('active'):
                        p.setPen(col)
                        p.setFont(QtGui.QFont('Monospace', 8))
                        p.drawText(int(mx) + 6, int(my) - 6, f'{hz / 1e6:.3f}')
            p.setBrush(QtCore.Qt.NoBrush)

        @staticmethod
        def _circle_path(cx: float, cy: float, r: float) -> QtGui.QPainterPath:
            path = QtGui.QPainterPath()
            path.addEllipse(QtCore.QPointF(cx, cy), r, r)
            return path

    # ------------------------------------------------------------------
    # Chart grid / workspace widgets
    # ------------------------------------------------------------------

    class ChartCell(QtWidgets.QWidget):
        def __init__(self, mode, index, chart_id, on_change, on_marker):
            super().__init__()
            self.mode = mode
            self.index = index
            self.on_change = on_change
            self.on_marker = on_marker
            self.chart_id = None
            self.widget = None
            lay = QtWidgets.QVBoxLayout(self)
            lay.setContentsMargins(2, 2, 2, 2)
            lay.setSpacing(2)
            header = QtWidgets.QHBoxLayout()
            title = QtWidgets.QLabel(f'Chart {index + 1}')
            title.setStyleSheet('color:#94a3b8; font-weight:700;')
            self.combo = QtWidgets.QComboBox()
            self.combo.addItem('(none)', 'none')
            for cid, spec in CHARTS[mode].items():
                self.combo.addItem(spec['title'], cid)
            pos = self.combo.findData(chart_id)
            self.combo.setCurrentIndex(pos if pos >= 0 else 0)
            self.combo.currentIndexChanged.connect(lambda _i: self._combo_changed())
            header.addWidget(title)
            header.addWidget(self.combo, 1)
            lay.addLayout(header)
            self.body = QtWidgets.QWidget()
            self.body_lay = QtWidgets.QVBoxLayout(self.body)
            self.body_lay.setContentsMargins(0, 0, 0, 0)
            lay.addWidget(self.body, 1)
            self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Expanding)
            self.set_chart(self.combo.currentData(), notify=False)

        def _combo_changed(self):
            self.set_chart(self.combo.currentData(), notify=True)

        def _make(self, cid):
            spec = CHARTS[self.mode].get(cid)
            if not spec or spec.get('kind') == 'none':
                empty = QtWidgets.QLabel('(empty cell)')
                empty.setAlignment(QtCore.Qt.AlignCenter)
                empty.setStyleSheet('color:#475569;')
                return empty
            kind = spec['kind']
            if kind == 'curve':
                w = CurveWidget(spec['title'], spec['ylim'])
            elif kind == 'time':
                w = CurveWidget(spec['title'], spec['ylim'])
                w.set_x_unit(spec.get('x_unit', 'ms'))
            elif kind == 'waterfall':
                w = WaterfallWidget()
            else:
                w = SmithChartWidget()
            if hasattr(w, 'marker_moved'):
                w.marker_moved.connect(self.on_marker)
            return w

        def set_chart(self, cid, notify=False):
            if cid == self.chart_id:
                return
            while self.body_lay.count():
                item = self.body_lay.takeAt(0)
                old = item.widget()
                if old is not None:
                    old.deleteLater()
            self.chart_id = cid
            self.widget = self._make(cid)
            self.body_lay.addWidget(self.widget)
            if notify:
                self.on_change(self.mode, self.index, cid)


    class ChartArea(QtWidgets.QWidget):
        GRID = {
            'sa': [(0, 0, 1, 1), (1, 0, 1, 1)],
            's21': [(0, 0, 1, 1), (1, 0, 1, 1), (2, 0, 1, 1)],
            's11': [(0, 0, 1, 1), (1, 0, 1, 1), (0, 1, 2, 1)],
        }
        ROW_STRETCH = {'sa': (3, 2), 's21': (1, 1, 1), 's11': (1, 1)}

        def __init__(self, settings, on_change, on_marker):
            super().__init__()
            self.settings = settings
            self.on_change = on_change
            self.on_marker = on_marker
            self.pages: dict = {}
            self.cells: dict = {}
            self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Expanding)
            self.stack = QtWidgets.QStackedWidget()
            self.stack.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Expanding)
            lay = QtWidgets.QVBoxLayout(self)
            lay.setContentsMargins(0, 0, 0, 0)
            lay.addWidget(self.stack)

        def set_mode(self, mode: str):
            if mode not in self.pages:
                self._build(mode)
            self.stack.setCurrentWidget(self.pages[mode])

        def get_cells(self, mode: str) -> list:
            return self.cells.get(mode, [])

        def _build(self, mode: str):
            page = QtWidgets.QWidget()
            grid = QtWidgets.QGridLayout(page)
            grid.setContentsMargins(0, 0, 0, 0)
            grid.setSpacing(4)
            cells = []
            for i, default in enumerate(DEFAULT_LAYOUTS[mode]):
                cid = self.settings.value(f'chart/{mode}/{i}', default)
                if cid != 'none' and cid not in CHARTS[mode]:
                    cid = default
                cells.append(ChartCell(mode, i, cid, self.on_change, self.on_marker))
            for i, (r, c, rs, cs) in enumerate(self.GRID[mode]):
                grid.addWidget(cells[i], r, c, rs, cs)
            for r, stretch in enumerate(self.ROW_STRETCH[mode]):
                grid.setRowStretch(r, stretch)
            used_cols = {c for _r, c, _rs, _cs in self.GRID[mode]}
            for c in range(2):
                grid.setColumnStretch(c, 1 if c in used_cols else 0)
            self.pages[mode] = page
            self.cells[mode] = cells
            self.stack.addWidget(page)


    class ModeHelpDialog(QtWidgets.QDialog):
        def __init__(self, parent, initial: str = 'sa'):
            super().__init__(parent)
            self.setWindowTitle('Mode help: SA / S21 / S11')
            lay = QtWidgets.QVBoxLayout(self)
            combo = QtWidgets.QComboBox()
            for mode, label in (('sa', 'Spectrum Analyzer (SA)'), ('s21', '2-Port VNA (S21)'), ('s11', '1-Port VNA (S11)')):
                combo.addItem(label, mode)
            pos = combo.findData(initial)
            combo.setCurrentIndex(pos if pos >= 0 else 0)
            browser = QtWidgets.QTextBrowser()
            browser.setOpenExternalLinks(False)

            def show_help():
                browser.setHtml(MODE_HELP[combo.currentData()])

            combo.currentIndexChanged.connect(lambda _i: show_help())
            lay.addWidget(combo)
            lay.addWidget(browser, 1)
            buttons = QtWidgets.QDialogButtonBox(QtWidgets.QDialogButtonBox.Close)
            buttons.rejected.connect(self.reject)
            buttons.accepted.connect(self.accept)
            lay.addWidget(buttons)
            show_help()
            self.resize(640, 480)


    class TxGeneratorDialog(QtWidgets.QDialog):
        def __init__(self, parent, default_freq: float):
            super().__init__(parent)
            self.setWindowTitle('TX signal generator (.201 TX1)')
            self.source = None
            form = QtWidgets.QFormLayout(self)
            self.kind = QtWidgets.QComboBox()
            self.kind.addItems(['cw', 'two-tone', 'am', 'fm', 'pulse'])
            self.freq = QtWidgets.QDoubleSpinBox()
            self.freq.setRange(70.0, 6000.0)
            self.freq.setDecimals(4)
            self.freq.setSuffix(' MHz')
            self.freq.setValue(default_freq / 1e6)
            self.atten = QtWidgets.QDoubleSpinBox()
            self.atten.setRange(20.0, 89.75)
            self.atten.setSuffix(' dB')
            self.atten.setValue(30.0)
            self.status = QtWidgets.QLabel('off')
            self.status.setWordWrap(True)
            self.btn = QtWidgets.QPushButton('Start')
            self.btn.clicked.connect(self.toggle)
            warn = QtWidgets.QLabel('Safety: keep TX atten >= 20 dB and external pads; RX max +2.5 dBm.')
            warn.setWordWrap(True)
            warn.setStyleSheet('color:#fbbf24;')
            form.addRow('Waveform', self.kind)
            form.addRow('RF', self.freq)
            form.addRow('TX atten', self.atten)
            form.addRow(self.status)
            form.addRow(self.btn)
            form.addRow(warn)
            self.resize(380, 230)

        def toggle(self):
            if self.source is not None:
                self.source.stop()
                self.source = None
                self.btn.setText('Start')
                self.status.setText('off')
                return
            try:
                self.source = TxSignalSource(resolve_board_uri('tx', ''), self.freq.value() * 1e6,
                                             self.atten.value(), self.kind.currentText())
                self.btn.setText('Stop')
                self.status.setText(f"{self.kind.currentText()} @ {self.freq.value():.4f} MHz, {self.atten.value():.0f} dB")
            except Exception as exc:
                self.source = None
                self.status.setText(f'failed: {exc}')

        def closeEvent(self, event):
            if self.source is not None:
                self.source.stop()
                self.source = None
            super().closeEvent(event)


    class DisplayDialog(QtWidgets.QDialog):
        def __init__(self, parent, state, apply_cb):
            super().__init__(parent)
            self.setWindowTitle('Display settings')
            form = QtWidgets.QFormLayout(self)
            self.line_width = QtWidgets.QDoubleSpinBox()
            self.line_width.setRange(0.5, 5.0)
            self.line_width.setSingleStep(0.1)
            self.line_width.setValue(float(state['line_width']))
            self.marker_size = QtWidgets.QSpinBox()
            self.marker_size.setRange(4, 20)
            self.marker_size.setValue(int(state['marker_size']))
            self.marker_labels = QtWidgets.QCheckBox('Show marker frequency labels')
            self.marker_labels.setChecked(bool(state['marker_labels']))
            self.live = QtWidgets.QCheckBox('Live trace')
            self.live.setChecked(bool(state['sa_live']))
            self.avg = QtWidgets.QCheckBox('Average trace')
            self.avg.setChecked(bool(state['sa_avg']))
            self.maxhold = QtWidgets.QCheckBox('Max-hold trace')
            self.maxhold.setChecked(bool(state['sa_max']))
            form.addRow('Line width', self.line_width)
            form.addRow('Marker size', self.marker_size)
            form.addRow(self.marker_labels)
            form.addRow(QtWidgets.QLabel('<b>SA traces</b>'))
            form.addRow(self.live)
            form.addRow(self.avg)
            form.addRow(self.maxhold)
            buttons = QtWidgets.QDialogButtonBox(QtWidgets.QDialogButtonBox.Ok | QtWidgets.QDialogButtonBox.Cancel)
            buttons.accepted.connect(self._accept)
            buttons.rejected.connect(self.reject)
            form.addRow(buttons)
            self._apply_cb = apply_cb

        def _accept(self):
            self._apply_cb({
                'line_width': self.line_width.value(),
                'marker_size': self.marker_size.value(),
                'marker_labels': self.marker_labels.isChecked(),
                'sa_live': self.live.isChecked(),
                'sa_avg': self.avg.isChecked(),
                'sa_max': self.maxhold.isChecked(),
            })
            self.accept()


    class CalibrationDialog(QtWidgets.QDialog):
        captured = QtCore.pyqtSignal(str, bool)

        def __init__(self, parent, engine, mode, cal_file, on_busy):
            super().__init__(parent)
            self.engine = engine
            self.mode = mode
            self.on_busy = on_busy
            self.busy = False
            self._thread = None
            self.labels: dict = {}
            self.buttons: dict = {}
            self.setWindowTitle('Calibration')
            lay = QtWidgets.QVBoxLayout(self)
            steps = {'s21': ('thru', 'iso'), 's11': ('short', 'open', 'load')}.get(mode, ())
            if not steps:
                lay.addWidget(QtWidgets.QLabel('Calibration steps apply to S21 / S11 modes.'))
            form = QtWidgets.QFormLayout()
            for step in steps:
                btn = QtWidgets.QPushButton(step.title())
                btn.clicked.connect(lambda _=False, s=step: self.capture(s))
                lbl = QtWidgets.QLabel('not captured')
                lbl.setStyleSheet('color:#94a3b8;')
                self.buttons[step] = btn
                self.labels[step] = lbl
                form.addRow(btn, lbl)
            lay.addLayout(form)
            file_row = QtWidgets.QHBoxLayout()
            self.file_edit = QtWidgets.QLineEdit(cal_file or '')
            btn_browse = QtWidgets.QPushButton('Browse')
            btn_browse.clicked.connect(self._browse)
            file_row.addWidget(QtWidgets.QLabel('Cal file'))
            file_row.addWidget(self.file_edit, 1)
            file_row.addWidget(btn_browse)
            lay.addLayout(file_row)
            actions = QtWidgets.QHBoxLayout()
            self.btn_save = QtWidgets.QPushButton('Save')
            self.btn_load = QtWidgets.QPushButton('Load')
            self.btn_save.clicked.connect(self.save)
            self.btn_load.clicked.connect(self.load)
            actions.addWidget(self.btn_save)
            actions.addWidget(self.btn_load)
            actions.addStretch(1)
            lay.addLayout(actions)
            self.status = QtWidgets.QLabel('')
            self.status.setWordWrap(True)
            lay.addWidget(self.status)
            self._refresh_status()
            self.captured.connect(self._done)

        def _refresh_status(self):
            keys = sorted(k for k in self.engine.cal_data if k != 'freqs_hz')
            self.status.setText('Active calibration: ' + (', '.join(keys) if keys else 'none'))

        def _set_enabled(self, enabled: bool):
            for w in list(self.buttons.values()) + [self.btn_save, self.btn_load]:
                w.setEnabled(enabled)

        def capture(self, step: str):
            if self.busy:
                return
            self.busy = True
            self._set_enabled(False)
            self.on_busy(True)
            path = self.file_edit.text().strip()

            def work():
                ok = True
                try:
                    self.engine.capture_cal_standard(step, path)
                except Exception:
                    ok = False
                self.captured.emit(step, ok)

            self._thread = threading.Thread(target=work, daemon=True)
            self._thread.start()

        @QtCore.pyqtSlot(str, bool)
        def _done(self, step: str, ok: bool):
            self.busy = False
            self._thread = None
            self._set_enabled(True)
            self.on_busy(False)
            if step in self.labels:
                self.labels[step].setText(('captured ' if ok else 'FAILED ') + time.strftime('%H:%M:%S'))
            self._refresh_status()

        def save(self):
            path = self.file_edit.text().strip()
            if not path or not self.engine.cal_data:
                self.status.setText('No calibration data to save.')
                return
            save_calibration_file(path, self.engine.cal_data)
            self.status.setText(f'Saved {path}')

        def load(self):
            path = self.file_edit.text().strip()
            if not path:
                return
            try:
                data = load_calibration_file(path)
            except Exception as exc:
                self.status.setText(f'Load failed: {exc}')
                return
            with self.engine._lock:
                self.engine.cal_data = data
            self._refresh_status()
            self.status.setText(f'Loaded {path}')

        def _browse(self):
            path, _ = QtWidgets.QFileDialog.getSaveFileName(self, 'Calibration file', self.file_edit.text(), 'JSON (*.json)')
            if path:
                self.file_edit.setText(path)

        def closeEvent(self, event):
            if self.busy:
                self.status.setText('Capture in progress; wait for it to finish.')
                event.ignore()
                return
            super().closeEvent(event)


    # ------------------------------------------------------------------
    # Workspace state
    # ------------------------------------------------------------------
    settings = make_settings(args)
    marker_model = MarkerModel()
    ref_store = RefStore()
    display_state = {
        'line_width': float(settings.value('display/line_width', 1.6)),
        'marker_size': int(settings.value('display/marker_size', 9)),
        'marker_labels': str(settings.value('display/marker_labels', 'true')).lower() in ('1', 'true', 'yes'),
        'sa_live': str(settings.value('sa/show_live', 'true')).lower() in ('1', 'true', 'yes'),
        'sa_avg': str(settings.value('sa/show_avg', 'true')).lower() in ('1', 'true', 'yes'),
        'sa_max': str(settings.value('sa/show_maxhold', 'true')).lower() in ('1', 'true', 'yes'),
        'unit': (str(getattr(args, 'unit', 'dBm')) if str(getattr(args, 'unit', 'dBm')) != 'dBm' else str(settings.value('sa/unit', 'dBm'))),
        'bands': str(settings.value('sa/bands', 'false')).lower() in ('1', 'true', 'yes'),
        'limit_on': str(settings.value('sa/limit_on', 'false')).lower() in ('1', 'true', 'yes'),
        'limit_points': [],
    }
    state = {
        'busy': False,
        'snap': {},
        'last_dir': str(settings.value('files/last_dir', '')),
        'freeze': False,
        'zero_span': False,
        'limit_result': None,
        'pulse': None,
        'tx_dialog': None,
    }

    win = QtWidgets.QMainWindow()
    src = 'SIM' if args.simulate else engine.uri
    win.setWindowTitle(f'PlutoSky 7020 Spectrum Analyzer & 2R2T VNA [{src}]')
    win.resize(1500, 900)
    geo = settings.value('window/geometry')
    if geo is not None:
        win.restoreGeometry(geo)

    splitter = QtWidgets.QSplitter(QtCore.Qt.Horizontal)
    win.setCentralWidget(splitter)
    scroll = QtWidgets.QScrollArea()
    scroll.setWidgetResizable(True)
    panel = QtWidgets.QWidget()
    panel_lay = QtWidgets.QVBoxLayout(panel)
    panel_lay.setContentsMargins(8, 8, 8, 8)
    panel_lay.setSpacing(8)
    scroll.setWidget(panel)
    scroll.setMinimumWidth(380)
    scroll.setMaximumWidth(480)
    splitter.addWidget(scroll)

    def on_marker_moved(hz: float):
        mode = engine.mode
        st = marker_model.state(mode)
        marker_model.set_hz(mode, st['active'], hz)
        _sync_marker_controls()
        update_markers_all()
        update_marker_label(state['snap'])

    chart_area = ChartArea(settings, lambda m, i, c: on_chart_changed(m, i, c), on_marker_moved)
    splitter.addWidget(chart_area)
    splitter.setStretchFactor(0, 0)
    splitter.setStretchFactor(1, 1)
    splitter.setChildrenCollapsible(False)
    split_state = settings.value('splitter/main')
    if split_state is not None:
        splitter.restoreState(split_state)
    else:
        def _fit_splitter():
            total = max(800, win.width())
            left = min(470, max(380, total // 5))
            splitter.setSizes([left, max(400, total - left)])
        QtCore.QTimer.singleShot(0, _fit_splitter)

    # ---- Instrument ----
    inst_box = QtWidgets.QGroupBox('Instrument')
    inst_form = QtWidgets.QFormLayout(inst_box)
    mode_cb = QtWidgets.QComboBox()
    mode_cb.addItems(['sa', 's21', 's11'])
    mode_cb.setCurrentText(engine.mode)
    btn_mode_help = QtWidgets.QToolButton()
    btn_mode_help.setText('?')
    btn_mode_help.setToolTip('When to use SA / S21 / S11: wiring and calibration')
    btn_mode_help.setFixedWidth(26)
    mode_row = QtWidgets.QHBoxLayout()
    mode_row.addWidget(mode_cb, 1)
    mode_row.addWidget(btn_mode_help)
    start_lbl = QtWidgets.QLabel('Center (MHz)')
    stop_lbl = QtWidgets.QLabel('Span (MHz)')
    start_spin = QtWidgets.QDoubleSpinBox()
    start_spin.setRange(70.0, 6000.0)
    start_spin.setDecimals(3)
    start_spin.setSuffix(' MHz')
    stop_spin = QtWidgets.QDoubleSpinBox()
    stop_spin.setRange(0.2, 6000.0)
    stop_spin.setDecimals(3)
    stop_spin.setSuffix(' MHz')
    rx_spin = QtWidgets.QDoubleSpinBox()
    rx_spin.setRange(-3.0, getattr(engine.dev, 'rx_gain_max', 73.0) if engine.dev is not None else 73.0)
    rx_spin.setSuffix(' dB')
    rx_spin.setValue(min(engine.rx_gain_db, rx_spin.maximum()))
    tx_spin = QtWidgets.QDoubleSpinBox()
    tx_spin.setRange(15.0, 89.75)
    tx_spin.setSuffix(' dB')
    tx_spin.setValue(engine.tx_atten_db)
    btn_single = QtWidgets.QPushButton('Single sweep')
    inst_form.addRow('Mode', mode_row)
    inst_form.addRow(start_lbl, start_spin)
    inst_form.addRow(stop_lbl, stop_spin)
    inst_form.addRow('RX gain', rx_spin)
    inst_form.addRow('TX attenuation', tx_spin)
    inst_form.addRow(btn_single)
    panel_lay.addWidget(inst_box)

    # ---- Mode warning banner (shown once per mode, dismissible) ----
    warn_box = QtWidgets.QFrame()
    warn_box.setStyleSheet('QFrame { background:#3b2a0f; border:1px solid #b45309; border-radius:4px; }')
    warn_lay = QtWidgets.QVBoxLayout(warn_box)
    warn_lay.setContentsMargins(8, 6, 8, 6)
    warn_lay.setSpacing(4)
    warn_lbl = QtWidgets.QLabel('')
    warn_lbl.setWordWrap(True)
    warn_lbl.setStyleSheet('color:#fde68a; background:transparent;')
    warn_row = QtWidgets.QHBoxLayout()
    btn_warn_help = QtWidgets.QPushButton('Help...')
    btn_warn_dismiss = QtWidgets.QPushButton('Dismiss')
    cb_warn_never = QtWidgets.QCheckBox("Don't show again")
    warn_row.addWidget(btn_warn_help)
    warn_row.addWidget(cb_warn_never)
    warn_row.addStretch(1)
    warn_row.addWidget(btn_warn_dismiss)
    warn_lay.addWidget(warn_lbl)
    warn_lay.addLayout(warn_row)
    warn_box.setVisible(False)
    panel_lay.addWidget(warn_box)

    # ---- Markers ----
    mk_box = QtWidgets.QGroupBox('Markers')
    mk_lay = QtWidgets.QVBoxLayout(mk_box)
    mk_row = QtWidgets.QHBoxLayout()
    cb_m1 = QtWidgets.QCheckBox('M1')
    cb_m1.setChecked(True)
    cb_m2 = QtWidgets.QCheckBox('M2')
    cb_active = QtWidgets.QComboBox()
    cb_active.addItems(['Active: 1', 'Active: 2'])
    cb_delta = QtWidgets.QCheckBox('Delta')
    mk_row.addWidget(cb_m1)
    mk_row.addWidget(cb_m2)
    mk_row.addWidget(cb_active, 1)
    mk_row.addWidget(cb_delta)
    mk_lay.addLayout(mk_row)
    marker_lbl = QtWidgets.QLabel('')
    marker_lbl.setStyleSheet('font-family:monospace; color:#e2e8f0;')
    marker_lbl.setWordWrap(True)
    mk_lay.addWidget(marker_lbl)
    panel_lay.addWidget(mk_box)

    # ---- Reference ----
    ref_box = QtWidgets.QGroupBox('Reference sweep')
    ref_lay = QtWidgets.QHBoxLayout(ref_box)
    btn_set_ref = QtWidgets.QPushButton('Set current')
    btn_clear_ref = QtWidgets.QPushButton('Clear')
    ref_lbl = QtWidgets.QLabel('none')
    ref_lbl.setStyleSheet('color:#94a3b8;')
    ref_lay.addWidget(btn_set_ref)
    ref_lay.addWidget(btn_clear_ref)
    ref_lay.addWidget(ref_lbl, 1)
    panel_lay.addWidget(ref_box)

    # ---- Readout ----
    stats_box = QtWidgets.QGroupBox('Readout')
    stats_lay = QtWidgets.QVBoxLayout(stats_box)
    status_lbl = QtWidgets.QLabel('Ready')
    status_lbl.setStyleSheet('color:#22c55e; font-family:monospace; font-weight:700;')
    status_lbl.setWordWrap(True)
    rate_lbl = QtWidgets.QLabel('')
    rate_lbl.setStyleSheet('color:#38bdf8; font-family:monospace; font-weight:700;')
    stats_lay.addWidget(status_lbl)
    stats_lay.addWidget(rate_lbl)
    panel_lay.addWidget(stats_box)

    # ---- SA measurement ----
    meas_box = QtWidgets.QGroupBox('SA Measure')
    meas_lay = QtWidgets.QVBoxLayout(meas_box)
    btn_m_peak = QtWidgets.QPushButton('Peak')
    btn_m_maxr = QtWidgets.QPushButton('Max >')
    btn_m_minl = QtWidgets.QPushButton('Min <')
    btn_m_center = QtWidgets.QPushButton('>Center')
    btn_m_noise = QtWidgets.QPushButton('Noise')
    btn_m_spurs = QtWidgets.QPushButton('Spurs')
    btn_m_harm = QtWidgets.QPushButton('Harm')
    btn_m_acpr = QtWidgets.QPushButton('ACPR')
    btn_m_bw3 = QtWidgets.QPushButton('-3 dB')
    btn_m_obw = QtWidgets.QPushButton('OBW')
    btn_m_snr = QtWidgets.QPushButton('SNR')
    meas_grid = QtWidgets.QGridLayout()
    for i, b in enumerate((btn_m_peak, btn_m_maxr, btn_m_minl)):
        meas_grid.addWidget(b, 0, i)
    for i, b in enumerate((btn_m_center, btn_m_noise, btn_m_spurs)):
        meas_grid.addWidget(b, 1, i)
    for i, b in enumerate((btn_m_harm, btn_m_acpr, btn_m_bw3)):
        meas_grid.addWidget(b, 2, i)
    for i, b in enumerate((btn_m_obw, btn_m_snr)):
        meas_grid.addWidget(b, 3, i)
    meas_lay.addLayout(meas_grid)
    meas_text = QtWidgets.QPlainTextEdit()
    meas_text.setReadOnly(True)
    meas_text.setMaximumHeight(110)
    meas_text.setStyleSheet('font-family:monospace;')
    reading_lbl = QtWidgets.QLabel('')
    reading_lbl.setWordWrap(True)
    reading_lbl.setStyleSheet('font-family:monospace; color:#cbd5e1;')
    meas_lay.addWidget(meas_text)
    meas_lay.addWidget(reading_lbl)
    panel_lay.addWidget(meas_box)

    # ---- Trace / RBW / zero span ----
    trace_box = QtWidgets.QGroupBox('Trace / RBW')
    tr_lay = QtWidgets.QVBoxLayout(trace_box)
    tr1 = QtWidgets.QHBoxLayout()
    cb_min = QtWidgets.QCheckBox('Min hold')
    cb_freeze = QtWidgets.QCheckBox('Freeze')
    btn_clear = QtWidgets.QPushButton('Clear')
    tr1.addWidget(cb_min)
    tr1.addWidget(cb_freeze)
    tr1.addWidget(btn_clear)
    tr_lay.addLayout(tr1)
    tr2 = QtWidgets.QHBoxLayout()
    fft_cb = QtWidgets.QComboBox()
    for n in (1024, 2048, 4096, 8192):
        fft_cb.addItem(f'FFT {n}', n)
    fft_cb.setCurrentIndex(fft_cb.findData(engine.fft_size))
    decay_cb = QtWidgets.QComboBox()
    for label, val in (('Decay off', 0.0), ('3 dB/s', 3.0), ('6 dB/s', 6.0), ('12 dB/s', 12.0)):
        decay_cb.addItem(label, val)
    tr2.addWidget(fft_cb)
    tr_lay.addLayout(tr2)
    tr_lay.addWidget(decay_cb)
    tr_det = QtWidgets.QHBoxLayout()
    det_cb = QtWidgets.QComboBox()
    det_cb.addItems(['rms', 'peak', 'sample', 'avg'])
    det_cb.setCurrentText(engine.detector)
    det_frames = QtWidgets.QSpinBox()
    det_frames.setRange(1, 8)
    det_frames.setValue(engine.detector_frames)
    tr_det.addWidget(QtWidgets.QLabel('Detector'))
    tr_det.addWidget(det_cb, 1)
    tr_det.addWidget(det_frames)
    tr_lay.addLayout(tr_det)
    tr_avg = QtWidgets.QHBoxLayout()
    avg_cb = QtWidgets.QComboBox()
    for label, val in (('Avg off', 0), ('Avg 4', 4), ('Avg 16', 16)):
        avg_cb.addItem(label, val)
    avg_cb.setCurrentIndex(max(0, avg_cb.findData(engine.avg_count)))
    smooth_cb = QtWidgets.QComboBox()
    for label, val in (('Smooth off', 1), ('VBW 3', 3), ('VBW 5', 5), ('VBW 9', 9)):
        smooth_cb.addItem(label, val)
    smooth_cb.setCurrentIndex(max(0, smooth_cb.findData(engine.smooth_bins)))
    tr_avg.addWidget(avg_cb)
    tr_avg.addWidget(smooth_cb)
    tr_lay.addLayout(tr_avg)
    tr_math = QtWidgets.QHBoxLayout()
    cb_track = QtWidgets.QCheckBox('Track')
    cb_subref = QtWidgets.QCheckBox('A-R')
    cb_norm = QtWidgets.QCheckBox('Norm')
    tr_math.addWidget(cb_track)
    tr_math.addWidget(cb_subref)
    tr_math.addWidget(cb_norm)
    tr_lay.addLayout(tr_math)
    tr3 = QtWidgets.QHBoxLayout()
    cb_zero = QtWidgets.QCheckBox('Zero span')
    cb_auto_trig = QtWidgets.QCheckBox('Auto trig')
    cb_auto_trig.setChecked(True)
    trig_level = QtWidgets.QDoubleSpinBox()
    trig_level.setRange(-140.0, 10.0)
    trig_level.setSuffix(' dBm')
    trig_level.setValue(-60.0)
    trig_level.setEnabled(False)
    trig_edge_cb = QtWidgets.QComboBox()
    trig_edge_cb.addItems(['rise', 'fall'])
    btn_trig_single = QtWidgets.QPushButton('Single')
    tr3.addWidget(cb_zero)
    tr3.addWidget(cb_auto_trig)
    tr3.addWidget(trig_level)
    tr_lay.addLayout(tr3)
    tr4 = QtWidgets.QHBoxLayout()
    tr4.addWidget(trig_edge_cb)
    tr4.addWidget(btn_trig_single)
    tr_lay.addLayout(tr4)
    panel_lay.addWidget(trace_box)

    # ---- Units / bands / limit ----
    disp_box = QtWidgets.QGroupBox('Display / Limit')
    d_lay = QtWidgets.QVBoxLayout(disp_box)
    d1 = QtWidgets.QGridLayout()
    unit_cb = QtWidgets.QComboBox()
    unit_cb.addItems(['dBm', 'dBmV', 'dBuV'])
    cb_bands = QtWidgets.QCheckBox('Bands')
    cb_limit = QtWidgets.QCheckBox('Limit')
    btn_limit_edit = QtWidgets.QPushButton('Edit...')
    d1.addWidget(unit_cb, 0, 0)
    d1.addWidget(cb_bands, 0, 1)
    d1.addWidget(cb_limit, 1, 0)
    d1.addWidget(btn_limit_edit, 1, 1)
    d_lay.addLayout(d1)
    panel_lay.addWidget(disp_box)

    # ---- Actions ----
    act_box = QtWidgets.QGroupBox('Actions')
    act_grid = QtWidgets.QGridLayout(act_box)
    btn_cal = QtWidgets.QPushButton('Calibration...')
    btn_display = QtWidgets.QPushButton('Display...')
    btn_png = QtWidgets.QPushButton('Save PNG...')
    btn_json = QtWidgets.QPushButton('Export JSON...')
    btn_ts = QtWidgets.QPushButton('Export Touchstone...')
    btn_loadcal = QtWidgets.QPushButton('Load Cal...')
    btn_csv = QtWidgets.QPushButton('Export CSV...')
    btn_save_setup = QtWidgets.QPushButton('Save setup...')
    btn_load_setup = QtWidgets.QPushButton('Load setup...')
    btn_txgen = QtWidgets.QPushButton('TX Generator...')
    act_grid.addWidget(btn_cal, 0, 0)
    act_grid.addWidget(btn_display, 0, 1)
    act_grid.addWidget(btn_png, 1, 0)
    act_grid.addWidget(btn_json, 1, 1)
    act_grid.addWidget(btn_ts, 2, 0)
    act_grid.addWidget(btn_loadcal, 2, 1)
    act_grid.addWidget(btn_csv, 3, 0)
    act_grid.addWidget(btn_save_setup, 3, 1)
    act_grid.addWidget(btn_load_setup, 4, 0)
    act_grid.addWidget(btn_txgen, 4, 1)
    panel_lay.addWidget(act_box)
    panel_lay.addStretch(1)

    def _mode_label_texts(mode: str):
        if mode == 'sa':
            start_lbl.setText('Center (MHz)')
            stop_lbl.setText('Span (MHz)')
        else:
            start_lbl.setText('Start (MHz)')
            stop_lbl.setText('Stop (MHz)')

    def _sync_spin_values(mode: str):
        if mode == 'sa':
            values = (engine.center_hz / 1e6, engine.span_hz / 1e6)
        else:
            values = (engine.start_hz / 1e6, engine.stop_hz / 1e6)
        for widget, value in ((start_spin, values[0]), (stop_spin, values[1])):
            widget.blockSignals(True)
            widget.setValue(value)
            widget.blockSignals(False)

    def _set_busy(busy: bool):
        state['busy'] = bool(busy)
        for widget in (mode_cb, start_spin, stop_spin, rx_spin, tx_spin, btn_single):
            widget.setEnabled(not busy)
        update_mode_warning()

    def apply_display(new: dict):
        display_state.update(new)
        for key, value in (
            ('display/line_width', new['line_width']),
            ('display/marker_size', new['marker_size']),
            ('display/marker_labels', new['marker_labels']),
            ('sa/show_live', new['sa_live']),
            ('sa/show_avg', new['sa_avg']),
            ('sa/show_maxhold', new['sa_max']),
        ):
            settings.setValue(key, value)
        settings.sync()
        apply_style()
        redraw_all()

    def apply_style():
        for mode in MarkerModel.MODES:
            for cell in chart_area.get_cells(mode):
                widget = getattr(cell, 'widget', None)
                if widget is None:
                    continue
                if isinstance(widget, CurveWidget):
                    widget.set_style(display_state['line_width'], display_state['marker_size'], display_state['marker_labels'])
                elif isinstance(widget, SmithChartWidget):
                    widget.marker_size = int(display_state['marker_size'])
                    widget.update()

    def update_markers_all():
        for mode in MarkerModel.MODES:
            marks = marker_model.widgets(mode)
            for cell in chart_area.get_cells(mode):
                widget = getattr(cell, 'widget', None)
                if hasattr(widget, 'set_markers'):
                    widget.set_markers(marks)

    def update_marker_label(snap: dict):
        mode = engine.mode
        st = marker_model.state(mode)
        rows = marker_rows(mode, snap, st['hz'][st['active']], display_state['unit'])
        rows += marker_model.delta(mode, snap)
        marker_lbl.setText('\n'.join(f'{k:12s} {v}' for k, v in rows))

    def _sync_marker_controls():
        st = marker_model.state(engine.mode)
        for cb, idx in ((cb_m1, 0), (cb_m2, 1)):
            cb.blockSignals(True)
            cb.setChecked(bool(st['on'][idx]))
            cb.blockSignals(False)
        cb_active.blockSignals(True)
        cb_active.setCurrentIndex(int(st['active']))
        cb_active.blockSignals(False)
        cb_delta.blockSignals(True)
        cb_delta.setChecked(bool(st['delta']))
        cb_delta.blockSignals(False)

    def open_mode_help(initial=None):
        dlg = ModeHelpDialog(win, initial or engine.mode)
        dlg.exec_()

    def update_mode_warning():
        mode = engine.mode
        calibrated = engine_cal_ready(mode, engine.cal_data)
        hidden = bool(settings.value(f'help/hide_{mode}', False))
        text = mode_warning(mode, calibrated, engine.loopback)
        if text and not hidden:
            if warn_lbl.text() != text:
                warn_lbl.setText(text)
            warn_box.setVisible(True)
        else:
            warn_box.setVisible(False)

    def dismiss_mode_warning():
        if cb_warn_never.isChecked():
            settings.setValue(f'help/hide_{engine.mode}', True)
            settings.sync()
        warn_box.setVisible(False)

    def _ref_series(mode: str, key: str):
        ref = ref_store.get(mode)
        if not ref or key not in ref['series']:
            return None
        return ref['freqs_hz'], ref['series'][key]

    REF_COLOR = QtGui.QColor(148, 163, 184, 90)

    def render_cells(snap: dict):
        mode = snap.get('mode')
        if mode not in CHARTS or 'freqs_hz' not in snap:
            return
        f = np.asarray(snap['freqs_hz'], dtype=np.float64)
        fm = f / 1e6
        sa_lo, sa_hi = -125.0, -10.0
        if mode == 'sa':
            hi = math.ceil((float(np.max(snap['max_hold_dbm'])) + 5.0) / 5.0) * 5.0
            lo = math.floor((float(np.median(snap['psd_dbm'])) - 15.0) / 5.0) * 5.0
            if hi - lo < 40.0:
                lo = hi - 40.0
            sa_lo, sa_hi = lo, hi
        for cell in chart_area.get_cells(mode):
            widget = getattr(cell, 'widget', None)
            cid = getattr(cell, 'chart_id', 'none')
            if widget is None or cid == 'none':
                continue
            if isinstance(widget, WaterfallWidget):
                u = display_state['unit']
                widget.set_range(dbm_to_unit(sa_lo, u), dbm_to_unit(sa_hi, u))
                if widget.isVisible() and time.monotonic() - meter['wf_t'] >= 0.033:
                    widget.push_row(dbm_to_unit_array(snap['psd_dbm'], u))
                    meter['wf_t'] = time.monotonic()
                continue
            if isinstance(widget, SmithChartWidget):
                best = int(np.argmin(snap['mag_db']))
                ref = _ref_series('s11', 's11')
                widget.set_reference(None if ref is None else ref[1])
                widget.set_gamma(snap['s11'], best, f)
                widget.set_markers(marker_model.widgets('s11'))
                continue
            traces = []
            if mode == 'sa':
                u = display_state['unit']
                if display_state.get('tracking'):
                    hz_peak = marker_search(f, np.asarray(snap['max_hold_dbm'], dtype=np.float64), None, 'peak')
                    if hz_peak is not None:
                        marker_model.set_hz('sa', marker_model.state('sa')['active'], hz_peak)
                        _sync_marker_controls()
                math_on = display_state.get('subtract_ref') or display_state.get('normalize')
                if math_on:
                    base = np.asarray(snap['psd_dbm'], dtype=np.float64)
                    if display_state.get('subtract_ref'):
                        ref = _ref_series('sa', 'psd_dbm')
                        if ref is not None:
                            base = base - np.interp(f, ref[0], np.asarray(ref[1], dtype=np.float64))
                    if display_state.get('normalize'):
                        base = base - float(np.max(snap['max_hold_dbm']))
                    widget.set_y_unit('dB')
                    widget.set_bands(SA_BANDS if display_state['bands'] else [])
                    widget.set_traces([(fm, base, '#38bdf8')], y_range=(float(np.max(base)) - 40.0, float(np.max(base)) + 5.0))
                    state['limit_result'] = None
                else:
                    ref = _ref_series('sa', 'psd_dbm')
                    if ref is not None:
                        traces.append((ref[0] / 1e6, dbm_to_unit_array(ref[1], u), REF_COLOR))
                    if display_state['sa_max']:
                        traces.append((fm, dbm_to_unit_array(snap['max_hold_dbm'], u), '#f59e0b'))
                    if display_state.get('show_min') and snap.get('min_hold_dbm') is not None:
                        traces.append((fm, dbm_to_unit_array(snap['min_hold_dbm'], u), '#a78bfa'))
                    if display_state['sa_avg']:
                        traces.append((fm, dbm_to_unit_array(snap['avg_dbm'], u), '#22c55e'))
                    if display_state['sa_live'] or not traces:
                        traces.append((fm, dbm_to_unit_array(snap['psd_dbm'], u), '#38bdf8'))
                    if display_state['limit_on'] and display_state['limit_points']:
                        pts = sorted(display_state['limit_points'])
                        lim = dbm_to_unit_array(np.interp(f, np.array([p[0] for p in pts]), np.array([p[1] for p in pts])), u)
                        traces.append((fm, lim, '#ef4444'))
                        state['limit_result'] = eval_limit_line(f, np.asarray(snap['max_hold_dbm']), display_state['limit_points'])
                    else:
                        state['limit_result'] = None
                    widget.set_y_unit(unit_label(u))
                    widget.set_bands(SA_BANDS if display_state['bands'] else [])
                    widget.set_traces(traces, y_range=(dbm_to_unit(sa_lo, u), dbm_to_unit(sa_hi, u)))
                widget.set_markers(marker_model.widgets('sa'))
            elif mode == 's21':
                key = {'s21_mag': 'mag_db', 's21_phase': 'phase_deg', 's21_gd': 'group_delay_ns'}.get(cid)
                if key is None or snap.get(key) is None:
                    continue
                ref = _ref_series('s21', key)
                if ref is not None:
                    traces.append((ref[0] / 1e6, ref[1], REF_COLOR))
                traces.append((fm, snap[key], '#22c55e' if key == 'mag_db' else ('#38bdf8' if key == 'phase_deg' else '#f59e0b')))
                y_range = None
                if key in ('mag_db', 'group_delay_ns'):
                    vals = np.asarray(snap[key], dtype=np.float64)
                    lo = math.floor((float(np.min(vals)) - 5.0) / 5.0) * 5.0
                    hi = math.ceil((float(np.max(vals)) + 5.0) / 5.0) * 5.0
                    y_range = (lo, hi)
                widget.set_traces(traces, y_range=y_range)
                widget.set_markers(marker_model.widgets('s21'))
            elif mode == 's11':
                key = {'s11_rl': 'mag_db', 's11_vswr': 'vswr'}.get(cid)
                if key is None or snap.get(key) is None:
                    continue
                values = np.clip(snap[key], 1.0, 10.0) if key == 'vswr' else snap[key]
                ref = _ref_series('s11', key)
                if ref is not None:
                    traces.append((ref[0] / 1e6, ref[1], REF_COLOR))
                traces.append((fm, values, '#f59e0b' if key == 'mag_db' else '#38bdf8'))
                widget.set_traces(traces)
                widget.set_markers(marker_model.widgets('s11'))
        update_markers_all()
        update_marker_label(snap)

    def render_zero_span(s: dict):
        state['pulse'] = s.get('pulse')
        t = np.asarray(s.get('time_s', []), dtype=np.float64)
        if t.size == 0:
            return
        u = display_state['unit']
        e = dbm_to_unit_array(s['env_dbm'], u)
        lo, hi = float(np.min(e)), float(np.max(e))
        if hi - lo < 10.0:
            hi = lo + 10.0
        for cell in chart_area.get_cells('sa'):
            w = getattr(cell, 'widget', None)
            if isinstance(w, CurveWidget) and getattr(cell, 'chart_id', '') == 'zero_span_time':
                w.set_y_unit(unit_label(u))
                w.set_traces([(t * 1e3, e, '#38bdf8')], y_range=(lo, hi))
        _reading()

    def redraw_all():
        snap = state['snap']
        if snap.get('mode') in CHARTS and 'freqs_hz' in snap:
            render_cells(snap)
        else:
            update_markers_all()
            update_marker_label(snap)

    def _measure_trace():
        s = state['snap']
        f = s.get('freqs_hz')
        y = s.get('max_hold_dbm') if s.get('max_hold_dbm') is not None else s.get('psd_dbm')
        if f is None or y is None:
            return None, None
        return np.asarray(f, dtype=np.float64), np.asarray(y, dtype=np.float64)

    def _active_hz():
        st = marker_model.state(engine.mode)
        return st['hz'][st['active']] if st['hz'][st['active']] is not None else engine.center_hz

    def _set_marker(hz):
        if hz is None:
            return
        st = marker_model.state(engine.mode)
        marker_model.set_hz(engine.mode, st['active'], hz)
        _sync_marker_controls()
        update_markers_all()
        update_marker_label(state['snap'])

    def _show_measure(lines):
        meas_text.setPlainText('\n'.join(lines))

    def _noise_bin_mh():
        s = state['snap']
        y = s.get('max_hold_dbm')
        if y is None:
            return None
        return float(np.percentile(10.0 ** (np.asarray(y) / 10.0), 10))

    def _reading():
        s = state['snap']
        rows = sa_reading(s, display_state['unit'], spurs=s.get('spurs'), acpr_db=s.get('acpr_db'),
                          bw3db_hz=s.get('bw3db_hz'), snr=s.get('snr_db'))
        if state.get('zero_span') and state.get('pulse'):
            p = state['pulse']
            if p.get('pulse_width_s') is not None:
                rows.append(f"Pulse {p['pulse_width_s']*1e3:.2f} ms  period {(p.get('period_s') or 0)*1e3:.2f} ms  duty {p['duty_pct']:.1f}%")
        if display_state['limit_on'] and state.get('limit_result'):
            lr = state['limit_result']
            rows.append(f"Limit {'PASS' if lr['pass'] else 'FAIL'}  margin {lr['worst_margin_db']:+.1f} dB @ {lr['worst_freq_hz']/1e6:.3f} MHz")
        text = '\n'.join(rows)
        if reading_lbl.text() != text:
            reading_lbl.setText(text)

    def m_peak():
        f, y = _measure_trace()
        if f is not None:
            _set_marker(marker_search(f, y, None, 'peak'))

    def m_maxr():
        f, y = _measure_trace()
        if f is not None:
            _set_marker(marker_search(f, y, _active_hz(), 'max', 'right'))

    def m_minl():
        f, y = _measure_trace()
        if f is not None:
            _set_marker(marker_search(f, y, _active_hz(), 'min', 'left'))

    def m_center():
        hz = _active_hz()
        if hz is not None:
            start_spin.setValue(hz / 1e6)

    def m_noise():
        f, y = _measure_trace()
        if f is None:
            return
        hz = _active_hz()
        nm = noise_marker_dbmhz(f, y, hz, state['snap'].get('rbw_hz', 879.0))
        _show_measure([f'Noise marker @ {hz/1e6:.4f} MHz', f'{nm:+.1f} dBm/Hz' if nm is not None else '--'])

    def m_spurs():
        f, y = _measure_trace()
        if f is None:
            return
        rows = find_spurs(f, y, float(np.max(y)), noise_bin_mw=_noise_bin_mh(), min_dbc=60.0, max_n=20)
        lines = [f"{'Freq MHz':>11} {'Level':>10} {'dBc':>8} {'dF kHz':>9}"]
        for r in rows:
            lines.append(f"{r['freq_hz']/1e6:11.4f} {dbm_to_unit(r['level_dbm'], display_state['unit']):10.1f} {r['dbc']:8.1f} {r['delta_hz']/1e3:9.1f}")
        _show_measure(lines if rows else ['No spurs above -60 dBc'])
        _reading()

    def m_harm():
        hz = _active_hz()
        if hz is None:
            return
        QtWidgets.QApplication.setOverrideCursor(QtCore.Qt.WaitCursor)
        try:
            rows = engine.measure_harmonics(hz, 5)
        finally:
            QtWidgets.QApplication.restoreOverrideCursor()
        if not rows:
            _show_measure(['Harmonics unavailable in simulation mode.'])
            return
        hr, thd = harmonic_rows(hz, rows)
        lines = [f"{'H':>2} {'Freq MHz':>11} {'Level':>10} {'dBc':>8}"]
        for r in hr:
            lines.append(f"{r['k']:2d} {r['freq_hz']/1e6:11.4f} {dbm_to_unit(r['level_dbm'], display_state['unit']):10.1f} {r['dbc']:8.1f}")
        if thd is not None:
            lines.append(f"THD {thd:+.1f} dB")
        _show_measure(lines)

    def m_acpr():
        s = state['snap']
        v = s.get('acpr_db')
        _show_measure([f'ACPR {v:+.1f} dBc' if v is not None else 'ACPR unavailable'])
        _reading()

    def m_bw3():
        f, y = _measure_trace()
        r = bandwidth_at_dbc(f, y, 3.0, center=engine.center_hz) if f is not None else None
        _show_measure([f"-3 dB BW {r['width_hz']/1e3:.2f} kHz ({r['low_hz']/1e6:.4f}..{r['high_hz']/1e6:.4f} MHz)" if r else '--'])

    def m_obw():
        f, y = _measure_trace()
        r = bandwidth_at_dbc(f, y, 20.0, center=engine.center_hz) if f is not None else None
        _show_measure([f"OBW(-20 dB) {r['width_hz']/1e3:.2f} kHz" if r else '--'])

    def m_snr():
        v = state['snap'].get('snr_db')
        _show_measure([f'SNR {v:.1f} dB' if v is not None else '--'])

    def _set_fft(size):
        size = int(size)
        if size == engine.fft_size:
            return
        engine.fft_size = size
        engine.reconfigure(engine.mode, engine.center_hz, engine.span_hz, engine.start_hz, engine.stop_hz,
                           engine.rx_gain_db, engine.tx_atten_db)
        status_lbl.setText(f'FFT {size}  RBW {RF_SAMPLE_RATE/size*1.5:.0f} Hz')
        redraw_all()

    def _toggle_zero(on):
        state['zero_span'] = bool(on)
        engine.zero_span = bool(on)
        for cell in chart_area.get_cells('sa'):
            if cell.chart_id in ('spectrum', 'zero_span_time'):
                idx = cell.combo.findData('zero_span_time' if on else 'spectrum')
                cell.combo.setCurrentIndex(idx)
                break
        redraw_all()

    def _update_trigger():
        engine.trig_edge = trig_edge_cb.currentText()
        engine.trig_level_db = None if cb_auto_trig.isChecked() else float(trig_level.value())
        trig_level.setEnabled(not cb_auto_trig.isChecked())

    def _apply_unit():
        display_state['unit'] = unit_cb.currentText()
        settings.setValue('sa/unit', display_state['unit'])
        redraw_all()

    def _edit_limit():
        text, _ = QtWidgets.QInputDialog.getMultiLineText(
            win, 'Limit line', 'One "freq_MHz, level_dBm" per line:',
            '\n'.join(f'{f/1e6:.3f}, {lvl:.1f}' for f, lvl in display_state['limit_points']) or '2485, -50\n2505, -50')
        if text is None:
            return
        pts = []
        for line in text.splitlines():
            parts = line.replace(';', ',').split(',')
            if len(parts) >= 2:
                try:
                    pts.append((float(parts[0]) * 1e6, float(parts[1])))
                except ValueError:
                    pass
        display_state['limit_points'] = pts
        redraw_all()

    def on_chart_changed(mode: str, index: int, chart_id: str):
        settings.setValue(f'chart/{mode}/{index}', chart_id)
        settings.sync()
        apply_style()
        redraw_all()

    def _default_marker_hz(mode: str) -> float:
        return engine.center_hz if mode == 'sa' else 0.5 * (engine.start_hz + engine.stop_hz)

    def _switch_mode(mode: str):
        if state['busy']:
            mode_cb.setCurrentText(engine.mode)
            return
        if mode != engine.mode:
            center, span = engine.center_hz, engine.span_hz
            start, stop = center - span * 0.5, center + span * 0.5
            gain, atten = rx_spin.value(), tx_spin.value()
            _mode_label_texts(mode)
            engine.reconfigure(mode, center, span, start, stop, gain, atten)
            _sync_spin_values(mode)
        chart_area.set_mode(mode)
        marker_model.ensure(mode, _default_marker_hz(mode))
        _sync_marker_controls()
        update_mode_warning()
        ref = ref_store.get(mode)
        ref_lbl.setText('none' if ref is None else f"{mode} @ {len(ref['freqs_hz'])} pts")
        apply_style()
        redraw_all()

    def _apply_cfg():
        if state['busy']:
            return
        mode = engine.mode
        if mode == 'sa':
            center = start_spin.value() * 1e6
            span = max(0.2e6, stop_spin.value() * 1e6)
            start, stop = center - span * 0.5, center + span * 0.5
        else:
            start = start_spin.value() * 1e6
            stop = max(start + 1e6, stop_spin.value() * 1e6)
            center, span = 0.5 * (start + stop), stop - start
        gain, atten = rx_spin.value(), tx_spin.value()
        with engine._lock:
            engine.center_hz, engine.span_hz = center, span
            engine.req_center_hz, engine.req_span_hz = center, span
            engine.start_hz, engine.stop_hz = start, stop
            engine.rx_gain_db, engine.tx_atten_db = gain, atten
            if engine.dev is not None:
                engine.dev.set_rx_gain(gain)
                if mode in ('s21', 's11'):
                    engine.dev.set_tx_atten(atten)
        marker_model.ensure(mode, center)
        redraw_all()

    mode_cb.currentTextChanged.connect(lambda m: _switch_mode(m))
    start_spin.valueChanged.connect(lambda _v: _apply_cfg())
    stop_spin.valueChanged.connect(lambda _v: _apply_cfg())
    rx_spin.valueChanged.connect(lambda _v: _apply_cfg())
    tx_spin.valueChanged.connect(lambda _v: _apply_cfg())
    btn_single.clicked.connect(lambda: engine._single_trigger.set())
    cb_m1.toggled.connect(lambda on: (marker_model.state(engine.mode)['on'].__setitem__(0, on), redraw_all()))
    cb_m2.toggled.connect(lambda on: (marker_model.state(engine.mode)['on'].__setitem__(1, on), redraw_all()))
    cb_active.currentIndexChanged.connect(lambda i: (marker_model.state(engine.mode).__setitem__('active', int(i)), update_markers_all(), update_marker_label(state['snap'])))
    cb_delta.toggled.connect(lambda on: (marker_model.state(engine.mode).__setitem__('delta', bool(on)), update_marker_label(state['snap'])))

    def set_reference():
        if ref_store.set_from_snapshot(engine.mode, state['snap']):
            points = len(state['snap'].get('freqs_hz', []))
            ref_lbl.setText(f'{engine.mode} @ {points} pts')
            redraw_all()

    def clear_reference():
        ref_store.clear(engine.mode)
        ref_lbl.setText('none')
        redraw_all()

    btn_set_ref.clicked.connect(set_reference)
    btn_clear_ref.clicked.connect(clear_reference)

    def open_calibration():
        dlg = CalibrationDialog(win, engine, engine.mode, settings.value('cal/last_file', '') or args.cal_file, _set_busy)
        dlg.exec_()
        update_mode_warning()
        settings.setValue('cal/last_file', dlg.file_edit.text().strip())
        settings.sync()

    def open_display():
        dlg = DisplayDialog(win, display_state, apply_display)
        dlg.exec_()

    def _default_dir():
        return state['last_dir'] or str(Path.cwd())

    def save_png():
        path, _ = QtWidgets.QFileDialog.getSaveFileName(win, 'Save chart PNG', str(Path(_default_dir()) / 'vna_sa.png'), 'PNG (*.png)')
        if not path:
            return
        if chart_area.grab().save(path):
            state['last_dir'] = str(Path(path).parent)
            settings.setValue('files/last_dir', state['last_dir'])
            status_lbl.setText(f'Saved {path}')

    def export_json():
        path, _ = QtWidgets.QFileDialog.getSaveFileName(win, 'Export JSON', str(Path(_default_dir()) / 'vna_sa.json'), 'JSON (*.json)')
        if not path:
            return
        Path(path).write_text(json.dumps(snap_to_jsonable(engine.snapshot()), indent=2), encoding='utf-8')
        state['last_dir'] = str(Path(path).parent)
        settings.setValue('files/last_dir', state['last_dir'])
        status_lbl.setText(f'Exported {path}')

    def export_touchstone():
        snap = engine.snapshot()
        mode = snap.get('mode')
        if mode not in ('s21', 's11') or 'freqs_hz' not in snap:
            status_lbl.setText('Touchstone export needs S21/S11 data.')
            return
        ext = '.s1p' if mode == 's11' else '.s2p'
        path, _ = QtWidgets.QFileDialog.getSaveFileName(win, 'Export Touchstone', str(Path(_default_dir()) / f'vna_sa{ext}'), f'Touchstone (*{ext})')
        if not path:
            return
        write_touchstone(path, snap['freqs_hz'], s11=snap.get('s11'), s21=snap.get('s21'))
        state['last_dir'] = str(Path(path).parent)
        settings.setValue('files/last_dir', state['last_dir'])
        status_lbl.setText(f'Exported {path}')

    def load_cal():
        path, _ = QtWidgets.QFileDialog.getOpenFileName(win, 'Load calibration', _default_dir(), 'JSON (*.json)')
        if not path:
            return
        try:
            data = load_calibration_file(path)
        except Exception as exc:
            status_lbl.setText(f'Cal load failed: {exc}')
            return
        with engine._lock:
            engine.cal_data = data
        update_mode_warning()
        settings.setValue('cal/last_file', path)
        status_lbl.setText(f'Loaded cal {path}')

    btn_cal.clicked.connect(open_calibration)
    btn_display.clicked.connect(open_display)
    btn_png.clicked.connect(save_png)
    btn_json.clicked.connect(export_json)
    btn_ts.clicked.connect(export_touchstone)
    btn_loadcal.clicked.connect(load_cal)
    btn_mode_help.clicked.connect(lambda: open_mode_help())
    btn_warn_help.clicked.connect(lambda: open_mode_help(engine.mode))
    btn_warn_dismiss.clicked.connect(dismiss_mode_warning)

    btn_m_peak.clicked.connect(m_peak)
    btn_m_maxr.clicked.connect(m_maxr)
    btn_m_minl.clicked.connect(m_minl)
    btn_m_center.clicked.connect(m_center)
    btn_m_noise.clicked.connect(m_noise)
    btn_m_spurs.clicked.connect(m_spurs)
    btn_m_harm.clicked.connect(m_harm)
    btn_m_acpr.clicked.connect(m_acpr)
    btn_m_bw3.clicked.connect(m_bw3)
    btn_m_obw.clicked.connect(m_obw)
    btn_m_snr.clicked.connect(m_snr)
    cb_min.toggled.connect(lambda on: (display_state.__setitem__('show_min', bool(on)), redraw_all()))
    cb_freeze.toggled.connect(lambda on: state.__setitem__('freeze', bool(on)))
    btn_clear.clicked.connect(lambda: (engine.clear_traces(), redraw_all()))
    fft_cb.currentIndexChanged.connect(lambda _i: _set_fft(fft_cb.currentData()))
    decay_cb.currentIndexChanged.connect(lambda _i: setattr(engine, 'max_decay_db', float(decay_cb.currentData())))
    det_cb.currentTextChanged.connect(lambda v: setattr(engine, 'detector', v))
    det_frames.valueChanged.connect(lambda v: setattr(engine, 'detector_frames', int(v)))
    avg_cb.currentIndexChanged.connect(lambda _i: setattr(engine, 'avg_count', int(avg_cb.currentData())))
    smooth_cb.currentIndexChanged.connect(lambda _i: setattr(engine, 'smooth_bins', int(smooth_cb.currentData())))
    cb_track.toggled.connect(lambda on: display_state.__setitem__('tracking', bool(on)))
    cb_subref.toggled.connect(lambda on: (display_state.__setitem__('subtract_ref', bool(on)), redraw_all()))
    cb_norm.toggled.connect(lambda on: (display_state.__setitem__('normalize', bool(on)), redraw_all()))
    cb_zero.toggled.connect(_toggle_zero)
    cb_auto_trig.toggled.connect(lambda _on: _update_trigger())
    trig_level.valueChanged.connect(lambda _v: _update_trigger())
    trig_edge_cb.currentTextChanged.connect(lambda _v: _update_trigger())
    btn_trig_single.clicked.connect(lambda: engine._single_trigger.set())
    unit_cb.currentTextChanged.connect(lambda _v: _apply_unit())
    cb_bands.toggled.connect(lambda on: (display_state.__setitem__('bands', bool(on)), settings.setValue('sa/bands', bool(on)), redraw_all()))
    cb_limit.toggled.connect(lambda on: (display_state.__setitem__('limit_on', bool(on)), settings.setValue('sa/limit_on', bool(on)), redraw_all()))
    btn_limit_edit.clicked.connect(_edit_limit)

    def save_setup():
        path, _ = QtWidgets.QFileDialog.getSaveFileName(win, 'Save setup', str(Path(_default_dir()) / 'vna_sa_setup.json'), 'JSON (*.json)')
        if not path:
            return
        setup = {
            'version': 1, 'mode': engine.mode, 'center_hz': engine.center_hz, 'span_hz': engine.span_hz,
            'fft_size': engine.fft_size, 'rx_gain': engine.rx_gain_db, 'tx_atten': engine.tx_atten_db,
            'ch_bw': engine.ch_bw_hz, 'unit': display_state['unit'], 'max_decay': engine.max_decay_db,
            'zero_span': engine.zero_span, 'trig_level': engine.trig_level_db, 'trig_edge': engine.trig_edge,
            'limit': display_state['limit_points'], 'bands': display_state['bands'],
        }
        Path(path).write_text(json.dumps(setup, indent=2), encoding='utf-8')
        status_lbl.setText(f'Saved setup {path}')

    def load_setup():
        path, _ = QtWidgets.QFileDialog.getOpenFileName(win, 'Load setup', _default_dir(), 'JSON (*.json)')
        if not path:
            return
        try:
            data = json.loads(Path(path).read_text(encoding='utf-8'))
            center = float(data.get('center_hz', engine.center_hz))
            span = float(data.get('span_hz', engine.span_hz))
            start, stop = center - 0.5 * span, center + 0.5 * span
            engine.fft_size = int(data.get('fft_size', engine.fft_size))
            engine.ch_bw_hz = float(data.get('ch_bw', engine.ch_bw_hz))
            engine.max_decay_db = float(data.get('max_decay', engine.max_decay_db))
            engine.zero_span = bool(data.get('zero_span', engine.zero_span))
            engine.trig_level_db = data.get('trig_level')
            engine.trig_edge = data.get('trig_edge', engine.trig_edge)
            gain = float(data.get('rx_gain', engine.rx_gain_db))
            atten = float(data.get('tx_atten', engine.tx_atten_db))
            engine.reconfigure('sa', center, span, start, stop, gain, atten)
            display_state['unit'] = data.get('unit', display_state['unit'])
            display_state['limit_points'] = [tuple(p) for p in data.get('limit', [])]
            display_state['bands'] = bool(data.get('bands', display_state['bands']))
            _sync_spin_values('sa')
            rx_spin.setValue(gain)
            tx_spin.setValue(atten)
            unit_cb.setCurrentText(display_state['unit'] if display_state['unit'] in ('dBm', 'dBmV', 'dBuV') else 'dBm')
            cb_bands.setChecked(display_state['bands'])
            cb_zero.setChecked(engine.zero_span)
            status_lbl.setText(f'Loaded setup {path}')
        except Exception as exc:
            status_lbl.setText(f'Setup load failed: {exc}')

    def export_csv():
        snap = engine.snapshot()
        if 'freqs_hz' not in snap:
            return
        path, _ = QtWidgets.QFileDialog.getSaveFileName(win, 'Export CSV', str(Path(_default_dir()) / 'vna_sa_trace.csv'), 'CSV (*.csv)')
        if not path:
            return
        keys = [k for k in ('psd_dbm', 'max_hold_dbm', 'avg_dbm', 'min_hold_dbm') if snap.get(k) is not None]
        cols = [np.asarray(snap['freqs_hz'], dtype=np.float64) / 1e6] + [np.asarray(snap[k], dtype=np.float64) for k in keys]
        np.savetxt(path, np.column_stack(cols), delimiter=',', header=','.join(['freq_MHz'] + keys), comments='')
        state['last_dir'] = str(Path(path).parent)
        settings.setValue('files/last_dir', state['last_dir'])
        status_lbl.setText(f'Exported {path}')

    def open_txgen():
        dlg = TxGeneratorDialog(win, engine.center_hz)
        state['tx_dialog'] = dlg
        dlg.show()

    btn_save_setup.clicked.connect(save_setup)
    btn_load_setup.clicked.connect(load_setup)
    btn_csv.clicked.connect(export_csv)
    btn_txgen.clicked.connect(open_txgen)

    unit_cb.setCurrentText(display_state['unit'] if display_state['unit'] in ('dBm', 'dBmV', 'dBuV') else 'dBm')
    cb_bands.setChecked(display_state['bands'])
    cb_limit.setChecked(display_state['limit_on'])
    cb_auto_trig.setChecked(engine.trig_level_db is None)
    trig_edge_cb.setCurrentText(engine.trig_edge)
    _update_trigger()

    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+1'), win, lambda: mode_cb.setCurrentText('sa'))
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+2'), win, lambda: mode_cb.setCurrentText('s21'))
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+3'), win, lambda: mode_cb.setCurrentText('s11'))
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+D'), win, open_display)
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+K'), win, open_calibration)
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+R'), win, set_reference)
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+S'), win, save_png)
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+H'), win, lambda: open_mode_help())
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+G'), win, open_txgen)

    _mode_label_texts(engine.mode)
    _sync_spin_values(engine.mode)
    marker_model.ensure(engine.mode, _default_marker_hz(engine.mode))
    _st0 = marker_model.state(engine.mode)
    _st0['on'] = [True, False]
    _st0['active'] = 0
    _st0['delta'] = False
    _st0['hz'][0] = _default_marker_hz(engine.mode)
    _sync_marker_controls()
    chart_area.set_mode(engine.mode)
    if engine.zero_span:
        _toggle_zero(True)
        cb_zero.blockSignals(True)
        cb_zero.setChecked(True)
        cb_zero.blockSignals(False)
    apply_style()
    update_mode_warning()

    meter = {
        't0': time.monotonic(), 'n': 0, 'fps': 0.0,
        'sw0': 0, 'sw_t0': time.monotonic(), 'swps': 0.0,
        'last_sweeps': -1, 'last_mode': None, 'wf_t': 0.0, 'msg': '',
    }

    def _status_message(s: dict) -> str:
        mode = s.get('mode')
        if mode == 'sa':
            msg = (
                f"Peak {s['peak_freq_hz']/1e6:.2f}M {s['peak_dbm']:+.1f}dBm | "
                f"ChPwr {s['ch_pwr_dbm']:+.1f}dBm C/N {s['cnr_db']:.1f}dB"
            )
            if 'burst_duty_pct' in s:
                msg += f" | {s['burst_duty_pct']:.0f}%@{s['burst_rate_hz']:.0f}/s"
            if s.get('obw_hold_hz'):
                msg += f" | OBW {s['obw_hold_hz']/1e6:.2f}M"
            return msg
        if mode == 's21':
            tag = 'LOOPBACK' if engine.loopback else ('CAL' if s.get('calibrated') else 'RAW')
            return f"S21 {tag} | Peak {s['peak_db']:+.2f} dB @ {s['peak_freq_hz']/1e6:.2f} MHz"
        if mode == 's11':
            z = s['best_z_ohm']
            tag = 'SOL' if s.get('calibrated') else 'RAW'
            return (
                f"S11 {tag} | Best {s['best_rl_db']:.1f} dB "
                f"VSWR {s['best_vswr']:.2f} ({z.real:.1f}{z.imag:+.1f}j) @ {s['best_freq_hz']/1e6:.2f} MHz"
            )
        return ''

    def _tick():
        now = time.monotonic()
        meter['n'] += 1
        if now - meter['t0'] >= 0.5:
            meter['fps'] = meter['n'] / (now - meter['t0'])
            meter['n'] = 0
            meter['t0'] = now
        s = engine.snapshot()
        state['snap'] = s
        mode = s.get('mode')
        sweeps = s.get('sweeps', 0)
        if sweeps != meter['last_sweeps'] or mode != meter['last_mode']:
            if now - meter['sw_t0'] >= 0.5:
                meter['swps'] = max(0, sweeps - meter['sw0']) / (now - meter['sw_t0'])
                meter['sw0'] = sweeps
                meter['sw_t0'] = now
            meter['last_sweeps'], meter['last_mode'] = sweeps, mode
            if state.get('freeze') and mode == 'sa':
                pass
            elif s.get('zero_span'):
                render_zero_span(s)
                pulse = s.get('pulse') or {}
                meter['msg'] = (
                    f"Zero span @ {engine.center_hz/1e6:.4f} MHz | "
                    f"pulse {(pulse.get('pulse_width_s') or 0)*1e3:.2f} ms "
                    f"duty {pulse.get('duty_pct', 0):.1f}%"
                )
            elif 'freqs_hz' in s:
                render_cells(s)
                if mode == 'sa':
                    _reading()
                meter['msg'] = _status_message(s)
        rate = f"{meter['swps']:.0f} sw/s {meter['fps']:.0f} fps"
        if rate != rate_lbl.text():
            rate_lbl.setText(rate)
        if meter['msg'] and meter['msg'] != status_lbl.text():
            status_lbl.setText(meter['msg'])

    def _save_settings():
        dlg = state.get('tx_dialog')
        if dlg is not None and getattr(dlg, 'source', None) is not None:
            dlg.source.stop()
            dlg.source = None
        settings.setValue('window/geometry', win.saveGeometry())
        settings.setValue('splitter/main', splitter.saveState())
        settings.setValue('display/line_width', display_state['line_width'])
        settings.setValue('display/marker_size', display_state['marker_size'])
        settings.setValue('display/marker_labels', display_state['marker_labels'])
        settings.setValue('sa/show_live', display_state['sa_live'])
        settings.setValue('sa/show_avg', display_state['sa_avg'])
        settings.setValue('sa/show_maxhold', display_state['sa_max'])
        settings.sync()

    app.aboutToQuit.connect(_save_settings)
    win._tick_gui = _tick
    timer = QtCore.QTimer(win)
    timer.timeout.connect(_tick)
    fps = max(5.0, min(60.0, float(getattr(args, 'fps', 30.0))))
    timer.start(max(10, int(round(1000.0 / fps))))

    if args.duration > 0:
        QtCore.QTimer.singleShot(int(args.duration * 1000), win.close)

    win.show()
    rc = app.exec_()
    timer.stop()
    return rc


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description='Standalone PlutoSky 7020 Spectrum Analyzer & 2R2T VNA')
    p.add_argument('--board', choices=['rx', 'tx'], default='rx', help='Which bench board to turn into VNA/SA (rx=.200, tx=.201)')
    p.add_argument('--uri', default='', help='Explicit libiio URI (e.g. ip:192.168.5.200)')
    p.add_argument('--mode', choices=['sa', 's21', 's11'], default='sa', help='Instrument mode')
    p.add_argument('--source', choices=['iio', 'pl'], default='iio', help='SA spectrum source: raw libiio host FFT or PL sa_daemon frames')
    p.add_argument('--pl-host', default='192.168.5.200', help='sa_daemon host (PL source)')
    p.add_argument('--pl-port', type=int, default=9902, help='sa_daemon UDP port (PL source)')
    p.add_argument('--pl-fs-in', type=float, default=61_440_000,
                   help='AD9361 RX sample rate used with --source pl (Hz)')
    p.add_argument('--pl-decim', type=int, default=6,
                   help='PL DDC decimation as log2(R) with --source pl')
    p.add_argument('--pl-hold', action='store_true',
                   help='enable the PL max-hold trace (--source pl)')
    p.add_argument('--pl-cal', default='',
                   help='frequency-dependent PL calibration JSON: freqs_hz + offset_db')
    p.add_argument('--center-freq', type=float, default=100.0e6, help='SA center frequency in Hz')
    p.add_argument('--span', type=float, default=1.0e6, help='SA span in Hz (<=1.8M real-time, >1.8M stepped wideband)')
    p.add_argument('--start-freq', type=float, default=None, help='VNA sweep start frequency in Hz')
    p.add_argument('--stop-freq', type=float, default=None, help='VNA sweep stop frequency in Hz')
    p.add_argument('--points', type=int, default=51, help='VNA sweep frequency points (default 51)')
    p.add_argument('--avg', type=int, default=2, help='FFT averages per VNA frequency point')
    p.add_argument('--ch-bw', type=float, default=200_000.0, help='SA channel power integration BW in Hz')
    p.add_argument('--fft-size', type=int, choices=[1024, 2048, 4096, 8192], default=4096, help='SA FFT size / RBW')
    p.add_argument('--zero-span', action='store_true', help='SA zero-span (power vs time) mode')
    p.add_argument('--trig-level', type=float, default=None, help='Zero-span trigger level in dBm')
    p.add_argument('--trig-edge', choices=['rise', 'fall'], default='rise', help='Zero-span trigger edge')
    p.add_argument('--max-decay', type=float, default=0.0, help='Max-hold decay in dB/s (0=off)')
    p.add_argument('--unit', choices=['dBm', 'dBmV', 'dBuV', 'Vrms'], default='dBm', help='SA display unit')
    p.add_argument('--detector', choices=['rms', 'peak', 'sample', 'avg'], default='rms', help='SA detector')
    p.add_argument('--detector-frames', type=int, default=3, help='Frames per tile for peak/avg detectors')
    p.add_argument('--avg-count', type=int, choices=[0, 4, 16], default=0, help='Trace average count (0=default EMA)')
    p.add_argument('--smooth-bins', type=int, choices=[1, 3, 5, 9], default=1, help='VBW-style moving average bins')
    p.add_argument('--rx-gain', type=float, default=35.0, help='AD9361 manual RX gain in dB')
    p.add_argument('--tx-atten', type=float, default=30.0, help='AD9361 TX attenuation in dB (>=15 dB safe with PGA-102+)')
    p.add_argument('--cal-offset-db', type=float, default=DEFAULT_CAL_OFFSET_DB, help='SA SMA 0 dBFS power calibration offset (dB)')
    p.add_argument('--scalar-rx1', action='store_true', help='Use 1-port |RX1| scalar S21 without splitter reference')
    p.add_argument('--loopback', action='store_true', help='2R2T self-test: drive TX1->RX1 and TX2->RX2, plot raw RX2/RX1 ratio (no cal)')
    p.add_argument('--cal-file', default='', help='JSON calibration file for SOL / Thru-Iso')
    p.add_argument('--cal-step', choices=['thru', 'iso', 'short', 'open', 'load'], default='', help='Measure and save one cal standard')
    p.add_argument('--touchstone-out', default='', help='Export VNA result to .s1p or .s2p Touchstone file')
    p.add_argument('--json-out', default='', help='Export final sweep trace & summary to JSON')
    p.add_argument('--simulate', action='store_true', help='Run offline RF simulation without PlutoSky hardware')
    p.add_argument('--sim-mod', choices=['cw', 'bpsk', 'qpsk', 'qam16', 'ofdm', 'fm', 'gmsk'], default='cw',
                   help='Simulated SA signal modulation (--simulate only)')
    p.add_argument('--sim-snr', type=float, default=None, help='Simulated in-channel SNR in dB (default: thermal noise floor)')
    p.add_argument('--sim-duty', type=float, default=100.0, help='Simulated burst duty %% (100 = continuous, --simulate only)')
    p.add_argument('--sim-rate', type=float, default=40.0, help='Simulated burst rate in Hz (--simulate only)')
    p.add_argument('--sa-rx', type=int, choices=[1, 2], default=1, help='SA receive channel RX1/RX2 (VNA modes ignore)')
    p.add_argument('--passive', action='store_true', help='Read-only SA tap of cf-ad9361-lpc without writing ad9361-phy')
    p.add_argument('--burst-monitor', action='store_true', help='Measure burst duty/rate at center LO (SA only, adds ~110 ms/sweep)')
    p.add_argument('--ensure-pl-bypass', action='store_true', help='Reset custom FPGA slot (0x43C00000) to bypass via SSH')
    p.add_argument('--headless', action='store_true', help='Run CLI sweep without PyQt5 GUI')
    p.add_argument('--sweeps', type=int, default=1, help='Number of sweeps in --headless mode (0=continuous)')
    p.add_argument('--duration', type=float, default=0.0, help='Auto-close GUI after N seconds')
    p.add_argument('--fps', type=float, default=30.0, help='GUI refresh rate in Hz (5..60, default 30)')
    p.add_argument('--no-settings', action='store_true', help='Do not read/write GUI QSettings (also VNA_SA_NO_SETTINGS=1)')
    return p


def _export_results(snap: dict, args: argparse.Namespace):
    if args.touchstone_out and snap.get('mode') in ('s21', 's11'):
        write_touchstone(args.touchstone_out, snap['freqs_hz'], s11=snap.get('s11'), s21=snap.get('s21'))
    if args.json_out:
        out = {}
        for k, v in snap.items():
            if isinstance(v, np.ndarray):
                if np.iscomplexobj(v):
                    out[k] = [[float(z.real), float(z.imag)] for z in v]
                else:
                    out[k] = [float(x) for x in v]
            elif isinstance(v, complex):
                out[k] = [float(v.real), float(v.imag)]
            else:
                out[k] = v
        p = Path(args.json_out)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(out, indent=2) + '\n', encoding='utf-8')


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    if args.mode in ('s21', 's11') and args.start_freq is None and args.stop_freq is None:
        args.start_freq = max(70.0e6, args.center_freq - 25.0e6)
        args.stop_freq = min(6000.0e6, args.center_freq + 25.0e6)

    engine = VnaSaEngine(args)
    stop_flag = {'stop': False}

    def _on_sig(_s, _f):
        stop_flag['stop'] = True

    signal.signal(signal.SIGINT, _on_sig)
    signal.signal(signal.SIGTERM, _on_sig)

    try:
        if args.cal_step:
            engine.capture_cal_standard(args.cal_step, args.cal_file)
            print(f'[vna-sa] saved calibration step={args.cal_step} -> {args.cal_file or "(in-memory)"}')
            if args.headless:
                return 0

        if args.headless:
            count = 0
            while not stop_flag['stop']:
                s = engine.step_once()
                count += 1
                if s['mode'] == 'sa' and s.get('zero_span'):
                    p = s.get('pulse') or {}
                    print(
                        f"[sa-zs] sweep={s['sweeps']} trig={s.get('trigger_level_dbm')} "
                        f"pulse={p.get('pulse_width_s')} period={p.get('period_s')} duty={p.get('duty_pct')}"
                    )
                elif s['mode'] == 'sa':
                    line = (
                        f"[sa] sweep={s['sweeps']} peak={s['peak_freq_hz']/1e6:.3f} MHz ({s['peak_dbm']:+.2f} dBm) "
                        f"ch_pwr={s['ch_pwr_dbm']:+.2f} dBm noise={s['noise_floor_dbm']:+.2f} dBm C/N={s['cnr_db']:.1f} dB"
                    )
                    if s.get('obw_live_hz'):
                        line += f" obw={s['obw_live_hz']/1e6:.2f}MHz"
                    if 'burst_duty_pct' in s:
                        line += f" burst={s['burst_duty_pct']:.0f}%@{s['burst_rate_hz']:.0f}/s"
                    print(line)
                elif s['mode'] == 's21':
                    print(
                        f"[s21] sweep={s['sweeps']} cal={s['calibrated']} peak={s['peak_db']:+.2f} dB @ "
                        f"{s['peak_freq_hz']/1e6:.3f} MHz min={s['min_db']:+.2f} dB"
                    )
                else:
                    z = s['best_z_ohm']
                    print(
                        f"[s11] sweep={s['sweeps']} cal={s['calibrated']} best_RL={s['best_rl_db']:.2f} dB "
                        f"VSWR={s['best_vswr']:.2f} Z={z.real:.1f}{z.imag:+.1f}j Ohm @ {s['best_freq_hz']/1e6:.3f} MHz"
                    )
                _export_results(s, args)
                if args.sweeps > 0 and count >= args.sweeps:
                    break
            return 0

        engine.start(continuous=True)
        return _launch_gui(engine, args)
    finally:
        engine.close()


if __name__ == '__main__':
    raise SystemExit(main())
