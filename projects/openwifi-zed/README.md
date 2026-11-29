# openwifi-zed — self-built openwifi images for ZedBoard + FMCOMMS2/3

## Charter

Build the **complete openwifi SD-card image from source** for the
ZedBoard (Zynq-7020) + AD-FMCOMMS2/3 (`zed_fmcs2`) — no prebuilt
`openwifi-*.img.xz` download. Two independent build versions live here:

| Version | Folder | Base system | Status |
|---------|--------|-------------|--------|
| **OpenWrt** | [`openwrt/`](openwrt/README.md) | OpenWrt v25.12.5 (kernel 6.12, mac80211 6.18) + openwifi feed | upstream-tested for `zed_fmcs2`; builds today with one command |
| **PetaLinux** | [`petalinux/`](petalinux/README.md) | PetaLinux 2022.2 + meta-adi (ADI kernel 6.x, AD9361 IIO) | scripted end-to-end; blocked only on the manual AMD installer download |

Both produce a bootable SD image where the FPGA bitstream, kernel, openwifi
kernel modules, and userspace are all compiled from source. They are
**alternatives**, not a sequence: flash one or the other.

> **Where the source lives:** the upstream openwifi repository stays at
> `repos/open-sdr/openwifi/` (managed by `scripts/sync-repos.py` —
> do **not** move it; every script and doc references that path). This
> project folder is the *workspace home* for the openwifi image builds:
> orchestration scripts, documentation, and build outputs.

## Why two versions

The default openwifi experience (the prebuilt image / Kuiper flow in
`scripts/adi-kuiper-linux.sh`) uses a **15 GB Debian rootfs** whose content is
produced by ADI's `adi-kuiper-gen`, not by anything in this workspace. These
two versions replace that opaque blob with a fully source-built system:

```
                     OpenWrt version                PetaLinux version
rootfs               OpenWrt (musl, busybox,        Yocto/peta (glibc, minimal,
                     opkg, LuCI web UI)             plus chosen packages)
size                 ~100–200 MB image              ~1–2 GB depending on config
kernel               OpenWrt kernel 6.12            ADI kernel via meta-adi
                     + openwifi patches             (AD9361 IIO mainline-quality)
AD9361 control       openwifi sdr0 + IIO tools      full IIO: iiod, libiio,
                     (feed packages libiio)         pyadi-iio possible
FPGA bitstream       prebuilt from openwifi-hw-img  built/packaged by PetaLinux
                     (no Vivado needed)             from the zed_fmcs2 XSA
AP demo              LuCi web UI / hostapd          hostapd manual config
best for             quick reproducible AP,         understanding the boot chain,
                     small image, router use        AD9361/IIO work, education
```

## Quick start

```bash
# OpenWrt version (no Xilinx tools needed, ~1–3 h build)
projects/openwifi-zed/openwrt/build.sh

# PetaLinux version (needs the AMD installer in .cache/ first — see doc)
scripts/penta-linux.sh --remote all
```

Both end with an SD image artifact; flash with `scripts/sdcard-setup.sh` /
`dd` as documented in each version's README.

## Shared hardware notes

- ZedBoard + AD-FMCOMMS3 on the FMC connector, jumper **J18 = 2.5 V**, SD boot
  mode jumpers per `docs/pdf/zedboard/ZedBoard_HW_UG_v2_2.pdf`.
- Serial console: USB-UART, 115200 8N1 (`ttyPS0`).
- First boot check regardless of version:
  `cat /sys/class/fpga_manager/fpga0/state` → `operating`, and
  `ls /sys/bus/iio/devices/` shows `ad9361-phy`.
- FPGA/AD9361 theory of operation: `docs/fpga-programming-and-ad9361-control.md`.

## Documents

- [`openwrt/README.md`](openwrt/README.md) — detailed OpenWrt build, flash,
  usage, debugging
- [`petalinux/README.md`](petalinux/README.md) — detailed PetaLinux build,
  AD9361 integration, openwifi packaging
- Upstream references: `repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/README.md`,
  `docs/petalinux-build-workflow.md`
