# PetaLinux build workflow for ZedBoard + FMCOMMS2 — step by step

This guide explains how a Zynq-7000 Linux image is built, stage by stage, and
how to reproduce it with `scripts/penta-linux.sh`. It is written so a developer
who has never touched PetaLinux can follow along and end with a bootable SD
card — including the AD9361 (FMCOMMS2/3) driver.

The stages map onto the AMD documentation structure (the menu in the Xilinx
*Linux on AMD Platforms* page): **boot image (FSBL + U-Boot) → kernel → root
file system**, plus the vendor-specific part: **integrating the AD9361 IIO
driver**.

> **Correction on "ATF":** ARM Trusted Firmware (`bl31`) exists only on
> 64-bit Zynq UltraScale+ MPSoC and Versal. The ZedBoard's Zynq-7020 is a
> 32-bit ARM Cortex-A9 device — there is **no ATF stage**. Its boot chain is:
>
> ```
> BootROM (mask ROM) → FSBL → U-Boot → Linux kernel → root filesystem
> ```
>
> So "step 1" on this board means **FSBL + U-Boot**, not ATF + U-Boot.

---

## 0. What you need

| Item | Value | Why |
|------|-------|-----|
| Build host | x86_64 Ubuntu 20.04/22.04 — a real `<build-machine>`, or the Docker container in `docker/petalinux/` | PetaLinux only runs on x86_64 Ubuntu; on Arch-family hosts use the container |
| Tool versions | **PetaLinux 2022.2 + Vivado 2022.2** | Must match the XSA's `generatedVersion`; mixing versions is the #1 cause of failures |
| Hardware handoff | `repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa` | Bitstream + PS configuration exported from Vivado |
| Config file | `build-machine.env` with `PETALINUX_SETTINGS`, `VIVADO_SETTINGS`, `PETALINUX_WORK` | See `build-machine.env.example` |
| Time/disk | ~1–2 h and ~30 GB for a first build | Yocto downloads and compiles everything |

The XSA (`system_top.xsa`) is a zip containing `system_top.bit` (FPGA
bitstream), `ps7_init.tcl`/`ps7_init.c` (PS DDR/clock/MIO init), and
`system.hwh` (hardware description). Everything in the boot flow derives
from it.

Set up once:

```bash
cp build-machine.env.example build-machine.env   # fill in the paths
scripts/sync-repos.py repos/open-sdr/openwifi-hw-img
```

---

## Step 1: Boot firmware — FSBL + U-Boot

### What happens at power-on

1. **BootROM** (immutable, inside the Zynq chip) reads the first bytes of the
   SD card's boot partition, finds `BOOT.BIN`, and loads the **FSBL** into
   on-chip memory.
2. **FSBL** (First Stage Boot Loader, `zynq_fsbl.elf`):
   - runs `ps7_init` — the DDR controller, clock, and pin (MIO) setup that
     Vivado baked into the XSA;
   - optionally programs the FPGA fabric with the bitstream;
   - copies **U-Boot** into DDR and jumps to it.
3. **U-Boot** (`u-boot.elf`): initializes Ethernet/USB/SD, reads `uEnv.txt`
   and `boot.scr`, loads the kernel + device tree into RAM, and boots Linux.

`BOOT.BIN` is simply a container packing these in order:

```
BOOT.BIN = [ FSBL (marked "bootloader") | system_top.bit | u-boot.elf ]
```

### Reproduce with the script

```bash
# on the build host (or add --remote to run on <build-machine>)
scripts/penta-linux.sh create      # one-time: petalinux-create -t project -n zed7020-quick --template zynq
scripts/penta-linux.sh config      # one-time: import the XSA (petalinux-config --get-hw-description)
scripts/penta-linux.sh fsbl        # petalinux-build -c bootloader  -> images/linux/zynq_fsbl.elf
scripts/penta-linux.sh uboot       # petalinux-build -c u-boot      -> images/linux/u-boot.elf
```

