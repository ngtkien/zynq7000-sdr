# ofdm-link Milestone & Experiment Reports

Evidence reports and architecture notes for `projects/ofdm-link/`, grouped by topic. See [`../milestones.md`](../milestones.md) for the chronological milestone table and [`_template.md`](_template.md) when adding a new report.

## Active RF Demos (`rf-demos/`)

| Report | Milestone | Status | Summary |
|---|---|---|---|
| [920 MHz dual-path bench](rf-demos/m1-920-dual-path.md) | M1 | Partial | 2×2 cable transfer verified, continuous video pending |
| [Video link sweep](rf-demos/video-link-sweep.md) | D1 | Conducted | Frequency, sample rate, modulation and HEVC selection |
| [Long-range field plan](rf-demos/long-range-ota-test-plan.md) | Phase 1 | Plan | Site checks, telemetry and acceptance criteria |
| [10 km & 15 km link proof](rf-demos/long-range-10km-15km-proof.md) | Phase 1 | Conducted | 920 MHz 2×2 sensitivity, 10/15 km TX power budgets and live 720p15 video at deployable path loss |
| [ofdm-ota-2board.md](rf-demos/ofdm-ota-2board.md) | OFDM-OTA (`ofdm_phy` v3.2) | Done | Two-PlutoSky hybrid FPGA+Host 802.11a OFDM OTA link: multi-rate 6..36 Mbps, >=256 KB SHA-256 file transfer, and 720p MJPEG live video |
| [live-video-qpsk-e2e-report.md](rf-demos/live-video-qpsk-e2e-report.md) | M-D1-GR / M-D1b | Done | End-to-end technical report: QPSK live JPEG video architecture, DSP, 13-run sweep, and accepted metrics (~8 fps, ~161–165 ms median latency, 98–100% delivery) |
| [live-video-stages-capture.md](rf-demos/live-video-stages-capture.md) | M-D1b | Done | Real over-the-air stage capture & waveform/constellation/packet plots (`Stage D`, `F1-F5`, `G1-G3`) at 2.45 GHz |
| [live-video-qpsk.md](rf-demos/live-video-qpsk.md) | M-D1-GR | Done | Live-video parameter sweep, credit-pacing analysis, and accepted RF baseline |
| [live-video-mp4-split-pc.md](rf-demos/live-video-mp4-split-pc.md) | M-D1b | Done | MP4 input via `ffmpeg`, Linux-TX / Mac-RX split-PC runbook, and bundle packaging |
| [file-transfer-qpsk.md](rf-demos/file-transfer-qpsk.md) | M-D0-GR | Done | Two-PlutoSky QPSK file transfer with 3× repeat and SHA-256 verification |
| [waveform-lab-campaign.md](rf-demos/waveform-lab-campaign.md) | M-WAVEFORM-LAB | Done | Multi-waveform RF campaign: OOK/CW, AM, NBFM, 2-FSK sweep, BPSK/QPSK/8-PSK/16-QAM, and time-scaled 802.11a OFDM |

## Host PHY Simulation (`sim/`)

| Report | Milestone | Status | Summary |
|---|---|---|---|
| [octave-setup.md](sim/octave-setup.md) | M-C0a | Done | Flatpak GNU Octave installation and smoke test |
| [ofdm-tx-model.md](sim/ofdm-tx-model.md) | M-C0b | Done | 802.11a/g TX model (`ofdm_tx.m`) and STF/LTF correlation vs `openofdm` |
| [ofdm-rx-model.md](sim/ofdm-rx-model.md) | M-C1a | Done | 802.11a/g RX model (`ofdm_rx.m`) and 12/12 loopback regression gates |
| [golden-captures-initial.md](sim/golden-captures-initial.md) | M-C1b | Partial pass | Initial decode of real-world `openofdm` captures and convolutional tap-reversal fix |
| [golden-captures-qam-fcs.md](sim/golden-captures-qam-fcs.md) | M-C1c | Done | QAM demapper validation and 7/7 FCS-verified golden-capture decode |
| [e2e-image-simulation.md](sim/e2e-image-simulation.md) | M-C2 | Done | Simulated CFO + multipath + AWGN end-to-end PNG transfer (`rximg.png` byte-identical) |

## Hardware Bring-Up & Blocked openwifi (`hardware-openwifi/`)

| Report | Milestone | Status | Summary |
|---|---|---|---|
| [clg400-vs-clg484-rootcause.md](hardware-openwifi/clg400-vs-clg484-rootcause.md) | M-OS2 | Proven | Root-cause proof that both boards are `xc7z020clg400` (not R2/`clg484`), blocking upstream openwifi |
| [hybrid-fit-control-experiment.md](hardware-openwifi/hybrid-fit-control-experiment.md) | M-OS2a | Done | Control experiment proving openwifi kernel/userspace + vendor `clg400` FPGA probes AD9361 cleanly |
| [plutosky-bootchain-analysis.md](hardware-openwifi/plutosky-bootchain-analysis.md) | M-OS2 | Reference | PlutoSky SD vs QSPI boot-chain analysis and recovery plan |
| [plutosky-factory-backup.md](hardware-openwifi/plutosky-factory-backup.md) | M-BACKUP | Done | Byte-identical SD and QSPI factory backups (`SHA256SUMS` verified) |
| [xsa-petalinux-versions.md](hardware-openwifi/xsa-petalinux-versions.md) | M-A0 | Done | Board XSA / PetaLinux version inventory |
| [architecture-comparison.md](hardware-openwifi/architecture-comparison.md) | Decision | Reference | Trade-off comparison: pure software OFDM vs openwifi hardware PHY |
| [openwifi-datapath.md](hardware-openwifi/openwifi-datapath.md) | Reference | Reference | End-to-end datapath for `IMG1`/`VID1` over an openwifi `sdr0` link |
| [handoff-2026-11-27.md](hardware-openwifi/handoff-2026-11-27.md) | Handoff | Historical | Bench handoff snapshot taken after `clg400` root-cause confirmation |
