#!/bin/bash
# Host-side ZedBoard SD setup: mount, flash boot images, network, DTB WP workaround.
#
# Power the board OFF and use a USB reader. Do not target the system disk.
#
# Usage:
#   scripts/sdcard-setup.sh status
#   scripts/sdcard-setup.sh mount [--dev /dev/sdb]
#   scripts/sdcard-setup.sh umount [--dev /dev/sdb]
#   scripts/sdcard-setup.sh flash ramdisk [--dev /dev/sdb]
#   scripts/sdcard-setup.sh flash kuiper    [--dev /dev/sdb] [--no-disable-wp]
#   scripts/sdcard-setup.sh network         [ip] [gateway] [--dev /dev/sdb]
#   scripts/sdcard-setup.sh patch-disable-wp [--dev /dev/sdb]
#   scripts/sdcard-setup.sh kuiper-full     [--dev /dev/sdb]   # kuiper + wp + network
#   scripts/sdcard-setup.sh erase           [--dev /dev/sdb]   # umount + wipe partition tables (sudo)
#
# Options:
#   --dev /dev/sdX     SD block device (default: auto-detect BOOT+rootfs)
#   --no-disable-wp    Skip ZedBoard SDIO disable-wp DTB patch
#   --yes              Skip confirmation (or set SDCARD_YES=1 in build-machine.env)
#
# See docs/sdcard-flash.md
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/sdcard-common.sh"

_sd_load_env
_sd_need_cmd lsblk findmnt udisksctl sync dtc

DEV="${SDCARD_DEV:-}"
NO_DISABLE_WP=0
POSITIONAL=()

usage() {
  sed -n '3,18p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev) DEV=$2; shift 2 ;;
    --no-disable-wp) NO_DISABLE_WP=1; shift ;;
    --yes) SDCARD_YES=1; shift ;;
    -h|--help) usage 0 ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
set -- "${POSITIONAL[@]}"
CMD=${1:-}
shift || true

_pick_dev() {
  if [[ -n "$DEV" ]]; then
    [[ -b "$DEV" ]] || _sd_die "not a block device: $DEV"
    if _sd_is_system_disk "$DEV"; then
      _sd_die "refusing system disk $DEV"
    fi
    return 0
  fi
  DEV=$(_sd_guess_dev)
  [[ -n "$DEV" ]] || _sd_die "no SD with esp/BOOT FAT + root/rootfs ext4; use --dev /dev/sdX"
  if _sd_is_system_disk "$DEV"; then
    _sd_die "refusing system disk $DEV"
  fi
}

_cmd_status() {
  _pick_dev
  _sd_find_partitions "$DEV"
  local ro
  ro=$(_sd_sysfs_ro "$DEV")
  echo "Device: $DEV  (sysfs ro=$ro)"
  echo "layout: $SDCARD_LAYOUT  boot=$SDCARD_BOOT_PART_DEV  root=$SDCARD_ROOT_PART_DEV  mmcblk0p$SDCARD_ROOT_PARTNUM"
  lsblk -o NAME,SIZE,RO,FSTYPE,LABEL,PARTLABEL,MOUNTPOINT "$DEV"
  echo "---"
  if findmnt -rn -S "$SDCARD_BOOT_PART_DEV" >/dev/null 2>&1; then
    b=$(findmnt -rn -o TARGET -S "$SDCARD_BOOT_PART_DEV")
    echo "uEnv.txt:"
    sed -n '1,6p' "$b/uEnv.txt" 2>/dev/null || echo "(missing)"
    ls -lh "$b"/{BOOT.BIN,uImage,devicetree.dtb,image.ub} 2>/dev/null || true
  else
    echo "Boot partition not mounted (run: $0 mount --dev $DEV)"
  fi
  if findmnt -rn -S "$SDCARD_ROOT_PART_DEV" >/dev/null 2>&1; then
    r=$(findmnt -rn -o TARGET -S "$SDCARD_ROOT_PART_DEV")
    if [[ -f "$r/etc/os-release" ]]; then
      grep PRETTY_NAME "$r/etc/os-release" || true
    fi
    if [[ -f "$r/etc/network/interfaces.d/eth0" ]]; then
      echo "eth0:"
      cat "$r/etc/network/interfaces.d/eth0"
    fi
  fi
}

_cmd_mount() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_info "BOOT at $BOOT_MNT"
  _sd_info "rootfs at $ROOTFS_MNT"
}

_cmd_umount() {
  _pick_dev
  _sd_umount_dev "$DEV"
  _sd_info "unmounted partitions on $DEV"
}

_cmd_erase() {
  _pick_dev
  _sd_umount_dev "$DEV"
  if [[ "${SDCARD_YES:-0}" != "1" ]]; then
    echo "This removes all partitions on $DEV (wipefs -a)."
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL "$DEV"
    read -r -p "Type YES to continue: " ans
    [[ "$ans" == "YES" ]] || _sd_die "aborted"
  fi
  if [[ "$(id -u)" -eq 0 ]]; then
    wipefs -a "$DEV"
  else
    sudo wipefs -a "$DEV"
  fi
  sync
  _sd_info "erased $DEV — next: scripts/sdcard-dd-image.sh --dev $DEV --image <file.img[.xz]>"
}

