from pathlib import Path
import numpy as np, cmath, sys
exec(open(Path(__file__).with_name('decode_capture.py')).read().split('def main')[0])

def extract_cbits(iq, start):
    samples = iq[start:]
    if len(samples) < 500: return None
    sts = samples[80:160]
    coarse = cmath.phase(sum(sts[i]*sts[i+16].conjugate() for i in range(len(sts)-16)))/16
    data = np.array([c*cmath.exp(complex(0, n*coarse)) for n, c in enumerate(samples[320:], start=128)])
    lts = samples[160+32:160+160]
    lts = np.array([c*cmath.exp(complex(0, n*coarse)) for n, c in enumerate(lts)])
    lts1 = np.fft.fft(lts[:64]); lts2 = np.fft.fft(lts[64:128])
    gain = dict((c, (lts1[FFT_MAPPING[c]]+lts2[FFT_MAPPING[c]])/2*LTS_REF[c]) for c in SUBCARRIERS)
    symbol = np.fft.fft(data[16:80])
    symd = dict((c, symbol[FFT_MAPPING[c]]) for c in SUBCARRIERS)
    for c, pp in zip(PILOT_SUBCARRIERS, [1,1,1,-1]):
        symd[c] *= pp
    beta = cmath.phase(sum(symd[c].conjugate()*gain[c] for c in PILOT_SUBCARRIERS))
    carriers = []
    for c in SUBCARRIERS:
        if c in PILOT_SUBCARRIERS: continue
        symd[c] *= cmath.exp(complex(0, beta))
        symd[c] /= gain[c]
        carriers.append(symd[c])
    return [1 if cc.real > 0 else 0 for cc in carriers]

def convenc(bits, order='ab'):
    out = []; reg = 0
    for b in bits:
        reg = ((reg << 1) | b) & 0x7f
        a = bin(reg & 0o133).count('1') % 2
        bb = bin(reg & 0o171).count('1') % 2
        out.extend([a, bb] if order == 'ab' else [bb, a])
    return out

def interleave_ref(bits, ncbps=48, nbpsc=1):
    n_col = 16; n_row = 3*nbpsc
    s = max(nbpsc//2, 1)
    first = dict((j, (s*(j//s)) + ((j + (n_col*j)//ncbps) % s)) for j in range(ncbps))
    second = dict((i, n_col*i - (ncbps-1)*(i//n_row)) for i in range(ncbps))
    comp = [second[first[j]] for j in range(ncbps)]
    out = [0]*len(bits)
    for n in range(len(bits)//ncbps):
        for j in range(ncbps):
            out[n*ncbps+j] = bits[n*ncbps+comp[j]]
    return out

def bf(cbits):
    best = (0, None)
    for order in ['ab','ba']:
        for length in range(600):
            sig = [0,1,0,1,0]
            sig.extend((length >> i) & 1 for i in range(12))
            sig.append(sum(sig) % 2)
            sig.extend([0]*6)
            ilv = interleave_ref(convenc(sig, order))
            m = sum(1 for a,b in zip(ilv, cbits) if a==b)
            if m > best[0]: best = (m, (order, length))
    return best

default_cap = Path(__file__).resolve().parents[4] / 'thirdparty/open-sdr/openofdm/testing_inputs/conducted/dot11a_12mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat'
path = sys.argv[1] if len(sys.argv) > 1 else str(default_cap)
raw = np.fromfile(path, dtype='<i2').astype(float)
iq = raw[0::2] + 1j*raw[1::2]
for ltspk, name in [(16221, 'pkt@16221'), (19441, 'pkt@19441'), (22597, 'pkt@22597'), (25005, 'pkt@25005')]:
    start = ltspk - 32 - 160
    cbits = extract_cbits(iq, start)
    if cbits is None: continue
    m, info = bf(cbits)
    print(f'{name} (start {start}): best {m}/48 order={info[0]} len={info[1]}')
    print('  cbits:', ''.join(map(str, cbits)))
