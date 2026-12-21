#!/usr/bin/env python3
"""1 km Long-Range Live Video Link (H.264 / H.265 over Narrowband OFDM + 1x2 MRC).

Asymmetric hardware pairing across the two PlutoSky 7020 boards (zero FPGA rebuild):
  - TX board (`DEFAULT_TX_IP`): `ofdm_trx_siso` (0x00050002) running standalone
    hardware TX (`ofdm_tx_modulator` @ 0x90..0x98, DAC_DDS_SEL=2) with Polar
    CORDIC CFR (`CTRL=0x00000289`) protecting external RF power amplifiers.
  - RX board (`DEFAULT_RX_IP`): `ofdm_rx_mimo` (0x00050103) running dual-antenna
    1x2 MRC diversity (`0xA0=0x05`, `0x54` weak-signal pwr_floor=16, +-100 ppm SFO)
    feeding `pluto_ofdm_rx_daemon --tcp-listen 9901` (outbound TCP host link so
    strict host inbound nftables rules remain untouched).

MPEG-TS H.264 / H.265 frames are packetized into 6 x 188 = 1,128 B OLRV chunks
protected by GF(256) Cauchy MDS erasure FEC (default K=6 data + M=3 parity).
"""
import argparse
import collections
import ctypes
import hashlib
import json
import math
import os
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

import numpy as np
from PIL import Image

import iio_burst_link as link
import ofdm_phy_host as phy

OLRV_MAGIC = b'OLRV'
OLRV_DATA = 1
OLRV_FEC = 2
OLRV_HDR = struct.Struct('!4sBBHIIHH')  # 20 bytes
TS_PKT_BYTES = 188
TS_PKTS_PER_CHUNK = 6
OLRV_CHUNK_BYTES = TS_PKTS_PER_CHUNK * TS_PKT_BYTES  # 1,128 B
OLRV_PAYLOAD_BYTES = OLRV_HDR.size + OLRV_CHUNK_BYTES  # 1,148 B -> 1,152 B PSDU
MPEGTS_NULL_PKT = b'\x47\x1f\xff\x10' + (b'\xff' * 184)

VERSION_OFDM_TX_MIMO = 0x00060004
VERSION_OFDM_TRX_SISO = 0x00050002
VERSION_OFDM_RX_MIMO = 0x00050103

REG_RX_PWR_AVG = 0x3C
REG_TX_CLIP_CNT = 0x2C
REG_TX_PWR_AVG = 0x40
REG_TX_CLIP_THRESH = 0x10
REG_OFDM_MIMO_CTRL = 0xA0
REG_OFDM_RX1_PWR = 0xA4
REG_OFDM_MIMO_SNR = 0xA8
REG_OFDM_TX_CTRL = 0x90

_REPO_ROOT = Path(__file__).resolve().parents[4]
_SAMPLES_MP4 = Path(__file__).resolve().parents[3] / 'samples' / 'sample.mp4'
_QPSK_MP4 = Path(__file__).resolve().parents[1] / 'qpsk-live-video' / 'TX' / 'sample.mp4'
DEFAULT_VIDEO = str(_SAMPLES_MP4 if _SAMPLES_MP4.is_file() else _QPSK_MP4)
STANDALONE_DIR = Path(__file__).resolve().parents[1] / 'standalone-node'
LOAD_FPGA_SH = _REPO_ROOT / 'projects' / 'fpga-platform' / 'scripts' / 'load-bypass-fpga.sh'
BIT_TRX_SISO = _REPO_ROOT / 'output' / 'fpga-platform' / 'plutosky_7020-ofdm_trx_siso' / 'release' / 'system_top.bit.bin'
BIT_RX_MIMO = _REPO_ROOT / 'output' / 'fpga-platform' / 'plutosky_7020-ofdm_rx_mimo' / 'release' / 'system_top.bit.bin'
MUSL_CROSS_GCC = _REPO_ROOT / '.cache' / 'petalinux-home' / 'owbuild' / 'openwifi' / 'output' / 'common' / 'host' / 'bin' / 'arm-buildroot-linux-musleabihf-gcc'


def _s32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - 0x100000000 if (v & 0x80000000) else v


def _s16(v: int) -> int:
    v &= 0xFFFF
    return v - 0x10000 if (v & 0x8000) else v


def _s8(v: int) -> int:
    v &= 0xFF
    return v - 0x100 if (v & 0x80) else v


def _s20(v: int) -> int:
    v &= 0xFFFFF
    return v - 0x100000 if (v & 0x80000) else v


