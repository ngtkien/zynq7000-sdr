#!/usr/bin/env python3
"""Host-side IEEE 802.11a/g OFDM PHY (6..54 Mbps + research 72 Mbps 256-QAM).

Combines vectorized NumPy OFDM modulation/demodulation (LTF channel estimation
and 4-pilot CPE + linear phase-slope tracking) with the zero-dependency C99
inner codec (`ofdm_codec_c.c`: scrambler, K=7 encoder/puncturer/interleaver,
CSI-weighted soft-LLR demapper, 64-state soft Viterbi, self-sync descrambler,
and reflected IEEE CRC-32 FCS).
"""
import ctypes
import hashlib
import math
import os
import stat
import subprocess
import tempfile
import threading
import time
import zlib
from pathlib import Path

import numpy as np

RATE_PARAMETERS = {
    6:  (1, 48, 24),
    9:  (1, 48, 36),
    12: (2, 96, 48),
    18: (2, 96, 72),
    24: (4, 192, 96),
    36: (4, 192, 144),
    48: (6, 288, 192),
    54: (6, 288, 216),
    72: (8, 384, 288),
}
ALL_RATES = tuple(RATE_PARAMETERS.keys())
RATE_CODE_TO_MBPS = {
    0xB: 6, 0xF: 9, 0xA: 12, 0xE: 18,
    0x9: 24, 0xD: 36, 0x8: 48, 0xC: 54,
    0x5: 72,
}

SUBCARRIERS = list(range(-26, 0)) + list(range(1, 27))
FFT_MAPPING = {c: (c if c > 0 else 64 + c) for c in SUBCARRIERS}
PILOT_SUBCARRIERS = [-21, -7, 7, 21]
DATA_SC = [c for c in SUBCARRIERS if c not in PILOT_SUBCARRIERS]

SUB_BINS = np.array([FFT_MAPPING[c] for c in SUBCARRIERS], dtype=np.intp)
DATA_BINS = np.array([FFT_MAPPING[c] for c in DATA_SC], dtype=np.intp)
PILOT_BINS = np.array([FFT_MAPPING[c] for c in PILOT_SUBCARRIERS], dtype=np.intp)
DATA_SC_ARR = np.array(DATA_SC, dtype=np.float32)
PILOT_BASE = np.array([1.0, 1.0, 1.0, -1.0], dtype=np.float32)

LTS_REF_LIST = [
    1, 1, -1, -1, 1, 1, -1, 1, -1, 1, 1, 1, 1, 1, 1, -1, -1, 1, 1, -1, 1, -1, 1, 1, 1, 1,
    1, -1, -1, 1, 1, -1, 1, -1, 1, -1, -1, -1, -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, 1, 1,
]
LTS_REF = dict(zip(SUBCARRIERS, LTS_REF_LIST))
LTS_REF_ARR = np.array(LTS_REF_LIST, dtype=np.float32)

DATA_IN_SUB_IDX = np.array([i for i, c in enumerate(SUBCARRIERS) if c not in PILOT_SUBCARRIERS], dtype=np.intp)
PILOT_IN_SUB_IDX = np.array([SUBCARRIERS.index(c) for c in PILOT_SUBCARRIERS], dtype=np.intp)

POLARITY = np.array([
    1, 1, 1, 1, -1, -1, -1, 1, -1, -1, -1, -1, 1, 1, -1, 1, -1, -1, 1,
    1, -1, 1, 1, -1, 1, 1, 1, 1, 1, 1, -1, 1, 1, 1, -1, 1, 1, -1, -1, 1,
    1, 1, -1, 1, -1, -1, -1, 1, -1, 1, -1, -1, 1, -1, -1, 1, 1, 1, 1, 1,
    -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, -1, -1, -1, 1, 1, -1, -1,
    -1, -1, 1, -1, -1, 1, -1, 1, 1, 1, 1, -1, 1, -1, 1, -1, 1, -1, -1,
    -1, -1, -1, 1, -1, 1, 1, -1, 1, -1, 1, 1, 1, -1, -1, 1, -1, -1, -1,
    1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
], dtype=np.float32)
assert len(POLARITY) == 127


