# Zynq-7000 SDR (openwifi) — Documentation Collection

[Workspace overview](README.md) · [PlutoSky setup and tests](projects/PLUTOSKY.md)

Two target platforms share this workspace:

| | Board A | Board B |
|---|---|---|
| **Platform** | **ZedBoard (Zynq-7020) + AD-FMCOMMS3-EBZ** | **PlutoSky 7020 (R1 / `xc7z020clg400`)** (OpenSourceSDRLab; originally mistaken for R2/`clg484`) |
| **RFIC** | AD9361, 70 MHz–6 GHz | AD9361, 70 MHz–6 GHz (verified on bench) |
| **openwifi board name** | `zed_fmcs2` | none upstream (`plutosky_r2` targets `clg484` — blocked on `clg400`) |
| **openwifi build flow** | Kuiper overlay, OpenWrt, PetaLinux | blocked upstream; active PL path: `projects/fpga-platform/` on vendor `v0.38` |
| **Board docs** | flat `docs/` files + `docs/wiki/analog/` (sections below) | **`docs/plutosky/`** |

The transceiver (AD936x), SoC family (Zynq-7000) and openwifi stack are common
to both — sections 1–4 are mostly shared material. Board-specific reading
orders are in section 5.

Collected: 2026-11-10 (PlutoSky added 2026-11-27). Everything below is local;
online-only resources are listed at the bottom.

---

## 0. Active Projects & Master Plan (`projects/`)

- **[`projects/README.md`](projects/README.md)** — top-level directory across PlutoSky 7020 (`fpga-platform`, `ofdm-link`, `fm-radio`, `vna-sa`) and ZedBoard (`openwifi-zed`, `wifi6-zed-lab`).
- **[`projects/ofdm-link/README.md`](projects/ofdm-link/README.md)** & **[`projects/ofdm-link/EXAMPLES.md`](projects/ofdm-link/EXAMPLES.md)** — unified `./ofdm-link` CLI, `Makefile`, and step-by-step runbook for split TX/RX OFDM & QPSK image/video RF demos, Octave PHY simulation, and Python `refdec`.
- **[`projects/fm-radio/README.md`](projects/fm-radio/README.md)** — standalone PlutoSky 7020 FM Radio (`TX/fm_tx.py` and `RX/fm_rx.py` over Ethernet `libiio`), Wave Lock + Digital AFC + band scanner, voice DSP, `-80 dBm` / `1 kHz` SINAD measurement, and Phase-2 Zig UI protocol.
- **[`projects/vna-sa/README.md`](projects/vna-sa/README.md)** — standalone single-board PlutoSky 7020 Spectrum Analyzer (`sa`), 2-port $S_{21}$ VNA, and 1-port SOL-calibrated $S_{11}$ Antenna VNA with Smith Chart & Touchstone export.
- **`docs/ofdm-link/masterplan.md`** — the deep plan for the 20–30 m (later 1 km+) OFDM link demo: PetaLinux/openwifi vs custom `fpga-platform` PL bitstream strategy.

---

## 1. `docs/pdf/` — Official hardware documents

Grouped by topic for quick lookup — shared chip documents first, then per-board:

| Group | Contents |
| ------ | -------- |
| **`docs/pdf/ad9361/`** | AD9361 RF transceiver documents — shared by **both** boards |
| **`docs/pdf/zynq7000/`** | Zynq-7000 SoC TRM — shared by **both** boards (same XC7Z020) |
| **`docs/pdf/zedboard/`** | Board A hardware documents |
| **`docs/pdf/plutosky/`** | Board B hardware documents (schematic, QSG, GNU Radio guide) |
| **`docs/pdf/openwifi/`** | openwifi research: papers + master's theses (see subsection below) |

### `docs/pdf/ad9361/` — the RF transceiver (both boards)

| File | Description | Source |
| ------ | ------------- | -------- |
| `AD9361_datasheet_RevG.pdf` | AD9361 data sheet, Rev G (Mar 2024, latest) | ADI via datasheetall mirror |
| `AD9361_Reference_Manual_UG-570.pdf` | AD9361 Reference Manual, Rev A — **the** functional doc: ENSM, gain control, filters, calibration, digital interface | ADI via github mirror |
| `AD9361_Register_Map_UG-671.pdf` | AD9361 Register Map Reference Manual — every SPI register bit | ADI via github mirror |

### `docs/pdf/zynq7000/` — the SoC (both boards)

