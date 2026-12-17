"""Shared FM Radio DSP, SINAD/RF power measurement, Ethernet UDP audio, and PlutoSky libiio driver.

Designed for stock PlutoSky 7020 vendor firmware (v0.38) over Gigabit Ethernet (`iiod` on :30431)
and compatible with custom `fpga-platform` bitstreams when placed in bypass mode (`CTRL=0x83`).
"""
from __future__ import annotations

from collections import deque
import ctypes
import ctypes.util
import math
import os
import shutil
import socket
import struct
import subprocess
import threading
import time
import wave
from pathlib import Path

import numpy as np
from scipy import signal

RF_SAMPLE_RATE = 2_400_000
IF_STAGE1_DECIM = 5
IF_SAMPLE_RATE = RF_SAMPLE_RATE // IF_STAGE1_DECIM  # 480,000 Hz
AUDIO_SAMPLE_RATE = 48_000
IF_STAGE2_DECIM = IF_SAMPLE_RATE // AUDIO_SAMPLE_RATE  # 10

DEFAULT_LO_OFFSET_HZ = 250_000.0
DEFAULT_CAL_OFFSET_DB = 1.0  # Nominal AD9361 0 dBFS SMA reference at 0 dB gain (~+1 dBm)
DEFAULT_AUDIO_PORT = 9950
DEFAULT_TX_AUDIO_PORT = 9951

FM_MODES = {
    'wbfm': {
        'label': 'WBFM (Broadcast ±75 kHz)',
        'max_dev_hz': 75_000.0,
        'channel_bw_hz': 200_000.0,
        'default_tone_dev_hz': 22_500.0,
        'default_deemph_s': 50e-6,
        'audio_low_hz': 50.0,
        'audio_high_hz': 15_000.0,
        'sinad_band_hz': (50.0, 15_000.0),
    },
    'nbfm': {
        'label': 'NBFM (Narrowband ±5 kHz)',
        'max_dev_hz': 5_000.0,
        'channel_bw_hz': 12_500.0,
        'default_tone_dev_hz': 3_000.0,
        'default_deemph_s': 0.0,
        'audio_low_hz': 300.0,
        'audio_high_hz': 3_400.0,
        'sinad_band_hz': (300.0, 3_400.0),
    },
}

_FMAU_MAGIC = b'FMAU'
_FMAU_STRUCT = struct.Struct('<4sIIQ')  # magic, seq, rate, pts_us


def ip_from_env(ip_var: str, uri_var: str, fallback: str) -> str:
    """Resolve a board IP address from env vars without hardcoding inside callers."""
    val = os.environ.get(ip_var, '').strip()
    if val:
        return val[3:] if val.startswith('ip:') else val
    uri = os.environ.get(uri_var, '').strip()
    if uri:
        return uri[3:] if uri.startswith('ip:') else uri
    return fallback


def uri_from_env(uri_var: str, ip_var: str, fallback_ip: str) -> str:
    """Resolve an IIO URI (defaulting to `ip:<board_ip>`)."""
    uri = os.environ.get(uri_var, '').strip()
    if uri:
        return uri if ':' in uri else f'ip:{uri}'
    return f'ip:{ip_from_env(ip_var, uri_var, fallback_ip)}'


DEFAULT_TX_IP = ip_from_env('TX_IP', 'TX_URI', '192.168.5.201')
DEFAULT_RX_IP = ip_from_env('RX_IP', 'RX_URI', '192.168.5.200')
DEFAULT_TX_URI = uri_from_env('TX_URI', 'TX_IP', '192.168.5.201')
DEFAULT_RX_URI = uri_from_env('RX_URI', 'RX_IP', '192.168.5.200')


def parse_host_port(spec: str, default_host: str = '0.0.0.0', default_port: int = DEFAULT_AUDIO_PORT) -> tuple[str, int]:
    """Parse `HOST:PORT` or `PORT` strings into `(host, port)`."""
    s = (spec or '').strip()
    if not s:
        return default_host, int(default_port)
    if ':' not in s:
        if s.isdigit():
            return default_host, int(s)
        return s, int(default_port)
    host, port_s = s.rsplit(':', 1)
    host = host.strip() or default_host
    return host, int(port_s)


def _design_emphasis_sos(tau_s: float, fs: float, pre: bool) -> np.ndarray | None:
    """Design matched 1-pole pre-emphasis or de-emphasis SOS filter at `fs`."""
    if tau_s <= 0.0:
        return None
    if pre:
        # Place high-frequency shelf pole far above audio band so 100 Hz..15 kHz inverse matches < 0.1 dB
        tau_hi = 1.0e-6
        b, a = signal.bilinear([tau_s, 1.0], [tau_hi, 1.0], fs=fs)
    else:
        b, a = signal.bilinear([1.0], [tau_s, 1.0], fs=fs)
    return signal.tf2sos(b, a)


def _design_peaking_sos(f0_hz: float, q: float, gain_db: float, fs: float) -> np.ndarray:
    """Audio EQ peaking biquad SOS filter (RBJ Audio EQ Cookbook)."""
    a_lin = 10.0 ** (float(gain_db) / 40.0)
    w0 = 2.0 * math.pi * float(f0_hz) / float(fs)
    alpha = math.sin(w0) / (2.0 * float(q))
    cosw0 = math.cos(w0)
    b0 = 1.0 + alpha * a_lin
    b1 = -2.0 * cosw0
    b2 = 1.0 - alpha * a_lin
    a0 = 1.0 + alpha / a_lin
    a1 = -2.0 * cosw0
    a2 = 1.0 - alpha / a_lin
    return np.array([[b0 / a0, b1 / a0, b2 / a0, 1.0, a1 / a0, a2 / a0]], dtype=np.float64)


def _design_lowshelf_sos(f0_hz: float, gain_db: float, fs: float, slope: float = 0.7) -> np.ndarray:
    """Audio EQ low-shelf biquad SOS filter."""
    a_lin = 10.0 ** (float(gain_db) / 40.0)
    w0 = 2.0 * math.pi * float(f0_hz) / float(fs)
    cosw0 = math.cos(w0)
    sinw0 = math.sin(w0)
    alpha = sinw0 / 2.0 * math.sqrt((a_lin + 1.0 / a_lin) * (1.0 / slope - 1.0) + 2.0)
    two_sqrt_a_alpha = 2.0 * math.sqrt(a_lin) * alpha
    b0 = a_lin * ((a_lin + 1.0) - (a_lin - 1.0) * cosw0 + two_sqrt_a_alpha)
    b1 = 2.0 * a_lin * ((a_lin - 1.0) - (a_lin + 1.0) * cosw0)
    b2 = a_lin * ((a_lin + 1.0) - (a_lin - 1.0) * cosw0 - two_sqrt_a_alpha)
    a0 = (a_lin + 1.0) + (a_lin - 1.0) * cosw0 + two_sqrt_a_alpha
    a1 = -2.0 * ((a_lin - 1.0) + (a_lin + 1.0) * cosw0)
    a2 = (a_lin + 1.0) + (a_lin - 1.0) * cosw0 - two_sqrt_a_alpha
    return np.array([[b0 / a0, b1 / a0, b2 / a0, 1.0, a1 / a0, a2 / a0]], dtype=np.float64)


class FmModulator:
    """Block-continuous WBFM (mono + stereo 19/38 kHz MPX) & NBFM baseband modulator."""

    def __init__(
        self,
        mode: str = 'wbfm',
        rf_fs: int = RF_SAMPLE_RATE,
        audio_fs: int = AUDIO_SAMPLE_RATE,
        max_dev_hz: float | None = None,
        deemph_s: float | None = None,
        stereo: bool = True,
        lo_offset_hz: float = DEFAULT_LO_OFFSET_HZ,
        speech_compressor: bool = False,
    ):
        if mode not in FM_MODES:
            raise ValueError(f'Unsupported FM mode: {mode}')
        cfg = FM_MODES[mode]
        self.mode = mode
        self.rf_fs = int(rf_fs)
        self.audio_fs = int(audio_fs)
        self.if_fs = IF_SAMPLE_RATE
        self.max_dev_hz = float(max_dev_hz if max_dev_hz is not None else cfg['max_dev_hz'])
        self.deemph_s = float(cfg['default_deemph_s'] if deemph_s is None else deemph_s)
        self.stereo = bool(stereo and mode == 'wbfm')
        self.lo_offset_hz = float(lo_offset_hz)
        self.speech_compressor = bool(speech_compressor)

        self._phase_fm = 0.0
        self._phase_19k = 0.0
        self._phase_lo = 0.0
        self._comp_gain = 1.0

        self._init_filters()

    def _init_filters(self):
        self._pre_sos = _design_emphasis_sos(self.deemph_s, self.audio_fs, pre=True)
        self._pre_zi_l = signal.sosfilt_zi(self._pre_sos) * 0.0 if self._pre_sos is not None else None
        self._pre_zi_r = signal.sosfilt_zi(self._pre_sos) * 0.0 if self._pre_sos is not None else None

        if self.mode == 'wbfm':
            self._aud_lpf_sos = signal.butter(6, 15_000.0, fs=self.audio_fs, output='sos')
        else:
            self._aud_lpf_sos = signal.butter(5, [300.0, 3_400.0], btype='bandpass', fs=self.audio_fs, output='sos')
        self._aud_zi_l = signal.sosfilt_zi(self._aud_lpf_sos) * 0.0
        self._aud_zi_r = signal.sosfilt_zi(self._aud_lpf_sos) * 0.0

        self._tx_hp_sos = signal.butter(2, 100.0, btype='highpass', fs=self.audio_fs, output='sos')
        self._tx_hp_zi_l = signal.sosfilt_zi(self._tx_hp_sos) * 0.0
        self._tx_hp_zi_r = signal.sosfilt_zi(self._tx_hp_sos) * 0.0

        # Anti-imaging linear-phase FIR filters for 48k -> 480k (x10) and 480k -> 2.4M (x5)
        self._taps_x10 = signal.firwin(91, 18_000.0, fs=self.if_fs).astype(np.float64) * 10.0
        self._zi_x10_l = np.zeros(len(self._taps_x10) - 1, dtype=np.float64)
        self._zi_x10_r = np.zeros(len(self._taps_x10) - 1, dtype=np.float64)

        self._taps_x5 = signal.firwin(45, 95_000.0, fs=self.rf_fs).astype(np.float64) * 5.0
        self._zi_x5 = np.zeros(len(self._taps_x5) - 1, dtype=np.float64)

    def reset(self):
        self._phase_fm = 0.0
        self._phase_19k = 0.0
        self._phase_lo = 0.0
        self._comp_gain = 1.0
        self._init_filters()

    def set_params(
        self,
        mode: str | None = None,
        stereo: bool | None = None,
        deemph_s: float | None = None,
        speech_compressor: bool | None = None,
    ):
        reinit = False
        if mode is not None and mode != self.mode:
            if mode not in FM_MODES:
                raise ValueError(f'Unsupported FM mode: {mode}')
            self.mode = mode
            self.max_dev_hz = float(FM_MODES[mode]['max_dev_hz'])
            reinit = True
        if stereo is not None:
            self.stereo = bool(stereo and self.mode == 'wbfm')
        if deemph_s is not None and float(deemph_s) != self.deemph_s:
            self.deemph_s = float(deemph_s)
            reinit = True
        if speech_compressor is not None:
            self.speech_compressor = bool(speech_compressor)
        if reinit:
            self._init_filters()

    def modulate_block(self, audio_lr: np.ndarray, dev_scale: float = 1.0) -> tuple[np.ndarray, dict]:
        """Modulate `(N_aud, 2)` float32/float64 audio at `48 kHz` into `(N_rf,)` complex64 IQ."""
        arr = np.asarray(audio_lr, dtype=np.float64)
        if arr.ndim == 1:
            arr = np.column_stack([arr, arr])
        left = np.clip(arr[:, 0], -1.0, 1.0)
        right = np.clip(arr[:, 1], -1.0, 1.0)

        if self.speech_compressor and len(left) > 0:
            left, self._tx_hp_zi_l = signal.sosfilt(self._tx_hp_sos, left, zi=self._tx_hp_zi_l)
            right, self._tx_hp_zi_r = signal.sosfilt(self._tx_hp_sos, right, zi=self._tx_hp_zi_r)
            rms = max(float(np.sqrt(0.5 * np.mean(left * left + right * right))), 1e-4)
            target_g = min(4.0, max(0.7, 0.35 / rms))
            alpha = 0.35 if target_g < self._comp_gain else 0.08
            self._comp_gain = (1.0 - alpha) * self._comp_gain + alpha * target_g
            left = np.tanh(left * self._comp_gain * 1.4) / math.tanh(1.4)
            right = np.tanh(right * self._comp_gain * 1.4) / math.tanh(1.4)

        left, self._aud_zi_l = signal.sosfilt(self._aud_lpf_sos, left, zi=self._aud_zi_l)
        right, self._aud_zi_r = signal.sosfilt(self._aud_lpf_sos, right, zi=self._aud_zi_r)
        if self._pre_sos is not None:
            left, self._pre_zi_l = signal.sosfilt(self._pre_sos, left, zi=self._pre_zi_l)
            right, self._pre_zi_r = signal.sosfilt(self._pre_sos, right, zi=self._pre_zi_r)
        if self.speech_compressor:
            left = np.clip(left, -0.98, 0.98)
            right = np.clip(right, -0.98, 0.98)

        n_aud = len(left)
        n_if = n_aud * IF_STAGE2_DECIM
        up_l = np.zeros(n_if, dtype=np.float64)
        up_r = np.zeros(n_if, dtype=np.float64)
        up_l[::IF_STAGE2_DECIM] = left * float(dev_scale)
        up_r[::IF_STAGE2_DECIM] = right * float(dev_scale)

        l_if, self._zi_x10_l = signal.lfilter(self._taps_x10, 1.0, up_l, zi=self._zi_x10_l)
        r_if, self._zi_x10_r = signal.lfilter(self._taps_x10, 1.0, up_r, zi=self._zi_x10_r)

        if self.mode == 'wbfm' and self.stereo:
            dphi_19 = 2.0 * np.pi * 19_000.0 / float(self.if_fs)
            phi_19 = self._phase_19k + dphi_19 * (np.arange(1, n_if + 1, dtype=np.float64))
            self._phase_19k = float(phi_19[-1] % (2.0 * np.pi))
            pilot = 0.09 * np.cos(phi_19)
            sub38 = np.cos(2.0 * phi_19)
            m_sum = 0.5 * (l_if + r_if)
            m_diff = 0.5 * (l_if - r_if)
            mpx_if = 0.90 * (m_sum + m_diff * sub38) + pilot
        else:
            mpx_if = 0.5 * (l_if + r_if)

        n_rf = n_if * IF_STAGE1_DECIM
        up_mpx = np.zeros(n_rf, dtype=np.float64)
        up_mpx[::IF_STAGE1_DECIM] = mpx_if
        mpx_rf, self._zi_x5 = signal.lfilter(self._taps_x5, 1.0, up_mpx, zi=self._zi_x5)

        dphi_fm = (2.0 * np.pi * self.max_dev_hz / float(self.rf_fs)) * mpx_rf
        phi_fm = self._phase_fm + np.cumsum(dphi_fm)
        self._phase_fm = float(phi_fm[-1] % (2.0 * np.pi))

        if self.lo_offset_hz != 0.0:
            dphi_lo = 2.0 * np.pi * self.lo_offset_hz / float(self.rf_fs)
            phi_lo = self._phase_lo + dphi_lo * np.arange(1, n_rf + 1, dtype=np.float64)
            self._phase_lo = float(phi_lo[-1] % (2.0 * np.pi))
            iq = np.exp(1j * (phi_fm + phi_lo))
        else:
            iq = np.exp(1j * phi_fm)

        peak_mpx = float(np.max(np.abs(mpx_if))) if len(mpx_if) else 0.0
        stats = {
            'mpx_if': mpx_if.astype(np.float32),
            'peak_dev_khz': (peak_mpx * self.max_dev_hz) / 1000.0,
            'rms_dev_khz': (float(np.sqrt(np.mean(mpx_if * mpx_if))) * self.max_dev_hz) / 1000.0,
        }
        return iq.astype(np.complex64), stats