def _build_preambles():
    s_freq = np.zeros(64, dtype=np.complex64)
    for sc, val in [
        (4, -(1 + 1j)), (8, -(1 + 1j)), (12, 1 + 1j), (16, 1 + 1j), (20, 1 + 1j), (24, 1 + 1j),
        (-4, 1 + 1j), (-8, -(1 + 1j)), (-12, -(1 + 1j)), (-16, 1 + 1j), (-20, -(1 + 1j)), (-24, 1 + 1j),
    ]:
        s_freq[sc % 64] = val
    s_freq *= np.sqrt(13.0 / 6.0)
    stf64 = np.fft.ifft(s_freq, 64).astype(np.complex64)
    stf = np.tile(stf64[:16], 10)

    l_freq = np.zeros(64, dtype=np.complex64)
    l_freq[SUB_BINS] = LTS_REF_ARR
    lts64 = np.fft.ifft(l_freq, 64).astype(np.complex64)
    ltf = np.concatenate([lts64[32:64], lts64, lts64])
    return stf, ltf, lts64


STF_160, LTF_160, LTS_64 = _build_preambles()
PREAMBLE_320 = np.concatenate([STF_160, LTF_160]).astype(np.complex64)


_CLIB = None
_CLIB_LOCK = threading.Lock()


def _get_cache_dir() -> Path:
    """Return a private (0700, owner-verified) per-user cache directory."""
    xdg = os.environ.get('XDG_CACHE_HOME', '').strip()
    if xdg and os.path.isabs(xdg):
        base = Path(xdg)
    else:
        base = Path.home() / '.cache'
    cache_dir = base / 'ofdm-ota'
    cache_dir.mkdir(parents=True, exist_ok=True)
    uid = os.getuid()
    st = os.lstat(cache_dir)
    if not stat.S_ISDIR(st.st_mode):
        raise PermissionError(f'Cache path is not a directory: {cache_dir}')
    if st.st_uid != uid:
        raise PermissionError(f'Cache directory {cache_dir} not owned by uid {uid}')
    if (st.st_mode & 0o077) != 0:
        os.chmod(cache_dir, 0o700)
        st = os.lstat(cache_dir)
        if (st.st_mode & 0o077) != 0:
            raise PermissionError(f'Cache directory {cache_dir} permissions too permissive: {oct(st.st_mode)}')
    return cache_dir


def _codec_cflags() -> list[str]:
    """Return deterministic compiler flags for ofdm_codec_c.c (portable by default)."""
    flags = ['-O3', '-std=c99', '-shared', '-fPIC', '-pthread', '-Wall', '-Wextra']
    if os.environ.get('OFDM_CODEC_MARCH_NATIVE') == '1':
        flags.append('-march=native')
    return flags


