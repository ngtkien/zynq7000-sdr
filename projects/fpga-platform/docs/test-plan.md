# fpga-platform test plan (v2 — execution-optimized)

Status: living document. Every test has an ID, exact procedure, pass criterion,
and an implementing script where automation is possible. Nothing is "done"
until its row exists in the execution log (section 3).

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

### Tier 1 — RTL simulation (OFFLINE)

| ID | Title | Pass criterion | Type |
|----|-------|----------------|------|
| TC-SIM-01 `[V]` | Lint clean | zero errors, reviewed warnings | BLOCKS merge |
| TC-SIM-02 `[V]` | Bypass bit-exactness | slot output == input at spec latency (`7 l_clk` RX, `17 l_clk` TX) | BLOCKS merge |
| TC-SIM-03 `[V]` | DFE vs Octave golden vectors | within 1 LSB after rounding analysis | BLOCKS merge |
| TC-SIM-04 `[V]` | CDC stress (clock loss/recovery) | no X-prop into AXI domain, clean recovery | BLOCKS merge |
| TC-SIM-05 `[V]` | CSR register behavior | reset defaults correct, RO bits immune | DIAG |
| TC-SIM-06 `[V]` | RX 2×2 IQ compensator | Q2.14 imbalance cancellation (`IRR +61.9 dB` in `xsim`) | BLOCKS merge |
| TC-SIM-07 `[V]` | TX Polar CFR & burst ramp | circular clamp (`max_mag_err=2.51%`, `max_ph_err=0.003 deg`), mute/unmute linear envelope ramp | BLOCKS merge |
| TC-SIM-08 `[V]` | EWMA power telemetry & CDC | `RX_PWR_AVG`/`TX_PWR_AVG` converge + `STAT_CTRL` clear; closed-loop CDC coherent | DIAG |

#### `ofdm_phy` RTL simulation (`projects/fpga-platform/tests/sim/run-sim-ofdm.sh`, v4.2)

| ID | Title | Pass criterion | Type |
|----|-------|----------------|------|
| TC-OFDM-SIM-01 `[V]` | `ofdm_phy` CSR defaults & RO immunity | `VER=0x00040202`, `OFDM_CTRL=0x901`, `OFDM_FRAME_CFG=0x00A00320`, RO registers (incl. `0x88 OFDM_SFO_STATUS`) immutable | BLOCKS merge |
| TC-OFDM-SIM-02 `[V]` | Bit-exact bypass + CDC clock-loss | `CTRL=0x83`/`OFDM_CTRL=0x901` bit-exact over 512 IQ samples; `l_clk=0` AXI transactions never stall | BLOCKS merge |
| TC-OFDM-SIM-03 `[V]` | Golden STF/LTS + gated noise drop | Passive `OFDM_STF_CNT>=1`, `OFDM_LTS_CNT>=1`; `OFDM_CTRL=0x03` drops trailing noise after packet | BLOCKS merge |
| TC-OFDM-SIM-04 `[V]` | `+80 kHz` CFO tracking & IEEE 802.11 FCS decode | `OFDM_LAST_CFO` tracks `+80 kHz` within `+-2 kHz`; Python `refdec` decodes golden & CFO dumps (`fcs_ok=True`) | BLOCKS merge |
| TC-OFDM-SIM-05 `[V]` | Wi-Fi 6 `RL-SIG` lag-80 detection | Synthetic `L-SIG + RL-SIG` frame asserts `OFDM_STATUS[3]=1` and `OFDM_HE_CNT>=1` | BLOCKS merge |
| TC-OFDM-SIM-06 `[V]` | Packet length & `0x07A5` frame tag | `OFDM_OUT_SMP_CNT == pre + frame` (`960`), tag mode (`OFDM_CTRL[4]=1`) prepends `0x07A5` (`964`) | BLOCKS merge |
| TC-OFDM-SIM-07 `[V]` | `ofdm_fft_sdf` 64-pt EVM | Streaming R2^2SDF 64-pt FFT achieves `< -32 dB` EVM vs Octave reference | BLOCKS merge |
| TC-OFDM-SIM-08 `[V]` | Inherited `dfe_rf` DSP path | RX DC blocker + TX Polar CFR remain functional inside `user_slot_ofdm_phy` | BLOCKS merge |
| TC-OFDM-SIM-09..17 `[V]` | Decoder, mailbox, `SERVICE`, `pre_ltf`, CSI, manifest & abort | Full `6..54 Mbps` HW decode + mailbox, pop-during-dropped-decode (`13`), `SERVICE!=0` reject (`14`), 21-entry `tv_manifest.txt` (`15`), CSI LLR notch (`16`), `close_only=1` abort recovery (`17`) | BLOCKS merge |
| TC-OFDM-SIM-18 `[V]` | Phase C3 SFO `54 Mbps` `1500 B` @ `+-50 ppm` | Both `+-50 ppm` `1500 B` `54 Mbps` bursts decode `fcs_ok` and match payload; `OFDM_SFO_STATUS` reports signed `omega_q26` matching sign | BLOCKS merge |
| TC-OFDM-SIM-19 `[V]` | Phase C3 SFO `6 Mbps` `800 B` @ `+-150 ppm` multi-slip | Both `+-150 ppm` `800 B` `6 Mbps` bursts decode `fcs_ok` with `>= 2` integer CP sample slips per packet in `OFDM_SFO_STATUS` | BLOCKS merge |
| TC-OFDM-SIM-20 `[V]` | `OFDM_CTRL[11]` `sfo_track_en` A/B isolation | `sfo_track_en=0` (`0x101`) fails `+-50 ppm` `1500 B` `54 Mbps` burst cleanly; re-enabling `sfo_track_en=1` (`0x901`) recovers `fcs_ok` | BLOCKS merge |

