# Simulation-before-FPGA / RF-frontend — evaluation standard

| | |
|---|---|
| Status | Normative for new FPGA datapath and RF-frontend work (2026-12-01) |
| Scope | Host PHY simulation → RF baseline → custom PL / DFE / RF control |
| Audience | Anyone changing `projects/ofdm-link/sim/octave/`, `fpga-platform`, or RF chain assumptions |
| Companion | `projects/ofdm-link/sim/octave/README.md`, `projects/fpga-platform/docs/test-plan.md`, `docs/ofdm-link/fpga-platform-plan.md` |

**Rule:** no new fabric DSP slot (`dfe_rf`, custom OFDM PHY, RF burst/ENSM
controller) and no RF-frontend claim is “done” until the stages below have
**named metrics, numeric pass criteria, evidence paths, and a recorded
verdict**. “Ran a script” without a scorecard is not acceptance.

---

## 1. Why this exists

FPGA and RF-frontend mistakes are expensive (timing closure, board bring-up,
silent IQ distortion). Simulation and vendor-RF baselines catch most algorithm
and interface bugs **before** RTL freeze. This document defines:

1. **What** must be simulated or measured at each layer  
2. **How** to evaluate (metrics)  
3. **What PASS means** (thresholds)  
4. **What evidence** to keep  
5. **What the next layer is allowed to assume** when a stage PASSes  

Design principles (non-negotiable):

1. Loopback alone cannot prove correctness — always cross-check an external
   reference (golden captures, vendor PL, independent decoder).  
2. Vendor firmware + vendor PL is the RF regression baseline until a custom PL
   matches it.  
3. Statistics or it did not happen (adaptive sample counts OK; see FPGA
   test-plan).  
4. A stage that fails **BLOCKS** promotion to the next stage unless an explicit
   waiver is written with risk and owner.

---

## 2. Layered flow (V-model)

```
 S0  Spec / threat model          → what the frontend must achieve
 S1  Host PHY / DSP simulation    → Octave (+ refdec) algorithms
 S2  Host RF baseline             → vendor PL, real AD9361, waveform-lab / GR
 S3  Custom PL digital bring-up   → FPGA manager / BOOT, HW-01..05
 S4  Custom PL RF parity          → same demos as S2, vs vendor same day
 S5  Frontend / DFE effectiveness → A/B correction ON vs OFF (only after S4)
 S6  Application E2E              → file / video / OFDM app gates
```

| Stage | Primary tools | Blocks |
|---|---|---|
| S1 | `sim/octave/`, `sim/refdec/` | Starting S3 custom DSP that encodes the same PHY math |
| S2 | `rf-demos/waveform-lab/`, live-video / file-transfer | Claiming RF-frontend “works” on this bench |
| S3 | `fpga-platform` build + `load-bypass-fpga.sh` + `tests/hw/` | Any RF claim on custom PL |
| S4 | Replay S2 scripts on custom PL | Enabling `dfe_rf` / slot features that change the IQ path |
| S5 | TC-RF-04..07 style A/B | Shipping a “corrected” frontend |
| S6 | M-D0/M-D1 (or GR equivalents) | Demo / delivery acceptance |

---

## 3. Stage S0 — requirements checklist (before coding)

Record answers in the milestone report or scorecard (§8):

| ID | Question | Acceptable answer form |
|---|---|---|
| S0-01 | Target sample rate(s) and BW | e.g. 1.024 Msps / 20 Msps native |
| S0-02 | Duplex / TDD needs | FDD only / burst / ENSM timing |
| S0-03 | Channels used | 1R1T vs 2R2T; FIR both-RX or upstream wiring |
| S0-04 | Amplitude / headroom policy | e.g. OFDM peak ≤ 0.20 FS; TX scale ±32767 MSB-align |
| S0-05 | Success definition for the *application* | e.g. video ≥ 7 fps, delivery ≥ 95%; OFDM PER ≤ 1% |
| S0-06 | What must not regress vs vendor | IIO map, DDS/ADC probe, QPSK demo metrics |

No PASS/FAIL numeric here — incomplete S0 **BLOCKS** S5 claims and weakens S4.

---

## 4. Stage S1 — host simulation (before FPGA DSP)