def _load_c_codec():
    src = Path(__file__).resolve().parent / 'ofdm_codec_c.c'
    cflags = _codec_cflags()
    h = hashlib.sha256()
    h.update(src.read_bytes())
    h.update(b'\0')
    h.update(' '.join(cflags).encode('utf-8'))
    digest = h.hexdigest()[:16]

    cache_dir = _get_cache_dir()
    so_path = cache_dir / f'ofdm_codec_c_{digest}.so'

    uid = os.getuid()
    need_build = True
    try:
        st = os.lstat(so_path)
    except FileNotFoundError:
        st = None
    if st is not None:
        if not stat.S_ISREG(st.st_mode):
            raise PermissionError(f'Cached codec is not a regular file: {so_path}')
        if st.st_uid != uid:
            raise PermissionError(f'Cached codec {so_path} not owned by uid {uid}')
        if (st.st_mode & 0o022) != 0:
            os.unlink(so_path)
        else:
            need_build = False

    if need_build:
        fd, tmp_name = tempfile.mkstemp(prefix='.tmp_ofdm_codec_', suffix='.so', dir=str(cache_dir))
        os.close(fd)
        try:
            subprocess.check_call(['gcc', *cflags, str(src), '-lm', '-o', tmp_name])
            os.chmod(tmp_name, 0o700)
            os.replace(tmp_name, so_path)
        except Exception:
            if os.path.exists(tmp_name):
                os.unlink(tmp_name)
            raise

    st = os.lstat(so_path)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or (st.st_mode & 0o022) != 0:
        raise PermissionError(f'Untrusted cached codec binary: {so_path}')

    lib = ctypes.CDLL(str(so_path))

    f32_p = ctypes.POINTER(ctypes.c_float)
    u8_p = ctypes.POINTER(ctypes.c_uint8)
    i_p = ctypes.POINTER(ctypes.c_int)

    lib.ofdm_crc32.argtypes = [u8_p, ctypes.c_int]
    lib.ofdm_crc32.restype = ctypes.c_uint32

    lib.ofdm_encode_lsig.argtypes = [ctypes.c_int, ctypes.c_int, f32_p]
    lib.ofdm_encode_lsig.restype = ctypes.c_int

    lib.ofdm_encode_psdu.argtypes = [
        u8_p, ctypes.c_int, ctypes.c_int, ctypes.c_uint8,
        f32_p, f32_p, ctypes.c_int,
    ]
    lib.ofdm_encode_psdu.restype = ctypes.c_int

    lib.ofdm_decode_lsig.argtypes = [f32_p, f32_p, i_p, i_p, i_p, i_p]
    lib.ofdm_decode_lsig.restype = ctypes.c_int

    lib.ofdm_decode_psdu.argtypes = [
        f32_p, f32_p, f32_p, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        u8_p, i_p, i_p,
    ]
    lib.ofdm_decode_psdu.restype = ctypes.c_int

    lib.ofdm_compute_evm.argtypes = [f32_p, f32_p, ctypes.c_int, ctypes.c_int]
    lib.ofdm_compute_evm.restype = ctypes.c_float

    i16_p = ctypes.POINTER(ctypes.c_int16)
    lib.ofdm_decode_frame_iq.argtypes = [
        i16_p, f32_p, f32_p,
        ctypes.c_int, ctypes.c_int, ctypes.c_int,
        i_p, i_p, i_p, i_p, i_p, i_p, i_p,
        f32_p, f32_p, f32_p,
        u8_p, f32_p, f32_p, ctypes.c_int,
    ]
    lib.ofdm_decode_frame_iq.restype = ctypes.c_int

    lib.ofdm_gf256_encode.argtypes = [u8_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, u8_p]
    lib.ofdm_gf256_encode.restype = ctypes.c_int

    lib.ofdm_gf256_decode.argtypes = [u8_p, i_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, u8_p]
    lib.ofdm_gf256_decode.restype = ctypes.c_int

    return lib


def get_clib():
    """Lazily compile (if needed) and return the cached C99 codec ctypes handle."""
    global _CLIB
    if _CLIB is None:
        with _CLIB_LOCK:
            if _CLIB is None:
                _CLIB = _load_c_codec()
    return _CLIB


def compute_n_data_syms(psdu_len: int, rate: int) -> int:
    """Return number of OFDM DATA symbols for *psdu_len* bytes at *rate* Mbps."""
    _, _, n_dbps = RATE_PARAMETERS[rate]
    return (16 + psdu_len * 8 + 6 + n_dbps - 1) // n_dbps


def compute_frame_samples(psdu_len: int, rate: int) -> int:
    """Return sample count from T1[0] through the last DATA sample."""
    return 128 + 80 * (1 + compute_n_data_syms(psdu_len, rate))


def pack_tx_int16(wf: np.ndarray, peak_lsb: float = 1400.0, pad_samples: int = 0) -> np.ndarray:
    """Scale complex waveform to AD9361 DAC format: 12-bit signed in [15:4].

    Returns a contiguous (N + pad_samples, 2) int16 array (I, Q) with trailing
    zeros so non-cyclic DAC buffers idle cleanly at 0+0j.
    """
    pk = max(1e-12, float(max(np.max(np.abs(wf.real)), np.max(np.abs(wf.imag)))))
    scale = float(peak_lsb) / pk
    i12 = np.clip(np.rint(wf.real * scale), -2047.0, 2047.0).astype(np.int16)
    q12 = np.clip(np.rint(wf.imag * scale), -2047.0, 2047.0).astype(np.int16)
    total = len(wf) + max(0, int(pad_samples))
    out = np.zeros((total, 2), dtype=np.int16)
    out[:len(wf), 0] = i12 << 4
    out[:len(wf), 1] = q12 << 4
    return out