def compute_link_metrics(rate_mbps: int, sample_rate_hz: int, frame_bytes: int = OLRV_PAYLOAD_BYTES + 4, *, alamouti=False) -> dict:
    """Return effective PHY rate, CP duration, noise-floor gain, and air-time estimate."""
    scale = float(sample_rate_hz) / 20_000_000.0
    eff_mbps = float(rate_mbps) * scale
    cp_us = 0.8 / max(scale, 1e-6)
    cp_multipath_m = cp_us * 299.792458
    bw_gain_db = -10.0 * math.log10(max(scale, 1e-6))
    # The RX helper starts at T1. TX also emits the 160-sample STF and 32-sample GI2.
    samples_20m = 192 + phy.compute_frame_samples(frame_bytes, rate_mbps)
    if alamouti:
        symbols = phy.compute_n_data_syms(frame_bytes, rate_mbps)
        samples_20m = 336 + 160 + 160 * ((symbols + 1) // 2)
    air_ms = (samples_20m / float(sample_rate_hz)) * 1000.0
    return {
        'lsig_rate_mbps': int(rate_mbps),
        'sample_rate_hz': int(sample_rate_hz),
        'effective_phy_mbps': round(eff_mbps, 3),
        'cp_guard_us': round(cp_us, 2),
        'cp_multipath_m': round(cp_multipath_m, 1),
        'bw_sensitivity_gain_db': round(bw_gain_db, 2),
        'frame_air_ms': round(air_ms, 3),
    }


def auto_bitrate_kbps(rate_mbps: int, sample_rate: int, default: int) -> int:
    """Leave room for TS overhead and bursty I frames at the lowest PHY rate."""
    return 275 if rate_mbps * sample_rate <= 6 * 2_500_000 else default


def ideal_constellation_points(rate_mbps: int) -> tuple[str, np.ndarray]:
    """Return modulation label and unit-average-power IEEE 802.11a/g ideal constellation."""
    r = int(rate_mbps)
    if r in (6, 9):
        return 'BPSK', np.array([-1.0 + 0.0j, 1.0 + 0.0j], dtype=np.complex64)
    if r in (12, 18):
        s = 1.0 / math.sqrt(2.0)
        return 'QPSK', np.array(
            [complex(re * s, im * s) for re in (-1.0, 1.0) for im in (-1.0, 1.0)],
            dtype=np.complex64,
        )
    if r in (24, 36):
        s = 1.0 / math.sqrt(10.0)
        return '16-QAM', np.array(
            [complex(re * s, im * s) for re in (-3, -1, 1, 3) for im in (-3, -1, 1, 3)],
            dtype=np.complex64,
        )
    if r in (48, 54):
        s = 1.0 / math.sqrt(42.0)
        vals = (-7, -5, -3, -1, 1, 3, 5, 7)
        return '64-QAM', np.array(
            [complex(re * s, im * s) for re in vals for im in vals],
            dtype=np.complex64,
        )
    s = 1.0 / math.sqrt(170.0)
    vals = tuple(range(-15, 16, 2))
    return '256-QAM', np.array(
        [complex(re * s, im * s) for re in vals for im in vals],
        dtype=np.complex64,
    )


def _synthesize_burst_c64(
    payload_bytes: bytes,
    rate_mbps: int = 12,
    n_data_syms: int = 10,
) -> tuple[np.ndarray, np.ndarray, str]:
    """Build a pure-NumPy unit-RMS IEEE 802.11a OFDM burst (zero gcc dependency)."""
    mod_name, ref_pts = ideal_constellation_points(rate_mbps)
    seed = int.from_bytes(payload_bytes[:4], 'little') if len(payload_bytes) >= 4 else 20261205
    rng = np.random.default_rng(seed)

    total_syms = 1 + int(n_data_syms)
    freq = np.zeros((total_syms, 64), dtype=np.complex64)
    freq[0, phy.DATA_BINS] = rng.choice(np.array([-1.0 + 0j, 1.0 + 0j], dtype=np.complex64), size=48)
    data_idx = rng.integers(0, len(ref_pts), size=(n_data_syms, 48))
    data_grid = ref_pts[data_idx]
    freq[1:, phy.DATA_BINS] = data_grid

    pol = phy.POLARITY[np.arange(total_syms) % 127][:, None]
    freq[:, phy.PILOT_BINS] = phy.PILOT_BASE[None, :] * pol

    td = np.fft.ifft(freq, axis=1).astype(np.complex64)
    syms_cp = np.concatenate([td[:, 48:64], td], axis=1).reshape(-1)
    wf = np.concatenate([phy.PREAMBLE_320, syms_cp]).astype(np.complex64)
    rms_wf = math.sqrt(float(np.mean(np.abs(wf) ** 2)) + 1e-12)
    wf = (wf / rms_wf).astype(np.complex64)
    return wf, data_grid.reshape(-1), mod_name


def _hann_spectrum_db(sig: np.ndarray, nfft: int = 512) -> np.ndarray:
    if len(sig) < nfft:
        seg = np.zeros(nfft, dtype=np.complex64)
        seg[:len(sig)] = sig
    else:
        seg = sig[:nfft]
    win = np.hanning(nfft).astype(np.float32)
    spec = np.fft.fftshift(np.fft.fft(seg * win, n=nfft))
    mag = np.abs(spec) / max(float(np.sum(win)) * 0.5, 1e-9)
    return np.clip(20.0 * np.log10(np.maximum(mag, 1e-6)), -95.0, 0.0).astype(np.float32)


def synthesize_tx_ofdm_preview(
    payload_bytes: bytes = b'OLRV_TX_PREVIEW',
    rate_mbps: int = 12,
    polar_cfr: bool = True,
    clip_thresh: int = 0x00004800,
    n_data_syms: int = 8,
) -> dict:
    """Synthesize representative TX I/Q envelope, post-CFR constellation, and spectrum."""
    wf, ideal_data, mod_name = _synthesize_burst_c64(payload_bytes, rate_mbps=rate_mbps, n_data_syms=n_data_syms)
    rms_wf = math.sqrt(float(np.mean(np.abs(wf) ** 2)) + 1e-12)
    z_raw = (wf * (0.24 / rms_wf)).astype(np.complex64)
    mag_raw = np.abs(z_raw)
    papr_raw_db = round(20.0 * math.log10(float(np.max(mag_raw)) / max(math.sqrt(float(np.mean(mag_raw ** 2))), 1e-12)), 2)

    thresh = max(0.05, min(0.99, float(clip_thresh) / 32768.0))
    if polar_cfr:
        scale = np.where(mag_raw > thresh, thresh / np.maximum(mag_raw, 1e-9), 1.0)
        z_out = (z_raw * scale).astype(np.complex64)
    else:
        z_out = (np.clip(z_raw.real, -0.999, 0.999) + 1j * np.clip(z_raw.imag, -0.999, 0.999)).astype(np.complex64)

    mag_out = np.abs(z_out)
    papr_cfr_db = round(20.0 * math.log10(float(np.max(mag_out)) / max(math.sqrt(float(np.mean(mag_out ** 2))), 1e-12)), 2)

    pts = []
    for s in range(n_data_syms):
        sym = z_out[400 + 80 * s + 16:400 + 80 * s + 80]
        pts.append(np.fft.fft(sym, n=64)[phy.DATA_BINS])
    tx_pts = np.concatenate(pts).astype(np.complex64)
    tx_gain = math.sqrt(float(np.mean(np.abs(ideal_data) ** 2)) / max(float(np.mean(np.abs(tx_pts) ** 2)), 1e-12))
    tx_pts = (tx_pts * tx_gain).astype(np.complex64)
    tx_evm_ratio = math.sqrt(float(np.mean(np.abs(tx_pts - ideal_data) ** 2)))
    tx_evm_pct = round(100.0 * tx_evm_ratio, 2)

    return {
        'mod_name': mod_name,
        'rate_mbps': int(rate_mbps),
        'polar_cfr': bool(polar_cfr),
        'clip_thresh_fs': round(thresh, 4),
        'papr_raw_db': papr_raw_db,
        'papr_cfr_db': papr_cfr_db,
        'tx_evm_pct': tx_evm_pct,
        'tx_const_pts': tx_pts[:320],
        'tx_wave': z_out[:min(len(z_out), 2048)],
        'tx_spec_db': _hann_spectrum_db(z_out[160:], nfft=512),
    }


def analyze_2r2t_iq_snapshot(
    rx0: np.ndarray,
    rx1: np.ndarray,
    rate_mbps: int = 12,
    mimo_mode: str = 'mrc',
) -> dict:
    """Extract live baseband I/Q oscilloscope, 512-pt spectrum, LTF H[k], and C1..C4 constellations."""
    r0 = np.asarray(rx0, dtype=np.complex64)
    r1 = np.asarray(rx1, dtype=np.complex64)
    n = min(len(r0), len(r1))
    r0 = r0[:n]
    r1 = r1[:n]

    mod_name, ref_pts = ideal_constellation_points(rate_mbps)
    if n < 512:
        return {
            'burst_locked': False,
            'p1_idx': -1,
            'mod_name': mod_name,
            'rate_mbps': int(rate_mbps),
            'mimo_mode': str(mimo_mode),
            'evm_pct': None,
            'evm_db': None,
            'snr_db': None,
            'wave_rx0': r0,
            'wave_rx1': r1,
            'spec0_db': _hann_spectrum_db(r0, nfft=512),
            'spec1_db': _hann_spectrum_db(r1, nfft=512),
            'ch0_db': None,
            'ch1_db': None,
            'c1_rx0_pts': np.empty(0, dtype=np.complex64),
            'c1_rx1_pts': np.empty(0, dtype=np.complex64),
            'c2_fft_pts': None,
            'c3_siso_pts': None,
            'c4_mrc_pts': None,
            'rms0_dbfs': -120.0,
            'rms1_dbfs': -120.0,
            'peak_i0': 0.0,
            'peak_q0': 0.0,
            'peak_lsb_i0': 0,
            'peak_lsb_q0': 0,
            'dc_i0': 0.0,
            'dc_q0': 0.0,
            'clip_pct0': 0.0,
            'papr0_db': 0.0,
        }

    pwr0 = np.abs(r0) ** 2
    pwr1 = np.abs(r1) ** 2

    # Dual-channel Cauchy-Schwarz normalized LTS twin-peak detector (exact peak at T1[0])
    nfft_x = 1 << (n + 63).bit_length()
    lts_conj = np.conj(np.fft.fft(phy.LTS_64, n=nfft_x))
    ip0_sq = (np.abs(np.fft.ifft(np.fft.fft(r0, n=nfft_x) * lts_conj)[:n - 64]) ** 2).astype(np.float64)
    ip1_sq = (np.abs(np.fft.ifft(np.fft.fft(r1, n=nfft_x) * lts_conj)[:n - 64]) ** 2).astype(np.float64)
    lts_e = float(np.sum(np.abs(phy.LTS_64) ** 2))
    cs0 = np.concatenate(([0.0], np.cumsum(pwr0, dtype=np.float64)))
    cs1 = np.concatenate(([0.0], np.cumsum(pwr1, dtype=np.float64)))
    seg_e0 = cs0[64:n] - cs0[:n - 64]
    seg_e1 = cs1[64:n] - cs1[:n - 64]
    floor0 = max(float(np.max(seg_e0)) * 1e-4, 1e-12)
    floor1 = max(float(np.max(seg_e1)) * 1e-4, 1e-12)
    nc0 = ip0_sq / (np.maximum(seg_e0, floor0) * lts_e)
    nc1 = ip1_sq / (np.maximum(seg_e1, floor1) * lts_e)

    search_end = min(len(nc0) - 64, n - 448)
    burst_locked = False
    p1 = -1
    if search_end > 64:
        twin_norm = np.maximum(
            nc0[:search_end] * nc0[64:64 + search_end],
            nc1[:search_end] * nc1[64:64 + search_end],
        )
        p1_cand = int(np.argmax(twin_norm))
        sig_p = max(
            float(seg_e0[p1_cand] + seg_e0[p1_cand + 64]) / 128.0,
            float(seg_e1[p1_cand] + seg_e1[p1_cand + 64]) / 128.0,
        )
        if float(twin_norm[p1_cand]) >= 0.25 and sig_p > 1e-8:
            burst_locked = True
            p1 = p1_cand

    w_start = max(0, p1 - 192) if burst_locked else 0
    w_len = min(2048, n - w_start)
    wave_rx0 = r0[w_start:w_start + w_len].copy()
    wave_rx1 = r1[w_start:w_start + w_len].copy()

    # ADC dynamic-range metrics measured on active burst window [-1.0, +1.0] full-scale I/Q
    wp0 = np.abs(wave_rx0) ** 2
    wp1 = np.abs(wave_rx1) ** 2
    mean_p0 = float(np.mean(wp0))
    mean_p1 = float(np.mean(wp1))
    rms0 = math.sqrt(max(mean_p0, 0.0))
    rms1 = math.sqrt(max(mean_p1, 0.0))
    rms0_dbfs = round(20.0 * math.log10(max(rms0, 1e-6)), 1)
    rms1_dbfs = round(20.0 * math.log10(max(rms1, 1e-6)), 1)
    peak_i0 = float(np.max(np.abs(wave_rx0.real)))
    peak_q0 = float(np.max(np.abs(wave_rx0.imag)))
    dc_i0 = float(np.mean(wave_rx0.real))
    dc_q0 = float(np.mean(wave_rx0.imag))
    clip_pct0 = round(100.0 * float(np.mean((np.abs(wave_rx0.real) >= 0.992) | (np.abs(wave_rx0.imag) >= 0.992))), 3)
    papr0_db = round(10.0 * math.log10(max(float(np.max(wp0)), 1e-12) / max(mean_p0, 1e-12)), 2)

    spec_start = (p1 + 208) if (burst_locked and p1 + 208 + 512 <= n) else w_start
    spec0_db = _hann_spectrum_db(r0[spec_start:spec_start + 512], nfft=512)
    spec1_db = _hann_spectrum_db(r1[spec_start:spec_start + 512], nfft=512)

    c1_seg0 = wave_rx0[:320]
    c1_seg1 = wave_rx1[:320]
    c1_rms0 = max(math.sqrt(float(np.mean(np.abs(c1_seg0) ** 2))), 1e-6)
    c1_rms1 = max(math.sqrt(float(np.mean(np.abs(c1_seg1) ** 2))), 1e-6)
    c1_rx0_pts = (c1_seg0 / c1_rms0).astype(np.complex64)
    c1_rx1_pts = (c1_seg1 / c1_rms1).astype(np.complex64)

    ch0_db = ch1_db = None
    c2_fft_pts = c3_siso_pts = c4_mrc_pts = None
    evm_pct = evm_db = snr_db = None

    if burst_locked and (n - p1) >= 448:
        avail = min(1088, n - p1)
        corr = (
            np.vdot(r0[p1:p1 + 64], r0[p1 + 64:p1 + 128]) +
            np.vdot(r1[p1:p1 + 64], r1[p1 + 64:p1 + 128])
        )
        rad_per_smp = float(np.angle(corr) / 64.0)
        rot = np.exp(-1j * rad_per_smp * np.arange(avail, dtype=np.float64)).astype(np.complex64)
        seg0 = r0[p1:p1 + avail] * rot
        seg1 = r1[p1:p1 + avail] * rot

        h0 = 0.5 * (np.fft.fft(seg0[0:64])[phy.SUB_BINS] + np.fft.fft(seg0[64:128])[phy.SUB_BINS]) * phy.LTS_REF_ARR
        h1 = 0.5 * (np.fft.fft(seg1[0:64])[phy.SUB_BINS] + np.fft.fft(seg1[64:128])[phy.SUB_BINS]) * phy.LTS_REF_ARR
        ref_h = max(float(np.mean(np.abs(h0))), float(np.mean(np.abs(h1))), 1e-12)
        ch0_db = np.clip(20.0 * np.log10(np.maximum(np.abs(h0), 1e-12) / ref_h), -25.0, 15.0).astype(np.float32)
        ch1_db = np.clip(20.0 * np.log10(np.maximum(np.abs(h1), 1e-12) / ref_h), -25.0, 15.0).astype(np.float32)

        h0_data = h0[phy.DATA_IN_SUB_IDX]
        h0_safe = np.where(np.abs(h0_data) > 1e-7, h0_data, 1e-7 + 0j)
        denom_mrc = np.maximum(np.abs(h0) ** 2 + np.abs(h1) ** 2, 1e-12)
        denom_siso = np.maximum(np.abs(h0) ** 2, 1e-12)

        n_syms = min(7, (avail - 208) // 80)
        c2_list, c3_list, c4_list = [], [], []
        for s in range(n_syms):
            off = 208 + 80 * s + 16
            y0 = np.fft.fft(seg0[off:off + 64])[phy.SUB_BINS]
            y1 = np.fft.fft(seg1[off:off + 64])[phy.SUB_BINS]
            c2_list.append(y0[phy.DATA_IN_SUB_IDX])
            c3_list.append(y0[phy.DATA_IN_SUB_IDX] / h0_safe)

            if str(mimo_mode).lower() == 'mrc':
                x_all = (np.conj(h0) * y0 + np.conj(h1) * y1) / denom_mrc
            else:
                x_all = (np.conj(h0) * y0) / denom_siso

            pol = phy.POLARITY[(s + 1) % 127]
            p_rx = x_all[phy.PILOT_IN_SUB_IDX] * (phy.PILOT_BASE * pol)
            cpe = float(np.angle(np.sum(p_rx)))
            p_res = np.unwrap(np.angle(p_rx * np.exp(-1j * cpe)))
            slope = float(np.dot(np.array([-21.0, -7.0, 7.0, 21.0], dtype=np.float64), p_res) / 980.0)
            x_data = x_all[phy.DATA_IN_SUB_IDX] * np.exp(-1j * (cpe + slope * phy.DATA_SC_ARR))
            c4_list.append(x_data)

        if c4_list:
            c2_raw = np.concatenate(c2_list)
            c2_rms = max(math.sqrt(float(np.mean(np.abs(c2_raw) ** 2))), 1e-9)
            c2_fft_pts = (c2_raw / c2_rms).astype(np.complex64)[:320]
            c3_raw = np.concatenate(c3_list).astype(np.complex64)[:320]
            c3_siso_pts = (np.clip(c3_raw.real, -2.5, 2.5) + 1j * np.clip(c3_raw.imag, -2.5, 2.5)).astype(np.complex64)
            c4_mrc_pts = np.concatenate(c4_list).astype(np.complex64)[:320]

            dists = np.abs(c4_mrc_pts[:, None] - ref_pts[None, :])
            err = np.min(dists, axis=1)
            evm_ratio = math.sqrt(float(np.mean(err ** 2)))
            evm_pct = round(100.0 * evm_ratio, 2)
            evm_db = round(20.0 * math.log10(max(evm_ratio, 1e-4)), 2)
            snr_db = round(max(-10.0, min(45.0, -evm_db)), 2)

    return {
        'burst_locked': burst_locked,
        'p1_idx': p1,
        'mod_name': mod_name,
        'rate_mbps': int(rate_mbps),
        'mimo_mode': str(mimo_mode),
        'evm_pct': evm_pct,
        'evm_db': evm_db,
        'snr_db': snr_db,
        'wave_rx0': wave_rx0,
        'wave_rx1': wave_rx1,
        'spec0_db': spec0_db,
        'spec1_db': spec1_db,
        'ch0_db': ch0_db,
        'ch1_db': ch1_db,
        'c1_rx0_pts': c1_rx0_pts,
        'c1_rx1_pts': c1_rx1_pts,
        'c2_fft_pts': c2_fft_pts,
        'c3_siso_pts': c3_siso_pts,
        'c4_mrc_pts': c4_mrc_pts,
        'rms0_dbfs': rms0_dbfs,
        'rms1_dbfs': rms1_dbfs,
        'peak_i0': round(peak_i0, 3),
        'peak_q0': round(peak_q0, 3),
        'peak_lsb_i0': int(min(2048, round(peak_i0 * 2048.0))),
        'peak_lsb_q0': int(min(2048, round(peak_q0 * 2048.0))),
        'dc_i0': round(dc_i0, 4),
        'dc_q0': round(dc_q0, 4),
        'clip_pct0': clip_pct0,
        'papr0_db': papr0_db,
    }


def strip_trailing_null_ts_packets(ts_block: bytes) -> bytes:
    """Trim trailing MPEG-TS PID 0x1FFF null padding packets on 188-byte boundaries."""
    end = len(ts_block) - (len(ts_block) % TS_PKT_BYTES)
    while end >= TS_PKT_BYTES:
        pkt = ts_block[end - TS_PKT_BYTES:end]
        if pkt[0] == 0x47 and ((pkt[1] & 0x1F) == 0x1F and pkt[2] == 0xFF):
            end -= TS_PKT_BYTES
        else:
            break
    return ts_block[:end]


def packetize_ts_block(
    ts_bytes: bytes,
    session_id: int,
    block_seq: int,
    k_chunks: int = 6,
    m_parity: int = 3,
) -> list[bytes]:
    """Pack up to `k_chunks * 1128` MPEG-TS bytes into K data + M GF(256) parity packets."""
    if not (1 <= k_chunks <= 64):
        raise ValueError(f'k_chunks out of range: {k_chunks}')
    if not (0 <= m_parity <= 64) or (k_chunks + m_parity > 255):
        raise ValueError(f'invalid m_parity={m_parity} for k_chunks={k_chunks}')

    block_cap = k_chunks * OLRV_CHUNK_BYTES
    if len(ts_bytes) == 0 or len(ts_bytes) > block_cap:
        raise ValueError(f'ts_bytes length {len(ts_bytes)} must be in 1..{block_cap}')

    buf = bytearray(ts_bytes)
    rem_ts = len(buf) % TS_PKT_BYTES
    if rem_ts != 0:
        buf.extend(b'\xff' * (TS_PKT_BYTES - rem_ts))
    while len(buf) < block_cap:
        need = min(TS_PKT_BYTES, block_cap - len(buf))
        buf.extend(MPEGTS_NULL_PKT[:need])

    block_bytes = bytes(buf)
    block_crc = zlib.crc32(block_bytes) & 0xFFFFFFFF
    data_arr = np.frombuffer(block_bytes, dtype=np.uint8).reshape(k_chunks, OLRV_CHUNK_BYTES).copy()

    pkts = []
    for idx in range(k_chunks):
        hdr = OLRV_HDR.pack(
            OLRV_MAGIC, OLRV_DATA, m_parity & 0xFF, session_id & 0xFFFF, block_seq, block_crc, idx, k_chunks
        )
        pkts.append(hdr + data_arr[idx].tobytes())

    if m_parity > 0:
        parity_arr = phy.gf256_encode(data_arr, m_parity)
        for r in range(m_parity):
            hdr = OLRV_HDR.pack(
                OLRV_MAGIC, OLRV_FEC, m_parity & 0xFF, session_id & 0xFFFF, block_seq, block_crc, k_chunks + r, k_chunks
            )
            pkts.append(hdr + parity_arr[r].tobytes())
    return pkts


class OlrvBlockAssembler:
    """Reassembles OLRV MPEG-TS FEC blocks with GF(256) Cauchy MDS erasure recovery."""

    def __init__(self, max_pending: int = 8, reorder_s: float = 0.15, *, expect_start=False):
        self.expect_start = expect_start
        self.max_pending = max(1, int(max_pending))
        self.reorder_s = max(0.0, float(reorder_s))
        self._ready = collections.deque()
        self._retired = collections.deque(maxlen=8)
        self.blocks_missing = 0
        self.partial_tail = 0
        self._lock = threading.Lock()
        self.pending = {}
        self.session = None
        self.last_completed_seq = -1
        self.blocks_ok = 0
        self.blocks_fec_recovered = 0
        self.fec_chunks_recovered = 0
        self.blocks_crc_err = 0
        self.blocks_dropped = 0
        self.data_pkts_rx = 0
        self.fec_pkts_rx = 0
        self.last_hdr = None
        self.last_grid = {
            'block_seq': -1,
            'k_chunks': 6,
            'm_parity': 3,
            'received_indices': [],
            'recovered_indices': [],
            'status': 'IDLE',
        }
        self.recent_blocks = collections.deque(maxlen=24)
        self._last_block_mono = None

    def _record_block(self, seq: int, data_rx: int, k_cnt: int, m_par: int, fec_rec: int, ts_bytes: int, status: str):
        now = time.monotonic()
        inter_ms = ((now - self._last_block_mono) * 1000.0) if self._last_block_mono is not None else 0.0
        self._last_block_mono = now
        self.recent_blocks.appendleft({
            'seq': int(seq),
            'data_rx': int(data_rx),
            'k': int(k_cnt),
            'm': int(m_par),
            'fec_rec': int(fec_rec),
            'ts_bytes': int(ts_bytes),
            'inter_ms': round(inter_ms, 1),
            'status': status,
            'time_str': time.strftime('%H:%M:%S'),
        })

    def get_stage_snapshot(self) -> dict:
        with self._lock:
            return {
                'blocks_ok': self.blocks_ok,
                'blocks_fec_recovered': self.blocks_fec_recovered,
                'fec_chunks_recovered': self.fec_chunks_recovered,
                'blocks_crc_err': self.blocks_crc_err,
                'blocks_dropped': self.blocks_dropped,
                'blocks_missing': self.blocks_missing,
                'partial_tail': self.partial_tail,
                'pending_blocks': len(self.pending),
                'data_pkts_rx': self.data_pkts_rx,
                'fec_pkts_rx': self.fec_pkts_rx,
                'last_hdr': dict(self.last_hdr) if self.last_hdr is not None else None,
                'last_grid': {
                    'block_seq': self.last_grid['block_seq'],
                    'k_chunks': self.last_grid['k_chunks'],
                    'm_parity': self.last_grid['m_parity'],
                    'received_indices': list(self.last_grid['received_indices']),
                    'recovered_indices': list(self.last_grid['recovered_indices']),
                    'status': self.last_grid['status'],
                },
                'recent_blocks': [dict(b) for b in self.recent_blocks],
            }

    def _release(self, now, final=False, expected=None):
        """Release ordered blocks. Only a later block proves a gap on RX alone."""
        while self.pending:
            first = min(self.pending)
            entry = self.pending[first]
            want = self.last_completed_seq + 1
            if first == want and 'result' in entry:
                if entry['result'] is not None:
                    self._ready.append((first, entry['result']))
                del self.pending[first]
                self.last_completed_seq = first
                continue

            # Allow late chunks until the first newer block has waited long enough.
            newer = [v['at'] for seq, v in self.pending.items() if seq > want]
            if not final and len(self.pending) <= self.max_pending and (
                    not newer or now - min(newer) < self.reorder_s):
                break
            if first > want:
                # Count a long blackout arithmetically, never allocate per missing ID.
                gap = first - want
                self.blocks_missing += gap
                self.blocks_dropped += gap
                self.last_completed_seq = first - 1
                self._record_block(want, 0, entry['k'], entry['m'], 0, 0, 'MISSING')
                continue
            del self.pending[first]
            self.last_completed_seq = first
            if not newer and (expected is None or first >= expected):
                self.partial_tail += 1
                continue
            self.blocks_dropped += 1
            count = sum(i < entry['k'] for i in entry['pkts'])
            self._record_block(first, count, entry['k'], entry['m'], 0, 0, 'DROPPED')
        if final and expected is not None:
            missing = max(0, expected - self.last_completed_seq - 1)
            self.blocks_missing += missing
            self.blocks_dropped += missing
            self.last_completed_seq += missing

    def drain(self, *, final=False, expected=None):
        """Return any additional blocks unlocked by a late arrival or timeout."""
        with self._lock:
            self._release(time.monotonic(), final, expected)
            results = list(self._ready)
            self._ready.clear()
            return results

    def feed(self, payload: bytes):
        """Accept a 1148 B payload or 1152 B PSDU; return (block_seq, ts_bytes) or None."""
        if len(payload) < OLRV_PAYLOAD_BYTES:
            return None
        magic, ptype, m_parity, sess, bseq, bcrc, cidx, k_cnt = OLRV_HDR.unpack_from(payload, 0)
        if magic != OLRV_MAGIC or not 1 <= k_cnt <= 64 or m_parity > 64:
            return None
        if not ((ptype == OLRV_DATA and cidx < k_cnt) or
                (ptype == OLRV_FEC and k_cnt <= cidx < k_cnt + m_parity)):
            return None

        with self._lock:
            now = time.monotonic()
            if sess != self.session:
                if sess in self._retired:
                    return None
                if self.session is not None:
                    self._release(now, final=True)
                    self._retired.append(self.session)
                self.session = sess
                # RX may have joined a running sender. Do not charge earlier IDs.
                self.last_completed_seq = -1 if self.expect_start else bseq - 1
            self._release(now)

            self.last_hdr = {
                'session': int(sess),
                'block_seq': int(bseq),
                'ptype': 'DATA' if ptype == OLRV_DATA else 'FEC',
                'chunk_idx': int(cidx),
                'k_chunks': int(k_cnt),
                'm_parity': int(m_parity),
                'crc_hex': f'0x{bcrc:08X}',
                'psdu_bytes': len(payload),
            }

            entry = self.pending.get(bseq)
            if bseq <= self.last_completed_seq or (entry and (
                    'result' in entry or entry['crc'] != bcrc or entry['k'] != k_cnt
                    or entry['m'] != m_parity or cidx in entry['pkts'])):
                return self._ready.popleft() if self._ready else None
            if entry is None:
                entry = {'crc': bcrc, 'k': k_cnt, 'm': m_parity, 'pkts': {}, 'at': now}
                self.pending[bseq] = entry

            body = payload[OLRV_HDR.size:OLRV_HDR.size + OLRV_CHUNK_BYTES]
            entry['pkts'][cidx] = body
            if ptype == OLRV_DATA:
                self.data_pkts_rx += 1
            else:
                self.fec_pkts_rx += 1

            self.last_grid = {
                'block_seq': int(bseq),
                'k_chunks': int(k_cnt),
                'm_parity': int(entry['m']),
                'received_indices': sorted(entry['pkts'].keys()),
                'recovered_indices': [],
                'status': 'PENDING',
            }

            if len(entry['pkts']) >= k_cnt:
                rec_indices = [i for i in range(k_cnt) if i not in entry['pkts']]
                if not rec_indices:
                    raw = b''.join(entry['pkts'][i] for i in range(k_cnt))
                    missing_sys = 0
                else:
                    ids = sorted(entry['pkts'].keys())[:k_cnt]
                    missing_sys = len(rec_indices)
                    rx_mat = np.stack([np.frombuffer(entry['pkts'][i], dtype=np.uint8) for i in ids], axis=0)
                    try:
                        rec_mat = phy.gf256_decode(rx_mat, ids, k_cnt, entry['m'])
                        raw = rec_mat.tobytes()
                    except Exception:
                        return None

                saved_indices = sorted(entry['pkts'].keys())
                data_rx_cnt = sum(1 for i in range(k_cnt) if i in entry['pkts'])
                if (zlib.crc32(raw) & 0xFFFFFFFF) == entry['crc']:
                    self.blocks_ok += 1
                    if missing_sys > 0:
                        self.blocks_fec_recovered += 1
                        self.fec_chunks_recovered += missing_sys
                        blk_status = 'FEC_REC'
                    else:
                        blk_status = 'DIRECT'
                    trimmed = strip_trailing_null_ts_packets(raw)
                    self.last_grid = {
                        'block_seq': int(bseq),
                        'k_chunks': int(k_cnt),
                        'm_parity': int(entry['m']),
                        'received_indices': saved_indices,
                        'recovered_indices': rec_indices,
                        'status': blk_status,
                    }
                    self._record_block(
                        bseq, data_rx_cnt, k_cnt, entry['m'], missing_sys, len(trimmed), blk_status
                    )
                    entry['result'] = trimmed
                else:
                    entry['result'] = None
                    self.blocks_crc_err += 1
                    self.last_grid['status'] = 'CRC_ERR'
                    self._record_block(bseq, data_rx_cnt, k_cnt, entry['m'], 0, 0, 'CRC_ERR')
            self._release(now)
            return self._ready.popleft() if self._ready else None


class MpegTsVideoEncoder:
    """Real-time low-latency H.264 / H.265 MPEG-TS encoder driven via ffmpeg."""

    def __init__(
        self,
        video_path: str = DEFAULT_VIDEO,
        codec: str = 'h264',
        width: int = 1280,
        height: int = 720,
        fps: float = 15.0,
        bitrate_kbps: int = 500,
        realtime: bool = True,
    ):
        self.video_path = str(video_path)
        self.codec = codec.lower()
        if self.codec not in ('h264', 'hevc', 'h265'):
            raise ValueError(f'Unsupported codec: {codec}')
        if self.codec == 'h265':
            self.codec = 'hevc'
        self.width = int(width)
        self.height = int(height)
        self.fps = float(fps)
        self.bitrate_kbps = int(bitrate_kbps)
        self.realtime = bool(realtime)
        self._proc = None

    def start(self):
        if not shutil.which('ffmpeg'):
            raise RuntimeError('ffmpeg binary not found in PATH')
        gop = max(8, int(round(self.fps)))
        maxrate = max(self.bitrate_kbps + 80, int(round(self.bitrate_kbps * 1.2)))
        bufsize = max(150, int(round(self.bitrate_kbps * 0.6)))
        cmd = ['ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error']
        if self.realtime:
            cmd.append('-re')
        if os.path.isfile(self.video_path):
            cmd.extend(['-stream_loop', '-1', '-i', self.video_path])
        else:
            cmd.extend(['-f', 'lavfi', '-i', f'testsrc=size={self.width}x{self.height}:rate={self.fps:.3f}'])
        cmd.extend([
            '-vf', f'scale={self.width}:{self.height}',
            '-r', f'{self.fps:.3f}',
            '-pix_fmt', 'yuv420p',
            '-b:v', f'{self.bitrate_kbps}k',
            '-maxrate', f'{maxrate}k',
            '-bufsize', f'{bufsize}k',
            '-g', str(gop),
            '-bf', '0',
        ])
        if self.codec == 'h264':
            cmd.extend([
                '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
                '-x264-params', f'aud=1:repeat-headers=1:keyint={gop}:min-keyint={gop}:scenecut=0',
            ])
        else:
            cmd.extend([
                '-c:v', 'libx265', '-preset', 'ultrafast', '-tune', 'zerolatency',
                '-x265-params', f'aud=1:repeat-headers=1:keyint={gop}:min-keyint={gop}:scenecut=0:log-level=none',
            ])
        cmd.extend(['-mpegts_flags', 'resend_headers', '-flush_packets', '1', '-f', 'mpegts', 'pipe:1'])
        self._proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
        )

    def read_chunk(self, max_bytes: int = OLRV_CHUNK_BYTES * 6) -> bytes:
        proc = self._proc
        if proc is None or proc.stdout is None:
            return b''
        data = proc.stdout.read(max_bytes)
        return data or b''

    def close(self):
        proc = self._proc
        self._proc = None
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=1.0)
                except Exception:
                    pass
            for stream in (proc.stdout, proc.stderr):
                try:
                    if stream is not None:
                        stream.close()
                except Exception:
                    pass