class FmDemodulator:
    """Block-continuous WBFM (Stereo MPX + Auto Hi-Blend) & NBFM receiver with RF/SINAD metrics."""

    def __init__(
        self,
        mode: str = 'wbfm',
        rf_fs: int = RF_SAMPLE_RATE,
        audio_fs: int = AUDIO_SAMPLE_RATE,
        max_dev_hz: float | None = None,
        deemph_s: float | None = None,
        stereo_enabled: bool = True,
        stereo_mode: str = 'auto_blend',
        if_bw_hz: float | None = None,
        pilot_notch: bool = True,
        blanker_enabled: bool = False,
        afc_enabled: bool = True,
        lo_offset_hz: float = DEFAULT_LO_OFFSET_HZ,
        squelch_cnr_db: float = 6.0,
        pl_dc_active: bool = False,
    ):
        if mode not in FM_MODES:
            raise ValueError(f'Unsupported FM mode: {mode}')
        cfg = FM_MODES[mode]
        self.mode = mode
        self.rf_fs = int(rf_fs)
        self.if_fs = IF_SAMPLE_RATE
        self.audio_fs = int(audio_fs)
        self.max_dev_hz = float(max_dev_hz if max_dev_hz is not None else cfg['max_dev_hz'])
        self.channel_bw_hz = float(cfg['channel_bw_hz'])
        self.if_bw_hz = float(if_bw_hz) if (if_bw_hz and float(if_bw_hz) > 0.0) else 0.0
        self.deemph_s = float(cfg['default_deemph_s'] if deemph_s is None else deemph_s)
        self.stereo_enabled = bool(stereo_enabled)
        self.stereo_mode = stereo_mode if self.stereo_enabled else 'mono'
        self.pilot_notch = bool(pilot_notch)
        self.blanker_enabled = bool(blanker_enabled)
        self.afc_enabled = bool(afc_enabled)
        self.lo_offset_hz = float(lo_offset_hz)
        self.squelch_cnr_db = float(squelch_cnr_db)
        self.pl_dc_active = bool(pl_dc_active)

        self._phase_lo = 0.0
        self._phase_19k = 0.0
        self._z_prev = 1.0 + 0.0j
        self._cfo_hz_ema = 0.0
        self._afc_offset_hz = 0.0
        self._dc_ema_rf: complex | None = None
        self._nco_shift_hz: float | None = None
        self._nco_table: np.ndarray | None = None
        self._rf_fft_cache: dict[int, tuple[np.ndarray, float, np.ndarray]] = {}
        self._u_fft_cache: dict[tuple[int, str], tuple[np.ndarray, float, np.ndarray]] = {}
        self._cnr_ema_db: float | None = None
        self._auto_ch_cut = 110_000.0 if (self.stereo_enabled and self.stereo_mode != 'mono') else 100_000.0
        self._auto_bw_hold = 0
        self._squelch_open = False
        self._squelch_close_cnt = 0
        self._squelch_gain = 0.0
        self._noise_dbfs_ema: float | None = None
        self._noise_jump_cnt = 0
        self._stereo_blend = 1.0 if self.stereo_mode == 'stereo' else 0.0

        self._init_filters()

    def reset_afc(self):
        self._afc_offset_hz = 0.0
        self._cfo_hz_ema = 0.0

    def _init_filters(self):
        # Stage 1: 2.4 MHz -> 480 kHz linear-phase FIR anti-aliasing filter (flat passband <= 185 kHz)
        self._taps_decim5 = signal.firwin(75, 215_000.0, fs=self.rf_fs).astype(np.float64)
        self._decim5_tail = np.zeros(len(self._taps_decim5), dtype=np.complex128)

        # Selectable IF channel filter at 480 kHz (WBFM) or 48 kHz (NBFM)
        if self.if_bw_hz > 0.0 and self.mode == 'wbfm':
            ch_cut = min(200_000.0, max(35_000.0, 0.5 * self.if_bw_hz))
        else:
            default_cut = 110_000.0 if (self.stereo_enabled and self.stereo_mode != 'mono') else 100_000.0
            self._auto_ch_cut = default_cut
            ch_cut = default_cut
        self._taps_wbfm_ch = signal.firwin(65, ch_cut, fs=self.if_fs).astype(np.float64)
        self._zi_wbfm_ch = np.zeros(len(self._taps_wbfm_ch) - 1, dtype=np.complex128)
        self._wbfm_enbw_hz = float(np.sum(self._taps_wbfm_ch ** 2) * self.if_fs)

        nbfm_cut = min(20_000.0, max(4_000.0, 0.5 * self.if_bw_hz)) if (self.if_bw_hz > 0.0 and self.mode == 'nbfm') else 6_250.0
        self._taps_decim10_iq = signal.firwin(91, 18_000.0, fs=self.if_fs).astype(np.float64)
        self._zi_decim10_iq = np.zeros(len(self._taps_decim10_iq) - 1, dtype=np.complex128)
        self._taps_nbfm_ch = signal.firwin(65, nbfm_cut, fs=self.audio_fs).astype(np.float64)
        self._zi_nbfm_ch = np.zeros(len(self._taps_nbfm_ch) - 1, dtype=np.complex128)
        self._nbfm_enbw_hz = float(np.sum(self._taps_nbfm_ch ** 2) * self.audio_fs)

        # Steep 8th-order elliptic SOS LPF (>= 68 dB rejection at >= 18.5 kHz to eliminate 19k/38k MPX aliasing!)
        self._aud15k_sos = signal.ellip(8, 0.08, 68.0, 15_200.0, fs=self.if_fs, output='sos')
        self._zi_sum = np.zeros((self._aud15k_sos.shape[0], 2), dtype=np.float64)
        self._zi_diff = np.zeros((self._aud15k_sos.shape[0], 2), dtype=np.float64)

        # 19 kHz pilot tracking LPF (150 Hz BW at 480 kHz) and 48 kHz pilot notch
        self._pilot_sos = signal.butter(2, 150.0, fs=self.if_fs, output='sos')
        self._zi_pilot = np.zeros((self._pilot_sos.shape[0], 2), dtype=np.complex128)
        nb, na = signal.iirnotch(19_000.0, 25.0, fs=self.audio_fs)
        self._notch19_sos = signal.tf2sos(nb, na)
        self._zi_notch_l = np.zeros((self._notch19_sos.shape[0], 2), dtype=np.float64)
        self._zi_notch_r = np.zeros((self._notch19_sos.shape[0], 2), dtype=np.float64)

        # NBFM audio bandpass (300 - 3400 Hz at 48 kHz)
        self._nbfm_aud_sos = signal.butter(5, [300.0, 3_400.0], btype='bandpass', fs=self.audio_fs, output='sos')
        self._zi_nbfm_aud = signal.sosfilt_zi(self._nbfm_aud_sos) * 0.0

        # De-emphasis SOS at 48 kHz
        self._de_sos = _design_emphasis_sos(self.deemph_s, self.audio_fs, pre=False)
        self._zi_de_l = signal.sosfilt_zi(self._de_sos) * 0.0 if self._de_sos is not None else None
        self._zi_de_r = signal.sosfilt_zi(self._de_sos) * 0.0 if self._de_sos is not None else None

    def set_params(
        self,
        mode: str | None = None,
        stereo_enabled: bool | None = None,
        stereo_mode: str | None = None,
        if_bw_hz: float | None = None,
        pilot_notch: bool | None = None,
        blanker_enabled: bool | None = None,
        afc_enabled: bool | None = None,
        deemph_s: float | None = None,
        squelch_cnr_db: float | None = None,
        pl_dc_active: bool | None = None,
    ):
        reinit = False
        if mode is not None and mode != self.mode:
            if mode not in FM_MODES:
                raise ValueError(f'Unsupported FM mode: {mode}')
            self.mode = mode
            self.max_dev_hz = float(FM_MODES[mode]['max_dev_hz'])
            self.channel_bw_hz = float(FM_MODES[mode]['channel_bw_hz'])
            reinit = True
        if stereo_enabled is not None and bool(stereo_enabled) != self.stereo_enabled:
            self.stereo_enabled = bool(stereo_enabled)
            if not self.stereo_enabled:
                self.stereo_mode = 'mono'
            elif self.stereo_mode == 'mono':
                self.stereo_mode = 'auto_blend'
            reinit = True
        if stereo_mode is not None and stereo_mode in ('auto_blend', 'stereo', 'mono'):
            if stereo_mode != self.stereo_mode:
                self.stereo_mode = stereo_mode
                self.stereo_enabled = (stereo_mode != 'mono')
                reinit = True
        if if_bw_hz is not None and float(if_bw_hz) != self.if_bw_hz:
            self.if_bw_hz = float(if_bw_hz)
            reinit = True
        if pilot_notch is not None:
            self.pilot_notch = bool(pilot_notch)
        if blanker_enabled is not None:
            self.blanker_enabled = bool(blanker_enabled)
        if afc_enabled is not None:
            self.afc_enabled = bool(afc_enabled)
            if not self.afc_enabled:
                self._afc_offset_hz = 0.0
        if deemph_s is not None and float(deemph_s) != self.deemph_s:
            self.deemph_s = float(deemph_s)
            reinit = True
        if squelch_cnr_db is not None:
            self.squelch_cnr_db = float(squelch_cnr_db)
        if pl_dc_active is not None:
            self.pl_dc_active = bool(pl_dc_active)
            if self.pl_dc_active:
                self._dc_ema_rf = None
        if reinit:
            self._init_filters()

    def _estimate_noise_power_rf(self, iq_rf: np.ndarray, bw_hz: float) -> float:
        """Adjacent-channel-immune 20th-percentile noise estimator across 2.4 MSPS IQ."""
        n_fft = min(4096, 1 << int(math.floor(math.log2(max(256, len(iq_rf))))))
        if n_fft < 256:
            return 1e-12
        cached = self._rf_fft_cache.get(n_fft)
        if cached is None:
            win = np.hanning(n_fft)
            win_norm = float(np.sum(win ** 2) * n_fft)
            freqs = np.fft.fftfreq(n_fft, d=1.0 / float(self.rf_fs))
            cached = (win, win_norm, freqs)
            self._rf_fft_cache[n_fft] = cached
        win, win_norm, freqs = cached
        seg = iq_rf[:n_fft]
        spec = np.fft.fft(seg * win, n=n_fft)
        psd_bin = (np.abs(spec) ** 2) / win_norm
        sig_center = self.lo_offset_hz + self._afc_offset_hz
        # Exclude 0 Hz LO DC spike, target FM carrier, and rolloff beyond +/-750 kHz
        guard = (
            (np.abs(freqs) <= 750_000.0)
            & (np.abs(freqs) > 12_000.0)
            & (np.abs(freqs - sig_center) > 125_000.0)
        )
        if np.count_nonzero(guard) < 64:
            return 1e-12
        bin_df = float(self.rf_fs) / float(n_fft)
        # Complex Gaussian bin power ~ Exp(1/mu): q=0.20 quantile -> mu = y_q / (-ln(0.80))
        q20 = float(np.percentile(psd_bin[guard], 20.0)) / 0.2231435513142097
        noise_pow = q20 * (bw_hz / bin_df)
        n_dbfs = 10.0 * math.log10(max(noise_pow, 1e-20))
        if self._noise_dbfs_ema is None:
            self._noise_dbfs_ema = n_dbfs
            self._noise_jump_cnt = 0
        elif (n_dbfs - self._noise_dbfs_ema) > 6.0:
            self._noise_jump_cnt += 1
            if self._noise_jump_cnt >= 3:
                self._noise_dbfs_ema = n_dbfs
                self._noise_jump_cnt = 0
            else:
                self._noise_dbfs_ema = 0.65 * self._noise_dbfs_ema + 0.35 * n_dbfs
        else:
            self._noise_jump_cnt = 0
            self._noise_dbfs_ema = 0.65 * self._noise_dbfs_ema + 0.35 * n_dbfs
        return 10.0 ** (self._noise_dbfs_ema / 10.0)

    def _update_auto_wbfm_if_bw(self, cnr_db: float):
        """Adapt WBFM IF FIR bandwidth under low C/N with hysteresis when if_bw='auto'."""
        self._cnr_ema_db = cnr_db if self._cnr_ema_db is None else (0.85 * self._cnr_ema_db + 0.15 * cnr_db)
        if self.if_bw_hz > 0.0 or self.mode != 'wbfm':
            return
        if self._auto_bw_hold > 0:
            self._auto_bw_hold -= 1
            return
        default_cut = 110_000.0 if (self.stereo_enabled and self.stereo_mode != 'mono') else 100_000.0
        cur = self._auto_ch_cut
        c = self._cnr_ema_db
        new_cut = cur
        if cur > 90_000.0:
            if c < 12.0:
                new_cut = 65_000.0
            elif c < 16.5:
                new_cut = 85_000.0
        elif cur > 75_000.0:
            if c > 19.0:
                new_cut = default_cut
            elif c < 12.0:
                new_cut = 65_000.0
        else:
            if c > 19.0:
                new_cut = default_cut
            elif c > 14.5:
                new_cut = 85_000.0
        if new_cut != cur:
            self._auto_ch_cut = new_cut
            self._auto_bw_hold = 15
            self._taps_wbfm_ch = signal.firwin(65, new_cut, fs=self.if_fs).astype(np.float64)
            self._wbfm_enbw_hz = float(np.sum(self._taps_wbfm_ch ** 2) * self.if_fs)

    @staticmethod
    def _blank_clicks(mpx: np.ndarray, thresh: float = 1.38) -> tuple[np.ndarray, int]:
        """Interpolate transient FM click/discriminator spikes across clean neighbors."""
        if len(mpx) == 0:
            return mpx, 0
        sp = np.abs(mpx) > thresh
        blanked = int(np.count_nonzero(sp))
        if blanked == 0:
            return mpx, 0
        out = mpx.copy()
        good = np.flatnonzero(~sp)
        if len(good) == 0:
            return np.clip(out, -1.25, 1.25), blanked
        out[sp] = np.interp(np.flatnonzero(sp), good, out[good])
        return out, blanked

    def _decim5_stage1(self, x: np.ndarray) -> np.ndarray:
        """Polyphase Stage-1 decimation by 5 with exact block-boundary history."""
        n_in = len(x)
        if n_in == 0:
            return np.zeros(0, dtype=np.complex128)
        taps_len = len(self._taps_decim5)
        buf = np.concatenate((self._decim5_tail, x))
        self._decim5_tail = buf[-taps_len:].copy()
        y = signal.upfirdn(self._taps_decim5, buf, up=1, down=IF_STAGE1_DECIM)
        off = taps_len // IF_STAGE1_DECIM
        n_out = (n_in + IF_STAGE1_DECIM - 1) // IF_STAGE1_DECIM
        return y[off : off + n_out]

    def _measure_ultrasonic_quieting(self, mpx: np.ndarray, fs_disc: float) -> float:
        """Measure FM ultrasonic noise quieting (dB) above audio/MPX passband."""
        n_fft = min(2048, 1 << int(math.floor(math.log2(max(256, len(mpx))))))
        if n_fft < 256:
            return 0.0
        ukey = (n_fft, self.mode)
        ucached = self._u_fft_cache.get(ukey)
        if ucached is None:
            win = np.hanning(n_fft)
            win_norm = float(np.sum(win ** 2) * n_fft)
            freqs = np.fft.rfftfreq(n_fft, d=1.0 / float(fs_disc))
            band = ((freqs >= 68_000.0) & (freqs <= 96_000.0)) if self.mode == 'wbfm' else ((freqs >= 5_000.0) & (freqs <= 8_000.0))
            ucached = (win, win_norm, band)
            self._u_fft_cache[ukey] = ucached
        win, win_norm, band = ucached
        if not np.any(band):
            return 0.0
        seg = mpx[:n_fft]
        spec = np.fft.rfft(seg * win, n=n_fft)
        pwr = (np.abs(spec) ** 2) / win_norm
        ref_pow = 0.08 if self.mode == 'wbfm' else 0.10
        p_ultra = float(np.sum(pwr[band]))
        return max(0.0, 10.0 * math.log10(ref_pow / max(p_ultra, 1e-12)))

    def demodulate_block(
        self,
        iq_rf: np.ndarray,
        rx_gain_db: float = 55.0,
        cal_offset_db: float = DEFAULT_CAL_OFFSET_DB,
    ) -> tuple[np.ndarray, dict]:
        """Demodulate complex baseband IQ at `2.4 MSPS` -> `(N_aud, 2)` float32 audio + telemetry."""
        x_raw = np.asarray(iq_rf, dtype=np.complex128)
        n_rf = len(x_raw)
        if n_rf == 0:
            return np.zeros((0, 2), dtype=np.float32), {}

        # Separate PL dfe_rf hardware DC blocker from host SW bypass DC removal
        if not self.pl_dc_active:
            blk_mean = complex(np.mean(x_raw))
            self._dc_ema_rf = blk_mean if self._dc_ema_rf is None else (0.80 * self._dc_ema_rf + 0.20 * blk_mean)
            x_clean = x_raw - self._dc_ema_rf
        else:
            x_clean = x_raw

        enbw = self._wbfm_enbw_hz if self.mode == 'wbfm' else self._nbfm_enbw_hz
        noise_pow_ch = self._estimate_noise_power_rf(x_clean, enbw)

        shift_hz = self.lo_offset_hz + (self._afc_offset_hz if self.afc_enabled else 0.0)
        if shift_hz != 0.0:
            dphi = -2.0 * np.pi * shift_hz / float(self.rf_fs)
            if self._nco_table is None or len(self._nco_table) != n_rf or self._nco_shift_hz is None or abs(self._nco_shift_hz - shift_hz) > 1e-3:
                self._nco_shift_hz = shift_hz
                self._nco_table = np.exp(1j * (dphi * np.arange(1, n_rf + 1, dtype=np.float64)))
            x = (x_clean * np.exp(1j * self._phase_lo)) * self._nco_table
            self._phase_lo = float((self._phase_lo + n_rf * dphi) % (2.0 * np.pi))
        else:
            x = x_clean

        # Stage 1 polyphase decimation -> 480 kHz complex IF
        z_480 = self._decim5_stage1(x)

        if self.mode == 'wbfm':
            z_ch, self._zi_wbfm_ch = signal.lfilter(self._taps_wbfm_ch, 1.0, z_480, zi=self._zi_wbfm_ch)
            total_pow_ch = float(np.mean(np.abs(z_ch) ** 2))
            fs_disc = float(self.if_fs)
        else:
            z_48_pre, self._zi_decim10_iq = signal.lfilter(self._taps_decim10_iq, 1.0, z_480, zi=self._zi_decim10_iq)
            z_48 = z_48_pre[::IF_STAGE2_DECIM]
            z_ch, self._zi_nbfm_ch = signal.lfilter(self._taps_nbfm_ch, 1.0, z_48, zi=self._zi_nbfm_ch)
            total_pow_ch = float(np.mean(np.abs(z_ch) ** 2))
            fs_disc = float(self.audio_fs)

        env_mag = np.abs(z_ch)
        env_mean = float(np.mean(env_mag))
        env_std = float(np.std(env_mag))
        env_coherence = max(0.0, 1.0 - min(1.0, env_std / max(env_mean, 1e-12)))

        z_ext = np.empty(len(z_ch) + 1, dtype=np.complex128)
        z_ext[0] = self._z_prev
        z_ext[1:] = z_ch
        self._z_prev = z_ch[-1]
        disc = np.angle(z_ext[1:] * np.conj(z_ext[:-1]))
        inst_freq_hz = disc * (fs_disc / (2.0 * np.pi))
        block_cfo = float(np.mean(inst_freq_hz))
        self._cfo_hz_ema = 0.85 * self._cfo_hz_ema + 0.15 * block_cfo

        sig_pow_ch = max(total_pow_ch - noise_pow_ch, 1e-20)
        cnr_db = 10.0 * math.log10(sig_pow_ch / max(noise_pow_ch, 1e-20))
        self._update_auto_wbfm_if_bw(cnr_db)
        ch_dbfs = 10.0 * math.log10(max(sig_pow_ch if total_pow_ch > 1.25 * noise_pow_ch else total_pow_ch, 1e-20))
        noise_dbfs = 10.0 * math.log10(max(noise_pow_ch, 1e-20))
        est_rf_power_dbm = ch_dbfs - float(rx_gain_db) + float(cal_offset_db)
        noise_floor_dbm = noise_dbfs - float(rx_gain_db) + float(cal_offset_db)

        blanked_spikes = 0
        if self.mode == 'wbfm':
            mpx = (inst_freq_hz - self._cfo_hz_ema) / self.max_dev_hz
            if self.blanker_enabled:
                mpx, blanked_spikes = self._blank_clicks(mpx)

            m_sum_480, self._zi_sum = signal.sosfilt(self._aud15k_sos, mpx, zi=self._zi_sum)
            m_sum_48 = m_sum_480[::IF_STAGE2_DECIM]

            # 19 kHz stereo pilot lock & coherent 38 kHz DSB-SC demodulation
            n_if = len(mpx)
            dphi_19 = 2.0 * np.pi * 19_000.0 / float(self.if_fs)
            phi_19 = self._phase_19k + dphi_19 * np.arange(1, n_if + 1, dtype=np.float64)
            self._phase_19k = float(phi_19[-1] % (2.0 * np.pi))
            pilot_mixed = mpx * np.exp(-1j * phi_19)
            p_bb, self._zi_pilot = signal.sosfilt(self._pilot_sos, pilot_mixed, zi=self._zi_pilot)
            pilot_amp = 2.0 * float(np.sqrt(np.mean(np.abs(p_bb) ** 2)))
            pilot_db = 20.0 * math.log10(max(pilot_amp, 1e-6))
            stereo_locked = pilot_amp > 0.025

            if self.stereo_enabled and self.stereo_mode != 'mono' and stereo_locked:
                if self.stereo_mode == 'stereo':
                    target_blend = 1.0
                else:
                    target_blend = max(0.0, min(1.0, (cnr_db - 18.0) / 14.0))
                self._stereo_blend = 0.70 * self._stereo_blend + 0.30 * target_blend
            else:
                self._stereo_blend = 0.0

            if self._stereo_blend > 0.02:
                p_unit = p_bb / np.maximum(np.abs(p_bb), 1e-6)
                phasor_19 = np.exp(1j * phi_19) * p_unit
                c38 = 2.0 * np.real(phasor_19 * phasor_19)
                m_diff_480, self._zi_diff = signal.sosfilt(self._aud15k_sos, mpx * c38, zi=self._zi_diff)
                m_diff_48 = m_diff_480[::IF_STAGE2_DECIM] * self._stereo_blend
                gain_norm = 1.0 / 0.90 if stereo_locked else 1.0
                left_48 = (m_sum_48 + m_diff_48) * gain_norm
                right_48 = (m_sum_48 - m_diff_48) * gain_norm
            else:
                _, self._zi_diff = signal.sosfilt(self._aud15k_sos, np.zeros_like(mpx), zi=self._zi_diff)
                gain_norm = (1.0 / 0.90) if stereo_locked else 1.0
                left_48 = m_sum_48 * gain_norm
                right_48 = m_sum_48 * gain_norm
            mpx_vis = mpx.astype(np.float32)
        else:
            mpx = (inst_freq_hz - self._cfo_hz_ema) / self.max_dev_hz
            if self.blanker_enabled:
                mpx, blanked_spikes = self._blank_clicks(mpx)

            aud_48, self._zi_nbfm_aud = signal.sosfilt(self._nbfm_aud_sos, mpx, zi=self._zi_nbfm_aud)
            left_48 = aud_48
            right_48 = aud_48
            pilot_db = -90.0
            stereo_locked = False
            self._stereo_blend = 0.0
            mpx_vis = mpx.astype(np.float32)

        if self.pilot_notch and self.mode == 'wbfm' and len(left_48) > 0:
            left_48, self._zi_notch_l = signal.sosfilt(self._notch19_sos, left_48, zi=self._zi_notch_l)
            right_48, self._zi_notch_r = signal.sosfilt(self._notch19_sos, right_48, zi=self._zi_notch_r)

        if self._de_sos is not None:
            left_48, self._zi_de_l = signal.sosfilt(self._de_sos, left_48, zi=self._zi_de_l)
            right_48, self._zi_de_r = signal.sosfilt(self._de_sos, right_48, zi=self._zi_de_r)

        quieting_db = self._measure_ultrasonic_quieting(mpx, fs_disc)
        peak_dev_khz = float(np.percentile(np.abs(mpx), 99.5)) * (self.max_dev_hz / 1000.0) if len(mpx) else 0.0
        rms_dev_khz = float(np.sqrt(np.mean(mpx * mpx))) * (self.max_dev_hz / 1000.0) if len(mpx) else 0.0

        is_modulated = bool(stereo_locked or (rms_dev_khz >= (0.8 if self.mode == 'wbfm' else 0.25)))
        s_cnr = max(0.0, min(1.0, cnr_db / 22.0))
        s_qui = max(0.0, min(1.0, quieting_db / 18.0))
        s_coh = max(0.0, min(1.0, (env_coherence - 0.45) / 0.45))
        s_mod = 1.0 if is_modulated else 0.4
        wave_score = 100.0 * (0.40 * s_cnr + 0.30 * s_qui + 0.20 * s_coh + 0.10 * s_mod)
        wave_detected = bool((cnr_db >= 6.0) and ((quieting_db >= 2.5) or (env_coherence >= 0.62)))
        if not wave_detected:
            wave_state = 'WEAK' if cnr_db >= 3.0 else 'NO SIGNAL'
        elif not is_modulated and cnr_db >= 8.0:
            wave_state = 'CW/SPUR'
        else:
            wave_state = 'LOCKED'

        # Pre-filter digital fine AFC pulls carrier into center of narrow IF filter
        if self.afc_enabled and (cnr_db >= 8.0) and (env_coherence >= 0.55):
            max_afc = 75_000.0 if self.mode == 'wbfm' else 6_000.0
            self._afc_offset_hz = float(np.clip(self._afc_offset_hz + 0.45 * block_cfo, -max_afc, max_afc))
            residual_cfo = 0.55 * block_cfo
        else:
            residual_cfo = self._cfo_hz_ema
        total_cfo_hz = self._afc_offset_hz + residual_cfo

        # Multi-criteria squelch with 1.5 dB hysteresis + 120 ms hang time (immune to brief fades/bursts)
        sq_open_ok = (cnr_db >= self.squelch_cnr_db) and (
            (self.squelch_cnr_db <= -50.0) or (quieting_db >= 2.0) or (env_coherence >= 0.58)
        )
        if self._squelch_open:
            if cnr_db < (self.squelch_cnr_db - 1.5):
                self._squelch_close_cnt += 1
                if self._squelch_close_cnt >= 6:
                    self._squelch_open = False
                    self._squelch_close_cnt = 0
            else:
                self._squelch_close_cnt = 0
        else:
            if sq_open_ok:
                self._squelch_open = True
                self._squelch_close_cnt = 0

        target_sq = 1.0 if self._squelch_open else 0.0
        n_aud = len(left_48)
        if abs(self._squelch_gain - target_sq) > 1e-4 and n_aud > 0:
            ramp_len = min(n_aud, int(0.005 * self.audio_fs))
            ramp = np.linspace(self._squelch_gain, target_sq, ramp_len, dtype=np.float64)
            env = np.empty(n_aud, dtype=np.float64)
            env[:ramp_len] = ramp
            env[ramp_len:] = target_sq
            self._squelch_gain = target_sq
        else:
            env = target_sq

        audio_lr = np.column_stack([left_48 * env, right_48 * env])
        audio_lr = np.clip(audio_lr, -1.5, 1.5).astype(np.float32)

        meta = {
            'est_rf_power_dbm': est_rf_power_dbm,
            'noise_floor_dbm': noise_floor_dbm,
            'ch_power_dbfs': ch_dbfs,
            'cnr_db': cnr_db,
            'quieting_db': quieting_db,
            'env_coherence': env_coherence,
            'is_modulated': is_modulated,
            'wave_score': wave_score,
            'wave_detected': wave_detected,
            'wave_state': wave_state,
            'cfo_hz': total_cfo_hz,
            'afc_hz': self._afc_offset_hz,
            'peak_dev_khz': peak_dev_khz,
            'rms_dev_khz': rms_dev_khz,
            'pilot_db': pilot_db,
            'stereo_locked': bool(stereo_locked),
            'stereo_blend_pct': round(self._stereo_blend * 100.0, 1),
            'blanked_spikes': blanked_spikes,
            'if_bw_hz': enbw,
            'dc_mode': 'pl_dfe' if self.pl_dc_active else 'host_sw',
            'squelch_open': bool(self._squelch_open),
            'z_if480': z_480.astype(np.complex64),
            'z_ch': z_ch.astype(np.complex64),
            'mpx': mpx_vis,
        }
        return audio_lr, meta