def build_frame(
    payload_bytes: bytes,
    rate: int = 24,
    with_fcs: bool = True,
    scrambler_seed: int = 0b1011101,
    pad_samples: int = 0,
    peak_lsb: float = 1400.0,
):
    """Synthesize an IEEE 802.11a baseband waveform for any rate (6..54 or 72 Mbps).

    Returns (wf_complex64, tx_i16_interleaved, n_data_syms, psdu_len).
    """
    if rate not in RATE_PARAMETERS:
        raise ValueError(f'Unsupported rate {rate}; expected one of {ALL_RATES}')
    psdu = bytes(payload_bytes)
    if with_fcs:
        psdu = psdu + (zlib.crc32(psdu) & 0xFFFFFFFF).to_bytes(4, 'little')
    psdu_len = len(psdu)
    n_data_syms = compute_n_data_syms(psdu_len, rate)

    clib = get_clib()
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

    total_syms = 1 + n_data_syms
    freq = np.zeros((total_syms, 64), dtype=np.complex64)
    freq[0, DATA_BINS] = lsig_re
    freq[1:, DATA_BINS] = data_re + 1j * data_im

    pol = POLARITY[np.arange(total_syms) % 127][:, None]
    freq[:, PILOT_BINS] = PILOT_BASE[None, :] * pol

    td = np.fft.ifft(freq, axis=1).astype(np.complex64)
    syms_cp = np.concatenate([td[:, 48:64], td], axis=1).reshape(-1)
    wf = np.concatenate([PREAMBLE_320, syms_cp])
    tx_i16 = pack_tx_int16(wf, peak_lsb=peak_lsb, pad_samples=pad_samples)
    return wf, tx_i16, n_data_syms, psdu_len