| File | Description | Source |
| ------ | ------------- | -------- |
| `Zynq-7000_TRM_UG585.pdf` | Zynq-7000 SoC Technical Reference Manual v1.12.2 (Jul 2018, latest) — PS/PL architecture, all registers | AMD via university mirror |

### `docs/pdf/zedboard/` — Board A hardware

| File | Description | Source |
| ------ | ------------- | -------- |
| `ZedBoard_HW_UG_v2_2.pdf` | ZedBoard Hardware User's Guide (jumpers, FMC pinout, clocks, DDR3) | Digilent |
| `ZedBoard_RevD2_Schematic.pdf` | ZedBoard Rev D.2 full schematic | Avnet via github mirror |
| `ZedBoard_Getting_Started.pdf` | ZedBoard getting-started guide | Avnet via github mirror |
| `zedboard_master_XDC_RevC_D_v3.xdc` | ZedBoard master constraints file | Avnet via github mirror |

### `docs/pdf/openwifi/` — openwifi research & theses (from `openwifi-hw-img/doc_repo`)

Academic documents behind the openwifi project — the deep-dives for PHY,
SICS/HLS design, security research and CSI sensing.

| File | Topic | Use it for |
| ------ | ------ | ---------- |
| `openwifi_VTC2020_paper.pdf` | Jiao et al., "openwifi: a free and open-source IEEE802.11 SDR implementation on SoC" (IEEE VTC2020-Spring) | **The cite-as paper** — overall architecture; read this first |
| `Thijs-FCCM2023.pdf` (+ `-poster.jpg`) | "Accelerating FPGA-Based Wi-Fi Transceiver Design and Prototyping by High-Level Synthesis" (FCCM 2023) | The HLS design methodology behind openwifi's baseband — how/why the tx/rx chains are written in Vivado HLS |
| `Jasper_Devreker_masterproef.pdf` | Developing IEEE 802.11 PHY fuzzing capabilities using openwifi | PHY fuzzing setup; how to inject malformed frames at the physical layer |
| `Steven_Heijse_masterproef.pdf` | IEEE 802.11 Physical Layer Fuzzing Using OpenWifi (marked confidential until 2030 by the author — distributed publicly in the upstream repo; keep local) | Continuation/deeper PHY-fuzzing work |
| `Thomas_Schuddinck_masterproef.pdf` | Cybersecurity: Breaking IEEE 802.11 Devices at the Physical Layer | PHY-layer attack surface, jamming/protocol-breakdown experiments |
| `Cedric_Den_Haese_masterproef.pdf` | Implementation of spatial diversity and multiplexing on openwifi | MIMO/spatial-diversity modifications, multi-antenna experimentation |
| `Seppe_Dejonckheere_masterproef.pdf` | CSI sensing authorisation mechanism using openwifi | CSI (channel state information) extraction architecture — pairs with the CSI app notes |
| `openwifi-Entity.pdf` / `openwifi-Individual.pdf` | openwifi Contributor License Agreement templates (blank legal forms) | Only needed if contributing code upstream to open-sdr |

Not fetched (registration-gated or no clean mirror):

- **AD9361 Design File Package** (schematics, BOM, Allegro/Gerber for FMCOMMS boards):
  `https://www.analog.com/media/en/engineering-tools/design-tools/AD9361_Design_File_Package.zip` — requires analog.com login.
- **DS190** Zynq-7000 Overview datasheet — AMD docs.amd.com only serves an HTML viewer now.
- **AN-2597** (ADI OFDM HDL reference modem for AD936x) and **AN-1441** (PRBS LVDS calibration) — analog.com blocks non-browser fetches; open in a browser.

## 2. `docs/wiki/analog/` — Offline wiki.analog.com exports

ADI migrated most wiki docs to Sphinx sites; each directory contains a wget
snapshot (HTML + assets). Open the `index.html`-equivalent file listed.

