# fpga-platform — Implementation Plan

| | |
|---|---|
| Status | Approved direction, execution not started (2026-11-27) |
| Owner project | `projects/fpga-platform/` (to be created) |
| Companion | `docs/ofdm-link/system-specification.md` §13; evaluation gates in `docs/ofdm-link/simulation-before-fpga-evaluation.md`; hardware matrix in `projects/fpga-platform/docs/test-plan.md` |
| Scope | FPGA only. Linux/userspace is already proven on vendor firmware and will be reused as-is until the platform is stable |

## 1. Goals

1. A **reusable FPGA platform** — one base design per board, reused by any future project (`ofdm-link` today; radar, other modems later).
2. Built from **TCL + RTL sources only**, version-controlled in this git repo, reproducible on any machine with the pinned toolchain.
3. **Reconstructed cleanly at Vivado 2026.1** — the version installed on the host — not upgraded from vendor 2021.1 / openwifi 2022.2 project files.
4. **Optimized for the RF front end**: LVDS timing margin at full 61.44 MSPS, DC/IQ correction, clipping protection, microsecond RF control through the AD9361 control pins — the things the host software PHY can never do.

Non-goals for the first iteration: the full OFDM PHY in fabric, custom kernel drivers, changes to Linux boot flow.

## 2. Source-of-truth inventory (verified facts, no internet needed)

Everything needed is already on disk:

| Fact | Value | Source |
|---|---|---|
| FPGA device | `xc7z020clg400-2` (package CLG400, speed -2) | vendor patch `plutosky-7020-plutosdr-fw-v0.38.patch` (`system_project.tcl` hunk) |
| DDR | MT41K256M16 RE-125, **32-bit** bus, 1 GB | same patch (`system_bd.tcl` hunk) |
| PS peripherals | ENET0 MIO 16..27 + MDIO MIO 52..53, UART1 MIO 8..9, SD0 50 MHz, QSPI single-SS, USB0 reset MIO 46, SPI0 routed over **EMIO** | same patch |
| Fabric clocks | FCLK0 = 100 MHz, FCLK1 = 200 MHz (IDELAYCTRL reference), S_AXI_HP1 + S_AXI_HP2 | same patch |
| AD9361 interface | LVDS DDR, 2R2T, 6 data pairs each way, `ADC_INIT_DELAY 30` | same patch + `plutosky-7020-clg400-pinout.xdc` |
| AD9361 control pins in PL | `enable`=T15, `txnrx`=P18, `gpio_en_agc`=P20, `gpio_ctl[0..3]`=J19/K14/L17/J20, `gpio_status[0..7]`, `gpio_resetb`=R19 | pinout XDC |
| Control SPI | PS SPI0 over EMIO: `spi_csn`=R17, `spi_clk`=V18, `spi_mosi`=P16, `spi_miso`=V17 (LVCMOS25) | pinout XDC |
| Upstream HDL baseline | `hdl_2026_r1` already contains `projects/pluto/` (with `axi_tdd`) and `projects/fmcomms2/zed/` | `repos/analogdevicesinc/hdl` checkout |
| Device tree reference | full factory DTB decompiled | `projects/ofdm-link/legacy/plutosky-factory-boot/plutosky-factory.dts` |
| Schematics | 3 revisions incl. PA variant | `projects/ofdm-link/refs/plutosky-hw/` |

## 3. Repository organization decision

- Upstream libraries move to `thirdparty/` — kept on disk **for offline reference only**, git-ignored, pinned in the manifest, recreated with `scripts/sync-repos.py` when missing. Their git checkouts stay shallow/sparse. Old `repos/` paths are deleted after migration (saves ~8.9 GB of duplication).
- Owned code lives in git under `projects/fpga-platform/` and `projects/linux-bsp/`.
- Nothing copied wholesale from upstream into git; small vendored files only when deliberately forked, with original license headers preserved.
- Generated artifacts (`*.xpr`, `*.bit`, `*.xsa`, `/build/`, `/output/`) never committed — they are regenerable by definition.

## 4. fpga-platform architecture: base shell + user DSP slot

```
┌──────────────────────────── base shell (per board) ────────────────────────────┐
│ PS7 (DDR/ENET/SD/UART/SPI0-EMIO)   AXI interconnect   axi_ad9361 (LVDS PHY)    │
│ RX: AD9361 → axi_ad9361 → util_cpack2 → axi_dmac → S_AXI_HP1 → DDR             │
│ TX: DDR → S_AXI_HP2 → axi_dmac → util_upack2 → axi_ad9361 → AD9361             │
│                                                       │                        │
│                                            ┌── user DSP slot ──┐               │
│   AXI4-Stream taps + AXI4-Lite CSR @0x43C0_0000:    │  profile selectable      │
│     bypass | dfe_rf | ofdm_phy | <future project>   │                          │
└───────────────────────────────────────────────────────────────────────────────┘
```

- The **user DSP slot** is the reuse mechanism: fixed stream/control interface, fixed base address, fixed interrupt. New projects implement a new profile instead of touching the shell.
- Profile 0 `bypass` must be functionally identical to the vendor data plane (bit-exact IQ loopback) — it is the regression reference for everything later.
- Board differences are confined to `boards/<board>/`: XDC, PS7 preset TCL, `system_top.v` port list. RTL and IP configuration are shared.

