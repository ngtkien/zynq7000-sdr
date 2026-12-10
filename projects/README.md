# Projects Directory (`projects/`)

This folder groups all hardware, RF, and SDR application programs across **PlutoSky 7020 (`clg400`)** and **ZedBoard + AD-FMCOMMS2/3 (`zed_fmcs2`)**.

## PlutoSky 7020 (`xc7z020clg400` + AD9361) Programs

| Project | Folder | Target Firmware / Runtime | Purpose |
|---|---|---|---|
| **Custom PL Platform** | [`fpga-platform/`](fpga-platform/README.md) | Vendor `v0.38` + FPGA Manager / SD `BOOT.bin` | Custom `plutosky_7020` (`clg400`) & `zedboard_fmcomms2` (`clg484`) PL bitstreams (`bypass`, `dfe_rf`, `ofdm_phy`, `ofdm_trx_siso`, `ofdm_rx_mimo`), build scripts, portable [`sdr-node-ctl`](fpga-platform/target/sdr-node-ctl), and `xsim` testbenches. |
| **4-Board SDR Lab Role Manager** | [`sdr-lab/`](sdr-lab/README.md) | 2x PlutoSky + 2x ZedBoard (`FMCOMMS2/3`) | Assign or `--swap` any board across `ofdm-link` (PSK/QPSK/OFDM/MIMO), `fm-radio`, and `vna-sa` with automatic FPGA bitstream loading, cross-board `clg400`/`clg484` protection, and PA attenuation calibration. |
| **OFDM & QPSK Link Demos** | [`ofdm-link/`](ofdm-link/README.md) | `ofdm_phy` / `ofdm_trx_siso` / vendor `v0.38` | Image/file transfer and live MJPEG video streaming over 802.11a OFDM and GNU Radio QPSK, plus split TX/RX launchers, Octave PHY sim, and Python `refdec`. |
| **Standalone FM Radio (`TX` / `RX`)** | [`fm-radio/`](fm-radio/README.md) | Stock vendor `v0.38` (`libiio` `:30431`) | Strictly split WBFM/NBFM TX & RX apps, Wave Lock detector, Digital AFC, band scanner/seek, `-80 dBm` SINAD analyzer, voice DSP, and Ethernet UDP PCM audio. |
| **Standalone VNA & Spectrum Analyzer** | [`vna-sa/`](vna-sa/README.md) | Stock vendor `v0.38` (`libiio` `:30431`) | Turns a single PlutoSky into a `70 MHz - 6 GHz` Spectrum Analyzer (`sa`), 2-port $S_{21}$ VNA, or 1-port SOL-calibrated $S_{11}$ Antenna VNA with Smith Chart and `.s1p`/`.s2p` export. |

## ZedBoard + AD-FMCOMMS2/3 (`zed_fmcs2`) Programs

| Program | Folder | Image |
|---|---|---|
| **HE-shaped PHY research** | [`wifi6-zed-lab/`](wifi6-zed-lab/README.md) (`fmcomms2/zed`, untracked optional lab tree) | `fmcomms2/zed` — no `sdr0` |
| **Self-built openwifi images (OpenWrt + PetaLinux)** | [`openwifi-zed/`](openwifi-zed/README.md) | source-built `zed_fmcs2` — no prebuilt image |

Switching ZedBoard programs usually means **reflashing or swapping SD** boot files ([`docs/sdcard-flash.md`](../docs/sdcard-flash.md), [`scripts/sdcard-setup.sh`](../scripts/sdcard-setup.sh)).

## Shared Lab Rules

- Never cable PlutoSky `TX1` (`PGA-102+` PA) directly to `RX1`/`RX2` without `>= 20-60 dB` fixed external SMA attenuators (`+2.5 dBm` max CW RX limit).
- On ZedBoard, seat **AD-FMCOMMS3** before power-on (`J18 = 2.5V`); default lab RF is **2.437 GHz** (channel 6), TX gain `-30 dB`, RX `slow_attack`.
- Store raw IQ captures under `output/` (gitignored); see [`projects/samples/`](samples/) for canonical demo media (`sample.mp4`).