| Dir | Page | Content |
| ----- | ------ | --------- |
| `fmcomms3-ebz/` | AD-FMCOMMS3-EBZ User Guide (legacy wiki) | Board overview, jumpers, connectors |
| `ad-fmcomms2-ebz/` | AD-FMCOMMS2-EBZ system doc | Carrier/FMC hardware doc (applies to FMCOMMS3 too) |
| `quickstart/` | FMCOMMS quickstart hub | Bring-up flow |
| `zynq/`…`/quickstart/zynq.html` | Quickstart on Zynq carriers | SD card prep for ZedBoard-class carriers |
| `zynq/`…`/linux-drivers/platforms/zynq.html` | Zynq platform driver doc | IIO + Zynq specifics |
| `zynq/`…`/linux-build/generic/zynq.html` | Building the Zynq kernel & devicetree | Kernel/u-boot/devicetree build |
| `ad9361/` | AD9361 Linux driver | IIO device attributes, channels, controls |
| `ad9361-customization/` | AD9361 driver customization | Init params, filter loading, ENSM config |
| `axi_ad9361/` | AXI AD9361 IP core (HDL docs) | FPGA interface registers/utilities |
| `build/` | Build an HDL project | How to build ADI HDL reference designs |
| `kuiper-linux/` | ADI Kuiper Linux | The SD-card image openwifi builds on |
| `2x2/`…`/hardware.html` | FMCOMMS2/3 hardware | Bandwidth, connectors, and the carrier. The old wiki URL redirects to the developer.analog.com hardware page |
| `2x2/`…`/reference_hdl.html` | HDL projects list | The old `reference_hdl` URL now redirects here |
| `2x2/github.io/fmcomms2-hdl.html` | FMCOMMS2/3/4 HDL project | The carrier project page for `projects/fmcomms2` |
| `2x2/`…`/basic_iq_datafiles.html` | Basic IQ data files | IQ file layout and sample rate |
| `2x2/`…`/filters.html` | FMCOMMS2 system page | The old filters URL now redirects to this page. A separate filter-wizard URL returned an error on the retry |
| `2x2/`…`/multi-chip-sync.html` | Multi-chip sync | `libad9361-iio` sync for more than one AD9361. The same calls apply to two FMCOMMS3 cards |
| `2x2/github.io/adi.ad936x.html` | pyadi-iio `adi.ad9361` | Class page. `ad9361` is documented on `adi.ad936x` |
| `2x2/`…`/pyadi-iio.html` | pyadi-iio wiki | Device-specific Python interfaces for IIO drivers |
| `2x2/github.io/pyadi-buffers.html` | pyadi-iio buffers | Buffer how-to. The Kuiper snapshot has no buffer page |
| `2x2/github.io/libiio-buffer.html` | libiio Buffer | Buffer API. The libiio wiki page returned an error, so this API page is the saved copy |

### `docs/wiki/opensourcesdrlab/` — PlutoSky vendor manuals (offline R2 snapshots)

| Dir | Content |
| ----- | --------- |
| `plutosky-r2-user-manual/` | Full user manual: hardware, clocks, both firmwares, Windows/Linux usage |
| `plutosky-r2-tezuka-firmware-user-manual/` | Tezuka deployment: SD boot, config.txt, web dashboard, Maia-SDR, brick recovery |
| `plutosky-r2-openwifi-user-manual/` | Vendor's openwifi flashing/usage guide |

## 3. `repos/` — Source trees (the real "docs" for hacking)

The trees are upstream checkouts and stay out of this git repo. `repos.manifest.json`
pins each URL and commit. Recreate or refresh them with `scripts/sync-repos.py`.

### `open-sdr/` (all shallow clones, `--depth 1`)

| Repo | Purpose | Where the docs are |
| ------ | --------- | -------------------- |
| `openwifi/` | Linux driver + user-space tools + all docs | `doc/README.md` (master index), `doc/app_notes/` (CSI, IQ capture, radar, fuzzer, 802.11n, HLS, ad-hoc/AP two-SDR, inject_80211, dynamic FPGA loading, perf counters, known tricks), `doc/img_build_instruction/{kuiper.md,openwrt/,buildroot/}`, `doc/known_issue/`, `doc/publications.md`, `doc/videos.md`, `AGENTS.md` |
| `openwifi-hw/` | FPGA design | `README.md` (build/migrate instructions), `boards/zed_fmcs2/` (your board project), `ip/` (openofdm_rx, xpu, rx_intf, tx_intf, side_ch cores), `gpio_led.md` |
| `openwifi-hw-img/` | Prebuilt bitstreams | `boards/zed_fmcs2/sdk/` (system_top.xsa etc.) |
| `openofdm/` | Standalone OFDM PHY core | `README.md` |
| `openwrt-openwifi/` + `openwrt-openwifi-packages-feed/` | OpenWrt build path | `doc/img_build_instruction/openwrt/` in openwifi repo |
| `openwifi-community-wiki/` | Third-party openwifi notes (thomas-montano/OpenWifi-Wiki) | MkDocs source, FAQ/resources |

### `opensourcesdrlab/`

