# PlutoSky 7020 PetaLinux 2022.2 + Yocto (`meta-adi`) Full-Stack BSP

Self-built Linux BSP and userspace RF control stack for **PlutoSky 7020 (`xc7z020clg400-2` + AD9361 2R2T)**, giving complete source-level ownership from **BootROM / FSBL / U-Boot** through **custom FPGA PL profiles**, **ADI 5.15 Linux Kernel & Device Tree**, **UIO / MMIO PL CSRs**, and **AD9361 RF Frontend control**.

---

## 1. End-to-End Control Architecture (`FW -> PL -> Kernel -> RF Frontend`)

| Layer | Component | Source / Recipe | Role |
|---|---|---|---|
| **Boot Firmware** | `zynq_fsbl.elf` + `u-boot.elf` | PetaLinux 2022.2 (`u-boot-xlnx`, `u-boot/plutosky-uboot.cfg`) | Initializes 1 GiB DDR3, `UART1 (MIO 8..9)`, `GEM0 RGMII (MIO 16..27)`, `SD0`, `USB0 (MIO 46)`, loads bitstream into PL, boots `image.ub` or legacy `uImage + uramdisk.image.gz` |
| **FPGA Fabric (PL)** | `fpga_plutosky_*.bit.bin` | `projects/fpga-platform/boards/plutosky_7020/` (`bypass`, `dfe_rf_v21`, `ofdm_phy`, `ofdm_trx_siso`, `ofdm_rx_mimo`) | AD9361 2R2T LVDS data path, DMAs (`0x7C400000`, `0x7C420000`), DFE (`DC/IQ/Polar CFR`), and hardware IEEE 802.11a TX/MIMO-RX user slot (`0x43C00000`) |
| **Linux Kernel & DT** | ADI `5.15.36-adi_master` + `zynq-plutosky-7020.dtb` | Analog Devices `meta-adi` (`2022_R2`) + `dts/zynq-plutosky-7020.dts` + `kernel/plutosky-7020.cfg` | Binds `ad9361` (`spi0.0`, `en_agc=gpio66`, `reset=gpio67`), `cf_axi_adc`, `cf_axi_dds`, `dma-axi-dmac`, `zynq-fpga` FPGA Manager, and `generic-uio` (`/dev/uio0` @ `0x43C00000`) |
| **Userspace / SDR Ctl** | `pluto-rf-ctl`, `plutosky-init`, `pluto_ofdm_{tx,rx}_daemon`, `libiio` (`0.25`) + `python3-iio` | `recipes-apps/plutosky-sdr-ctl/` + `meta-adi-core` | Safe 6-step hot-reload of `.bit.bin` via `fpga_manager`, AD9361 LO/FS/BW/gain/atten/DDS-mux CLI, `@0x43C00000` register access, standalone UDP/TCP OFDM daemons, persistent `/media/sd/plutosky.env` |

---

## 2. Building the BSP

Prerequisites: Docker container `zed-petalinux` with PetaLinux 2022.2 installed (`docker/petalinux/setup.sh all`) and timing-closed XSA/bitstream outputs in `output/fpga-platform/plutosky_7020-<profile>/`.

```bash
# Full build (create -> config + meta-adi 2022_R2 -> bitbake -> BOOT-*.BIN -> stage)
./projects/fpga-platform/scripts/build-plutosky-bsp.sh --profile ofdm_trx_siso all

# Re-package or rebuild individual stages after editing DTS / C / Python / kernel cfg:
./projects/fpga-platform/scripts/build-plutosky-bsp.sh devicetree
./projects/fpga-platform/scripts/build-plutosky-bsp.sh rootfs
./projects/fpga-platform/scripts/build-plutosky-bsp.sh all-bootbins
./projects/fpga-platform/scripts/build-plutosky-bsp.sh stage
```

Staged artifacts land in `output/fpga-platform/linux-bsp/plutosky_7020/` (gitignored):
- **Per-board boot images:** `BOOT-ofdm_trx_siso.BIN` (TX `.201`), `BOOT-ofdm_rx_mimo.BIN` (RX `.200`), `BOOT-ofdm_phy.BIN`, `BOOT-dfe_rf_v21.BIN`, `BOOT-bypass.BIN`, `BOOT.BIN`
- **FIT boot + U-Boot:** `image.ub`, `boot.scr`, `uEnv.txt`
- **Legacy vendor-U-Boot-compatible split files:** `uImage`, `devicetree.dtb` (`system.dtb`), `uramdisk.image.gz`
- **Persistent ext4 / inspection archives:** `rootfs.tar.gz`, `rootfs.cpio.gz`, `zynq_fsbl.elf`, `u-boot.elf`, `SHA256SUMS`

---

## 3. Controlling Firmware -> PL -> RF Frontend on Target

After booting Linux on the board (`root` / `analog`):

```bash
# Inspect FPGA state, @0x43C00000 user_slot_0 ID/version, DAC DDS mux, IIO devices, and AD9361 RF state
pluto-rf-ctl status --json

# Safe 6-step hot-swap of PL bitstream without reboot (stops iiod, unbinds spi0.0 -> adc/dds -> dmac, writes fpga0)
pluto-rf-ctl load-fpga ofdm_rx_mimo

# Tune RF frontend & switch AD9361 DAC source directly to PL OFDM TX hardware (DAC_DDS_SEL=2)
pluto-rf-ctl rf set --freq 2495000000 --fs 5000000 --bw 5000000 \
                    --gain-mode manual --rx-gain 55 --tx-atten 35 --tx-source pl

# Read / write @0x43C00000 PL CSRs directly via /dev/uio0
pluto-rf-ctl reg read 0x04        # 0x43C00004 VERSION
pluto-rf-ctl reg read 0x78        # 0x43C00078 OFDM_FCS_OK_CNT
```

---

## 4. Safe SD-Card Deployment (Keep Factory QSPI Untouched)

**Never overwrite QSPI flash (`mtd0..mtd3`).** Keep the board's QSPI at factory stock and boot PetaLinux strictly from a backed-up microSD FAT32 partition:

1. Copy the desired `BOOT-*.BIN` to the SD FAT partition as `BOOT.bin` (for example `BOOT-ofdm_trx_siso.BIN` -> `BOOT.bin` for TX `.201`, or `BOOT-ofdm_rx_mimo.BIN` -> `BOOT.bin` for RX `.200`).
2. Copy `image.ub`, `boot.scr`, `uEnv.txt` (or split `uImage`, `devicetree.dtb`, `uramdisk.image.gz`) onto the same FAT partition.
3. Optionally copy `plutosky.env.example` to `plutosky.env` on the SD FAT partition and edit `ETH0_IP` / `RF_*` so `plutosky-init` configures Ethernet and AD9361 on every boot.
4. Set the board `BOOT` switch to SD (`SW1=1, SW2=1` while powered off) and verify boot over Digilent UART (`:1.1` by-path, `115200 8N1`). Switch back to QSPI (`SW1=1, SW2=0`) or restore `projects/ofdm-link/results/plutosky-factory-backup/mmcblk0p1-*.gz` anytime to revert to factory firmware.
