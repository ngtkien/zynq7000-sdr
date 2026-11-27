# openwifi on PlutoSky R2

openwifi officially supports this board as the **`plutosky_r2`** target of its
buildroot flow — the same feature set as on the ZedBoard (mac80211 `sdr` driver,
AP/client/monitor, CSI/IQ side channel), packaged very differently.

Primary sources: `repos/open-sdr/openwifi/kernel_boot/boards/plutosky_r2/README.md`
(the authoritative board port notes), `repos/open-sdr/openwifi/doc/img_build_instruction/buildroot/README.md`,
and the vendor manual (offline copy: `docs/wiki/opensourcesdrlab/plutosky-r2-openwifi-user-manual/`).

## How it differs from the ZedBoard openwifi flow — read this first

| | ZedBoard (`zed_fmcs2`) | PlutoSky R2 (`plutosky_r2`) |
|---|---|---|
| openwifi build path used | Kuiper overlay or **OpenWrt** (SD image) | **buildroot** (the newest openwifi flow) |
| Target medium | SD card | **QSPI flash** — the board has no SD-boot path for openwifi |
| Flashing action | `dd` an image on the host | `dfu-util` writes one `.dfu` into `/dev/mtd3` (or `mtd_flash_write` on the board) |
| Recovery if broken | re-image the SD card | DFU/JTAG restore — see `firmware-and-boot.md` |
| RF reality | 70 MHz–6 GHz front end | balun-limited: **2.4 GHz only**; 5 GHz not expected to work |
| Host link after boot | Ethernet/LAN + optional Wi-Fi client | **USB OTG RNDIS+ACM gadget**, board at `192.168.2.1` — no DHCP server, host needs a static IP in that /24 |
| Serial console | USB-UART adapter | DEBUG USB-C (FT2232H) `/dev/ttyUSB*`, and also a console on the OTG ACM |
| Boot chain caveat | SPL/FSBL all from source | factory vendor boot chain must stay at flash offset 0 — openwifi's from-source replacement does **not** boot yet (BootROM rejects it) |

## Building

The prebuilt XSA already exists locally — no Vivado needed for a first image:

```bash
cd repos/open-sdr/openwifi
OPENWIFI_XSA=$PWD/../openwifi-hw-img/boards/plutosky_r2/sdk/system_top.xsa \
  ./buildroot-build.sh plutosky_r2 build
```

Output: `output/plutosky_r2/images/openwifi-plutosky_r2-qspi.dfu` — a FIT image
(bitstream + zImage + devicetree + `rootfs.cpio.gz`) capped at 30 MiB to fit
the `qspi-linux` partition. To rebuild the FPGA side from source instead, the
Vivado project is `openwifi-hw/boards/plutosky_r2` — build that first and point
`OPENWIFI_XSA` at its output.

Notes on the flow:
- One shared kernel/rootfs serves all buildroot boards; per-board SPL/U-Boot,
  dtb, bitstream and PS-init are assembled into the board boot artifacts.
- The R2 DDR/clock setup reaches U-Boot SPL via `ps7_init_gpl.c` extracted from
  the XSA (GPL-2.0, Xilinx-generated) and applied as a patch — see the board
  README for details.
- The SD-boot SPL path exists in the build but has **never been booted on
  hardware** — all testing is over QSPI. Treat QSPI as the only path.

## Flashing openwifi

**From a host, board in DFU mode:**

```bash
dfu-util -d 0456:b673,0456:b674 -D openwifi-plutosky_r2-qspi.dfu -a firmware.dfu
```

**From the board itself** (when it already runs Linux, using the tool shipped
in the openwifi rootfs):

```bash
mtd_flash_write openwifi-plutosky_r2-qspi.dfu /dev/mtd3   # erases, writes, verify-reads
```

**Alternative — vendor packaging:** the vendor releases `jtag_spi_openwifi.zip`
(JTAG flashing scripts + image) on the PlutoSky-R2 GitHub Releases page, with
the vendor openwifi manual. That path writes QSPI over the DEBUG cable with
Vivado Lab.

After flashing: boot switch stays in **QSPI** position, power-cycle, login
`root`/`openwifi`.

## After boot — host networking

The OTG port comes up as RNDIS + ACM gadget with the PlutoSDR USB IDs
(`0456:b673`), board address `192.168.2.1`. **Nothing on the board hands out
DHCP leases** — set the host adapter statically, e.g. `192.168.2.2/24`, and do
**not** set a gateway on that link (the board does not route). A serial console
also respawns on the same OTG port (ACM), in addition to the DEBUG UART.

## Known limitations (from the openwifi board README, unfiltered)

1. **2.4 GHz only** — TC1-1-13MX+ balun rolls off above ~3 GHz; no PA on the
   standard variant. 5 GHz is not expected to work at all.
2. **Boot chain is vendor binary** — the from-source FSBL+U-Boot builds fine
   (808 KiB, well-formed) but the BootROM silently rejects it. The scripts
   (`build_qspi_fsbl.tcl`, `build_qspi_boot.ps1`, `flash_plutosky_r2_qspi.tcl`)
   are kept in the repo for whoever wants to crack that — a real but
   self-contained reverse-engineering project. `flash_plutosky_r2_qspi.tcl`
   overwrites flash offset 0 and refuses unless
   `OPENWIFI_FLASH_ACK=I_UNDERSTAND` is set.
3. The plutosky support is young (added 2026) — expect rough edges; the
   ZedBoard remains the reference platform for openwifi feature work.

## Demo ideas that fit the hardware

- 2.4 GHz openwifi AP (`openwifi` SSID) with a phone client — same as the
  ZedBoard demo, but pocket-size and USB-powered.
- CSI/IQ capture with `side_ch_ctl` over the USB gadget link.
- Monitor/injection experiments (`inject_80211`) on channel 1–13.
- Because it's PlutoSDR-compatible when booted stock, the **same unit** can
  flip between "openwifi Wi-Fi research" (QSPI) and "generic SDR receiver"
  (Tezuka SD) — the dual-firmware nature is a feature for labs.
