#!/usr/bin/env python3
"""Minimal python3 reference decoder following openofdm decode.py logic exactly.
Validates golden captures; produces intermediate-stage ground truth for comparison
against the octave models. Not a port of commpy — viterbi implemented in numpy."""
import numpy as np, sys, cmath

SUBCARRIERS = list(range(-26, 0)) + list(range(1, 27))
FFT_MAPPING = dict((c, c if c > 0 else 64 + c) for c in SUBCARRIERS)
LTS_REF = dict(zip(SUBCARRIERS,
    [1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,
     1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1]))
PILOT_SUBCARRIERS = [-21, -7, 7, 21]
POLARITY = [1,1,1,1,-1,-1,-1,1,-1,-1,-1,-1,1,1,-1,1,-1,-1,1,1,-1,1,1,-1,1,1,1,1,1,1,-1,1,1,1,-1,1,1,-1,-1,1,
            1,1,-1,1,-1,-1,-1,1,-1,1,-1,-1,1,-1,-1,1,1,1,1,1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,-1,-1,-1,1,1,-1,-1,
            -1,-1,1,-1,-1,1,-1,1,1,1,1,-1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,-1,1,1,-1,1,1,1,1,-1,-1,1,-1,-1,-1,
            1,1,1,-1,-1,-1,-1,-1,-1,-1]
RATE_PARAMETERS = {6:(1,48,24),9:(1,48,36),12:(2,96,48),18:(2,96,72),24:(4,192,96),36:(4,192,144),48:(6,288,192),54:(6,288,216)}
RATE_BITS = {'1101':6,'1111':9,'0101':12,'0111':18,'1001':24,'1011':36,'0001':48,'0011':54}