class SpectralVoiceDenoiser:
    """50%-overlap STFT Wiener spectral denoiser suppressing stationary FM background hiss."""

    def __init__(self, audio_fs: int = AUDIO_SAMPLE_RATE, n_fft: int = 480, hop: int = 240, gain_floor: float = 0.15):
        self.audio_fs = int(audio_fs)
        self.n_fft = int(n_fft)
        self.hop = int(hop)
        self.gain_floor = float(gain_floor)
        # Periodic sqrt-Hann guarantees exact COLA (sin^2 + cos^2 == 1.0) for 50% overlap
        self._win = np.sqrt(np.hanning(self.n_fft + 1)[:-1]).astype(np.float64)
        self._in_buf = np.zeros((self.hop, 2), dtype=np.float64)
        self._ola = np.zeros((self.hop, 2), dtype=np.float64)
        self._noise_psd: np.ndarray | None = None
        self._prev_post_snr: np.ndarray | None = None
        self._gain_smooth: np.ndarray | None = None
        self.last_reduction_db = 0.0

    def reset(self):
        self._in_buf = np.zeros((self.hop, 2), dtype=np.float64)
        self._ola = np.zeros((self.hop, 2), dtype=np.float64)
        self._noise_psd = None
        self._prev_post_snr = None
        self._gain_smooth = None
        self.last_reduction_db = 0.0

    def process(self, audio_lr: np.ndarray, active: bool = True) -> np.ndarray:
        arr = np.asarray(audio_lr, dtype=np.float64)
        n = len(arr)
        if n == 0:
            return arr.astype(np.float32)

        self._in_buf = np.vstack([self._in_buf, arr])
        out_chunks = []
        red_acc = []

        while len(self._in_buf) >= self.n_fft:
            frame = self._in_buf[:self.n_fft]
            self._in_buf = self._in_buf[self.hop:]

            win_l = frame[:, 0] * self._win
            win_r = frame[:, 1] * self._win
            spec_l = np.fft.rfft(win_l)
            spec_r = np.fft.rfft(win_r)
            spec_m = 0.5 * (spec_l + spec_r)
            pwr = (spec_m.real * spec_m.real + spec_m.imag * spec_m.imag) + 1e-18

            if active:
                if self._noise_psd is None:
                    self._noise_psd = pwr.copy()
                else:
                    # Speech-aware tracking: adapt fast during quiet/noise, slow when high SNR
                    snr_inst = pwr / np.maximum(self._noise_psd, 1e-18)
                    alpha = np.where(snr_inst < 2.5, 0.14, 0.01)
                    self._noise_psd = (1.0 - alpha) * self._noise_psd + alpha * pwr

                # Oversubtraction factor (1.8) compensates chi^2 exponential bin variance without musical noise
                post_snr = np.maximum(pwr / np.maximum(1.8 * self._noise_psd, 1e-18) - 1.0, 0.0)
                if self._prev_post_snr is None:
                    prior_snr = post_snr
                else:
                    prior_snr = 0.82 * np.maximum(self._prev_post_snr, 0.0) + 0.18 * post_snr
                self._prev_post_snr = post_snr

                g = prior_snr / (1.0 + prior_snr)
                g = np.clip(g, self.gain_floor, 1.0)
                if self._gain_smooth is None:
                    self._gain_smooth = g
                else:
                    self._gain_smooth = 0.55 * self._gain_smooth + 0.45 * g
                gain = self._gain_smooth
                in_e = float(np.sum(pwr))
                out_e = float(np.sum(pwr * gain * gain))
                red_acc.append(10.0 * math.log10(max(in_e, 1e-20) / max(out_e, 1e-20)))
            else:
                gain = 1.0

            rec_l = np.fft.irfft(spec_l * gain, n=self.n_fft) * self._win
            rec_r = np.fft.irfft(spec_r * gain, n=self.n_fft) * self._win
            out_hop = np.column_stack([
                self._ola[:, 0] + rec_l[:self.hop],
                self._ola[:, 1] + rec_r[:self.hop],
            ])
            self._ola = np.column_stack([rec_l[self.hop:], rec_r[self.hop:]])
            out_chunks.append(out_hop)

        if red_acc:
            self.last_reduction_db = float(np.mean(red_acc))

        if not out_chunks:
            return np.zeros((n, 2), dtype=np.float32)
        y = np.vstack(out_chunks)
        return y[:n].astype(np.float32)


