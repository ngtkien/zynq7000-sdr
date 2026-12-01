# M-C1a — `ofdm_rx.m`: sync + CFO + channel estimation receiver

**Status: PASS** (gate exceeded: full decode chain working, all 8 rates)

## Gate results — 12/12 PASS

| Gate | Result |
|---|---|
| G1 noiseless loopback, all 8 rates (6→54 Mbps) | 8/8 PASS |
| G2 CFO +5 kHz / +20 kHz / −15 kHz @ 24 Mbps | 3/3 PASS, CFO estimate **exact** (5000/20000/−15000 Hz) |
| G3 AWGN 15 dB SNR ×10 trials @ 6 Mbps | PASS (8/10 correct, tolerance ≤2 failures) |

Additional robustness characterization (not part of gate — honest baseline for future tuning):

| Test | Result | Note |
|---|---|---|
| 2-ray multipath, echo 500 ns −6 dB, 20 dB SNR | 5/10 | harsh channel; EQ works but edge-of-CP echoes stress timing |
| random timing offset 50–300 samples + AWGN 20 dB | 5/10 | packet-detect threshold/timing needs tuning — documented for C2 |

## Receiver architecture (`sim/octave/ofdm_rx.m`)

1. **Packet detect**: STF autocorrelation (16-sample lag, plateau detection)
2. **Coarse CFO** from STF phase rotation, **fine CFO** from LTF — verified exact to measurement resolution
3. **LTF channel estimation** (average of two LTF symbols) + zero-forcing EQ
4. **Pilot derotation** per symbol using standard pilot polarity sequence
5. Decode chain: demap → deinterleave → punctured Viterbi → descramble → parse
6. SIGNAL field decoded first (rate/length/parity), then dynamic DATA chain per rate

## Root causes found & fixed this milestone

1. **16QAM mapper magnitude formula** (in M-C0b code) — fixed
2. **64QAM demapper bit ordering** — fixed
3. **The decisive bug — uint8 division rounding**: in MATLAB/Octave, integer-type arithmetic *rounds* instead of truncating: `floor(uint8(13)/2)` = `floor(round(6.5))` = 7, not 6. The TX byte→bit packing loop inherited uint8 from the payload, corrupting bits 5–7 of every byte. Fixed with `v = double(payload_bytes(k))`. **Lesson**: never do bit manipulation on integer types in MATLAB/Octave — cast to double first. This bug class would affect ANY future MATLAB/Octave byte-level DSP code in this project.
4. Debugging-time red herring worth remembering: `'hello openwifi'` is 14 chars, not 13 — early debug hardcoded 13 and chased a phantom.

## Validation methodology notes

- Every pipeline stage was verified against TX ground truth in isolation before integration (extraction bit-exact, deinterleaver exact, Viterbi errors only in flush-tail/pad region — harmless by design).
- Viterbi tail-region bit errors (positions 134–144 in the test frame) are expected behavior: those bits are the zero tail + padding, and traceback through zero-tailed trellis is exactly what flushes the encoder — no PSDU impact (0/112 errors in PSDU region).

## Files

- `sim/octave/ofdm_rx.m` — receiver (the milestone deliverable)
- `sim/octave/viterbi80211.m` — KAT-passed hard-decision Viterbi, all rates
- `sim/octave/test_loopback.m` — 12-gate regression (rerun after any change)
- `sim/octave/test_multipath.m` — robustness characterization

## Next

- **M-C1b**: decode openofdm golden captures — the real validation against an independent reference implementation. The 5/10 multipath/timing results suggest tuning targets (detect threshold, timing snap, perhaps LTF-window alignment) — golden captures will show whether the pipeline handles real-world-imperfect signals.
