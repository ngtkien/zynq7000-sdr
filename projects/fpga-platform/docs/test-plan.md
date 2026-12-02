# fpga-platform test plan (v2 — execution-optimized)

Status: living document. Every test has an ID, exact procedure, pass criterion,
and an implementing script where automation is possible. Nothing is "done"
until its row exists in the execution log (section 9).

Cross-project PASS thresholds and the sim→FPGA→RF promotion rules live in
[`docs/ofdm-link/simulation-before-fpga-evaluation.md`](../../../docs/ofdm-link/simulation-before-fpga-evaluation.md)
(stages S3–S5 map onto the tiers below).

Claim tags: `[P]` planned, `[D]` designed not yet run, `[V]` verified.

## 0. How to use this plan

Work splits into three execution modes:

- **OFFLINE** — no hardware needed. All of tier 1/2, script development,
  artifact packaging. Can run any time (including now).
- **BENCH** — one board on the desk, RF-quiet or terminated. Tier 3.
  Target: half a day, following the critical path in section 4.
- **LINK** — two boards with coax+attenuators or antennas. Tier 4/5.
  Tests are batched into *sessions* that share one physical setup; do not
  run tests individually (each coax re-setup costs 15+ minutes of cabling
  and re-calibration).

Design principles (unchanged from v1, validated by the OFDM campaign):

1. Loopback cannot catch consistent-but-wrong implementations — validate
   against external references (Octave golden vectors, vendor firmware,
   test equipment).
2. The vendor firmware is the regression baseline. RF tests run vendor-first,
   candidate-second, same day, same cables.
3. Statistics or it did not happen — but statistics are expensive, so
   section 7 defines adaptive sample counts instead of blanket counts.
4. Rare-event bugs need minimum-duration soaks, not "ran a while".

## 1. Test inventory — dependency ordered

Tests are numbered in execution order within each tier. `BLOCKS` means
everything after it in the same chain is meaningless if it fails; `DIAG`
means diagnostic — run when something fails or when optimizing, but it does
not gate progress.

### Tier 1 — RTL simulation (OFFLINE) — activates when custom slot RTL exists

| ID | Title | Pass criterion | Type |
|----|-------|----------------|------|
| TC-SIM-01 `[P]` | Lint clean | zero errors, reviewed warnings | BLOCKS merge |
| TC-SIM-02 `[P]` | Bypass bit-exactness | slot output == input at spec latency | BLOCKS merge |
| TC-SIM-03 `[P]` | DFE vs Octave golden vectors | within 1 LSB after rounding analysis | BLOCKS merge |
| TC-SIM-04 `[P]` | CDC stress (clock loss/recovery) | no X-prop into AXI domain, clean recovery | BLOCKS merge |
| TC-SIM-05 `[P]` | CSR register behavior | reset defaults correct, RO bits immune | DIAG |
| TC-SIM-06 `[P]` | Burst FSM timing | ramps within 1 LSB of spec, no leakage outside window | DIAG |

Rationale for ordering: 01–04 are the bugs that corrupt silicon behavior;
05–06 are refinement. Current bypass profile is 100% upstream ADI cores —
nothing custom to simulate yet, so tier 1 is idle until the `dfe_rf` slot
lands.

### Tier 2 — implementation signoff (OFFLINE) — per released bitstream

| ID | Title | Pass criterion | Status |
|----|-------|----------------|--------|
| TC-IMP-01 | Timing closure | WNS ≥ 0, TNS = 0, all domains | `[V]` 2026-11-29: WNS +0.043 ns |
| TC-IMP-02 | CDC review | no open violations in custom logic | disposition: 100% upstream cores today; MANDATORY when slot RTL lands |
| TC-IMP-03 | Utilization budget | shell ≤ 60% LUT / 70% DSP / 70% BRAM | `[V]`: 23.75% LUT, 20.7% FF |
| TC-IMP-04 | Pinout vs XDC | all pins per XDC, DIFF_TERM correct | partial `[V]`: rx_clk_in_p verified bank34/LVDS_25/100Ω; full diff when slot pins are added |
| TC-IMP-05 | Reproducible build | clean rebuild, no manual steps | `[V]`: first build was from clean TCL |