### 4.1 Mandatory suite

| ID | Script / command | Metric | PASS criterion | Evidence |
|---|---|---|---|---|
| S1-01 | `sim/octave/test_loopback.m` | Gate count | `== 12/12 gates passed ==` | terminal log |
| S1-02 | `sim/octave/test_mapper.m` | Bit errors | `MAPPER ROUNDTRIP PASS` (0 errors all nbpsc) | log |
| S1-03 | `sim/octave/test_viterbi.m` | Exact decode | 0 bit errors on clean trials for 1/2, 2/3, 3/4 | log |
| S1-04 | `sim/octave/test_ofdm_tx.m` | STF/LTF corr vs openofdm CSV | correlation **> 0.98** and script overall PASS | log + `results/ref_*_openofdm.csv` |
| S1-05 | `sim/octave/test_multipath.m` | Correct packets | ≥ **8/10** multipath trials @20 dB; timing-pad trials all noted | log |
| S1-06 | `sim/octave/test_e2e_image.m` | Image identity | `byte-identical=1`, all chunk `crc_ok=1` | `sim/octave/rximg.png` + log |
| S1-07 | `sim/refdec/validate_frames.py` on openofdm conducted | Per-capture flags | **7/7** with `service_ok`, `fcs_ok`, `rate_match` | script stdout |
| S1-08 | `sim/octave/test_dfe_rf.m` | Phase B DFE v2.0 math | **5/5** gates pass (IRR +61 dB, Polar CFR `<3%` / `<0.05°`, 54 Mbps A/B pass) | script stdout |
| S1-09 | `sim/octave/test_golden_11a_fcs.m` | Octave golden FCS | **7/7** `service_ok=1`, `fcs_ok=1`, `mbps==expect` | script stdout |
| S1-10 | `sim/octave/test_phase_c_sync_fxp.m` | Pre-Phase-C fxp RX | **20/20** gates pass (8 rates, ±120 kHz CFO, multipath, 7/7 golden, EVM ≤ −34 dB) | script stdout |

How to run: `projects/ofdm-link/sim/octave/README.md`.

### 4.2 Optional / diagnostic (do not replace S1-01…07)

| ID | Item | PASS / use |
|---|---|---|
| S1-D1 | `plot_evidence.m` | PNGs written; used in reports, not a numeric gate |
| S1-D2 | Golden Octave `test_golden_rates_matrix.m` etc. | Informative; prefer S1-07 |

### 4.3 Stage S1 verdict

- **PASS** — all of S1-01…S1-07 PASS on a recorded date/commit.  
- **FAIL** — any mandatory ID fails → **BLOCKS** implementing that algorithm in
  FPGA until fixed or waived.  
- **Waive** — only with written reason (e.g. rate unused by product).

---

## 5. Stage S2 — RF baseline on **vendor** PL (before trusting custom PL RF)

Purpose: prove the **bench + AD9361 + host DSP** chain, independent of our
bitstream.

### 5.1 Waveform-lab campaign (minimum set)

Use `projects/ofdm-link/rf-demos/waveform-lab/` and archive under
`projects/ofdm-link/results/…`. Defaults unless noted: 2.45 GHz, 1.024 Msps,
TX atten 10 dB, adequate TX IIO buffer (e.g. 262144 on Wi‑Fi host).

| ID | Demo | Metric | PASS | PARTIAL / FAIL |
|---|---|---|---|---|
| S2-01 | OOK Morse | Decoded text | Exact expected string | Any character error after buffer fix → FAIL |
| S2-02 | NBFM audio | Corr. vs TX ref | **≥ 0.95** | 0.70–0.95 PARTIAL; &lt;0.70 FAIL |
| S2-03 | AM audio | Corr. vs TX ref | **≥ 0.70** preferred; campaign may mark PARTIAL if structured but low corr. | Document; do not use as sole frontend gate |
| S2-04 | 2-FSK framed | Frame CRC | **100%** CRC-OK on planned frame count (e.g. 31/31) | Any CRC fail → FAIL for that point |
| S2-05 | PSK/QAM bursts | BER | BPSK/QPSK/16-QAM: **0** errors on campaign lengths; 8-PSK ≤ **1e-3** | Higher → FAIL |
| S2-06 | Time-scaled OFDM | Payload bytes | Exact match (e.g. 94/94) + SIGNAL parity OK | Mismatch → FAIL |

