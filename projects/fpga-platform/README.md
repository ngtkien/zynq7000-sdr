# fpga-platform — reusable Zynq-7000 + AD9361 FPGA base

[PlutoSky operator guide](../PLUTOSKY.md) · [Video and instrument review](docs/long-range-video-review.md) · [FFT profile](docs/sa-fft-slot.md) · [Analyzer measurements](docs/sa-fft-bench-report.md)

Reusable FPGA platform: one base shell per board, a standardized user DSP
slot, built purely from TCL/RTL sources in this repository. See
`docs/ofdm-link/fpga-platform-plan.md` for the full plan and phase gates.

| Doc | Contents |
|---|---|
| [Synchronized Alamouti TX](docs/alamouti-tx.md) | Standalone dual-channel transmitter RTL, xsim and out-of-context routing results. Board integration pending. |
| [`docs/block-design.md`](docs/block-design.md) | Datapath, clocks, addresses, Fishball-aligned traps |
| [`docs/runtime-load.md`](docs/runtime-load.md) | Load bypass onto vendor `v0.38` via FPGA manager |
| [`docs/test-plan.md`](docs/test-plan.md) | Tiered tests + execution log |
| [`docs/dfe-rf-slot.md`](docs/dfe-rf-slot.md) | User DSP slot `dfe_rf` v2.1 (`0x00020101`, RX `7 clk` / TX `17 clk`) |
| [`docs/ofdm-phy-slot.md`](docs/ofdm-phy-slot.md) | User DSP slots `ofdm_phy` v4.2 (`0x00040202`), `ofdm_trx_siso` v5.0 (`0x00050002`), and `ofdm_rx_mimo` v5.1 (`0x00050103`) |
| [`linux-bsp/plutosky_7020/README.md`](linux-bsp/plutosky_7020/README.md) | **PetaLinux 2022.2 + Yocto `meta-adi` (`2022_R2`) full-stack BSP** (`BOOT.BIN`, ADI 5.15 kernel, `zynq-plutosky-7020.dtb`, `pluto-rf-ctl`, standalone C daemons) |
| [`../../docs/ofdm-link/fpga-platform-plan.md`](../../docs/ofdm-link/fpga-platform-plan.md) | Full phase plan and exit gates |
| [`../../docs/ofdm-link/simulation-before-fpga-evaluation.md`](../../docs/ofdm-link/simulation-before-fpga-evaluation.md) | Normative S0–S6 metrics before FPGA/RF claims |

## Hardware truth table (PlutoSky 7020 — verified, do not guess)

| Item | Value | Source |
|---|---|---|
| Device | `xc7z020clg400-2` | vendor patch `system_project.tcl` hunk |
| DDR | MT41K256M16 RE-125, 32-bit, 1 GB | vendor patch `system_bd.tcl` hunk |
| ENET0 | MIO 16..27, MDIO MIO 52..53, RGMII | vendor patch |
| UART1 console | MIO 8..9 | vendor patch |
| SD0 | enabled, 50 MHz | vendor patch |
| QSPI | single SS | vendor patch |
| USB0 | reset MIO 46 | vendor patch |
| SPI0 (AD9361 control) | EMIO; csn=R17 clk=V18 mosi=P16 miso=V17 | `plutosky-7020-clg400-pinout.xdc` |
| AD9361 data interface | LVDS DDR 2R2T, 6 pairs per direction, `ADC_INIT_DELAY 30` | vendor patch |
| RF control pins | enable=T15 txnrx=P18 gpio_en_agc=P20 gpio_ctl=J19,K14,L17,J20 gpio_resetb=R19 | pinout XDC |
| Fabric clocks | FCLK0=100 MHz (AXI), FCLK1=200 MHz (IDELAYCTRL) | vendor patch |
| HP ports | S_AXI_HP1 (RX), S_AXI_HP2 (TX) | vendor patch |
| PL register map (vendor-compatible) | axi_ad9361 @0x79020000, rx_dma @0x7C400000, tx_dma @0x7C420000, axi_iic @0x41600000, user slot @0x43C00000 | factory devicetree |

## Quickstart on a fresh machine