## 5. Reconstruction method (the "flexible" part)

Reconstruct by **porting semantics onto the hdl_2026_r1 pluto skeleton**, not by blind-patching:

1. Start from `hdl_2026_r1` `projects/pluto/` — already modern (has `axi_tdd`, `ilconcat/ilslice` instead of legacy `xlconcat/xlslice`).
2. Apply the PlutoSky-7020 deltas as a curated TCL overlay:
   - `adi_project_create ... "xc7z020clg400-2"`
   - PS7 parameter block exactly as in the vendor patch (section 2 table)
   - LVDS port changes in `system_top.v` (32-bit DDR bus, `*_p/*_n` ports, `iic`, `pl_spi_*`)
   - board XDC from `plutosky-7020-clg400-pinout.xdc`
3. Keep the vendor patch file as the reference document; the overlay is owned, commented, and minimal — this is what survives future Vivado upgrades, because it contains only board truth, not tool-version artifacts.
4. Build script `scripts/build.sh <board> <profile>` runs `vivado -mode batch`, exports XSA, and writes a manifest (git commit of fpga-platform, hdl pin commit, Vivado version, timing summary) into `output/`.

## 6. Execution phases and exit gates

Linux stays on vendor firmware throughout phases 0–3: the custom bitstream is loaded on top of it (either through the FPGA manager at runtime or by replacing only the bitstream inside the vendor SD boot set — decided at phase 3 gate; no devicetree work needed while register maps match the vendor design).

| Phase | Content | Exit gate |
|---|---|---|
| **P0 — Toolchain smoke** (~0.5 day) | Build the five library IPs (`axi_ad9361`, `axi_dmac`, `axi_tdd`, `util_cpack2`, `util_upack2`) of `hdl_2026_r1` with Vivado 2026.1, `ADI_IGNORE_VERSION_CHECK=1` | all IPs package cleanly; any incompatibilities recorded as patches |
| **P1 — Base shell, bypass profile** (days 1–3) | plutosky_7020 target: TCL overlay, XDC, synthesis+implementation, timing/CDC reports | `WNS ≥ 0`, `THS ≥ 0`, no critical CDC warnings at `rx_clk` 245.76 MHz constraint; bitstream + XSA produced |
| **P2 — On-bench digital validation** (days 3–5) | Boot vendor SD with custom PL; SPI probe; AD9361 BIST PRBS eye scan (TC-HW-03); digital loopback bit-exactness (TC-HW-04); AXI-survives-clock-loss (TC-HW-02) | all pass on both boards |
| **P3 — RF parity with vendor** (days 5–7) | Replay `waveform-lab` key demos through the custom PL: single tone purity, FSK CRC sweep, one OFDM packet | metrics ≥ vendor baseline; no TX underrun regression |
| **P4 — ZedBoard second target** (days 7–9) | Same RTL, `boards/zedboard_fmcomms2/` only | same gates as P1–P3 on ZedBoard |
| **P5 — First RF optimization slot `dfe_rf`** (weeks 2–4) | DC blocker, clip/peak detector + telemetry, TX burst/ENSM controller, then DDC/DUC and CFR — each block individually bypass-able, cocotb-verified, A/B measured on coax | test matrix tier 4 (RF) entries pass |
| **P6 — OFDM PHY in fabric** (later) | fixed-point port of `projects/ofdm-link/sim/octave/` validated against golden captures | decode of 7/7 golden captures in RTL sim, then over RF |

## 7. Risks and pre-emptive answers

| Risk | Mitigation |
|---|---|
| `hdl_2026_r1` targets Vivado 2025.1 by default; 2026.1 may rename/deprecate IP versions | P0 exists exactly to surface this cheaply; fixes recorded as small patches in `projects/fpga-platform/patches/` |
| LVDS timing at 61.44 MSPS marginal on clg400 routing | PRBS eye scan is part of P2 acceptance; constraint values verified against AD9361 datasheet in P1 signoff |
| Vendor devicetree assumptions (register layout of `axi_ad9361` at `0x79020000`, DMA at `0x7C4x0000`) | bypass profile keeps identical addresses so vendor rootfs works unmodified |
| Boot-time bitstream replacement risk | QSPI never touched; SD backups exist and are hash-verified; runtime FPGA-manager reload path kept as alternative |
| Host Vivado license/part support | xc7z020 is covered by the free Standard edition — confirm in P0 before investing in P1 |

## 8. Immediate next actions (execution order)

1. Reorganize `repos/` → `thirdparty/` (move the two heavy trees already correct, shallow-clone the rest, update manifest paths, update `.gitignore`, delete `repos/`).
2. Create `projects/fpga-platform/` skeleton: `boards/`, `scripts/`, `rtl/` (empty user slot), `patches/`, `README.md` with the pin/parameter truth table copied from section 2.
3. Run P0 library smoke build and record results in a report.
4. Write the plutosky_7020 TCL overlay and run the first full implementation (P1).