| Repo | Purpose | Where the docs are |
| ------ | --------- | -------------------- |
| `PlutoSky-R2/` | Board B vendor R2 repo (archived reference; bench boards are R1/`clg400`): schematic, Quick Start Guide, firmware source patches, GNU Radio examples, Vivado bare-metal tests | `README.md`, `docs/Quick-Start-Guide.md`; details digested in `docs/plutosky/` |

### `analogdevicesinc/` (sparse/blobless clones — offline-friendly)

| Repo | Checkout scope | Key paths |
| ------ | ---------------- | ----------- |
| `linux/` | `--filter=blob:none` + sparse cone: `Documentation`, `arch/arm/boot/dts`, `devicetree/bindings/iio`, `drivers/iio/{adc,amplifiers,frequency}` | `drivers/iio/adc/ad9361.c`, `ad9361_conv.c` — the kernel driver |
| `hdl/` | `--filter=blob:none`, Git LFS for images | `projects/fmcomms2/zed/` — **your exact ref design** (`system_bd.tcl`, `system_top.v`); `library/axi_ad9361/`; `docs/` |
| `libiio/`, `iio-oscilloscope/` | full | IIO userspace lib + oscilloscope app |
| `libad9361-iio/` | full | AD9361-specific IIO lib: FIR filter design, MCS sync |
| `no-OS/` | full | `drivers/rf-transceiver/ad9361/` — bare-metal driver (best register-level reference alongside UG-671) |
| `pyadi-iio/` | full | Python bindings/examples |
| `TransceiverToolbox/` | full | MATLAB/Simulink + AD9361 Filter Wizard |

To widen a sparse checkout later: `git sparse-checkout disable` inside the repo
(`linux` also needs `--filter` blobs fetched on demand — they come from origin).

Note: `hdl` uses git-lfs — installed locally at `~/.local/bin/git-lfs`.

## 4. Online-only essentials

| Resource | URL |
| ---------- | ----- |
| openwifi repo (live) | <https://github.com/open-sdr/openwifi> |
| openwifi commercial/subscription site | <https://openwifi.tech> |
| ADI AD9361 product page + design files | <https://www.analog.com/en/products/ad9361.html> |
| AD9361 Linux driver wiki (live) | <https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361> |
| AD9361 HDL ref design docs (live) | <https://wiki.analog.com/resources/fpga/docs/axi_ad9361> |
| FMCOMMS3 user guide (live) | <https://wiki.analog.com/resources/eval/user-guides/ad-fmcomms3-ebz> |
| libiio Doxygen docs | <https://analogdevicesinc.github.io/libiio/> |
| EngineerZone AD9361 support | <https://ez.analog.com/rf/wide-band-rf-transceivers/> |
| AMD docs portal (UG585 viewer, DS190, etc.) | <https://docs.amd.com> |

## 5. Suggested reading order

### Board A — ZedBoard + FMCOMMS3 bring-up

1. `docs/pdf/zedboard/ZedBoard_Getting_Started.pdf` + `ZedBoard_HW_UG_v2_2.pdf` — board basics, FMC/jumper settings.
2. `docs/wiki/analog/fmcomms3-ebz/` + `ad-fmcomms2-ebz/` — the FMC card.
3. `repos/open-sdr/openwifi/README.md` → `doc/img_build_instruction/kuiper.md` — SD image + driver build (or use a prebuilt image + `openwifi-hw-img/boards/zed_fmcs2/`).
4. `scripts/adi-kuiper-linux.sh` for the self-built ADI Linux/openwifi card artifacts (see `scripts/README.md`).
5. `scripts/sdcard-setup.sh` and `docs/sdcard-flash.md` to flash `output/openwifi-boot` onto a card on the host PC.
6. `docs/fpga-programming-and-ad9361-control.md` — `.bit`/`.bit.bin`/`BOOT.BIN` formats, boot-time vs. runtime FPGA programming (fpga manager), and how the AD9361 is controlled over SPI (IIO sysfs, `pyadi-iio`, openwifi `sdr0`).
7. `docs/datapath-and-iq-streaming.md` — Zynq-7020 PS/PL datapath flowcharts, ADI 2×2 vs. `openwifi` `/boot` switching, and I/Q streaming (`pyadi-iio`, `iio_readdev`, Gqrx, SDR++).
8. `docs/pdf/ad9361/AD9361_datasheet_RevG.pdf` → `UG-570` for theory; keep `UG-671` + `no-OS/drivers/rf-transceiver/ad9361/` open when touching registers.
9. `docs/pdf/openwifi/openwifi_VTC2020_paper.pdf` + `doc/app_notes/` — architecture deep-dive, then CSI/IQ/radar recipes.
10. `docs/wiki/analog/2x2/` — FMCOMMS2/3 hardware, IQ file layout, multi-chip sync, the FMCOMMS2/3/4 HDL project, and the pyadi-iio `adi.ad9361` class and buffer pages. AN-2597 is still not fetched.
11. `docs/course/README.md` — OFDM labs in `labs/adi_2x2/` and `labs/openwifi/`, plus `report-template.md` and `data-collection.md`.
12. `projects/README.md` — extended lab programs: HE-shaped PHY (`projects/wifi6-zed-lab/`, host then PL HE slice per its milestones), PS+PL openwifi router bench (`zed-router-lab/`), and the self-built openwifi image versions (`openwifi-zed/` — OpenWrt and PetaLinux).
13. `docs/pdf/zynq7000/Zynq-7000_TRM_UG585.pdf` — PS/PL, DMA, interrupts reference while hacking FPGA/driver.

