#!/usr/bin/env python3
"""Host-side MIMO-OFDM helper & IEEE 802.11a 1x2 MRC / 2x2 Alamouti reference.

Targets the Phase D3 FPGA profile `ofdm_rx_mimo` (VERSION = 0x00050103) on
dual-channel PlutoSky AD9361 hardware (ch0 + ch1) and mirrors the validated
Octave reference math in `projects/ofdm-link/sim/octave/ofdm_mimo_2x2.m`.

All heavyweight native bindings (`ofdm_phy_host` C99 codec and `libiio`) are
loaded lazily so importing this module works even without gcc or libiio.
"""
import ctypes
import ctypes.util
import math
import sys
import threading
import zlib
from pathlib import Path

import numpy as np

# ---------------------------------------------------------------------------
# Phase D3 CSR map (base 0x43C0_0000, matching rtl/ofdm_mimo/ofdm_mimo_csr.v)
# ---------------------------------------------------------------------------
VERSION_OFDM_RX_MIMO = 0x00050103

ADDR_ID              = 0x00
ADDR_VERSION         = 0x04
ADDR_SCRATCH         = 0x08
ADDR_CTRL            = 0x0C
ADDR_STAT_CTRL       = 0x18
ADDR_OFDM_CTRL       = 0x50
ADDR_OFDM_THRESH     = 0x54
ADDR_OFDM_FRAME_CFG  = 0x58
ADDR_LSIG_CNT        = 0x74
ADDR_FCS_OK_CNT      = 0x78
ADDR_FCS_BAD_CNT     = 0x7C
ADDR_LAST_SIG        = 0x80
ADDR_PKT_FIFO_STATUS = 0x84
ADDR_SFO_STATUS      = 0x88
ADDR_OFDM_MIMO_CTRL  = 0xA0
ADDR_OFDM_RX1_PWR    = 0xA4
ADDR_OFDM_MIMO_SNR   = 0xA8
ADDR_RX1_IQ_GAIN_PHS = 0xAC
ADDR_RX1_IQ_GAIN_Q   = 0xB0
ADDR_MAILBOX_BASE    = 0x800

OFDM_CTRL_RESEARCH_256QAM_BIT = 1 << 12

MIMO_MODE_SISO     = 0
MIMO_MODE_MRC_1X2  = 1
MIMO_MODE_ALAMOUTI = 2

_OTA_DIR = Path(__file__).resolve().parents[1] / 'ofdm-ota'

_PHY_MOD = None
_PHY_LOCK = threading.Lock()
_IIO = None
_IIO_LOCK = threading.Lock()


def _get_phy():
    """Lazily import ofdm_phy_host (does not compile C codec until called)."""
    global _PHY_MOD
    with _PHY_LOCK:
        if _PHY_MOD is None:
            if str(_OTA_DIR) not in sys.path:
                sys.path.insert(0, str(_OTA_DIR))
            import ofdm_phy_host as phy
            _PHY_MOD = phy
        return _PHY_MOD


def _load_libiio():
    """Lazily load system libiio via ctypes."""
    global _IIO
    with _IIO_LOCK:
        if _IIO is None:
            libname = ctypes.util.find_library('iio')
            if not libname:
                raise RuntimeError('libiio shared library not found on system')
            _IIO = ctypes.CDLL(libname)
        return _IIO


# ---------------------------------------------------------------------------
# CSR encode / decode helpers
# ---------------------------------------------------------------------------

def encode_mimo_ctrl(
    mimo_mode: int = MIMO_MODE_MRC_1X2,
    rx1_dc_en: bool = False,
    rx1_iq_en: bool = False,
) -> int:
    """Encode 0xA0 OFDM_MIMO_CTRL register value."""
    if mimo_mode not in (MIMO_MODE_SISO, MIMO_MODE_MRC_1X2, MIMO_MODE_ALAMOUTI):
        raise ValueError(f'Invalid mimo_mode {mimo_mode}; expected 0, 1, or 2')
    return (int(mimo_mode) & 0x3) | ((1 if rx1_dc_en else 0) << 2) | ((1 if rx1_iq_en else 0) << 3)


