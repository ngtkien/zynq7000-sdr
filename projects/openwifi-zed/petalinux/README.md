# PetaLinux version — openwifi on ZedBoard (`zed_fmcs2`), fully source-built

This version builds the **entire boot chain and rootfs from source** with
PetaLinux 2022.2: FSBL, U-Boot, ADI kernel (with the AD9361 IIO driver),
device tree, rootfs, and `BOOT.BIN` packaging. It is the educational,
maximum-control path — the one where *everything*, including the FSBL, is
reproducible, unlike the Kuiper flow (which currently reuses an extracted
FSBL) and the OpenWrt flow (which uses a prebuilt bitstream).

The boot-chain theory, step-by-step AMD flow, and AD9361/meta-adi details are
in **`docs/petalinux-build-workflow.md`** — read that first. This document is
the *project* view: how to drive it, and the part no other doc covers —
**getting openwifi itself running on the PetaLinux system**.

## Why PetaLinux 2022.2 — and not newer (verified against AMD/ADI sources)

| Version | Verdict for this project |
|---|---|
| **2026.1** | **impossible with our XSA.** UG1144 (2026.1) states: *"PetaLinux 2026.1 works only with hardware designs exported from Vivado Design Suite 2026.1."* Our `system_top.xsa` is Vivado **2022.2**. Using 2026.1 would first require rebuilding the openwifi-hw FPGA design in Vivado 2026.1 — upgrading four years of IP cores and TCL, a major project openwifi itself does not support. Additionally: XSCT is deprecated in 2026.1, meta-adi has no 2026.1 support at all, and **PetaLinux itself is discontinued — 2026.2 is the final release ever** (AMD directs everyone to EDF, its Yocto-native replacement). |
| **2025.1** | the newest semi-supported upgrade: meta-adi `main` added explicit 2025.1 support (Aug 2025). But the XSA/PetaLinux version-match requirement still applies officially; importing a 2022.2 zynq-7000 XSA usually *works with warnings* because the platform is frozen, yet it is unsupported — if the import mis-generates clocks/pinctrl you debug it alone. |
| **2022.2 + meta-adi 2022_R2** ✅ | the version-matched, ADI-documented combination. Correct choice here. |

Key insight that makes newer PetaLinux pointless anyway: **the kernel does not
come from PetaLinux** — meta-adi substitutes the ADI kernel (`linux-adi`) in
every version. Newer PetaLinux only buys a newer Yocto rootfs baseline. And if
a modern kernel/userland is the goal, the OpenWrt version in this project
already ships kernel 6.12 / mac80211 6.18 — newer than any PetaLinux path.

Correction to earlier notes in this workspace: meta-adi *release branches*
stop at `2023_R2`, but the `main` branch continued adding support for
PetaLinux 2024.1, 2024.2, and 2025.1 — so "2022.2 or nothing" was too strict.
"2022.2 is right for this XSA, 2025.1 is a risky upgrade, 2026.1 is
impossible" is the accurate statement.

## Status

| Piece | State |
|---|---|
| Build machinery (`scripts/penta-linux.sh`, Docker env) | done, syntax-verified |
| Docker build host (`zed-petalinux` container, ssh `petalinux-docker`) | running |
| PetaLinux 2022.2 installer | **missing — manual AMD download, see below** |
| Base system build (FSBL/U-Boot/kernel/rootfs) | scripted, not yet run end-to-end |
| openwifi integration (modules/dtb/userspace) | documented below, **not yet hardware-validated** |

## Architecture

```
repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa
        │  (the openwifi FPGA design — includes openofdm/xpu/tx_intf/rx_intf cores)
        ▼
scripts/penta-linux.sh --remote …         docker container "zed-petalinux"
        │                                 Ubuntu 22.04 + PetaLinux 2022.2
        ▼                                 (host networking, ssh petalinux-docker)
PetaLinux project (on the container)
  ├── meta-adi (branch 2022_R2)           ADI kernel + AD9361 driver + libiio/iiod
  ├── images/linux/zynq_fsbl.elf          self-built FSBL ✔
  ├── images/linux/u-boot.elf
  ├── images/linux/zImage + system.dtb
  └── BOOT.BIN = FSBL + system_top.bit + u-boot    (packaged with --fpga)
        ▼
output/petalinux/                         staged artifacts pulled back to this repo
```