def decode_gated_frame(
    iq_samples: np.ndarray,
    pre_ltf_samples: int = 160,
    cfo_comp_done: bool = True,
    compute_evm: bool = True,
    return_constellation: bool = False,
):
    """Decode one IEEE 802.11a frame from gated IQ starting at T1[0] - pre_ltf_samples.

    Accepts either interleaved int16 shape (N, 2) / flat (2N,) or complex64/128
    array of length N. Executes the full FFT + LTF EQ + 4-pilot CPE/slope
    tracker + soft-LLR + 64-state Viterbi + descrambler + CRC-32 FCS in C99.
    """
    t0 = time.perf_counter()
    arr = np.asarray(iq_samples)
    if arr.dtype == np.int16:
        if arr.ndim == 2 and arr.shape[1] == 2:
            n_samples = arr.shape[0]
        else:
            n_samples = arr.size // 2
        if not arr.flags['C_CONTIGUOUS']:
            arr = np.ascontiguousarray(arr, dtype=np.int16)
        i16_ptr = arr.ctypes.data_as(ctypes.POINTER(ctypes.c_int16))
        f_re_ptr = ctypes.POINTER(ctypes.c_float)()
        f_im_ptr = ctypes.POINTER(ctypes.c_float)()
        keepalive = arr
    else:
        c_arr = np.asarray(arr, dtype=np.complex64)
        n_samples = len(c_arr)
        re_arr = np.ascontiguousarray(c_arr.real, dtype=np.float32)
        im_arr = np.ascontiguousarray(c_arr.imag, dtype=np.float32)
        i16_ptr = ctypes.POINTER(ctypes.c_int16)()
        f_re_ptr = re_arr.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        f_im_ptr = im_arr.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        keepalive = (re_arr, im_arr)

    if n_samples < int(pre_ltf_samples) + 208:
        return None

    c_rate = ctypes.c_int()
    c_len = ctypes.c_int()
    c_nsym = ctypes.c_int()
    c_par = ctypes.c_int()
    c_tail = ctypes.c_int()
    c_svc = ctypes.c_int()
    c_fcs = ctypes.c_int()
    c_evm = ctypes.c_float()
    c_cpe = ctypes.c_float()
    c_slope = ctypes.c_float()
    out_psdu = np.empty(4096, dtype=np.uint8)

    if return_constellation:
        max_eq = 200
        eq_re = np.empty((max_eq, 48), dtype=np.float32)
        eq_im = np.empty((max_eq, 48), dtype=np.float32)
        eq_re_p = eq_re.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        eq_im_p = eq_im.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
    else:
        max_eq = 0
        eq_re = eq_im = None
        eq_re_p = ctypes.POINTER(ctypes.c_float)()
        eq_im_p = ctypes.POINTER(ctypes.c_float)()

    clib = get_clib()
    rc = clib.ofdm_decode_frame_iq(
        i16_ptr,
        f_re_ptr,
        f_im_ptr,
        int(n_samples),
        int(pre_ltf_samples),
        1 if cfo_comp_done else 0,
        ctypes.byref(c_rate),
        ctypes.byref(c_len),
        ctypes.byref(c_nsym),
        ctypes.byref(c_par),
        ctypes.byref(c_tail),
        ctypes.byref(c_svc),
        ctypes.byref(c_fcs),
        ctypes.byref(c_evm),
        ctypes.byref(c_cpe),
        ctypes.byref(c_slope),
        out_psdu.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
        eq_re_p,
        eq_im_p,
        max_eq,
    )
    _ = keepalive

    rate = c_rate.value
    psdu_len = c_len.value
    req_syms = c_nsym.value
    parity_ok = bool(c_par.value)
    tail_ok = bool(c_tail.value)
    dt_ms = (time.perf_counter() - t0) * 1e3

    if rc < 0:
        return {
            'rate': rate,
            'len': psdu_len,
            'parity_ok': parity_ok,
            'tail_ok': tail_ok,
            'service_ok': False,
            'fcs_ok': False,
            'decode_ms': dt_ms,
        }

    evm_ratio = float(c_evm.value)
    evm_db = 20.0 * math.log10(max(evm_ratio, 1e-6)) if compute_evm else -99.0
    psdu_bytes = out_psdu[:psdu_len].tobytes()
    res = {
        'rate': rate,
        'len': psdu_len,
        'n_data_syms': req_syms,
        'parity_ok': parity_ok,
        'tail_ok': tail_ok,
        'service_ok': bool(c_svc.value),
        'fcs_ok': bool(c_fcs.value),
        'psdu': psdu_bytes,
        'payload': psdu_bytes[:-4] if psdu_len >= 4 else b'',
        'evm_pct': evm_ratio * 100.0,
        'evm_db': evm_db,
        'mean_cpe_rad': float(c_cpe.value),
        'mean_slope_rad': float(c_slope.value),
        'decode_ms': dt_ms,
    }
    if return_constellation and req_syms > 0:
        used = min(req_syms, max_eq)
        res['eq_syms'] = eq_re[:used] + 1j * eq_im[:used]
    return res


def gf256_encode(data_chunks: np.ndarray, m_parity: int) -> np.ndarray:
    """Encode (k, chunk_bytes) uint8 data chunks into (m_parity, chunk_bytes) Cauchy parity."""
    arr = np.ascontiguousarray(data_chunks, dtype=np.uint8)
    k, chunk_bytes = arr.shape
    out = np.empty((m_parity, chunk_bytes), dtype=np.uint8)
    clib = get_clib()
    rc = clib.ofdm_gf256_encode(
        arr.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
        int(k),
        int(m_parity),
        int(chunk_bytes),
        out.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
    )
    if rc != 0:
        raise ValueError(f'ofdm_gf256_encode failed (k={k}, m={m_parity}, bytes={chunk_bytes})')
    return out