def decode_mimo_snr_status(reg_val: int) -> dict:
    """Decode 0xA8 OFDM_MIMO_SNR_STATUS = {last_mrc_gain_q8[31:16], ch1_h_pwr_avg[15:0]}."""
    gain_q8 = (int(reg_val) >> 16) & 0xFFFF
    ch1_h_pwr = int(reg_val) & 0xFFFF
    gain_lin = gain_q8 / 256.0
    gain_db = 10.0 * math.log10(gain_lin) if gain_lin > 0.0 else float('-inf')
    return {
        'mrc_gain_q8': gain_q8,
        'mrc_gain_linear': gain_lin,
        'mrc_gain_db': gain_db,
        'ch1_h_pwr_avg': ch1_h_pwr,
    }


def decode_pkt_fifo_status(reg_val: int) -> dict:
    """Decode 0x84 OFDM_PKT_FIFO_STATUS."""
    v = int(reg_val)
    return {
        'fcs_ok': bool((v >> 31) & 1),
        'he_flag': bool((v >> 30) & 1),
        'rate_code': (v >> 24) & 0xF,
        'overflow': bool((v >> 23) & 1),
        'pkt_avail': (v >> 20) & 0x7,
        'psdu_len': v & 0xFFF,
    }


# ---------------------------------------------------------------------------
# Baseband MIMO TX synthesis & RX reference combiners (mirrors ofdm_mimo_2x2.m)
# ---------------------------------------------------------------------------

def build_tx_1x2(
    payload_bytes: bytes,
    rate: int = 24,
    with_fcs: bool = True,
    scrambler_seed: int = 0b1011101,
    pad_samples: int = 0,
    peak_lsb: float = 1400.0,
):
    """Synthesize standard 1-TX IEEE 802.11a/g waveform for 1x2 MRC reception."""
    phy = _get_phy()
    return phy.build_frame(
        payload_bytes,
        rate=rate,
        with_fcs=with_fcs,
        scrambler_seed=scrambler_seed,
        pad_samples=pad_samples,
        peak_lsb=peak_lsb,
    )


def _ifft_cp(freq_vec: np.ndarray) -> np.ndarray:
    td = np.fft.ifft(freq_vec, 64).astype(np.complex64)
    return np.concatenate([td[48:64], td]).astype(np.complex64)