Reference campaign: `projects/ofdm-link/reports/rf-demos/waveform-lab-campaign.md`.

### 5.2 Application RF baseline (vendor PL)

| ID | Demo | Metric | PASS |
|---|---|---|---|
| S2-07 | GNU Radio file transfer | SHA-256 / frame completeness | Byte-identical or 100% unique frames as in M-D0-GR |
| S2-08 | GNU Radio live video | Delivery, fps, latency | Delivery **≥ 95%**; measured fps **≥ 7.0** at 8 fps target; median latency **≤ 250 ms** (bench defaults) |

### 5.3 Stage S2 verdict

- **PASS** — S2-01, S2-02, S2-04, S2-05, S2-06, and at least one of S2-07/S2-08
  PASS (or waived with reason). S2-03 may remain PARTIAL.  
- **BLOCKS S4** if S2 never established on this cabling/day.

---

## 6. Stage S3 — custom PL digital (before RF on that PL)

Applies to `fpga-platform` bypass (and later profiles). Details:
`projects/fpga-platform/docs/test-plan.md`, `runtime-load.md`.

| ID | Test | PASS criterion |
|---|---|---|
| S3-01 | Impl timing | WNS ≥ 0, TNS = 0 (recorded build) |
| S3-02 | Runtime or BOOT load | `fpga_manager` write log; PL `operating` |
| S3-03 | Identity fingerprint | e.g. DDS **9.02.b** after bypass vs vendor **9.01.b** (or documented equivalent) |
| S3-04 | TC-HW-01 | All checks PASS (SSH, no oops, eth, `devmem` axi_ad9361) |
| S3-05 | TC-HW-02 | `ad9361-phy`, `cf-ad9361-lpc`, `cf-ad9361-dds-core-lpc` present by **name** |
| S3-06 | TC-HW-04 | Digital loopback attribute operable (full PN compare when script ready) |
| S3-07 | DMA smoke | ≥ 64 KiB RX capture, absmax > 0, no flood of overflow in dmesg |

**PASS** — S3-01…S3-07 on each board that will fly RF.  
**BLOCKS S4** on that board if S3 fails.

---

## 7. Stage S4 — RF parity (custom PL vs vendor)

Same scripts and settings as S2, **same day, same cables**, vendor measurement
interleaved or immediately before candidate (see FPGA test-plan Session A).

| ID | Comparison | PASS |
|---|---|---|
| S4-01 | Live-video (or file) on custom PL | Meets S2-08 (or S2-07) absolute gates |
| S4-02 | Delivery / fps / latency vs vendor same day | Delivery within **2 pp** of vendor; fps within **0.5**; median latency within **20%** or **+30 ms** |
| S4-03 | Waveform subset (OOK or FSK + one PSK) | Still PASS per S2 table; no new underrun class |
| S4-04 | CW / tone (when instrumented) | Tone power / noise within **2 dB** of vendor (TC-RF-01) |

**PASS** — S4-01 and S4-02 mandatory; S4-03 strongly recommended before S5.  
**BLOCKS S5** (DFE / frontend “improvement” claims).

---

## 8. Stage S5 — RF frontend / DFE effectiveness

Only after S4 PASS. A/B on **same** custom PL, correction OFF then ON.

| ID | Metric | PASS |
|---|---|---|
| S5-01 | Image rejection (if IQ corr) | ON improves ≥ **15 dB** vs OFF |
| S5-02 | EVM / ACLR tradeoff (if CFR) | At chosen clip: EVM cost ≤ **1 dB** at equal ACLR vs OFF |
| S5-03 | Burst / ENSM | Timing within **10%** of datasheet; **0** lockups in 10⁴ cycles |
| S5-04 | No regress vs S4 absolute gates | S4-01 still PASS with feature ON |

---

## 9. Stage S6 — application / delivery acceptance

Reuse project milestones; do not invent a second demo bar:

| Path | Gate doc | PASS |
|---|---|---|
| QPSK file | M-D0-GR report | sha256 / full frames |
| QPSK video | M-D1-GR / delivery metrics JSON | S2-08-class numbers |
| Future openwifi | M-D0/M-D1 original | As written when clg400 PL exists |

