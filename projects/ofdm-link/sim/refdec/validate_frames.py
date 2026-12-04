"""Full-frame validation against openofdm golden captures.

Decodes SIGNAL + PSDU for each capture and checks rate, SERVICE field and
FCS. Exits non-zero if any capture fails or no files match.
"""
import argparse
import re
import sys
import zlib
from pathlib import Path

import numpy as np, cmath

from phy_blocks import (SUBCARRIERS, FFT_MAPPING, LTS_REF, PILOT_SUBCARRIERS,
                       POLARITY, RATE_PARAMETERS, RATE_BITS,
                       deinterleave, depunc_viterbi, descramble, demodulate, load)

lts_freq = np.zeros(64, dtype=complex)
for c in SUBCARRIERS:
    lts_freq[FFT_MAPPING[c]] = LTS_REF[c]
lts_time = np.fft.ifft(lts_freq)

def find_packets(iq, stride=1):
    # Upcast to complex128 so float32 inputs do not suffer cumsum cancellation.
    iq = np.asarray(iq, dtype=np.complex128)
    n = len(iq)
    if n < 128:
        return []
    nl = np.linalg.norm(lts_time)
    if stride == 1:
        xc_raw = np.correlate(iq, lts_time, mode='valid')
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
        cc[k] = abs(np.sum(seg * np.conj(lts_time))) / (np.linalg.norm(seg) * nl + 1e-12)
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

def open_packet(iq, start):
    samples = iq[start:]
    sts = samples[80:160]
    coarse = cmath.phase(sum(sts[i]*sts[i+16].conjugate() for i in range(len(sts)-16)))/16
    data = np.array([c*cmath.exp(complex(0, nn*coarse)) for nn, c in enumerate(samples[320:], start=128)])
    lts = samples[160+32:160+160]
    lts = np.array([c*cmath.exp(complex(0, nn*coarse)) for nn, c in enumerate(lts)])
    lts1 = np.fft.fft(lts[:64]); lts2 = np.fft.fft(lts[64:128])
    gain = dict((c, (lts1[FFT_MAPPING[c]]+lts2[FFT_MAPPING[c]])/2*LTS_REF[c]) for c in SUBCARRIERS)
    return data, gain

def get_symbol(data, gain, sidx):
    idx = sidx*80
    if idx+80 > len(data): return None
    symbol = np.fft.fft(data[idx+16:idx+80])
    symd = dict((c, symbol[FFT_MAPPING[c]]) for c in SUBCARRIERS)
    p = POLARITY[sidx % len(POLARITY)]
    for c, pp in zip(PILOT_SUBCARRIERS, [p,p,p,-p]):
        symd[c] *= pp
    beta = cmath.phase(sum(symd[c].conjugate()*gain[c] for c in PILOT_SUBCARRIERS))
    carriers = []
    for c in SUBCARRIERS:
        if c in PILOT_SUBCARRIERS: continue
        symd[c] *= cmath.exp(complex(0, beta))
        symd[c] /= gain[c]
        carriers.append(symd[c])
    return carriers

