# ofdm-link — milestone tracker

Small milestones, each with explicit gates and a report in `reports/`.
Workstreams: **A** = OS · **B** = radio link · **C** = Octave simulation · **D** = application · **F** = FPGA platform (`projects/fpga-platform/`).

Legend: `[ ]` todo · `[~]` in progress · `[x]` done · `[!]` blocked

## Long-range video status · 2026-12-17

| ID | Gate | Status | Evidence |
|---|---|---|---|
| M1 software | Ten-minute SISO rehearsal at ≥14 fps with zero dropped blocks | [x] | [Software results](reports/rf-demos/m1-920-dual-path.md#software-verification) |
| M1 cable | Recover a synchronized 2×2 clip byte for byte | [x] | [30 decoded frames](reports/rf-demos/m1-920-dual-path.md#video-clip-over-both-cables) |
| M1 TX RTL | Verify synchronized DAC playback and byte-exact video packets in simulation | [x] | [Standalone TX RTL](../fpga-platform/docs/alamouti-tx.md) |
| M1 continuous | Sustain 720p15 for ten minutes over 2×2 hardware, averaging ≥14 fps with gaps below 500 ms and zero dropped blocks | [ ] | [Next steps](reports/rf-demos/m1-920-dual-path.md#acceptance-and-next-steps) |

## Wave 1 — foundation (host-only, no hardware risk)

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 1 | M-A0 | XSA/PetaLinux version facts both boards | both `generatedVersion` known + decision recorded | [x] | [xsa-petalinux-versions.md](reports/hardware-openwifi/xsa-petalinux-versions.md) |
| 2 | M-C0a | Octave installed + smoke test | `octave --eval` runs; version noted | [x] | [octave-setup.md](reports/sim/octave-setup.md) |
| 3 | M-C0b | `ofdm_tx.m` 802.11a/g TX model | self-check vectors pass (LTF autocorr, subcarrier occupancy, CP length) | [x] | [ofdm-tx-model.md](reports/sim/ofdm-tx-model.md) |
| 4 | M-BACKUP | PlutoSky factory state backed up | SD image backup + file list archived off-board | [x] | [plutosky-factory-backup.md](reports/hardware-openwifi/plutosky-factory-backup.md) |

## Wave 2 — simulation earns trust

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 5 | M-C1a | `ofdm_rx.m` — sync + channel estimation | packet detect + CFO + LTF channel est on synthetic loopback | [x] PASS | [ofdm-rx-model.md](reports/sim/ofdm-rx-model.md) |
| 6 | M-C1b/c | decode openofdm golden captures | bytes match openofdm Python decoder output | [x] PASS | [golden-captures-initial.md](reports/sim/golden-captures-initial.md) + [golden-captures-qam-fcs.md](reports/sim/golden-captures-qam-fcs.md) |
| 7 | M-C2 | end-to-end image transfer simulation | byte-identical reassembly through CFO+multipath+AWGN | [x] PASS | [e2e-image-simulation.md](reports/sim/e2e-image-simulation.md) |

## Wave 3 — hardware / application sequence (openwifi + GNU Radio QPSK)

| # | Milestone | Gate | Status | Report |
|---|-----------|------|--------|--------|
| 8 | M-OS1 — openwifi Buildroot build for plutosky_r2 | `openwifi-plutosky_r2-sdcard.img` produced in container (DFU secondary) | [!] superseded | openwifi clg484 target does not match these clg400 boards; see [clg400-vs-clg484-rootcause.md](reports/hardware-openwifi/clg400-vs-clg484-rootcause.md) |
| 9 | M-OS2 — flash both PlutoSky SD cards | both boards boot openwifi; factory QSPI untouched, backups preserved | [!] blocked | upstream openwifi bitstream cannot probe AD9361 on clg400 hardware; clg400 retarget required |
| 9a | M-OS2 hybrid FIT control experiment | openwifi Linux + vendor clg400 FPGA probes AD9361 | [x] | [hybrid-fit-control-experiment.md](reports/hardware-openwifi/hybrid-fit-control-experiment.md) |
| 10 | M-B0 — bench link AP/STA between both PlutoSky boards | `AP-STA-CONNECTED` + ping + iperf3 baseline | [!] blocked | requires working openwifi clg400 hardware retarget |
| 11 | M-D0 — image transfer application over real openwifi link | photo transferred board-to-board, sha256 verified | [!] blocked | `legacy/app/` implementations remain host-validated; blocked by openwifi clg400 retarget |
| 11a | M-D0-GR — file transfer over vendor-firmware GNU Radio link | file transferred over real two-board RF link, sha256 verified | [x] | [file-transfer-qpsk.md](reports/rf-demos/file-transfer-qpsk.md) |
| 12 | M-D1 — video streaming over real openwifi link | live video over the link, measurable fps/latency | [!] blocked | VID1 transport remains host-validated; blocked by openwifi clg400 retarget |
| 12a | M-D1-GR — live video over vendor-firmware GNU Radio link | live video over real two-board RF link, measurable fps/latency | [x] | [live-video-qpsk.md](reports/rf-demos/live-video-qpsk.md) |
| 12a2 | M-D1b — MP4 source + split-PC operator path | no camera; Linux TX / Mac RX; timed 30 s; operator docs | [x] | [live-video-mp4-split-pc.md](reports/rf-demos/live-video-mp4-split-pc.md), [operator guide](rf-demos/qpsk-live-video/live-video-streaming-demo.md) |
| 12a3 | E2E technical report (live-video QPSK) | English E2E report: theory, DSP, test, metrics, package | [x] | [live-video-qpsk-e2e-report.md](reports/rf-demos/live-video-qpsk-e2e-report.md) |
| 12b | M-WAVEFORM-LAB — multi-waveform RF demo campaign | OOK/AM/FM/FSK/PSK/QAM/OFDM evidence and metrics archived | [x] | [waveform-lab-campaign.md](reports/rf-demos/waveform-lab-campaign.md) |
| 13 | M-B1 — 20–30 m link characterization | RSSI/loss/throughput table at 4 distances | [ ] | can be re-scoped to the GNU Radio vendor link if desired |

## Wave 4 — custom `fpga-platform` & hybrid 802.11a OFDM OTA

| # | Milestone | Gate | Status | Report |
|---|-----------|------|--------|--------|
| 14 | M-F0 — `fpga-platform` `bypass` shell (`xc7z020clg400-2`) | Vivado 2026.1 clean TCL/RTL build (`WNS +0.139 ns`, `no_clock=0`); FPGA-manager & `BOOT.bin` load (`9.01.b -> 9.02.b`); `TC-HW-01..05a` (`101.6 Mbits` 0 err) + QPSK video parity | [x] | [fpga-platform test-plan](../fpga-platform/docs/test-plan.md), [block-design](../fpga-platform/docs/block-design.md) |
| 15 | M-F1 — `dfe_rf` v2.0 (`VERSION = 0x00020001`) | Closed-loop CDC, RX DC blocker, 2x2 Q2.14 IQ comp (`IRR +80.82/+80.56 dB`), TX Polar CFR + smooth ramp, EWMA telemetry; `TC-SIM-01..08` 8/8; Vivado `WNS +0.132 ns`; `TC-E2E-03` A/B QPSK video (97.89% / 7.81 fps / 162.96 ms) | [x] | [dfe-rf-slot](../fpga-platform/docs/dfe-rf-slot.md), [fpga-platform test-plan](../fpga-platform/docs/test-plan.md) |
| 16 | M-F2 — Pre-Phase-C Octave fixed-point signoff & `ofdm_phy` v3.2 (`0x00030002`) | `test_dfe_rf` 5/5, `test_golden_11a_fcs` 7/7, `test_phase_c_sync_fxp` 20/20; `ofdm_phy` v3.2 sync/CFO/gate/FFT; `TC-OFDM-SIM-01..08` 8/8; Vivado 250 MHz timing closure (`WNS +0.014 ns`, `no_clock=0`); `.200` 20 MSPS loopback PASS | [x] | [fpga-platform test-plan](../fpga-platform/docs/test-plan.md), [fpga-platform-plan](../../docs/ofdm-link/fpga-platform-plan.md) |
| 17 | M-F3 — `ofdm_phy` v4.0→v4.2 (`0x00040202`, v4.x workstream) | Dual-clock 250 MHz sync/gate + `ofdm_async_fifo` -> 100 MHz full 6..54 Mbps HW RX decoder + Type-II SFO & CP-slip tracking (`0x88 OFDM_SFO_STATUS`, `OFDM_CTRL=0x901`) + 4-slot x 2 KiB `@0x800` mailbox; `TC-OFDM-SIM-01..20` 20/20; Vivado 2026.1 v4.2 250 MHz closure (`WNS +0.016 ns`, `WHS +0.015 ns`, `TNS=0`, 4/4 Gray bus-skew met); `.200`/`.201` live HW PASS (`TC-HW-01/02/04/07`, `tc-hw-ofdm-phy.py`, `calibrate-rx-iq.py`, Stage 4 OTA SFO A/B `+-40`/`+-100 ppm` `0%->93..100%`, standalone Cortex-A9 `pluto_ofdm_rx_daemon` `10/10` exact `6..54 Mbps` PSDUs) | [x] | [ofdm-phy-slot](../fpga-platform/docs/ofdm-phy-slot.md) |
| 18 | M-D2-OFDM — Two-board hybrid FPGA+Host 802.11a OFDM OTA (`ofdm-ota`) | C99/libiio + NumPy host PHY (`6..54 Mbps`) + standalone Cortex-A9 daemon over `ofdm_phy`: 6..54 Mbps OTA (`gate_duty_ratio < 0.099`), 256 KiB SHA-256 file transfer (`2.323 s`, `902.7 kbps`, `352/353` HW FCS OK on v4.2; `413.6`/`567.7` kbps on v3.2/v4.0), and 720p MJPEG live video (`202/202` frames, `13.45 fps`, 0 CRC err, `4.398 Mbps` @ `2.495 GHz`) | [x] | [ofdm-ota-2board.md](reports/rf-demos/ofdm-ota-2board.md), [ofdm-phy-slot](../fpga-platform/docs/ofdm-phy-slot.md) |
| 19 | M-F4 — `dfe_rf` v2.1 (`0x00020101`), `ofdm_trx_siso` v5.0 (`0x00050002`, D1+D2), & `ofdm_rx_mimo` v5.1 (`0x00050103`, D3) | Vivado 2026.1 250 MHz closure (`WNS +0.120/+0.047/+0.013 ns`), `run-sim.sh` 8/8, `run-sim-ofdm.sh` 24/24, `run-sim-mimo.sh` 7/7; live `.200`/`.201` standalone `6..72 Mbps` loopback (`180/180`), `10/20 MSPS` standalone OTA (`47/50` & `48/50` @ 72M, `6.052%`/`-24.36 dB` EVM), `256 KiB` `OFTA` `4,716.3 kbps` (`54M`) & `3,075.5 kbps` (`72M`); 2R2T MIMO loopback `11/11` (deep fade + Alamouti) & live OTA `+1.78 / +1.65 dB` MRC gain (note 3B.3 host UDP `9900` blocked by `/etc/nftables.conf` after `.200` sent `4,874` OVID pkts) | [x] | [ofdm-phy-slot](../fpga-platform/docs/ofdm-phy-slot.md), [fpga-platform test-plan](../fpga-platform/docs/test-plan.md) |
| 20 | M-D3-LR — 1 km narrowband 720p H.264/H.265 video (`ofdm_trx_siso` + `ofdm_rx_mimo`) | Zero-rebuild asymmetric link (`DAC_DDS_SEL=2` + Polar CFR on `.201` -> `1x2` whitened MRC + `--tcp-listen 9901` on `.200`, `OLRV` GF(256) `K=6,M=3` MPEG-TS): `5 MSPS` H.264 1 km FSPL (`~100 dB`, `186` frames / `15.12 fps`, `+2.20 dB` MRC, `39,330` CFR clips); `2.5 MSPS` H.265 `~110 dB` edge (`0 -> 121` frames, `50` FEC recoveries) & `55 dB` `RX1A` deep-fade survival (`0 -> 126` frames / `765/765` pkts) | [x] | [long-range-video-1km.md](reports/rf-demos/long-range-video-1km.md) |
| 21 | M-D3-LR2 — long-range UAV modulation review + bench (`user_slot_dfe_rf` + `ofdm_trx_siso`/`ofdm_rx_mimo`) | DFE v2.1 RTL sim 8/8 re-verified; conducted SISO sweep (2.495 GHz, 30 dB pad + TX atten, RX gain 55, Polar CFR ON) across 5 MSPS QPSK (reliable 96 dB), 2.5 MSPS QPSK (100 dB) and 2.5 MSPS BPSK (103 dB equiv); 100 dB BPSK run 679/679 FCS-OK + 110 decoded 720p frames; 1x2 MRC +2.2..3.0 dB anchors; 2.45 GHz link budget 14.6 km @ 10 dB margin with 14 dBi + BPSK-2.5 (0 dB TX atten; Vietnam QCVN 54:2020/BTTTT caps 2.4 GHz wideband EIRP at 23 dBm/200 mW, PSD 10 dBm/MHz, continuous non-adaptive <10 dBm EIRP → 14 dBi 1 km margins 5.3/9.3/12.3 dB for 5M QPSK/2.5M QPSK/BPSK); commercial Wi-Fi 6 comparison (MediaTek/Realtek/Qualcomm band-limited 2.4/5/6 GHz, module sensitivity −82…−102 dBm, AD9361 NF 2–3 dB); modulation candidates (OFDM/SC-QPSK/GFSK/CSS/DSSS/NBFM) reviewed | [x] | [long-range-modulation-review.md](reports/rf-demos/long-range-modulation-review.md) |

## Archived / deferred paths

- **PetaLinux OS path (M-A1..A4)** — superseded by the openwifi Buildroot build (M-OS1); kept as fallback only.
- **ZedBoard openwifi AP (M-B0a)** — superseded by direct PlutoSky↔PlutoSky bench link (M-B0).
- **Bespoke software OFDM link** — documented option
  ([architecture-comparison.md](reports/hardware-openwifi/architecture-comparison.md)), not on the critical path.

## ARCHITECTURE DECISION (2026-06-10)

**openwifi hardware PHY is the transport for D0/D1.** The bespoke
software-OFDM link remains a documented option
([architecture-comparison.md](reports/hardware-openwifi/architecture-comparison.md)) but is not on the
critical path. Datapath reference: [openwifi-datapath.md](reports/hardware-openwifi/openwifi-datapath.md).

## ARCHITECTURE DECISION UPDATE (2026-11-27)

The 2026-06-10 openwifi transport decision is blocked by the discovery that
both boards are original PlutoSky 7020/clg400 hardware, not PlutoSky
R2/clg484. The upstream openwifi bitstream cannot drive the AD9361 on these
boards; the hybrid FIT experiment proved the FPGA-bitstream/pinout mismatch is
the fault. For the application-demo goals, the project has pivoted to the
vendor-firmware GNU Radio QPSK link. GNU Radio equivalents of M-D0 and M-D1
are complete. An openwifi clg400 hardware retarget remains optional future
work and would be required to close the original openwifi-specific M-B0,
M-D0, and M-D1 gates.

## ARCHITECTURE DECISION UPDATE (2026-12-05)

In parallel with the vendor GNU Radio QPSK baseline, `projects/fpga-platform/`
now delivers a pure TCL/RTL custom PL (`xc7z020clg400-2`) loaded over vendor
Linux `v0.38` (`bypass`, `dfe_rf` v2.0 `0x00020001` / v2.1 `0x00020101`, and `ofdm_phy`
v3.2→v4.2 `0x00040202` with 250 MHz timing closure and a 100 MHz 6..54 Mbps
hardware RX decoder with Type-II SFO + CP-slip tracking). Live-verified on both
PlutoSky 7020 boards (`.200`/`.201`), paired with `ofdm-ota/` (`902.7 kbps` 256 KiB
SHA-256 file transfer, Stage 4 OTA SFO A/B across `+-40`/`+-100 ppm`, 720p MJPEG
live video) and the standalone Cortex-A9 `pluto_ofdm_rx_daemon` (`10/10` multi-rate
`6..54 Mbps` PSDUs with zero host RX IIO DMA).

## Decision documents

- [System specification](../../docs/ofdm-link/system-specification.md) — architecture, boot, device tree, PS/PL datapath, RF front end, OFDM PHY, operation
- [fpga-platform Implementation Plan](../../docs/ofdm-link/fpga-platform-plan.md) — phases P0–P6, `dfe_rf` v2.0→v2.1, `ofdm_phy` v3.2→v4.2 (`0x00040202`)
- [Simulation-before-FPGA evaluation standard](../../docs/ofdm-link/simulation-before-fpga-evaluation.md) — S0–S6 metrics, PASS thresholds, scorecard (blocks FPGA/RF claims until filled)
- [Two-board 802.11a OFDM OTA report](reports/rf-demos/ofdm-ota-2board.md) — `ofdm_phy` + C99/libiio host PHY benchmark, file transfer, 720p live video
- [1 km narrowband H.264/H.265 `1x2 MRC` video report](reports/rf-demos/long-range-video-1km.md) — `ofdm_trx_siso` (`.201`) -> `ofdm_rx_mimo` (`.200`) `5/2.5 MSPS`, Polar CFR, noise-whitened MRC, and deep-fade survival
- [Architecture comparison: software OFDM vs openwifi](reports/hardware-openwifi/architecture-comparison.md) — read before choosing the link architecture for D0/D1