---

## 10. Scorecard template (copy into each report)

```markdown
# Evaluation scorecard — <feature / profile> — <YYYY-MM-DD>

| Field | Value |
|---|---|
| Git commit | |
| Boards / PL | vendor / bypass / dfe_rf @ IPs |
| Operator | |

## Verdicts

| Stage | Verdict (PASS/FAIL/PARTIAL/WAIVE) | Notes |
|---|---|---|
| S0 | | |
| S1 | | |
| S2 | | |
| S3 | | |
| S4 | | |
| S5 | | |
| S6 | | |

## Mandatory IDs (tick)

- [ ] S1-01 … S1-07
- [ ] S2-01,02,04,05,06 (+ app)
- [ ] S3-01 … S3-07
- [ ] S4-01, S4-02
- [ ] S5-* (if claiming frontend improvement)
- [ ] Evidence paths listed below

## Evidence paths

- …

## Waivers

| ID | Reason | Owner | Expiry |
|---|---|---|---|
```

Nothing is complete until the **Verdicts** table is filled and evidence exists
on disk (or linked report).

---

## 11. Current baseline snapshot (2026-12-04)

| Stage | Status | Notes |
|---|---|---|
| S1 | **PASS** (upgraded & verified 2026-12-04) | `test_loopback` 12/12; `test_dfe_rf` 5/5 (IRR +61.4 dB, 54 Mbps OFF FAIL → ON PASS −35.7 dB EVM); `test_golden_11a_fcs` 7/7; `test_phase_c_sync_fxp` 20/20 (worst noiseless EVM −54.5 dB, 7/7 golden FCS); `refdec` 7/7 |
| S2 | **PASS** (campaign 2026-11-27) | AM PARTIAL; rest PASS — see waveform-lab report |
| S3 | **PASS** (bypass + `dfe_rf`) | Both boards FPGA-manager load; HW-01/02/04/07; DDS 9.02.b |
| S4 | **PASS (partial set)** | Live-video on bypass both boards: delivery ≈ **99%**, ≈ **7.7 fps**, median latency ≈ **165 ms** (`e2e-bypass-metrics.json`). Full S4-03 waveform matrix on bypass still open |
| S5 | **SIMULATED + HW DIGITAL PASS; RF SESSION B NEXT** | Phase B `dfe_rf` v2.0 passed S1-08 + Tier-1 `xsim` 8/8; over-the-air Session B RF A/B curve next |
| S6 | **PASS** on vendor path & bypass/dfe_rf video | File/video GR demos complete on vendor; bypass & `dfe_rf` video evidenced |

**Allowed next work under this standard**

- Complete S4-03 (OOK/FSK/PSK subset on bypass) before claiming full RF parity.  
- Start `dfe_rf` RTL only with S1 vectors for the block + S3 digital gates;  
  S5 measurements required before any “frontend improvement” language.

---

## 12. Command quick reference

```bash
# S1
cd projects/ofdm-link/sim/octave
flatpak run org.octave.Octave --no-gui --quiet test_loopback.m
# … see sim/octave/README.md for full suite (or ./projects/ofdm-link/ofdm-link sim all)
python3 projects/ofdm-link/sim/refdec/validate_frames.py \
  --input-dir thirdparty/open-sdr/openofdm/testing_inputs/conducted

# S2
cd projects/ofdm-link/rf-demos/waveform-lab
python3 demo_analog_fsk.py
python3 benchmark_psk_qam.py
python3 demo_ofdm_rf.py

# S3
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-01-boot.sh
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-02-probe.sh

# S4 (example)
cd projects/ofdm-link/rf-demos/qpsk-live-video
python3 benchmark_video.py <name> --bit-rate 1024000 --video-fps 8 \
  --credit-bytes 4096 --rx-warmup 15 --duration 40
python3 analyze_benchmark.py <name>
```

---

## 13. Document maintenance

- When adding a DSP block: add S1 vector ID + S3 sim ID (TC-SIM-*) + S5 metric.  
- When changing pass numbers: update this file and the owning test-plan in one
  commit.  
- Keep claims in reports aligned with the scorecard verdicts above.
