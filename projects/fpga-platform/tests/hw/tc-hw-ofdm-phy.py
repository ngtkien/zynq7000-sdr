#!/usr/bin/env python3
"""TC-HW-OFDM-PHY: Live hardware verification for user_slot_ofdm_phy (@0x43C00000).

Verifies on a PlutoSky 7020 board loaded with the ofdm_phy v4.0 PL profile:
  1. CSR identity: MAGIC_ID=0x44464531, VERSION=0x00040002, l_clk_alive=1.
  2. AD9361 internal digital loopback=1 at 20 MSPS (rx_fir_decimator bypassed).
  3. Idle-noise gating: OFDM_OUT_SMP_CNT, OFDM_LSIG_CNT, OFDM_FCS_OK_CNT stay 0.
  4. 802.11a 24 Mbps gated frame + RX DMA decode + HW OFDM_FCS_OK_CNT & 0x800
     mailbox PSDU readout & pop verification.
  5. Passive-mode (gate_en=0, dec_en=1) 12 Mbps QPSK HW decode & 0x800 readout.
  6. Wi-Fi 6 (802.11ax) synthetic RL-SIG burst: OFDM_HE_CNT increments.
  7. Safe cleanup in finally: CTRL=0x00000083, OFDM_CTRL=0x00000101, loopback=0.
"""
import argparse
import cmath
import gc
import json
import os
import stat
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

import numpy as np
from gnuradio import blocks, gr, iio

BASE = 0x43C00000
EXPECTED_MAGIC = 0x44464531
EXPECTED_VERSION = 0x00040002

# IEEE 802.11a 20 MHz PHY constants
SUBCARRIERS = list(range(-26, 0)) + list(range(1, 27))
FFT_MAPPING = {c: (c if c > 0 else 64 + c) for c in SUBCARRIERS}
PILOT_SUBCARRIERS = [-21, -7, 7, 21]
LTS_REF = dict(zip(
    SUBCARRIERS,
    [1, 1, -1, -1, 1, 1, -1, 1, -1, 1, 1, 1, 1, 1, 1, -1, -1, 1, 1, -1, 1, -1, 1, 1, 1, 1,
     1, -1, -1, 1, 1, -1, 1, -1, 1, -1, -1, -1, -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, 1, 1],
))
POLARITY = [
    1, 1, 1, 1, -1, -1, -1, 1, -1, -1, -1, -1, 1, 1, -1, 1, -1, -1, 1, 1, -1, 1, 1, -1, 1, 1, 1,
    1, 1, 1, -1, 1, 1, 1, -1, 1, 1, -1, -1, 1, 1, 1, -1, 1, -1, -1, -1, 1, -1, 1, -1, -1, 1, -1,
    -1, 1, 1, 1, 1, 1, -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, -1, -1, -1, 1, 1, -1, -1, -1,
    -1, 1, -1, -1, 1, -1, 1, 1, 1, 1, -1, 1, -1, 1, -1, 1, -1, -1, -1, -1, -1, 1, -1, 1, 1, -1,
    1, 1, 1, 1, -1, -1, 1, -1, -1, -1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
]
RATE_PARAMETERS = {
    6: (1, 48, 24), 9: (1, 48, 36), 12: (2, 96, 48), 18: (2, 96, 72),
    24: (4, 192, 96), 36: (4, 192, 144), 48: (6, 288, 192), 54: (6, 288, 216),
}
RATE_BITS_TO_MBPS = {
    '1101': 6, '1111': 9, '0101': 12, '0111': 18,
    '1001': 24, '1011': 36, '0001': 48, '0011': 54,
}
MBPS_TO_RATE_BITS = {v: [int(b) for b in k] for k, v in RATE_BITS_TO_MBPS.items()}
DATA_SC = [c for c in SUBCARRIERS if c not in PILOT_SUBCARRIERS]


def _build_preambles():
    s_freq = np.zeros(64, dtype=complex)
    for sc, val in [
        (4, -(1 + 1j)), (8, -(1 + 1j)), (12, 1 + 1j), (16, 1 + 1j), (20, 1 + 1j), (24, 1 + 1j),
        (-4, 1 + 1j), (-8, -(1 + 1j)), (-12, -(1 + 1j)), (-16, 1 + 1j), (-20, -(1 + 1j)), (-24, 1 + 1j),
    ]:
        s_freq[sc % 64] = val
    s_freq *= np.sqrt(13.0 / 6.0) / 2.0
    stf64 = np.fft.ifft(s_freq, 64)
    stf = np.tile(stf64[:16], 10)

    l_freq = np.zeros(64, dtype=complex)
    for c in SUBCARRIERS:
        l_freq[FFT_MAPPING[c]] = LTS_REF[c]
    lts64 = np.fft.ifft(l_freq, 64)
    ltf = np.concatenate([lts64[32:64], lts64, lts64])
    return stf, ltf, lts64