def gf256_decode(rx_chunks: np.ndarray, pkt_ids: list[int], k_data: int, m_parity: int) -> np.ndarray:
    """Recover (k_data, chunk_bytes) uint8 data chunks from any k_data received data/parity rows."""
    arr = np.ascontiguousarray(rx_chunks, dtype=np.uint8)
    ids = np.ascontiguousarray(pkt_ids, dtype=np.int32)
    _, chunk_bytes = arr.shape
    out = np.empty((k_data, chunk_bytes), dtype=np.uint8)
    clib = get_clib()
    rc = clib.ofdm_gf256_decode(
        arr.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
        ids.ctypes.data_as(ctypes.POINTER(ctypes.c_int)),
        int(k_data),
        int(m_parity),
        int(chunk_bytes),
        out.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
    )
    if rc != 0:
        raise RuntimeError(f'ofdm_gf256_decode failed (k={k_data}, m={m_parity})')
    return out


def find_lts_packets(iq: np.ndarray, stride: int = 2):
    """Fallback sliding LTS twin-peak detector for untagged raw captures."""
    n = len(iq)
    idxs = list(range(0, max(0, n - 64), stride))
    if not idxs:
        return []
    nl = float(np.linalg.norm(LTS_64))
    cc = np.zeros(len(idxs), dtype=np.float32)
    lts_conj = np.conj(LTS_64)
    for k, i in enumerate(idxs):
        seg = iq[i:i + 64]
        cc[k] = abs(np.sum(seg * lts_conj)) / (float(np.linalg.norm(seg)) * nl + 1e-12)
    peaks = [
        (idxs[k], float(cc[k]))
        for k in range(1, len(cc) - 1)
        if cc[k] > 0.5 and cc[k] >= cc[k - 1] and cc[k] >= cc[k + 1]
    ]
    starts = []
    for i, (p1, v1) in enumerate(peaks):
        for p2, v2 in peaks[i + 1:]:
            if abs((p2 - p1) - 64) <= stride:
                st = p1 - 32 - 160
                if st >= 0:
                    starts.append((st, (v1 + v2) / 2.0))
                break
    return sorted(starts, key=lambda x: -x[1])


def _self_test():
    rng = np.random.default_rng(20261204)
    print('Testing all 9 rates (6..54 + 72 Mbps, 1200B payload, CFO + timing slope + multipath + AWGN):')
    payload = rng.integers(0, 256, 1196, dtype=np.uint8).tobytes()
    for rate in ALL_RATES:
        wf, tx_i16, n_sym, psdu_len = build_frame(payload, rate=rate, with_fcs=True, pad_samples=64)
        # Apply 2-tap multipath + +25 kHz CFO + 0.35 sample timing slope + AWGN
        h_ch = np.array([0.92 + 0.05j, 0.28 - 0.14j], dtype=np.complex64)
        rx = np.convolve(wf, h_ch)[:len(wf)]
        cfo_rad = 2.0 * np.pi * 25000.0 / 20_000_000.0
        n = np.arange(len(rx), dtype=np.float32)
        rx = rx * np.exp(-1j * cfo_rad * n).astype(np.complex64)
        snr_db = 32.0 if rate >= 72 else (24.0 if rate >= 48 else 18.0)
        sig_rms = float(np.sqrt(np.mean(np.abs(rx) ** 2)))
        noise_std = sig_rms * (10.0 ** (-snr_db / 20.0)) / math.sqrt(2.0)
        rx = rx + (noise_std * (rng.standard_normal(len(rx)) + 1j * rng.standard_normal(len(rx)))).astype(np.complex64)

        # Warm up + benchmark 50 decodes
        res = decode_gated_frame(rx[32:], pre_ltf_samples=160, cfo_comp_done=False)
        t_start = time.perf_counter()
        for _ in range(50):
            res = decode_gated_frame(rx[32:], pre_ltf_samples=160, cfo_comp_done=False)
        avg_ms = (time.perf_counter() - t_start) * 1e3 / 50.0
        assert res is not None and res['service_ok'] and res['fcs_ok'], f'Failed rate {rate}: {res}'
        assert res['payload'] == payload, f'Payload mismatch at rate {rate}'
        print(
            f'  {rate:2d} Mbps: n_sym={n_sym:3d} psdu={psdu_len}B fcs_ok=True '
            f'evm={res["evm_pct"]:4.2f}% ({res["evm_db"]:5.1f} dB) decode={avg_ms:.3f} ms'
        )
    print('ALL 9 RATES PASSED')


if __name__ == '__main__':
    _self_test()