```bash
# 1. clone this repository
git clone git@github.com:ngtkien/zynq7000-sdr.git && cd zynq7000-sdr

# 2. fetch the pinned third-party trees (ADI hdl library etc.) — shallow,
#    exact commits from repos.manifest.json, nothing tracked in this git repo
python3 scripts/sync-repos.py

# 3. install Vivado+Vitis 2026.1 to /opt/Xilinx/2026.1 (host prerequisite,
#    not redistributable — see Xilinx unified installer). Optional: copy
#    build-machine.env.example to build-machine.env and set VIVADO_LAUNCHER
#    when vivado is not on PATH or you use a host wrapper script.

# 4. package ADI library IPs once (required before any project or full build):
projects/fpga-platform/scripts/build-libs.sh

# 5. build the bypass profile for plutosky_7020 (synthesis through bitstream,
#    ~60-80 min on a fast host). To create the Vivado project only (BD + .xpr,
#    no synth), use --project-only (~minutes). build-libs can be chained with
#    --with-libs on the first run:
#    projects/fpga-platform/scripts/build.sh --with-libs --project-only plutosky_7020 bypass
projects/fpga-platform/scripts/build.sh plutosky_7020 bypass

# 6. artifacts land in output/fpga-platform/plutosky_7020-bypass/ —

# Vitis workspace (platform + FSBL from XSA) for the IDE or BOOT.BIN packaging:
projects/fpga-platform/scripts/create-vitis-workspace.sh \
    output/fpga-platform/plutosky_7020-bypass
# GUI (Hyprland: vitis-gui.sh forces XWayland; bare vitis -w may crash on Wayland):
projects/fpga-platform/scripts/vitis-gui.sh \
    output/fpga-platform/plutosky_7020-bypass/vitis-workspace

# package runtime-loadable bitstream + boot image:
projects/fpga-platform/scripts/package-boot.sh \
    output/fpga-platform/plutosky_7020-bypass \
    output/fpga-platform/plutosky_7020-bypass/release

# 7. load onto a live vendor board (replaces PL only; reboot restores vendor PL):
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-01-boot.sh
```

No other state is needed: no Vivado project files, no copies of the ADI tree
inside this repository, no manual GUI steps.

## Layout

```
boards/plutosky_7020/     CLG400 board target
boards/zedboard_fmcomms2/ CLG484 ZedBoard + AD-FMCOMMS2/3 board target (`direct l_clk DMAC`)
rtl/user_slot/            user DSP slot profiles (`dfe_rf` v2.1, shared CDC XDC)
rtl/ofdm_phy/             `ofdm_phy` v4.2 + `ofdm_trx_siso` v5.0 (HW TX + 256-QAM + SFO + mailbox)
rtl/ofdm_mimo/            `ofdm_rx_mimo` v5.1 (dual-ch 1x2 MRC / 2x2 Alamouti + 256-QAM)
target/sdr-node-ctl       portable POSIX /bin/sh target FW->PL->AD9361 controller (PlutoSky + ZedBoard)
scripts/build.sh          workload-aware batch build runner (Vivado 2026.1)
scripts/load-fpga.sh      package-checked multi-board runtime PL reload (wraps load-bypass-fpga.sh)
scripts/package-boot.sh   .bit → .bit.bin + bitstream-meta.json (+ optional BOOT.BIN)
docs/                     block-design, runtime-load, dfe-rf-slot, ofdm-phy-slot, test-plan
tests/                    sim testbenches (`sim/`), HW tests (`hw/`), SSH libs (`lib/`), RF (`rf/`)
```

## Build inputs outside this repository

| Input | Location | Pin |
|---|---|---|
| ADI HDL library | `thirdparty/analogdevicesinc/hdl` | `hdl_2026_r1` @ `b62abeff` (see `repos.manifest.json`) |
| Vivado/Vitis | `/opt/Xilinx/2026.1` | host installation |

Build artifacts are written to `output/fpga-platform/<board>-<profile>/`
(never committed): bitstream, XSA, timing/utilization/CDC reports, and a
build manifest recording the exact source commits and tool versions.

## Rules

