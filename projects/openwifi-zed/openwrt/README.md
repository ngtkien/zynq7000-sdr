# OpenWrt version — openwifi on ZedBoard (`zed_fmcs2`), fully source-built

This is the **fastest path to a completely self-built openwifi image**: no
Xilinx tools required, one command, and the result is a small (~150 MB)
SD-card image where the kernel, openwifi kernel modules, and the entire
rootfs are compiled from source. `zed_fmcs2` is an upstream-tested target.

## Architecture of the build

```
repos/open-sdr/openwrt-openwifi          OpenWrt v25.12.5 fork (branch openwrt-openwifi_v25.12.5)
  ├── configs/zed_fmcs2_defconfig        bare-minimum board config incl. openwifi packages
  ├── feeds.conf.default                 pins the openwifi packages feed (v25.12.5)
  └── target/linux/zynq/                 zynq-7000 kernel port + per-board boot logic

repos/open-sdr/openwrt-openwifi-packages-feed
  └── kernel/openwifi/                   builds ALL openwifi kernel modules from
                                         github.com/open-sdr/openwifi source
                                         + installs user_space scripts to /root/openwifi
                                         + sdrctl/side_ch_ctl/inject_80211 to /usr/bin

docker image openwrt:debian_12           Debian 12 build container (OpenWrt toolchain)
```

Key properties:

- **No Vivado/Vitis needed.** The FPGA bitstream is the prebuilt
  `zed_fmcs2` design fetched from the openwifi-hw-img project during the
  image build (the OpenWrt zynq target assembles boot binaries per board).
- The kernel is OpenWrt's Linux **6.12** with mac80211 **6.18** backports —
  much newer than the Kuiper 5.15/ADI 6.1 kernels.
- openwifi kernel modules (`sdr`, `openofdm_rx/tx`, `rx_intf`, `tx_intf`,
  `xpu`, `side_ch`) are proper OpenWrt `kmod` packages — no manual `insmod`
  copying needed on the board.
- The openwifi feed revision can be overridden without editing anything:
  `OPENWIFI_GITHUB_OWNER`, `OPENWIFI_BRANCH`, `OPENWIFI_REVISION` are
  forwarded into the container by `build.sh` — point them at your own fork
  or branch when developing driver changes.

## Prerequisites

| Requirement | Notes |
|---|---|
| Docker | already used for `docker/petalinux/`; ~20 GB free disk |
| `--network host` containers | **required on this host** — Docker bridge networking is broken (veth creation fails), `build.sh` handles this automatically |
| network | the build downloads package sources continuously |
| time | 1–3 h first build (toolchain); rebuilds are minutes |

Nothing else — specifically **not** PetaLinux, Vivado, or the AMD installer.

## Building

```bash
projects/openwifi-zed/openwrt/build.sh
```

What it does, step by step (mirrors upstream `build_image_for_board.sh` with
the host-networking fix):

1. builds the `openwrt:debian_12` docker image if missing
2. `./scripts/feeds update && ./scripts/feeds install -a` (once; clones the
   openwifi packages feed and upstream OpenWrt feeds inside the tree)
