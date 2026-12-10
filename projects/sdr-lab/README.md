# `sdr-lab` — Unified 4-Board Role Manager (`2x PlutoSky 7020` + `2x ZedBoard`)

`sdr-lab` manages all four Zynq-7020 + AD9361 boards in the lab (`pluto-1`, `pluto-2`, `zed-1`, `zed-2`) so **any board can assume or swap any application role** — including cross-board `PlutoSky <-> ZedBoard` communication links, standalone `fm-radio`, and `70 MHz - 6 GHz` `vna-sa` spectrum/vector network analysis.

## Architecture (3 Layers)

1. **FPGA Layer ([`projects/fpga-platform/`](../fpga-platform/README.md)):**
   Both `plutosky_7020` (`xc7z020clg400-2`) and `zedboard_fmcomms2` (`xc7z020clg484-1`) expose the exact same AD9361 register addresses (`0x79020000`, `0x7C400000`, `0x7C420000`), direct `l_clk` DMAC datapath (avoiding `util_wfifo` 8-sample burst stalls), and shared `user_slot_0 @ 0x43C00000` profiles (`bypass`, `dfe_rf`, `ofdm_phy`, `ofdm_trx_siso`, `ofdm_rx_mimo`).
2. **Board Firmware Layer ([`sdr-node-ctl`](../fpga-platform/target/sdr-node-ctl) & [`load-fpga.sh`](../fpga-platform/scripts/load-fpga.sh)):**
   Zero-dependency POSIX `/bin/sh` target utility that detects the live board family (`clg400` vs `clg484`), **blocks cross-package FPGA flashes**, dynamically unbinds/rebinds platform DMACs (`7c400000.dma` / `7c400000.dma-controller`), and switches between `raw-iio` (`--require-2rx`), `ofdm-hyb-rx`, `ofdm-standalone-tx/rx`, and `ofdm-mimo-rx`.
3. **Lab Role Manager ([`sdr_lab.py`](sdr_lab.py) / [`scripts/sdr-lab`](../../scripts/sdr-lab)):**
   Automatically prepares required board-matched bitstreams and ARMv7 daemons, compensates AD9361 TX attenuation between PlutoSky's onboard `+13 dB` `PGA-102+` PA and ZedBoard's bare AD9361 RF output, and supervises 1-to-4 board topologies.

## Setup

```bash
cp projects/sdr-lab/lab-nodes.env.example projects/sdr-lab/lab-nodes.env
# Edit IPs/passwords in projects/sdr-lab/lab-nodes.env (gitignored)

./scripts/sdr-lab nodes
./scripts/sdr-lab status
```

## Examples

### Swap Any Pair Across Comms Roles (`PlutoSky <-> ZedBoard`)

```bash
# ZedBoard TX -> PlutoSky RX (QPSK 360p live video; auto-adjusts TX atten -13 dB on ZedBoard)
./scripts/sdr-lab link qpsk-video --tx zed-1 --rx pluto-1 --freq 2.45e9

# Flip TX and RX instantly with --swap (PlutoSky TX -> ZedBoard RX)
./scripts/sdr-lab link qpsk-video --tx zed-1 --rx pluto-1 --swap --freq 2.45e9

# 802.11a OFDM benchmark (PlutoSky RX running ofdm_phy <- ZedBoard TX)
./scripts/sdr-lab link ofdm-bench --tx zed-1 --rx pluto-1 --freq 2.495e9

# 1 km H.264/H.265 1x2 MRC OFDM video (ofdm_trx_siso TX -> ofdm_rx_mimo RX)
./scripts/sdr-lab link ofdm-lr-video --tx pluto-2 --rx zed-2 --sample-rate 5000000

# Standalone Cortex-A9 6..72 Mbps OFDM daemons (PlutoSky or ZedBoard)
./scripts/sdr-lab link standalone-ofdm --tx zed-1 --rx pluto-1 --rate 54 --frames 50
```

### Run Any Single Board as FM Radio or VNA / Spectrum Analyzer

```bash
./scripts/sdr-lab run fm-rx --node zed-2 --freq 95.6e6
./scripts/sdr-lab run fm-tx --node pluto-2 --freq 98.5e6
./scripts/sdr-lab run sa --node zed-2 --freq 2.45e9 --span 4e6
./scripts/sdr-lab run vna-s11 --node pluto-1 --freq 2.45e9 --span 400e6
```

### Simultaneous 4-Board Custom Lab Topology

```bash
./scripts/sdr-lab scene \
  --link qpsk-video:tx=zed-1,rx=pluto-1,freq=2.45e9 \
  --run  fm-rx:node=pluto-2,freq=95.6e6 \
  --run  sa:node=zed-2,freq=2.45e9,span=4e6
```

## Offline Tests

```bash
make -C projects/sdr-lab test
```