## Step 0 — the one manual prerequisite

AMD requires a free-account login, so the installer cannot be fetched
automatically:

1. Download **PetaLinux 2022.2** installer (`petalinux-v2022.2-final-installer.run`,
   ~2 GB) from amd.com → Downloads → older versions.
2. Drop it in `.cache/`.
3. Install and verify inside the container:

```bash
docker/petalinux/setup.sh install
docker/petalinux/setup.sh verify
```

`build-machine.env` is already wired: `BUILD_MACHINE_SSH=petalinux-docker`,
`PETALINUX_SETTINGS=/home/petalinux/petalinux-2022.2/settings.sh`.
Expect `.cache/petalinux-home/` to grow past **30 GB** during the build.

## Step 1 — build the base system

```bash
scripts/penta-linux.sh --remote create       # project from zynq template
scripts/penta-linux.sh --remote config       # import the zed_fmcs2 XSA
scripts/penta-linux.sh --remote config-adi   # clone meta-adi, set KERNEL_DTB
```

Then the **one interactive step** (cannot be scripted — PetaLinux exposes user
layers only through menuconfig). On the container:

```bash
ssh petalinux-docker
source /home/petalinux/petalinux-2022.2/settings.sh
cd <project>            # petalinux-work/zed7020-quick under the remote workspace
petalinux-config
#   Yocto Settings → User Layers:
#     user layer 0 = <project>/meta-adi/meta-adi-core
#     user layer 1 = <project>/meta-adi/meta-adi-xilinx
#   (while here, also set a root password if you want ssh later)
```

Then:

```bash
scripts/penta-linux.sh --remote all          # build + package + stage
# or stepwise: fsbl → uboot → kernel → devicetree → rootfs → package → stage
```

Artifacts land in `output/petalinux/`. Flash the boot+rootfs per
`docs/petalinux-build-workflow.md` (boot partition: `BOOT.BIN`, `image.ub`/
`zImage`, `system.dtb`, `boot.scr`; rootfs: extract `rootfs.tar.gz` to the
ext4 partition).

At this point you have a booting ADI system: `ad9361-phy` in
`/sys/bus/iio/devices/`, `iiod` available, full IIO control — the system
described in `docs/fpga-programming-and-ad9361-control.md`. **But openwifi is
not running yet** — read on.

## Step 2 — the openwifi integration problem

This is the part the base PetaLinux flow does *not* solve, because the
`zed_fmcs2` XSA is not the vanilla ADI reference design — it additionally
contains the openwifi PL cores (`openofdm_rx/tx`, `rx_intf`, `tx_intf`,
`xpu`, `side_ch`). Three mismatches must be fixed:

### 2a. Device tree — must be the openwifi one, not the ADI one

`config-adi` sets `KERNEL_DTB="zynq-zed-adv7511-ad9361-fmcomms2-3"` — the
stock ADI FMCOMMS2 devicetree. It describes the AD9361 interface cores but
**not** the openwifi blocks. Booting it works for IIO, but `sdr0` can never
appear.

The correct dtb is openwifi's own:
`repos/open-sdr/openwifi/kernel_boot/boards/zed_fmcs2/devicetree.dts` —
already compiled by the Kuiper flow into
`output/openwifi-boot/devicetree.dtb`.

**Pragmatic path:** copy that dtb onto the boot partition instead of the
PetaLinux-generated `system.dtb`. The ADI portion (ad9361-phy, cf-ad9361
cores, DMA) is identical in both trees — openwifi's dts is the ADI tree plus
its own nodes.

**Proper Yocto path:** provide the openwifi dts through the device-tree
recipe's `system-user.dtsi` include mechanism (meta-adi-xilinx documents
this), so `petalinux-build -c device-tree` emits the merged tree. More
correct, more Yocto surgery.

### 2b. openwifi kernel modules — must match the running kernel exactly

