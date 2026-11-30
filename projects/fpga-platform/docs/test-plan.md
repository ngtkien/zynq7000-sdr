# fpga-platform test plan (v2 — execution-optimized)

Status: living document. Every test has an ID, exact procedure, pass criterion,
and an implementing script where automation is possible. Nothing is "done"
until its row exists in the execution log (section 9).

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
`projects/ofdm-link/reports/waveform-lab-rf-demo-campaign.md`):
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
2. `tests/hw/` push-button scripts for tier 3 (written, dry-run validated).
3. BOOT.BIN/`bit.bin` packaging script from the existing XSA+bitstream.
4. ZedBoard board package (`boards/zedboard_fmcomms2/`) — pure TCL/XDC work,
   validates the multi-board structure before hardware exists.
5. dfe_rf slot RTL skeleton + CDC-safe CSR block → activates tier 1.
6. linux-bsp skeleton once bitstream artifacts stabilize.

## 3. Execution log

| Date | TC ID | Bitstream/profile | Board | Result | Evidence |
|------|-------|-------------------|-------|--------|----------|
| 2026-11-29 | TC-IMP-01/03/05 | bypass, first build | plutosky_7020 | PASS | WNS +0.043 ns / TNS 0 / WHS +0.044 @ 250 MHz rx_clk; LUT 12633/53200 (23.75%), FF 22052/106400 (20.7%); bit+XSA from clean TCL build, 0 errors. CW triage: 28x Timing 38-472 (expected — runtime IDELAY eye scan covers interface), 17x Common 17-55 (cosmetic ADI TCL), 10x DRC IOSTDTYPE-1 confirmed benign (PS7 DDR hard-SIO modeling artifact). rx_clk_in_p verified bank34/LVDS_25/100Ω DIFF_TERM. Artifacts: output/fpga-platform/plutosky_7020-bypass/ |

## 4. Equipment checklist

- 2x PlutoSky 7020 (clg400) — in lab, vendor firmware
- ZedBoard + FMCOMMS2/3 — availability unconfirmed; TC-E2E-05 blocked until then
- Coax + fixed attenuators (30/40/60 dB) — required for tier 4
- Spectrum analyzer — optional; sessions degrade to relative two-board measurements without it
- Host with Vivado 2026.1 — this machine