def decode_full_frame(iq, start):
    """returns dict with rate/len/psdu/validity info or None"""
    data, gain = open_packet(iq, start)
    sig_carriers = get_symbol(data, gain, 0)
    if sig_carriers is None: return None
    bits = [1 if c.real > 0 else 0 for c in sig_carriers]
    deint = deinterleave(bits, 6)
    # SIGNAL ends with 6 zero tail bits and has no scrambled pad bits — terminated decode
    dec = depunc_viterbi(deint, 6, terminated=True)
    sig24 = dec[:24]
    strbits = ''.join(map(str, sig24))
    rate = RATE_BITS.get(strbits[:4], 0)
    reserved_ok = (sig24[4] == 0)
    length = int(strbits[5:17][::-1], 2)
    parity_ok = sum(sig24[:18]) % 2 == 0
    tail_ok = strbits[18:] == '000000'
    if not (rate and reserved_ok and parity_ok and tail_ok and 0 < length < 4096):
        return {'rate': rate, 'len': length, 'reserved_ok': reserved_ok,
                'parity_ok': parity_ok, 'tail_ok': tail_ok, 'psdu': None}
    n_bpsc, n_cbps, n_dbps = RATE_PARAMETERS[rate]
    nsym = int(np.ceil((16+length*8+6)/n_dbps))
    allcarriers = []
    for s in range(nsym):
        carr = get_symbol(data, gain, s+1)
        if carr is None: break
        allcarriers.extend(carr)
    demod = demodulate(allcarriers, rate)
    deint = deinterleave(demod, rate)
    # DATA symbols: scrambled pad bits follow the tail bits — not terminated at state 0
    dec = depunc_viterbi(deint, rate, terminated=False)
    descr = descramble(dec)
    if len(descr) < 16+length*8:
        return {'rate': rate, 'len': length, 'parity_ok': parity_ok, 'tail_ok': tail_ok, 'psdu': None, 'note': 'short'}
    service_ok = all(b == 0 for b in descr[:16])
    psdu_bits = descr[16:16+length*8]
    psdu = []
    for k in range(length):
        v = 0
        for b in range(8):
            v |= psdu_bits[k*8+b] << b
        psdu.append(v)
    psdu = bytes(psdu)
    fcs_ok = False
    if len(psdu) >= 4:
        # IEEE 802.11 FCS is the reflected CRC-32 (polynomial 0xEDB88320,
        # init 0xFFFFFFFF, final inversion) transmitted LSB-first, i.e. as a
        # little-endian uint32 on the air — exactly what zlib.crc32 computes,
        # so a direct equality check against the last 4 PSDU bytes is valid.
        fcs_ok = (zlib.crc32(psdu[:-4]) & 0xffffffff) == int.from_bytes(psdu[-4:], 'little')
    return {'rate': rate, 'len': length, 'parity_ok': parity_ok, 'tail_ok': tail_ok,
            'psdu': psdu, 'service_ok': service_ok, 'fcs_ok': fcs_ok, 'nsym': nsym}

def main():
    ap = argparse.ArgumentParser()
    default_dir = Path(__file__).resolve().parents[4] / "thirdparty/open-sdr/openofdm/testing_inputs/conducted"
    ap.add_argument('--input-dir', default=str(default_dir))
    args = ap.parse_args()
    files = sorted(Path(args.input_dir).glob('dot11a_*.dat'))
    if not files:
        print(f'no captures found in {args.input_dir}')
        sys.exit(1)
    failures = 0
    for path in files:
        name = path.name.split('_qos')[0]
        m = re.search(r'(\d+)mbps', path.name)
        expect = int(m.group(1)) if m else 0
        iq = load(str(path))
        starts = find_packets(iq)
        # captures contain several frames: data frames at the capture's rate
        # plus ACK/control frames at basic rates — scan all detections and
        # prefer an FCS-valid frame at the expected rate.
        bestresult = None
        fallback = None
        for start, v in starts[:16]:
            r = decode_full_frame(iq, start)
            if r and r.get('psdu') and r.get('service_ok') and r.get('fcs_ok'):
                if fallback is None:
                    fallback = (start, r)
                if r['rate'] == expect:
                    bestresult = (start, r)
                    break
        if bestresult is None:
            bestresult = fallback
        ok = False
        if bestresult is None and starts:
            r = decode_full_frame(iq, starts[0][0])
            line = f'{name}: FAIL sig-decode rate={r["rate"] if r else "?"}'
        elif bestresult:
            start, r = bestresult
            hexpsdu = r['psdu'][:24].hex()
            rate_match = (r['rate'] == expect)
            ok = rate_match and r['service_ok'] and r['fcs_ok']
            line = (f'{name}: rate={r["rate"]} expect={expect} len={r["len"]} '
                    f'service_ok={r["service_ok"]} fcs_ok={r["fcs_ok"]} '
                    f'rate_match={rate_match} psdu={hexpsdu}')
        else:
            line = f'{name}: no packets'
        print(line)
        if not ok:
            failures += 1
    if failures:
        print(f'{failures}/{len(files)} captures FAILED')
        sys.exit(1)
    print(f'all {len(files)} captures passed')

if __name__ == '__main__':
    main()
