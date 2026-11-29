# PetaLinux quick sample — ZedBoard (Zynq-7020)

Boot a small PetaLinux image on the ZedBoard from the prebuilt openwifi hardware
handoff in this tree. The sample gives a serial console (and Ethernet) with the
`zed_fmcs2` bitstream already packed into `BOOT.BIN`.

The radio stack stays on the ADI Kuiper image. This sample uses the Xilinx
PetaLinux kernel, so it does not bring up `sdr0`, the AD9361 IIO driver, or
the openwifi kernel module. For that path use
`repos/open-sdr/openwifi/doc/img_build_instruction/kuiper.md`.

The steps below are automated by `scripts/penta-linux.sh` (local or
`--remote`); the full stage-by-stage explanation — boot chain, kernel,
AD9361 integration — is in `docs/petalinux-build-workflow.md`. Read that
first; this document remains the manual reference for what the script does
underneath. For the radio image use the self-built openwifi flow in
`scripts/README.md`.

## What you are building against

| Item | Value | Where it comes from |
|------|--------|---------------------|
| Board | ZedBoard, board id `zed` | `xsa.json` inside the XSA |
| Part | `xc7z020clg484-1` (Zynq-7020) | same |
| Tool pair | Vivado **2022.2** + PetaLinux **2022.2** | XSA `generatedVersion` is `2022.2` (20 Jun 2025). openwifi's `boot_bin_gen.sh` also pins Vitis 2022.2 |
| Handoff | `repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa` | bitstream `system_top.bit` (~4 MB), `system.hwh`, `ps7_init*` |
| Console | UART1, 115200 8N1, `ttyPS0` | `kernel_boot/boards/zed_fmcs2/devicetree.dts`: `serial0 = serial@e0001000` |
| Ethernet | GEM0, RJ45, Marvell PHY at address 0, `rgmii-id` | same dts, `ethernet@e000b000` |
| DRAM | 512 MB at `0x00000000` | same dts, `memory` node |

PetaLinux 2022.2 is an x86_64 Ubuntu 20.04 or 22.04 tool. Source
`settings.sh` on that host. A rolling Arch-family machine (this workspace is
on CachyOS) is not a supported PetaLinux host.

## 1. Board setup

From `docs/pdf/zedboard/ZedBoard_HW_UG_v2_2.pdf`:

- Fit **JP6**. The SD socket stays off the bus until that jumper is installed.
- Leave the boot-mode jumpers at the factory SD setting in Table 18:
  `MIO[5:3] = 110` (SD), `MIO[2] = 0` (cascaded JTAG), `MIO[6] = 0` (PLL used).
- Power the board from the 12 V jack. Use the micro-USB UART connector
  (Cypress USB-UART) for the console. On the host it shows up as
  `/dev/ttyACM0` or `/dev/ttyUSB0`; check `dmesg` after plugging it in.
- Seat AD-FMCOMMS2/3 only with the board powered off. The ARM console comes
  up from the PS clocks either way. The openwifi PL design takes its data
  clocks from the AD9361, so leave the FMC card installed if you care about
  those clocks.

Host serial settings: 115200, 8 data bits, no parity, 1 stop bit, no flow control.

```bash
picocom -b 115200 /dev/ttyACM0
```

## 2. Host packages and tool environment

On the Ubuntu PetaLinux host:

```bash
sudo apt update
sudo apt install -y gawk wget git diffstat unzip texinfo gcc-multilib \
  build-essential chrpath socat cpio python3 python3-pip python3-pexpect \
  xz-utils debianutils iputils-ping python3-git python3-jinja2 \
  libegl1-mesa libsdl1.2-dev pylint3 xterm mesa-common-dev zstd libgnutls28-dev \
  libtinfo5
```

`libtinfo5` is the same extra package openwifi documents for Vivado 2022.2.
Point the installer at a path you can write, then:

```bash
source /opt/Xilinx/PetaLinux/2022.2/settings.sh
source /opt/Xilinx/Vivado/2022.2/settings64.sh
```

`bootgen` comes from the Vivado/Vitis 2022.2 install. Keep that `settings64.sh`
sourced in the same shell as `petalinux-package`.

## 3. Create the project from the XSA

Run this from the collection root (or pass an absolute path to the XSA).

```bash
export XSA="$PWD/repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa"
test -f "$XSA"

petalinux-create -t project -n zed7020-quick --template zynq
cd zed7020-quick
petalinux-config --get-hw-description="$(dirname "$XSA")" --silentconfig
```

`--get-hw-description` takes the directory that contains `system_top.xsa`.
The first config imports the PS settings (UART1, GEM0, 512 MB DDR, SD) from
that handoff.

Set a root password and keep the default initramfs packaging so the whole
userspace fits in `image.ub` (one FAT partition, no separate rootfs copy):

