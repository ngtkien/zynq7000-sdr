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
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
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


def ensure_pl_bypass(uri_or_ip: str, user: str = 'root', password: str = 'analog') -> bool:
    """Optionally force custom fpga-platform OFDM slot into raw bypass mode via SSH."""
    ip = uri_or_ip[3:] if uri_or_ip.startswith('ip:') else uri_or_ip
    if ':' in ip:
        return False
    tmp_dir = tempfile.mkdtemp(prefix='vnasa_ssh_')
    ask_path = os.path.join(tmp_dir, 'ask.sh')
    try:
        with open(ask_path, 'w') as fh:
            fh.write(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(password)}\n")
        os.chmod(ask_path, 0o700)
        env = os.environ.copy()
        env['SSH_ASKPASS'] = ask_path
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        cmd = (
            'mag=$(devmem 0x43C00000 2>/dev/null || echo 0); '
            'case "$mag" in 0x*) '
            'devmem 0x43C0000C 32 0x00000083; '
            'devmem 0x43C00050 32 0x00000001; '
            'devmem 0x43C00090 32 0x00000000 2>/dev/null || true;; '
            'esac'
        )
        subprocess.run(
            [
                'ssh', '-o', 'StrictHostKeyChecking=accept-new',
                '-o', f'UserKnownHostsFile={os.path.join(tmp_dir, "known_hosts")}',
                '-o', 'ConnectTimeout=4', '-o', 'LogLevel=ERROR',
                f'{user}@{ip}', cmd,
            ],
            env=env,
            capture_output=True,
            timeout=6.0,
            check=True,
        )
        return True
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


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
    lines = ['! PlutoSky 7020 VNA export', '# Hz S RI R 50']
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
    ):
        self.uri = str(uri)
        self.two_rx = bool(two_rx)
        self.enable_tx = bool(enable_tx)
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

            lib.iio_channel_attr_write_bool(self._rx0, b'filter_fir_en', False)
            lib.iio_channel_attr_write_bool(self._tx0, b'filter_fir_en', False)
            _chk(lib.iio_channel_attr_write_longlong(self._rx0, b'sampling_frequency', self.sample_rate), 'rx fs')
            _chk(lib.iio_channel_attr_write_longlong(self._tx0, b'sampling_frequency', self.sample_rate), 'tx fs')
            _chk(lib.iio_channel_attr_write_longlong(self._rx0, b'rf_bandwidth', 1_800_000), 'rx rf_bw')
            _chk(lib.iio_channel_attr_write_longlong(self._tx0, b'rf_bandwidth', 1_800_000), 'tx rf_bw')

            self.set_rx_gain(self.rx_gain_db)
            if self._tx1:
                lib.iio_channel_attr_write_double(self._tx1, b'hardwaregain', -89.75)
            self.set_tx_atten(self.tx_atten_db if self.enable_tx else 89.75)

            rx_dev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-lpc')
            if not rx_dev:
                raise RuntimeError('cf-ad9361-lpc not found')
            ch_names = (b'voltage0', b'voltage1', b'voltage2', b'voltage3') if self.two_rx else (b'voltage0', b'voltage1')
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
                for nm in (b'voltage2', b'voltage3'):
                    ch = lib.iio_device_find_channel(tx_dev, nm, True)
                    if ch:
                        lib.iio_channel_disable(ch)
                for nm in (b'voltage0', b'voltage1'):
                    ch = lib.iio_device_find_channel(tx_dev, nm, True)
                    lib.iio_channel_enable(ch)
                n_tx = 2400  # Exact 250 cycles of -250 kHz @ 2.4 MSPS
                self.tx_buf = lib.iio_device_create_buffer(tx_dev, n_tx, True)
                if not self.tx_buf:
                    raise RuntimeError('Failed to create cyclic TX IIO buffer (another process/IIO client may hold the buffer -EBUSY)')
                t = np.arange(n_tx, dtype=np.float64) / float(self.sample_rate)
                tone = 0.70 * np.exp(1j * 2.0 * np.pi * VNA_TX_NCO_HZ * t)
                ptr = lib.iio_buffer_start(self.tx_buf)
                arr_t = ctypes.c_int16 * (n_tx * 2)
                tx_view = np.ctypeslib.as_array(arr_t.from_address(ptr)).reshape(n_tx, 2)
                tx_view[:, 0] = np.clip(np.rint(tone.real * 2047.0), -2047, 2047).astype(np.int16) << 4
                tx_view[:, 1] = np.clip(np.rint(tone.imag * 2047.0), -2047, 2047).astype(np.int16) << 4
                _chk(lib.iio_buffer_push(self.tx_buf), 'cyclic tx push')
        except Exception:
            self.close()
            raise

    def set_rx_gain(self, rx_gain_db: float):
        with self._lock:
            self.rx_gain_db = min(73.0, max(-3.0, float(rx_gain_db)))
            lib = get_libiio().lib
            for ch in (self._rx0, self._rx1):
                if ch:
                    lib.iio_channel_attr_write(ch, b'gain_control_mode', b'manual')
                    lib.iio_channel_attr_write_double(ch, b'hardwaregain', self.rx_gain_db)

    def set_tx_atten(self, tx_atten_db: float):
        with self._lock:
            self.tx_atten_db = min(89.75, max(0.0, abs(float(tx_atten_db))))
            if self._tx0:
                get_libiio().lib.iio_channel_attr_write_double(self._tx0, b'hardwaregain', -self.tx_atten_db)

    def set_rx_lo(self, freq_hz: float):
        lo = max(70_000_000, min(6_000_000_000, int(round(freq_hz))))
        _chk(get_libiio().lib.iio_channel_attr_write_longlong(self._rx_lo, b'frequency', lo), 'rx lo')

    def set_tx_lo(self, freq_hz: float):
        lo = max(70_000_000, min(6_000_000_000, int(round(freq_hz))))
        _chk(get_libiio().lib.iio_channel_attr_write_longlong(self._tx_lo, b'frequency', lo), 'tx lo')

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
            except Exception:
                pass
            lib.iio_buffer_destroy(self.tx_buf)
            self.tx_buf = None
        if getattr(self, 'rx_buf', None):
            lib.iio_buffer_destroy(self.rx_buf)
            self.rx_buf = None
        if getattr(self, 'ctx', None):
            lib.iio_context_destroy(self.ctx)
            self.ctx = None


