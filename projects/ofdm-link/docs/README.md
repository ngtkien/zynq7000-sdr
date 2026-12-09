# ofdm-link operator docs

| Doc | Purpose |
|---|---|
| [em-to-antenna-and-ofdm-datapath.md](em-to-antenna-and-ofdm-datapath.md) | **RF & PHY theory study guide (EN):** EM fields, coax/matching, antennas, Fresnel/Friis propagation, AD9361 Zero-IF, and 2R2T MIMO-OFDM + GF(256) datapath |
| [../rf-demos/qpsk-live-video/DEMO-KIT.md](../rf-demos/qpsk-live-video/DEMO-KIT.md) | **Standalone QPSK demo kit:** which OS / FPGA / board firmware; what to copy out |
| [../rf-demos/ofdm-ota/README.md](../rf-demos/ofdm-ota/README.md) | **802.11a OFDM OTA link:** hybrid `ofdm_phy` v3.2 FPGA + C99/NumPy host PHY & 2R2T long-range video |
| [../reports/rf-demos/long-range-video-1km.md](../reports/rf-demos/long-range-video-1km.md) | **M-D3-LR report:** `1 km / 100+ dB` H.264/H.265 + GF(256) + Polar CFR + `1x2` whitened MRC OTA report |
| [live-video-streaming-demo.md](live-video-streaming-demo.md) | Operator guide: split-PC live video run order, RF defaults, troubleshooting |
| [live-video-datapath.md](live-video-datapath.md) | How data is processed TX → framing → QPSK → RF → RX demod → JPEG display |
| [../reports/rf-demos/live-video-qpsk-e2e-report.md](../reports/rf-demos/live-video-qpsk-e2e-report.md) | End-to-end technical report for the live-video QPSK demo |
| [../reports/rf-demos/live-video-stages-capture.md](../reports/rf-demos/live-video-stages-capture.md) | Over-the-air stage capture plots & sample analysis (`D`, `F1-F5`, `G1-G3`) |

Related: [EXAMPLES.md](../EXAMPLES.md), [milestones.md](../milestones.md), [reports/](../reports/README.md).
