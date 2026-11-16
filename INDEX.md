# ZedBoard + AD9361 (openwifi / SDR) — Documentation Collection

Target platform: **ZedBoard (Zynq-7020) + AD-FMCOMMS3-EBZ (AD9361, 70 MHz–6 GHz)**
openwifi board name: `zed_fmcs2` (works with FMCOMMS2/3/4; FMCOMMS3 = wide-range AD9361)

Collected: 2026-11-10. Everything below is local; online-only resources are
listed at the bottom.

---

## 1. `docs/pdf/` — Official hardware documents

| File | Description | Source |
|------|-------------|--------|
| `AD9361_datasheet_RevG.pdf` | AD9361 data sheet, Rev G (Mar 2024, latest) | ADI via datasheetall mirror |
| `AD9361_Reference_Manual_UG-570.pdf` | AD9361 Reference Manual, Rev A — **the** functional doc: ENSM, gain control, filters, calibration, digital interface | ADI via github mirror |
| `AD9361_Register_Map_UG-671.pdf` | AD9361 Register Map Reference Manual — every SPI register bit | ADI via github mirror |
| `openwifi_VTC2020_paper.pdf` | Jiao et al., "openwifi: a free and open-source IEEE802.11 SDR implementation on SoC", IEEE VTC2020-Spring — the cite-as paper | orca-project.eu |
| `ZedBoard_HW_UG_v2_2.pdf` | ZedBoard Hardware User's Guide (jumpers, FMC pinout, clocks, DDR3) | Digilent |
| `ZedBoard_RevD2_Schematic.pdf` | ZedBoard Rev D.2 full schematic | Avnet via github mirror |
| `ZedBoard_Getting_Started.pdf` | ZedBoard getting-started guide | Avnet via github mirror |
| `Zynq-7000_TRM_UG585.pdf` | Zynq-7000 SoC Technical Reference Manual v1.12.2 (Jul 2018, latest) — PS/PL architecture, all registers | AMD via university mirror |
| `zedboard_master_XDC_RevC_D_v3.xdc` (in `docs/pdf/`) | ZedBoard master constraints file | Avnet via github mirror |

Not fetched (registration-gated or no clean mirror):
- **AD9361 Design File Package** (schematics, BOM, Allegro/Gerber for FMCOMMS boards):
  `https://www.analog.com/media/en/engineering-tools/design-tools/AD9361_Design_File_Package.zip` — requires analog.com login.
- **DS190** Zynq-7000 Overview datasheet — AMD docs.amd.com only serves an HTML viewer now.
- **AN-2597** (ADI OFDM HDL reference modem for AD936x) and **AN-1441** (PRBS LVDS calibration) — analog.com blocks non-browser fetches; open in a browser.

## 2. `docs/wiki/analog/` — Offline wiki.analog.com exports

ADI migrated most wiki docs to Sphinx sites; each directory contains a wget
snapshot (HTML + assets). Open the `index.html`-equivalent file listed.

| Dir | Page | Content |
|-----|------|---------|
| `fmcomms3-ebz/` | AD-FMCOMMS3-EBZ User Guide (legacy wiki) | Board overview, jumpers, connectors |
| `ad-fmcomms2-ebz/` | AD-FMCOMMS2-EBZ system doc | Carrier/FMC hardware doc (applies to FMCS3 too) |
| `quickstart/` | FMCOMMS quickstart hub | Bring-up flow |
| `zynq/`…`/quickstart/zynq.html` | Quickstart on Zynq carriers | SD card prep for ZedBoard-class carriers |
| `zynq/`…`/linux-drivers/platforms/zynq.html` | Zynq platform driver doc | IIO + Zynq specifics |
| `zynq/`…`/linux-build/generic/zynq.html` | Building the Zynq kernel & devicetree | Kernel/u-boot/devicetree build |
| `ad9361/` | AD9361 Linux driver | IIO device attributes, channels, controls |
| `ad9361-customization/` | AD9361 driver customization | Init params, filter loading, ENSM config |
| `axi_ad9361/` | AXI AD9361 IP core (HDL docs) | FPGA interface registers/utilities |
| `build/` | Build an HDL project | How to build ADI HDL reference designs |
| `kuiper-linux/` | ADI Kuiper Linux | The SD-card image openwifi builds on |

## 3. `repos/` — Source trees (the real "docs" for hacking)

The trees are upstream checkouts and stay out of this git repo. `repos.manifest.json`
pins each URL and commit. Recreate or refresh them with `docs/scripts/sync-repos.py`.

### `open-sdr/` (all shallow clones, `--depth 1`)