# ---------------------------------------------------------------------------
# Simulated RF Channel / DUTs for --simulate and unit tests
# ---------------------------------------------------------------------------

class SimulatedInstrumentBackend:
    """Offline calibrated RF model for Spectrum Analyzer, S21 BPF, and S11 Antenna+Bridge."""

    def __init__(self, center_hz: float = 433.92e6, rx_gain_db: float = 35.0, cal_offset_db: float = DEFAULT_CAL_OFFSET_DB, seed: int = 2026):
        self.center_hz = float(center_hz)
        self.rx_gain_db = float(rx_gain_db)
        self.cal_offset_db = float(cal_offset_db)
        self.rng = np.random.default_rng(seed)

    def sa_capture(self, lo_hz: float, n_samples: int = 4096) -> np.ndarray:
        """Synthesize a -80 dBm carrier at `self.center_hz` + 290K thermal noise (NF=4 dB) + DC spike."""
        t = np.arange(n_samples, dtype=np.float64) / float(RF_SAMPLE_RATE)
        f_off = self.center_hz - float(lo_hz)
        sig = np.zeros(n_samples, dtype=np.complex128)
        if abs(f_off) < 0.45 * RF_SAMPLE_RATE:
            sig_dbfs = -80.0 + self.rx_gain_db - self.cal_offset_db
            amp = 10.0 ** (sig_dbfs / 20.0)
            sig = amp * np.exp(1j * 2.0 * np.pi * f_off * t)

        noise_dbm = -174.0 + 10.0 * math.log10(float(RF_SAMPLE_RATE)) + 4.0
        noise_dbfs = noise_dbm + self.rx_gain_db - self.cal_offset_db
        n_std = (10.0 ** (noise_dbfs / 20.0)) / math.sqrt(2.0)
        noise = n_std * (self.rng.standard_normal(n_samples) + 1j * self.rng.standard_normal(n_samples))
        dc = (10.0 ** (-42.0 / 20.0)) * (0.7 - 0.5j)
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
        self.start_hz = float(args.start_freq if args.start_freq is not None else max(70e6, self.center_hz - self.span_hz * 0.5))
        self.stop_hz = float(args.stop_freq if args.stop_freq is not None else min(6000e6, self.center_hz + self.span_hz * 0.5))
        self.points = int(args.points)
        self.n_avg = int(args.avg)
        self.ch_bw_hz = float(args.ch_bw)
        self.scalar_rx1 = bool(args.scalar_rx1)

        self.cal_data: dict = {}
        if args.cal_file and Path(args.cal_file).is_file():
            self.cal_data = load_calibration_file(args.cal_file)

        self.dev: PlutoInstrumentDevice | None = None
        self.sim: SimulatedInstrumentBackend | None = None
        if args.simulate:
            sim_center = 0.5 * (self.start_hz + self.stop_hz) if self.mode in ('s21', 's11') else self.center_hz
            self.sim = SimulatedInstrumentBackend(center_hz=sim_center, rx_gain_db=self.rx_gain_db, cal_offset_db=self.cal_offset_db)
            if self.mode == 's21' and 'thru' not in self.cal_data:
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

        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._continuous = True
        self._single_trigger = threading.Event()
        self._single_trigger.set()
        self._thread: threading.Thread | None = None
        self._error: str | None = None
        self._sa_max_hold: np.ndarray | None = None
        self._sa_avg_hold: np.ndarray | None = None
        self._sweep_count = 0
        self._latest: dict = {'mode': self.mode, 'sweeps': 0}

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
            rx_buf_samples=4096,
        )

    def _fft_chunk_dbm(self, iq: np.ndarray, lo_hz: float) -> tuple[np.ndarray, np.ndarray]:
        n = len(iq)
        win = np.hanning(n)
        norm = float(np.sum(win ** 2) * n)
        spec = np.fft.fftshift(np.fft.fft(iq * win, n=n))
        freqs = np.fft.fftshift(np.fft.fftfreq(n, d=1.0 / float(RF_SAMPLE_RATE))) + float(lo_hz)
        pwr_dbfs = 10.0 * np.log10(np.maximum((np.abs(spec) ** 2) / norm, 1e-14))
        pwr_dbm = pwr_dbfs - self.rx_gain_db + self.cal_offset_db
        return freqs, pwr_dbm

    def measure_sa_sweep(self) -> dict:
        """Perform either real-time single-LO or stitched wideband SA sweep."""
        f_lo = max(70.0e6, self.center_hz - 0.5 * self.span_hz)
        f_hi = min(6000.0e6, self.center_hz + 0.5 * self.span_hz)
        span = max(200e3, f_hi - f_lo)

        if span <= 1_800_000.0:
            # Low-IF dodge of AD9361 DC spike when span <= 1.2 MHz
            lo_hz = self.center_hz - (SA_LOW_IF_OFFSET_HZ if span <= 1_200_000.0 else 0.0)
            if self.sim is not None:
                self.sim.rx_gain_db = self.rx_gain_db
                self.sim.cal_offset_db = self.cal_offset_db
                iq = self.sim.sa_capture(lo_hz, 4096)
            else:
                self.dev.set_rx_lo(lo_hz)
                time.sleep(0.003)
                iq, _ = self.dev.read_rx_block()
            freqs, pwr_dbm = self._fft_chunk_dbm(iq, lo_hz)
            mask = (freqs >= f_lo) & (freqs <= f_hi)
            f_out, p_out = freqs[mask], pwr_dbm[mask]
        else:
            step_hz = 1_600_000.0
            los = np.arange(f_lo + step_hz * 0.5, f_hi + step_hz * 0.49, step_hz)
            f_parts, p_parts = [], []
            for lo_c in los:
                if self.sim is not None:
                    self.sim.rx_gain_db = self.rx_gain_db
                    self.sim.cal_offset_db = self.cal_offset_db
                    iq = self.sim.sa_capture(float(lo_c), 4096)
                else:
                    self.dev.set_rx_lo(float(lo_c))
                    time.sleep(0.002)
                    self.dev.read_rx_block()
                    iq, _ = self.dev.read_rx_block()
                f_c, p_c = self._fft_chunk_dbm(iq, float(lo_c))
                # Excise central +/-2 kHz DC spike and keep flat +/-800 kHz subband
                dc_ok = np.abs(f_c - float(lo_c)) > 2_000.0
                keep = dc_ok & (f_c >= float(lo_c) - 0.5 * step_hz) & (f_c <= float(lo_c) + 0.5 * step_hz)
                f_parts.append(f_c[keep])
                p_parts.append(p_c[keep])
            f_out = np.concatenate(f_parts)
            p_out = np.concatenate(p_parts)
            in_span = (f_out >= f_lo) & (f_out <= f_hi)
            f_out, p_out = f_out[in_span], p_out[in_span]

        if self._sa_max_hold is None or len(self._sa_max_hold) != len(p_out):
            self._sa_max_hold = p_out.copy()
            self._sa_avg_hold = p_out.copy()
        else:
            self._sa_max_hold = np.maximum(self._sa_max_hold, p_out)
            self._sa_avg_hold = 0.75 * self._sa_avg_hold + 0.25 * p_out

        rbw_hz = float(RF_SAMPLE_RATE) / 4096.0 * 1.5  # Hann ENBW = 1.5 bins
        lin = 10.0 ** (p_out / 10.0)  # Parseval-normalized mW per FFT bin
        ch_mask = np.abs(f_out - self.center_hz) <= (0.5 * self.ch_bw_hz)
        ch_mw = float(np.sum(lin[ch_mask])) if np.any(ch_mask) else 1e-15
        noise_bin_mw = float(np.median(lin)) / math.log(2.0)
        n_bins_ch = max(1.0, self.ch_bw_hz / (float(RF_SAMPLE_RATE) / 4096.0))
        noise_ch_mw = noise_bin_mw * n_bins_ch
        ch_sig_mw = max(ch_mw - noise_ch_mw, ch_mw if ch_mw <= 1.25 * noise_ch_mw else 1e-15)

        ch_pwr_dbm = 10.0 * math.log10(max(ch_sig_mw, 1e-15))
        noise_floor_dbm = 10.0 * math.log10(max(noise_ch_mw, 1e-15))
        cnr_db = 10.0 * math.log10(max(ch_mw - noise_ch_mw, 1e-15) / max(noise_ch_mw, 1e-15))
        pk_idx = int(np.argmax(p_out)) if len(p_out) else 0

        self._sweep_count += 1
        return {
            'mode': 'sa',
            'sweeps': self._sweep_count,
            'freqs_hz': f_out,
            'psd_dbm': p_out,
            'max_hold_dbm': self._sa_max_hold.copy(),
            'avg_dbm': self._sa_avg_hold.copy(),
            'peak_freq_hz': float(f_out[pk_idx]) if len(f_out) else self.center_hz,
            'peak_dbm': float(p_out[pk_idx]) if len(p_out) else -120.0,
            'ch_pwr_dbm': ch_pwr_dbm,
            'noise_floor_dbm': noise_floor_dbm,
            'cnr_db': cnr_db,
            'rbw_hz': rbw_hz,
        }

    def measure_raw_vna_sweep(self, freqs_hz: np.ndarray, sim_state: str = 'dut') -> tuple[np.ndarray, float]:
        """Sweep TX/RX across `freqs_hz` and return raw complex ratios + median noise floor."""
        if self.sim is not None:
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
            thru = self.cal_data.get('thru') if cal_match else None
            iso = self.cal_data.get('iso') if cal_match else None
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
        with self._lock:
            raw, _ = self.measure_raw_vna_sweep(freqs, step_name)
            if self.cal_data.get('freqs_hz') is None or len(self.cal_data['freqs_hz']) != len(freqs) or not np.allclose(self.cal_data['freqs_hz'], freqs, atol=1e3):
                self.cal_data = {'freqs_hz': freqs}
            self.cal_data[step_name] = raw
            if cal_file:
                save_calibration_file(cal_file, self.cal_data)
        return self.cal_data

    def step_once(self) -> dict:
        if self.mode == 'sa':
            res = self.measure_sa_sweep()
        else:
            res = self.measure_vna_sweep()
        with self._lock:
            self._latest = res
        return res

    def start(self, continuous: bool = True):
        self._continuous = bool(continuous)
        self._stop.clear()
        self._thread = threading.Thread(target=self._run_loop, daemon=True, name='VnaSaWorker')
        self._thread.start()

    def _run_loop(self):
        try:
            while not self._stop.is_set():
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
        with self._lock:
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