class AudioDspChain:
    """Post-demodulation voice EQ, spectral NR denoiser, RMS voice AGC, and soft limiter."""

    PROFILES = ('flat', 'voice', 'warm')

    def __init__(
        self,
        audio_fs: int = AUDIO_SAMPLE_RATE,
        profile: str = 'flat',
        nr_enabled: bool = False,
        agc_enabled: bool = False,
        volume: float = 1.0,
    ):
        self.audio_fs = int(audio_fs)
        self.profile = profile if profile in self.PROFILES else 'flat'
        self.nr_enabled = bool(nr_enabled)
        self.agc_enabled = bool(agc_enabled)
        self.volume = float(volume)
        self.denoiser = SpectralVoiceDenoiser(audio_fs=self.audio_fs)
        self._was_squelch_open = True
        self._agc_gain = 1.0
        self.last_agc_db = 0.0
        self._init_eq()

    def _init_eq(self):
        if self.profile == 'voice':
            hp = signal.butter(2, 95.0, btype='highpass', fs=self.audio_fs, output='sos')
            pk = _design_peaking_sos(2_600.0, 1.1, 4.5, fs=self.audio_fs)
            lp = signal.butter(2, 7_500.0, btype='lowpass', fs=self.audio_fs, output='sos')
            self._eq_sos = np.vstack([hp, pk, lp])
        elif self.profile == 'warm':
            hp = signal.butter(2, 55.0, btype='highpass', fs=self.audio_fs, output='sos')
            ls = _design_lowshelf_sos(140.0, 3.0, fs=self.audio_fs)
            pk = _design_peaking_sos(3_500.0, 1.0, 2.0, fs=self.audio_fs)
            self._eq_sos = np.vstack([hp, ls, pk])
        else:
            self._eq_sos = None

        if self._eq_sos is not None:
            self._zi_l = np.zeros((self._eq_sos.shape[0], 2), dtype=np.float64)
            self._zi_r = np.zeros((self._eq_sos.shape[0], 2), dtype=np.float64)
        else:
            self._zi_l = None
            self._zi_r = None

    def set_params(
        self,
        profile: str | None = None,
        nr_enabled: bool | None = None,
        agc_enabled: bool | None = None,
        volume: float | None = None,
    ):
        if profile is not None and profile in self.PROFILES and profile != self.profile:
            self.profile = profile
            self._init_eq()
        if nr_enabled is not None:
            if bool(nr_enabled) and not self.nr_enabled:
                self.denoiser.reset()
            self.nr_enabled = bool(nr_enabled)
        if agc_enabled is not None:
            self.agc_enabled = bool(agc_enabled)
        if volume is not None:
            self.volume = max(0.0, min(2.5, float(volume)))

    def process(self, audio_lr: np.ndarray, squelch_open: bool = True) -> tuple[np.ndarray, dict]:
        arr = np.asarray(audio_lr, dtype=np.float64)
        if len(arr) == 0:
            return arr.astype(np.float32), {'nr_db': 0.0, 'agc_db': 0.0}

        if self.nr_enabled and squelch_open:
            arr = self.denoiser.process(arr, active=True).astype(np.float64)
        else:
            if self._was_squelch_open and not squelch_open:
                self.denoiser.reset()
            self.denoiser.last_reduction_db = 0.0
        self._was_squelch_open = bool(squelch_open)

        if self._eq_sos is not None:
            l_out, self._zi_l = signal.sosfilt(self._eq_sos, arr[:, 0], zi=self._zi_l)
            r_out, self._zi_r = signal.sosfilt(self._eq_sos, arr[:, 1], zi=self._zi_r)
            arr = np.column_stack([l_out, r_out])

        if self.agc_enabled and squelch_open:
            rms = max(float(np.sqrt(np.mean(arr * arr))), 1e-4)
            target_rms = 0.18  # -14.9 dBFS voice target with headroom above soft limiter
            desired = min(6.3, max(0.25, target_rms / rms))
            alpha = 0.25 if desired < self._agc_gain else 0.08
            self._agc_gain = (1.0 - alpha) * self._agc_gain + alpha * desired
        elif not self.agc_enabled:
            self._agc_gain = 1.0

        arr = arr * self._agc_gain * self.volume
        if self.agc_enabled or self.volume != 1.0 or self.profile != 'flat':
            arr = 0.95 * np.tanh(arr / 0.95)

        self.last_agc_db = 20.0 * math.log10(max(self._agc_gain, 1e-6))
        return np.clip(arr, -1.0, 1.0).astype(np.float32), {
            'nr_db': float(self.denoiser.last_reduction_db),
            'agc_db': float(self.last_agc_db),
        }