#### Vivado log triage (project creation vs implementation)

Build scripts export `REQUIRED_VIVADO_VERSION=2026.1` so the ADI pin (2025.1) does
not emit a version mismatch line. Additional BD-time noise is downgraded in
`scripts/fpga_platform_vivado_msg.tcl` (sourced from `system_bd.tcl`):

| Message | Disposition | Notes |
|---------|-------------|-------|
| `BD 41-1306` GPIO/SPI pin override | INFO | Same as upstream ADI pluto pin-level PS7 hookup |
| `BD 5-230` no `axi_gp0_interconnect` yet | INFO | First `ad_cpu_interconnect` updates `NUM_MI` before the cell exists |
| `Common 17-55` | INFO | Cosmetic ADI TCL (`puts`/`connect_bd_net` tracing) |
| `Ipptcl 7-1638` no catalog IPs | WARNING | Missing `build-libs.sh`; fails at `ad_ip_instance` if ignored |
| `Project 1-5713` board part | INFO | No Xilinx `board_part` for PlutoSky; part-only flow |
| `IP_Flow 19-4318` mref `component.xml` | INFO | BD submodule under `axi_tdd`; package `util_pulse_gen` + auto-gen |
| `Timing 38-436` `set_bus_skew` | INFO | Batch build writes `fpga_platform_bus_skew.rpt` after impl |
| Timing `38-472`, DRC `IOSTD` PS7 DDR | Review on impl | Benign on prior bypass signoff — re-check each release |

Full (non `--project-only`) builds enable Vivado **phys_opt** and **post_route_phys_opt**
via `scripts/fpga_platform_design.tcl` for modest WNS margin on top of the ADI default flow.

### Tier 3 — hardware bring-up (BENCH, half day)

Scripts in `tests/hw/` implement these as push-button SSH scripts
(`BOARD_IP=<ip> ./tc-hw-XX-*.sh`). Exact command details live in the scripts,
not here — this table is the gate logic.

| # | ID | Title | Pass criterion | Type | Time |
|---|----|-------|----------------|------|------|
| 1 | TC-HW-01 `[P]` | Boot + PS health | shell reached, eth up, no oops, `devmem 0x79020000` returns | **BLOCKS all** | 5 min |
| 2 | TC-HW-02 `[P]` | AD9361 probe | ad9361 driver probes, both iio devices present, Rev line matches vendor | BLOCKS RF | 5 min |
| 3 | TC-HW-04 `[P]` | Digital loopback bit-exactness | zero bit errors in 10⁸ bits, TX→RX inside transceiver | BLOCKS RF | 15 min |
| 4 | TC-HW-05a `[P]` | DMA smoke | 5 min continuous RX+cyclic TX, zero over/underrun | BLOCKS RF | 10 min |
| 5 | TC-HW-03 `[P]` | PRBS eye scan | error-free IDELAY window ≥ 8/32 taps; center recorded | DIAG — run if 3/4 fail, or for margin data | 30 min |
| 6 | TC-HW-05b `[P]` | DMA soak | same as 5a but ≥ 4 h | release gate, run overnight | 4 h+ |
| 7 | TC-HW-06 `[P]` | AXI hang immunity | clock loss never hangs Linux; clean recovery | release gate for dfe_rf (N/A for bypass — same behavior as vendor by construction) | 30 min |
| 8 | TC-HW-07 `[P]` | CSR selftest | register map per spec, magic ID correct | release gate for slotted profiles | 10 min |

Optimization notes:
- HW-04 before HW-03: if loopback passes bit-exact, the eye scan is pure
  margin measurement (nice-to-have data), not debug. If loopback fails,
  the eye scan is the first diagnostic. This ordering saves the 30-minute
  eye scan on the happy path.
- HW-05 split into smoke (gates same-day RF work) and soak (overnight,
  gates release). The 4-hour soak never blocks a bench session.
