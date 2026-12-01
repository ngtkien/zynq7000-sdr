import json
from pathlib import Path

import numpy as np
from scipy import signal

import waveform_lab as wl

FS = wl.FS
OFFSET_HZ = wl.OFFSET_HZ
SYM_RATE = 64000
SPS_TX = FS // SYM_RATE
DOWN = 4
FS_D = FS // DOWN
SPS_RX = SPS_TX // DOWN
BETA = 0.35
SPAN = 10
N_DATA_SYMS = 1024
PILOT_LEN = 4
DATA_BLOCK = 32
REPEATS = 3

BITS_PER_SYMBOL = {'bpsk': 1, 'qpsk': 2, '8psk': 3, '16qam': 4}


def rrc_taps(beta=BETA, span=SPAN, sps=SPS_RX):
    n = np.arange(-span * sps // 2, span * sps // 2 + 1)
    t = n / sps
    taps = np.zeros_like(t, dtype=np.float64)
    for i, tt in enumerate(t):
        if abs(tt) < 1e-12:
            taps[i] = 1.0 - beta + 4.0 * beta / np.pi
        elif beta != 0 and abs(abs(tt) - 1.0 / (4.0 * beta)) < 1e-12:
            taps[i] = (beta / np.sqrt(2)) * (
                (1 + 2 / np.pi) * np.sin(np.pi / (4 * beta)) +
                (1 - 2 / np.pi) * np.cos(np.pi / (4 * beta)))
        else:
            num = (np.sin(np.pi * tt * (1 - beta)) +
                   4 * beta * tt * np.cos(np.pi * tt * (1 + beta)))
            den = np.pi * tt * (1 - (4 * beta * tt) ** 2)
            taps[i] = num / den
    return taps / np.sqrt(np.sum(taps ** 2))


def rrc_taps_tx():
    return rrc_taps(BETA, SPAN, SPS_TX)


def gray16_axis(bits2):
    vals = {-3: 0b00, -1: 0b01, 1: 0b11, 3: 0b10}
    return vals[bits2]


def map_bits(bits, modulation):
    bits = np.asarray(bits, dtype=np.uint8)
    if modulation == 'bpsk':
        return (bits.astype(np.float64) * 2 - 1).astype(np.complex128)
    if modulation == 'qpsk':
        b = bits.reshape(-1, 2).astype(np.float64)
        return ((b[:, 0] * 2 - 1) + 1j * (b[:, 1] * 2 - 1)).astype(np.complex128) / np.sqrt(2)
    if modulation == '8psk':
        b = bits.reshape(-1, 3)
        k = b[:, 0] * 4 + b[:, 1] * 2 + b[:, 2]
        return np.exp(1j * (2 * np.pi * k / 8 + np.pi / 8)).astype(np.complex128)
    if modulation == '16qam':
        b = bits.reshape(-1, 4)
        # Two-bit Gray mapping on each axis: 00=-3, 01=-1, 11=+1, 10=+3.
        def axis(v0, v1):
            v = v0 * 2 + v1
            out = np.empty(len(v), dtype=np.float64)
            out[v == 0] = -3
            out[v == 1] = -1
            out[v == 3] = 1
            out[v == 2] = 3
            return out
        return (axis(b[:, 0], b[:, 1]) + 1j * axis(b[:, 2], b[:, 3])).astype(np.complex128) / np.sqrt(10)
    raise ValueError(modulation)


def demap_bits(symbols, modulation):
    z = np.asarray(symbols)
    if modulation == 'bpsk':
        return (z.real > 0).astype(np.uint8)
    if modulation == 'qpsk':
        out = np.empty((len(z), 2), dtype=np.uint8)
        out[:, 0] = z.real > 0
        out[:, 1] = z.imag > 0
        return out.reshape(-1)
    if modulation == '8psk':
        angles = (np.angle(z) - np.pi / 8) % (2 * np.pi)
        k = np.round(angles / (2 * np.pi / 8)).astype(int) % 8
        out = np.empty((len(z), 3), dtype=np.uint8)
        out[:, 0] = (k >> 2) & 1
        out[:, 1] = (k >> 1) & 1
        out[:, 2] = k & 1
        return out.reshape(-1)
    if modulation == '16qam':
        zz = z * np.sqrt(10)
        def bits_axis(v):
            idx = np.argmin(np.abs(v[:, None] - np.array([-3, -1, 1, 3])[None, :]), axis=1)
            # index order -3,-1,+1,+3 corresponds Gray 00,01,11,10
            table = np.array([[0, 0], [0, 1], [1, 1], [1, 0]], dtype=np.uint8)
            return table[idx]
        bi = bits_axis(zz.real)
        bq = bits_axis(zz.imag)
        out = np.empty((len(z), 4), dtype=np.uint8)
        out[:, 0:2] = bi
        out[:, 2:4] = bq
        return out.reshape(-1)
    raise ValueError(modulation)


def constellation(modulation):
    if modulation == 'bpsk':
        bits = np.arange(2, dtype=np.uint8)
    elif modulation == 'qpsk':
        bits = np.arange(4, dtype=np.uint8)
    elif modulation == '8psk':
        bits = np.arange(8, dtype=np.uint8)
    else:
        bits = np.arange(16, dtype=np.uint8)
    m = BITS_PER_SYMBOL[modulation]
    b = ((bits[:, None] >> np.arange(m - 1, -1, -1)) & 1).astype(np.uint8).reshape(-1)
    return map_bits(b, modulation)


def nearest_symbols(z, modulation):
    c = constellation(modulation)
    idx = np.argmin(np.abs(np.asarray(z)[:, None] - c[None, :]), axis=1)
    return c[idx]


def pilot_symbols(n):
    rng = np.random.default_rng(1234)
    bits = rng.integers(0, 2, n * 2, dtype=np.uint8)
    return map_bits(bits, 'qpsk')


def frame_symbol_plan(modulation):
    rng = np.random.default_rng(20261127)
    npre = 96
    preamble = map_bits(rng.integers(0, 2, npre * 2, dtype=np.uint8), 'qpsk')
    pilots = pilot_symbols(PILOT_LEN)
    seq = list(preamble)
    kinds = ['preamble'] * len(preamble)
    pilot_positions = []
    data_positions = []
    for block in range(N_DATA_SYMS // DATA_BLOCK):
        pilot_positions.extend(range(len(seq), len(seq) + PILOT_LEN))
        seq.extend(pilots)
        kinds.extend(['pilot'] * PILOT_LEN)
        data_positions.extend(range(len(seq), len(seq) + DATA_BLOCK))
        seq.extend([None] * DATA_BLOCK)
        kinds.extend(['data'] * DATA_BLOCK)
    return np.asarray(seq, dtype=object), kinds, np.asarray(data_positions), np.asarray(pilot_positions), preamble


def payload_bits(modulation):
    nbits = N_DATA_SYMS * BITS_PER_SYMBOL[modulation]
    rng = np.random.default_rng(4451)
    return rng.integers(0, 2, nbits, dtype=np.uint8)


def frame_sequence(modulation):
    seq, kinds, data_pos, pilot_pos, preamble = frame_symbol_plan(modulation)
    data = map_bits(payload_bits(modulation), modulation)
    out = np.empty(len(seq), dtype=np.complex128)
    for i, v in enumerate(seq):
        if v is not None:
            out[i] = v
    out[data_pos] = data
    return out, kinds, data_pos, pilot_pos, preamble


def shape_symbols_tx(symbols):
    up = np.zeros(len(symbols) * SPS_TX, dtype=np.complex128)
    up[::SPS_TX] = symbols
    return signal.convolve(up, rrc_taps_tx(), mode='same')


def generate_digital_burst(path, modulation, fs=FS, offset=OFFSET_HZ, amplitude=0.25):
    seq, kinds, data_pos, pilot_pos, preamble = frame_sequence(modulation)
    mod = shape_symbols_tx(seq)
    peak = np.max(np.abs(mod))
    if peak > 0:
        mod = mod / peak * amplitude
    cw_n = int(0.005 * fs)
    pre_gap = int(0.001 * fs)
    post_gap = int(0.025 * fs)
    cw = np.ones(cw_n, dtype=np.complex128) * amplitude
    one = np.concatenate((cw, np.zeros(pre_gap), mod, np.zeros(post_gap)))
    bb = np.tile(one, REPEATS)
    lead = int(0.1 * fs)
    trail = int(0.1 * fs)
    bb = np.concatenate((np.zeros(lead), bb, np.zeros(trail)))
    t = np.arange(len(bb)) / fs
    x = bb * np.exp(2j * np.pi * offset * t)
    wl.write_cf32(path, x.astype(np.complex64))
    meta = {
        'modulation': modulation,
        'fs': fs,
        'offset': offset,
        'symbol_rate': SYM_RATE,
        'samples': len(bb),
        'duration_s': len(bb) / fs,
        'data_symbols': N_DATA_SYMS,
        'payload_bits': len(payload_bits(modulation)),
        'payload_bit_rate_active': SYM_RATE * BITS_PER_SYMBOL[modulation],
        'repeats': REPEATS,
        'cw_len': cw_n,
        'pre_gap': pre_gap,
        'post_gap': post_gap,
        'frame_len': len(one),
        'lead': lead,
        'amplitude': amplitude,
    }
    return meta


def reference_templates(modulation):
    seq, kinds, data_pos, pilot_pos, preamble = frame_sequence(modulation)
    up = np.zeros(len(preamble) * SPS_RX, dtype=np.complex128)
    up[::SPS_RX] = preamble
    taps = rrc_taps()
    raw = signal.convolve(up, taps, mode='same')
    mf = signal.convolve(raw, taps, mode='same')
    return raw, mf, taps


def detect_cfo(y, fsd):
    env = signal.filtfilt(np.ones(32) / 32, 1.0, np.abs(y))
    low = np.percentile(env, 30)
    high = np.percentile(env, 98)
    thr = low + 0.25 * (high - low)
    above = np.flatnonzero(env > thr)
    if not len(above):
        return 0.0, {}
    start = int(above[0])
    seg_start = min(len(y) - 1025, start + 128)
    seg = y[seg_start:seg_start + 1024]
    sp = np.fft.fftshift(np.fft.fft(seg * np.hanning(len(seg))))
    fr = np.fft.fftshift(np.fft.fftfreq(len(seg), 1 / fsd))
    sel = (fr > -4000) & (fr < 4000)
    idx = np.argmax(np.abs(sp[sel]))
    return float(fr[sel][idx]), {'envelope_start': start, 'threshold': float(thr), 'cfo_fft_hz': float(fr[sel][idx])}


def decode_digital_burst(capture_path, outdir, modulation, fs=FS, offset=OFFSET_HZ):
    outdir = Path(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    x = wl.read_cf32(capture_path)
    x = wl.freq_shift(x, fs, -offset)
    y = wl.lowpass_decimate(x, 95000, fs, DOWN)
    fsd = fs // DOWN
    cfo, cfo_info = detect_cfo(y, fsd)
    n = np.arange(len(y)) / fsd
    yc = y * np.exp(-2j * np.pi * cfo * n)
    raw_ref, mf_ref, taps = reference_templates(modulation)
    mf = signal.convolve(yc, taps, mode='same')
    corr = signal.correlate(mf, mf_ref, mode='valid', method='fft')
    score = np.abs(corr)
    # Look only for the first frame acquisition peak. Later repeats are derived from the frame length.
    start = int(np.argmax(score))
    seq, kinds, data_pos, pilot_pos, preamble = frame_sequence(modulation)
    seq = np.asarray(seq, dtype=np.complex128)
    sym_idx = np.arange(len(seq))

    best = None
    for delta in range(-2, 3):
        pos = start + delta + sym_idx * SPS_RX
        valid = (pos >= 0) & (pos < len(mf))
        if np.sum(valid) < len(seq) * 0.9:
            continue
        r = mf[pos[valid]]
        refs = seq[valid]
        pre = valid & (sym_idx < len(preamble))
        h = np.sum(r[pre] * np.conj(refs[pre])) / np.sum(np.abs(refs[pre]) ** 2)
        z = r / h
        err = z[pre] - refs[pre]
        evm_pre = np.sqrt(np.mean(np.abs(err) ** 2) / np.mean(np.abs(refs[pre]) ** 2))
        if best is None or evm_pre < best[0]:
            best = (evm_pre, delta, valid, pos, h)
    if best is None:
        raise RuntimeError('no valid symbol timing')
    evm_pre, delta, valid, pos, h = best
    r = mf[pos[valid]]
    refs = seq[valid]
    idx_valid = sym_idx[valid]
    z = r / h

    # Decision-aided pilot phase tracking. Preamble symbols are grouped into four reference points.
    ref_pos = []
    ref_phase = []
    pre_idx = idx_valid < len(preamble)
    pre_positions = idx_valid[pre_idx]
    for chunk in np.array_split(np.arange(np.sum(pre_idx)), 4):
        if len(chunk):
            ii = np.flatnonzero(pre_idx)[chunk]
            ph = np.angle(np.mean(z[ii] / refs[ii]))
            ref_pos.append(float(np.mean(idx_valid[ii])))
            ref_phase.append(ph)
    pilot_mask = np.isin(idx_valid, pilot_pos)
    for block in range(len(pilot_pos) // PILOT_LEN):
        wanted = pilot_pos[block * PILOT_LEN:(block + 1) * PILOT_LEN]
        ii = np.flatnonzero(np.isin(idx_valid, wanted))
        if len(ii):
            ref_pos.append(float(np.mean(idx_valid[ii])))
            ref_phase.append(np.angle(np.mean(z[ii] / refs[ii])))
    if len(ref_pos) >= 2:
        ph = np.unwrap(np.asarray(ref_phase))
        interp = np.interp(idx_valid, np.asarray(ref_pos), ph, left=ph[0], right=ph[-1])
        z = z * np.exp(-1j * interp)

    data_mask = np.isin(idx_valid, data_pos)
    data_order = np.argsort(idx_valid[data_mask])
    data_idx = idx_valid[data_mask][data_order]
    data_z = z[data_mask][data_order]
    hard = nearest_symbols(data_z, modulation)
    rx_bits = demap_bits(hard, modulation)
    tx_bits = payload_bits(modulation)
    nbits = min(len(rx_bits), len(tx_bits))
    bit_errors = int(np.sum(rx_bits[:nbits] != tx_bits[:nbits]))
    ber = bit_errors / nbits if nbits else 1.0
    evm_vec = data_z - hard
    evm_rms = float(np.sqrt(np.mean(np.abs(evm_vec) ** 2) / np.mean(np.abs(hard) ** 2)))
    snr_evm_db = float(-20 * np.log10(max(evm_rms, 1e-12)))
    metrics = {
        'modulation': modulation,
        'payload_bits': len(tx_bits),
        'bit_errors': bit_errors,
        'ber': ber,
        'evm_rms': evm_rms,
        'evm_snr_db': snr_evm_db,
        'cfo_hz': cfo,
        'acquisition_start': start,
        'timing_delta': delta,
        'preamble_evm': float(evm_pre),
        'corr_peak': float(score[start]),
        'symbols_expected': len(seq),
        'symbols_valid': int(np.sum(valid)),
        'data_symbols': int(len(data_z)),
        'cfo_info': cfo_info,
    }
    (outdir / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    np.save(outdir / 'rx-data-symbols.npy', data_z.astype(np.complex64))
    np.save(outdir / 'rx-hard-symbols.npy', hard.astype(np.complex64))
    return metrics