class AudioSinadAnalyzer:
    """Rolling FFT SINAD / (S+N+D)/(N+D) and THD analyzer at `48 kHz`."""

    def __init__(self, audio_fs: int = AUDIO_SAMPLE_RATE, window_samples: int = 12_000, band_hz=(50.0, 15_000.0)):
        self.audio_fs = int(audio_fs)
        self.window_samples = int(window_samples)
        self.band_hz = (float(band_hz[0]), float(band_hz[1]))
        self._buf = np.zeros(self.window_samples, dtype=np.float64)
        self._filled = 0

    def set_band(self, band_hz: tuple[float, float]):
        self.band_hz = (float(band_hz[0]), float(band_hz[1]))

    def push(self, audio_samples: np.ndarray):
        x = np.asarray(audio_samples, dtype=np.float64)
        if x.ndim == 2:
            x = 0.5 * (x[:, 0] + x[:, 1])
        n = len(x)
        if n == 0:
            return
        if n >= self.window_samples:
            self._buf[:] = x[-self.window_samples:]
            self._filled = self.window_samples
        else:
            self._buf[:-n] = self._buf[n:]
            self._buf[-n:] = x
            self._filled = min(self.window_samples, self._filled + n)

    def measure(self, target_tone_hz: float = 1000.0) -> dict:
        n = self._filled
        if n < 2048:
            return {
                'ready': False,
                'sinad_db': 0.0,
                'snr_db': 0.0,
                'thd_pct': 0.0,
                'tone_hz': 0.0,
                'audio_rms_dbfs': -120.0,
                'freqs_hz': np.array([], dtype=np.float32),
                'spec_db': np.array([], dtype=np.float32),
            }
        x = self._buf[-n:]
        rms = float(np.sqrt(np.mean(x * x)))
        rms_dbfs = 20.0 * math.log10(max(rms, 1e-6))

        win = np.hanning(n)
        spec = np.fft.rfft(x * win)
        freqs = np.fft.rfftfreq(n, d=1.0 / float(self.audio_fs))
        pwr = (np.abs(spec) ** 2) / (np.sum(win ** 2) + 1e-20)

        f_lo, f_hi = self.band_hz
        band_mask = (freqs >= f_lo) & (freqs <= f_hi)
        near_mask = band_mask & (np.abs(freqs - float(target_tone_hz)) <= 45.0)
        if not np.any(near_mask):
            peak_hz = float(target_tone_hz)
        else:
            cand_idx = np.flatnonzero(near_mask)
            best_idx = int(cand_idx[int(np.argmax(pwr[cand_idx]))])
            peak_hz = float(freqs[best_idx])

        fund_mask = band_mask & (np.abs(freqs - peak_hz) <= 25.0)
        nd_mask = band_mask & (~fund_mask)

        p_fund = float(np.sum(pwr[fund_mask]))
        p_nd = float(np.sum(pwr[nd_mask]))
        p_total = p_fund + p_nd

        p_harm = 0.0
        for h in range(2, 6):
            fh = h * peak_hz
            if fh <= f_hi:
                hmask = band_mask & (np.abs(freqs - fh) <= 25.0)
                p_harm += float(np.sum(pwr[hmask]))

        sinad_db = 10.0 * math.log10(max(p_total, 1e-20) / max(p_nd, 1e-20))
        snr_db = 10.0 * math.log10(max(p_fund, 1e-20) / max(p_nd, 1e-20))
        thd_pct = 100.0 * math.sqrt(max(p_harm, 0.0) / max(p_fund, 1e-20))

        vis_mask = freqs <= 16_000.0
        spec_db = 10.0 * np.log10(np.maximum(pwr[vis_mask], 1e-12)).astype(np.float32)

        return {
            'ready': True,
            'sinad_db': sinad_db,
            'snr_db': snr_db,
            'thd_pct': thd_pct,
            'tone_hz': peak_hz,
            'audio_rms_dbfs': rms_dbfs,
            'freqs_hz': freqs[vis_mask].astype(np.float32),
            'spec_db': spec_db,
        }


class SimulatedFmChannel:
    """Calibrated RF thermal-noise + Zero-IF DC spike + 12-bit ADC channel simulator."""

    def __init__(
        self,
        rf_fs: int = RF_SAMPLE_RATE,
        target_dbm: float = -80.0,
        rx_gain_db: float = 55.0,
        cal_offset_db: float = DEFAULT_CAL_OFFSET_DB,
        nf_db: float = 4.0,
        cfo_hz: float = 0.0,
        dc_offset_dbfs: float = -38.0,
        quantize_12bit: bool = True,
        seed: int = 2026,
    ):
        self.rf_fs = int(rf_fs)
        self.target_dbm = float(target_dbm)
        self.rx_gain_db = float(rx_gain_db)
        self.cal_offset_db = float(cal_offset_db)
        self.nf_db = float(nf_db)
        self.cfo_hz = float(cfo_hz)
        self.dc_offset_dbfs = float(dc_offset_dbfs)
        self.quantize_12bit = bool(quantize_12bit)
        self.rng = np.random.default_rng(seed)
        self._phase_cfo = 0.0

    def apply(self, tx_iq_unit_rms: np.ndarray) -> np.ndarray:
        """Apply calibrated path loss, CFO, thermal noise (`kTB + NF`), Zero-IF DC spike, and 12-bit ADC."""
        x = np.asarray(tx_iq_unit_rms, dtype=np.complex128)
        n = len(x)
        if n == 0:
            return x.astype(np.complex64)

        # Signal RMS in dBFS = target_dbm + rx_gain_db - cal_offset_db
        sig_dbfs = self.target_dbm + self.rx_gain_db - self.cal_offset_db
        sig_amp = 10.0 ** (sig_dbfs / 20.0)
        x_rms = float(np.sqrt(np.mean(np.abs(x) ** 2))) or 1.0
        y = x * (sig_amp / x_rms)

        if self.cfo_hz != 0.0:
            dphi = 2.0 * np.pi * self.cfo_hz / float(self.rf_fs)
            phi = self._phase_cfo + dphi * np.arange(1, n + 1, dtype=np.float64)
            self._phase_cfo = float(phi[-1] % (2.0 * np.pi))
            y = y * np.exp(1j * phi)

        # Thermal noise across rf_fs: -174 dBm/Hz + 10*log10(rf_fs) + NF
        noise_dbm = -174.0 + 10.0 * math.log10(float(self.rf_fs)) + self.nf_db
        noise_dbfs = noise_dbm + self.rx_gain_db - self.cal_offset_db
        noise_std_per_comp = (10.0 ** (noise_dbfs / 20.0)) / math.sqrt(2.0)
        noise = noise_std_per_comp * (self.rng.standard_normal(n) + 1j * self.rng.standard_normal(n))
        y = y + noise

        if self.dc_offset_dbfs > -120.0:
            dc_amp = 10.0 ** (self.dc_offset_dbfs / 20.0)
            y = y + dc_amp * (0.8 + 0.6j)

        if self.quantize_12bit:
            i_q = np.clip(np.rint(y.real * 2048.0), -2048.0, 2047.0) / 2048.0
            q_q = np.clip(np.rint(y.imag * 2048.0), -2048.0, 2047.0) / 2048.0
            y = i_q + 1j * q_q

        return y.astype(np.complex64)


class MultiStationSimSource:
    """Multi-station RF band simulator (broadcast FM stations + optional CW spur + thermal noise)."""

    DEFAULT_STATIONS = (
        (91.0e6, -72.0, True, 1000.0, 22_500.0),
        (99.9e6, -78.0, True, 800.0, 22_500.0),
        (100.0e6, -68.0, False, 0.0, 0.0),  # Unmodulated Ethernet/XO CW decoy spur
        (104.5e6, -84.0, False, 1200.0, 22_500.0),
    )

    def __init__(
        self,
        stations=None,
        rf_fs: int = RF_SAMPLE_RATE,
        rx_gain_db: float = 55.0,
        cal_offset_db: float = DEFAULT_CAL_OFFSET_DB,
        nf_db: float = 4.0,
        seed: int = 2026,
    ):
        self.stations = list(stations if stations is not None else self.DEFAULT_STATIONS)
        self.rf_fs = int(rf_fs)
        self.rx_gain_db = float(rx_gain_db)
        self.cal_offset_db = float(cal_offset_db)
        self.nf_db = float(nf_db)
        self.rng = np.random.default_rng(seed)
        self._sample_pos = 0

    def capture(self, lo_hz: float, n_samples: int = 48_000) -> np.ndarray:
        t = (self._sample_pos + np.arange(n_samples, dtype=np.float64)) / float(self.rf_fs)
        self._sample_pos += n_samples
        y = np.zeros(n_samples, dtype=np.complex128)

        for freq_hz, pwr_dbm, stereo, tone_hz, dev_hz in self.stations:
            f_off = float(freq_hz) - float(lo_hz)
            if abs(f_off) > 0.48 * self.rf_fs:
                continue
            amp = 10.0 ** ((float(pwr_dbm) + self.rx_gain_db - self.cal_offset_db) / 20.0)
            if float(dev_hz) <= 0.0 or float(tone_hz) <= 0.0:
                y += amp * np.exp(1j * 2.0 * np.pi * f_off * t)
            else:
                if stereo:
                    # Integrate normalized cos tone + pilot accurately for MPX spectrum
                    phi_fm = (float(dev_hz) * 0.90 / float(tone_hz)) * (1.0 - np.cos(2.0 * math.pi * float(tone_hz) * t)) * 0.5 + \
                             (75_000.0 * 0.09 / 19_000.0) * np.sin(2.0 * np.pi * 19_000.0 * t)
                else:
                    phi_fm = (float(dev_hz) / float(tone_hz)) * (1.0 - np.cos(2.0 * np.pi * float(tone_hz) * t))
                y += amp * np.exp(1j * (2.0 * np.pi * f_off * t + phi_fm))

        noise_dbm = -174.0 + 10.0 * math.log10(float(self.rf_fs)) + self.nf_db
        noise_dbfs = noise_dbm + self.rx_gain_db - self.cal_offset_db
        n_std = (10.0 ** (noise_dbfs / 20.0)) / math.sqrt(2.0)
        y += n_std * (self.rng.standard_normal(n_samples) + 1j * self.rng.standard_normal(n_samples))
        y += (10.0 ** (-42.0 / 20.0)) * (0.8 + 0.6j)  # AD9361 0 Hz DC spike
        return y.astype(np.complex64)


