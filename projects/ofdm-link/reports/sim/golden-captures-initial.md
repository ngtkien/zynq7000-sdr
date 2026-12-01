# M-C1b — decode openofdm golden captures

**Status: PARTIAL PASS** — core validation achieved: receiver correctly decodes real-world 802.11 frames end-to-end. Higher-rate captures need QAM-mapping validation round (documented below).

## The headline result

Real 12 Mbps capture (`dot11a_12mbps_qos_data_...dat`, conducted test capture by openofdm authors) decoded by `ofdm_rx.m`:

```
mbps=12  nbytes=138  parity=PASS
psdu[1:16] = 88 42 30 00 e4 90 7e 15 2a 16 e8 de 27 90 6e 42
```

- `88 42` = Frame Control → **QoS Data frame** — exactly as the filename claims
- bytes 5–10 = `e4:90:7e:15:2a:16` — **exactly the MAC in the capture filename**
- bytes 11–16 = `e8:de:27:90:6e:42` — **the second filename MAC**
- 96 bits of independent ground truth landing at exact expected header offsets = cryptographic-strength validation of the whole chain: extraction, EQ, pilot derotation, BPSK demap, deinterleaver, Viterbi, descrambler

Also decoded a second frame type correctly: len=14 frame with FC `d4 00` = **802.11 ACK** (exact ACK length).

## Root causes found & fixed (this is what golden captures are for)

1. **Convolutional encoder tap direction** — the decisive bug. Polynomials g0=0o133/g1=0o171 were applied with reversed tap direction in both `convenc80211.m` and `viterbi80211.m`. Loopback tests passed because encoder/decoder were *consistently wrong* — invisible to self-validation. Found by brute-forcing len × bit-order × tap-direction × interleaver-variant against extracted carrier bits: the correct combination gave **48/48 exact match** (len=138, order ab, taps reversed). Corrected tap vectors (newest-first): g0 = [1 0 1 1 0 1 1], g1 = [1 1 1 1 0 0 1].
2. **Descrambler seed recovery** — real transmitters use pseudorandom scrambler seeds. Replaced fixed-seed descrambling with the standard self-synchronizing descrambler (recovers LFSR state from the first 7 zero SERVICE bits, per openofdm `decode.py`). Loopback regression unaffected: still 12/12.
3. Verified correct-and-matching already: LTF frequency reference (0/52 sign diffs vs openofdm LTS_REF), deinterleaver permutation, subcarrier ordering, pilot polarity handling.

## Capture characteristics measured

- Conducted captures contain **significant intentional CFO (~33 kHz)** — openofdm authors test CFO correction with them. Good CFO testbench.
- Capture files loop the same few packets repeatedly — identical carrier bits observed at multiple positions (extraction repeatability confirmed).
- No noise-free silence anywhere — power-trigger-based segmentation doesn't apply; LTS-template correlation pairs (64 apart) are the reliable packet locator.

## Honest remaining work (next milestone candidates)

| Item | Evidence | Suspected cause |
|---|---|---|
| 18/36/48 Mbps decodes wrong rate | rate decoded as 48/54 with garbage len | QAM demapper bit ordering/scaling — same circular-validation trap as the encoder, needs the same brute-force treatment per modulation |
| 24/6/9 Mbps fail to decode | ok=0 | possibly detection alignment on weaker xcorr peaks + rate-dependent issues |
| Receiver requires exact alignment feed | feeding noise-lead-in segment fails detection | STF autocorrelation detection weak in continuous-signal captures — should adopt LTS-pair verification (decode.py method) |
| dot11n (HT) captures unsupported | expected — out of scope | 802.11n is a possible later extension |
| cfo_fine readout anomaly | printed −69779 Hz while decode succeeded | investigate sign/wrapping in fine-CFO readout path |

## Methodology lesson (worth remembering)

Circular validation is the recurring trap of this workstream: mapper/demapper, interleaver/deinterleaver, convenc/viterbi, scrambler/descrambler can all be *consistently wrong* while passing every loopback test. The encoder tap bug survived M-C0b's full 8-gate validation. Only independent ground truth (here: real captures + brute-force bit matching) breaks the symmetry. **Any future DSP block in this project should validate against external reference data before trusting loopback results.**

## Files

- `sim/octave/test_golden_12mbps.m`, `test_golden_11a_scan.m` — golden decode harnesses
- `sim/refdec/decode_capture.py` — python3 reference decoder following openofdm logic (independent cross-check)
- `sim/octave/load_capture.m` — .dat capture loader
