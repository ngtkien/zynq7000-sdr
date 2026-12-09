"""Full 802.11a/g receive chain — validation harness for golden captures.
Follows openofdm decode.py logic; viterbi with corrected (validated) tap direction."""
import numpy as np

SUBCARRIERS = list(range(-26, 0)) + list(range(1, 27))
FFT_MAPPING = dict((c, c if c > 0 else 64 + c) for c in SUBCARRIERS)
LTS_REF = dict(zip(SUBCARRIERS,
    [1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,
     1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1]))
PILOT_SUBCARRIERS = [-21, -7, 7, 21]
# pilot polarity sequence, IEEE 802.11-2016 §17.3.5.7 (127 entries)
POLARITY = [1, 1, 1, 1, -1, -1, -1, 1, -1, -1, -1, -1, 1, 1, -1, 1, -1, -1, 1,
            1, -1, 1, 1, -1, 1, 1, 1, 1, 1, 1, -1, 1, 1, 1, -1, 1, 1, -1, -1, 1,
            1, 1, -1, 1, -1, -1, -1, 1, -1, 1, -1, -1, 1, -1, -1, 1, 1, 1, 1, 1,
            -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, -1, -1, -1, 1, 1, -1, -1,
            -1, -1, 1, -1, -1, 1, -1, 1, 1, 1, 1, -1, 1, -1, 1, -1, 1, -1, -1,
            -1, -1, -1, 1, -1, 1, 1, -1, 1, -1, 1, 1, 1, -1, -1, 1, -1, -1, -1,
            1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
assert len(POLARITY) == 127
RATE_PARAMETERS = {6:(1,48,24),9:(1,48,36),12:(2,96,48),18:(2,96,72),24:(4,192,96),36:(4,192,144),48:(6,288,192),54:(6,288,216)}
RATE_BITS = {'1101':6,'1111':9,'0101':12,'0111':18,'1001':24,'1011':36,'0001':48,'0011':54}

# corrected taps: bit-reversed polynomials (validated M-C1b brute force)
G0, G1 = 0o155, 0o117   # reversed 0o133, 0o171 in LSB-newest register convention

def viterbi(bits, terminated=False):
    """hard-decision viterbi K=7, corrected taps, erasure=2. register: bit0=newest.

    terminated=True forces the final traceback state to 0 — correct when the
    encoder input ended with the 6 zero tail bits and no further scrambled pad
    bits follow (e.g. the SIGNAL field). For DATA symbols scrambled pad bits
    follow the tail, so the final state is not guaranteed to be zero and we
    pick the minimum path-metric state instead.
    """
    out = np.zeros((64, 2, 2), dtype=int); nxt = np.zeros((64, 2), dtype=int)
    for s in range(64):
        for b in range(2):
            reg = ((s << 1) | b) & 0x7f
            out[s,b,0] = bin(reg & G0).count('1') % 2
            out[s,b,1] = bin(reg & G1).count('1') % 2
            nxt[s, b] = reg & 0x3f
    bits = np.asarray(bits)
    nsteps = len(bits)//2
    pm = np.full(64, 1e9); pm[0] = 0.0
    paths = []
    for t in range(nsteps):
        r0, r1 = bits[2*t], bits[2*t+1]
        npm = np.full(64, 1e9)
        dec = np.zeros(64, dtype=int)
        for s in range(64):
            if pm[s] >= 1e9: continue
            for b in range(2):
                cost = 0
                if r0 != 2: cost += (r0 != out[s,b,0])
                if r1 != 2: cost += (r1 != out[s,b,1])
                m = pm[s] + cost
                ns = nxt[s, b]
                if m < npm[ns]:
                    npm[ns] = m; dec[ns] = b*64 + s
        pm = npm
        paths.append(dec)
    st = 0 if terminated else int(np.argmin(pm))
    res = []
    for t in range(nsteps-1, -1, -1):
        d = paths[t][st]
        res.append(d//64)
        st = d % 64
    return res[::-1]

def deinterleave(in_bits, rate):
    n_bpsc, n_cbps, n_dbps = RATE_PARAMETERS[rate]
    n_col = 16; n_row = 3*n_bpsc
    s = max(n_bpsc//2, 1)
    first = dict((j, (s*(j//s)) + ((j + (n_col*j)//n_cbps) % s)) for j in range(n_cbps))
    second = dict((i, n_col*i - (n_cbps-1)*(i//n_row)) for i in range(n_cbps))
    out = [0]*len(in_bits)
    for n in range(len(in_bits)//n_cbps):
        for j in range(n_cbps):
            base = n*n_cbps
            out[base+second[first[j]]] = in_bits[base+j]
    return out

def depunc_viterbi(bits, rate, terminated=False):
    """depuncture per 802.11 puncturing patterns, then viterbi-decode.

    Input length must be an exact multiple of the puncturing block size —
    a mismatch indicates a framing error upstream, so raise instead of
    silently truncating.
    """
    if rate in (9, 18, 36, 54):
        # code rate 3/4: 12 coded bits per 9 data bits (3 blocks of 4 -> 3)
        if len(bits) % 12 != 0:
            raise ValueError('rate %d: input length %d not a multiple of 12' % (rate, len(bits)))
        nb = []
        for i in range(0, len(bits), 12):
            chunk = bits[i:i+12]
            nb.extend(chunk[0:3]); nb.extend([2,2])
            nb.extend(chunk[3:7]); nb.extend([2,2])
            nb.extend(chunk[7:11]); nb.extend([2,2])
            nb.append(chunk[11])
        bits = nb
    elif rate == 48:
        # code rate 2/3: 9 coded bits per 6 data bits (3 blocks of 3 -> 2)
        if len(bits) % 9 != 0:
            raise ValueError('rate 48: input length %d not a multiple of 9' % len(bits))
        nb = []
        for i in range(0, len(bits), 9):
            chunk = bits[i:i+9]
            nb.extend(chunk[0:3]); nb.append(2)
            nb.extend(chunk[3:6]); nb.append(2)
            nb.extend(chunk[6:9]); nb.append(2)
        bits = nb
    elif rate in (6, 12, 24):
        # code rate 1/2, unpunctured: 2 coded bits per data bit
        if len(bits) % 2 != 0:
            raise ValueError('rate %d: input length %d not even' % (rate, len(bits)))
    else:
        raise ValueError('unknown rate %r' % (rate,))
    if terminated:
        # the 6 zero tail bits are already present in the input — no extra
        # flush needed, and the final encoder state is known to be zero.
        return viterbi(list(bits), terminated=True)
    # Append erasure pairs (2), not hard zeros, so un-transmitted pad bits
    # do not bias the traceback away from the scrambled tail state.
    return viterbi(list(bits) + [2]*12, terminated=False)

def descramble(bits):
    # The first 7 scrambled input bits correspond to the all-zero SERVICE bits,
    # which lets us recover the 7-bit LFSR (x^7 + x^4 + 1) state directly,
    # per IEEE 802.11-2016 §17.3.5.5 / openofdm decode.py.
    if len(bits) < 7:
        raise ValueError("need at least 7 bits to recover scrambler state")
    X = [0]*7
    X[0] = bits[2]^bits[6]; X[1] = bits[1]^bits[5]; X[2] = bits[0]^bits[4]
    X[3] = X[0]^bits[3]; X[4] = X[1]^bits[2]; X[5] = X[2]^bits[1]; X[6] = X[3]^bits[0]
    out = []
    for b in bits:
        fb = X[6]^X[3]
        out.append(fb^b)
        X = [fb]+X[:-1]
    return out

def demodulate(carriers, rate):
    """demodulate LTS-equalized carriers to hard bits.

    `carriers` must already be equalized by the LTS channel estimate
    (division by gain[c] where |LTS_REF[c]| == 1), so they have unit average
    power matching the IEEE 802.11 normalization factors K_MOD: 1/sqrt(10)
    for 16-QAM and 1/sqrt(42) for 64-QAM. The slicing thresholds in
    slice_axis16/slice_axis64 therefore use exactly sqrt(10) and sqrt(42).
    """
    bits = []
    if rate in (6, 9):
        for c in carriers:
            bits.append(1 if c.real > 0 else 0)
    elif rate in (12, 18):
        for c in carriers:
            bits.append(1 if c.real > 0 else 0)
            bits.append(1 if c.imag > 0 else 0)
    elif rate in (24, 36):
        # 16-QAM: MSB-first stream of per-axis gray codes, unit-average-power carriers
        for c in carriers:
            bits.extend(slice_axis16(c.real) + slice_axis16(c.imag))
    elif rate in (48, 54):
        for c in carriers:
            bits.extend(slice_axis64(c.real) + slice_axis64(c.imag))
    return bits

def slice_axis16(v):
    # levels at +-1/sqrt(10) and +-3/sqrt(10); scaling by sqrt(10) gives
    # integer-ish levels +-1/+-3 with decision boundary at magnitude 2
    a = abs(v) * (10**0.5)
    return ([1] if v >= 0 else [0]) + [1 if a < 2 else 0]

def slice_axis64(v):
    # levels at +-1,3,5,7 / sqrt(42); gray (b1,b2) per distance: 10->1, 11->3, 01->5, 00->7
    a = abs(v) * (42**0.5)
    if a < 2: m = (1, 0)
    elif a < 4: m = (1, 1)
    elif a < 6: m = (0, 1)
    else: m = (0, 0)
    return [1 if v >= 0 else 0, m[0], m[1]]

def load(path):
    raw = np.fromfile(path, dtype='<i2').astype(float)
    return raw[0::2] + 1j*raw[1::2]


_lts_freq = np.zeros(64, dtype=complex)
for _c in SUBCARRIERS:
    _lts_freq[FFT_MAPPING[_c]] = LTS_REF[_c]
LTS_TIME = np.fft.ifft(_lts_freq)


def find_packets(iq, stride=1):
    """Normalized twin-peak LTS correlation; return [(sts_start, score), ...] sorted by score."""
    # Upcast to complex128 so float32 inputs do not suffer cumsum cancellation.
    iq = np.asarray(iq, dtype=np.complex128)
    n = len(iq)
    if n < 128:
        return []
    nl = np.linalg.norm(LTS_TIME)
    if stride == 1:
        xc_raw = np.correlate(iq, LTS_TIME, mode='valid')
        ep = np.concatenate(([0.0], np.cumsum(np.abs(iq) ** 2, dtype=np.float64)))
        seg_pow = np.maximum(ep[64:n + 1] - ep[:n - 63], 0.0)
        cc = np.abs(xc_raw) / (np.sqrt(seg_pow) * nl + 1e-12)
        starts = []
        for k in range(1, len(cc) - 65):
            if cc[k] > 0.5 and cc[k] >= cc[k - 1] and cc[k] >= cc[k + 1] and cc[k + 64] > 0.5:
                st = k - 32 - 160
                if st >= 0:
                    starts.append((st, float((cc[k] + cc[k + 64]) / 2.0)))
        return sorted(starts, key=lambda x: -x[1])
    idxs = list(range(0, n - 64, stride))
    cc = np.zeros(len(idxs))
    for k, i in enumerate(idxs):
        seg = iq[i:i + 64]
        cc[k] = abs(np.sum(seg * np.conj(LTS_TIME))) / (np.linalg.norm(seg) * nl + 1e-12)
    peaks = []
    for k in range(1, len(cc) - 1):
        if cc[k] > 0.5 and cc[k] >= cc[k - 1] and cc[k] >= cc[k + 1]:
            peaks.append((idxs[k], cc[k]))
    starts = []
    for i, (p1, v1) in enumerate(peaks):
        for p2, v2 in peaks[i + 1:]:
            if abs((p2 - p1) - 64) <= stride:
                starts.append((p1 - 32 - 160, (v1 + v2) / 2))
                break
    return sorted([s for s in starts if s[0] >= 0], key=lambda x: -x[1])
