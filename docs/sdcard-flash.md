# SD card flash and setup (host PC)

Use these scripts with the **ZedBoard powered off** and the card in a **USB reader** on your PC.

The normal card has a vendor Kuiper/openwifi root filesystem as the base, but
the ADI Linux kernel and openwifi modules are **rebuilt locally** by
`scripts/adi-kuiper-linux.sh`. The prebuilt image is only the rootfs/base
layout; it is not the kernel you boot after `flash openwifi`.

## Build the boot artifacts first

```bash
# Kernel, in-tree modules, openwifi modules, and zed_fmcs2 devicetree
scripts/adi-kuiper-linux.sh all --skip-bootbin

# Xilinx-dependent BOOT.BIN on <build-machine>; result is pulled back locally
scripts/adi-kuiper-linux.sh --remote bootbin
```

The output layout is:

```text
output/openwifi-boot/
  BOOT.BIN
  uImage
  zImage
  devicetree.dtb
  system_top.bit.bin
  modules/kernel/
  modules/openwifi/
```

If xsct/bootgen are installed locally, `scripts/adi-kuiper-linux.sh all`
can do the whole job in one command. See `scripts/README.md` for maintenance
commands such as `fetch` and `clean-adi`.

## Prerequisites

- A base 32-bit Zynq Kuiper/openwifi card image already written to the SD card
- `output/openwifi-boot/` boot files from the self-build flow above
- Host tools: `lsblk`, `udisksctl`, `dtc` (device-tree compiler), `tar`
- Card layout (auto-detected):
  - **classic** — `BOOT` (FAT) + `rootfs` (ext4), usually `root=/dev/mmcblk0p2`
  - **triple** (openwifi / many Kuiper images) — `esp` (FAT, boot files), `storage` (FAT), `root` (ext4), `root=/dev/mmcblk0p3`

Optional defaults in `build-machine.env` (copy from `build-machine.env.example`):

```bash
SDCARD_DEV=          # e.g. /dev/sdb (auto-detect if empty)
SDCARD_IP=192.168.5.168
SDCARD_GW=192.168.5.1
SDCARD_NETMASK=255.255.255.0
SDCARD_YES=0         # set to 1 to skip the YES prompt
```

## Full erase and re-image

1. Power off the board; insert the card in the PC.
2. Erase partition tables:

```bash
scripts/sdcard-setup.sh erase --dev /dev/sdb
```

3. Write a **32-bit Zynq** openwifi or ADI Kuiper `.img` (not ZynqMP/aarch64). This supplies the root filesystem and partition layout:

```bash
# Example: openwifi 1.5 base image (see repos/open-sdr/openwifi/README.md)
curl -L -o .cache/openwifi-1.5.0-shahecheng.img.xz \
  'https://users.ugent.be/~xjiao/openwifi-1.5.0-shahecheng.img.xz'
scripts/sdcard-setup.sh write-image --dev /dev/sdb --image .cache/openwifi-1.5.0-shahecheng.img.xz
```

`.cache/` is gitignored. Use `fdisk -l` on the `.img` if you need an exact `dd` sector count instead of `write-image`.

4. Replace the boot kernel/devicetree/BOOT.BIN and install the locally built rootfs payload:

```bash
scripts/sdcard-setup.sh flash openwifi --dev /dev/sdb
scripts/sdcard-setup.sh network --dev /dev/sdb
scripts/sdcard-setup.sh umount --dev /dev/sdb
```

`flash kuiper` / `kuiper-full` remain as aliases for the openwifi forms; `openwifi-full` is the flash-plus-network convenience command.

ADI Kuiper full zip images from the [ADI Kuiper wiki](https://wiki.analog.com/resources/tools-software/linux-software/kuiper-linux) are also valid base images; use the same `dd` + `flash openwifi` flow.

## Quick commands

```bash
# See card, RO flag, uEnv, eth0
scripts/sdcard-setup.sh status

# Mount BOOT + rootfs (udisks)
scripts/sdcard-setup.sh mount --dev /dev/sdb

# Self-built openwifi BOOT + ext4 rootfs payload + disable-wp DTB
scripts/sdcard-setup.sh flash openwifi --dev /dev/sdb

# Static IP on the rootfs
scripts/sdcard-setup.sh network --dev /dev/sdb

# BusyBox ramdisk only (AD9361 serial test, no SSH)
scripts/sdcard-setup.sh flash ramdisk --dev /dev/sdb

# Unmount before moving card to the board
scripts/sdcard-setup.sh umount --dev /dev/sdb
```

Set your PC Ethernet to the same subnet as `SDCARD_IP` (for example `192.168.5.1/24`), then after boot:

```bash
ssh root@192.168.5.168   # stock ADI/Linaro often uses password "analog"
```

## What each image does

| Flash mode | Boots from | Root filesystem | SSH / iiod | AD9361 / openwifi |
|------------|------------|-----------------|------------|-------------------|
| `flash ramdisk` | `image.ub` FIT | RAM (`/dev/ram0`) | No | AD9361 IIO via sysfs |
| `flash openwifi` / `flash kuiper` | self-built `uImage` + `devicetree.dtb` | ext4 `mmcblk0pN` | Yes on stock rootfs | locally built openwifi `zed_fmcs2` stack |

`flash openwifi` also patches **`disable-wp`** on the SDIO node in `devicetree.dtb` (ZedBoard sometimes reports the card as read-only even when the tab is unlocked), copies the same boot set under `BOOT/openwifi/zed_fmcs2/`, and installs:

- `/root/openwifi` — openwifi user-space scripts/tools
- `/root/openwifi32` — locally built openwifi modules
- `/root/kernel_modules32` — locally built in-tree kernel modules and metadata
- `/root/openwifi_BOOT/zed_fmcs2` — backup boot artifacts

On first boot, follow the normal openwifi setup flow from `repos/open-sdr/openwifi/user_space/` (usually `/root/openwifi/setup_once.sh`, then the board-specific openwifi start script).

## Updating `uImage` without re-flashing the whole card

Copying only `output/openwifi-boot/uImage` to the FAT boot partition fixes
`module_layout` / `insmod` for locally built `.ko` files, but the kernel,
`devicetree.dtb`, and modules must stay in sync. A mismatched or
write-protected card can panic with `Unable to mount root fs` and serial
`mmcblk0 ... (ro)` / error `-30`. Prefer a full
`scripts/sdcard-setup.sh flash openwifi` so `uEnv.txt`, DTB (`disable-wp`),
and the rootfs module payload stay consistent.

## If rootfs still will not mount on the board

1. Check serial for `mmcblk0 ... (ro)` — if it persists, re-seat the card, try another microSD, confirm **JP6** is fitted.
2. Re-flash on PC and confirm `status` shows **host `ro=0`**.
3. Fall back to `flash ramdisk` for hardware bring-up while fixing the slot.

## Related

- `scripts/README.md` — canonical script map and self-build flow
- `docs/petalinux-zynq7020-quickstart.md` — PetaLinux ramdisk theory
- `repos/open-sdr/openwifi/doc/img_build_instruction/kuiper.md` — official ADI Kuiper `.img` + `update_sdcard.sh`