# ---------------------------------------------------------------------------
# PyQt5 GUI (Spectrum Analyzer Waterfall + VNA S21 + Smith Chart S11)
# ---------------------------------------------------------------------------

def _auto_configure_qt_platform():
    """Detect active Linux Wayland/X11 compositor sockets when QT_QPA_PLATFORM is unset."""
    if sys.platform == 'darwin' or os.environ.get('QT_QPA_PLATFORM'):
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
        def __init__(self, title: str, y_range: tuple[float, float]):
            super().__init__()
            self.title = title
            self.y_min, self.y_max = y_range
            self._traces: list[tuple[np.ndarray, np.ndarray, str]] = []
            self.setMinimumHeight(210)

        def set_traces(self, traces, y_range=None):
            self._traces = traces
            if y_range is not None:
                self.y_min, self.y_max = y_range
            self.update()

        def paintEvent(self, _e):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing, True)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
            p.setPen(QtGui.QColor('#263244'))
            p.drawRect(0, 0, w - 1, h - 1)
            pl, pr, pt, pb = 50, 12, 24, 22
            pw, ph = max(20, w - pl - pr), max(20, h - pt - pb)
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
            x_lo, x_hi = 0.0, 1.0
            for xs, _, _ in self._traces:
                if len(xs) >= 2:
                    x_lo, x_hi = float(xs[0]), float(xs[-1])
                    break
            dx = max(1e-9, x_hi - x_lo)
            dy = max(1e-9, self.y_max - self.y_min)
            for xs, ys, col in self._traces:
                if len(xs) < 2:
                    continue
                step = max(1, len(xs) // 500)
                xs_s, ys_s = xs[::step], ys[::step]
                pxs = pl + ((xs_s - x_lo) / dx) * pw
                pys = pt + ((self.y_max - np.clip(ys_s, self.y_min, self.y_max)) / dy) * ph
                path = QtGui.QPainterPath()
                path.moveTo(float(pxs[0]), float(pys[0]))
                for xi, yi in zip(pxs[1:], pys[1:]):
                    path.lineTo(float(xi), float(yi))
                p.setPen(QtGui.QPen(QtGui.QColor(col), 1.6))
                p.drawPath(path)
            p.setPen(QtGui.QColor('#94a3b8'))
            p.drawText(pl, h - 5, f'{x_lo:.3f} MHz')
            p.drawText(pl + pw - 75, h - 5, f'{x_hi:.3f} MHz')

    class WaterfallWidget(QtWidgets.QWidget):
        def __init__(self, rows: int = 90, cols: int = 320):
            super().__init__()
            self.rows = rows
            self.cols = cols
            self.buf = np.full((rows, cols), -120.0, dtype=np.float32)
            self.setMinimumHeight(140)

        def push_row(self, psd_dbm: np.ndarray):
            if len(psd_dbm) < 2:
                return
            idx = np.linspace(0, len(psd_dbm) - 1, self.cols)
            row = np.interp(idx, np.arange(len(psd_dbm)), psd_dbm).astype(np.float32)
            self.buf[1:] = self.buf[:-1]
            self.buf[0] = row
            self.update()

        def paintEvent(self, _e):
            p = QtGui.QPainter(self)
            norm = np.clip((self.buf + 115.0) / 85.0, 0.0, 1.0)
            rgb = np.zeros((self.rows, self.cols, 3), dtype=np.uint8)
            rgb[:, :, 0] = np.clip((norm - 0.5) * 2.0 * 255.0, 0, 255).astype(np.uint8)
            rgb[:, :, 1] = np.clip(np.sin(norm * math.pi) * 220.0, 0, 255).astype(np.uint8)
            rgb[:, :, 2] = np.clip((1.0 - norm) * 180.0 + 30.0, 0, 255).astype(np.uint8)
            img = QtGui.QImage(rgb.data, self.cols, self.rows, self.cols * 3, QtGui.QImage.Format_RGB888)
            p.drawImage(self.rect(), img)

    class SmithChartWidget(QtWidgets.QWidget):
        def __init__(self):
            super().__init__()
            self._gamma = np.zeros(0, dtype=np.complex128)
            self._best_idx = 0
            self.setMinimumSize(260, 260)

        def set_gamma(self, gamma: np.ndarray, best_idx: int = 0):
            self._gamma = np.asarray(gamma, dtype=np.complex128)
            self._best_idx = int(best_idx)
            self.update()

        def paintEvent(self, _e):
            p = QtGui.QPainter(self)
            p.setRenderHint(QtGui.QPainter.Antialiasing, True)
            w, h = self.width(), self.height()
            p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
            p.setPen(QtGui.QColor('#263244'))
            p.drawRect(0, 0, w - 1, h - 1)
            cx, cy = w * 0.5, (h + 18) * 0.5
            rad = max(40.0, min(w, h - 24) * 0.43)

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
            p.setClipping(False)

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

        @staticmethod
        def _circle_path(cx: float, cy: float, r: float) -> QtGui.QPainterPath:
            path = QtGui.QPainterPath()
            path.addEllipse(QtCore.QPointF(cx, cy), r, r)
            return path

    win = QtWidgets.QMainWindow()
    src = 'SIM' if args.simulate else engine.uri
    win.setWindowTitle(f'PlutoSky 7020 Spectrum Analyzer & 2R2T VNA [{src}]')
    win.resize(1300, 820)
    central = QtWidgets.QWidget()
    win.setCentralWidget(central)
    root = QtWidgets.QVBoxLayout(central)
    root.setContentsMargins(10, 10, 10, 10)
    root.setSpacing(8)

    bar = QtWidgets.QHBoxLayout()
    mode_cb = QtWidgets.QComboBox()
    mode_cb.addItems(['sa', 's21', 's11'])
    mode_cb.setCurrentText(engine.mode)

    start_spin = QtWidgets.QDoubleSpinBox()
    start_spin.setRange(70.0, 6000.0)
    start_spin.setDecimals(2)
    start_spin.setSuffix(' MHz')
    start_spin.setValue(engine.center_hz / 1e6 if engine.mode == 'sa' else engine.start_hz / 1e6)

    stop_spin = QtWidgets.QDoubleSpinBox()
    stop_spin.setRange(0.2, 6000.0)
    stop_spin.setDecimals(2)
    stop_spin.setSuffix(' MHz')
    stop_spin.setValue(engine.span_hz / 1e6 if engine.mode == 'sa' else engine.stop_hz / 1e6)

    rx_spin = QtWidgets.QDoubleSpinBox()
    rx_spin.setRange(-3.0, 73.0)
    rx_spin.setSuffix(' dB RX')
    rx_spin.setValue(engine.rx_gain_db)

    tx_spin = QtWidgets.QDoubleSpinBox()
    tx_spin.setRange(15.0, 89.75)
    tx_spin.setSuffix(' dB TXatt')
    tx_spin.setValue(engine.tx_atten_db)

    status_lbl = QtWidgets.QLabel('Ready')
    status_lbl.setStyleSheet('color:#22c55e; font-family:monospace; font-weight:700;')

    btn_single = QtWidgets.QPushButton('Single')
    btn_cal_thru = QtWidgets.QPushButton('Cal Thru')
    btn_cal_short = QtWidgets.QPushButton('Cal Short')
    btn_cal_open = QtWidgets.QPushButton('Cal Open')
    btn_cal_load = QtWidgets.QPushButton('Cal Load')

    for lbl, w in [('Mode:', mode_cb), ('Center/Start:', start_spin), ('Span/Stop:', stop_spin), ('RX:', rx_spin), ('TX Att:', tx_spin)]:
        ql = QtWidgets.QLabel(lbl)
        ql.setStyleSheet('color:#94a3b8; font-weight:600;')
        bar.addWidget(ql)
        bar.addWidget(w)
    for b in (btn_single, btn_cal_thru, btn_cal_short, btn_cal_open, btn_cal_load):
        bar.addWidget(b)
    bar.addStretch(1)
    bar.addWidget(status_lbl)
    root.addLayout(bar)

    stack = QtWidgets.QStackedWidget()
    # Page 0: SA
    pg_sa = QtWidgets.QWidget()
    sa_lay = QtWidgets.QVBoxLayout(pg_sa)
    plt_sa = CurveWidget('Spectrum Analyzer PSD (Cyan=Live, Amber=Max Hold, Green=Avg) [dBm]', (-125.0, -10.0))
    wf_sa = WaterfallWidget()
    sa_lay.addWidget(plt_sa, 3)
    sa_lay.addWidget(wf_sa, 2)
    stack.addWidget(pg_sa)

    # Page 1: S21
    pg_s21 = QtWidgets.QWidget()
    s21_lay = QtWidgets.QVBoxLayout(pg_s21)
    plt_s21_mag = CurveWidget('VNA S21 Log Magnitude (dB)', (-60.0, 10.0))
    plt_s21_ph = CurveWidget('VNA S21 Phase (deg)', (-185.0, 185.0))
    s21_lay.addWidget(plt_s21_mag, 1)
    s21_lay.addWidget(plt_s21_ph, 1)
    stack.addWidget(pg_s21)

    # Page 2: S11
    pg_s11 = QtWidgets.QWidget()
    s11_lay = QtWidgets.QGridLayout(pg_s11)
    plt_s11_rl = CurveWidget('VNA S11 Return Loss (dB)', (-45.0, 2.0))
    plt_s11_vswr = CurveWidget('VSWR (1.0 .. 10.0)', (1.0, 10.0))
    smith = SmithChartWidget()
    s11_lay.addWidget(plt_s11_rl, 0, 0)
    s11_lay.addWidget(plt_s11_vswr, 1, 0)
    s11_lay.addWidget(smith, 0, 1, 2, 1)
    stack.addWidget(pg_s11)

    root.addWidget(stack, 1)

    def _apply_cfg():
        m = mode_cb.currentText()
        if m != engine.mode:
            engine.mode = m
            if engine.dev is not None:
                engine._open_device()
        if m == 'sa':
            engine.center_hz = start_spin.value() * 1e6
            engine.span_hz = stop_spin.value() * 1e6
            stack.setCurrentIndex(0)
        elif m == 's21':
            engine.start_hz = start_spin.value() * 1e6
            engine.stop_hz = max(engine.start_hz + 1e6, stop_spin.value() * 1e6)
            stack.setCurrentIndex(1)
        else:
            engine.start_hz = start_spin.value() * 1e6
            engine.stop_hz = max(engine.start_hz + 1e6, stop_spin.value() * 1e6)
            stack.setCurrentIndex(2)
        engine.rx_gain_db = rx_spin.value()
        engine.tx_atten_db = tx_spin.value()
        if engine.dev is not None:
            engine.dev.set_rx_gain(engine.rx_gain_db)
            if engine.mode in ('s21', 's11'):
                engine.dev.set_tx_atten(engine.tx_atten_db)

    mode_cb.currentTextChanged.connect(lambda _v: _apply_cfg())
    start_spin.valueChanged.connect(lambda _v: _apply_cfg())
    stop_spin.valueChanged.connect(lambda _v: _apply_cfg())
    rx_spin.valueChanged.connect(lambda _v: _apply_cfg())
    tx_spin.valueChanged.connect(lambda _v: _apply_cfg())
    btn_single.clicked.connect(lambda: engine._single_trigger.set())
    btn_cal_thru.clicked.connect(lambda: engine.capture_cal_standard('thru', args.cal_file))
    btn_cal_short.clicked.connect(lambda: engine.capture_cal_standard('short', args.cal_file))
    btn_cal_open.clicked.connect(lambda: engine.capture_cal_standard('open', args.cal_file))
    btn_cal_load.clicked.connect(lambda: engine.capture_cal_standard('load', args.cal_file))

    stack.setCurrentIndex({'sa': 0, 's21': 1, 's11': 2}[engine.mode])

    def _tick():
        s = engine.snapshot()
        m = s.get('mode')
        if m == 'sa' and 'freqs_hz' in s:
            f_mhz = s['freqs_hz'] / 1e6
            plt_sa.set_traces([
                (f_mhz, s['max_hold_dbm'], '#f59e0b'),
                (f_mhz, s['avg_dbm'], '#22c55e'),
                (f_mhz, s['psd_dbm'], '#38bdf8'),
            ])
            wf_sa.push_row(s['psd_dbm'])
            status_lbl.setText(f"Peak {s['peak_freq_hz']/1e6:.3f}MHz {s['peak_dbm']:+.1f}dBm | ChPwr {s['ch_pwr_dbm']:+.1f}dBm C/N {s['cnr_db']:.1f}dB")
        elif m == 's21' and 'freqs_hz' in s:
            f_mhz = s['freqs_hz'] / 1e6
            plt_s21_mag.set_traces([(f_mhz, s['mag_db'], '#22c55e')])
            plt_s21_ph.set_traces([(f_mhz, s['phase_deg'], '#38bdf8')])
            status_lbl.setText(f"S21 {'CAL' if s['calibrated'] else 'RAW'} | Peak {s['peak_db']:+.2f} dB @ {s['peak_freq_hz']/1e6:.2f} MHz")
        elif m == 's11' and 'freqs_hz' in s:
            f_mhz = s['freqs_hz'] / 1e6
            plt_s11_rl.set_traces([(f_mhz, s['mag_db'], '#f59e0b')])
            plt_s11_vswr.set_traces([(f_mhz, np.clip(s['vswr'], 1.0, 10.0), '#38bdf8')])
            best = int(np.argmin(s['mag_db']))
            smith.set_gamma(s['s11'], best)
            z = s['best_z_ohm']
            status_lbl.setText(f"S11 {'SOL' if s['calibrated'] else 'RAW'} | Best {s['best_rl_db']:.1f} dB VSWR {s['best_vswr']:.2f} ({z.real:.1f}{z.imag:+.1f}j Ohm) @ {s['best_freq_hz']/1e6:.2f} MHz")

    win._tick_gui = _tick
    timer = QtCore.QTimer(win)
    timer.timeout.connect(_tick)
    timer.start(100)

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
    p.add_argument('--center-freq', type=float, default=100.0e6, help='SA center frequency in Hz')
    p.add_argument('--span', type=float, default=1.0e6, help='SA span in Hz (<=1.8M real-time, >1.8M stepped wideband)')
    p.add_argument('--start-freq', type=float, default=None, help='VNA sweep start frequency in Hz')
    p.add_argument('--stop-freq', type=float, default=None, help='VNA sweep stop frequency in Hz')
    p.add_argument('--points', type=int, default=51, help='VNA sweep frequency points (default 51)')
    p.add_argument('--avg', type=int, default=2, help='FFT averages per VNA frequency point')
    p.add_argument('--ch-bw', type=float, default=200_000.0, help='SA channel power integration BW in Hz')
    p.add_argument('--rx-gain', type=float, default=35.0, help='AD9361 manual RX gain in dB')
    p.add_argument('--tx-atten', type=float, default=30.0, help='AD9361 TX attenuation in dB (>=15 dB safe with PGA-102+)')
    p.add_argument('--cal-offset-db', type=float, default=DEFAULT_CAL_OFFSET_DB, help='SA SMA 0 dBFS power calibration offset (dB)')
    p.add_argument('--scalar-rx1', action='store_true', help='Use 1-port |RX1| scalar S21 without splitter reference')
    p.add_argument('--cal-file', default='', help='JSON calibration file for SOL / Thru-Iso')
    p.add_argument('--cal-step', choices=['thru', 'iso', 'short', 'open', 'load'], default='', help='Measure and save one cal standard')
    p.add_argument('--touchstone-out', default='', help='Export VNA result to .s1p or .s2p Touchstone file')
    p.add_argument('--json-out', default='', help='Export final sweep trace & summary to JSON')
    p.add_argument('--simulate', action='store_true', help='Run offline RF simulation without PlutoSky hardware')
    p.add_argument('--ensure-pl-bypass', action='store_true', help='Reset custom FPGA slot (0x43C00000) to bypass via SSH')
    p.add_argument('--headless', action='store_true', help='Run CLI sweep without PyQt5 GUI')
    p.add_argument('--sweeps', type=int, default=1, help='Number of sweeps in --headless mode (0=continuous)')
    p.add_argument('--duration', type=float, default=0.0, help='Auto-close GUI after N seconds')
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
                if s['mode'] == 'sa':
                    print(
                        f"[sa] sweep={s['sweeps']} peak={s['peak_freq_hz']/1e6:.3f} MHz ({s['peak_dbm']:+.2f} dBm) "
                        f"ch_pwr={s['ch_pwr_dbm']:+.2f} dBm noise={s['noise_floor_dbm']:+.2f} dBm C/N={s['cnr_db']:.1f} dB"
                    )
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