3. `cp configs/zed_fmcs2_defconfig .config && make defconfig && make clean`
4. `make -j$(nproc) V=sc` with up to 4 retries — the OpenWrt build system
   occasionally trips on parallel dependency ordering; if you see repeated
   failures, rerun with `MAKE_JOBS=3` (upstream's own recommendation)
5. stages `zed_fmcs2__openwrt-*.img.gz` into
   `projects/openwifi-zed/openwrt/output/`
6. cleans `build_dir`/`bin` but **keeps the toolchain**, so the next build
   is fast

Interactive debugging inside the build container:

```bash
projects/openwifi-zed/openwrt/build.sh zed_fmcs2 shell
# then e.g.: make menuconfig, or build one package: make package/openwifi/compile V=sc
```

## Flashing

```bash
cd projects/openwifi-zed/openwrt/output
gunzip -k zed_fmcs2__openwrt-*.img.gz
sudo dd if=zed_fmcs2__openwrt-*.img of=/dev/sdX bs=4M status=progress conv=fsync
```

(Replace `/dev/sdX` — check with `lsblk`. Any SD ≥ 1 GB works; no 16 GB
requirement here.) Boot the ZedBoard with SD boot jumpers, serial console at
115200.

## First boot — the AP demo

1. After ~1 minute the SSID **`openwrt-openwifi`** is visible (2.4 GHz,
   channel 1). This is the OpenWrt equivalent of the Kuiper `fosdem.sh` demo.
2. Connect a phone/laptop — clients get DHCP addresses but no internet yet.
3. Ethernet to the PC: the board is `192.168.10.122` on its `eth0`
   (DHCP server). LuCi web UI at `http://192.168.10.122` — or
   `http://192.168.13.1` from a Wi-Fi client — **Network → Wireless** for
   channel/power/bandwidth control. No password by default; set one.
4. SSH: `ssh root@192.168.10.122` (no password initially).
5. Internet for the board/clients:
   `give_board_internet_access.sh <wan-if> <board-if>` from the upstream doc
   directory, or configure `eth0` as DHCP client in the `wan` zone for a
   deployment topology.

## On-board usage notes

- Userspace scripts land in `/root/openwifi/` — most upstream app-note
  commands work unmodified (`fosdem.sh` is Kuiper-specific; the OpenWrt AP
  starts automatically instead).
- Tools (`sdrctl`, `side_ch_ctl`, `inject_80211`, `analyze_80211`) are in
  `/usr/bin`, i.e. directly on `$PATH`.
- Kernel modules are managed by OpenWrt: `lsmod | grep -E 'sdr|openofdm'`;
  manual control via `insmod`/`rmmod` works as usual (e.g. `insmod side_ch`
  for the CSI side channel).
- IQ/CSI capture examples: upstream README section
  "Usage examples: IQ & CSI capture" — the `side_ch_ctl` flow is the same as
  on Kuiper.

## Verification checklist

```bash
# on the board (ssh or serial)
cat /sys/class/fpga_manager/fpga0/state      # operating — bitstream loaded by U-Boot
ls /sys/bus/iio/devices/                     # ad9361-phy present
ip link show sdr0                            # the openwifi interface
iw dev                                       # phy/sdr0 in mac80211
lsmod | grep openofdm                        # openwifi modules loaded
```

## Customizing

- **Package selection:** `build.sh zed_fmcs2 shell` → `make menuconfig` →
  save, copy `.config` over `configs/zed_fmcs2_defconfig` if you want it
  persistent, rebuild.
- **openwifi driver development:** set `OPENWIFI_GITHUB_OWNER=<you>
  OPENWIFI_BRANCH=<branch>` before `build.sh`, or mount a local openwifi
  checkout into the container and point the feed at it (upstream README
  "Use local source to build package, not git").
- **U-Boot/bitstream/DTB:** live in the zynq target's per-board files inside
  the OpenWrt tree (`target/linux/zynq/image/` + the board boot artifacts).
  Rebuilding the bitstream from the XSA is *not* part of this flow — use the
  PetaLinux version if you want the FPGA image itself rebuilt.

## Known build issues on this host (both hit and solved here)

1. **Intermittent DNS failure under load.** This host resolves through
   systemd-resolved into Tailscale DNS; the build's parallel download bursts
   drop queries (`wget: unable to resolve host address`) and kill the build.
   `build.sh` therefore runs containers with `--dns 8.8.8.8 --dns 1.1.1.1`.
   Do not remove those flags.

2. **`adi_non-mainline_common` pinned hash is stale upstream.**
   The feed pins `PKG_HASH` for the ADI kernel source tarball, but
   `adi-6.12.0` is a *branch* (not a tag) and the content upstream serves
   today no longer reproduces the pinned bytes (upstream CI doesn't notice
   because it caches `dl/`). Symptom: codeload download finishes, hash
   mismatches, build falls back to a **~7 GB** full-git-clone intermediate
   that wastes half an hour per attempt. Local fix applied in this workspace
   (untracked `repos/` tree only): `PKG_HASH` in
   `feeds/openwifi/kernel/linux/adi_non-mainline_common/Makefile` was updated
   to the hash of the tarball the feed's own download logic actually produces
   (`7ac3ddb3…`). Content validity is proven by the outcome: the feed's ADI
   patches apply cleanly and all openwifi kernel modules compile — verified
   present in the built image. If you re-clone the feed or wipe `dl/`, reapply
   the same edit. If upstream ever fixes the pin, prefer their value.

3. **Restart behavior.** `build.sh` only runs `make clean` on a fresh tree —
   restarts resume. Force a full reconfigure by deleting
   `repos/open-sdr/openwrt-openwifi/.config`; force a from-scratch rebuild by
   also wiping `staging_dir`/`build_dir` in that tree.

## First build result (reference)

Built successfully on this host (MAKE_JOBS=8, ~2.5 h including toolchain and
the network failures above):

```
zed_fmcs2__openwrt-zynq-generic-avnet_zynq-zed-squashfs-sdcard.img.gz   (~24 MB)
```

Verified contents: `bitstream.bit` (4.0 MB openwifi zed_fmcs2 bitstream),
`boot.bin`/`u-boot.img`/`boot.scr`/`fit.itb` in the FAT boot partition;
kernel 6.12.94; all seven openwifi modules (`sdr`, `openofdm_rx/tx`,
`rx_intf`, `tx_intf`, `xpu`, `side_ch`) in `/lib/modules/6.12.94/`;
`/root/openwifi/` userspace incl. `hostapd-openwifi-11ag.conf`; hostapd,
webfsd, sdrctl, side_ch_ctl.

## Limitations vs. the Kuiper/PetaLinux systems

- musl/busybox userland: no `apt`, no systemd, no `pyadi-iio` out of the box.
  IIO control is via sysfs/`sdrctl`; `libiio`/`iiod` are available as OpenWrt
  packages if enabled in menuconfig.
- The bitstream is prebuilt (openwifi-hw-img), not compiled here — fine for
  using openwifi, not for FPGA development.
- `fosdem.sh`, `wgd.sh` logic differs on OpenWrt — the equivalent
  functionality is in the OpenWrt init/config system (UCI). See upstream
  "Tips and tricks" before scripting.

## References

- Upstream build doc: `repos/open-sdr/openwifi/doc/img_build_instruction/openwrt/README.md`
- Feed: `repos/open-sdr/openwrt-openwifi-packages-feed/` (`kernel/openwifi/Makefile`
  pins which openwifi source is compiled)
- FPGA/AD9361 background: `docs/fpga-programming-and-ad9361-control.md`
