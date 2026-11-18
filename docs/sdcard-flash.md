# SD card flash and setup (host PC)

Use these scripts with the **ZedBoard powered off** and the card in a **USB reader** on your PC.

## Prerequisites

- `output/kuiper/` or `output/petalinux/` boot files (from `<build-machine>` or `scripts/build-board-images.sh`)
- Host tools: `lsblk`, `udisksctl`, `dtc` (device-tree compiler)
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

## Full erase and re-image (wrong rootfs arch / broken triple layout)

1. Power off the board; insert the card in the PC.
2. Erase partition tables:

```bash
scripts/sdcard-setup.sh erase --dev /dev/sdb
```

3. Write a **32-bit Zynq** openwifi or ADI Kuiper `.img` (not ZynqMP/aarch64):

```bash
# Example: openwifi 1.5 prebuilt (see repos/open-sdr/openwifi/README.md)
curl -L -o .cache/openwifi-1.5.0-shahecheng.img.xz \
  'https://users.ugent.be/~xjiao/openwifi-1.5.0-shahecheng.img.xz'
scripts/sdcard-dd-image.sh --dev /dev/sdb --image .cache/openwifi-1.5.0-shahecheng.img.xz
```

`.cache/` is gitignored. Use `fdisk -l` on the `.img` if you need an exact `dd` sector count instead of `dd-image`.

4. Put `zed_fmcs2` boot files on the FAT boot partition:

```bash
scripts/sdcard-setup.sh kuiper-full --dev /dev/sdb
scripts/sdcard-setup.sh umount --dev /dev/sdb
```

ADI Kuiper full zip (2023-12-13) from the [ADI Kuiper wiki](https://wiki.analog.com/resources/tools-software/linux-software/kuiper-linux) is another valid base image; same `dd` + `kuiper-full` flow.

## Quick commands

```bash
# See card, RO flag, uEnv, eth0
scripts/sdcard-setup.sh status

# Mount BOOT + rootfs (udisks)
scripts/sdcard-setup.sh mount --dev /dev/sdb

# Openwifi/Kuiper BOOT + ext4 root + disable-wp DTB + static IP
scripts/sdcard-setup.sh kuiper-full --dev /dev/sdb

# BusyBox ramdisk only (AD9361 serial test, no SSH)
scripts/sdcard-setup.sh flash ramdisk --dev /dev/sdb

# Unmount before moving card to the board
scripts/sdcard-setup.sh umount --dev /dev/sdb
```

Set your PC Ethernet to the same subnet as `SDCARD_IP` (e.g. `192.168.5.1/24`), then after boot:

```bash
ssh root@192.168.5.168   # stock ADI/Linaro often uses password "analog"
```

## What each image does

| Flash mode | Boots from | Root filesystem | SSH / iiod | AD9361 / openwifi |
|------------|--------------|-----------------|------------|-------------------|
| `flash ramdisk` | `image.ub` FIT | RAM (`/dev/ram0`) | No | AD9361 IIO via sysfs |
| `flash kuiper` / `kuiper-full` | `uImage` + `devicetree.dtb` | ext4 `mmcblk0p2` | Yes on stock rootfs | openwifi `zed_fmcs2` bitstream in `BOOT.BIN` |

`kuiper-full` also patches **`disable-wp`** on the SDIO node in `devicetree.dtb` (ZedBoard sometimes reports the card as read-only even when the tab is unlocked).

Full openwifi stack (`sdr0`, modules under `/root/openwifi`) still needs `scripts/build-kuiper.sh` on `<build-machine>` with Vitis 2022.2.

## If rootfs still will not mount on the board

1. Check serial for `mmcblk0 ... (ro)` — if it persists, re-seat the card, try another microSD, confirm **JP6** is fitted.
2. Re-flash on PC and confirm `status` shows **host `ro=0`**.
3. Fall back to `flash ramdisk` for hardware bring-up while fixing the slot.

## Related

- `scripts/build-kuiper.sh` — full Kuiper + openwifi populate on `<build-machine>`
- `docs/petalinux-zynq7020-quickstart.md` — PetaLinux ramdisk theory
- `repos/open-sdr/openwifi/doc/img_build_instruction/kuiper.md` — official ADI Kuiper `.img` + `update_sdcard.sh`