class FmBandScanner:
    """Two-stage wideband FFT + multi-criteria FM wave-verification scanner & seeker."""

    def __init__(self, mode: str = 'wbfm', rx_gain_db: float = 55.0, cal_offset_db: float = DEFAULT_CAL_OFFSET_DB, lo_offset_hz: float = DEFAULT_LO_OFFSET_HZ):
        self.mode = mode
        self.rx_gain_db = float(rx_gain_db)
        self.cal_offset_db = float(cal_offset_db)
        self.lo_offset_hz = float(lo_offset_hz)

    def _coarse_grid(
        self,
        read_at_lo,
        start_hz: float,
        stop_hz: float,
        step_hz: float,
    ) -> tuple[np.ndarray, np.ndarray]:
        hop_hz = 1_400_000.0
        n_fft = 4096
        win = np.hanning(n_fft)
        norm = float(np.sum(win ** 2) * n_fft)
        ch_half = 48_000.0 if self.mode == 'wbfm' else 8_000.0

        grid = np.arange(float(start_hz), float(stop_hz) + 0.5 * float(step_hz), float(step_hz))
        grid_cnr = np.full(len(grid), -99.0, dtype=np.float64)

        lo_c = float(start_hz) + 0.5 * hop_hz
        while lo_c <= float(stop_hz) + 0.5 * hop_hz:
            iq = read_at_lo(lo_c)
            if len(iq) >= n_fft:
                seg = iq[:n_fft]
                spec = np.fft.fft(seg * win, n=n_fft)
                pwr = (np.abs(spec) ** 2) / norm
                freqs = np.fft.fftfreq(n_fft, d=1.0 / float(RF_SAMPLE_RATE))
                valid_noise = (np.abs(freqs) <= 750_000.0) & (np.abs(freqs) > 12_000.0)
                bin_df = float(RF_SAMPLE_RATE) / float(n_fft)
                n_bin = float(np.percentile(pwr[valid_noise], 20.0)) / 0.2231435513142097
                n_ch = max(n_bin * (2.0 * ch_half / bin_df), 1e-20)

                sub_idx = np.flatnonzero((grid >= lo_c - 0.55 * hop_hz) & (grid <= lo_c + 0.55 * hop_hz))
                for idx in sub_idx:
                    off = grid[idx] - lo_c
                    # Require non-DC bins (avoid raw 0 Hz LO leak masquerading as station)
                    m = (np.abs(freqs - off) <= ch_half) & (np.abs(freqs) > 8_000.0)
                    if np.any(m):
                        p_tot = float(np.sum(pwr[m]))
                        cnr = 10.0 * math.log10(max(p_tot - n_ch, 1e-20) / n_ch)
                        if cnr > grid_cnr[idx]:
                            grid_cnr[idx] = cnr
            lo_c += hop_hz

        return grid, grid_cnr

    def _verify_candidate(self, read_at_lo, cand_hz: float, step_hz: float, min_cnr_db: float, include_spurs: bool) -> dict | None:
        demod = FmDemodulator(
            mode=self.mode,
            stereo_enabled=True,
            stereo_mode='stereo',
            if_bw_hz=120_000.0 if self.mode == 'wbfm' else 12_500.0,
            afc_enabled=False,
            lo_offset_hz=self.lo_offset_hz,
            squelch_cnr_db=-100.0,
        )
        lo_hz = float(cand_hz) - self.lo_offset_hz
        meta = {}
        for _ in range(3):
            iq = read_at_lo(lo_hz)
            _, meta = demod.demodulate_block(iq, rx_gain_db=self.rx_gain_db, cal_offset_db=self.cal_offset_db)

        if not meta or meta['cnr_db'] < float(min_cnr_db) or not meta['wave_detected']:
            return None
        if (not include_spurs) and (not meta['is_modulated']):
            return None

        cfo = float(meta['cfo_hz'])
        if abs(cfo) > 0.75 * float(step_hz):
            return None
        if abs(cfo) > 0.45 * float(step_hz):
            snapped = round((cand_hz + cfo) / float(step_hz)) * float(step_hz)
        else:
            snapped = float(cand_hz)
        return {
            'freq_hz': snapped,
            'freq_mhz': round(snapped / 1e6, 4),
            'est_rf_power_dbm': round(float(meta['est_rf_power_dbm']), 2),
            'cnr_db': round(float(meta['cnr_db']), 2),
            'quieting_db': round(float(meta['quieting_db']), 2),
            'env_coherence': round(float(meta['env_coherence']), 3),
            'wave_score': round(float(meta['wave_score']), 1),
            'stereo_locked': bool(meta['stereo_locked']),
            'rms_dev_khz': round(float(meta['rms_dev_khz']), 2),
            'is_modulated': bool(meta['is_modulated']),
            'wave_state': meta['wave_state'],
        }

    def scan_band(
        self,
        read_at_lo,
        start_hz: float = 87.5e6,
        stop_hz: float = 108.0e6,
        step_hz: float = 100_000.0,
        min_cnr_db: float = 8.0,
        include_spurs: bool = False,
    ) -> list[dict]:
        """Scan RF band and return Stage-2 verified FM stations sorted by frequency."""
        grid, grid_cnr = self._coarse_grid(read_at_lo, start_hz, stop_hz, step_hz)
        rem_cnr = grid_cnr.copy()
        thresh = max(3.0, float(min_cnr_db) - 4.0)
        min_sep = 200_000.0 if self.mode == 'wbfm' else 25_000.0
        by_freq: dict[int, dict] = {}

        for _ in range(40):
            if len(rem_cnr) == 0:
                break
            idx = int(np.argmax(rem_cnr))
            if float(rem_cnr[idx]) < thresh:
                break
            cand = float(grid[idx])
            st = self._verify_candidate(read_at_lo, cand, step_hz, min_cnr_db, include_spurs)
            if st is None:
                rem_cnr[idx] = -100.0
                continue
            key = int(round(st['freq_hz']))
            if key not in by_freq or st['cnr_db'] > by_freq[key]['cnr_db']:
                by_freq[key] = st
            rem_cnr[np.abs(grid - float(st['freq_hz'])) < min_sep] = -100.0

        return [by_freq[k] for k in sorted(by_freq)]

    def seek_station(
        self,
        read_at_lo,
        current_freq_hz: float,
        direction: int = 1,
        start_hz: float = 87.5e6,
        stop_hz: float = 108.0e6,
        step_hz: float = 100_000.0,
        min_cnr_db: float = 8.0,
        include_spurs: bool = False,
    ) -> dict | None:
        """Fast directional seek returning the next verified FM station (with wraparound)."""
        stations = self.scan_band(
            read_at_lo,
            start_hz=start_hz,
            stop_hz=stop_hz,
            step_hz=step_hz,
            min_cnr_db=min_cnr_db,
            include_spurs=include_spurs,
        )
        if not stations:
            return None
        tol = max(0.6 * float(step_hz), 15_000.0)
        cur = float(current_freq_hz)
        if direction >= 0:
            for st in stations:
                if st['freq_hz'] > cur + tol:
                    return st
            return stations[0]
        for st in reversed(stations):
            if st['freq_hz'] < cur - tol:
                return st
        return stations[-1]


class UdpAudioSender:
    """Streams `48 kHz` stereo 16-bit PCM over Ethernet UDP (`raw` s16le for ffplay, or `fmau` framed)."""

    def __init__(self, host: str, port: int, fmt: str = 'raw', chunk_frames: int = 240):
        self.host = str(host)
        self.port = int(port)
        self.fmt = fmt if fmt in ('raw', 'fmau') else 'raw'
        self.chunk_frames = int(chunk_frames)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.packets_sent = 0
        self.bytes_sent = 0
        self._seq = 0

    def send_audio(self, audio_lr: np.ndarray):
        arr = np.asarray(audio_lr, dtype=np.float32)
        if arr.ndim == 1:
            arr = np.column_stack([arr, arr])
        pcm = np.clip(np.rint(arr * 32767.0), -32768.0, 32767.0).astype('<i2')
        n = len(pcm)
        pos = 0
        while pos < n:
            part = pcm[pos:pos + self.chunk_frames]
            payload = part.tobytes()
            if self.fmt == 'fmau':
                hdr = _FMAU_STRUCT.pack(_FMAU_MAGIC, self._seq, AUDIO_SAMPLE_RATE, int(time.monotonic() * 1e6))
                pkt = hdr + payload
            else:
                pkt = payload
            try:
                self.sock.sendto(pkt, (self.host, self.port))
                self.packets_sent += 1
                self.bytes_sent += len(pkt)
                self._seq += 1
            except OSError:
                pass
            pos += len(part)

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


