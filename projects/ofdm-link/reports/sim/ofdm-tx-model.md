# M-C0b — `ofdm_tx.m` 802.11a/g TX model + self-validation

**Date:** 2026-11-27 · **Status:** done · **Workstream:** C

## Goal

A complete, MATLAB-compatible 802.11a/g OFDM transmitter in `.m`:
scrambler → convolutional encoder (all punctured rates) → interleaver →
BPSK/QPSK/16QAM/64QAM mapper → pilot insertion → 64-IFFT + CP →
STF/LTF preamble — all 8 legacy rates.

## What was done

Modules in `projects/ofdm-link/sim/octave/`:

| file | role |
|---|---|
| `params_80211a.m` | PHY constants, rate table, subcarrier maps |
| `scrambler80211.m` | x⁷+x⁴+1 scrambler (self-inverse) |
| `convenc80211.m` | K=7 conv encoder 133/171 octal + puncturing |
| `interleave80211.m` / `deinterleave80211.m` | two-permutation block interleaver + inverse |
| `mapper80211.m` | gray-mapped BPSK..64QAM with standard normalization |
| `preamble80211.m` | STF+LTF — **constants derived from openofdm reference decoder, not memory** |
| `pilot_polarity127.m` | 127-entry pilot polarity, extracted verbatim from openofdm decode.py |
| `ofdm_symbol_mod.m` / `ofdm_tx.m` | symbol assembly + full packet |
| `test_ofdm_tx.m` | 8-gate validation harness |

Key engineering decision: instead of trusting memory for the preamble
frequency constants (the classic place these models go wrong), the exact
values were **reverse-derived from openofdm's reference decoder time-domain
samples** and then cross-validated against them.

## Evidence

```
STF normalized correlation vs openofdm ref: 1.0000     PASS G1
LTF normalized correlation vs openofdm ref: 0.9985     PASS G1
STF autocorr at lag 16: 1.0000                         PASS G2
occupied bins: 52/52, max guard leakage: 1.14e-16      PASS G3
waveform length 880 = expected 880 (6 data syms)       PASS G4
scrambler involution                                   PASS G5
interleaver reversibility bpsc 1/2/4/6                 PASS G6
convenc 96→192/144/128 for r1/2,2/3,3/4                PASS G7
all 8 rates produce finite waveforms                   PASS G8
==== ALL GATES PASS
```

Plots: `results/mc0b_waveform_spectrum.png` (textbook OFDM spectrum: 52
subcarriers × 312.5 kHz, ~16.25 MHz occupied, sharp band edges),
`results/mc0b_constellation.png` (16-QAM data subcarriers at 24 Mbps).

## Acceptance gate result

| Gate | Expected | Actual | Pass |
|---|---|---|---|
| LTF autocorr / preamble self-check | corr > 0.98 vs reference | 1.0000 / 0.9985 | ✔ |
| subcarrier occupancy | 52 used, zero guard leak | exact | ✔ |
| CP/symbol structure | correct lengths | exact | ✔ |

## Honest limitations — what is NOT yet proven

- **Mapper gray-code correctness and interleaver bit-order correctness are
  only self-consistent**, not yet validated against an independent
  known-answer vector. This is exactly what M-C1b settles: decoding the
  openofdm golden captures end-to-end will expose any inversion/ordering bug
  as garbage output.
- Scrambled tail-bit zeroing refinement (standard detail) noted in code,
  deferred — irrelevant for validation since descrambling is inverse.
- Preamble amplitude scaling uses the standard's relative scaling; absolute
  transmit scaling is arbitrary in the model.

## Next

- M-C1a: `ofdm_rx.m` — packet detect, CFO, channel estimation on synthetic
  loopback (the TX model is now the test stimulus generator)
- M-C1b: golden capture decode — the decisive end-to-end validation