class MpegTsVideoDecoder:
    """Low-latency MPEG-TS -> RGB24 frame decoder using ffmpeg."""

    def __init__(self, width: int = 1280, height: int = 720, on_frame_cb=None):
        self.width = int(width)
        self.height = int(height)
        self.on_frame_cb = on_frame_cb
        self._frame_bytes = self.width * self.height * 3
        self._proc = None
        self._thread = None
        self._stop = threading.Event()
        self._stdin_lock = threading.Lock()
        self._frame_lock = threading.Lock()
        self.frames_decoded = 0
        self.frame_times = collections.deque(maxlen=120)
        self.last_rgb = None
        self.last_ts = 0.0
        self.max_frame_gap_s = 0.0

    def start(self):
        if not shutil.which('ffmpeg'):
            raise RuntimeError('ffmpeg binary not found in PATH')
        self._stop.clear()
        cmd = [
            'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error',
            '-fflags', 'nobuffer+discardcorrupt',
            '-flags', 'low_delay',
            '-probesize', '8192',
            '-analyzeduration', '0',
            '-threads', '1',
            '-f', 'mpegts', '-i', 'pipe:0',
            '-fps_mode', 'passthrough',
            '-vf', f'scale={self.width}:{self.height}',
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1',
        ]
        self._proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
        self._thread = threading.Thread(target=self._read_loop, name='ts-dec-rx', daemon=True)
        self._thread.start()

    def _read_loop(self):
        proc = self._proc
        need = self._frame_bytes
        while not self._stop.is_set() and proc is not None and proc.stdout is not None:
            buf = bytearray()
            try:
                while len(buf) < need and not self._stop.is_set():
                    chunk = proc.stdout.read(min(262144, need - len(buf)))
                    if not chunk:
                        return
                    buf.extend(chunk)
            except Exception:
                return
            if len(buf) != need:
                return
            rgb = bytes(buf)
            now = time.monotonic()
            with self._frame_lock:
                self.frames_decoded += 1
                self.frame_times.append(now)
                self.last_rgb = rgb
                if self.last_ts:
                    self.max_frame_gap_s = max(self.max_frame_gap_s, now - self.last_ts)
                self.last_ts = now
                idx = self.frames_decoded
            if self.on_frame_cb is not None:
                try:
                    self.on_frame_cb(idx, rgb)
                except Exception:
                    pass

    def feed_ts(self, ts_bytes: bytes):
        if not ts_bytes or self._stop.is_set():
            return
        proc = self._proc
        if proc is None or proc.stdin is None:
            return
        with self._stdin_lock:
            try:
                proc.stdin.write(ts_bytes)
                proc.stdin.flush()
            except Exception:
                pass

    def fps_estimate(self) -> float:
        with self._frame_lock:
            times = list(self.frame_times)
        if len(times) < 2:
            return 0.0
        dt = times[-1] - times[0]
        return (len(times) - 1) / dt if dt > 0.05 else 0.0

    def save_last_png(self, out_path: str | Path) -> bool:
        with self._frame_lock:
            rgb = self.last_rgb
        if rgb is None:
            return False
        im = Image.frombytes('RGB', (self.width, self.height), rgb)
        out = Path(out_path)
        out.parent.mkdir(parents=True, exist_ok=True)
        im.save(str(out), format='PNG')
        return True

    def close(self):
        self._stop.set()
        proc = self._proc
        self._proc = None
        if proc is not None:
            with self._stdin_lock:
                try:
                    if proc.stdin is not None:
                        proc.stdin.close()
                except Exception:
                    pass
            try:
                proc.wait(timeout=1.0)
            except Exception:
                try:
                    proc.terminate()
                    proc.wait(timeout=1.0)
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
        if self._thread is not None:
            self._thread.join(timeout=1.0)
            self._thread = None


def _ensure_arm_binaries() -> tuple[Path, Path]:
    """Ensure static Cortex-A9 daemon binaries exist in /tmp."""
    rx_arm = Path('/tmp/pluto_ofdm_rx_daemon_arm')
    tx_arm = Path('/tmp/pluto_ofdm_tx_daemon_arm')
    rx_src = STANDALONE_DIR / 'pluto_ofdm_rx_daemon.c'
    tx_src = STANDALONE_DIR / 'pluto_ofdm_tx_daemon.c'
    hdr = STANDALONE_DIR / 'ofdm_standalone_common.h'

    def _stale(bin_p: Path, src_p: Path) -> bool:
        if not bin_p.is_file():
            return True
        bt = bin_p.stat().st_mtime
        return bt < src_p.stat().st_mtime or bt < hdr.stat().st_mtime

    if _stale(rx_arm, rx_src) or _stale(tx_arm, tx_src):
        if not MUSL_CROSS_GCC.is_file():
            raise RuntimeError(f'Missing cross-compiler {MUSL_CROSS_GCC}')
        subprocess.run(
            [
                str(MUSL_CROSS_GCC), '-static', '-std=c99', '-O2', '-Wall', '-Wextra', '-Werror',
                '-o', str(rx_arm), str(rx_src), '-lm',
            ],
            check=True,
        )
        subprocess.run(
            [
                str(MUSL_CROSS_GCC), '-static', '-std=c99', '-O2', '-Wall', '-Wextra', '-Werror',
                '-o', str(tx_arm), str(tx_src),
            ],
            check=True,
        )
    return tx_arm, rx_arm


def _deploy_daemon_binary(csr: link.BoardCSR, local_path: Path, remote_path: str, proc_name: str):
    """Stop any running daemon instance, skip copy if MD5 matches, else upload atomically via .tmp + mv."""
    q_remote = shlex.quote(remote_path)
    q_proc = shlex.quote(proc_name)
    csr._run_ssh(
        f'killall -INT {q_proc} 2>/dev/null || true; '
        f'sleep 0.1; '
        f'killall -9 {q_proc} 2>/dev/null || true'
    )

    expected_md5 = hashlib.md5(local_path.read_bytes()).hexdigest().lower()
    remote_out = csr._run_ssh(f'[ -x {q_remote} ] && md5sum {q_remote} 2>/dev/null || true').strip()
    if remote_out and remote_out.split()[0].lower() == expected_md5:
        return

    tmp_remote = f'{remote_path}.tmp.{os.getpid()}'
    q_tmp = shlex.quote(tmp_remote)
    argv = [
        'scp', '-O',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', f'UserKnownHostsFile={csr._known_hosts}',
        '-o', 'ConnectTimeout=6',
        '-o', 'LogLevel=ERROR',
        '-o', 'PreferredAuthentications=publickey,password',
        str(local_path),
        f'{csr.user}@{csr.ip}:{tmp_remote}',
    ]
    try:
        csr._run_with_askpass(argv, timeout_s=25.0)
    except subprocess.CalledProcessError as exc:
        try:
            csr._run_ssh(f'rm -f {q_tmp} 2>/dev/null || true')
        except Exception:
            pass
        raise RuntimeError(
            f'scp to {csr.ip}:{tmp_remote} failed (rc={exc.returncode}): {exc.stderr}'
        ) from exc
    csr._run_ssh(f'chmod 0755 {q_tmp} && mv -f {q_tmp} {q_remote}')