`meta-adi` 2022_R2 builds an ADI kernel (5.15-ish era for that branch —
check `uname -r` on the booted board). The openwifi modules in
`repos/open-sdr/openwifi/driver/` are out-of-tree and must be compiled
against *that exact kernel source + config*:

**Pragmatic path:**

```bash
# on the container: locate the kernel build tree after petalinux-build -c kernel
ssh petalinux-docker 'ls <project>/build/tmp/work-shared/*/kernel-build-artifacts'
# cross-compile openwifi modules against it using the arm toolchain:
#   repos/open-sdr/openwifi/driver/make_all.sh <xilinx-or-arm-toolchain> 32
# pointing KERNEL_SRC at that tree (make_all.sh takes the kernel dir —
# check the script header), then copy the .ko files into
# rootfs /lib/modules/<kernel-release>/extra/ and run depmod on the board.
```

**Proper Yocto path:** write a `kernel-module-openwifi` recipe in a custom
layer (`inherit module`, `SRC_URI` pointing at the openwifi git or a local
`file://` copy). This is the reproducible end state — a good milestone, but
budget real time for it (the driver Makefile expects openwifi's own build
variables; see `driver/make_all.sh`).

### 2c. Userspace — rootfs config + openwifi scripts

In `petalinux-config -c rootfs` enable at minimum:

```
hostapd, iw, libiio + iiod, python3 (optional), dhcp/dnsmasq or busybox udhcpd
```

Then install the openwifi userspace the same way the Kuiper flow does —
copy `repos/open-sdr/openwifi/user_space/` to `/root/openwifi/` on the
rootfs. Expect to adapt the scripts:

| Kuiper assumption | PetaLinux reality |
|---|---|
| `webfsd` (tiny web server) | not packaged — use busybox `httpd` or drop the web demo part |
| Debian `service`/`dhcpd` | use hostapd+udhcpd directly or write a small init script |
| `raspi-config`/`systemd` bits | PetaLinux uses sysvinit by default (systemd optional) |

`load_fpga_img.sh`/`wgd.sh` driver-load logic itself is distro-agnostic —
it only needs the fpga manager, the SPI/platform device names (same on
zed_fmcs2), and debugfs.

## Step 3 — boot verification checklist

```bash
cat /sys/class/fpga_manager/fpga0/state     # operating (bitstream in BOOT.BIN, loaded by FSBL)
ls /sys/bus/iio/devices/                    # ad9361-phy + cf-ad9361-lpc/dds
cd /root/openwifi && ./wgd.sh               # loads openwifi modules
ip link show sdr0                           # the openwifi mac80211 interface
sdrctl dev sdr0 get reg 8 0                 # register access sanity check
```

Then the AP demo per the course lab `docs/course/labs/openwifi/01-wifi4.md`,
with the adaptations from the table above.

## What this version gives you that the others don't

- **A proper self-built FSBL** from the exact XSA — the artifact the Kuiper
  flow currently borrows from ADI's prebuilt boot image.
- Full ADI IIO stack (iiod, libiio, python possible) *and* openwifi in one
  system — the best of both worlds, at the cost of the integration work above.
- The complete reproducible chain: XSA → FSBL → U-Boot → kernel → dtb →
  rootfs, all locally inspectable.

## Honest effort estimate

The base system (Step 1) is scripted and should be a matter of CPU hours once
the installer is in place. Step 2 is real engineering: the pragmatic paths
(dtb copy + external module build + manual userspace install) are a day of
careful work; the proper Yocto paths (custom layer, device-tree include,
module recipe) are the clean end state but roughly double that. The OpenWrt
version exists precisely because it has already solved all of this upstream.

## References

- `docs/petalinux-build-workflow.md` — boot-chain theory + meta-adi detail
- `docker/petalinux/README.md` — container setup, ssh, install/verify
- `scripts/penta-linux.sh` — the build driver (step list in its header)
- `repos/open-sdr/openwifi/kernel_boot/boards/zed_fmcs2/devicetree.dts` — the dtb to use
- `repos/open-sdr/openwifi/driver/make_all.sh` — module build entry point
- `docs/fpga-programming-and-ad9361-control.md` — what runs where at runtime