class UdpAudioReceiver:
    """Receives `raw` s16le or `fmau` stereo UDP PCM streams into a bounded ring buffer."""

    def __init__(self, bind_host: str = '0.0.0.0', bind_port: int = DEFAULT_TX_AUDIO_PORT, ring_seconds: float = 1.5):
        self.bind_host = str(bind_host)
        self.bind_port = int(bind_port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((self.bind_host, self.bind_port))
        self.sock.settimeout(0.2)
        self.bound_port = int(self.sock.getsockname()[1])

        self._cap = int(AUDIO_SAMPLE_RATE * ring_seconds)
        self._ring = np.zeros((self._cap, 2), dtype=np.float32)
        self._rpos = 0
        self._wpos = 0
        self._avail = 0
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self.packets_received = 0
        self.bytes_received = 0

        self._thread = threading.Thread(target=self._rx_loop, daemon=True, name='FmUdpAudioRx')
        self._thread.start()

    def _rx_loop(self):
        while not self._stop.is_set():
            try:
                pkt, _ = self.sock.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                break
            if not pkt:
                continue
            self.packets_received += 1
            self.bytes_received += len(pkt)
            payload = pkt
            if len(pkt) >= _FMAU_STRUCT.size and pkt[:4] == _FMAU_MAGIC:
                payload = pkt[_FMAU_STRUCT.size:]
            n_frames = len(payload) // 4
            if n_frames <= 0:
                continue
            pcm = np.frombuffer(payload[:n_frames * 4], dtype='<i2').reshape(n_frames, 2).astype(np.float32) / 32768.0
            with self._lock:
                if n_frames >= self._cap:
                    pcm = pcm[-self._cap:]
                    self._ring[:] = pcm
                    self._rpos = 0
                    self._wpos = 0
                    self._avail = self._cap
                    continue
                first = min(n_frames, self._cap - self._wpos)
                self._ring[self._wpos:self._wpos + first] = pcm[:first]
                rem = n_frames - first
                if rem > 0:
                    self._ring[:rem] = pcm[first:]
                self._wpos = (self._wpos + n_frames) % self._cap
                new_avail = self._avail + n_frames
                if new_avail > self._cap:
                    overflow = new_avail - self._cap
                    self._rpos = (self._rpos + overflow) % self._cap
                    new_avail = self._cap
                self._avail = new_avail

    def read(self, n_frames: int) -> np.ndarray:
        out = np.zeros((n_frames, 2), dtype=np.float32)
        with self._lock:
            take = min(n_frames, self._avail)
            if take > 0:
                first = min(take, self._cap - self._rpos)
                out[:first] = self._ring[self._rpos:self._rpos + first]
                rem = take - first
                if rem > 0:
                    out[first:take] = self._ring[:rem]
                self._rpos = (self._rpos + take) % self._cap
                self._avail -= take
        return out

    def close(self):
        self._stop.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self._thread.join(timeout=1.0)


class LocalAudioPlayer:
    """Non-blocking host audio sink via pw-play (--raw), paplay, or aplay."""

    def __init__(self, sample_rate: int = AUDIO_SAMPLE_RATE, channels: int = 2):
        self.sample_rate = int(sample_rate)
        self.channels = int(channels)
        self.proc: subprocess.Popen | None = None
        self.backend = 'none'
        self._muted = False
        self._closed = False
        self._queue: deque[bytes] = deque(maxlen=24)
        self._cond = threading.Condition()
        self._failed_backends: set[str] = set()
        self._proc_started_ts = 0.0
        self._last_start_ts = 0.0
        self._start_player()
        self._writer = threading.Thread(target=self._writer_loop, daemon=True, name='LocalAudioSink')
        self._writer.start()

    def _cleanup_proc(self, proc: subprocess.Popen | None):
        if proc is None:
            return
        try:
            if proc.stdin:
                proc.stdin.close()
        except OSError:
            pass
        try:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=1.0)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def _start_player(self):
        self._last_start_ts = time.monotonic()
        cmds = []
        if shutil.which('paplay'):
            cmds.append(('paplay', [
                'paplay', '--raw', '--format=s16le',
                f'--rate={self.sample_rate}', f'--channels={self.channels}',
                '--latency-msec=120',
            ]))
        if shutil.which('pw-play'):
            cmds.append(('pw-play', [
                'pw-play', '--raw', '--format=s16',
                f'--rate={self.sample_rate}', f'--channels={self.channels}',
                '--latency=40ms', '-',
            ]))
        if shutil.which('aplay'):
            cmds.append(('aplay', [
                'aplay', '-q', '-t', 'raw', '-f', 'S16_LE',
                '-r', str(self.sample_rate), '-c', str(self.channels), '-',
            ]))

        probe_pcm = b'\x00' * (int(self.sample_rate * 0.06) * self.channels * 2)
        for name, cmd in cmds:
            if name in self._failed_backends:
                continue
            proc = None
            try:
                proc = subprocess.Popen(
                    cmd,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                if proc.stdin is not None:
                    proc.stdin.write(probe_pcm)
                    proc.stdin.flush()
                time.sleep(0.06)
                if proc.poll() is None:
                    self.proc = proc
                    self.backend = name
                    self._proc_started_ts = time.monotonic()
                    return
                self._failed_backends.add(name)
                self._cleanup_proc(proc)
            except OSError:
                self._failed_backends.add(name)
                self._cleanup_proc(proc)
        self.proc = None
        self.backend = 'none'

    def _writer_loop(self):
        primed = False
        while True:
            with self._cond:
                while not self._queue and not self._closed:
                    primed = False
                    self._cond.wait(timeout=0.25)
                if self._closed:
                    break
                if not primed:
                    # Wait briefly (up to 120 ms) to accumulate 6 blocks and burst-prime sink ring
                    deadline = time.monotonic() + 0.12
                    while len(self._queue) < 6 and not self._closed:
                        rem = deadline - time.monotonic()
                        if rem <= 0.0:
                            break
                        self._cond.wait(timeout=rem)
                    if self._closed:
                        break
                    primed = True
                    if not self._queue:
                        continue
                    pcm = b''.join(self._queue)
                    self._queue.clear()
                else:
                    pcm = self._queue.popleft()

            proc = self.proc
            if proc is None or proc.poll() is not None:
                if proc is not None and (time.monotonic() - self._proc_started_ts) < 1.0:
                    self._failed_backends.add(self.backend)
                self._cleanup_proc(proc)
                self.proc = None
                if (time.monotonic() - self._last_start_ts) >= 1.5:
                    self._start_player()
                proc = self.proc
                if proc is None or proc.stdin is None:
                    continue

            try:
                proc.stdin.write(pcm)
                proc.stdin.flush()
            except (BrokenPipeError, OSError):
                if (time.monotonic() - self._proc_started_ts) < 1.0:
                    self._failed_backends.add(self.backend)
                self._cleanup_proc(proc)
                self.proc = None

    def is_active(self) -> bool:
        proc = self.proc
        return (not self._closed) and (proc is not None) and (proc.poll() is None)

    def status_label(self) -> str:
        if not self.is_active():
            return 'unavailable'
        if self._muted:
            return f'{self.backend} (MUTED)'
        return f'{self.backend} (ON)'

    def set_muted(self, muted: bool):
        self._muted = bool(muted)
        if self._muted:
            with self._cond:
                self._queue.clear()

    def write(self, audio_lr: np.ndarray):
        if self._muted or self._closed:
            return
        arr = np.asarray(audio_lr, dtype=np.float32)
        if len(arr) == 0:
            return
        if arr.ndim == 1:
            arr = np.column_stack([arr, arr])
        pcm = np.clip(np.rint(arr * 30000.0), -32768.0, 32767.0).astype('<i2').tobytes()
        with self._cond:
            if not self._muted and not self._closed:
                self._queue.append(pcm)
                self._cond.notify()

    def close(self):
        with self._cond:
            self._closed = True
            self._queue.clear()
            self._cond.notify_all()
        proc = self.proc
        self.proc = None
        self._cleanup_proc(proc)
        if self._writer.is_alive():
            self._writer.join(timeout=1.0)


class AudioSourceGenerator:
    """Continuous 48 kHz stereo audio source (`tone`, `demo`, `file`, or `udp`)."""

    def __init__(
        self,
        source: str = 'demo',
        audio_fs: int = AUDIO_SAMPLE_RATE,
        tone_hz: float = 1000.0,
        file_path: str | None = None,
        udp_listen: str = f'0.0.0.0:{DEFAULT_TX_AUDIO_PORT}',
    ):
        self.audio_fs = int(audio_fs)
        self.source = source
        self.tone_hz = float(tone_hz)
        self.file_path = file_path
        self.udp_listen = udp_listen
        self._sample_idx = 0
        self._file_pcm: np.ndarray | None = None
        self._file_pos = 0
        self._udp_rx: UdpAudioReceiver | None = None

        self.configure(source=source, tone_hz=tone_hz, file_path=file_path, udp_listen=udp_listen)

    def configure(
        self,
        source: str | None = None,
        tone_hz: float | None = None,
        file_path: str | None = None,
        udp_listen: str | None = None,
    ):
        if tone_hz is not None:
            self.tone_hz = float(tone_hz)
        if file_path is not None:
            self.file_path = file_path
        if udp_listen is not None:
            self.udp_listen = udp_listen
        if source is not None and source != self.source:
            self.source = source
            self._close_inputs()
        if self.source == 'file' and self._file_pcm is None and self.file_path:
            self._file_pcm = self._load_audio_file(self.file_path)
            self._file_pos = 0
        if self.source == 'udp' and self._udp_rx is None:
            host, port = parse_host_port(self.udp_listen, '0.0.0.0', DEFAULT_TX_AUDIO_PORT)
            self._udp_rx = UdpAudioReceiver(host, port)

    def _load_audio_file(self, path: str) -> np.ndarray:
        p = Path(path)
        if not p.is_file():
            raise FileNotFoundError(f'Audio file not found: {path}')
        if p.suffix.lower() == '.wav':
            with wave.open(str(p), 'rb') as wf:
                sr = wf.getframerate()
                ch = wf.getnchannels()
                sw = wf.getsampwidth()
                raw = wf.readframes(wf.getnframes())
            if sw == 2:
                arr = np.frombuffer(raw, dtype='<i2').astype(np.float32) / 32768.0
                arr = arr.reshape(-1, ch)
                if ch == 1:
                    arr = np.column_stack([arr[:, 0], arr[:, 0]])
                elif ch > 2:
                    arr = arr[:, :2]
                if sr == self.audio_fs:
                    return arr
        if not shutil.which('ffmpeg'):
            raise RuntimeError('ffmpeg is required to decode non-48kHz or compressed audio files')
        cmd = [
            'ffmpeg', '-v', 'error', '-i', str(p),
            '-vn', '-acodec', 'pcm_s16le', '-ar', str(self.audio_fs), '-ac', '2',
            '-f', 's16le', '-',
        ]
        res = subprocess.run(cmd, capture_output=True, check=True)
        arr = np.frombuffer(res.stdout, dtype='<i2').astype(np.float32) / 32768.0
        return arr.reshape(-1, 2)

    def _close_inputs(self):
        if self._udp_rx is not None:
            self._udp_rx.close()
            self._udp_rx = None

    def next_block(self, n_frames: int) -> np.ndarray:
        idx = self._sample_idx + np.arange(n_frames, dtype=np.float64)
        t = idx / float(self.audio_fs)
        self._sample_idx += n_frames

        if self.source == 'tone':
            s = np.sin(2.0 * np.pi * self.tone_hz * t)
            return np.column_stack([s, s]).astype(np.float32)

        if self.source == 'voice':
            syllable = (t / 0.28).astype(np.int64) % 4
            env_t = np.mod(t, 0.28)
            gate = ((env_t >= 0.02) & (env_t <= 0.22)).astype(np.float64)
            smooth_gate = np.sin(np.pi * np.clip((env_t - 0.02) / 0.20, 0.0, 1.0)) * gate
            f0 = 140.0 + 18.0 * np.sin(2.0 * np.pi * 1.4 * t)
            glottal = (
                0.55 * np.sin(2.0 * np.pi * f0 * t)
                + 0.30 * np.sin(2.0 * np.pi * 2.0 * f0 * t)
                + 0.18 * np.sin(2.0 * np.pi * 3.0 * f0 * t)
            )
            f1 = np.array([730.0, 270.0, 300.0, 530.0])[syllable]
            f2 = np.array([1090.0, 2290.0, 870.0, 1840.0])[syllable]
            sig = smooth_gate * (0.45 * glottal + 0.32 * np.sin(2.0 * np.pi * f1 * t) + 0.22 * np.sin(2.0 * np.pi * f2 * t))
            return np.column_stack([sig, sig]).astype(np.float32)

        if self.source == 'file' and self._file_pcm is not None and len(self._file_pcm) > 0:
            out = np.empty((n_frames, 2), dtype=np.float32)
            filled = 0
            total = len(self._file_pcm)
            while filled < n_frames:
                take = min(n_frames - filled, total - self._file_pos)
                out[filled:filled + take] = self._file_pcm[self._file_pos:self._file_pos + take]
                self._file_pos = (self._file_pos + take) % total
                filled += take
            return out

        if self.source == 'udp' and self._udp_rx is not None:
            return self._udp_rx.read(n_frames)

        # Default synthesized stereo demo chord progression (distinct L & R panning)
        step = (t / 0.5).astype(np.int64) % 4
        roots = np.array([261.63, 293.66, 329.63, 392.00])[step]
        fifths = roots * 1.4983
        thirds = roots * 1.2599
        env_phase = np.mod(t, 0.5) / 0.5
        env = 0.55 + 0.30 * np.sin(np.pi * env_phase)
        pan_l = 0.70 + 0.25 * np.sin(2.0 * np.pi * 0.25 * t)
        pan_r = 0.70 - 0.25 * np.sin(2.0 * np.pi * 0.25 * t)
        left = 0.45 * env * pan_l * (np.sin(2.0 * np.pi * roots * t) + 0.5 * np.sin(2.0 * np.pi * thirds * t))
        right = 0.45 * env * pan_r * (np.sin(2.0 * np.pi * fifths * t) + 0.5 * np.sin(2.0 * np.pi * roots * t))
        return np.column_stack([left, right]).astype(np.float32)

    def udp_packets(self) -> int:
        return self._udp_rx.packets_received if self._udp_rx is not None else 0

    def close(self):
        self._close_inputs()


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
        self.lib.iio_channel_attr_read.argtypes = [vp, cp, cp, ctypes.c_size_t]
        self.lib.iio_channel_attr_read.restype = ctypes.c_ssize_t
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
        self.lib.iio_buffer_cancel.argtypes = [vp]
        self.lib.iio_buffer_cancel.restype = None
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


def _chk_iio(rc: int, what: str):
    if rc < 0:
        raise RuntimeError(f'libiio {what} failed (rc={rc})')


def _read_attr_str(lib, ch, attr: bytes) -> str | None:
    buf = ctypes.create_string_buffer(64)
    n = lib.iio_channel_attr_read(ch, attr, buf, ctypes.sizeof(buf))
    if n <= 0:
        return None
    return buf.value.decode('utf-8', errors='ignore').strip()


def _enable_iq0(lib, dev, is_output: bool):
    for name in (b'voltage2', b'voltage3'):
        ch = lib.iio_device_find_channel(dev, name, is_output)
        if ch:
            lib.iio_channel_disable(ch)
    ch_i = lib.iio_device_find_channel(dev, b'voltage0', is_output)
    ch_q = lib.iio_device_find_channel(dev, b'voltage1', is_output)
    if not ch_i or not ch_q:
        raise RuntimeError('Failed to locate I/Q voltage0/voltage1 channels')
    lib.iio_channel_enable(ch_i)
    lib.iio_channel_enable(ch_q)


def _run_board_ssh(
    uri_or_ip: str,
    cmd: str,
    user: str = 'root',
    password: str | None = None,
    timeout_s: float = 6.0,
) -> subprocess.CompletedProcess | None:
    """Execute one bounded SSH shell command on a PlutoSky board via SSH_ASKPASS."""
    ip = uri_or_ip[3:] if uri_or_ip.startswith('ip:') else uri_or_ip
    if not ip or ':' in ip:
        return None
    helper = Path(__file__).resolve().parents[1] / 'fpga-platform' / 'scripts' / 'board-ssh.sh'
    env = dict(os.environ, BOARD_IP=ip, BOARD_USER=user, FPGA_SSH_TIMEOUT='4')
    if password is not None:
        env['BOARD_PASS'] = password
    return subprocess.run(
        ['bash', str(helper), cmd], env=env, capture_output=True, text=True, timeout=timeout_s,
    )



def fetch_board_dmesg(
    uri_or_ip: str,
    lines: int = 80,
    user: str = 'root',
    password: str | None = None,
) -> list[str]:
    """Fetch recent Linux kernel dmesg lines and PL slot CSR snapshot from PlutoSky."""
    n = max(10, min(300, int(lines)))
    cmd = (
        f'dmesg | tail -n {n}; '
        'mag=$(devmem 0x43C00000 2>/dev/null || echo N/A); '
        'if [ "$mag" != "N/A" ]; then '
        'ctrl=$(devmem 0x43C0000C 2>/dev/null || echo 0); '
        'clip=$(devmem 0x43C00024 2>/dev/null || echo 0); '
        'dc=$(devmem 0x43C00030 2>/dev/null || echo 0); '
        'echo "[PL] MAGIC=$mag CTRL=$ctrl RX_CLIP=$clip RX_DC_EST=$dc"; '
        'fi'
    )
    res = _run_board_ssh(uri_or_ip, cmd, user=user, password=password, timeout_s=6.0)
    if res is None:
        return ['[dmesg] Target is not an ip:<host> hardware URI (offline simulator active).']
    if res.returncode != 0:
        err = (res.stderr or res.stdout or '').strip()
        return [f'[dmesg] SSH error (rc={res.returncode}): {err}']
    out = [ln for ln in res.stdout.splitlines() if ln.strip()]
    return out or ['[dmesg] (empty output)']


def configure_pl_slot(
    uri_or_ip: str,
    mode: str = 'bypass',
    dc_shift: int = 6,
    user: str = 'root',
    password: str | None = None,
) -> bool:
    """Configure custom fpga-platform user_slot_0 over SSH (`0x43C00000`).

    Modes:
      - `bypass`: Reset CTRL=0x00000083 (bit-exact RX/TX bypass), OFDM_CTRL=0x01, OFDM_TX_CTRL=0x00.
      - `dc_blocker`: Enable dfe_rf RX 1st-order DC blocker (RX_BYPASS=0, TX_BYPASS=1, RX_DC_EN=1,
        RX_DC_SHIFT=clamp(dc_shift, 4..14); e.g. shift=6 -> CTRL=0x00000066). Raises RuntimeError
        if user_slot_0 (MAGIC 0x44464531) is not loaded on the target.
    """
    ip = uri_or_ip[3:] if uri_or_ip.startswith('ip:') else uri_or_ip
    if not ip or ':' in ip:
        return False
    mode_norm = str(mode).strip().lower()
    if mode_norm not in ('bypass', 'dc_blocker'):
        raise ValueError(f'Unsupported PL slot mode: {mode}')
    shift = max(4, min(14, int(dc_shift)))
    ctrl_dc = (shift << 4) | 0x06
    if mode_norm == 'dc_blocker':
        cmd = (
            'mag=$(devmem 0x43C00000 2>/dev/null || echo ERR); '
            'if [ "$mag" != "0x44464531" ]; then echo "NO_DFE_SLOT:$mag" >&2; exit 42; fi; '
            f'devmem 0x43C0000C 32 0x{ctrl_dc:08X}; '
            'devmem 0x43C00018 32 0x00000001'
        )
    else:
        cmd = (
            'mag=$(devmem 0x43C00000 2>/dev/null || echo 0); '
            'case "$mag" in 0x44464531) '
            'devmem 0x43C0000C 32 0x00000083; '
            'devmem 0x43C00050 32 0x00000001 2>/dev/null || true; '
            'devmem 0x43C00090 32 0x00000000 2>/dev/null || true;; '
            '*) exit 42;; esac'
        )
    res = _run_board_ssh(uri_or_ip, cmd, user=user, password=password, timeout_s=6.0)
    if res is None:
        return False
    if res.returncode != 0:
        err_msg = (res.stderr or res.stdout or '').strip()
        if res.returncode == 42:
            raise RuntimeError(
                f'--pl-dc-blocker requires dfe_rf bitstream loaded on {ip} ({err_msg})'
            )
        raise RuntimeError(f'SSH PL setup on {ip} failed (rc={res.returncode}): {err_msg}')
    return True


def ensure_pl_bypass(uri_or_ip: str, user: str = 'root', password: str | None = None) -> bool:
    """Force custom fpga-platform user_slot_0 into raw I/Q bypass over SSH (`0x43C00000`)."""
    return configure_pl_slot(uri_or_ip, mode='bypass', user=user, password=password)


class PlutoFmRxDevice:
    """Continuous 2.4 MSPS complex IQ RX stream from PlutoSky AD9361 over libiio."""

    def __init__(
        self,
        uri: str = DEFAULT_RX_URI,
        sample_rate: int = RF_SAMPLE_RATE,
        freq_hz: float = 100.0e6,
        lo_offset_hz: float = DEFAULT_LO_OFFSET_HZ,
        rx_gain_db: float = 55.0,
        gain_mode: str = 'manual',
        buf_samples: int = 48_000,
        timeout_ms: int = 4000,
    ):
        self.uri = str(uri).strip()
        if self.uri and ':' not in self.uri:
            self.uri = f'ip:{self.uri}'
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.lo_offset_hz = float(lo_offset_hz)
        self.rx_gain_db = float(rx_gain_db)
        self.gain_mode = str(gain_mode)
        self.buf_samples = int(buf_samples)
        self._lock = threading.Lock()
        self._cancelled = False

        lib = get_libiio().lib
        self.ctx = lib.iio_create_context_from_uri(self.uri.encode())
        if not self.ctx:
            raise RuntimeError(f'Failed to connect to PlutoSky RX IIO context at {self.uri}')
        self.rx_buf = None
        try:
            lib.iio_context_set_timeout(self.ctx, int(timeout_ms))
            phy = lib.iio_context_find_device(self.ctx, b'ad9361-phy')
            if not phy:
                raise RuntimeError('ad9361-phy device not found')
            self._rx0 = lib.iio_device_find_channel(phy, b'voltage0', False)
            self._rx_lo = lib.iio_device_find_channel(phy, b'altvoltage0', True)
            if not self._rx0 or not self._rx_lo:
                raise RuntimeError('ad9361-phy RX channels not found')

            lib.iio_channel_attr_write_bool(self._rx0, b'filter_fir_en', False)
            _chk_iio(lib.iio_channel_attr_write_longlong(self._rx0, b'sampling_frequency', self.sample_rate), 'rx fs')
            _chk_iio(lib.iio_channel_attr_write_longlong(self._rx0, b'rf_bandwidth', 1_800_000), 'rx rf_bw')
            self.set_frequency(self.freq_hz)
            self.set_rx_gain(self.rx_gain_db, self.gain_mode)

            rx_dev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-lpc')
            if not rx_dev:
                raise RuntimeError('cf-ad9361-lpc device not found')
            _enable_iq0(lib, rx_dev, is_output=False)
            lib.iio_device_set_kernel_buffers_count(rx_dev, 8)
            self.rx_buf = lib.iio_device_create_buffer(rx_dev, self.buf_samples, False)
            if not self.rx_buf:
                raise RuntimeError(f'Failed to create RX IIO buffer ({self.buf_samples} samples)')
        except Exception:
            self.close()
            raise

    def set_rx_lo(self, lo_hz: float):
        with self._lock:
            lo = max(70_000_000, min(6_000_000_000, int(round(lo_hz))))
            lib = get_libiio().lib
            _chk_iio(lib.iio_channel_attr_write_longlong(self._rx_lo, b'frequency', lo), 'rx lo frequency')

    def set_frequency(self, freq_hz: float):
        with self._lock:
            self.freq_hz = float(freq_hz)
            lo_hz = max(70_000_000, min(6_000_000_000, int(round(self.freq_hz - self.lo_offset_hz))))
            lib = get_libiio().lib
            _chk_iio(lib.iio_channel_attr_write_longlong(self._rx_lo, b'frequency', lo_hz), 'rx lo frequency')

    def read_at_lo(self, lo_hz: float) -> np.ndarray:
        """Retune LO cleanly and flush queued kernel DMA buffers before returning fresh IQ."""
        self.set_rx_lo(lo_hz)
        time.sleep(0.004)
        self.read_block()
        self.read_block()
        return self.read_block()

    def set_rx_gain(self, rx_gain_db: float, gain_mode: str = 'manual'):
        with self._lock:
            self.rx_gain_db = float(rx_gain_db)
            self.gain_mode = str(gain_mode)
            lib = get_libiio().lib
            _chk_iio(lib.iio_channel_attr_write(self._rx0, b'gain_control_mode', self.gain_mode.encode()), 'rx gain_mode')
            if self.gain_mode == 'manual':
                _chk_iio(lib.iio_channel_attr_write_double(self._rx0, b'hardwaregain', self.rx_gain_db), 'rx hardwaregain')

    def poll_hw_telemetry(self) -> dict:
        with self._lock:
            lib = get_libiio().lib
            rssi_s = _read_attr_str(lib, self._rx0, b'rssi')
            gain_s = _read_attr_str(lib, self._rx0, b'hardwaregain')
            rssi_db = float(rssi_s.split()[0]) if rssi_s else None
            hw_gain_db = float(gain_s.split()[0]) if gain_s else self.rx_gain_db
            if self.gain_mode != 'manual' and hw_gain_db is not None:
                self.rx_gain_db = hw_gain_db
            return {'rssi_db': rssi_db, 'hw_gain_db': hw_gain_db}

    def cancel(self):
        self._cancelled = True
        if getattr(self, 'rx_buf', None):
            try:
                get_libiio().lib.iio_buffer_cancel(self.rx_buf)
            except Exception:
                pass

    def read_block(self) -> np.ndarray:
        if self._cancelled:
            return np.zeros(0, dtype=np.complex64)
        lib = get_libiio().lib
        n_bytes = lib.iio_buffer_refill(self.rx_buf)
        if n_bytes < 0:
            if self._cancelled:
                return np.zeros(0, dtype=np.complex64)
            raise RuntimeError(f'iio_buffer_refill failed (rc={n_bytes})')
        ptr = lib.iio_buffer_start(self.rx_buf)
        n_samp = int(n_bytes) // 4
        if not ptr or n_samp <= 0:
            return np.zeros(0, dtype=np.complex64)
        arr_t = (ctypes.c_int16 * (n_samp * 2)).from_address(int(ptr))
        iq_i16 = np.ctypeslib.as_array(arr_t).reshape(n_samp, 2)
        return (iq_i16[:, 0].astype(np.float32) + 1j * iq_i16[:, 1].astype(np.float32)) * (1.0 / 2048.0)

    def close(self):
        self.cancel()
        lib = get_libiio().lib
        if getattr(self, 'rx_buf', None):
            lib.iio_buffer_destroy(self.rx_buf)
            self.rx_buf = None
        if getattr(self, 'ctx', None):
            lib.iio_context_destroy(self.ctx)
            self.ctx = None


class PlutoFmTxDevice:
    """Continuous 2.4 MSPS complex IQ TX stream to PlutoSky AD9361 over libiio."""

    def __init__(
        self,
        uri: str = DEFAULT_TX_URI,
        sample_rate: int = RF_SAMPLE_RATE,
        freq_hz: float = 100.0e6,
        lo_offset_hz: float = DEFAULT_LO_OFFSET_HZ,
        tx_atten_db: float = 20.0,
        buf_samples: int = 48_000,
        timeout_ms: int = 4000,
    ):
        self.uri = str(uri).strip()
        if self.uri and ':' not in self.uri:
            self.uri = f'ip:{self.uri}'
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.lo_offset_hz = float(lo_offset_hz)
        self.tx_atten_db = abs(float(tx_atten_db))
        self.buf_samples = int(buf_samples)
        self._lock = threading.Lock()
        self._cancelled = False

        lib = get_libiio().lib
        self.ctx = lib.iio_create_context_from_uri(self.uri.encode())
        if not self.ctx:
            raise RuntimeError(f'Failed to connect to PlutoSky TX IIO context at {self.uri}')
        self.tx_buf = None
        self._tx_view = None
        try:
            lib.iio_context_set_timeout(self.ctx, int(timeout_ms))
            phy = lib.iio_context_find_device(self.ctx, b'ad9361-phy')
            if not phy:
                raise RuntimeError('ad9361-phy device not found')
            self._tx0 = lib.iio_device_find_channel(phy, b'voltage0', True)
            self._tx_lo = lib.iio_device_find_channel(phy, b'altvoltage1', True)
            if not self._tx0 or not self._tx_lo:
                raise RuntimeError('ad9361-phy TX channels not found')

            lib.iio_channel_attr_write_bool(self._tx0, b'filter_fir_en', False)
            _chk_iio(lib.iio_channel_attr_write_longlong(self._tx0, b'sampling_frequency', self.sample_rate), 'tx fs')
            _chk_iio(lib.iio_channel_attr_write_longlong(self._tx0, b'rf_bandwidth', 1_800_000), 'tx rf_bw')
            self.set_frequency(self.freq_hz)
            self.set_tx_atten(self.tx_atten_db)

            tx_dev = lib.iio_context_find_device(self.ctx, b'cf-ad9361-dds-core-lpc')
            if not tx_dev:
                raise RuntimeError('cf-ad9361-dds-core-lpc device not found')
            _enable_iq0(lib, tx_dev, is_output=True)
            lib.iio_device_set_kernel_buffers_count(tx_dev, 4)
            self.tx_buf = lib.iio_device_create_buffer(tx_dev, self.buf_samples, False)
            if not self.tx_buf:
                raise RuntimeError(f'Failed to create TX IIO buffer ({self.buf_samples} samples)')
            ptr = lib.iio_buffer_start(self.tx_buf)
            arr_type = ctypes.c_int16 * (self.buf_samples * 2)
            self._tx_view = np.ctypeslib.as_array(arr_type.from_address(ptr)).reshape(self.buf_samples, 2)
        except Exception:
            self.close()
            raise

    def set_frequency(self, freq_hz: float):
        with self._lock:
            self.freq_hz = float(freq_hz)
            lo_hz = max(70_000_000, int(round(self.freq_hz - self.lo_offset_hz)))
            lib = get_libiio().lib
            _chk_iio(lib.iio_channel_attr_write_longlong(self._tx_lo, b'frequency', lo_hz), 'tx lo frequency')

    def set_tx_atten(self, tx_atten_db: float):
        with self._lock:
            self.tx_atten_db = min(89.75, max(0.0, abs(float(tx_atten_db))))
            lib = get_libiio().lib
            _chk_iio(lib.iio_channel_attr_write_double(self._tx0, b'hardwaregain', -self.tx_atten_db), 'tx hardwaregain')

    def cancel(self):
        if getattr(self, 'tx_buf', None):
            try:
                get_libiio().lib.iio_buffer_cancel(self.tx_buf)
            except Exception:
                pass

    def push_block(self, iq_c64: np.ndarray, dac_scale: float = 0.85):
        n = min(len(iq_c64), self.buf_samples)
        scale = float(dac_scale) * 2047.0
        i12 = np.clip(np.rint(iq_c64[:n].real * scale), -2047.0, 2047.0).astype(np.int16)
        q12 = np.clip(np.rint(iq_c64[:n].imag * scale), -2047.0, 2047.0).astype(np.int16)
        if n < self.buf_samples:
            self._tx_view.fill(0)
        self._tx_view[:n, 0] = i12 << 4
        self._tx_view[:n, 1] = q12 << 4
        rc = get_libiio().lib.iio_buffer_push(self.tx_buf)
        if rc < 0:
            raise RuntimeError(f'iio_buffer_push failed (rc={rc})')

    def close(self):
        lib = get_libiio().lib
        if getattr(self, 'tx_buf', None):
            try:
                if self._tx_view is not None:
                    self._tx_view.fill(0)
                    lib.iio_buffer_push(self.tx_buf)
                    time.sleep(0.02)
            except Exception:
                pass
            lib.iio_buffer_destroy(self.tx_buf)
            self.tx_buf = None
        if getattr(self, 'ctx', None):
            lib.iio_context_destroy(self.ctx)
            self.ctx = None