def _configure_board_ad9361(
    board_ip: str,
    sample_rate: int,
    freq_hz: float,
    tx_atten_db: float | None = None,
    rx_gain_db: float | None = None,
    gain_mode: str = 'manual',
    configure_rx1: bool = False,
    mute_tx1: bool = False,
    rx1_gain_db: float | None = None,
):
    """Configure AD9361 sample rate, BW, LO, and ch0+ch1 gains over libiio, then close context."""
    iio = link.get_libiio().lib
    ctx = iio.iio_create_network_context(board_ip.encode())
    if not ctx:
        raise RuntimeError(f'Cannot open libiio context on {board_ip}')
    try:
        iio.iio_context_set_timeout(ctx, 4000)
        phy_dev = iio.iio_context_find_device(ctx, b'ad9361-phy')
        if not phy_dev:
            raise RuntimeError(f'ad9361-phy not found on {board_ip}')

        rx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', False)
        rx1 = iio.iio_device_find_channel(phy_dev, b'voltage1', False)
        tx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', True)
        tx1 = iio.iio_device_find_channel(phy_dev, b'voltage1', True)
        if not rx0 or not tx0:
            raise RuntimeError(f'ad9361-phy voltage0 channels missing on {board_ip}')

        iio.iio_channel_attr_write_bool(rx0, b'filter_fir_en', False)
        iio.iio_channel_attr_write_bool(tx0, b'filter_fir_en', False)

        link._chk_iio(iio.iio_channel_attr_write_longlong(rx0, b'sampling_frequency', int(sample_rate)), 'rx sampling_frequency')
        link._chk_iio(iio.iio_channel_attr_write_longlong(tx0, b'sampling_frequency', int(sample_rate)), 'tx sampling_frequency')

        rf_bw = int(min(18_000_000, max(3_000_000, round(sample_rate * 1.15))))
        link._chk_iio(iio.iio_channel_attr_write_longlong(rx0, b'rf_bandwidth', rf_bw), 'rx rf_bandwidth')
        link._chk_iio(iio.iio_channel_attr_write_longlong(tx0, b'rf_bandwidth', rf_bw), 'tx rf_bandwidth')

        rx_lo = iio.iio_device_find_channel(phy_dev, b'altvoltage0', True)
        tx_lo = iio.iio_device_find_channel(phy_dev, b'altvoltage1', True)
        if rx_lo:
            link._chk_iio(iio.iio_channel_attr_write_longlong(rx_lo, b'frequency', int(freq_hz)), 'rx lo frequency')
        if tx_lo:
            link._chk_iio(iio.iio_channel_attr_write_longlong(tx_lo, b'frequency', int(freq_hz)), 'tx lo frequency')

        if tx_atten_db is not None:
            link._chk_iio(iio.iio_channel_attr_write_double(tx0, b'hardwaregain', -abs(float(tx_atten_db))), 'tx0 hardwaregain')
            if mute_tx1 and tx1:
                iio.iio_channel_attr_write_double(tx1, b'hardwaregain', -89.75)

        if rx_gain_db is not None:
            link._chk_iio(iio.iio_channel_attr_write(rx0, b'gain_control_mode', gain_mode.encode()), 'rx0 gain_control_mode')
            if gain_mode == 'manual':
                link._chk_iio(iio.iio_channel_attr_write_double(rx0, b'hardwaregain', float(rx_gain_db)), 'rx0 hardwaregain')
            if configure_rx1 and rx1:
                eff_rx1 = float(rx_gain_db if rx1_gain_db is None else rx1_gain_db)
                link._chk_iio(iio.iio_channel_attr_write(rx1, b'gain_control_mode', gain_mode.encode()), 'rx1 gain_control_mode')
                if gain_mode == 'manual':
                    link._chk_iio(iio.iio_channel_attr_write_double(rx1, b'hardwaregain', eff_rx1), 'rx1 hardwaregain')
    finally:
        iio.iio_context_destroy(ctx)


def render_ansi_halfblock_frame(
    rgb_bytes: bytes,
    src_w: int,
    src_h: int,
    cols: int = 80,
    rows: int = 22,
) -> str:
    """Render an RGB24 frame as 24-bit ANSI upper half-block terminal art."""
    if not rgb_bytes or cols <= 0 or rows <= 0:
        return ''
    im = Image.frombytes('RGB', (src_w, src_h), rgb_bytes).resize((cols, rows * 2))
    arr = np.asarray(im, dtype=np.uint8)
    lines = []
    for r in range(rows):
        top = arr[2 * r]
        bot = arr[2 * r + 1]
        parts = []
        for c in range(cols):
            tr, tg, tb = int(top[c, 0]), int(top[c, 1]), int(top[c, 2])
            br, bg, bb = int(bot[c, 0]), int(bot[c, 1]), int(bot[c, 2])
            parts.append(f'\x1b[38;2;{tr};{tg};{tb};48;2;{br};{bg};{bb}m▀')
        lines.append(''.join(parts) + '\x1b[0m')
    return '\n'.join(lines)


def _dual_tx_attenuation(ip, first, second):
    """Program both channels and verify the readback, including on shutdown."""
    failures = []
    for channel, attenuation in enumerate((first, second)):
        cmd = ['iio_attr', '-u', f'ip:{ip}', '-o', '-c', 'ad9361-phy',
               f'voltage{channel}', 'hardwaregain']
        try:
            subprocess.run([*cmd, str(-attenuation)], check=True, capture_output=True, timeout=5)
            value = float(subprocess.check_output(cmd, text=True, timeout=5).split()[0])
            if abs(value + attenuation) > .01:
                failures.append(channel)
        except (OSError, subprocess.SubprocessError, IndexError, ValueError):
            failures.append(channel)
    if failures:
        raise RuntimeError(f'TX attenuation check failed for channels {failures}')