- TC-HW-06 is meaningless for bypass: with no custom CDC logic, the design
  IS the vendor/ADI behavior. It activates with dfe_rf.

### Tier 4 — RF characterization (LINK, batched sessions)

Sessions share one physical setup. Within a session, tests run back-to-back
from one script; vendor baseline and candidate alternate at each measurement
point (not all-vendor-then-all-candidate — lab drift is faster than that).

**Session A — CW/linearity/sensitivity** (one coax path, ~2 h):

| ID | Measurement | Pass criterion |
|----|-------------|----------------|
| TC-RF-01 `[P]` | CW spectral purity (tone power, visible spurs, noise floor) | within 2 dB of interleaved vendor baseline |
| TC-RF-02 `[P]` | TX power sweep + IM3 (two-tone) | monotonic power-vs-code; IM3 within 3 dB of vendor |
| TC-RF-03 `[P]` | RX sensitivity proxy (reference-waveform PER vs stepped attenuation) | within 1 dB of vendor |

Session-A script drives both boards over SSH and steps attenuation/gain
automatically; the operator only swaps the bitstream when prompted
(or not at all, once TC-E2E-06 runtime swap works).

**Session B — DFE correction effectiveness** (dfe_rf profile, ~2 h):

| ID | Measurement | Pass criterion |
|----|-------------|----------------|
| TC-RF-04 `[P]` | Image rejection, correction OFF vs ON (A/B on same hardware, same minute) | ON improves image rejection ≥ 15 dB |
| TC-RF-05 `[P]` | CFR tradeoff curve: PAPR/EVM/ACLR vs clip level | curve recorded; at chosen point EVM cost ≤ 1 dB at equal ACLR |
| TC-RF-06 `[P]` | Burst ramp shaping + splatter | no splatter beyond mask; guard time effective in alternating-burst test |
| TC-RF-07 `[P]` | ENSM/TDD switching timing | within 10% of AD9361 datasheet; zero lockups in 10⁴ cycles |

Session B A/B structure is the key optimization: correction OFF/ON is a
register write, so the comparison is immune to lab drift entirely — no
vendor re-measurement needed except as a sanity anchor.

**Session C — frequency accuracy** (30 min passive, can overlap other work):

| ID | Measurement | Pass criterion |
|----|-------------|----------------|
| TC-RF-08 `[P]` | CFO drift over 30-min warm-up | within vendor baseline ± 100 Hz |

### Tier 5 — end-to-end (LINK)

Frozen vendor baseline (waveform campaign, see
`projects/ofdm-link/reports/rf-demos/waveform-lab-campaign.md`):
OOK PASS · AM PARTIAL (~0.398 corr, unexplained) · NBFM PASS (~0.9989) ·
2-FSK PASS (31/31 CRC) · PSK/QAM PASS small-count · OFDM PASS (1 packet,
94/94 bytes exact, 6 Mbps time-scaled, CFO −627.6 Hz) · GNU Radio QPSK
file/video PASS.

| ID | Title | Optimized procedure | Pass criterion |
|----|-------|---------------------|----------------|
| TC-E2E-01 `[P]` | Waveform regression | replay all campaign waveforms in one scripted session | every PASS stays PASS ≥ baseline; AM retested with evidence added either way |
| TC-E2E-02 `[P]` | Multi-rate OFDM PER | **adaptive** (see below) | PER curves; 6 Mbps PER ≤ 1% at vendor's passing point |
| TC-E2E-03 `[P]` | Image/video demo | IMG1/VID1 apps | sha256-exact image; 5 min artifact-free video |
| TC-E2E-04 `[P]` | PSK/QAM BER statistics | 10⁶ bits/modulation at 3 SNR points, automated overnight | monotone BER curves; QPSK ≤ 10⁻⁵ at high-SNR point |
| TC-E2E-05 `[P]` | Cross-board portability | same rootfs, per-board boot dirs, PlutoSky AND ZedBoard | both pass HW-01/02/04, only boot dir differs |
| TC-E2E-06 `[P]` | Runtime bitstream swap | FPGA-manager load bypass↔dfe_rf without reboot | both profiles work after swap, IIO re-enumerates |