STF_160, LTF_160, LTS_64 = _build_preambles()


def _conv_encode_half(bits):
    state = 0
    out = []
    for b in bits:
        reg = ((state << 1) | b) & 0x7F
        g0 = (reg & 0o155).bit_count() & 1
        g1 = (reg & 0o117).bit_count() & 1
        out.extend((g0, g1))
        state = reg & 0x3F
    return out


def _interleave(bits, rate):
    n_bpsc, n_cbps, _ = RATE_PARAMETERS[rate]
    s = max(n_bpsc // 2, 1)
    n_col = 16
    n_row = 3 * n_bpsc
    out = [0] * len(bits)
    for blk in range(0, len(bits), n_cbps):
        for k in range(n_cbps):
            i = (n_cbps // n_col) * (k % n_col) + (k // n_col)
            j = s * (i // s) + (i + n_cbps - (n_col * i) // n_cbps) % s
            out[blk + j] = bits[blk + k]
    return out


def _deinterleave(bits, rate):
    n_bpsc, n_cbps, _ = RATE_PARAMETERS[rate]
    s = max(n_bpsc // 2, 1)
    n_col = 16
    n_row = 3 * n_bpsc
    first = [s * (j // s) + ((j + (n_col * j) // n_cbps) % s) for j in range(n_cbps)]
    second = [n_col * i - (n_cbps - 1) * (i // n_row) for i in range(n_cbps)]
    out = [0] * len(bits)
    for blk in range(0, len(bits), n_cbps):
        for j in range(n_cbps):
            out[blk + second[first[j]]] = bits[blk + j]
    return out


def _scramble(bits, seed=0b1011101):
    sr = [(seed >> i) & 1 for i in range(6, -1, -1)]
    out = []
    for b in bits:
        fb = sr[6] ^ sr[3]
        out.append(fb ^ b)
        sr = [fb] + sr[:-1]
    return out


def _descramble(bits):
    x = [0] * 7
    x[0] = bits[2] ^ bits[6]
    x[1] = bits[1] ^ bits[5]
    x[2] = bits[0] ^ bits[4]
    x[3] = x[0] ^ bits[3]
    x[4] = x[1] ^ bits[2]
    x[5] = x[2] ^ bits[1]
    x[6] = x[3] ^ bits[0]
    out = []
    for b in bits:
        fb = x[6] ^ x[3]
        out.append(fb ^ b)
        x = [fb] + x[:-1]
    return out


def _map_syms(bits, n_bpsc):
    if n_bpsc == 1:
        return [1.0 + 0j if b else -1.0 + 0j for b in bits]
    if n_bpsc == 2:
        tbl = {0: -1.0, 1: 1.0}
        return [(tbl[bits[i]] + 1j * tbl[bits[i + 1]]) / np.sqrt(2.0) for i in range(0, len(bits), 2)]
    if n_bpsc == 4:
        g2 = {(0, 0): -3.0, (0, 1): -1.0, (1, 1): 1.0, (1, 0): 3.0}
        return [
            (g2[(bits[i], bits[i + 1])] + 1j * g2[(bits[i + 2], bits[i + 3])]) / np.sqrt(10.0)
            for i in range(0, len(bits), 4)
        ]
    raise ValueError(f'Unsupported n_bpsc={n_bpsc}')


def _demodulate(carriers, rate):
    n_bpsc, _, _ = RATE_PARAMETERS[rate]
    if n_bpsc == 1:
        return [1 if c.real > 0 else 0 for c in carriers]
    if n_bpsc == 2:
        out = []
        for c in carriers:
            out.append(1 if c.real > 0 else 0)
            out.append(1 if c.imag > 0 else 0)
        return out
    if n_bpsc == 4:
        t = 2.0 / np.sqrt(10.0)
        out = []
        for c in carriers:
            out.append(1 if c.real > 0 else 0)
            out.append(1 if abs(c.real) < t else 0)
            out.append(1 if c.imag > 0 else 0)
            out.append(1 if abs(c.imag) < t else 0)
        return out
    raise ValueError(f'Unsupported n_bpsc={n_bpsc}')


def _ofdm_mod_symbol(sc48, pol):
    freq = np.zeros(64, dtype=complex)
    for sc, val in zip(DATA_SC, sc48):
        freq[FFT_MAPPING[sc]] = val
    for sc, pv in zip(PILOT_SUBCARRIERS, [1, 1, 1, -1]):
        freq[FFT_MAPPING[sc]] = pv * pol
    ts = np.fft.ifft(freq, 64)
    return np.concatenate([ts[48:64], ts])


def _viterbi_decode(bits, terminated=True):
    g_polys = (0o155, 0o117)
    nstates = 64
    out = np.zeros((nstates, 2, 2), dtype=int)
    nxt = np.zeros((nstates, 2), dtype=int)
    for s in range(nstates):
        for b in range(2):
            reg = ((s << 1) | b) & 0x7F
            out[s, b, 0] = (reg & g_polys[0]).bit_count() & 1
            out[s, b, 1] = (reg & g_polys[1]).bit_count() & 1
            nxt[s, b] = reg & 0x3F
    nsteps = len(bits) // 2
    pm = np.full(nstates, 1e9)
    pm[0] = 0.0
    paths = []
    for t in range(nsteps):
        r0, r1 = bits[2 * t], bits[2 * t + 1]
        npm = np.full(nstates, 1e9)
        dec = np.zeros(nstates, dtype=int)
        for s in range(nstates):
            if pm[s] >= 1e9:
                continue
            for b in range(2):
                cost = (0 if r0 == 2 else (r0 != out[s, b, 0])) + (0 if r1 == 2 else (r1 != out[s, b, 1]))
                m = pm[s] + cost
                ns = nxt[s, b]
                if m < npm[ns]:
                    npm[ns] = m
                    dec[ns] = b * 64 + s
        pm = npm
        paths.append(dec)
    st = 0 if terminated else int(np.argmin(pm))
    res = []
    for t in range(nsteps - 1, -1, -1):
        d = int(paths[t][st])
        res.append(d // 64)
        st = d % 64
    return res[::-1]


def build_80211a_frame(payload_bytes, rate=24, with_fcs=True):
    """Synthesize an IEEE 802.11a baseband waveform (rate 6/12/24 Mbps)."""
    if rate not in (6, 12, 24):
        raise ValueError('Self-contained TX supports rate-1/2 codes (6, 12, 24 Mbps)')
    psdu = bytes(payload_bytes)
    if with_fcs:
        psdu = psdu + (zlib.crc32(psdu) & 0xFFFFFFFF).to_bytes(4, 'little')
    nbytes = len(psdu)
    n_bpsc, n_cbps, n_dbps = RATE_PARAMETERS[rate]

    sig = MBPS_TO_RATE_BITS[rate] + [0] + [(nbytes >> b) & 1 for b in range(12)]
    sig.append(sum(sig) & 1)
    sig.extend([0] * 6)
    sig_sym = _map_syms(_interleave(_conv_encode_half(sig), 6), 1)
    wave_syms = [_ofdm_mod_symbol(sig_sym, POLARITY[0])]

    psdu_bits = [(psdu[k] >> b) & 1 for k in range(nbytes) for b in range(8)]
    uncoded = [0] * 16 + psdu_bits + [0] * 6
    npad = (-len(uncoded)) % n_dbps
    uncoded.extend([0] * npad)
    nsym = len(uncoded) // n_dbps
    scr = _scramble(uncoded)
    for k in range(6):
        scr[16 + nbytes * 8 + k] = 0
    coded = _interleave(_conv_encode_half(scr), rate)
    data_syms = _map_syms(coded, n_bpsc)
    for s in range(nsym):
        wave_syms.append(_ofdm_mod_symbol(data_syms[s * 48:(s + 1) * 48], POLARITY[(s + 1) % 127]))

    wf = np.concatenate([STF_160, LTF_160] + wave_syms)
    return wf, psdu


def build_he_rlsig_burst():
    """Synthesize a Wi-Fi 6 (802.11ax) preamble burst with L-SIG + exact RL-SIG repeat."""
    wf_base, _ = build_80211a_frame(b'WIFI6_HE_RLSIG_HW_BURST', rate=6, with_fcs=True)
    l_stf_ltf_lsig = wf_base[:400]
    rlsig = wf_base[320:400]
    he_tail = wf_base[400:560]
    return np.concatenate([l_stf_ltf_lsig, rlsig, he_tail])


def find_lts_packets(iq, stride=2):
    """Find candidate packet start indices via twin-peak 64-sample LTS correlation."""
    n = len(iq)
    idxs = list(range(0, max(0, n - 64), stride))
    if not idxs:
        return []
    nl = np.linalg.norm(LTS_64)
    cc = np.zeros(len(idxs))
    for k, i in enumerate(idxs):
        seg = iq[i:i + 64]
        cc[k] = abs(np.sum(seg * np.conj(LTS_64))) / (np.linalg.norm(seg) * nl + 1e-12)
    peaks = [(idxs[k], cc[k]) for k in range(1, len(cc) - 1) if cc[k] > 0.5 and cc[k] >= cc[k - 1] and cc[k] >= cc[k + 1]]
    starts = []
    for i, (p1, v1) in enumerate(peaks):
        for p2, v2 in peaks[i + 1:]:
            if abs((p2 - p1) - 64) <= stride:
                st = p1 - 32 - 160
                if st >= 0:
                    starts.append((st, (v1 + v2) / 2.0))
                break
    return sorted(starts, key=lambda x: -x[1])


def decode_80211a_frame(iq, start):
    """Decode one 802.11a frame starting at *start* and verify SIGNAL/SERVICE/FCS."""
    samples = iq[start:]
    if len(samples) < 400:
        return None
    sts = samples[80:160]
    coarse = cmath.phase(sum(sts[i] * sts[i + 16].conjugate() for i in range(len(sts) - 16))) / 16.0
    lts = np.array([c * cmath.exp(complex(0, nn * coarse)) for nn, c in enumerate(samples[192:320])])
    lts1 = np.fft.fft(lts[:64])
    lts2 = np.fft.fft(lts[64:128])
    gain = {c: (lts1[FFT_MAPPING[c]] + lts2[FFT_MAPPING[c]]) / 2.0 * LTS_REF[c] for c in SUBCARRIERS}
    data = np.array([c * cmath.exp(complex(0, nn * coarse)) for nn, c in enumerate(samples[320:], start=128)])

    def get_sym(sidx):
        idx = sidx * 80
        if idx + 80 > len(data):
            return None
        sym = np.fft.fft(data[idx + 16:idx + 80])
        symd = {c: sym[FFT_MAPPING[c]] for c in SUBCARRIERS}
        pol = POLARITY[sidx % len(POLARITY)]
        for c, pp in zip(PILOT_SUBCARRIERS, [pol, pol, pol, -pol]):
            symd[c] *= pp
        beta = cmath.phase(sum(symd[c].conjugate() * gain[c] for c in PILOT_SUBCARRIERS))
        rot = cmath.exp(complex(0, beta))
        return [(symd[c] * rot) / gain[c] for c in DATA_SC if abs(gain[c]) > 1e-12]

    sig_c = get_sym(0)
    if sig_c is None or len(sig_c) < 48:
        return None
    sig_dec = _viterbi_decode(_deinterleave([1 if c.real > 0 else 0 for c in sig_c], 6), terminated=True)
    sig24 = sig_dec[:24]
    sbits = ''.join(map(str, sig24))
    rate = RATE_BITS_TO_MBPS.get(sbits[:4], 0)
    length = int(sbits[5:17][::-1], 2)
    parity_ok = (sum(sig24[:18]) % 2) == 0
    tail_ok = sbits[18:] == '000000'
    if not (rate in (6, 12, 24) and parity_ok and tail_ok and 4 <= length < 4096):
        return {'rate': rate, 'len': length, 'parity_ok': parity_ok, 'tail_ok': tail_ok, 'fcs_ok': False}

    _, _, n_dbps = RATE_PARAMETERS[rate]
    nsym = int(np.ceil((16 + length * 8 + 6) / n_dbps))
    all_c = []
    for s in range(nsym):
        carr = get_sym(s + 1)
        if carr is None or len(carr) < 48:
            return None
        all_c.extend(carr)
    dec = _viterbi_decode(_deinterleave(_demodulate(all_c, rate), rate), terminated=False)
    descr = _descramble(dec)
    if len(descr) < 16 + length * 8:
        return None
    service_ok = all(b == 0 for b in descr[:16])
    psdu_bits = descr[16:16 + length * 8]
    psdu = bytes(sum(psdu_bits[k * 8 + b] << b for b in range(8)) for k in range(length))
    fcs_ok = (zlib.crc32(psdu[:-4]) & 0xFFFFFFFF) == int.from_bytes(psdu[-4:], 'little')
    return {
        'rate': rate,
        'len': length,
        'parity_ok': parity_ok,
        'tail_ok': tail_ok,
        'service_ok': service_ok,
        'fcs_ok': fcs_ok,
        'psdu': psdu,
    }


def ensure_askpass(password):
    """Prepare non-interactive SSH_ASKPASS environment."""
    env = os.environ.copy()
    if env.get('SSH_ASKPASS'):
        env.setdefault('SSH_ASKPASS_REQUIRE', 'force')
        env.setdefault('DISPLAY', ':0')
        return env, None
    fd, path = tempfile.mkstemp(prefix='fpga_ask_')
    with os.fdopen(fd, 'w') as fh:
        fh.write(f'#!/bin/sh\necho {password}\n')
    os.chmod(path, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
    env['SSH_ASKPASS'] = path
    env['SSH_ASKPASS_REQUIRE'] = 'force'
    env.setdefault('DISPLAY', ':0')
    return env, path


def bsh(ip, user, env, cmd):
    """Execute *cmd* over SSH and return stripped stdout."""
    res = subprocess.run(
        [
            'ssh',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'ConnectTimeout=5',
            '-o', 'LogLevel=ERROR',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            f'{user}@{ip}',
            cmd,
        ],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def devmem_r(ip, user, env, offset):
    return int(bsh(ip, user, env, f'devmem 0x{BASE + offset:08X}'), 16)


def devmem_w(ip, user, env, offset, val):
    bsh(ip, user, env, f'devmem 0x{BASE + offset:08X} 32 0x{val:08X}')


def read_mailbox_psdu(ip, user, env, nbytes):
    """Read *nbytes* of the head packet from 0x43C0_0800..0xFFC in one SSH call."""
    nwords = (nbytes + 3) // 4
    if nwords <= 0:
        return b''
    out = bsh(
        ip, user, env,
        f'w=0; while [ $w -lt {nwords} ]; do '
        f'devmem $(printf "0x%08X" $((0x{BASE + 0x800:08X} + w * 4))); '
        f'w=$((w + 1)); done',
    )
    words = [int(tok, 16) for tok in out.splitlines() if tok.strip()]
    raw = b''.join(w.to_bytes(4, 'little') for w in words)
    return raw[:nbytes]


def decode_pkt_meta(reg_val):
    return {
        'fcs_ok': bool((reg_val >> 31) & 1),
        'he_flag': bool((reg_val >> 30) & 1),
        'rate_code': (reg_val >> 24) & 0xF,
        'overflow': bool((reg_val >> 23) & 1),
        'pkt_avail_cnt': (reg_val >> 20) & 0x7,
        'psdu_len': reg_val & 0xFFF,
    }


def s32(val):
    val &= 0xFFFFFFFF
    return val - 0x100000000 if (val & 0x80000000) else val


def scale_to_tx_complex64(wf, peak_lsb=1400.0):
    pk = max(1e-12, float(max(np.max(np.abs(wf.real)), np.max(np.abs(wf.imag)))))
    iq12_i = np.clip(np.round(wf.real * (peak_lsb / pk)), -2047, 2047).astype(np.int16)
    iq12_q = np.clip(np.round(wf.imag * (peak_lsb / pk)), -2047, 2047).astype(np.int16)
    return ((iq12_i + 1j * iq12_q) / 2048.0).astype(np.complex64)


def start_cyclic_tx(ip, tx_c, sample_rate, freq_hz):
    tb = gr.top_block()
    src = blocks.vector_source_c(tx_c.tolist(), True)
    sink = iio.fmcomms2_sink_fc32(f'ip:{ip}', [True, True], len(tx_c), True)
    sink.set_samplerate(int(sample_rate))
    sink.set_bandwidth(int(sample_rate * 0.9))
    sink.set_frequency(int(freq_hz))
    sink.set_attenuation(0, 10.0)
    sink.set_filter_params('Off', '', 0, 0)
    tb.connect(src, sink)
    tb.start()
    return tb


def stop_cyclic_tx(tb):
    if tb is not None:
        try:
            tb.stop()
            tb.wait()
            tb.disconnect_all()
        except Exception:
            pass
    gc.collect()


def capture_rx(ip, num_samples=32768):
    raw = subprocess.check_output(
        [
            'iio_readdev',
            '-u', f'ip:{ip}',
            '-b', '16384',
            '-s', str(num_samples),
            'cf-ad9361-lpc',
            'voltage0',
            'voltage1',
        ]
    )
    return np.frombuffer(raw, dtype='<i2').reshape(-1, 2)


def run_test(ip, user, password, sample_rate, freq_hz):
    """Execute live hardware verification on PlutoSky ofdm_phy."""
    env, tmp_ask = ensure_askpass(password)
    phy_dev = None
    adc_dev = None
    orig_rate = None
    tb = None
    try:
        magic = devmem_r(ip, user, env, 0x00)
        version = devmem_r(ip, user, env, 0x04)
        status = devmem_r(ip, user, env, 0x1C)
        if magic != EXPECTED_MAGIC or version != EXPECTED_VERSION or (status & 1) != 1:
            raise RuntimeError(
                f'Unexpected CSR identity/status: MAGIC=0x{magic:08X} VER=0x{version:08X} STATUS=0x{status:08X}'
            )

        phy_dev = bsh(
            ip, user, env,
            'for d in /sys/bus/iio/devices/iio:device*; do '
            '[ "$(cat $d/name 2>/dev/null)" = ad9361-phy ] && basename $d && break; done',
        )
        adc_dev = bsh(
            ip, user, env,
            'for d in /sys/bus/iio/devices/iio:device*; do '
            '[ "$(cat $d/name 2>/dev/null)" = cf-ad9361-lpc ] && basename $d && break; done',
        )
        orig_rate = bsh(ip, user, env, f'cat /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')

        # Ensure AD9361 FIR and FPGA rx_fir_decimator are bypassed at raw 20 MSPS
        bsh(
            ip, user, env,
            f'echo 0 > /sys/bus/iio/devices/{phy_dev}/in_out_voltage_filter_fir_en 2>/dev/null || true; '
            f'echo {int(sample_rate)} > /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency; '
            f'echo {int(sample_rate)} > /sys/bus/iio/devices/{adc_dev}/in_voltage_sampling_frequency 2>/dev/null || true; '
            f'echo 1 > /sys/kernel/debug/iio/{phy_dev}/loopback',
        )

        devmem_w(ip, user, env, 0x0C, 0x00000083)        # Safe bypass on DFE path
        devmem_w(ip, user, env, 0x58, 0x00A00320)        # pre_ltf=160, frame_samples=800
        devmem_w(ip, user, env, 0x50, 0x00000127)        # mon | gate | cfo_comp | he_detect | dec_en

        rng = np.random.default_rng(0x0FD3C101)
        buf_len = 16384

        # 1) Idle-noise gating verification (pure low-power noise must produce 0 gated samples)
        idle_only = (4.0 * (rng.standard_normal(buf_len) + 1j * rng.standard_normal(buf_len)) / 2048.0).astype(np.complex64)
        tb = start_cyclic_tx(ip, idle_only, sample_rate, freq_hz)
        time.sleep(0.25)
        devmem_w(ip, user, env, 0x18, 0x00000001)        # Clear stats & packet ring
        time.sleep(0.25)
        idle_rx_cnt = devmem_r(ip, user, env, 0x34)
        idle_stf_cnt = devmem_r(ip, user, env, 0x60)
        idle_lts_cnt = devmem_r(ip, user, env, 0x64)
        idle_out_cnt = devmem_r(ip, user, env, 0x70)
        idle_lsig_cnt = devmem_r(ip, user, env, 0x74)
        idle_fcs_ok_cnt = devmem_r(ip, user, env, 0x78)
        stop_cyclic_tx(tb)
        tb = None

        # 2) Real 802.11a 24 Mbps frame + idle noise gap + RX DMA decode + HW 0x800 mailbox check
        payload_msg = b'PLUTOSKY_OFDM_PHY_HW_LOOPBACK_C2'
        wf_11a, expected_psdu = build_80211a_frame(payload_msg, rate=24, with_fcs=True)
        tx_pkt_c = scale_to_tx_complex64(wf_11a, peak_lsb=1400.0)
        noise_11a = (4.0 * (rng.standard_normal(buf_len) + 1j * rng.standard_normal(buf_len)) / 2048.0).astype(np.complex64)
        noise_11a[512:512 + len(tx_pkt_c)] = tx_pkt_c

        tb = start_cyclic_tx(ip, noise_11a, sample_rate, freq_hz)
        time.sleep(0.25)
        devmem_w(ip, user, env, 0x18, 0x00000001)
        time.sleep(0.25)
        rx_dma = capture_rx(ip, num_samples=32768)
        pkt_rx_cnt = devmem_r(ip, user, env, 0x34)
        pkt_stf_cnt = devmem_r(ip, user, env, 0x60)
        pkt_lts_cnt = devmem_r(ip, user, env, 0x64)
        pkt_out_cnt = devmem_r(ip, user, env, 0x70)
        pkt_last_cfo = s32(devmem_r(ip, user, env, 0x6C))
        hw_lsig_cnt = devmem_r(ip, user, env, 0x74)
        hw_fcs_ok_cnt = devmem_r(ip, user, env, 0x78)
        hw_fcs_bad_cnt = devmem_r(ip, user, env, 0x7C)
        hw_last_sig = devmem_r(ip, user, env, 0x80)
        hw_fifo_stat = devmem_r(ip, user, env, 0x84)
        stop_cyclic_tx(tb)
        tb = None

        hw_meta_24 = decode_pkt_meta(hw_fifo_stat)
        hw_psdu_24 = read_mailbox_psdu(ip, user, env, hw_meta_24['psdu_len']) if hw_meta_24['pkt_avail_cnt'] > 0 else b''
        hw_24_match = (
            hw_lsig_cnt >= 5
            and hw_fcs_ok_cnt >= 5
            and hw_fcs_bad_cnt == 0
            and hw_meta_24['pkt_avail_cnt'] >= 1
            and hw_meta_24['fcs_ok']
            and hw_meta_24['rate_code'] == 0x9
            and hw_meta_24['psdu_len'] == len(expected_psdu)
            and hw_psdu_24 == expected_psdu
        )
        devmem_w(ip, user, env, 0x84, 0x00000001)        # Pop head packet slot
        hw_fifo_after_pop = decode_pkt_meta(devmem_r(ip, user, env, 0x84))
        hw_pop_ok = hw_fifo_after_pop['pkt_avail_cnt'] < hw_meta_24['pkt_avail_cnt']

        rx_z = rx_dma[:, 0].astype(np.float64) + 1j * rx_dma[:, 1].astype(np.float64)
        decoded_ok = False
        decoded_info = {}
        for st, _score in find_lts_packets(rx_z)[:12]:
            res = decode_80211a_frame(rx_z, st)
            if res and res.get('service_ok') and res.get('fcs_ok') and res.get('psdu') == expected_psdu:
                decoded_ok = True
                decoded_info = {
                    'rate_mbps': res['rate'],
                    'psdu_len': res['len'],
                    'service_ok': True,
                    'fcs_ok': True,
                    'payload_match': True,
                }
                break

        # 3) Passive-mode (gate_en=0, dec_en=1) 12 Mbps QPSK HW decode + 0x800 mailbox check
        devmem_w(ip, user, env, 0x50, 0x00000101)        # mon_en | dec_en (passive DMA bypass)
        payload_12m = b'PLUTOSKY_PASSIVE_12M_QPSK_V4'
        wf_12m, expected_psdu_12m = build_80211a_frame(payload_12m, rate=12, with_fcs=True)
        tx_12m_c = scale_to_tx_complex64(wf_12m, peak_lsb=1400.0)
        noise_12m = (4.0 * (rng.standard_normal(buf_len) + 1j * rng.standard_normal(buf_len)) / 2048.0).astype(np.complex64)
        noise_12m[512:512 + len(tx_12m_c)] = tx_12m_c

        tb = start_cyclic_tx(ip, noise_12m, sample_rate, freq_hz)
        time.sleep(0.25)
        devmem_w(ip, user, env, 0x18, 0x00000001)
        time.sleep(0.25)
        p12_out_cnt = devmem_r(ip, user, env, 0x70)
        p12_lsig_cnt = devmem_r(ip, user, env, 0x74)
        p12_fcs_ok_cnt = devmem_r(ip, user, env, 0x78)
        p12_fcs_bad_cnt = devmem_r(ip, user, env, 0x7C)
        p12_fifo_stat = devmem_r(ip, user, env, 0x84)
        stop_cyclic_tx(tb)
        tb = None

        hw_meta_12 = decode_pkt_meta(p12_fifo_stat)
        hw_psdu_12 = read_mailbox_psdu(ip, user, env, hw_meta_12['psdu_len']) if hw_meta_12['pkt_avail_cnt'] > 0 else b''
        hw_12_match = (
            p12_out_cnt == 0
            and p12_lsig_cnt >= 5
            and p12_fcs_ok_cnt >= 5
            and p12_fcs_bad_cnt == 0
            and hw_meta_12['pkt_avail_cnt'] >= 1
            and hw_meta_12['fcs_ok']
            and hw_meta_12['rate_code'] == 0xA
            and hw_meta_12['psdu_len'] == len(expected_psdu_12m)
            and hw_psdu_12 == expected_psdu_12m
        )

        # 4) Wi-Fi 6 (802.11ax) RL-SIG burst -> OFDM_HE_CNT increments
        devmem_w(ip, user, env, 0x50, 0x00000127)
        wf_he = build_he_rlsig_burst()
        tx_he_c = scale_to_tx_complex64(wf_he, peak_lsb=1400.0)
        noise_he = (4.0 * (rng.standard_normal(buf_len) + 1j * rng.standard_normal(buf_len)) / 2048.0).astype(np.complex64)
        noise_he[512:512 + len(tx_he_c)] = tx_he_c

        tb = start_cyclic_tx(ip, noise_he, sample_rate, freq_hz)
        time.sleep(0.25)
        devmem_w(ip, user, env, 0x18, 0x00000001)
        time.sleep(0.25)
        he_stf_cnt = devmem_r(ip, user, env, 0x60)
        he_lts_cnt = devmem_r(ip, user, env, 0x64)
        he_cnt = devmem_r(ip, user, env, 0x68)
        he_status = devmem_r(ip, user, env, 0x5C)
        stop_cyclic_tx(tb)
        tb = None

        gate_ratio = float(pkt_out_cnt) / max(1.0, float(pkt_rx_cnt))
        cfo_hz = (pkt_last_cfo / 1048576.0) * float(sample_rate)

        passed = (
            magic == EXPECTED_MAGIC
            and version == EXPECTED_VERSION
            and idle_rx_cnt > 500_000
            and idle_stf_cnt == 0
            and idle_lts_cnt == 0
            and idle_out_cnt == 0
            and idle_lsig_cnt == 0
            and idle_fcs_ok_cnt == 0
            and pkt_stf_cnt >= 5
            and pkt_lts_cnt >= 5
            and pkt_out_cnt > 0
            and gate_ratio < 0.20
            and decoded_ok
            and hw_24_match
            and hw_pop_ok
            and hw_12_match
            and he_lts_cnt >= 5
            and he_cnt >= 1
        )

        return {
            'board_ip': ip,
            'magic': f'0x{magic:08X}',
            'version': f'0x{version:08X}',
            'sample_rate_hz': int(sample_rate),
            'idle_gate_check': {
                'rx_sample_cnt': idle_rx_cnt,
                'stf_cnt': idle_stf_cnt,
                'lts_cnt': idle_lts_cnt,
                'out_smp_cnt': idle_out_cnt,
                'lsig_cnt': idle_lsig_cnt,
                'fcs_ok_cnt': idle_fcs_ok_cnt,
            },
            'dot11a_24mbps': {
                'rx_sample_cnt': pkt_rx_cnt,
                'stf_cnt': pkt_stf_cnt,
                'lts_cnt': pkt_lts_cnt,
                'out_smp_cnt': pkt_out_cnt,
                'gate_duty_ratio': round(gate_ratio, 4),
                'last_cfo_bam20': pkt_last_cfo,
                'last_cfo_hz': round(cfo_hz, 1),
                'decoded_ok': decoded_ok,
                'decode': decoded_info,
                'hw_decoder': {
                    'lsig_cnt': hw_lsig_cnt,
                    'fcs_ok_cnt': hw_fcs_ok_cnt,
                    'fcs_bad_cnt': hw_fcs_bad_cnt,
                    'last_sig': f'0x{hw_last_sig:08X}',
                    'fifo_status': f'0x{hw_fifo_stat:08X}',
                    'psdu_match': hw_24_match,
                    'pop_ok': hw_pop_ok,
                },
            },
            'passive_12mbps': {
                'out_smp_cnt': p12_out_cnt,
                'lsig_cnt': p12_lsig_cnt,
                'fcs_ok_cnt': p12_fcs_ok_cnt,
                'fcs_bad_cnt': p12_fcs_bad_cnt,
                'fifo_status': f'0x{p12_fifo_stat:08X}',
                'psdu_match': hw_12_match,
            },
            'wifi6_he_rlsig': {
                'stf_cnt': he_stf_cnt,
                'lts_cnt': he_lts_cnt,
                'he_cnt': he_cnt,
                'ofdm_status': f'0x{he_status:08X}',
            },
            'passed': bool(passed),
        }
    finally:
        stop_cyclic_tx(tb)
        try:
            devmem_w(ip, user, env, 0x0C, 0x00000083)
            devmem_w(ip, user, env, 0x50, 0x00000101)
            devmem_w(ip, user, env, 0x58, 0x00A00320)
        except Exception:
            pass
        if phy_dev:
            try:
                bsh(ip, user, env, f'echo 0 > /sys/kernel/debug/iio/{phy_dev}/loopback')
            except Exception:
                pass
            if orig_rate:
                try:
                    bsh(ip, user, env, f'echo {orig_rate} > /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')
                except Exception:
                    pass
        if tmp_ask and os.path.exists(tmp_ask):
            os.unlink(tmp_ask)


def main():
    ap = argparse.ArgumentParser(description='Live hardware verification for user_slot_ofdm_phy.')
    ap.add_argument('--board-ip', required=True)
    ap.add_argument('--user', default=os.environ.get('BOARD_USER', 'root'))
    ap.add_argument('--password', default=os.environ.get('BOARD_PASS', 'analog'))
    ap.add_argument('--sample-rate', type=int, default=20_000_000)
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--output', default=None)
    args = ap.parse_args()

    res = run_test(args.board_ip, args.user, args.password, args.sample_rate, args.freq)
    text = json.dumps(res, indent=2) + '\n'
    if args.output:
        out_p = Path(args.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(text)
    print(text, end='')
    raise SystemExit(0 if res['passed'] else 1)


if __name__ == '__main__':
    main()