#### `sa_fft` RTL simulation (`projects/fpga-platform/tests/sim/run-sim-sa.sh`, v1.0)

| ID | Title | Pass criterion | Type |
|----|-------|----------------|------|
| TC-SA-01 `[V]` | `sa_fft` CSR identity & defaults | `MAGIC=0x44464531`, `VERSION=0x0001000A`, `CTRL=0x1`, `DECIM=4`, `FFT_CFG=0xC1`, `l_clk_alive=1`, RO immune | BLOCKS merge |
| TC-SA-02 `[V]` | RX pass-through bit-exactness | 1024 random I/Q samples match at 1 `l_clk` latency | BLOCKS merge |
| TC-SA-03 `[V]` | DDC + 4096-pt FFT tone | 960 kHz tone → peak bin 256, `-18.49 dBFS` (theory `-18.44`), far bin at the `-327.68 dBFS` floor, banked buffer readback matches | BLOCKS merge |
| TC-SA-04 `[V]` | `l_clk` loss/restart immunity | AXI transactions complete with the clock stopped, watchdog reports dead, recovers on restart | BLOCKS merge |
| TC-SA-05 `[V]` | Rectangular window + bank ping-pong | peak `-12.46 dBFS` (`+6 dB` vs Hann), committed bank flips after the second frame | BLOCKS merge |
| TC-SA-06 `[V]` | PL max-hold trace | held bin 256 survives a silent frame (`-18.5 dBFS`), `TRACE` clear returns it to the floor | BLOCKS merge |
| TC-SA-07 `[V]` | PL zero-span power trace + trigger | DC input amplitude 8000 with `deem=4` reads `-12.25 dBFS` (theory `-12.26`), frame commits, `STATUS[3]=1`; rising trigger at `-50 dBFS` latches `TRIG_TS` at the first bin above the level | BLOCKS merge |
| TC-SA-08 `[V]` | `sa_fft8k` 8192-pt FFT | `VERSION=0x0001000B`, `FFT_CFG[7:4]=13`; tone peaks at bin 512, `-18.48 dBFS` (Hann), bank readback matches | BLOCKS merge |