_cmd_flash_ramdisk() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  local src=$REPO_ROOT/output/petalinux
  for f in BOOT.BIN image.ub boot.scr; do
    [[ -f "$src/$f" ]] || _sd_die "missing $src/$f (run build on <build-machine> or copy output/petalinux/)"
  done
  mkdir -p "$BOOT_MNT/backup-petalinux"
  for f in image.ub boot.scr uEnv.txt; do
    [[ -f "$BOOT_MNT/$f" ]] && mv -f "$BOOT_MNT/$f" "$BOOT_MNT/backup-petalinux/" || true
  done
  cp -a "$src/BOOT.BIN" "$src/image.ub" "$src/boot.scr" "$BOOT_MNT/"
  _sd_write_uenv_ramdisk "$BOOT_MNT"
  sync
  _sd_info "ramdisk flash done (AD9361 sysfs test image, no SSH)"
}

_cmd_flash_kuiper() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  local src=$REPO_ROOT/output/kuiper
  for f in BOOT.BIN uImage devicetree.dtb system_top.bit.bin; do
    [[ -f "$src/$f" ]] || _sd_die "missing $src/$f"
  done
  mkdir -p "$BOOT_MNT/backup-petalinux" "$BOOT_MNT/openwifi/zed_fmcs2"
  for f in image.ub boot.scr; do
    if [[ -f "$BOOT_MNT/$f" ]]; then
      mv -f "$BOOT_MNT/$f" "$BOOT_MNT/backup-petalinux/"
    fi
  done
  cp -a "$src/BOOT.BIN" "$src/uImage" "$src/devicetree.dtb" "$src/system_top.bit.bin" "$BOOT_MNT/"
  cp -a "$src/BOOT.BIN" "$src/devicetree.dtb" "$src/system_top.bit.bin" "$BOOT_MNT/openwifi/zed_fmcs2/"
  _sd_write_uenv_ext4 "$BOOT_MNT" "$SDCARD_ROOT_PARTNUM"
  if [[ "$NO_DISABLE_WP" -eq 0 ]]; then
    _sd_patch_dtb_disable_wp "$BOOT_MNT/devicetree.dtb" "$BOOT_MNT/devicetree.dtb"
    _sd_patch_dtb_disable_wp "$BOOT_MNT/openwifi/zed_fmcs2/devicetree.dtb" \
      "$BOOT_MNT/openwifi/zed_fmcs2/devicetree.dtb"
    _sd_info "applied disable-wp on mmc@e0100000 in devicetree.dtb"
  fi
  sync
  _sd_info "kuiper-boot flash done (ext4 rootfs + openwifi zed_fmcs2 BOOT; rootfs needs SSH/iiod from full Kuiper or stock Linaro)"
}

_cmd_patch_disable_wp() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  [[ -f "$BOOT_MNT/devicetree.dtb" ]] || _sd_die "no devicetree.dtb on BOOT"
  _sd_patch_dtb_disable_wp "$BOOT_MNT/devicetree.dtb" "$BOOT_MNT/devicetree.dtb"
  if [[ -f "$BOOT_MNT/openwifi/zed_fmcs2/devicetree.dtb" ]]; then
    _sd_patch_dtb_disable_wp "$BOOT_MNT/openwifi/zed_fmcs2/devicetree.dtb" \
      "$BOOT_MNT/openwifi/zed_fmcs2/devicetree.dtb"
  fi
  sync
  _sd_info "disable-wp patch applied"
}

_cmd_network() {
  local ip=${1:-$SDCARD_IP}
  local gw=${2:-$SDCARD_GW}
  shift 2 2>/dev/null || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dev) DEV=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  _sd_run_root mkdir -p "$ROOTFS_MNT/etc/network/interfaces.d"
  _sd_run_root tee "$ROOTFS_MNT/etc/network/interfaces.d/eth0" >/dev/null <<EOF
auto eth0
iface eth0 inet static
    address $ip
    netmask $SDCARD_NETMASK
    gateway $gw
EOF
  sync
  _sd_info "wrote $ROOTFS_MNT/etc/network/interfaces.d/eth0 ($ip via $gw)"
}

_cmd_kuiper_full() {
  _cmd_flash_kuiper
  _cmd_network "$SDCARD_IP" "$SDCARD_GW"
  _sd_info "done. Run: $0 umount --dev ${DEV:-?}  then boot the board."
}

case "${CMD:-}" in
  status) _cmd_status ;;
  mount) _cmd_mount ;;
  umount) _cmd_umount ;;
  erase) _cmd_erase ;;
  flash)
    sub=${1:-}
    shift || true
    case "$sub" in
      ramdisk) _cmd_flash_ramdisk ;;
      kuiper) _cmd_flash_kuiper ;;
      *) usage 1 ;;
    esac
    ;;
  patch-disable-wp) _cmd_patch_disable_wp ;;
  network) _cmd_network "$@" ;;
  kuiper-full) _cmd_kuiper_full ;;
  ""|-h|--help) usage 0 ;;
  *) _sd_die "unknown command: $CMD (use --help)" ;;
esac