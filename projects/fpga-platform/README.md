# fpga-platform — reusable Zynq-7000 + AD9361 FPGA base

Reusable FPGA platform: one base shell per board, a standardized user DSP
slot, built purely from TCL/RTL sources in this repository. See
`docs/ofdm-link/fpga-platform-plan.md` for the full plan and phase gates.

| Doc | Contents |
|---|---|
| [`docs/block-design.md`](docs/block-design.md) | Datapath, clocks, addresses, Fishball-aligned traps |
| [`docs/runtime-load.md`](docs/runtime-load.md) | Load bypass onto vendor `v0.38` via FPGA manager |
| [`docs/test-plan.md`](docs/test-plan.md) | Tiered tests + execution log |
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
# Host once: projects/fpga-platform/scripts/setup-vitis-host.sh (xlsclients stub)

# package runtime-loadable bitstream + boot image:
projects/fpga-platform/scripts/package-boot.sh \
    output/fpga-platform/plutosky_7020-bypass \
    output/fpga-platform/plutosky_7020-bypass/release

# 7. load onto a live vendor board (replaces PL only; reboot restores vendor PL):
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-01-boot.sh
```

No other state is needed: no Vivado project files, no copies of the ADI tree
inside this repository, no manual GUI steps. If a build ever needs a fix to
an upstream tree, the fix is a patch file under `patches/` applied by the
build — never an edit inside `thirdparty/`.

## Layout

```
boards/plutosky_7020/     CLG400 board target (primary)
boards/zedboard_fmcomms2/ CLG484 ZedBoard target (phase P4)
rtl/user_slot/            user DSP slot profiles (bypass first)
scripts/build.sh          batch build runner (Vivado 2026.1)
scripts/load-bypass-fpga.sh  runtime PL reload on vendor rootfs
scripts/package-boot.sh   .bit → .bit.bin (+ optional BOOT.BIN)
docs/                     block-design, runtime-load, test-plan
patches/                  small patches applied to thirdparty trees at build time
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

## Status (2026-12-01)

| Gate | Result |
|---|---|
| P1 impl (2026-11-29) | PASS — WNS +0.043 ns, 23.75% LUT, `system_top.bit` + `.xsa` |
| Runtime load `.200` / `.201` | PASS — FPGA manager + vendor `v0.38`; DDS 9.01.b→**9.02.b** on both |
| TC-HW-01 / 02 / 04 | PASS on `.200`; HW-01/02 on `.201` after ADC rebind; RX DMA smoke 128 KiB |

Next: tier-4 RF parity (vendor↔bypass interleaved), then `dfe_rf` slot. See
`docs/test-plan.md`, `docs/block-design.md`, `docs/runtime-load.md`.