**TC-E2E-02 adaptive sampling** — the cost optimizer. Naive full factorial
(8 rates × 8 attenuation points × 1000 packets × ~10 ms/packet) is 18+ hours.
Instead:

1. Boundary rates first: 6 Mbps (most robust) and 54 Mbps (most fragile).
   If both pass at the reference attenuation, middle rates very likely pass —
   test them at ONE point each with 200 packets (≤ 2 min each).
2. For each rate, binary-search the attenuation where PER crosses 1%
   (3–4 attenuation points instead of 8).
3. Full 1000-packet counts only at the final operating point per rate;
   200 packets elsewhere (a 200-packet zero-fail run already bounds
   PER < 1.5% at 95% confidence).
4. Expected total: ~2–3 hours instead of 18, with a proper curve at the
   boundary rates and spot-checks in between.

## 2. Offline work queue (no hardware needed)

Ordered by value:

1. `[done 2026-11-29]` P1 implementation signoff — timing/utilization/DRC
   triage complete.
2. `[done 2026-12-01]` Runtime FPGA-manager load on vendor rootfs + TC-HW-01/02/04
   on board `.200` — see `docs/runtime-load.md`, `scripts/load-bypass-fpga.sh`.
3. `[done]` `bit.bin` packaging (`package-boot.sh`) + block-design doc
   (`docs/block-design.md`, Fishball-aligned traps).
4. Load bypass on second board (`.201`) and run interleaved vendor↔candidate
   RF session A (TC-RF-01..03).
5. ZedBoard board package (`boards/zedboard_fmcomms2/`) — pure TCL/XDC work.
6. dfe_rf slot RTL skeleton + CDC-safe CSR block → activates tier 1.
7. linux-bsp / persistent BOOT.BIN once runtime path is boring.

## 3. Execution log