Rationale for ordering: 01–04 are the bugs that corrupt silicon behavior;
05–06 are refinement. (`bypass` itself has no custom slot RTL; `dfe_rf` activates
`TC-SIM-01..08`, `sa_fft`/`sa_fft8k` add `TC-SA-01..08`, and `ofdm_phy` adds
`TC-OFDM-SIM-01..20`.)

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
| 8 | TC-HW-07 `[V]` | CSR selftest | register map per spec, `MAGIC_ID=0x44464531`, `VERSION` matches `--profile` (`dfe_rf=0x00020101`, `ofdm_phy=0x00040202`) | release gate for slotted profiles | 10 min |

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
| 2026-12-17 | TC-TX-ALAMOUTI | Standalone TX RTL | XC7Z020 CLG400-2 out of context | PASS offline | [9 waveforms, 6 video decode cases, paired playback and timing](alamouti-tx.md) |
| 2026-12-05 | Wave 3C/3D `ofdm_rx_mimo` (`TC-HW-07`, 2R2T loopback `SISO`/`MRC`/`Alamouti`, 2-board OTA MRC, bench restore) | `ofdm_rx_mimo` v5.1 (`0x00050103`) on `.200`; `ofdm_trx_siso` (`0x00050002`) on `.201` | `.200` & `.201` | PASS | **`TC-HW-07` 8/8** (`VER=0x00050103`, `OFDM_MIMO_CTRL=0x00000001`). **20 MSPS 2R2T loopback (`tc_hw_ofdm_mimo_loopback.json`):** 11/11 cases **10/10 byte-exact** (`0` `fcs_bad`): `siso_{24,54}` (`1.0x`), `mrc_both_{24,54}` (`+2.87 / +3.0 dB`), `ch1`-only deep fade (`SISO` `0/10` vs `MRC` `10/10` @ 24 & 54M), `alamouti_{6,24,54}` (`+3.0 dB`). **Live OTA (`2.495 GHz`, `20 MSPS`, `.201 -> .200`, `14/30 dB`, `ota_mimo_mrc_v51.json`):** `24` & `54 Mbps` `50/50` (`0` bad FCS) with **`+1.78 dB`** (`0x0182021C`) and **`+1.65 dB`** (`0x01760202`) MRC gain. **Stage 3D:** `.200` reloaded with `ofdm_trx_siso`; both boards verified clean (`0x00050002`, `lb=0`, `CTRL=0x83`, `OFDM_CTRL=0x1901`, `OFDM_TX_CTRL=0x04005D24`). |
| 2026-12-05 | Wave 3B `ofdm_trx_siso` (`TC-HW-07`, `tc-hw-ofdm-phy.py`, 3B.1 loopback, `calibrate-rx-iq.py`, 3B.2 standalone OTA + `OFTA`, 3B.3 UDP video) | `ofdm_trx_siso` v5.0 (`0x00050002`) `system_top.bit.bin` (`2,547,660 B`) | `.200` & `.201` | PASS (3B.1/3B.2); BLOCKED (3B.3 host `nftables`) | Both boards: `TC-HW-07` `8/8`, `tc-hw-ofdm-phy.py` PASS (`tc_hw_ofdm_trx_siso_{200,201}.json`); `calibrate-rx-iq.py` on `.200` `passed=true` (`irr_before_db=212.84`, `rx_iq_cal_200.json`). **3B.1 (`standalone_loopback_v50.json`):** setting `axi_ad9361` `DAC_DDS_SEL=2` (`0x79024418=2, 0x79024458=2`) gave **20/20** byte-exact across all 9 rates `6..72 Mbps` (`180/180`). **3B.2 (`standalone_ota_rates_v50.json`, `standalone_ota_file_v50.json`, `ota_72mbps_evm_v50.json`):** `10 MSPS` (`10/35 dB`) `6..54M` `50/50`, `72M` `47/50`; `20 MSPS` (`14/30 dB`) `54M` `50/50`, `72M` `48/50` (`EVM 6.052%` / `-24.36 dB`); `256 KiB` `OFTA` SHA-256 exact `4,716.3 kbps` (`20M 54M`, `0.445 s`) & `3,075.5 kbps` (`20M 72M`, `0.682 s`). **3B.3 (`video_720p_udp_v50.json`):** `.200` `pluto_ofdm_rx_daemon` decoded/forwarded `4,874` OVID UDP pkts (`5,646,012 B`, `udp_errors=0`) from `.201` TX (`154` frames) & `tshark` observed arrival on `enp1s0`, rejected on host by `/etc/nftables.conf` inbound `udp dport 9900` (`rx_frames_ok=0`). |
| 2026-12-05 | Wave 3A `dfe_rf` v2.1 live HW (`TC-HW-01/02/04/05a/07`, `tc-hw-dfe-dsp.py`) + Wave 2 Vivado closure (`dfe_rf` v2.1, `ofdm_trx_siso`, `ofdm_rx_mimo`) | `dfe_rf` v2.1 (`0x00020101`), `ofdm_trx_siso` (`0x00050002`), `ofdm_rx_mimo` (`0x00050103`) | `.200`, `.201`, host Vivado | PASS | **Vivado 2026.1:** `dfe_rf` v2.1 `WNS +0.120 ns`, `WHS +0.023 ns`, `14,028` LUT / `25,784` FF / `2.5` BRAM / `84` DSP; `ofdm_trx_siso` `WNS +0.047 ns`, `WHS +0.040 ns`, `41,522` LUT / `55,739` FF / `13.5` BRAM / `163` DSP; `ofdm_rx_mimo` `WNS +0.013 ns`, `WHS +0.041 ns`, `39,403` LUT / `49,778` FF / `18` BRAM / `183` DSP (all `TNS/THS=0`, `No ASYNC_REG=0`). **Wave 3A `.200` & `.201` (`tc_hw_dfe_v21_{200,201}.json`):** `TC-HW-01` `5/5`, `TC-HW-02` `4/4`, `TC-HW-07` `8/8`, `TC-HW-04` `0` err / `101.6 Mbits`, `tc-hw-dfe-dsp.py` `+80.53 / +80.59 dB` IRR, `0.062 deg` Polar CFR, `TC-HW-05a` 2-min soak `0` overflow/underrun. |
| 2026-12-05 | `ofdm_phy` v4.2 live HW (`TC-HW-01/02/04/07`, `tc-hw-ofdm-phy.py`, `calibrate-rx-iq.py`, Stage 4 OTA SFO A/B, `256 KiB` file transfer, standalone Cortex-A9 daemon) | `ofdm_phy` v4.2 (`0x00040202`) `system_top.bit.bin` via `load-bypass-fpga.sh` | `.200` (RX) & `.201` (TX) | PASS | **Single-board `.200` & `.201`**: `TC-HW-01` `5/5`, `TC-HW-02` `4/4` (`9.02.b`), `TC-HW-07` `8/8` (`VER=0x00040202`, `OFDM_CTRL=0x00000901`, `0x88 OFDM_SFO_STATUS`), `TC-HW-04` `0` bit errors / `101,606,784` bits each (`tc_hw_04_bitexact_v42_{200,201}.json`). `tc-hw-ofdm-phy.py` @ `20 MSPS` PASS on `.200` (`fcs_ok_cnt=1954`, `12M` passive `985`, `he_cnt=991`, `psdu_match=true`, `pop_ok=true`) and `.201` (`1968`/`991`/`991` on rerun after initial capture split where HW decoder still scored `1968/1968`). **RX I/Q cal**: digital loopback `236.79->237.50 dB` (`.200`), `232.57->235.84 dB` (`.201`); live OTA RF CW (`2.495 GHz`, `4 MSPS`) `53.88->57.97 dB` (QEC on) and `72.35->75.63 dB` (QEC off). **Stage 4 OTA SFO A/B (`OFDM_CTRL[11]` `0` vs `1`, `.201->.200`, `2.495 GHz`, `ota_v42_ab_results.json`)**: natural `-0.55..-11.83 ppm` (`15/15` at `6..36M`, `20M 54M` HW `10/15->12/15`, `6M 2000B` host `8/10->10/10`); `+40 ppm 36M 1500B` `0/15->14/15` (`+41.94 ppm`), `-40 ppm 54M 1500B` `0/15->15/15` (`-38.48 ppm`), `20M +40 ppm 54M 1500B` `0/15->12/15` (`+41.41 ppm`), `+100 ppm 6M 1200B` `0/12->12/12` (`36` slips, `-3` net, `+104.83 ppm`), `-100 ppm 12M 1200B` `0/12->12/12` (`26` slips, `+2` net, `-110.94 ppm`). **E2E (`2.495 GHz`, `10 MSPS`)**: `256 KiB` `24 Mbps` file transfer `2.323 s` (**`902.7 kbps`**, `352/353` HW FCS OK, `sha256_match=true`); on-board Cortex-A9 `pluto_ofdm_rx_daemon` decoded **`10/10`** OTA frames (`6..54 Mbps`, `4,800 B`, `10/10` byte-exact PSDUs, zero host RX DMA). Safe CSRs + `loopback=0` restored & verified on both boards. |
| 2026-12-05 | Phase C3 `ofdm_phy` v4.2 (`TC-OFDM-SIM-01..20`, `TC-SIM-01..08`, Vivado 2026.1 `TC-IMP-01..03`, Octave/Python SFO signoff) | `ofdm_phy` v4.2 (`0x00040202`) `system_top.bit.bin` (`2,534,880 B`) | host `xsim`/Octave/Vivado | PASS | **Sim**: `run-sim-ofdm.sh` `20/20` (incl. `1500 B 54 Mbps +-50 ppm`, `800 B 6 Mbps +-150 ppm` multi-slip, `sfo_track_en` A/B, 21-entry `tv_manifest.txt`, `refdec` `dump_stim{1,2}_gated.hex` `fcs_ok=True`), `run-sim.sh` `8/8`; Octave `test_phase_c_sync_fxp` `25/25`, `test_robustness` `14/14`. **Vivado 2026.1 (`build.sh` workload-throttled `--jobs 1 --threads 6`, directives `ExploreWithRemap`/`Explore`/`AggressiveExplore`)**: `no_clock=0`, `unconstrained_internal_endpoints=0`, `0` `impl_1` XDC match warnings, **WNS `+0.016 ns`** (`rx_clk` 250 MHz: `+0.016 ns`, `clk_fpga_0` 100 MHz: `+0.186 ns`, `clk_fpga_1` 200 MHz: `+3.700 ns`), **TNS `0.000 ns`**, **WHS `+0.015 ns`**, **THS `0.000 ns`**, **WPWS `+0.264 ns`**, **TPWS `0.000 ns`**, `4/4` Gray bus-skew met (`0.817..1.025 ns <= 4.000 ns`), `fpga_platform_cdc.rpt` `No ASYNC_REG = 0`; chip **`39,089` LUT (`73.48%`)**, **`53,318` FF (`50.11%`)**, **`10` BRAM (`7.14%`)**, **`149` DSP (`67.73%`)**, `1,120` control sets (`user_slot_0` synth `26,804` LUT, `31,208` FF, `8` BRAM, `77` DSP). |
| 2026-12-04 | Phase C1 `ofdm_phy` (`TC-OFDM-SIM-01..08`, Vivado 2026.1 `TC-IMP-01..03`, `TC-HW-01/02/04`, `devmem` CSR + `tc-hw-ofdm-phy.py`) | `ofdm_phy` v3.2 (`0x00030002`) via `load-bypass-fpga.sh` (`system_top.bit.bin`, `2,522,424 B`) | `.200`, host `xsim`/Octave/Vivado | PASS | **Gate A Sim**: `run-sim-ofdm.sh` `8/8` (`OFDM_LAST_CFO=0x00001062` / `79994.2 Hz`, `dump_stim1_gated.hex` `24 Mbps len=138 fcs_ok=True`, `dump_stim2_gated.hex` `24 Mbps len=40 fcs_ok=True`, `OFDM_HE_CNT=1`, `OFDM_OUT_SMP_CNT=960/964`, `ofdm_fft_sdf` EVM `-63.58 dB`); regressions `run-sim.sh` `8/8`, `ofdm-link sim` `12/12`. **Gate B Vivado 2026.1**: `no_clock=0`, `unconstrained_internal_endpoints=0`, `Designutils 20-1307=0`, `user_slot_0` CDC `0` Unsafe/`0` Unknown (`fpga_platform_cdc.rpt`), **WNS `+0.014 ns`**, **TNS `0.000 ns`**, **WHS `+0.040 ns`**, **THS `0.000 ns`** @ `250 MHz rx_clk`; `31,527` LUT (`59.26%`), `50,322` FF (`47.30%`), `3.5` RAMB36 (`2.50%`), `121` DSP48E1 (`55.00%`). **Gate C Live HW `.200`**: `TC-HW-01` `5/5`, `TC-HW-02` `4/4` (`9.02.b`), `TC-HW-07` `6/8` (expected fail only on lines 32/43 hardcoded `0x00020001`; `devmem` verified `MAGIC_ID=0x44464531`, `VERSION=0x00030002`, RO immune), `TC-HW-04` `101,606,784` bits `0` errors, `tc-hw-ofdm-phy.py` **PASS** (`20 MSPS` digital loopback: `idle_gate out_smp_cnt=0`, `dot11a_24mbps` `stf_cnt=820`, `lts_cnt=1053`, `out_smp_cnt=1227840`, `gate_duty_ratio=0.0261`, `service_ok=True`, `fcs_ok=True`, `payload_match=True`; `wifi6_he_rlsig` `he_cnt=991`, `ofdm_status=0x00038AEA`); restored `CTRL=0x00000083`, `OFDM_CTRL=0x00000001`, `loopback=0`. |
| 2026-12-04 | `TC-E2E-03` (`live-video` A/B with `dfe_rf` v2.0 bypass vs active DSP chain) | `dfe_rf` v2.0 (`0x00020001`) on both boards (`tx_attenuation=20 dB`, `rx_gain=35 dB`, 30s `sample.mp4` @ 1.024 Mbps QPSK, 8 fps) | `.201` TX / `.200` RX | PASS | Run A (`CTRL=0x00000083` bypass on both): TX `238` (`Dropped=0`), RX `233` (`Bad CRC=10`, `Lost=4`), delivery **98.28%** (`229/233`), `7.86 fps`, mono latency mean `166.79 ms` / median `168.67 ms` / p95 `177.76 ms`; mid-stream CSR: `.200` `RX_PWR_AVG=0x0006A818`, `RX_CLIP_CNT=0x00019761` (`104,289`); `.201` `TX_PWR_AVG=0x003F9C0E`. Run B (Active DSP ON: TX `.201` `CTRL=0x00000689` Polar CFR + Smooth Ramp, RX `.200` `CTRL=0x00000186` DC blocker shift=8 + 2×2 IQ comp unit matrix): TX `241` (`Dropped=0`), RX `235` (`Bad CRC=10`, `Lost=5`), delivery **97.89%** (`232/237`), `7.81 fps`, mono latency mean `164.20 ms` / median `162.96 ms` / p95 `179.59 ms`; mid-stream CSR: `.201` `STATUS=0x00000333`, `TX_CLIP_CNT=0x00DCBDBB` (`14,466,491`), `TX_PWR_AVG=0x00369D8D`; `.200` `STATUS=0x000000AD`, `RX_PWR_AVG=0x0006DDD3`, `RX_CLIP_CNT=0x0002994A` (`170,314`). Logs: `video-e2e-v2-{bypass,dsp-on}-2026-12-04/` |
| 2026-12-04 | Phase A+B (`dfe_rf` v2.0 + `bypass` Vivado 2026.1, `TC-SIM-01..08`, Octave/refdec signoff, `TC-HW-01/02/04/07` + A/B DSP + poller) | `dfe_rf` v2.0 (`0x00020001`) & `bypass` via `load-bypass-fpga.sh` (DMA-first rebind) | `.200`, `.201`, host `xsim`/Octave | PASS | Vivado 2026.1: `bypass` `no_clock=0`, WNS `+0.139 ns`, WHS `+0.040 ns`, LUT `12,581` (23.65%), FF `21,908` (20.59%), BRAM `2` (1.43%), DSP `72` (32.73%); `dfe_rf` v2.0 `no_clock=0`, WNS `+0.132 ns`, WHS `+0.044 ns`, LUT `14,014` (26.34%), FF `25,762` (24.21%), BRAM `2.5` (1.79%), DSP `84` (38.18%). `tests/sim/run-sim.sh` 8/8 (`IRR +61.9 dB`, Polar CFR `2.51%`/`0.003 deg`). Octave `./projects/ofdm-link/ofdm-link sim all && ./projects/ofdm-link/ofdm-link refdec`: `test_loopback` 12/12, `test_dfe_rf` 5/5, `test_golden_11a_fcs` 7/7, `test_phase_c_sync_fxp` 20/20 (worst noiseless EVM `-54.5 dB`, 7/7 golden), `refdec` 7/7. Live HW on **both** `.200` and `.201` (0 kernel oops): `TC-HW-01` 5/5, `TC-HW-02` 4/4 (`9.02.b`), `TC-HW-07` 8/8 (`VER=0x00020001`), `TC-HW-04` `101,606,784` bits 0 errors, `tc-hw-dfe-dsp.py` PASS on both (`.200`: DC `0.0`, Polar CFR `phase_rms=0.062 deg` vs `11.298 deg` hard clip, ramp `0->1400`, RX IQ `IRR +80.82 dB`; `.201`: Polar CFR `0.062 deg`, RX IQ `IRR +80.56 dB`), `stage_monitor.py` `FpgaTelemetryPoller` smoke PASS on `.200`. JSON logs: `tc-hw-04-{200,201}.json`, `tc-hw-dfe-v2-{200,201}.json` |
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
