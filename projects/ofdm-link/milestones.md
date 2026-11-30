# ofdm-link — milestone tracker

Small milestones, each with explicit gates and a report in `reports/`.
Workstreams: **A** = OS · **B** = radio link · **C** = Octave simulation · **D** = application.

Legend: `[ ]` todo · `[~]` in progress · `[x]` done · `[!]` blocked

## Wave 1 — foundation (host-only, no hardware risk)

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 1 | M-A0 | XSA/PetaLinux version facts both boards | both `generatedVersion` known + decision recorded | [x] | [M-A0](reports/M-A0-xsa-versions.md) |
| 2 | M-C0a | Octave installed + smoke test | `octave --eval` runs; version noted | [x] | [M-C0a](reports/M-C0a-octave-install.md) |
| 3 | M-C0b | `ofdm_tx.m` 802.11a/g TX model | self-check vectors pass (LTF autocorr, subcarrier occupancy, CP length) | [x] | [M-C0b](reports/M-C0b-ofdm-tx-model.md) |
| 4 | M-BACKUP | PlutoSky factory state backed up | SD image backup + file list archived off-board | [x] | [M-BACKUP](reports/M-BACKUP-plutosky-factory-backup.md) |

## Wave 3 — simulation earns trust

| # | ID | Milestone | Gate | Status | Report |
|---|----|-----------|------|--------|--------|
| 8 | M-C1a | `ofdm_rx.m` — sync + channel estimation | packet detect + CFO + LTF channel est on synthetic loopback | [x] PASS | [report](reports/M-C1a-ofdm-rx-model.md) |
| 9 | M-C1b/c | decode openofdm golden captures | bytes match openofdm Python decoder output | [x] PASS | [report](reports/M-C1b-golden-captures.md) + [M-C1c](reports/M-C1c-qam-validation.md) |
| 9d | M-C2 | end-to-end image transfer simulation | byte-identical reassembly through CFO+multipath+AWGN | [x] PASS | [report](reports/M-C2-e2e-image-transfer.md) |

## Active hardware / application sequence

| # | Milestone | Gate | Status | Report |
|---|-----------|------|--------|--------|
| 10 | M-OS1 — openwifi Buildroot build for plutosky_r2 | `openwifi-plutosky_r2-sdcard.img` produced in container (DFU secondary) | [!] superseded | openwifi clg484 target does not match these clg400 boards; see [root cause](reports/M-OS2-rootcause-clg400-vs-clg484.md) |
| 11 | M-OS2 — flash both PlutoSky SD cards | both boards boot openwifi; factory QSPI untouched, backups preserved | [!] blocked | upstream openwifi bitstream cannot probe AD9361 on clg400 hardware; clg400 retarget required |
| 11a | M-OS2 hybrid FIT control experiment | openwifi Linux + vendor clg400 FPGA probes AD9361 | [x] | [M-OS2 hybrid FIT](reports/M-OS2-hybrid-fit-clg400.md) |
| 12 | M-B0 — bench link AP/STA between both PlutoSky boards | `AP-STA-CONNECTED` + ping + iperf3 baseline | [!] blocked | requires working openwifi clg400 hardware retarget |
| 13 | M-D0 — image transfer application over real openwifi link | photo transferred board-to-board, sha256 verified | [!] blocked | `app/` implementations remain host-validated; blocked by openwifi clg400 retarget |
| 13a | M-D0-GR — file transfer over vendor-firmware GNU Radio link | file transferred over real two-board RF link, sha256 verified | [x] | [M-D0 GNU Radio file transfer](reports/M-D0-gnuradio-file-transfer.md) |
| 14 | M-D1 — video streaming over real openwifi link | live video over the link, measurable fps/latency | [!] blocked | VID1 transport remains host-validated; blocked by openwifi clg400 retarget |
| 14a | M-D1-GR — live video over vendor-firmware GNU Radio link | live video over real two-board RF link, measurable fps/latency | [x] | [M-D1 GNU Radio live video](reports/M-D1-gnuradio-live-video.md) |
| 14a2 | M-D1b — MP4 source + split-PC operator path | no camera; Linux TX / Mac RX; timed 30 s; operator docs | [x] | [M-D1b](reports/M-D1b-live-video-mp4-split-pc.md), [operator guide](docs/live-video-streaming-demo.md) |
| 14a3 | E2E technical report (live-video QPSK) | full VN report: theory, DSP, test, metrics, package | [x] | [E2E report](reports/E2E-bao-cao-ky-thuat-live-video-qpsk-plutosky.md) |
| 14b | M-WAVEFORM-LAB — multi-waveform RF demo campaign | OOK/AM/FM/FSK/PSK/QAM/OFDM evidence and metrics archived | [x] | [waveform-lab campaign](reports/waveform-lab-rf-demo-campaign.md) |
| 15 | M-B1 — 20–30 m link characterization | RSSI/loss/throughput table at 4 distances | [ ] | can be re-scoped to the GNU Radio vendor link if desired |

## Archived / deferred paths

- **PetaLinux OS path (M-A1..A4)** — superseded by the openwifi Buildroot build (M-OS1); kept as fallback only.
- **ZedBoard openwifi AP (M-B0a)** — superseded by direct PlutoSky↔PlutoSky bench link (M-B0).
- **Bespoke software OFDM link** — documented option
  ([comparison](reports/architecture-comparison.md)), not on the critical path.

## ARCHITECTURE DECISION (2026-06-10)

**openwifi hardware PHY is the transport for D0/D1.** The bespoke
software-OFDM link remains a documented option
([comparison](reports/architecture-comparison.md)) but is not on the
critical path. Datapath reference: [openwifi-datapath.md](reports/openwifi-datapath.md).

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
- [Architecture comparison: software OFDM vs openwifi](reports/architecture-comparison.md) — read before choosing the link architecture for D0/D1