### Board B — PlutoSky 7020 (R1 / `clg400`) bring-up

1. `docs/plutosky/README.md` — board overview, RFIC verification (`AD9361`), documentation map (note: vendor manuals label the product R2/`clg484`, whereas our bench units are R1/`clg400`).
2. `docs/plutosky/first-boot-notes.md` — what our unit actually did on first power-up; open verification items.
3. `docs/plutosky/hardware.md` + `docs/pdf/plutosky/PlutoSky-R2_Schematic.pdf` — connectors, boot switch, clocking.
4. `docs/plutosky/connecting.md` — serial console, USB gadget `192.168.2.1`, Ethernet, iio host tools.
5. `docs/plutosky/firmware-and-boot.md` — the three firmware worlds, flashing, unbrick. **Back up the factory SD before experimenting.**
6. `docs/plutosky/openwifi-on-plutosky.md` + `projects/ofdm-link/reports/hardware-openwifi/clg400-vs-clg484-rootcause.md` — why the upstream openwifi buildroot (`plutosky_r2` / `clg484`) path is blocked on `clg400` hardware.
7. Vendor manuals offline under `docs/wiki/opensourcesdrlab/` for the deep dives (Tezuka features, Windows tooling).
8. Shared AD9361/IIO material: same as Board A steps 6–9 (the chips and driver are identical).

## 6. Image-build paths

### Board A — ZedBoard + FMCOMMS2/3

| Path | Doc | What it boots |
| ------ | ----- | ---------------- |
| Self-built ADI Linux/openwifi | `scripts/adi-kuiper-linux.sh` and `scripts/README.md` | Locally built kernel, modules, device tree, and `zed_fmcs2` boot artifacts. BOOT.BIN packaging uses `<build-machine>` when Xilinx tools are not local |
| PetaLinux 2022.2 console | `scripts/penta-linux.sh` and `docs/petalinux-build-workflow.md` | Step-by-step FSBL/U-Boot/kernel/rootfs build, optional AD9361 integration. Serial + Ethernet console |
| openwifi OpenWrt version | `projects/openwifi-zed/openwrt/` | Fully source-built small openwifi image — one-command `build.sh`, no Xilinx tools needed |
| openwifi PetaLinux version | `projects/openwifi-zed/petalinux/` | Fully source-built boot chain + rootfs incl. proper FSBL, with openwifi integration guide |
| OpenWrt (upstream doc) | `repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/README.md` | openwifi on OpenWrt |

### Board B — PlutoSky 7020 (R1 / `clg400`)

| Path | Doc | What it boots |
| ------ | ----- | ---------------- |
| Vendor stock/Tezuka + `projects/fpga-platform/` PL | `docs/plutosky/firmware-and-boot.md`, `projects/fpga-platform/README.md` | Vendor PlutoSDR-compatible Linux `v0.38` + custom `xc7z020clg400-2` PL bitstreams (`bypass`, `dfe_rf`, `ofdm_phy`) |
| openwifi buildroot (`plutosky_r2`, blocked on `clg400`) | `docs/plutosky/openwifi-on-plutosky.md`, `projects/ofdm-link/reports/hardware-openwifi/clg400-vs-clg484-rootcause.md` | Upstream `plutosky_r2` FIT image targets `clg484` and cannot probe AD9361 on our `clg400` boards (historical M-OS1/M-OS2 reference only) |