1. Board-specific knowledge lives only in `boards/<board>/` (XDC, PS7 preset,
   top-level port list). RTL and IP configuration are board-independent.
2. The bypass profile must remain bit-exact compatible with the vendor data
   plane (same register addresses) so the vendor rootfs boots it unchanged.
3. Never commit `*.xpr`, `*.bit`, `*.xsa`, or anything under a Vivado
   generated directory — regenerate with `scripts/build.sh`.

## Status (2026-12-05)

| Gate | Result |
|---|---|
| `bypass` impl (Vivado 2026.1, `2026-12-04`) | PASS — `no_clock=0`, WNS **+0.139 ns**, WHS **+0.040 ns**, TNS/THS `0.000 ns`, `12,581` LUT (23.65%), `21,908` FF (20.59%), `2` BRAM (1.43%), `72` DSP (32.73%) |
| `dfe_rf` v2.1 (`0x00020101`) RTL sim & Vivado (`2026-12-05`) | PASS — `run-sim.sh` `8/8` (`TC-SIM-01..08`); Vivado `WNS +0.120 ns`, `WHS +0.023 ns`, TNS/THS `0.000 ns`, `14,028` LUT (26.37%), `25,784` FF (24.23%), `2.5` BRAM (1.79%), `84` DSP (38.18%), `bit.bin` `2,448,496 B` |
| Live HW `.200` & `.201` (`dfe_rf` v2.1 `0x00020101`, `2026-12-05`) | PASS — `TC-HW-01` 5/5, `TC-HW-02` 4/4 (`9.02.b`), `TC-HW-07` 8/8 (`VER=0x00020101`), `TC-HW-04` 0 bit errors / `101.6 Mbits`, `tc-hw-dfe-dsp.py` PASS (`DC 0.0`, `TX Polar CFR 0.062 deg`, `RX IQ IRR +80.53 / +80.59 dB`), `TC-HW-05a` 2-min soak `0` overflow/underrun |
| `ofdm_phy` v4.2 (`0x00040202`) impl (Vivado 2026.1, `2026-12-05`) | PASS — `no_clock=0`, `unconstrained_internal_endpoints=0`, WNS **+0.016 ns** (`rx_clk` 250 MHz: `+0.016 ns`, `clk_fpga_0` 100 MHz: `+0.186 ns`, `clk_fpga_1` 200 MHz: `+3.700 ns`), WHS **+0.015 ns**, TNS/THS/TPWS `0.000 ns`, WPWS **+0.264 ns**, 0 `impl_1` XDC match warnings, 4/4 `user_slot_0` Gray bus-skew met (`0.817..1.025 ns <= 4.000 ns`), `fpga_platform_cdc.rpt` `No ASYNC_REG = 0` (2,788 chip endpoints; `user_slot_cdc.xdc` + `ofdm_phy_cdc.xdc` intact), chip **`39,089` LUT (`73.48%`)**, **`53,318` FF (`50.11%`)**, **`10` BRAM (`7.14%`)**, **`149` DSP (`67.73%`)** (`user_slot_0` synth: `26,804` LUT, `31,208` FF, `8` BRAM, `77` DSP) |
| `ofdm_trx_siso` v5.0 (`0x00050002`) sim + Vivado (`2026-12-05`) | PASS — `run-sim-ofdm.sh` **24/24** (`TC-OFDM-SIM-01..24` incl. `ofdm_tx` 6..72 Mbps + `256-QAM`, `validate_frames.py` `5/5`, Octave `qam256_research.m`); Vivado **WNS `+0.047 ns`**, **WHS `+0.040 ns`**, TNS/THS `0.000 ns`, `41,522` LUT (`78.05%`), `55,739` FF (`52.39%`), `13.5` BRAM (`9.64%`), `163` DSP (`74.09%`), `bit.bin` `2,547,660 B` |
| Live HW `.200` & `.201` (`ofdm_trx_siso` `0x00050002`, `2026-12-05`) | PASS (3B.1 & 3B.2; 3B.3 host UDP blocked by `/etc/nftables.conf`) — `TC-HW-07` 8/8 & `tc-hw-ofdm-phy.py` PASS both boards; 20 MSPS loopback (`DAC_DDS_SEL=2`: `0x79024418=2, 0x79024458=2`) **180/180** byte-exact across `6..72 Mbps`; 100% standalone `.201->.200` OTA `2.495 GHz`: `10 MSPS` `6..54M` `50/50`, `72M` `47/50`, `20 MSPS` (`14/30` dB) `54M` `50/50`, `72M` `48/50` (`EVM 6.052%` / `-24.36 dB`); `256 KiB` `OFTA` SHA-256 exact **`4,716.3 kbps`** @ `20M 54M` (`0.445 s`) & **`3,075.5 kbps`** @ `20M 72M` (`0.682 s`); 3B.3 `.200` `pluto_ofdm_rx_daemon` decoded/sent **`4,874`** OVID UDP pkts (`5,646,012 B`, `udp_errors=0`, arrived on `enp1s0`), rejected inbound on host by `/etc/nftables.conf` port `9900` (`rx_frames_ok=0`) |
| `ofdm_rx_mimo` v5.1 (`0x00050103`) sim + Vivado + HW (`2026-12-05`) | PASS — `run-sim-mimo.sh` `7/7` (`TC-MIMO-01..07`); Vivado **WNS `+0.013 ns`**, **WHS `+0.041 ns`**, TNS/THS `0.000 ns`, `39,403` LUT (`74.07%`), `49,778` FF (`46.78%`), `18` BRAM (`12.86%`), `183` DSP (`83.18%`), `bit.bin` `2,542,536 B`; `.200` `TC-HW-07` `8/8`, 20 MSPS 2R2T loopback **11/11** cases (`110/110` exact across `SISO`, `1x2 MRC` `+2.87/+3.0 dB`, `ch1`-only fade recovery `0/10 -> 10/10`, `2x2 Alamouti` `6/24/54 Mbps`), live 2-board OTA `.201->.200` `24/54 Mbps` `50/50` with **`+1.78 / +1.65 dB`** MRC gain |
| `ofdm_phy` v4.2 RTL sim (`TC-OFDM-SIM-01..20`) | PASS `20/20` (`run-sim-ofdm.sh` + 21-entry `tv_manifest.txt` all-rate + openofdm + SFO vectors, Type-II SFO phase-slope + integer CP slip tracking, `sfo_track_en` A/B gate, `OFDM_SFO_STATUS @ 0x88`, pop-during-dropped-decode, `SERVICE!=0` FCS reject, `pre_ltf` clamp, CSI LLR scaling, `close_only` abort recovery) |
| Live HW `.200` & `.201` (`ofdm_phy` v4.2 `0x00040202`, `2026-12-05`) | PASS — `TC-HW-01` 5/5, `TC-HW-02` 4/4 (`9.02.b`), `TC-HW-07` 8/8 (`VER=0x00040202`, `OFDM_CTRL=0x00000901`), `TC-HW-04` 0 bit errors / `101.6 Mbits` both boards; `tc-hw-ofdm-phy.py` 20 MSPS loopback PASS (`.200`: `24M` gated `fcs_ok_cnt=1954`, `12M` passive `985`, `he_cnt=991`; `.201`: `1968`/`991`/`991`); `calibrate-rx-iq.py` + OTA RF IRR (`53.88->57.97 dB` QEC on, `72.35->75.63 dB` QEC off); Stage 4 2-board OTA SFO A/B (`2.495 GHz`, `.201->.200`: `+-40 ppm` `36/54M 1500B` `0/15->14/15` & `0/15->15/15`, `+-100 ppm` `6/12M 1200B` `0/12->12/12` with `-3/+2` net CP slips, natural `0.55..11.83 ppm`); `256 KiB` OTA file transfer (`2.323 s`, `902.7 kbps`, `352/353` HW FCS OK, `sha256_match=true`); standalone Cortex-A9 `pluto_ofdm_rx_daemon` (`10/10` byte-exact `6..54 Mbps` PSDUs, zero host RX DMA) |

See `docs/test-plan.md`, `docs/block-design.md`, `docs/runtime-load.md`, `docs/dfe-rf-slot.md`, and `docs/ofdm-phy-slot.md`.