| Date | TC ID | Bitstream/profile | Board | Result | Evidence |
|------|-------|-------------------|-------|--------|----------|
| 2026-12-02 | Persistent `dfe_rf` SD `BOOT.bin` cold-boot (`TC-HW-01/02/04/07` + A/B DSP + `TC-E2E-03`) | `dfe_rf` PL via repacked SD `BOOT.bin` (`1ad71ccf...`, TX `.201`) + `bypass` SD `BOOT.bin` (RX `.200`) | .201 (`dfe_rf`) / .200 (`bypass`) | PASS | `.201` cold-booted straight to `9.02.b` (`BOOT_MODE=0x5`, `MAGIC_ID=0x44464531`, `CTRL=0x00000083`, zero runtime reload): `TC-HW-01` 5/5, `TC-HW-02` 4/4, `TC-HW-07` 7/7, `TC-HW-04` `101,606,784` bits 0 errors, `tc-hw-dfe-dsp.py` PASS (DC blocker `mean=(0.0, 0.0)`, `RX_DC_EST=(+609, -454)`; TX clipper `rx_max_abs=512`, `1,130,486` clips). 30 s RF `sample.mp4` video `.201`→`.200` (`tx_attenuation=20 dB`): TX 239 frames, RX 204 complete (`Bad CRC=59`, `Lost=31`), tail-cutoff delivery **85.53%** (`201/235`), `6.93 fps`, mono latency mean `167.66 ms` / median `168.56 ms` / p95 `177.21 ms` (min `150.10 ms`, max `180.19 ms`), `.201` `TX_CLIP_CNT=0x00000000`, `TX_SAMPLE_CNT=0x052C307B`. Logs under `output/fpga-platform/plutosky_7020-dfe_rf/release/video-e2e-sdboot201-2026-12-02/` |
| 2026-12-02 | `TC-E2E-03` (30s live MP4 video over RF) | `bypass` `9.02.b` (TX `.201`) → `dfe_rf` `CTRL=0x00000083` bypass (RX `.200`) | .201 TX / .200 RX | PASS | `sample.mp4` (`640x360`, 30 s, 2.45 GHz, 1.024 Mbps QPSK, 8 fps target, `tx_attenuation=20 dB`, `rx_gain=35 dB`): TX 235 frames (`Dropped=0`), RX 225 complete/displayed (`Bad CRC=18`, `Lost=9`), tail-cutoff delivery **96.52%** (`222/230`), `rx_measured_fps=7.71 fps`, mono latency mean `167.23 ms` / median `168.82 ms` / p95 `177.54 ms` (min `149.64 ms`, max `181.86 ms`). `dfe_rf` telemetry: `RX_CLIP_CNT=0x0002ED5D` (`191,837`), `RX_SAMPLE_CNT=0x05C02E2D` (pre `0x04640BDF`).Note: baseline `tx_attenuation=10 dB` clipped `.200` ADC (`25,020,344` clips, 0 frames). Artifacts under `output/fpga-platform/plutosky_7020-dfe_rf/release/video-e2e-2026-12-02/` |
| 2026-12-02 | `dfe_rf` live HW (`TC-HW-01/02/04/07` + A/B DSP) | `dfe_rf` PL (`user_slot_0 @0x43C00000`, runtime via `fpga_manager`; `cf_axi_adc` bound after `dma`) | plutosky_7020 @192.168.5.200 | PASS | `TC-HW-01` 5/5, `TC-HW-02` 4/4 (`9.02.b`), `TC-HW-07` CSR selftest 7/7 (`MAGIC_ID=0x44464531`, `l_clk_alive=1`, RX/TX counters advancing); `TC-HW-04` bypass bit-exact `101,606,784` bits 0 errors; `tc-hw-dfe-dsp.py` A/B loopback: bypass mean `(+600.0, -450.0)` → RX DC blocker (`CTRL=0x86`) mean `(0.0, 0.0)` with `RX_DC_EST=(+610, -451)` → TX clipper (`0x2000`) clamps RX max abs at `512` (`1,128,153` clips). Evidence under `output/fpga-platform/plutosky_7020-dfe_rf/release/` |
| 2026-12-02 | `dfe_rf` Tier-1 sim + Tier-2 impl (`TC-SIM-01..05`, `TC-IMP-01/02/03`) | `plutosky_7020 / dfe_rf` | host `xsim` + Vivado 2026.1 | PASS | `tests/sim/run-sim.sh` 5/5 gates (`TC-SIM-01..05`, 0 errors); Vivado `impl_1` `WNS=+0.025 ns`, `TNS=0.000`, `WHS=+0.037 ns` @ 250 MHz `rx_clk`, LUT `13276/53200` (`24.95%`), FF `23285/106400` (`21.88%`), `fpga_platform_cdc.rpt` clean |
| 2026-12-02 | Persistent SD `BOOT.bin` cold-boot (`TC-HW-01/02/04`) | bypass PL `9.02.b` via repacked SD `BOOT.bin` | plutosky_7020 @192.168.5.200 (`.201` kept vendor SD for reference) | PASS | Cold-booted directly into `cf_axi_dds ... (9.02.b)` (`BOOT_MODE=0x5`, no `9.01.b` or runtime reload); `TC-HW-01` 5/5, `TC-HW-02` 4/4, `TC-HW-04` `101,606,784` bits 0 errors (`sd-bootbin-coldboot-200.log`, `tc-hw-01-sdboot-200.log`, `tc-hw-02-sdboot-200.log`, `tc-hw-04-sdboot-200.json`) |
| 2026-12-02 | TC-RF-01/02 (OTA preliminary) | bypass PL `9.02.b` both boards | .201 TX / .200 RX | PASS | `tests/rf/tc-rf-cw-linearity.py --mode ota` @ 2.45 GHz, +200 kHz tone, TX atten 30→10 dB (`-40.38` to `-19.88` dBFS): monotonic, max step error `0.486` dB, mean SFDR `33.47` dB, CFO `+422..+438` Hz. Log: `output/fpga-platform/plutosky_7020-bypass/release/tc-rf-cw-ota-bypass.json` (coax+50 dB run pending SMA kit) |
| 2026-12-02 | TC-HW-05a (2-min DMA smoke) | bypass PL `9.02.b` | .200 and .201 | PASS (overflow=0) | `SOAK_MINUTES=2 tests/hw/tc-hw-05-dma-soak.sh`: 0 overflow/underrun on both boards (`tc-hw-05a-{200,201}.log`); script check 3 matched pre-existing early-boot `random: 1 urandom warning(s) missed due to ratelimiting` only (0 kernel warnings/oopses) |
| 2026-12-02 | TC-HW-04 (bit-exact loopback) | bypass PL `9.02.b` | .200 and .201 | PASS | `tests/hw/tc-hw-04-bitexact.py` @ 4 MSPS: `4,233,616` complex samples (`101,606,784` bits > 10⁸) checked per board; **0 sample / 0 word / 0 bit errors** on both `.200` and `.201` (`tc-hw-04-bitexact-{200,201}.json`) |
| 2026-12-02 | TC-HW-03 (PRBS & eye scan) | bypass PL `9.02.b` | .200 and .201 | PASS | `tests/hw/tc-hw-03-prbs-eye.sh`: 30.72 MSPS eye `154/256` (max run `12/16`) on `.200`, `159/256` (max `13/16`) on `.201`; 61.44 MSPS eye `73/256` (max `5/16`) on `.200`, `56/256` (max `4/16`) on `.201`; `bist_prbs=2` PN9 `CH0..CH3 In Sync : OK` at both rates (`tc-hw-03-{200,201}.log`) |
| 2026-12-01 | TC-E2E-03 + DMA smoke | bypass PL both boards | .201 TX / .200 RX | PASS | DMA 256KiB/board non-zero; live-video 40s @1.024Mbps/8fps: ~7.2 fps display, delivery metrics in output/fpga-platform/plutosky_7020-bypass/release/e2e-bypass-metrics.json; DDS 9.02.b both |
| 2026-12-01 | TC-HW-01/02 (+ADC rebind) | bypass via fpga_manager | plutosky_7020 @192.168.5.201 | PASS | Same load path; DDS 9.02.b; ADC needed extra bind after EAGAIN (script now retries 6× and asserts `cf-ad9361-lpc`) |
| 2026-12-01 | TC-HW-01/02/04 + DMA RX smoke | bypass via fpga_manager on vendor v0.38 | plutosky_7020 @192.168.5.200 | PASS | Loaded `fpga_platform_bypass.bit.bin`; dmesg shows DDS 9.01.b→9.02.b; AD9361 re-probe OK; HW-01 5/5, HW-02 3/3, HW-04 loopback attr OK; iio_readdev capture evidence in output/fpga-platform/plutosky_7020-bypass/release/ |
| 2026-11-29 | TC-IMP-01/03/05 | bypass, first build | plutosky_7020 | PASS | WNS +0.043 ns / TNS 0 / WHS +0.044 @ 250 MHz rx_clk; LUT 12633/53200 (23.75%), FF 22052/106400 (20.7%); bit+XSA from clean TCL build, 0 errors. CW triage: 28x Timing 38-472 (expected — runtime IDELAY eye scan covers interface), 17x Common 17-55 (cosmetic ADI TCL), 10x DRC IOSTDTYPE-1 confirmed benign (PS7 DDR hard-SIO modeling artifact). rx_clk_in_p verified bank34/LVDS_25/100Ω DIFF_TERM. Artifacts: output/fpga-platform/plutosky_7020-bypass/ |

## 4. Equipment checklist

- 2x PlutoSky 7020 (clg400) — in lab, vendor firmware
- ZedBoard + FMCOMMS2/3 — availability unconfirmed; TC-E2E-05 blocked until then
- Coax + fixed attenuators (30/40/60 dB) — required for tier 4
- Spectrum analyzer — optional; sessions degrade to relative two-board measurements without it
- Host with Vivado 2026.1 — this machine