| Repo | Purpose | Where the docs are |
|------|---------|--------------------|
| `openwifi/` | Linux driver + user-space tools + all docs | `doc/README.md` (master index), `doc/app_notes/` (CSI, IQ capture, radar, fuzzer, 802.11n, HLS, ad-hoc/AP two-SDR, inject_80211, dynamic FPGA loading, perf counters, known tricks), `doc/img_build_instruction/{kuiper.md,openwrt/,buildroot/}`, `doc/known_issue/`, `doc/publications.md`, `doc/videos.md`, `AGENTS.md` |
| `openwifi-hw/` | FPGA design | `README.md` (build/migrate instructions), `boards/zed_fmcs2/` (your board project), `ip/` (openofdm_rx, xpu, rx_intf, tx_intf, side_ch cores), `gpio_led.md` |
| `openwifi-hw-img/` | Prebuilt bitstreams | `boards/zed_fmcs2/sdk/` (system_top.xsa etc.) |
| `openofdm/` | Standalone OFDM PHY core | `README.md` |
| `openwrt-openwifi/` + `openwrt-openwifi-packages-feed/` | OpenWrt build path | `doc/img_build_instruction/openwrt/` in openwifi repo |
| `openwifi-community-wiki/` | Third-party openwifi notes (thomas-montano/OpenWifi-Wiki) | MkDocs source, FAQ/resources |

### `analogdevicesinc/` (sparse/blobless clones — offline-friendly)

| Repo | Checkout scope | Key paths |
|------|----------------|-----------|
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
|----------|-----|
| openwifi repo (live) | https://github.com/open-sdr/openwifi |
| openwifi commercial/subscription site | https://openwifi.tech |
| ADI AD9361 product page + design files | https://www.analog.com/en/products/ad9361.html |
| AD9361 Linux driver wiki (live) | https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361 |
| AD9361 HDL ref design docs (live) | https://wiki.analog.com/resources/fpga/docs/axi_ad9361 |
| FMCOMMS3 user guide (live) | https://wiki.analog.com/resources/eval/user-guides/ad-fmcomms3-ebz |
| libiio Doxygen docs | https://analogdevicesinc.github.io/libiio/ |
| EngineerZone AD9361 support | https://ez.analog.com/rf/wide-band-rf-transceivers/ |
| AMD docs portal (UG585 viewer, DS190, etc.) | https://docs.amd.com |

## 5. Suggested reading order (ZedBoard + FMCS3 bring-up)

1. `docs/pdf/ZedBoard_Getting_Started.pdf` + `ZedBoard_HW_UG_v2_2.pdf` — board basics, FMC/jumper settings.
2. `docs/wiki/analog/fmcomms3-ebz/` + `ad-fmcomms2-ebz/` — the FMC card.
3. `repos/open-sdr/openwifi/README.md` → `doc/img_build_instruction/kuiper.md` — SD image + driver build (or use a prebuilt image + `openwifi-hw-img/boards/zed_fmcs2/`).
4. `docs/scripts/build-zedboard-sd-image.sh` — open-source ZedBoard SD image (Buildroot). This is the build to run on shared hosts. `docs/petalinux-zynq7020-quickstart.md` is the PetaLinux 2022.2 recipe for a workstation that already has those tools.
5. `docs/pdf/AD9361_datasheet_RevG.pdf` → `UG-570` for theory; keep `UG-671` + `no-OS/drivers/rf-transceiver/ad9361/` open when touching registers.
6. `docs/pdf/openwifi_VTC2020_paper.pdf` + `doc/app_notes/` — architecture deep-dive, then CSI/IQ/radar recipes.
7. `docs/pdf/Zynq-7000_TRM_UG585.pdf` — PS/PL, DMA, interrupts reference while hacking FPGA/driver.

## 6. Image-build paths for this board

| Path | Doc | What it boots |
|------|-----|----------------|
| ADI Kuiper (the openwifi path) | `repos/open-sdr/openwifi/doc/img_build_instruction/kuiper.md` | Full `sdr0` stack on `zed_fmcs2` |
| OpenWrt | `repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/README.md` | openwifi on OpenWrt |
| Buildroot | `repos/open-sdr/openwifi/doc/img_build_instruction/buildroot/README.md` | openwifi on Buildroot (U-Boot SPL `BOOT.BIN`, not an FSBL composite) |
| Open-source ZedBoard SD image | `docs/scripts/build-zedboard-sd-image.sh` | Buildroot `zynq_zed_defconfig`: U-Boot SPL `boot.bin`, `uImage`, `system.dtb`, ext4 root. Serial console on `ttyPS0`. No AD9361 driver |
| PetaLinux 2022.2 quick sample | `docs/petalinux-zynq7020-quickstart.md` | Workstation recipe only. Shared lab hosts use the Buildroot script |