class LongRangeHwController:
    """Manages 2-board PlutoSky 7020 FPGA profiles, AD9361 RF, Polar CFR, 1x2 MRC, and daemons."""

    def __init__(
        self,
        tx_ip: str,
        rx_ip: str,
        role: str = 'both',
        sample_rate: int = 5_000_000,
        freq_hz: float = 2.495e9,
        rate_mbps: int = 12,
        tx_atten_db: float = 35.0,
        rx_gain_db: float = 55.0,
        gain_mode: str = 'manual',
        mimo_mode: str = 'mrc',
        polar_cfr: bool = True,
        polar_clip_thresh: int = 0x00004800,
        pwr_floor: int = 16,
        tx_udp_port: int = 9001,
        rx_tcp_port: int = 9901,
        gap_smp: int = 128,
        auto_load_bitstream: bool = True,
        rx1_whiten: bool = True,
        rx0_fade_db: float = 0.0,
        tx_branch: str = 'both',
    ):
        if role not in ('both', 'rx', 'tx'):
            raise ValueError(f'Invalid role {role}; expected both, rx, or tx')
        if tx_branch not in ('both', 'tx0', 'tx1'):
            raise ValueError(f'Invalid tx_branch {tx_branch}; expected both, tx0, or tx1')
        self.role = role
        self.tx_ip = str(tx_ip).replace('ip:', '').strip()
        self.rx_ip = str(rx_ip).replace('ip:', '').strip()
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.rate_mbps = int(rate_mbps)
        self.tx_atten_db = float(tx_atten_db)
        self.rx_gain_db = float(rx_gain_db)
        self.gain_mode = str(gain_mode)
        self.mimo_mode = mimo_mode.lower()
        self.polar_cfr = bool(polar_cfr)
        self.polar_clip_thresh = int(polar_clip_thresh)
        self.pwr_floor = int(pwr_floor)
        self.tx_udp_port = int(tx_udp_port)
        self.rx_tcp_port = int(rx_tcp_port)
        self.gap_smp = int(gap_smp)
        self.auto_load_bitstream = bool(auto_load_bitstream)
        self.rx1_whiten = bool(rx1_whiten)
        self.rx0_fade_db = max(0.0, float(rx0_fade_db))
        self.tx_branch = str(tx_branch)
        self.rx0_gain_actual_db = float(rx_gain_db)
        self.rx1_gain_actual_db = float(rx_gain_db)
        self.idle_noise_imbalance_db = 0.0

        self.dual_tx = self.mimo_mode == 'alamouti'
        self.dual_ready = False
        if self.dual_tx and (role != 'both' or self.sample_rate != 2500000 or
                             self.rate_mbps != 6 or self.freq_hz != 920e6 or
                             self.tx_atten_db != 70 or self.auto_load_bitstream):
            raise ValueError('Alamouti requires the conducted dual-pad preset and preloaded profiles')
        if self.dual_tx and not (0 <= self.polar_clip_thresh <= 0x7FFF):
            raise ValueError(f'Alamouti polar_clip_thresh 0x{self.polar_clip_thresh:X} exceeds 15-bit range (0..0x7FFF)')
        self.tx_csr = link.BoardCSR(self.tx_ip) if self.role in ('both', 'tx') else None
        self.rx_csr = link.BoardCSR(self.rx_ip) if self.role in ('both', 'rx') else None
        self.cleanup_errors = []
        self.tx_daemon_json = {}
        self.rx_daemon_json = {}
        self._started = False

    def _ensure_bitstreams(self):
        if self.dual_tx:
            if (self.tx_csr.read_version(force=True) != VERSION_OFDM_TX_MIMO or
                    self.rx_csr.read_version(force=True) != VERSION_OFDM_RX_MIMO):
                raise RuntimeError('Preload ofdm_tx_mimo on TX and ofdm_rx_mimo on RX')
            self.dual_ready = True
            _dual_tx_attenuation(self.tx_ip, 89.75, 89.75)
            return
        if self.tx_csr is not None:
            tx_ver = self.tx_csr.read_version()
            if tx_ver != VERSION_OFDM_TRX_SISO:
                if not self.auto_load_bitstream or not BIT_TRX_SISO.is_file():
                    raise RuntimeError(f'TX {self.tx_ip} VERSION 0x{tx_ver:08X} != 0x{VERSION_OFDM_TRX_SISO:08X}')
                env = os.environ.copy()
                env['BOARD_IP'] = self.tx_ip
                subprocess.run([str(LOAD_FPGA_SH), str(BIT_TRX_SISO)], env=env, check=True)
                tx_ver = self.tx_csr.read_version(force=True)
                if tx_ver != VERSION_OFDM_TRX_SISO:
                    raise RuntimeError(f'TX {self.tx_ip} reload failed (0x{tx_ver:08X})')

        if self.rx_csr is not None:
            rx_ver = self.rx_csr.read_version()
            if rx_ver != VERSION_OFDM_RX_MIMO:
                if not self.auto_load_bitstream or not BIT_RX_MIMO.is_file():
                    raise RuntimeError(f'RX {self.rx_ip} VERSION 0x{rx_ver:08X} != 0x{VERSION_OFDM_RX_MIMO:08X}')
                env = os.environ.copy()
                env['BOARD_IP'] = self.rx_ip
                subprocess.run([str(LOAD_FPGA_SH), str(BIT_RX_MIMO)], env=env, check=True)
                rx_ver = self.rx_csr.read_version(force=True)
                if rx_ver != VERSION_OFDM_RX_MIMO:
                    raise RuntimeError(f'RX {self.rx_ip} reload failed (0x{rx_ver:08X})')

    def start(self):
        self._ensure_bitstreams()
        tx_arm, rx_arm = _ensure_arm_binaries()

        if self.dual_tx:
            self._started = True  # clean up partial setup on an exception
        if self.rx_csr is not None:
            _deploy_daemon_binary(self.rx_csr, rx_arm, '/tmp/pluto_ofdm_rx_daemon', 'pluto_ofdm_rx_daemon')
            _configure_board_ad9361(
                self.rx_ip, self.sample_rate, self.freq_hz,
                tx_atten_db=None, rx_gain_db=self.rx_gain_db, gain_mode=self.gain_mode, configure_rx1=True,
            )
            self.apply_rx_csr()

            self.rx0_gain_actual_db = float(self.rx_gain_db)
            self.rx1_gain_actual_db = float(self.rx_gain_db)
            self.idle_noise_imbalance_db = 0.0
            if self.gain_mode == 'manual' and (self.rx1_whiten or self.rx0_fade_db > 0.0):
                if self.rx1_whiten:
                    time.sleep(0.05)
                    self.rx_csr.write(link.REG_STAT_CTRL, 0x00000001)
                    time.sleep(0.06)
                    rx0_idle = self.rx_csr.read(REG_RX_PWR_AVG)
                    rx1_idle = self.rx_csr.read(REG_OFDM_RX1_PWR)
                    if rx0_idle > 0 and rx1_idle > 0:
                        imb_db = 10.0 * math.log10(float(rx1_idle) / float(rx0_idle))
                        self.idle_noise_imbalance_db = round(imb_db, 2)
                        self.rx1_gain_actual_db = max(0.0, min(71.0, round((self.rx_gain_db - imb_db) * 4.0) / 4.0))
                self.rx0_gain_actual_db = max(0.0, round((self.rx_gain_db - self.rx0_fade_db) * 4.0) / 4.0)
                _configure_board_ad9361(
                    self.rx_ip, self.sample_rate, self.freq_hz,
                    tx_atten_db=None,
                    rx_gain_db=self.rx0_gain_actual_db,
                    gain_mode=self.gain_mode,
                    configure_rx1=True,
                    rx1_gain_db=self.rx1_gain_actual_db,
                )
                self.rx_csr.write(link.REG_STAT_CTRL, 0x00000001)

            self.rx_csr._run_ssh(
                'rm -f /tmp/pluto_lr_rx.json /tmp/pluto_lr_rx.err /tmp/pluto_lr_rx.pid; '
                f'/tmp/pluto_ofdm_rx_daemon --tcp-listen {self.rx_tcp_port} --poll-us 200 '
                '</dev/null >/tmp/pluto_lr_rx.json 2>/tmp/pluto_lr_rx.err & '
                'echo $! >/tmp/pluto_lr_rx.pid'
            )

        if self.tx_csr is not None:
            _deploy_daemon_binary(self.tx_csr, tx_arm, '/tmp/pluto_ofdm_tx_daemon', 'pluto_ofdm_tx_daemon')
            _configure_board_ad9361(
                self.tx_ip, self.sample_rate, self.freq_hz,
                tx_atten_db=89.75 if self.dual_tx else self.tx_atten_db, rx_gain_db=None, mute_tx1=True,
            )
            self.apply_tx_csr()
            tx_option = '--alamouti ' if self.dual_tx else ''
            self.tx_csr._run_ssh(
                'rm -f /tmp/pluto_lr_tx.json /tmp/pluto_lr_tx.err /tmp/pluto_lr_tx.pid; '
                f'/tmp/pluto_ofdm_tx_daemon {tx_option}--udp-listen {self.tx_udp_port} '
                f'--rate {self.rate_mbps} --gap-smp {self.gap_smp} --gap-us 0 '
                '</dev/null >/tmp/pluto_lr_tx.json 2>/tmp/pluto_lr_tx.err & '
                'echo $! >/tmp/pluto_lr_tx.pid'
            )

            if self.dual_tx:
                time.sleep(.15)
                if self.tx_csr.read(REG_OFDM_TX_CTRL) & 1 == 0 or self.tx_csr.read(0x98) & 0xd:
                    raise RuntimeError('Dual TX failed to enter idle hardware mode')
                atten_pair = {'both': (70, 81), 'tx0': (70, 89.75), 'tx1': (89.75, 81)}[self.tx_branch]
                _dual_tx_attenuation(self.tx_ip, *atten_pair)
        self._started = True

    def apply_tx_csr(self):
        self.tx_csr.set_loopback(False)
        if self.dual_tx:
            if self.tx_csr.read(0x98) & 5:
                raise RuntimeError('Dual TX busy or underrun latched')
            trims_word = {'both': 0x04000400, 'tx0': 0x00000400, 'tx1': 0x04000000}[self.tx_branch]
            self.tx_csr.write_many([(0x98, 8), (0xa0, trims_word),
                                    (0xa4, 0x8000 | (self.polar_clip_thresh & 0x7FFF) if self.polar_cfr else 0)])
            self.tx_csr._run_ssh('set -e; for a in 0x79024418 0x79024458 0x79024498 0x790244d8; do '
                                 'devmem "$a" 32 2; test "$(devmem "$a" 32)" = 0x00000002; done')
            return
        ctrl = 0x00000289 if self.polar_cfr else 0x00000083
        self.tx_csr.write_many([
            (link.REG_CTRL, ctrl),
            (REG_TX_CLIP_THRESH, self.polar_clip_thresh if self.polar_cfr else 0x00007FF0),
            (link.REG_OFDM_CTRL, 0x00001901),
            (link.REG_STAT_CTRL, 0x00000001),
        ])
        # Standalone PL TX requires axi_ad9361 DAC_DDS_SEL = 2 AFTER AD9361 rate config
        self.tx_csr._run_ssh('devmem 0x79024418 32 2; devmem 0x79024458 32 2')

    def apply_rx_csr(self):
        self.rx_csr.set_loopback(False)
        mimo_ctrl = {'mrc': 5, 'siso': 4, 'alamouti': 6}[self.mimo_mode]
        thresh_val = ((self.pwr_floor & 0xFFFF) << 16) | 0x100B
        self.rx_csr.write_many([
            (link.REG_CTRL, 0x00000084),
            (link.REG_OFDM_CTRL, 0x00001901),
            (link.REG_OFDM_THRESH, thresh_val),
            (REG_OFDM_MIMO_CTRL, mimo_ctrl),
            (link.REG_STAT_CTRL, 0x00000001),
        ])

    def set_tx_atten(self, tx_atten_db: float):
        if self.dual_tx:
            raise ValueError('Dual cable attenuation is fixed during a run')
        self.tx_atten_db = float(tx_atten_db)
        iio = link.get_libiio().lib
        ctx = iio.iio_create_network_context(self.tx_ip.encode())
        if ctx:
            try:
                phy_dev = iio.iio_context_find_device(ctx, b'ad9361-phy')
                tx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', True) if phy_dev else None
                if tx0:
                    iio.iio_channel_attr_write_double(tx0, b'hardwaregain', -abs(self.tx_atten_db))
            finally:
                iio.iio_context_destroy(ctx)

    def set_mimo_mode(self, mode: str):
        if self.dual_tx or mode.lower() == 'alamouti':
            raise ValueError('Switch profiles only while stopped')
        self.mimo_mode = mode.lower()
        if self.rx_csr is not None:
            mimo_ctrl = {'mrc': 5, 'siso': 4, 'alamouti': 6}[self.mimo_mode]
            self.rx_csr.write(REG_OFDM_MIMO_CTRL, mimo_ctrl)

    def set_rx_gain(self, rx_gain_db: float):
        self.rx_gain_db = float(rx_gain_db)
        self.rx0_gain_actual_db = max(0.0, min(71.0, round((self.rx_gain_db - self.rx0_fade_db) * 4.0) / 4.0))
        if self.rx1_whiten:
            self.rx1_gain_actual_db = max(
                0.0, min(71.0, round((self.rx_gain_db - self.idle_noise_imbalance_db) * 4.0) / 4.0)
            )
        else:
            self.rx1_gain_actual_db = max(0.0, min(71.0, round(self.rx_gain_db * 4.0) / 4.0))
        iio = link.get_libiio().lib
        ctx = iio.iio_create_network_context(self.rx_ip.encode())
        if ctx:
            try:
                phy_dev = iio.iio_context_find_device(ctx, b'ad9361-phy')
                rx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', False) if phy_dev else None
                rx1 = iio.iio_device_find_channel(phy_dev, b'voltage1', False) if phy_dev else None
                if rx0:
                    iio.iio_channel_attr_write_double(rx0, b'hardwaregain', self.rx0_gain_actual_db)
                if rx1:
                    iio.iio_channel_attr_write_double(rx1, b'hardwaregain', self.rx1_gain_actual_db)
            finally:
                iio.iio_context_destroy(ctx)

    def set_polar_cfr(self, enabled: bool):
        self.polar_cfr = bool(enabled)
        if self.tx_csr is not None:
            ctrl = 0x00000289 if self.polar_cfr else 0x00000083
            thresh = self.polar_clip_thresh if self.polar_cfr else 0x00007FF0
            self.tx_csr.write_many([
                (link.REG_CTRL, ctrl),
                (REG_TX_CLIP_THRESH, thresh),
            ])

    def clear_fpga_stats(self):
        for csr in (self.tx_csr, self.rx_csr):
            if csr is not None:
                csr.write(link.REG_STAT_CTRL, 0x00000001)

    def set_rx0_fade(self, fade_db: float):
        self.rx0_fade_db = max(0.0, float(fade_db))
        self.set_rx_gain(self.rx_gain_db)

    @staticmethod
    def _parse_kv_lines(text: str) -> dict[str, str]:
        kv = {}
        for line in text.splitlines():
            if '=' in line:
                k, v = line.split('=', 1)
                kv[k.strip()] = v.strip()
        return kv

    @staticmethod
    def _hex_int(kv: dict[str, str], key: str, default: int = 0) -> int:
        raw = kv.get(key, '')
        if not raw:
            return default
        try:
            return int(raw, 0)
        except ValueError:
            return default

    def read_live_telemetry(self) -> dict:
        out = {}
        if self.tx_csr is not None:
            b = link.CSR_BASE
            tx_cmd = (
                'PHY=""; for d in /sys/bus/iio/devices/iio:device*; do '
                '[ "$(cat $d/name 2>/dev/null)" = "ad9361-phy" ] && PHY="$d" && break; done; '
                'printf "TX_VER=%s\\nTX_CTRL=%s\\nTX_CLIP_TH=%s\\nTX_PEAK=%s\\nTX_CLIP=%s\\n'
                'TX_SMP=%s\\nTX_PWR=%s\\nTX_MOD_CTRL=%s\\nTX_ST=%s\\nTX_ENSM=%s\\nTX_HW_GAIN=%s\\n" '
                f'"$(devmem 0x{b + 0x04:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_CTRL:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_TX_CLIP_THRESH:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x28:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_TX_CLIP_CNT:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x38:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_TX_PWR_AVG:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_OFDM_TX_CTRL:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x98:08X} 32 2>/dev/null)" '
                '"$(cat $PHY/ensm_mode 2>/dev/null)" '
                '"$(cat $PHY/out_voltage0_hardwaregain 2>/dev/null)"'
            )
            kv = self._parse_kv_lines(self.tx_csr._run_ssh(tx_cmd))
            if kv:
                tx_pwr = self._hex_int(kv, 'TX_PWR')
                tx_peak = self._hex_int(kv, 'TX_PEAK')
                tx_st = self._hex_int(kv, 'TX_ST')
                out['tx_version'] = f"0x{self._hex_int(kv, 'TX_VER'):08X}"
                out['tx_ctrl'] = f"0x{self._hex_int(kv, 'TX_CTRL'):08X}"
                out['tx_clip_thresh_reg'] = f"0x{self._hex_int(kv, 'TX_CLIP_TH'):08X}"
                out['tx_peak_i'] = tx_peak & 0xFFFF
                out['tx_peak_q'] = (tx_peak >> 16) & 0xFFFF
                out['tx_clip_cnt'] = self._hex_int(kv, 'TX_CLIP')
                out['tx_smp_cnt'] = self._hex_int(kv, 'TX_SMP')
                out['tx_pwr_avg'] = tx_pwr
                out['tx_pwr_dbfs'] = round(10.0 * math.log10(max(tx_pwr, 1) / (2048.0 ** 2)), 1)
                out['tx_mod_ctrl'] = f"0x{self._hex_int(kv, 'TX_MOD_CTRL'):08X}"
                out['tx_status_raw'] = f"0x{tx_st:08X}"
                out['tx_busy'] = bool(tx_st & 0x1)
                out['tx_fifo_afull'] = bool(tx_st & 0x2)
                out['tx_pkt_done_cnt'] = (tx_st >> 16) & 0xFFFF
                out['tx_ensm'] = kv.get('TX_ENSM', '--') or '--'
                out['tx_hw_gain'] = kv.get('TX_HW_GAIN', '--') or '--'

        if self.rx_csr is not None:
            b = link.CSR_BASE
            rx_cmd = (
                'PHY=""; for d in /sys/bus/iio/devices/iio:device*; do '
                '[ "$(cat $d/name 2>/dev/null)" = "ad9361-phy" ] && PHY="$d" && break; done; '
                'printf "RX_VER=%s\\nRX_CTRL=%s\\nRX_PEAK=%s\\nRX_CLIP=%s\\nRX_DC=%s\\nRX0_PWR=%s\\n'
                'OFDM_CTRL=%s\\nOFDM_ST=%s\\nSTF_CNT=%s\\nLTS_CNT=%s\\nCFO=%s\\nLSIG_CNT=%s\\n'
                'FCS_OK=%s\\nFCS_BAD=%s\\nLAST_SIG=%s\\nSFO=%s\\nMIMO_CTRL=%s\\nRX1_PWR=%s\\n'
                'MIMO_SNR=%s\\nRX_ENSM=%s\\nRX0_RSSI=%s\\nRX1_RSSI=%s\\nRX0_GAIN=%s\\nRX1_GAIN=%s\\n" '
                f'"$(devmem 0x{b + 0x04:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_CTRL:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x20:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x24:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x30:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_RX_PWR_AVG:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_OFDM_CTRL:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x5C:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x60:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x64:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x6C:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_OFDM_LSIG_CNT:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_OFDM_FCS_OK_CNT:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_OFDM_FCS_BAD_CNT:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + 0x80:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + link.REG_OFDM_SFO_STATUS:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_OFDM_MIMO_CTRL:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_OFDM_RX1_PWR:08X} 32 2>/dev/null)" '
                f'"$(devmem 0x{b + REG_OFDM_MIMO_SNR:08X} 32 2>/dev/null)" '
                '"$(cat $PHY/ensm_mode 2>/dev/null)" '
                '"$(cat $PHY/in_voltage0_rssi 2>/dev/null)" '
                '"$(cat $PHY/in_voltage1_rssi 2>/dev/null)" '
                '"$(cat $PHY/in_voltage0_hardwaregain 2>/dev/null)" '
                '"$(cat $PHY/in_voltage1_hardwaregain 2>/dev/null)"'
            )
            kv = self._parse_kv_lines(self.rx_csr._run_ssh(rx_cmd))
            if kv:
                rx_peak = self._hex_int(kv, 'RX_PEAK')
                rx_dc = self._hex_int(kv, 'RX_DC')
                rx0_pwr = self._hex_int(kv, 'RX0_PWR')
                rx1_pwr = self._hex_int(kv, 'RX1_PWR')
                ofdm_st = self._hex_int(kv, 'OFDM_ST')
                cfo_bam = _s20(self._hex_int(kv, 'CFO'))
                sfo_raw = self._hex_int(kv, 'SFO')
                omega = _s16(sfo_raw)
                mimo_snr = self._hex_int(kv, 'MIMO_SNR')
                mrc_q8 = (mimo_snr >> 16) & 0xFFFF
                out['rx_version'] = f"0x{self._hex_int(kv, 'RX_VER'):08X}"
                out['rx_ctrl'] = f"0x{self._hex_int(kv, 'RX_CTRL'):08X}"
                out['rx_peak_i'] = rx_peak & 0xFFFF
                out['rx_peak_q'] = (rx_peak >> 16) & 0xFFFF
                out['rx_clip_cnt'] = self._hex_int(kv, 'RX_CLIP')
                out['rx_dc_i'] = _s16(rx_dc)
                out['rx_dc_q'] = _s16(rx_dc >> 16)
                out['ofdm_ctrl'] = f"0x{self._hex_int(kv, 'OFDM_CTRL'):08X}"
                out['ofdm_status'] = f"0x{ofdm_st:08X}"
                out['stf_active'] = bool(ofdm_st & 0x1)
                out['lts_locked'] = bool(ofdm_st & 0x2)
                out['gate_busy'] = bool(ofdm_st & 0x4)
                out['lts_score'] = (ofdm_st >> 4) & 0xFFFF
                out['stf_cnt'] = self._hex_int(kv, 'STF_CNT')
                out['lts_cnt'] = self._hex_int(kv, 'LTS_CNT')
                out['cfo_bam20'] = cfo_bam
                out['cfo_hz'] = round(cfo_bam * float(self.sample_rate) / 1048576.0, 1)
                out['lsig_cnt'] = self._hex_int(kv, 'LSIG_CNT')
                out['fcs_ok_cnt'] = self._hex_int(kv, 'FCS_OK')
                out['fcs_bad_cnt'] = self._hex_int(kv, 'FCS_BAD')
                out['last_sig'] = f"0x{self._hex_int(kv, 'LAST_SIG'):08X}"
                out['sfo_total_slips'] = (sfo_raw >> 24) & 0xFF
                out['sfo_net_slips'] = _s8(sfo_raw >> 16)
                out['sfo_ppm_est'] = round(omega / 64.0 / (80.0 * 16384.0) * 1e6, 2)
                out['mimo_ctrl'] = f"0x{self._hex_int(kv, 'MIMO_CTRL'):08X}"
                out['rx0_pwr_avg'] = rx0_pwr
                out['rx1_pwr_avg'] = rx1_pwr
                out['rx0_dbfs'] = round(10.0 * math.log10(max(rx0_pwr, 1) / (2048.0 ** 2)), 1)
                out['rx1_dbfs'] = round(10.0 * math.log10(max(rx1_pwr, 1) / (2048.0 ** 2)), 1)
                out['mrc_gain_q8'] = mrc_q8
                out['mrc_gain_db'] = round(10.0 * math.log10(mrc_q8 / 256.0), 2) if mrc_q8 > 0 else 0.0
                out['ch1_h_pwr_avg'] = mimo_snr & 0xFFFF
                out['rx_ensm'] = kv.get('RX_ENSM', '--') or '--'
                out['rx0_rssi'] = kv.get('RX0_RSSI', '--') or '--'
                out['rx1_rssi'] = kv.get('RX1_RSSI', '--') or '--'
                out['rx0_hw_gain'] = kv.get('RX0_GAIN', '--') or '--'
                out['rx1_hw_gain'] = kv.get('RX1_GAIN', '--') or '--'
        return out

    def stop(self):
        if self.dual_tx:
            if not self.dual_ready:
                for csr in (self.tx_csr, self.rx_csr):
                    if csr is not None:
                        csr.close()
                return
            try:
                _dual_tx_attenuation(self.tx_ip, 89.75, 89.75)
            except Exception as exc:
                self.cleanup_errors.append(str(exc))
        if self._started:
            if self.tx_csr is not None:
                try:
                    tx_out = self.tx_csr._run_ssh(
                        'if [ -f /tmp/pluto_lr_tx.pid ]; then '
                        '  PID=$(cat /tmp/pluto_lr_tx.pid); '
                        '  kill -INT "$PID" 2>/dev/null || true; '
                        '  for i in 1 2 3 4 5 6 7 8; do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done; '
                        '  kill -9 "$PID" 2>/dev/null || true; '
                        'fi; '
                        'cat /tmp/pluto_lr_tx.json 2>/dev/null || true; '
                        'rm -f /tmp/pluto_lr_tx.json /tmp/pluto_lr_tx.err /tmp/pluto_lr_tx.pid; '
                        'killall -9 pluto_ofdm_tx_daemon 2>/dev/null || true'
                    )
                    for line in tx_out.splitlines():
                        if line.strip().startswith('{'):
                            self.tx_daemon_json = json.loads(line.strip())
                            break
                except Exception as exc:
                    self.cleanup_errors.append(f'TX daemon stop failed ({type(exc).__name__})')
            if self.rx_csr is not None:
                try:
                    rx_out = self.rx_csr._run_ssh(
                        'if [ -f /tmp/pluto_lr_rx.pid ]; then '
                        '  PID=$(cat /tmp/pluto_lr_rx.pid); '
                        '  kill -INT "$PID" 2>/dev/null || true; '
                        '  for i in 1 2 3 4 5 6 7 8; do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done; '
                        '  kill -9 "$PID" 2>/dev/null || true; '
                        'fi; '
                        'cat /tmp/pluto_lr_rx.json 2>/dev/null || true; '
                        'rm -f /tmp/pluto_lr_rx.json /tmp/pluto_lr_rx.err /tmp/pluto_lr_rx.pid; '
                        'killall -9 pluto_ofdm_rx_daemon 2>/dev/null || true'
                    )
                    for line in rx_out.splitlines():
                        if line.strip().startswith('{'):
                            self.rx_daemon_json = json.loads(line.strip())
                            break
                except Exception as exc:
                    self.cleanup_errors.append(f'RX daemon stop failed ({type(exc).__name__})')
            self._started = False

        for csr, safe_ofdm in ((self.tx_csr, 0x00001901), (self.rx_csr, 0x00001901)):
            if csr is None:
                continue
            try:
                if self.dual_tx and csr is self.tx_csr:
                    csr.write(REG_OFDM_TX_CTRL, 0x04005d2c)
                    if csr.read(REG_OFDM_TX_CTRL) & 1 or csr.read(0x98) & 0xd:
                        self.cleanup_errors.append('Dual TX shutdown or status check failed')
                    csr.close()
                    continue
                csr.write_many([
                    (link.REG_CTRL, link.SAFE_CTRL_RESET),
                    (REG_TX_CLIP_THRESH, 0x00007FF0),
                    (link.REG_OFDM_CTRL, safe_ofdm),
                    (link.REG_OFDM_THRESH, 0x0040100B),
                    (REG_OFDM_TX_CTRL, 0x04005D24),
                    (REG_OFDM_MIMO_CTRL, 0x00000001),
                ])
            except Exception as exc:
                self.cleanup_errors.append(f'CSR reset failed ({type(exc).__name__})')
            try:
                csr.close()
            except Exception as exc:
                self.cleanup_errors.append(f'CSR close failed ({type(exc).__name__})')