def viterbi_decode(bits, tb_depth=35):
    """hard-decision viterbi, K=7, polynomials 0o133, 0o171; bits: flat array of 0/1 (2 = erasure).
    matches commpy convention: pairs (g0-output, g1-output) per input bit."""
    G = [0o133, 0o171]
    nstates = 64
    # precompute output pair for each (state, input)
    out = np.zeros((nstates, 2, 2), dtype=int)
    nxt = np.zeros((nstates, 2), dtype=int)
    for s in range(nstates):
        for b in range(2):
            reg = (s << 1) | b   # shift in new bit, MSB oldest — commpy uses this conv
            x = reg & 0x7f
            for gi, g in enumerate(G):
                out[s, b, gi] = bin(x & g).count('1') % 2
            nxt[s, b] = (reg >> 1) & 0x3f
    bits = np.asarray(bits)
    nsteps = len(bits) // 2
    pm = np.full(nstates, 1e9)
    pm[0] = 0.0
    paths = []
    for t in range(nsteps):
        r0, r1 = bits[2*t], bits[2*t+1]
        npm = np.full(nstates, 1e9)
        decision = np.zeros(nstates, dtype=int)
        for s in range(nstates):
            if pm[s] >= 1e9: continue
            for b in range(2):
                cost = 0
                if r0 != 2: cost += (r0 != out[s,b,0])
                if r1 != 2: cost += (r1 != out[s,b,1])
                m = pm[s] + cost
                ns = nxt[s, b]
                if m < npm[ns]:
                    npm[ns] = m
                    decision[ns] = b * 64 + s   # encode input bit + prev state
        pm = npm
        paths.append(decision)
    # traceback from best final state
    st = int(np.argmin(pm))
    res = []
    for t in range(nsteps-1, -1, -1):
        d = paths[t][st]
        res.append(d // 64)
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

def depuncture_viterbi(bits, rate):
    if rate in (9, 18, 36, 54):
        nb = []
        for i in range(0, len(bits), 12):
            nb.extend(bits[i:i+3]); nb.extend([2,2])
            nb.extend(bits[i+3:i+7]); nb.extend([2,2])
            nb.extend(bits[i+7:i+11]); nb.extend([2,2])
            nb.append(bits[i+11])
        bits = nb
    elif rate == 48:
        nb = []
        for i in range(0, len(bits), 9):
            nb.extend(bits[i:i+3]); nb.append(2)
            nb.extend(bits[i+3:i+6]); nb.append(2)
            nb.extend(bits[i+6:i+9]); nb.append(2)
        bits = nb
    extended = [0]*2 + list(bits) + [0]*12
    return viterbi_decode(extended)[:-7]

def descramble(bits):
    X = [0]*7
    X[0] = bits[2] ^ bits[6]
    X[1] = bits[1] ^ bits[5]
    X[2] = bits[0] ^ bits[4]
    X[3] = X[0] ^ bits[3]
    X[4] = X[1] ^ bits[2]
    X[5] = X[2] ^ bits[1]
    X[6] = X[3] ^ bits[0]
    out = []
    for b in bits:
        fb = X[6] ^ X[3]
        out.append(fb ^ b)
        X = [fb] + X[:-1]
    return out

def demodulate(carriers, rate):
    if rate in (6, 9):
        return [1 if c.real > 0 else 0 for c in carriers]
    return None  # only BPSK needed for SIGNAL test here

def main(path, start):
    raw = np.fromfile(path, dtype='<i2').astype(float)
    iq = raw[0::2] + 1j*raw[1::2]
    samples = iq[start:]
    sts = samples[80:160]
    coarse = cmath.phase(sum(sts[i]*sts[i+16].conjugate() for i in range(len(sts)-16)))/16
    print('coarse offset rad/samp:', coarse, '=', coarse*20e6/(2*np.pi), 'Hz')
    freq_off = coarse
    data = np.array([c*cmath.exp(complex(0, n*freq_off)) for n, c in enumerate(samples[320:], start=128)])
    lts = samples[160+32:160+160]
    lts = np.array([c*cmath.exp(complex(0, n*coarse)) for n, c in enumerate(lts)])
    lts1 = np.fft.fft(lts[:64]); lts2 = np.fft.fft(lts[64:128])
    gain = dict((c, (lts1[FFT_MAPPING[c]]+lts2[FFT_MAPPING[c]])/2*LTS_REF[c]) for c in SUBCARRIERS)
    idx = 0
    pol_idx = 0
    symbol = np.fft.fft(data[idx+16:idx+80]); idx += 80
    symd = dict((c, symbol[FFT_MAPPING[c]]) for c in SUBCARRIERS)
    p = POLARITY[pol_idx]; pol_idx += 1
    for c, pp in zip(PILOT_SUBCARRIERS, [p,p,p,-p]):
        symd[c] *= pp
    prod_sum = sum(symd[c].conjugate()*gain[c] for c in PILOT_SUBCARRIERS)
    beta = cmath.phase(prod_sum)
    print('pilot offset beta:', beta)
    carriers = []
    for c in SUBCARRIERS:
        if c in PILOT_SUBCARRIERS: continue
        symd[c] *= cmath.exp(complex(0, beta))
        symd[c] /= gain[c]
        carriers.append(symd[c])
    bits = demodulate(carriers, 6)
    print('carrier bits:', ''.join(map(str,bits)))
    deint = deinterleave(bits, 6)
    print('deinterleaved:', ''.join(map(str,deint)))
    dec = depuncture_viterbi(deint, 6)
    print('viterbi out:', ''.join(map(str,dec)))
    sig24 = dec[:24]
    strbits = ''.join(map(str, sig24))
    rate_bits = strbits[:4]
    length = int(strbits[5:17][::-1], 2)
    parity_ok = sum(sig24[:18]) % 2 == 0
    print('rate bits:', rate_bits, '=', RATE_BITS.get(rate_bits, '?'), 'Mbps  len:', length, 'parity_ok:', parity_ok, 'tail:', strbits[18:])

if __name__ == '__main__':
    main(sys.argv[1], int(sys.argv[2]))
