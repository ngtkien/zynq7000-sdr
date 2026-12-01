"""SIGNAL-field validation against openofdm golden captures (packet detect +
CFO + channel estimate + SIGNAL decode sanity printout)."""
import argparse
import sys
from pathlib import Path

import numpy as np, cmath

from phy_blocks import (SUBCARRIERS, FFT_MAPPING, LTS_REF, PILOT_SUBCARRIERS,
                       POLARITY, RATE_PARAMETERS, RATE_BITS,
                       deinterleave, depunc_viterbi, load)

# reference LTS time-domain (replica 64 samples) — generate from LTS_REF
lts_freq = np.zeros(64, dtype=complex)
for c in SUBCARRIERS:
    lts_freq[FFT_MAPPING[c]] = LTS_REF[c]
lts_time = np.fft.ifft(lts_freq)

def find_packets(iq, stride=2):
    """normalized xcorr with LTS replica; return list of pair-validated STS start positions"""
    n = len(iq)
    idxs = list(range(0, n-64, stride))
    cc = np.zeros(len(idxs))
    norm_lts = np.linalg.norm(lts_time)
    for k, i in enumerate(idxs):
        seg = iq[i:i+64]
        cc[k] = abs(np.sum(seg * np.conj(lts_time))) / (np.linalg.norm(seg)*norm_lts + 1e-12)
    # find local maxima > 0.5
    peaks = []
    for k in range(1, len(cc)-1):
        if cc[k] > 0.5 and cc[k] >= cc[k-1] and cc[k] >= cc[k+1]:
            peaks.append((idxs[k], cc[k]))
    # validate pairs exactly 64 apart (within stride)
    starts = []
    for i, (p1, v1) in enumerate(peaks):
        for p2, v2 in peaks[i+1:]:
            if abs((p2 - p1) - 64) <= stride:
                starts.append((p1 - 32 - 160, (v1+v2)/2))
                break
    return [s for s in starts if s[0] >= 0]

def extract_symbols(iq, start, nsym):
    """returns list of 48 complex carrier values per symbol, starting at SIGNAL"""
    samples = iq[start:]
    sts = samples[80:160]
    coarse = cmath.phase(sum(sts[i]*sts[i+16].conjugate() for i in range(len(sts)-16)))/16
    data = np.array([c*cmath.exp(complex(0, nn*coarse)) for nn, c in enumerate(samples[320:], start=128)])
    lts = samples[160+32:160+160]
    lts = np.array([c*cmath.exp(complex(0, nn*coarse)) for nn, c in enumerate(lts)])
    lts1 = np.fft.fft(lts[:64]); lts2 = np.fft.fft(lts[64:128])
    gain = dict((c, (lts1[FFT_MAPPING[c]]+lts2[FFT_MAPPING[c]])/2*LTS_REF[c]) for c in SUBCARRIERS)
    out = []
    idx = 0
    for s in range(nsym):
        if idx+80 > len(data): break
        symbol = np.fft.fft(data[idx+16:idx+80]); idx += 80
        symd = dict((c, symbol[FFT_MAPPING[c]]) for c in SUBCARRIERS)
        p = POLARITY[s % len(POLARITY)]
        for c, pp in zip(PILOT_SUBCARRIERS, [p,p,p,-p]):
            symd[c] *= pp
        beta = cmath.phase(sum(symd[c].conjugate()*gain[c] for c in PILOT_SUBCARRIERS))
        carriers = []
        for c in SUBCARRIERS:
            if c in PILOT_SUBCARRIERS: continue
            symd[c] *= cmath.exp(complex(0, beta))
            symd[c] /= gain[c]
            carriers.append(symd[c])
        out.append(carriers)
    return out, coarse

def decode_signal(carriers):
    bits = [1 if c.real > 0 else 0 for c in carriers]
    deint = deinterleave(bits, 6)
    # SIGNAL ends with 6 zero tail bits and has no scrambled pad bits — terminated decode
    dec = depunc_viterbi(deint, 6, terminated=True)
    sig24 = dec[:24]
    strbits = ''.join(map(str, sig24))
    rate = RATE_BITS.get(strbits[:4], 0)
    length = int(strbits[5:17][::-1], 2)
    parity_ok = sum(sig24[:18]) % 2 == 0
    return rate, length, parity_ok, sig24

def main():
    ap = argparse.ArgumentParser()
    default_dir = Path(__file__).resolve().parents[4] / "thirdparty/open-sdr/openofdm/testing_inputs/conducted"
    ap.add_argument('--input-dir', default=str(default_dir))
    args = ap.parse_args()
    files = sorted(Path(args.input_dir).glob('dot11a_*.dat'))
    if not files:
        print(f'no captures found in {args.input_dir}')
        sys.exit(1)
    for path in files:
        iq = load(str(path))
        starts = find_packets(iq)
        name = path.name[:26]
        if not starts:
            print(f'{name}: no packets found')
            continue
        # use strongest packet
        start, v = max(starts, key=lambda x: x[1])
        syms, cfo = extract_symbols(iq, start, 4)
        if not syms:
            print(f'{name}: no symbols')
            continue
        rate, length, pok, sig = decode_signal(syms[0])
        print(f'{name}: start={start} rate={rate} len={length} parity_ok={pok} cfo={cfo*20e6/(2*np.pi):.0f}Hz nsyms_found={len(syms)}')

if __name__ == '__main__':
    main()