class LongRangeVideoEngine:
    """Coordinates MPEG-TS H.264/H.265 + OLRV GF(256) FEC + PlutoSky hardware."""

    def __init__(
        self,
        role: str = 'both',
        tx_ip: str = link.DEFAULT_TX_IP,
        rx_ip: str = link.DEFAULT_RX_IP,
        codec: str = 'h264',
        sample_rate: int = 5_000_000,
        freq_hz: float = 2.495e9,
        rate_mbps: int = 12,
        tx_atten_db: float = 35.0,
        rx_gain_db: float = 55.0,
        gain_mode: str = 'manual',
        mimo_mode: str = 'mrc',
        polar_cfr: bool = True,
        polar_clip_thresh: int = 0x00004800,
        pwr_floor: int = 16,
        video_path: str = DEFAULT_VIDEO,
        width: int = 1280,
        height: int = 720,
        fps: float = 15.0,
        bitrate_kbps: int = 0,
        k_chunks: int = 6,
        m_parity: int = 3,
        tx_udp_port: int = 9001,
        rx_tcp_port: int = 9901,
        tx_host: str | None = None,
        rx_tcp_host: str | None = None,
        hw_setup: bool = True,
        auto_load_bitstream: bool = True,
        rx1_whiten: bool = True,
        rx0_fade_db: float = 0.0,
        out_mp4: str = '',
        on_frame_cb=None,
        tx_preview: bool = False,
        capture_iq: bool = False,
        tx_branch: str = 'both',
    ):
        if role not in ('both', 'rx', 'tx'):
            raise ValueError(f'Invalid role {role}; expected both, rx, or tx')
        self.role = role
        self.tx_ip = str(tx_ip).replace('ip:', '').strip()
        self.rx_ip = str(rx_ip).replace('ip:', '').strip()
        self.tx_host = tx_host or self.tx_ip
        self.rx_tcp_host = rx_tcp_host or self.rx_ip
        self.codec = codec
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.rate_mbps = int(rate_mbps)
        self.tx_atten_db = float(tx_atten_db)
        self.rx_gain_db = float(rx_gain_db)
        self.gain_mode = gain_mode
        self.mimo_mode = mimo_mode
        self.polar_cfr = bool(polar_cfr)
        self.polar_clip_thresh = int(polar_clip_thresh)
        self.pwr_floor = int(pwr_floor)
        self.video_path = video_path
        self.width = int(width)
        self.height = int(height)
        self.fps = float(fps)
        self.bitrate_kbps = int(bitrate_kbps) or auto_bitrate_kbps(
            self.rate_mbps, self.sample_rate, 500 if self.sample_rate >= 5_000_000 else 350)
        self.k_chunks = int(k_chunks)
        self.m_parity = int(m_parity)
        if not 1 <= self.k_chunks <= 64 or not 0 <= self.m_parity <= 64:
            raise ValueError('OLRV requires 1..64 data and 0..64 parity chunks')
        self.tx_udp_port = int(tx_udp_port)
        self.rx_tcp_port = int(rx_tcp_port)
        self.hw_setup = bool(hw_setup)
        self.auto_load_bitstream = bool(auto_load_bitstream)
        self.rx1_whiten = bool(rx1_whiten)
        self.rx0_fade_db = float(rx0_fade_db)
        self.out_mp4 = str(out_mp4) if out_mp4 else ''
        self.on_frame_cb = on_frame_cb
        self.tx_preview = bool(tx_preview)
        self.capture_iq = bool(capture_iq)

        self.link_metrics = compute_link_metrics(self.rate_mbps, self.sample_rate, alamouti=self.mimo_mode == "alamouti")
        self.pkt_gap_s = max(0.001, self.link_metrics['frame_air_ms'] * 0.00115)
        # A 6+3 BPSK group occupies about 129 ms. Flushing partial groups
        # every 120 ms spends the entire packet budget on padding.
        group_s = (self.k_chunks + self.m_parity) * self.pkt_gap_s
        self.flush_s = min(0.17, max(0.12, 1.25 * group_s))
        self.link_metrics['flush_ms'] = round(self.flush_s * 1000, 2)
        self.link_metrics['ts_ceiling_kbps'] = round(
            8 * OLRV_CHUNK_BYTES * self.k_chunks /
            ((self.k_chunks + self.m_parity) * self.pkt_gap_s * 1000), 2)
        self.hw = None
        if self.hw_setup:
            self.hw = LongRangeHwController(
                tx_ip=self.tx_ip, rx_ip=self.rx_ip, role=self.role,
                sample_rate=self.sample_rate, freq_hz=self.freq_hz,
                rate_mbps=self.rate_mbps, tx_atten_db=self.tx_atten_db,
                rx_gain_db=self.rx_gain_db, gain_mode=self.gain_mode,
                mimo_mode=self.mimo_mode, polar_cfr=self.polar_cfr,
                polar_clip_thresh=self.polar_clip_thresh, pwr_floor=self.pwr_floor,
                tx_udp_port=self.tx_udp_port, rx_tcp_port=self.rx_tcp_port,
                auto_load_bitstream=self.auto_load_bitstream,
                rx1_whiten=self.rx1_whiten,
                rx0_fade_db=self.rx0_fade_db,
                tx_branch=tx_branch,
            )

        self.encoder = (
            MpegTsVideoEncoder(
                video_path=self.video_path, codec=self.codec,
                width=self.width, height=self.height, fps=self.fps,
                bitrate_kbps=self.bitrate_kbps, realtime=True,
            )
            if self.role in ('both', 'tx')
            else None
        )
        self.decoder = MpegTsVideoDecoder(
            width=self.width, height=self.height, on_frame_cb=self.on_frame_cb,
        )
        self._ts_rec_file = None
        self._ts_rec_path = ''
        self.mp4_saved = ''
        self.assembler = OlrvBlockAssembler(expect_start=self.role == 'both')
        self.stop_ev = threading.Event()
        self._threads = []
        self._tx_sock = None
        self._rx_sock = None
        self._telem_lock = threading.Lock()
        self.live_telem = {}
        self._history_lock = threading.Lock()
        self._history = collections.deque(maxlen=120)
        self._last_hist_ts = 0.0
        self._iq_lock = threading.Lock()
        self._rx_iq_snap = None
        self._last_locked_rx_iq = None
        self._tx_iq_snap = None
        self._last_tx_iq_ts = 0.0
        self._last_rx_iq_ts = 0.0
        self.last_tx_hdr = None
        self.tx_blocks = 0
        self.tx_packets = 0
        self.tx_send_errors = 0
        self.tx_complete_blocks = 0
        self.tx_max_queue_ms = 0.0
        self.tx_padded_bytes = 0
        self._rx_stop = threading.Event()
        self._last_rx_at = None
        self._max_rx_gap = 0.0
        self._rx_end = None
        self._block_times = collections.OrderedDict()
        self._latencies = collections.deque(maxlen=4096)
        self._latency_lock = threading.Lock()
        self._max_block_ms = 0.0
        self.tx_ts_bytes = 0
        self.rx_psdu_packets = 0
        self.rx_ts_bytes = 0
        self.start_ts = 0.0

    def start(self):
        self.stop_ev.clear()
        self._rx_stop.clear()
        self._rx_end = None
        self._threads.clear()
        self.start_ts = time.monotonic()

        if self.hw is not None:
            self.hw.start()

        if self.role in ('both', 'rx'):
            if self.out_mp4:
                fd, tmp_ts = tempfile.mkstemp(prefix='olrv_rec_', suffix='.ts')
                os.close(fd)
                self._ts_rec_path = tmp_ts
                self._ts_rec_file = open(tmp_ts, 'wb')

            # Connect outbound TCP to RX server first so zero early packets are missed
            deadline = time.monotonic() + 6.0
            last_err = None
            while time.monotonic() < deadline and not self.stop_ev.is_set():
                try:
                    sock = socket.create_connection((self.rx_tcp_host, self.rx_tcp_port), timeout=1.0)
                    sock.settimeout(0.25)
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    self._rx_sock = sock
                    break
                except OSError as exc:
                    last_err = exc
                    time.sleep(0.05)
            if self._rx_sock is None:
                self.stop()
                raise RuntimeError(f'Failed to connect TCP {self.rx_tcp_host}:{self.rx_tcp_port}: {last_err}')

            self.decoder.start()
            t_rx = threading.Thread(target=self._rx_tcp_loop, name='lr-rx-tcp', daemon=True)
            self._threads.append(t_rx)

        if self.role in ('both', 'tx') and self.encoder is not None:
            if self.capture_iq:
                with self._iq_lock:
                    self._tx_iq_snap = synthesize_tx_ofdm_preview(
                        b'OLRV_TX_INIT', rate_mbps=self.rate_mbps,
                        polar_cfr=self.polar_cfr, clip_thresh=self.polar_clip_thresh,
                    )
            if self.role == 'tx' and self.tx_preview:
                self.decoder.start()
            self._tx_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.encoder.start()
            t_tx = threading.Thread(target=self._tx_udp_loop, name='lr-tx-udp', daemon=True)
            self._threads.append(t_tx)

        if self.hw is not None:
            t_tm = threading.Thread(target=self._telemetry_loop, name='lr-hw-telem', daemon=True)
            self._threads.append(t_tm)
        if self.capture_iq and self.hw_setup and self.role in ('both', 'rx'):
            t_iq = threading.Thread(target=self._rx_iq_probe_loop, name='lr-rx-iq', daemon=True)
            self._threads.append(t_iq)
        for t in self._threads:
            t.start()

    def _tx_udp_loop(self):
        sess = int.from_bytes(os.urandom(2), 'big')
        bseq = 0
        block_cap = self.k_chunks * OLRV_CHUNK_BYTES
        ts_buf = bytearray()
        last_flush = time.monotonic()
        oldest = last_flush
        # Pace UDP writes slightly slower than PHY wire time to avoid board TX queue drops
        pkt_gap_s = self.pkt_gap_s
        next_send_ts = time.monotonic()

        while not self.stop_ev.is_set():
            chunk = self.encoder.read_chunk(block_cap)
            if not chunk:
                time.sleep(0.01)
                continue
            now = time.monotonic()
            if not ts_buf:
                oldest = now
            ts_buf.extend(chunk)
            while (len(ts_buf) >= block_cap or
                   (len(ts_buf) >= TS_PKT_BYTES and now - last_flush >= self.flush_s)):
                take = min(len(ts_buf), block_cap)
                take -= (take % TS_PKT_BYTES)
                if take == 0:
                    break
                block = bytes(ts_buf[:take])
                del ts_buf[:take]
                last_flush = time.monotonic()
                self.tx_max_queue_ms = max(self.tx_max_queue_ms, (last_flush - oldest) * 1000)
                self.tx_padded_bytes += block_cap - take
                # read_chunk returns at most one block. Any remainder is new.
                oldest = now

                pkts = packetize_ts_block(block, sess, bseq, k_chunks=self.k_chunks, m_parity=self.m_parity)
                hdr_crc = OLRV_HDR.unpack_from(pkts[0], 0)[5] if pkts else 0
                self.last_tx_hdr = {
                    'session': int(sess),
                    'block_seq': int(bseq),
                    'ptype': 'DATA',
                    'chunk_idx': 0,
                    'k_chunks': int(self.k_chunks),
                    'm_parity': int(self.m_parity),
                    'crc_hex': f'0x{hdr_crc:08X}',
                    'psdu_bytes': OLRV_PAYLOAD_BYTES + 4,
                }
                if self.role == 'tx' and self.tx_preview:
                    self.decoder.feed_ts(block)
                if self.capture_iq:
                    now_tx = time.monotonic()
                    if now_tx - self._last_tx_iq_ts >= 0.30:
                        self._last_tx_iq_ts = now_tx
                        tx_snap = synthesize_tx_ofdm_preview(
                            block[:32], rate_mbps=self.rate_mbps,
                            polar_cfr=self.polar_cfr, clip_thresh=self.polar_clip_thresh,
                        )
                        with self._iq_lock:
                            self._tx_iq_snap = tx_snap
                if self.stop_ev.is_set():
                    return
                if self.role == 'both':
                    with self._latency_lock:
                        self._block_times[bseq] = time.monotonic()
                        if len(self._block_times) > 128:
                            self._block_times.popitem(last=False)
                bseq += 1
                self.tx_blocks += 1
                self.tx_ts_bytes += take
                for pkt in pkts:
                    if self.stop_ev.is_set():
                        break
                    wait_s = next_send_ts - time.monotonic()
                    if wait_s > 0 and self.stop_ev.wait(wait_s):
                        return
                    try:
                        self._tx_sock.sendto(pkt, (self.tx_host, self.tx_udp_port))
                        self.tx_packets += 1
                    except OSError:
                        self.tx_send_errors += 1
                    next_send_ts = time.monotonic() + pkt_gap_s
                else:
                    self.tx_complete_blocks += 1

    def _deliver_block(self, seq, ts_bytes):
        if self.role == 'both':
            with self._latency_lock:
                start = self._block_times.pop(seq, None)
                if start is not None:
                    delay = (time.monotonic() - start) * 1000
                    self._latencies.append(delay)
                    self._max_block_ms = max(self._max_block_ms, delay)
        if ts_bytes:
            self.rx_ts_bytes += len(ts_bytes)
            if self._ts_rec_file is not None:
                self._ts_rec_file.write(ts_bytes)
            self.decoder.feed_ts(ts_bytes)

    def _rx_tcp_loop(self):
        buf = bytearray()
        while not self._rx_stop.is_set():
            sock = self._rx_sock
            if sock is None:
                break
            try:
                data = sock.recv(65536)
            except socket.timeout:
                for block in self.assembler.drain():
                    self._deliver_block(*block)
                continue
            except OSError:
                break
            if not data:
                break
            buf.extend(data)
            while len(buf) >= 2:
                flen = struct.unpack_from('!H', buf, 0)[0]
                if len(buf) < 2 + flen:
                    break
                psdu = bytes(buf[2:2 + flen])
                del buf[:2 + flen]
                self.rx_psdu_packets += 1
                now = time.monotonic()
                if self._last_rx_at is not None:
                    self._max_rx_gap = max(self._max_rx_gap, now - self._last_rx_at)
                self._last_rx_at = now
                if self.capture_iq and not self.hw_setup:
                    now_iq = time.monotonic()
                    if now_iq - self._last_rx_iq_ts >= 0.20:
                        self._last_rx_iq_ts = now_iq
                        wf_lb, _, _ = _synthesize_burst_c64(psdu[:32], rate_mbps=self.rate_mbps, n_data_syms=8)
                        rng_lb = np.random.default_rng(self.rx_psdu_packets & 0xFFFF)
                        g0 = 10.0 ** (-max(0.0, self.rx0_fade_db) / 20.0)
                        pad0 = np.zeros(32, dtype=np.complex64)
                        sig0 = np.concatenate([pad0, wf_lb * 0.24 * g0])
                        sig1 = np.concatenate([pad0, wf_lb * 0.24])
                        noise0 = 0.008 * (rng_lb.standard_normal(len(sig0)) + 1j * rng_lb.standard_normal(len(sig0)))
                        noise1 = 0.008 * (rng_lb.standard_normal(len(sig1)) + 1j * rng_lb.standard_normal(len(sig1)))
                        snap = analyze_2r2t_iq_snapshot(
                            (sig0 + noise0).astype(np.complex64),
                            (sig1 + noise1).astype(np.complex64),
                            rate_mbps=self.rate_mbps,
                            mimo_mode=self.mimo_mode,
                        )
                        with self._iq_lock:
                            self._rx_iq_snap = snap
                            if snap.get('burst_locked'):
                                self._last_locked_rx_iq = snap
                res = self.assembler.feed(psdu)
                if res is not None:
                    self._deliver_block(*res)
                for block in self.assembler.drain():
                    self._deliver_block(*block)

    def _telemetry_loop(self):
        while not self.stop_ev.wait(0.8):
            if self.hw is not None:
                try:
                    t = self.hw.read_live_telemetry()
                    with self._telem_lock:
                        self.live_telem = t
                except Exception:
                    pass

    def _rx_iq_probe_loop(self):
        """Lightweight passive 4-channel (2R2T) IIO capture feeding live I/Q and C1..C4 constellations."""
        iio = link.get_libiio().lib
        ctx = None
        buf = None
        n_samp = 32768
        try:
            ctx = iio.iio_create_network_context(self.rx_ip.encode())
            if not ctx:
                return
            iio.iio_context_set_timeout(ctx, 2500)
            rx_dev = iio.iio_context_find_device(ctx, b'cf-ad9361-lpc')
            if not rx_dev:
                return
            # Always keep all 4 channels (voltage0..voltage3) enabled for full 2R2T capture (step=8 B)
            for ch_name in (b'voltage0', b'voltage1', b'voltage2', b'voltage3'):
                ch = iio.iio_device_find_channel(rx_dev, ch_name, False)
                if not ch:
                    return
                iio.iio_channel_enable(ch)
            iio.iio_device_set_kernel_buffers_count(rx_dev, 2)
            buf = iio.iio_device_create_buffer(rx_dev, n_samp, False)
            if not buf or iio.iio_buffer_step(buf) != 8:
                return

            while not self.stop_ev.is_set():
                best_snap = None
                last_rc = -1
                for idx_buf in range(7):
                    if self.stop_ev.is_set():
                        break
                    last_rc = iio.iio_buffer_refill(buf)
                    if last_rc <= 0:
                        break
                    # Flush the first 1 stale queued kernel buffer before running burst detection
                    if idx_buf == 0:
                        continue
                    start_ptr = iio.iio_buffer_start(buf)
                    if not start_ptr:
                        break
                    raw = np.frombuffer(ctypes.string_at(start_ptr, int(last_rc)), dtype='<i2').reshape(-1, 4)
                    r0 = (raw[:, 0].astype(np.float32) + 1j * raw[:, 1].astype(np.float32)) / 2048.0
                    r1 = (raw[:, 2].astype(np.float32) + 1j * raw[:, 3].astype(np.float32)) / 2048.0
                    cand = analyze_2r2t_iq_snapshot(
                        r0, r1, rate_mbps=self.rate_mbps, mimo_mode=self.mimo_mode
                    )
                    best_snap = cand
                    if cand.get('burst_locked'):
                        break
                if self.stop_ev.is_set():
                    break
                if last_rc > 0 and best_snap is not None:
                    with self._iq_lock:
                        self._rx_iq_snap = best_snap
                        if best_snap.get('burst_locked'):
                            self._last_locked_rx_iq = best_snap
                self.stop_ev.wait(0.20)
        except Exception:
            pass
        finally:
            if buf:
                try:
                    iio.iio_buffer_destroy(buf)
                except Exception:
                    pass
            if ctx:
                try:
                    iio.iio_context_destroy(ctx)
                except Exception:
                    pass

    def get_iq_snapshots(self) -> tuple[dict | None, dict | None]:
        with self._iq_lock:
            return self._rx_iq_snap, self._tx_iq_snap

    def snapshot_metrics(self) -> dict:
        elapsed = max(0.01, (self._rx_end or time.monotonic()) - self.start_ts)
        with self._telem_lock:
            telem = dict(self.live_telem)
        asm = self.assembler.get_stage_snapshot()
        end = self._rx_end or time.monotonic()
        gap = max(self._max_rx_gap, end - self._last_rx_at if self._last_rx_at else 0)
        with self._latency_lock:
            p95 = round(float(np.percentile(self._latencies, 95)), 2) if self._latencies else None
            peak = round(self._max_block_ms, 2) if self._latencies else None
        out = {
            'target_range_profile': '1km_narrowband_mrc',
            'role': self.role,
            'codec': self.codec,
            'width': self.width,
            'height': self.height,
            'target_fps': self.fps,
            'bitrate_kbps': self.bitrate_kbps,
            'k_chunks': self.k_chunks,
            'm_parity': self.m_parity,
            'tx_ip': self.tx_ip,
            'rx_ip': self.rx_ip,
            'freq_hz': self.freq_hz,
            'tx_atten_db': self.tx_atten_db,
            'rx_gain_db': self.rx_gain_db,
            'mimo_mode': self.mimo_mode,
            'polar_cfr': self.polar_cfr,
            'polar_clip_thresh': self.polar_clip_thresh,
            'pwr_floor': self.pwr_floor,
            'duration_s': round(elapsed, 3),
            'link_metrics': self.link_metrics,
            'tx_blocks': self.tx_blocks,
            'tx_packets': self.tx_packets,
            'tx_complete_blocks': self.tx_complete_blocks,
            'tx_send_errors': self.tx_send_errors,
            'tx_max_queue_ms': round(self.tx_max_queue_ms, 2),
            'tx_padded_bytes': self.tx_padded_bytes,
            'video_source': (Path(self.video_path).name if os.path.isfile(self.video_path)
                             else 'testsrc') if self.encoder else None,
            'max_rx_gap_s': round(gap, 4),
            'max_frame_gap_s': round(max(self.decoder.max_frame_gap_s,
                                         end - self.decoder.last_ts if self.decoder.last_ts else 0), 4),
            'block_latency_p95_ms': p95,
            'block_latency_max_ms': peak,
            'tx_ts_bytes': self.tx_ts_bytes,
            'rx_psdu_packets': self.rx_psdu_packets,
            'rx_ts_bytes': self.rx_ts_bytes,
            'rx_goodput_kbps': round((self.rx_ts_bytes * 8.0) / elapsed / 1000.0, 2),
            'rx_frames_decoded': self.decoder.frames_decoded,
            'rx_fps_avg': round(self.decoder.frames_decoded / elapsed, 2),
            'rx_fps_live': round(self.decoder.fps_estimate(), 2),
            'fec': {
                'blocks_ok': asm['blocks_ok'],
                'blocks_fec_recovered': asm['blocks_fec_recovered'],
                'fec_chunks_recovered': asm['fec_chunks_recovered'],
                'blocks_crc_err': asm['blocks_crc_err'],
                'blocks_dropped': asm['blocks_dropped'],
                'blocks_missing': asm['blocks_missing'],
                'partial_tail': asm['partial_tail'],
                'pending_blocks': asm['pending_blocks'],
                'data_pkts_rx': asm['data_pkts_rx'],
                'fec_pkts_rx': asm['fec_pkts_rx'],
            },
            'hw_live': telem,
        }
        if self.mp4_saved:
            out['out_mp4'] = self.mp4_saved
        with self._iq_lock:
            iq_s = self._last_locked_rx_iq or self._rx_iq_snap
        if iq_s is not None:
            out['rx_iq_probe'] = {
                'burst_locked': bool(iq_s.get('burst_locked', False)),
                'mod_name': iq_s.get('mod_name', ''),
                'evm_pct': iq_s.get('evm_pct'),
                'evm_db': iq_s.get('evm_db'),
                'snr_db': iq_s.get('snr_db'),
                'rms0_dbfs': iq_s.get('rms0_dbfs'),
                'rms1_dbfs': iq_s.get('rms1_dbfs'),
                'papr0_db': iq_s.get('papr0_db'),
            }
        if self.hw is not None:
            if self.role in ('both', 'rx'):
                out['rx_gain_calibration'] = {
                    'rx1_whiten': self.hw.rx1_whiten,
                    'rx0_fade_db': self.hw.rx0_fade_db,
                    'rx0_gain_actual_db': self.hw.rx0_gain_actual_db,
                    'rx1_gain_actual_db': self.hw.rx1_gain_actual_db,
                    'idle_noise_imbalance_db': self.hw.idle_noise_imbalance_db,
                }
                out['hw_rx_daemon'] = self.hw.rx_daemon_json
            if self.role in ('both', 'tx'):
                out['hw_tx_daemon'] = self.hw.tx_daemon_json
            out['cleanup_errors'] = list(self.hw.cleanup_errors)
        return out

    def record_history_point(self, min_interval_s: float = 0.0) -> list[dict]:
        """Append a rolling telemetry sample for UI trend scopes and return current history."""
        now = time.monotonic()
        with self._history_lock:
            if min_interval_s > 0.0 and (now - self._last_hist_ts) < min_interval_s:
                return list(self._history)
            self._last_hist_ts = now
            with self._telem_lock:
                hw = dict(self.live_telem)
            elapsed = max(0.01, now - self.start_ts) if self.start_ts > 0 else 0.01
            pt = {
                't': round(elapsed, 2),
                'goodput_kbps': round((self.rx_ts_bytes * 8.0) / elapsed / 1000.0, 2),
                'tx_kbps': round((self.tx_ts_bytes * 8.0) / elapsed / 1000.0, 2),
                'fps': round(self.decoder.fps_estimate(), 2),
                'mrc_db': float(hw.get('mrc_gain_db', 0.0)),
                'rx0_dbfs': float(hw.get('rx0_dbfs', -120.0)),
                'rx1_dbfs': float(hw.get('rx1_dbfs', -120.0)),
                'cfo_khz': round(float(hw.get('cfo_hz', 0.0)) / 1000.0, 2),
                'sfo_ppm': float(hw.get('sfo_ppm_est', 0.0)),
                'fec_rec': int(self.assembler.fec_chunks_recovered),
            }
            self._history.append(pt)
            return list(self._history)

    def stop(self):
        self.stop_ev.set()
        if self._rx_end is None:
            self._rx_end = time.monotonic()
        if self.encoder is not None:
            self.encoder.close()
        # Keep receiving briefly after the producer stops. A partially sent
        # final block is not a radio loss.
        if self.role == 'both' and self._rx_sock is not None:
            deadline = time.monotonic() + 0.35
            while (self.assembler.blocks_ok < self.tx_complete_blocks and
                   time.monotonic() < deadline):
                time.sleep(0.01)
        self._rx_stop.set()
        for sock_attr in ('_tx_sock', '_rx_sock'):
            s = getattr(self, sock_attr)
            if s is not None:
                setattr(self, sock_attr, None)
                try:
                    s.close()
                except Exception:
                    pass
        for t in self._threads:
            t.join(timeout=1.5)
        self._threads.clear()
        expected = self.tx_complete_blocks if self.role == 'both' else None
        for block in self.assembler.drain(final=True, expected=expected):
            self._deliver_block(*block)
        self.decoder.close()

        if self._ts_rec_file is not None:
            try:
                self._ts_rec_file.flush()
                self._ts_rec_file.close()
            except Exception:
                pass
            self._ts_rec_file = None
        if self._ts_rec_path:
            try:
                if self.out_mp4 and os.path.isfile(self._ts_rec_path) and os.path.getsize(self._ts_rec_path) > 0 and shutil.which('ffmpeg'):
                    mp4_p = Path(self.out_mp4)
                    mp4_p.parent.mkdir(parents=True, exist_ok=True)
                    subprocess.run(
                        [
                            'ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
                            '-f', 'mpegts', '-i', self._ts_rec_path,
                            '-c', 'copy', '-movflags', '+faststart', str(mp4_p),
                        ],
                        check=False,
                    )
                    if mp4_p.is_file() and mp4_p.stat().st_size > 0:
                        self.mp4_saved = str(mp4_p)
            finally:
                try:
                    os.unlink(self._ts_rec_path)
                except OSError:
                    pass
                self._ts_rec_path = ''

        if self.hw is not None:
            try:
                final_t = self.hw.read_live_telemetry()
                with self._telem_lock:
                    if final_t:
                        self.live_telem = final_t
            except Exception:
                pass
            self.hw.stop()


