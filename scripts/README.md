# Scripts

Canonical commands for the ZedBoard + FMCOMMS2/3 workspace. There are exactly
two image-build scripts — one per image family — and each runs locally or on
`<build-machine>` with `--remote`:

| Script | Image | Output |
|--------|-------|--------|
| `adi-kuiper-linux.sh` | ADI Linux/Kuiper kernel + openwifi modules, self-built from source | `output/openwifi-boot/` |
| `penta-linux.sh` | PetaLinux 2022.2 console image (Xilinx flow, step by step) | `output/petalinux/` |

## 1. ADI Kuiper Linux / openwifi — `adi-kuiper-linux.sh`

The canonical self-build path. It uses no prebuilt kernel image: it fetches
the pinned `analogdevicesinc/linux` commit, applies the openwifi patches and
configuration, builds the kernel + modules, builds the openwifi driver
modules, and compiles the `zed_fmcs2` device tree.

```bash
# kernel, kernel modules, openwifi modules, and devicetree on this PC
scripts/adi-kuiper-linux.sh all --skip-bootbin

# BOOT.BIN needs Xilinx xsct/bootgen — run that step on <build-machine>
scripts/adi-kuiper-linux.sh --remote bootbin

# or run everything where xsct/bootgen already exist
scripts/adi-kuiper-linux.sh all
```

Outputs in `output/openwifi-boot/`: `BOOT.BIN`, `uImage`, `zImage`,
`devicetree.dtb`, `system_top.bit.bin`, `modules/kernel/`,
`modules/openwifi/`, `kernel.config`, `System.map`, `build-manifest.txt`.

Maintenance:

```bash
scripts/adi-kuiper-linux.sh fetch       # fetch only the pinned ADI source
scripts/adi-kuiper-linux.sh clean-adi   # reset .cache/adi-linux to the pin
scripts/fetch-arm-gnu-toolchain.sh      # local cross compiler, verified via pinned SHA-256
scripts/sync-repos.py                   # clone/update pinned repos
```

## 2. PetaLinux — `penta-linux.sh`

Step-by-step PetaLinux 2022.2 flow mirroring `docs/petalinux-build-workflow.md`:

```bash
scripts/penta-linux.sh create       # project from zynq template (once)
scripts/penta-linux.sh config       # import zed_fmcs2 XSA (interactive once)
scripts/penta-linux.sh config-adi   # optional: AD9361 integration (meta-adi)
scripts/penta-linux.sh fsbl         # step 1a: FSBL
scripts/penta-linux.sh uboot        # step 1b: U-Boot
scripts/penta-linux.sh kernel       # step 2: kernel
scripts/penta-linux.sh rootfs       # step 3: root filesystem
scripts/penta-linux.sh package      # BOOT.BIN
scripts/penta-linux.sh stage        # copy images -> output/petalinux/
scripts/penta-linux.sh all          # everything in one pass
```

Every step also accepts `--remote` to run on `<build-machine>` and pull the
output back — PetaLinux is normally not installed on this PC.

## SD card — `sdcard-setup.sh`

```bash
# write a base Kuiper/openwifi image (destructive; first use only)
scripts/sdcard-setup.sh write-image --dev /dev/sdX --image .cache/openwifi-1.5.0-shahecheng.img.xz

# install the locally built openwifi boot files, kernel, and modules
scripts/sdcard-setup.sh flash openwifi --dev /dev/sdX
scripts/sdcard-setup.sh network --dev /dev/sdX
scripts/sdcard-setup.sh umount --dev /dev/sdX
```

Safety guards refuse disks holding `/` or any mounted partition/swap, disks
under LVM/LUKS/dm/md backing mounted filesystems, and non-removable disks
(override only with `--allow-non-removable`). Passing `--yes` on the CLI is
the only way to skip confirmation (`SDCARD_YES` in environment/env files is
ignored). Use `--dry-run` to validate device checks without writing.
See `docs/sdcard-flash.md` for details.

## Source packaging — `package-source.sh`

```bash
scripts/package-source.sh                         # build output/zynq7000-sdr-source-YYYYMMDD.tar.gz + .sha256
scripts/package-source.sh --out /tmp/src.tar.gz   # custom output path
```

Bundles tracked and non-ignored source files into a portable `zynq7000-sdr/`
archive while enforcing `SECURITY.md` exclusions (omits `.git/`, `thirdparty/`,
`output/`, bitstreams/XSA/HDF, `.env` files, and `projects/ofdm-link/results/`
except the two pure-float openofdm reference CSVs needed by Octave tests), then
extracts and audits the archive in a temporary directory.

## Retired scripts

Experimental and superseded scripts (OLED/FMCOMMS2 helpers, the pre-merge
`build-openwifi-boot*.sh` pair, `build-kuiper.sh`, `build-petalinux.sh`, and
the pre-split SD-card helpers) were moved to `.backup/` instead of being
deleted.
