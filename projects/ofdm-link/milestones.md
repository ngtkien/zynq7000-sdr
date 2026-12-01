# ofdm-link — milestone tracker

Small milestones, each with explicit gates and a report in `reports/`.
Workstreams: **A** = OS · **B** = radio link · **C** = Octave simulation · **D** = application.

Legend: `[ ]` todo · `[~]` in progress · `[x]` done · `[!]` blocked

## Wave 1 — foundation (host-only, no hardware risk)

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 1 | M-A0 | XSA/PetaLinux version facts both boards | both `generatedVersion` known + decision recorded | [x] | [xsa-petalinux-versions.md](reports/hardware-openwifi/xsa-petalinux-versions.md) |
| 2 | M-C0a | Octave installed + smoke test | `octave --eval` runs; version noted | [x] | [octave-setup.md](reports/sim/octave-setup.md) |
| 3 | M-C0b | `ofdm_tx.m` 802.11a/g TX model | self-check vectors pass (LTF autocorr, subcarrier occupancy, CP length) | [x] | [ofdm-tx-model.md](reports/sim/ofdm-tx-model.md) |
| 4 | M-BACKUP | PlutoSky factory state backed up | SD image backup + file list archived off-board | [x] | [plutosky-factory-backup.md](reports/hardware-openwifi/plutosky-factory-backup.md) |

## Wave 3 — simulation earns trust

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 8 | M-C1a | `ofdm_rx.m` — sync + channel estimation | packet detect + CFO + LTF channel est on synthetic loopback | [x] PASS | [ofdm-rx-model.md](reports/sim/ofdm-rx-model.md) |
| 9 | M-C1b/c | decode openofdm golden captures | bytes match openofdm Python decoder output | [x] PASS | [golden-captures-initial.md](reports/sim/golden-captures-initial.md) + [golden-captures-qam-fcs.md](reports/sim/golden-captures-qam-fcs.md) |
| 9d | M-C2 | end-to-end image transfer simulation | byte-identical reassembly through CFO+multipath+AWGN | [x] PASS | [e2e-image-simulation.md](reports/sim/e2e-image-simulation.md) |

## Active hardware / application sequence

| # | Milestone | Gate | Status | Report |
|---|-----------|------|--------|--------|
| 10 | M-OS1 — openwifi Buildroot build for plutosky_r2 | `openwifi-plutosky_r2-sdcard.img` produced in container (DFU secondary) | [!] superseded | openwifi clg484 target does not match these clg400 boards; see [clg400-vs-clg484-rootcause.md](reports/hardware-openwifi/clg400-vs-clg484-rootcause.md) |
| 11 | M-OS2 — flash both PlutoSky SD cards | both boards boot openwifi; factory QSPI untouched, backups preserved | [!] blocked | upstream openwifi bitstream cannot probe AD9361 on clg400 hardware; clg400 retarget required |
| 11a | M-OS2 hybrid FIT control experiment | openwifi Linux + vendor clg400 FPGA probes AD9361 | [x] | [hybrid-fit-control-experiment.md](reports/hardware-openwifi/hybrid-fit-control-experiment.md) |
| 12 | M-B0 — bench link AP/STA between both PlutoSky boards | `AP-STA-CONNECTED` + ping + iperf3 baseline | [!] blocked | requires working openwifi clg400 hardware retarget |
| 13 | M-D0 — image transfer application over real openwifi link | photo transferred board-to-board, sha256 verified | [!] blocked | `legacy/app/` implementations remain host-validated; blocked by openwifi clg400 retarget |
| 13a | M-D0-GR — file transfer over vendor-firmware GNU Radio link | file transferred over real two-board RF link, sha256 verified | [x] | [file-transfer-qpsk.md](reports/rf-demos/file-transfer-qpsk.md) |
| 14 | M-D1 — video streaming over real openwifi link | live video over the link, measurable fps/latency | [!] blocked | VID1 transport remains host-validated; blocked by openwifi clg400 retarget |
| 14a | M-D1-GR — live video over vendor-firmware GNU Radio link | live video over real two-board RF link, measurable fps/latency | [x] | [live-video-qpsk.md](reports/rf-demos/live-video-qpsk.md) |
| 14a2 | M-D1b — MP4 source + split-PC operator path | no camera; Linux TX / Mac RX; timed 30 s; operator docs | [x] | [live-video-mp4-split-pc.md](reports/rf-demos/live-video-mp4-split-pc.md), [operator guide](docs/live-video-streaming-demo.md) |
| 14a3 | E2E technical report (live-video QPSK) | English E2E report: theory, DSP, test, metrics, package | [x] | [live-video-qpsk-e2e-report.md](reports/rf-demos/live-video-qpsk-e2e-report.md) |
| 14b | M-WAVEFORM-LAB — multi-waveform RF demo campaign | OOK/AM/FM/FSK/PSK/QAM/OFDM evidence and metrics archived | [x] | [waveform-lab-campaign.md](reports/rf-demos/waveform-lab-campaign.md) |
| 15 | M-B1 — 20–30 m link characterization | RSSI/loss/throughput table at 4 distances | [ ] | can be re-scoped to the GNU Radio vendor link if desired |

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

## Decision documents

- [System specification](../../docs/ofdm-link/system-specification.md) — architecture, boot, device tree, PS/PL datapath, RF front end, OFDM PHY, operation
- [Simulation-before-FPGA evaluation standard](../../docs/ofdm-link/simulation-before-fpga-evaluation.md) — S0–S6 metrics, PASS thresholds, scorecard (blocks FPGA/RF claims until filled)
- [Architecture comparison: software OFDM vs openwifi](reports/hardware-openwifi/architecture-comparison.md) — read before choosing the link architecture for D0/D1