def build_tx_2x2_alamouti(
    payload_bytes: bytes,
    rate: int = 24,
    with_fcs: bool = True,
    scrambler_seed: int = 0b1011101,
    pad_samples: int = 0,
    peak_lsb: float = 1400.0,
    tx_power_norm: bool = True,
):
    """Synthesize 2x2 Alamouti STBC waveforms (tx0, tx1) matching ofdm_mimo_2x2.m.

    Layout per chain:
      - STF (160 smp): tx1 uses 4-sample cyclic shift [stf[4:], stf[:4]]
      - Orthogonal 2-TX LTF (176 smp): [gi2(32), L, gi1(16), L] vs [gi2(32), L, -gi1(16), -L]
      - Alamouti L-SIG pair (160 smp): [F_sig, -conj(F_sig)] vs [F_sig, conj(F_sig)]
      - Alamouti DATA pairs: [F0, -conj(F1)] vs [F1, conj(F0)]

    Returns (tx0_c64, tx1_c64, tx0_i16, tx1_i16, n_data_syms_tx, psdu_len).
    """
    phy = _get_phy()
    if rate not in phy.RATE_PARAMETERS:
        raise ValueError(f'Unsupported rate {rate}; expected one of {phy.ALL_RATES}')

    psdu = bytes(payload_bytes)
    if with_fcs:
        psdu = psdu + (zlib.crc32(psdu) & 0xFFFFFFFF).to_bytes(4, 'little')
    psdu_len = len(psdu)
    n_data_syms = phy.compute_n_data_syms(psdu_len, rate)

    clib = phy.get_clib()
    lsig_re = np.empty(48, dtype=np.float32)
    rc = clib.ofdm_encode_lsig(rate, psdu_len, lsig_re.ctypes.data_as(ctypes.POINTER(ctypes.c_float)))
    if rc != 0:
        raise ValueError(f'ofdm_encode_lsig failed for rate={rate}, psdu_len={psdu_len}')

    data_re = np.empty((n_data_syms, 48), dtype=np.float32)
    data_im = np.empty((n_data_syms, 48), dtype=np.float32)
    psdu_arr = np.frombuffer(psdu, dtype=np.uint8)
    n_out = clib.ofdm_encode_psdu(
        psdu_arr.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
        psdu_len,
        rate,
        scrambler_seed & 0x7F,
        data_re.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        data_im.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        n_data_syms,
    )
    if n_out != n_data_syms:
        raise RuntimeError(f'ofdm_encode_psdu returned {n_out}, expected {n_data_syms}')

    data_syms = (data_re + 1j * data_im).astype(np.complex64)
    n_data_syms_tx = 2 * ((n_data_syms + 1) // 2)
    if n_data_syms_tx > n_data_syms:
        data_syms = np.vstack([data_syms, np.zeros((1, 48), dtype=np.complex64)])

    # Orthogonal 2-TX preamble
    stf_tx0 = phy.STF_160
    stf_tx1 = np.concatenate([phy.STF_160[4:], phy.STF_160[:4]]).astype(np.complex64)

    lts64 = phy.LTS_64
    gi2 = lts64[32:64]
    gi1 = lts64[48:64]
    ltf_tx0 = np.concatenate([gi2, lts64, gi1, lts64]).astype(np.complex64)
    ltf_tx1 = np.concatenate([gi2, lts64, -gi1, -lts64]).astype(np.complex64)

    # Alamouti L-SIG pair
    f_sig = np.zeros(64, dtype=np.complex64)
    f_sig[phy.DATA_BINS] = lsig_re
    f_sig[phy.PILOT_BINS] = phy.PILOT_BASE * phy.POLARITY[0]
    tx0_sig = np.concatenate([_ifft_cp(f_sig), _ifft_cp(-np.conj(f_sig))])
    tx1_sig = np.concatenate([_ifft_cp(f_sig), _ifft_cp(np.conj(f_sig))])

    # Alamouti DATA pairs: [F0, -conj(F1); F1, conj(F0)]
    npairs = n_data_syms_tx // 2
    tx0_chunks = [stf_tx0, ltf_tx0, tx0_sig]
    tx1_chunks = [stf_tx1, ltf_tx1, tx1_sig]
    for m in range(npairs):
        sa = 2 * m
        sb = 2 * m + 1
        pol_a = phy.POLARITY[(sa + 1) % 127]
        pol_b = phy.POLARITY[(sb + 1) % 127]
        f0 = np.zeros(64, dtype=np.complex64)
        f1 = np.zeros(64, dtype=np.complex64)
        f0[phy.DATA_BINS] = data_syms[sa]
        f0[phy.PILOT_BINS] = phy.PILOT_BASE * pol_a
        f1[phy.DATA_BINS] = data_syms[sb]
        f1[phy.PILOT_BINS] = phy.PILOT_BASE * pol_b
        tx0_chunks.append(_ifft_cp(f0))
        tx0_chunks.append(_ifft_cp(-np.conj(f1)))
        tx1_chunks.append(_ifft_cp(f1))
        tx1_chunks.append(_ifft_cp(np.conj(f0)))

    scale = (1.0 / math.sqrt(2.0)) if tx_power_norm else 1.0
    tx0 = (scale * np.concatenate(tx0_chunks)).astype(np.complex64)
    tx1 = (scale * np.concatenate(tx1_chunks)).astype(np.complex64)

    pk = max(1e-12, float(max(np.max(np.abs(tx0.real)), np.max(np.abs(tx0.imag)),
                              np.max(np.abs(tx1.real)), np.max(np.abs(tx1.imag)))))
    lsb_scale = float(peak_lsb) / pk
    tx0_i16 = _pack_fixed_scale(tx0, lsb_scale, pad_samples)
    tx1_i16 = _pack_fixed_scale(tx1, lsb_scale, pad_samples)
    return tx0, tx1, tx0_i16, tx1_i16, n_data_syms_tx, psdu_len


def _pack_fixed_scale(wf: np.ndarray, scale: float, pad_samples: int) -> np.ndarray:
    i12 = np.clip(np.rint(wf.real * scale), -2047.0, 2047.0).astype(np.int16)
    q12 = np.clip(np.rint(wf.imag * scale), -2047.0, 2047.0).astype(np.int16)
    total = len(wf) + max(0, int(pad_samples))
    out = np.zeros((total, 2), dtype=np.int16)
    out[:len(wf), 0] = i12 << 4
    out[:len(wf), 1] = q12 << 4
    return out


def _estimate_fine_cfo_hz(ltf_seg: np.ndarray, lag: int = 64, fs: float = 20e6) -> float:
    corr = np.vdot(ltf_seg[:64], ltf_seg[lag:lag + 64])
    return float(np.angle(corr) / (2.0 * math.pi * lag) * fs)


def _repack_mrc_for_c99_decode(rx0: np.ndarray, rx1: np.ndarray, pre_ltf_samples: int = 160) -> np.ndarray:
    """Coherent 1x2 MRC TD/FD combining projected back onto time domain for C99 soft Viterbi."""
    phy = _get_phy()
    n = min(len(rx0), len(rx1))
    rx0 = np.asarray(rx0[:n], dtype=np.complex64)
    rx1 = np.asarray(rx1[:n], dtype=np.complex64)
    p0 = int(pre_ltf_samples)
    corr = (
        np.vdot(rx0[p0:p0 + 64], rx0[p0 + 64:p0 + 128]) +
        np.vdot(rx1[p0:p0 + 64], rx1[p0 + 64:p0 + 128])
    )
    cfo_hz = float(np.angle(corr) / (2.0 * math.pi * 64) * 20e6)
    t = np.arange(n, dtype=np.float64) / 20e6
    rot = np.exp(-1j * 2.0 * math.pi * cfo_hz * t).astype(np.complex64)
    r0 = rx0 * rot
    r1 = rx1 * rot
    h0 = 0.5 * (np.fft.fft(r0[pre_ltf_samples:pre_ltf_samples + 64])[phy.SUB_BINS] +
                np.fft.fft(r0[pre_ltf_samples + 64:pre_ltf_samples + 128])[phy.SUB_BINS]) * phy.LTS_REF_ARR
    h1 = 0.5 * (np.fft.fft(r1[pre_ltf_samples:pre_ltf_samples + 64])[phy.SUB_BINS] +
                np.fft.fft(r1[pre_ltf_samples + 64:pre_ltf_samples + 128])[phy.SUB_BINS]) * phy.LTS_REF_ARR
    denom = np.maximum(np.abs(h0) ** 2 + np.abs(h1) ** 2, 1e-12)

    out_chunks = [np.zeros(128, dtype=np.complex64), phy.LTF_160.astype(np.complex64)]
    pos = pre_ltf_samples + 128
    while pos + 80 <= n:
        y0 = np.fft.fft(r0[pos + 16:pos + 80])[phy.SUB_BINS]
        y1 = np.fft.fft(r1[pos + 16:pos + 80])[phy.SUB_BINS]
        x_hat = (np.conj(h0) * y0 + np.conj(h1) * y1) / denom
        f_full = np.zeros(64, dtype=np.complex64)
        f_full[phy.SUB_BINS] = x_hat
        td = np.fft.ifft(f_full, 64).astype(np.complex64)
        out_chunks.append(np.concatenate([td[48:64], td]))
        pos += 80
    return np.concatenate(out_chunks)


def decode_1x2_mrc(rx0: np.ndarray, rx1: np.ndarray, pre_ltf_samples: int = 160) -> dict:
    """Offline host reference 1x2 MRC decoder reusing the C99 soft Viterbi/FCS engine."""
    phy = _get_phy()
    combined = _repack_mrc_for_c99_decode(rx0, rx1, pre_ltf_samples=pre_ltf_samples)
    res = phy.decode_gated_frame(combined * 512.0, pre_ltf_samples=160, cfo_comp_done=True)
    return res


def decode_2x2_alamouti(rx0: np.ndarray, rx1: np.ndarray, pre_ltf_samples: int = 160) -> dict:
    """Offline host reference 2x2 Alamouti STBC decoder reusing the C99 soft Viterbi/FCS engine."""
    phy = _get_phy()
    n = min(len(rx0), len(rx1))
    r0 = np.asarray(rx0[:n], dtype=np.complex64)
    r1 = np.asarray(rx1[:n], dtype=np.complex64)
    if n < pre_ltf_samples + 144 + 160:
        return None
    # Orthogonal LTF T1 at [p0:p0+64], T2 at [p0+80:p0+144] (lag 80 due to 16-smp gi1)
    corr0 = np.vdot(r0[pre_ltf_samples:pre_ltf_samples + 64], r0[pre_ltf_samples + 80:pre_ltf_samples + 144])
    corr1 = np.vdot(r1[pre_ltf_samples:pre_ltf_samples + 64], r1[pre_ltf_samples + 80:pre_ltf_samples + 144])
    _ = corr0, corr1
    t1_0 = np.fft.fft(r0[pre_ltf_samples:pre_ltf_samples + 64])[phy.SUB_BINS]
    t2_0 = np.fft.fft(r0[pre_ltf_samples + 80:pre_ltf_samples + 144])[phy.SUB_BINS]
    t1_1 = np.fft.fft(r1[pre_ltf_samples:pre_ltf_samples + 64])[phy.SUB_BINS]
    t2_1 = np.fft.fft(r1[pre_ltf_samples + 80:pre_ltf_samples + 144])[phy.SUB_BINS]

    h00 = 0.5 * (t1_0 + t2_0) * phy.LTS_REF_ARR
    h01 = 0.5 * (t1_0 - t2_0) * phy.LTS_REF_ARR
    h10 = 0.5 * (t1_1 + t2_1) * phy.LTS_REF_ARR
    h11 = 0.5 * (t1_1 - t2_1) * phy.LTS_REF_ARR
    denom = np.maximum(np.abs(h00) ** 2 + np.abs(h01) ** 2 + np.abs(h10) ** 2 + np.abs(h11) ** 2, 1e-12)

    out_chunks = [np.zeros(128, dtype=np.complex64), phy.LTF_160.astype(np.complex64)]
    # Alamouti L-SIG pair at pre_ltf_samples + 144 .. + 304
    pos = pre_ltf_samples + 144
    y0a = np.fft.fft(r0[pos + 16:pos + 80])[phy.SUB_BINS]
    y0b = np.fft.fft(r0[pos + 96:pos + 160])[phy.SUB_BINS]
    y1a = np.fft.fft(r1[pos + 16:pos + 80])[phy.SUB_BINS]
    y1b = np.fft.fft(r1[pos + 96:pos + 160])[phy.SUB_BINS]
    x0_sig = (np.conj(h00) * y0a + h01 * np.conj(y0b) + np.conj(h10) * y1a + h11 * np.conj(y1b)) / denom
    x1_sig = (np.conj(h01) * y0a - h00 * np.conj(y0b) + np.conj(h11) * y1a - h10 * np.conj(y1b)) / denom
    x_sig = 0.5 * (x0_sig + x1_sig)
    f_sig = np.zeros(64, dtype=np.complex64)
    f_sig[phy.SUB_BINS] = x_sig
    td_sig = np.fft.ifft(f_sig, 64).astype(np.complex64)
    out_chunks.append(np.concatenate([td_sig[48:64], td_sig]))
    pos += 160

    while pos + 160 <= n:
        y0a = np.fft.fft(r0[pos + 16:pos + 80])[phy.SUB_BINS]
        y0b = np.fft.fft(r0[pos + 96:pos + 160])[phy.SUB_BINS]
        y1a = np.fft.fft(r1[pos + 16:pos + 80])[phy.SUB_BINS]
        y1b = np.fft.fft(r1[pos + 96:pos + 160])[phy.SUB_BINS]
        x0 = (np.conj(h00) * y0a + h01 * np.conj(y0b) + np.conj(h10) * y1a + h11 * np.conj(y1b)) / denom
        x1 = (np.conj(h01) * y0a - h00 * np.conj(y0b) + np.conj(h11) * y1a - h10 * np.conj(y1b)) / denom
        for xh in (x0, x1):
            ff = np.zeros(64, dtype=np.complex64)
            ff[phy.SUB_BINS] = xh
            td = np.fft.ifft(ff, 64).astype(np.complex64)
            out_chunks.append(np.concatenate([td[48:64], td]))
        pos += 160

    combined = np.concatenate(out_chunks)
    return phy.decode_gated_frame(combined * 512.0, pre_ltf_samples=160, cfo_comp_done=True)


# ---------------------------------------------------------------------------
# Hardware MMIO / 2R2T IIO session wrapper (lazy libiio, zero import-time side effects)
# ---------------------------------------------------------------------------

class PlutoMimoSession:
    """Thin IIO helper for configuring and reading Phase D3 `ofdm_rx_mimo` hardware."""

    def __init__(self, uri: str, axi_reg_offset: int = 0x80000000):
        self.uri = uri
        self.axi_offset = int(axi_reg_offset)
        self._iio = _load_libiio()
        self._ctx = None
        self._phy_dev = None

    def connect(self):
        """Attach to remote/local PlutoSky IIO context over libiio."""
        iio_create_context_from_uri = self._iio.iio_create_context_from_uri
        iio_create_context_from_uri.restype = ctypes.c_void_p
        iio_create_context_from_uri.argtypes = [ctypes.c_char_p]
        self._ctx = iio_create_context_from_uri(self.uri.encode('utf-8'))
        if not self._ctx:
            raise RuntimeError(f'Failed to connect to IIO URI {self.uri}')

    def configure_mimo_csr(
        self,
        write_reg_fn,
        read_reg_fn,
        mimo_mode: int = MIMO_MODE_MRC_1X2,
        rx1_dc_en: bool = False,
        rx1_iq_en: bool = False,
        research_256qam_en: bool = False,
    ) -> int:
        """Configure 0x50 OFDM_CTRL and 0xA0 OFDM_MIMO_CTRL via caller-supplied MMIO callbacks."""
        ver = int(read_reg_fn(ADDR_VERSION))
        if ver != VERSION_OFDM_RX_MIMO:
            raise RuntimeError(f'Unexpected FPGA VERSION 0x{ver:08X} != 0x{VERSION_OFDM_RX_MIMO:08X}')
        ofdm_ctrl = int(read_reg_fn(ADDR_OFDM_CTRL))
        if research_256qam_en:
            ofdm_ctrl |= OFDM_CTRL_RESEARCH_256QAM_BIT
        else:
            ofdm_ctrl &= ~OFDM_CTRL_RESEARCH_256QAM_BIT
        write_reg_fn(ADDR_OFDM_CTRL, ofdm_ctrl)
        mimo_ctrl = encode_mimo_ctrl(mimo_mode, rx1_dc_en=rx1_dc_en, rx1_iq_en=rx1_iq_en)
        write_reg_fn(ADDR_OFDM_MIMO_CTRL, mimo_ctrl)
        return mimo_ctrl

    @staticmethod
    def read_mailbox_packet(read_reg_fn, write_reg_fn=None, pop: bool = True) -> dict:
        """Read and optionally pop the head packet from 0x84 / 0x800..0xFFC if available."""
        meta = decode_pkt_fifo_status(read_reg_fn(ADDR_PKT_FIFO_STATUS))
        if meta['pkt_avail'] == 0:
            return None
        nwords = (meta['psdu_len'] + 3) // 4
        raw = bytearray()
        for w in range(nwords):
            word = int(read_reg_fn(ADDR_MAILBOX_BASE + w * 4)) & 0xFFFFFFFF
            raw.extend(word.to_bytes(4, 'little'))
        meta['psdu'] = bytes(raw[:meta['psdu_len']])
        meta['snr'] = decode_mimo_snr_status(read_reg_fn(ADDR_OFDM_MIMO_SNR))
        meta['rx1_pwr_avg'] = int(read_reg_fn(ADDR_OFDM_RX1_PWR))
        if pop and write_reg_fn is not None:
            write_reg_fn(ADDR_PKT_FIFO_STATUS, 1)
        return meta