def _ensure_gui_display_env() -> bool:
    """Ensure Wayland/X11 env vars are populated on Linux desktop hosts (including inside tmux)."""
    if os.environ.get('OFDM_GUI_OFFSCREEN') == '1':
        os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
        return True
    if sys.platform == 'darwin':
        return True
    if sys.platform.startswith('linux'):
        if not (os.environ.get('WAYLAND_DISPLAY') or os.environ.get('DISPLAY')):
            xdg_dir = Path(os.environ.get('XDG_RUNTIME_DIR') or f'/run/user/{os.getuid()}')
            if xdg_dir.is_dir():
                socks = []
                for p in sorted(xdg_dir.iterdir()):
                    name = p.name
                    if not name.startswith('wayland-') or name.endswith('.lock'):
                        continue
                    if not name[len('wayland-'):].isdigit():
                        continue
                    try:
                        if stat.S_ISSOCK(p.stat().st_mode):
                            socks.append(name)
                    except OSError:
                        pass
                if socks:
                    os.environ['XDG_RUNTIME_DIR'] = str(xdg_dir)
                    os.environ['WAYLAND_DISPLAY'] = socks[0]

            for disp, x_sock in ((':1', Path('/tmp/.X11-unix/X1')), (':0', Path('/tmp/.X11-unix/X0'))):
                if os.environ.get('DISPLAY'):
                    break
                try:
                    if x_sock.exists() and stat.S_ISSOCK(x_sock.stat().st_mode):
                        os.environ['DISPLAY'] = disp
                except OSError:
                    pass

        if os.environ.get('WAYLAND_DISPLAY'):
            if os.environ.get('QT_QPA_PLATFORM', '') in ('', 'offscreen'):
                os.environ['QT_QPA_PLATFORM'] = 'wayland'
        elif os.environ.get('DISPLAY'):
            if os.environ.get('QT_QPA_PLATFORM', '') in ('', 'offscreen'):
                os.environ['QT_QPA_PLATFORM'] = 'xcb'

    return bool(os.environ.get('DISPLAY') or os.environ.get('WAYLAND_DISPLAY'))