```bash
petalinux-config
```

- When asked, set a root password. That is the login on the serial console.
- **Image Packaging Configuration → Root filesystem type**: `INITRAMFS`
  (the 2022.2 default).
- Save and exit.

`--silentconfig` skips the menu. If you used it above, run `petalinux-config`
once without `--silentconfig` so the password dialog is not skipped. A build
with no root password fails the rootfs sanity check.

## 4. Build and pack the SD boot files

```bash
petalinux-build
```

A clean Zynq-7020 build is on the order of one to two hours the first time.
Later builds reuse `sstate`.

Confirm the pieces PetaLinux dropped in `images/linux/`:

```bash
ls -l images/linux/zynq_fsbl.elf images/linux/u-boot.elf \
      images/linux/image.ub images/linux/boot.scr \
      images/linux/*.bit
```

The bitstream keeps the XSA name, `system_top.bit`. Pack FSBL + bitstream +
U-Boot into `BOOT.BIN`:

```bash
petalinux-package --boot \
  --fsbl images/linux/zynq_fsbl.elf \
  --fpga images/linux/system_top.bit \
  --u-boot images/linux/u-boot.elf \
  --force
```

`images/linux/BOOT.BIN` is the file the ROM loads. `image.ub` is the FIT image
U-Boot reads from the SD card (kernel + the PetaLinux device tree generated
from this XSA + initramfs).

## 5. SD card

On a Linux host with the card in a USB reader (board powered off), use
`scripts/sdcard-setup.sh` and `docs/sdcard-flash.md` to copy
`output/petalinux` or `output/openwifi-boot` onto the BOOT partition.

One partition is enough for this initramfs-only sample.

1. Partition a card (8 GB is plenty) with a single FAT32 partition, type `c`
   or `0c`, boot flag set. Label it `BOOT`.
2. Mount it and copy three files to the root of that partition:

```bash
sudo mount /dev/sdX1 /mnt
sudo cp images/linux/BOOT.BIN images/linux/image.ub images/linux/boot.scr /mnt/
sync
sudo umount /mnt
```

Replace `/dev/sdX1` with the card's real partition (`lsblk` before you copy).

`boot.scr` is the U-Boot script PetaLinux generates. It loads `image.ub` from
the first FAT partition. Do not substitute the openwifi `BOOT.BIN` from
`kernel_boot/boards/zed_fmcs2/`: that file is an FSBL + ADI U-Boot built for
the Kuiper layout (`uImage` + `devicetree.dtb` + an ext4 root), and the two
boot schemes use the same filename for different contents.

## 6. Boot check

1. Insert the card, connect the USB-UART, open the terminal, then power on.
2. The blue **DONE** LED (LD12 in the HW UG) lights after the PL is configured.
3. U-Boot runs, finds `image.ub`, and the kernel prints on UART1.
4. Log in as `root` with the password from step 3.

Useful checks on the board:

```bash
cat /proc/cpuinfo | head -20          # two Cortex-A9, Zynq
cat /proc/device-tree/model
ip link                               # eth0 is GEM0
cat /sys/class/fpga_manager/fpga0/state
```

`fpga0` in `operating` means the FSBL loaded `system_top.bit`. That bitstream
is the openwifi `zed_fmcs2` design. The stock PetaLinux kernel has no driver
bound to the openwifi AXI blocks or to the AD9361, so this is the end of the
quick sample.

## 7. Where to go next

| Goal | Use |
|------|-----|
| `sdr0`, hostapd, CSI, IQ capture | ADI Kuiper image: `repos/open-sdr/openwifi/doc/img_build_instruction/kuiper.md`, board name `zed_fmcs2` |
| Rebuild the bitstream | `repos/open-sdr/openwifi-hw/README.md`, `BOARD_NAME=zed_fmcs2`, Vivado 2022.2. No Vivado license is required for this part. Replace `system_top.xsa` and rerun from step 3 |
| Same silicon, ADI kernel, no PetaLinux | `docs/wiki/analog/zynq/` (Zynq kernel/devicetree build) and the Kuiper page under `docs/wiki/analog/kuiper-linux/` |
| OpenWrt or Buildroot images | `repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/` and `.../buildroot/README.md` |

To point a later PetaLinux build at a new XSA after you resynthesize:

```bash
petalinux-config --get-hw-description=/path/to/new/sdk --silentconfig
petalinux-build
petalinux-package --boot \
  --fsbl images/linux/zynq_fsbl.elf \
  --fpga images/linux/system_top.bit \
  --u-boot images/linux/u-boot.elf \
  --force
```

Copy the new `BOOT.BIN` and `image.ub` (and `boot.scr` if it changed) onto the
FAT partition and power-cycle.