The first `config` run is interactive — it asks you to set the root password
and confirm menuconfig. Every later run can use `--silentconfig` (the script
handles this automatically once `project-spec/configs/config` exists).

### What PetaLinux does underneath

`petalinux-build -c bootloader` is a thin wrapper around `bitbake virtual/fsbl`.
It generates FSBL source from the XSA (the same job `xsct` does manually in
`scripts/adi-kuiper-linux.sh`) and compiles it. `-c u-boot` fetches
`u-boot-xlnx` (Xilinx's U-Boot fork, pinned to the 2022.2 release) and builds
it with the Zynq configuration.

### Package the boot image

```bash
scripts/penta-linux.sh package
# = petalinux-package --boot --fsbl zynq_fsbl.elf --fpga system_top.bit \
#      --u-boot u-boot.elf --force
```

This runs **bootgen** and produces `images/linux/BOOT.BIN`. You can inspect
what is inside with:

```bash
bootgen -arch zynq -read BOOT.BIN    # on the build host
```

### Manual alternative (no PetaLinux)

This is exactly what the openwifi flow in `scripts/adi-kuiper-linux.sh
bootbin` does — useful to understand because it is the same bootgen step:

1. `xsct` + the XSA → compile FSBL (`openwifi/kernel_boot/build_boot_bin.sh`).
2. Take a prebuilt/self-built `u-boot.elf`.
3. Write a `.bif` file and run `bootgen -image boot.bif -arch zynq -o BOOT.BIN`.

---

## Step 2: Linux kernel

### What the kernel step produces

PetaLinux builds **linux-xlnx**, Xilinx's kernel fork pinned to the 2022.2
release, using the machine configuration derived from the XSA. Outputs in
`images/linux/`:

- `zImage` / `uImage` — the kernel
- `system.dtb` — compiled device tree
- `image.ub` — a FIT image packing kernel+dtb(+initramfs) for U-Boot
- kernel modules inside the rootfs

```bash
scripts/penta-linux.sh kernel       # petalinux-build -c kernel
scripts/penta-linux.sh devicetree   # petalinux-build -c device-tree
```

### Configuring the kernel

```bash
cd <petalinux-work>/zed7020-quick
petalinux-config -c kernel          # full kernel menuconfig
```

### Important limitation

**linux-xlnx does not contain the AD9361 driver.** The IIO driver for the
AD9361 (`drivers/iio/adc/ad9361.c`) plus the HDL core drivers
(`cf-ad9361-dds-core`, DMA capture interfaces) are maintained in **Analog
Devices' own kernel fork** (`github.com/analogdevicesinc/linux`), which is
Xilinx's kernel plus a large ADI patch stack. A kernel built by the plain
PetaLinux flow boots fine but the FMCOMMS2 card is invisible — no
`iio:device` entries, no RF. That is what step 3 fixes.

---

## Step 3: Integrating the AD9361 driver

There are three ways, in decreasing order of "officialness". Pick **one**.

### Method A — ADI `meta-adi` Yocto layers (official ADI/PetaLinux path)

ADI maintains a Yocto layer that swaps in their kernel, device trees, and
libiio user space. The layer branch **must match the PetaLinux version**:

| PetaLinux | meta-adi branch |
|-----------|-----------------|
| 2021.1    | 2021_R1         |
| 2021.2    | 2021_R2         |
| 2022.2    | **2022_R2**     |
| 2023.2    | 2023_R2         |
| 2024.1–2025.1 | `main` (no release branches after 2023_R2; `main` gained 2024.1/2024.2/2025.1 support through Aug 2025) |

Do **not** use PetaLinux 2026.x for this board: AMD requires the XSA to be
exported from the same Vivado version (ours is 2022.2), meta-adi has no
support for it, and PetaLinux itself is discontinued after 2026.2 in favor of
AMD EDF. See `projects/openwifi-zed/petalinux/README.md` for the full
analysis.

Steps:

```bash
# 1. clone the layer into the project (script does this for you)
scripts/penta-linux.sh config-adi
```

`config-adi` automates the file-based parts:

- clones `github.com/analogdevicesinc/meta-adi` (branch `2022_R2`) into the
  project,
- writes `KERNEL_DTB="zynq-zed-adv7511-ad9361-fmcomms2-3"` into
  `project-spec/meta-user/conf/petalinuxbsp.conf` — this selects the ADI
  device tree for **ZedBoard + FMCOMMS2/3** (there is a table of HDL project ↔
  device tree names in `meta-adi/meta-adi-xilinx/README.md`).

Then finish the one interactive part (menuconfig has no scriptable interface
for user layers):

```bash
cd <petalinux-work>/zed7020-quick
petalinux-config
#   Yocto Settings → User Layers:
#     user layer 0 = <project>/meta-adi/meta-adi-core
#     user layer 1 = <project>/meta-adi/meta-adi-xilinx
#   (also: Image Packaging Configuration → Root filesystem type → EXT4
#    if you want a persistent ext4 rootfs instead of the initramfs)
petalinux-build
```

What you get: the ADI kernel (with `CONFIG_AD9361` and friends), the ADI
device tree `zynq-zed-adv7511-ad9361-fmcomms2-3`, and `libiio`/`iio_info` in
the rootfs.

### Method B — external kernel source (`ext-local-src`)

Use PetaLinux's own machinery but point it at a local checkout of the ADI
kernel. Good when you want a specific ADI commit (e.g. the pinned
`40201abd…` in this repo's `repos.manifest.json`).

```bash
cd <petalinux-work>/zed7020-quick
mkdir -p components/ext_sources
git clone https://github.com/analogdevicesinc/linux.git components/ext_sources/adi-linux
cd components/ext_sources/adi-linux && git checkout 40201abd70d8f7848547a09fc7e366fba064483c && cd -

petalinux-config
#   Linux Components Selection → linux-kernel → ext-local-src
#   External linux-kernel local source settings → path:
#     ${PROOT}/components/ext_sources/adi-linux
petalinux-config -c kernel
#   the ADI tree ships zynq_xcomm_adv7511_defconfig;
#   make sure CONFIG_AD9361=y and the cf-ad9361-dds/cf-ad9361-lpc options are on
```

You must also supply the AD9361 device tree — either copy
`zynq-zed-adv7511-ad9361-fmcomms2-3.dts` support into
`project-spec/meta-user/recipes-bsp/device-tree/files/` and include it from
`system-user.dtsi`, or reuse the ready-made openwifi one
(`repos/open-sdr/openwifi/kernel_boot/boards/zed_fmcs2/devicetree.dts`, which
already merges the ADI FMCOMMS2 nodes with the openwifi ones).

### Method C — hybrid: PetaLinux for boot+rootfs, external ADI kernel (what this repo does)

The openwifi driver requires specific kernel patches *on top of* the ADI
kernel (see `repos/open-sdr/openwifi/kernel_boot/*.patch`), so even Method A/B
would need more surgery. This repo therefore builds the kernel completely
outside PetaLinux with:

```bash
scripts/adi-kuiper-linux.sh all --skip-bootbin   # ADI kernel + openwifi patches + modules
```

and uses the vendor rootfs (Kuiper) or, optionally, only the PetaLinux
rootfs/boot infrastructure. If your goal is openwifi/`sdr0`, this is the
canonical path — see `scripts/README.md`. Methods A/B are for when you want a
clean **ADI IIO** system (pyadi-iio, `iio_readdev`) without openwifi.

### Verifying the AD9361 on the target

After booting any ADI-kernel image with the FMCOMMS2 card attached:

```bash
# on the board, over serial or ssh
ls /sys/bus/iio/devices/
#   expect iio:device0 = ad9361-phy, plus cf-ad9361-lpc / cf-ad9361-dds entries

iio_info | grep -A3 ad9361          # if libiio tools are in the rootfs

cat /sys/bus/iio/devices/iio:device0/name   # -> ad9361-phy
```

Then the usual ADI user space works: `pyadi-iio` (`adi.ad9361`), `iio_readdev`,
IIO oscilloscope, Gqrx/SDR++ via SoapySDR. See
`docs/datapath-and-iq-streaming.md`.

---

## Step 4: Root filesystem and packaging

```bash
scripts/penta-linux.sh rootfs     # petalinux-build -c rootfs
scripts/penta-linux.sh build      # or everything in one pass
scripts/penta-linux.sh package    # BOOT.BIN
scripts/penta-linux.sh stage      # copy BOOT.BIN, image.ub, boot.scr, ... -> output/petalinux/
```

Two rootfs modes matter:

- **initramfs (default)** — rootfs is inside `image.ub`, boots to
  `root=/dev/ram0`. Great for hardware bring-up (this is what
  `sdcard-setup.sh flash ramdisk` installs). Changes do not persist.
- **EXT4** — `petalinux-config` → *Image Packaging Configuration → Root
  filesystem type → EXT4*. PetaLinux emits `rootfs.tar.gz`; unpack it onto
  the ext4 partition of the SD card and boot with
  `root=/dev/mmcblk0p2 rootfstype=ext4`.

## End-to-end reproduction

On a machine with PetaLinux+Vivado 2022.2 (or everywhere with `--remote`):

```bash
# one-time setup
cp build-machine.env.example build-machine.env   # fill in PETALINUX_SETTINGS etc.
scripts/penta-linux.sh create
scripts/penta-linux.sh config                    # interactive once: root password

# step-by-step build (mirrors this document)
scripts/penta-linux.sh fsbl
scripts/penta-linux.sh uboot
scripts/penta-linux.sh kernel
scripts/penta-linux.sh devicetree
scripts/penta-linux.sh rootfs
scripts/penta-linux.sh package
scripts/penta-linux.sh stage

# or everything at once
scripts/penta-linux.sh all

# optional: AD9361 integration before the build
scripts/penta-linux.sh config-adi

# flash to SD
scripts/sdcard-setup.sh flash ramdisk --dev /dev/sdX
```

Everything runs equally with `--remote` (executes on `<build-machine>` and
pulls `output/petalinux/` back):

```bash
scripts/penta-linux.sh --remote all
```

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| `petalinux-config` fails sanity check | PetaLinux/Vivado version mismatch with the XSA `generatedVersion` (must be 2022.2/2022.2) |
| First config fails over ssh/non-tty | The first `petalinux-config` is interactive (root password) — run it once in a real terminal |
| BOOT.BIN boots nothing | FSBL must be marked `bootloader` in the bif; re-run `package` |
| Kernel boots, no `iio:device` | You built linux-xlnx — the AD9361 driver is only in the ADI kernel; do step 3 |
| meta-adi build errors | Layer branch ≠ PetaLinux version; match the table in step 3A |
| `mmcblk0 ... (ro)` / rootfs panic on ZedBoard | SD write-protect quirk — the `disable-wp` DTB patch applied by `sdcard-setup.sh` (see `docs/sdcard-flash.md`) |

## References

- [UG1144 PetaLinux Tools Reference Guide 2022.2](https://docs.amd.com/r/2022.2-English/ug1144-petalinux-tools-reference-guide) — component builds, packaging
- [meta-adi-xilinx README](https://github.com/analogdevicesinc/meta-adi/blob/main/meta-adi-xilinx/README.md) — supported HDL/project ↔ device tree table
- [ADI "Build with Petalinux"](https://developer.analog.com/docs/system-level/linux/kernel/petalinux/) — version compatibility table
- `docs/petalinux-zynq7020-quickstart.md` — the underlying manual commands with explanations
- `docs/sdcard-flash.md` — getting the result onto the SD card