def _run_gui(
    eng: LongRangeVideoEngine,
    duration: float | None = None,
    quiet: bool = False,
    engine_factory=None,
    autostart: bool = True,
) -> LongRangeVideoEngine:
    import ofdm_lr_stage_ui

    return ofdm_lr_stage_ui.run_stage_gui(
        eng=eng,
        duration=duration,
        quiet=quiet,
        engine_factory=engine_factory,
        autostart=autostart,
        format_cli_status=_format_cli_status,
        startup_banner=_startup_banner,
    )


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description='1 km Long-Range OFDM Live Video (H.264/H.265 + GF(256) + 1x2 MRC)')
    p.add_argument('--role', choices=['both', 'rx', 'tx'], default='both', help='Node role: both (default), rx (.200), or tx (.201)')
    p.add_argument('--tx-ip', '--tx-uri', dest='tx_ip', default=link.DEFAULT_TX_IP, help='TX PlutoSky IP (or ip:<ip>)')
    p.add_argument('--rx-ip', '--rx-uri', dest='rx_ip', default=link.DEFAULT_RX_IP, help='RX PlutoSky IP (or ip:<ip>)')
    p.add_argument('--board-ip', '--ip', dest='board_ip', default='', help='Shorthand board IP when --role is rx or tx')
    p.add_argument('--codec', choices=['h264', 'h265', 'hevc'], default='h264')
    p.add_argument('--sample-rate', type=int, default=5_000_000, help='AD9361 sample rate in Hz (default 5000000)')
    p.add_argument('--freq', type=float, default=2.495e9, help='RF center frequency in Hz')
    p.add_argument('--rate', type=int, default=12, choices=sorted(phy.RATE_PARAMETERS.keys()),
                   help='IEEE 802.11a L-SIG rate code at 20M ref (12=QPSK 1/2 -> 3.0 Mbps @ 5M)')
    p.add_argument('--tx-atten', type=float, default=35.0, help='TX attenuation in dB (default 35.0 -> ~100 dB total path loss)')
    p.add_argument('--rx-gain', type=float, default=55.0, help='RX ch0+ch1 hardware gain in dB (default 55.0)')
    p.add_argument('--gain-mode', default='manual', choices=['manual', 'slow_attack', 'fast_attack'])
    p.add_argument('--mimo-mode', default='mrc', choices=['mrc', 'siso', 'alamouti'])
    p.add_argument('--tx-branch', default='both', choices=['both', 'tx0', 'tx1'],
                   help='Active TX branch(es) in alamouti mode (both, tx0, tx1)')
    p.add_argument('--no-rx1-whiten', action='store_true', help='Disable idle ch0/ch1 noise-floor whitening on RX2A')
    p.add_argument('--rx0-fade-db', type=float, default=0.0, help='Emulate primary-antenna fade by attenuating RX0 gain (dB)')
    p.add_argument('--no-polar-cfr', action='store_true', help='Disable TX Polar CORDIC CFR')
    p.add_argument('--polar-clip-thresh', type=lambda x: int(x, 0), default=0x00004800)
    p.add_argument('--pwr-floor', type=int, default=16, help='0x54[31:16] STF/sync pwr_floor (default 16)')
    p.add_argument('--video', default=DEFAULT_VIDEO)
    p.add_argument('--width', type=int, default=1280)
    p.add_argument('--height', type=int, default=720)
    p.add_argument('--fps', type=float, default=15.0)
    p.add_argument('--bitrate-kbps', type=int, default=0, help='0 = auto (275 at 0.75 Mbps, otherwise 500 @ >=5M or 350 @ <5M)')
    p.add_argument('--k-chunks', type=int, default=6)
    p.add_argument('--m-parity', type=int, default=3)
    p.add_argument('--tx-udp-port', type=int, default=9001)
    p.add_argument('--rx-tcp-port', type=int, default=9901)
    p.add_argument('--no-hw-setup', action='store_true', help='Loopback/offline mode: use 127.0.0.1 without boards')
    p.add_argument('--no-auto-load', action='store_true', help='Do not auto-reload FPGA bitstreams via SSH')
    p.add_argument('--gui', action='store_true', help='Force PyQt5 GUI mode when a display is available')
    p.add_argument('--no-autostart', action='store_true', help='Open GUI idle without auto-starting hardware link')
    p.add_argument('--headless', action='store_true')
    p.add_argument('--ansi-video', action='store_true', help='Render live 24-bit ANSI half-block video in SSH terminal')
    p.add_argument('--quiet', action='store_true', help='Suppress live stderr CLI status updates')
    p.add_argument('--duration', type=float, default=None,
                   help='Run duration in seconds (default: unlimited in GUI and split rx/tx; 15s in headless both mode; 0 = unlimited)')
    p.add_argument('--out-json', default='')
    p.add_argument('--out-png', default='')
    p.add_argument('--out-mp4', default='', help='Save remuxed MP4 video (RX/both modes)')
    return p


def _format_cli_status(eng: LongRangeVideoEngine) -> str:
    m = eng.snapshot_metrics()
    hw = m.get('hw_live', {})
    fec = m['fec']
    el = m['duration_s']
    phy_mbps = m['link_metrics']['effective_phy_mbps']
    if eng.role == 'tx':
        tx_kbps = round((m['tx_ts_bytes'] * 8.0) / max(0.01, el) / 1000.0, 1)
        return (
            f"[TX {eng.tx_ip} {el:5.1f}s] PHY={phy_mbps}Mbps | blks={m['tx_blocks']} pkts={m['tx_packets']} "
            f"({tx_kbps:.1f}kbps) | hw_done={hw.get('tx_pkt_done_cnt', 0)} cfr_clips={hw.get('tx_clip_cnt', 0)}"
        )
    prefix = f"RX {eng.rx_ip}" if eng.role == 'rx' else f"LR {eng.tx_ip}->{eng.rx_ip}"
    return (
        f"[{prefix} {el:5.1f}s] frames={m['rx_frames_decoded']} ({m['rx_fps_live']:.1f}fps) | "
        f"pkts={m['rx_psdu_packets']} blks={fec['blocks_ok']} fec_rec={fec['blocks_fec_recovered']} "
        f"drop={fec['blocks_dropped']} | mrc=+{hw.get('mrc_gain_db', 0.0):.2f}dB "
        f"sfo={hw.get('sfo_ppm_est', 0.0):+.2f}ppm rx0={hw.get('rx0_pwr_avg', 0)} rx1={hw.get('rx1_pwr_avg', 0)}"
    )


def _startup_banner(eng: LongRangeVideoEngine) -> str:
    sr_msps = eng.sample_rate / 1e6
    freq_mhz = eng.freq_hz / 1e6
    if eng.role == 'rx':
        return (
            f"[RX {eng.rx_ip}] Ready (ofdm_rx_mimo 0x{VERSION_OFDM_RX_MIMO:08X}, {sr_msps:.1f} MSPS, "
            f"{freq_mhz:.1f} MHz, gain={eng.rx_gain_db:.1f} dB, mode={eng.mimo_mode.upper()}) -- waiting for TX..."
        )
    if eng.role == 'tx':
        cfr = 'ON' if eng.polar_cfr else 'OFF'
        return (
            f"[TX {eng.tx_ip}] Streaming {eng.codec.upper()} (ofdm_trx_siso 0x{VERSION_OFDM_TRX_SISO:08X}, "
            f"{sr_msps:.1f} MSPS, {freq_mhz:.1f} MHz, atten={eng.tx_atten_db:.1f} dB, Polar CFR={cfr})"
        )
    return (
        f"[LR {eng.tx_ip}->{eng.rx_ip}] Streaming {eng.codec.upper()} ({sr_msps:.1f} MSPS, {freq_mhz:.1f} MHz, "
        f"atten={eng.tx_atten_db:.1f} dB, gain={eng.rx_gain_db:.1f} dB, mode={eng.mimo_mode.upper()})"
    )


def _run_cli(eng: LongRangeVideoEngine, duration: float, ansi_video: bool, quiet: bool):
    def _on_sig(_sig, _frame):
        eng.stop_ev.set()

    prev_term = signal.signal(signal.SIGTERM, _on_sig)
    prev_int = signal.signal(signal.SIGINT, _on_sig)
    prev_hup = signal.signal(signal.SIGHUP, _on_sig) if hasattr(signal, 'SIGHUP') else None
    cleared_screen = False
    last_ansi_idx = -1
    last_ansi_ts = 0.0
    last_log_ts = 0.0
    try:
        eng.start()
        if not quiet and not ansi_video:
            sys.stderr.write(_startup_banner(eng) + '\n')
            sys.stderr.flush()
        t_end = (time.monotonic() + float(duration)) if float(duration) > 0.0 else None
        while not eng.stop_ev.is_set():
            now = time.monotonic()
            if t_end is not None and now >= t_end:
                break
            if ansi_video and eng.role in ('both', 'rx') and not quiet and (now - last_ansi_ts) >= 0.12:
                with eng.decoder._frame_lock:
                    idx = eng.decoder.frames_decoded
                    rgb = eng.decoder.last_rgb if idx != last_ansi_idx else None
                if rgb is not None:
                    last_ansi_idx = idx
                    last_ansi_ts = now
                    tsize = shutil.get_terminal_size((80, 26))
                    cols = max(40, min(120, tsize.columns - 2))
                    rows = max(12, min(28, tsize.lines - 5))
                    art = render_ansi_halfblock_frame(rgb, eng.width, eng.height, cols=cols, rows=rows)
                    if not cleared_screen:
                        sys.stderr.write('\x1b[2J\x1b[H')
                        cleared_screen = True
                    else:
                        sys.stderr.write('\x1b[H')
                    sys.stderr.write(art + '\n' + _format_cli_status(eng) + '\x1b[K\n')
                    sys.stderr.flush()
                    last_log_ts = now
            if not quiet and (now - last_log_ts) >= 1.0:
                last_log_ts = now
                sys.stderr.write(_format_cli_status(eng) + '\n')
                sys.stderr.flush()
            time.sleep(0.08)
    except KeyboardInterrupt:
        pass
    finally:
        if prev_hup is not None:
            signal.signal(signal.SIGHUP, prev_hup)
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)
        eng.stop()


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    if args.board_ip:
        if args.role == 'rx':
            args.rx_ip = args.board_ip
        elif args.role == 'tx':
            args.tx_ip = args.board_ip
        else:
            raise SystemExit('error: use --tx-ip and --rx-ip when --role=both')
    bitrate = args.bitrate_kbps if args.bitrate_kbps > 0 else auto_bitrate_kbps(
        args.rate, args.sample_rate, 500 if args.sample_rate >= 5_000_000 else 350)

    if args.headless or args.ansi_video:
        use_cli = True
        has_display = False
    else:
        has_display = _ensure_gui_display_env()
        use_cli = not has_display
        if use_cli and not args.quiet:
            sys.stderr.write('[CLI] No DISPLAY/WAYLAND_DISPLAY detected; running in headless CLI mode.\n')
            sys.stderr.flush()

    def _make_engine(
        tx_atten_db: float | None = None,
        rx_gain_db: float | None = None,
        mimo_mode: str | None = None,
        polar_cfr: bool | None = None,
        rx0_fade_db: float | None = None,
    ) -> LongRangeVideoEngine:
        return LongRangeVideoEngine(
            role=args.role,
            tx_ip=args.tx_ip,
            rx_ip=args.rx_ip,
            codec=args.codec,
            sample_rate=args.sample_rate,
            freq_hz=args.freq,
            rate_mbps=args.rate,
            tx_atten_db=args.tx_atten if tx_atten_db is None else tx_atten_db,
            rx_gain_db=args.rx_gain if rx_gain_db is None else rx_gain_db,
            gain_mode=args.gain_mode,
            mimo_mode=args.mimo_mode if mimo_mode is None else mimo_mode,
            polar_cfr=(not args.no_polar_cfr) if polar_cfr is None else polar_cfr,
            polar_clip_thresh=args.polar_clip_thresh,
            pwr_floor=args.pwr_floor,
            video_path=args.video,
            width=args.width,
            height=args.height,
            fps=args.fps,
            bitrate_kbps=bitrate,
            k_chunks=args.k_chunks,
            m_parity=args.m_parity,
            tx_udp_port=args.tx_udp_port,
            rx_tcp_port=args.rx_tcp_port,
            tx_host='127.0.0.1' if args.no_hw_setup else None,
            rx_tcp_host='127.0.0.1' if args.no_hw_setup else None,
            hw_setup=not args.no_hw_setup,
            auto_load_bitstream=not args.no_auto_load,
            rx1_whiten=not args.no_rx1_whiten,
            rx0_fade_db=args.rx0_fade_db if rx0_fade_db is None else rx0_fade_db,
            out_mp4=args.out_mp4,
            tx_preview=(not use_cli and args.role == 'tx'),
            capture_iq=(not use_cli),
            tx_branch=args.tx_branch,
        )

    eng = _make_engine()

    if args.duration is not None:
        eff_duration = float(args.duration)
    elif use_cli:
        eff_duration = 0.0 if (args.role != 'both' or args.ansi_video) else 15.0
    else:
        eff_duration = 0.0

    if use_cli:
        _run_cli(eng, duration=eff_duration, ansi_video=args.ansi_video, quiet=args.quiet)
    else:
        final_eng = _run_gui(
            eng,
            duration=eff_duration if eff_duration > 0 else None,
            quiet=args.quiet,
            engine_factory=_make_engine,
            autostart=not args.no_autostart,
        )
        if final_eng is not None and isinstance(getattr(final_eng, 'role', None), str):
            eng = final_eng

    if args.out_png and eng.role in ('both', 'rx'):
        eng.decoder.save_last_png(args.out_png)
    metrics = eng.snapshot_metrics()
    if args.out_json:
        out_p = Path(args.out_json)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(metrics, indent=2) + '\n')
    if use_cli or args.out_json:
        print(json.dumps(metrics, indent=2))


if __name__ == '__main__':
    main()
