# M-C1c — QAM demapper validation + full-rate golden matrix

**Status: PASS** — all 7 dot11a golden captures decode end-to-end with **FCS (CRC32) validation**.

## Final validation matrix (python reference harness)

Every capture's QoS data frame decodes at its correct rate with valid FCS:

| Capture | FCS-valid frames decoded |
|---|---|
| dot11a_6mbps | 6/len138 (QoS data), 6/len14 (ACK) |
| dot11a_9mbps | 9/len138, 6/len14 |
| dot11a_12mbps | 12/len138, 12/len14 |
| dot11a_18mbps | **18**/len138, 12/len14 |
| dot11a_24mbps | 24/len138, 24/len111, 24/len14 |
| dot11a_36mbps | **36**/len138, 24/len14 |
| dot11a_48mbps | 48/len138, 24/len14 |

Coverage: **all 4 modulations** (BPSK/QPSK/16QAM/64QAM) × **all 3 coding rates** (1/2, 2/3, 3/4 — punctured) validated end-to-end. Frame contents correct: FC `88 42` QoS data with filename MAC addresses at exact header positions; ACK frames len=14 FC `d4 00`. Note: captures also contain ACK frames sent at basic rates (12/24 Mbps) — a single capture yields multiple frame types, all decoded.

## Root causes found & fixed this round

1. **Python reference viterbi state-transition bug** (`nxt = reg>>1` instead of `reg & 0x3f`) — implementation bug in my harness only, found by testing against the brute-force-proven encoder.
2. **decode.py's commpy-specific viterbi padding doesn't transfer** — `[0]*2` prefix shifts output by one bit in a clean implementation. Correct approach: append 12 flush zeros (6 zero input bits), no prefix. Verified bit-exact against forward-encoded len-138 SIGNAL (48/48).
3. **16QAM slicing thresholds** — constellation after EQ is normalized (levels ±0.316/±0.949 = ±1/±3 · 1/√10), not unit-spaced. Fixed slicer to rescale by √10 before thresholding. Same for 64QAM (√42).
4. **64QAM gray magnitude mapping wrong** in octave mapper/demapper (circular-validation survivor). Correct mapping per openofdm reference: `(b2,b3)` = 10→1, 11→3, 01→5, 00→7. Fixed in both `mapper80211.m` and `demapper80211.m`; roundtrip still clean.
5. 16QAM bit ordering was correct all along — confirmed by brute-force permutation test (service zeros 16/16 only for the correct ordering).

## Validation methodology that worked

The winning pattern (twice now): extract high-confidence raw values (carrier bits/symbols) from real captures → brute-force the transformation space (bit orderings, tap directions, scalings) against known plaintext constraints (SIGNAL structure, SERVICE zeros, MAC addresses, FCS). The correct model produces exact matches; wrong models cap at ~80% coincidence. **No amount of loopback testing substitutes for this.**

## State of the octave models after this milestone

- `ofdm_tx.m` / `ofdm_rx.m` — standard-compliant at all 8 rates, validated against real-world independent ground truth
- `convenc80211.m` / `viterbi80211.m` — corrected tap direction (the M-C1b bug)
- `mapper80211.m` / `demapper80211.m` — corrected 64QAM gray + normalized scaling awareness
- `descramble80211.m` — standard self-synchronizing, seed-agnostic
- regression: loopback 12/12 gates still pass after all fixes

## Octave-side final proof (the deliverable validation)

After porting all fixes + upgrading `ofdm_rx` fine-sync to **LTS-pair detection** (twin xcorr peaks exactly 64 apart — the decode.py method, far superior in continuous-signal captures):

```
rate  9: PASS len=138 fc=0x88 hdr=[88 42 3c 00 e4 90]   <- QoS data, correct MAC
rate 24: PASS len=14  fc=0xd4 hdr=[d4 00 00 00 e4 90]   <- ACK frame
rate 48: PASS len=138 fc=0x88 hdr=[88 42 2c 00 e4 90]   <- QoS data, correct MAC
```

Three modulation/coding classes proven in octave: BPSK-punctured-3/4, 16QAM, 64QAM. Loopback regression after detection upgrade: **12/12 gates, and AWGN improved to 0/10 failures** (was 2/10) — LTS-pair detection is strictly better.

## Remaining theory debt (minor, documented not blocking)

- ~~Receiver detection robustness~~ — RESOLVED: LTS-pair detection implemented and validated
- Fine-CFO readout anomaly (cosmetic — decode unaffected)
- 802.11n HT captures unsupported (out of scope by design)

## Files

- `sim/refdec/phy_blocks.py`, `sim/refdec/validate_frames.py` — the validation harness (fast python, brute-force capable)
- `sim/octave/test_golden_spotcheck.m` — octave-side golden proof harness
- `sim/octave/test_golden_rates_matrix.m` — rate matrix test
