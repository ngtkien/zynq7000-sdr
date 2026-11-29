#!/bin/bash
# Host-side ZedBoard SD setup: write base images, flash boot files, network config.
#
# Power the board OFF and use a USB reader. Do not target the system disk.
#
# Usage:
#   scripts/sdcard-setup.sh status            [--dev /dev/sdb]
#   scripts/sdcard-setup.sh mount             [--dev /dev/sdb]
#   scripts/sdcard-setup.sh umount            [--dev /dev/sdb]
#   scripts/sdcard-setup.sh write-image --image file.img[.xz] [--dev /dev/sdb]  # dd raw image (destructive)
#   scripts/sdcard-setup.sh flash openwifi    [--dev /dev/sdb] [--no-disable-wp]
#   scripts/sdcard-setup.sh flash ramdisk     [--dev /dev/sdb]   # output/petalinux image.ub test boot
#   scripts/sdcard-setup.sh network [ip] [gateway] [--dev /dev/sdb]
#   scripts/sdcard-setup.sh patch-disable-wp  [--dev /dev/sdb]
#   scripts/sdcard-setup.sh openwifi-full     [--dev /dev/sdb]   # flash openwifi + network
#   scripts/sdcard-setup.sh erase             [--dev /dev/sdb]   # umount + wipe partition tables (sudo)
#
# Options:
#   --dev /dev/sdX     SD block device (default: auto-detect BOOT+rootfs)
#   --image FILE       Raw image for write-image (.img or .img.xz)
#   --no-disable-wp    Skip ZedBoard SDIO disable-wp DTB patch
#   --yes              Skip confirmation (or set SDCARD_YES=1 in build-machine.env)
#
# `flash kuiper` and `kuiper-full` remain as aliases for the openwifi forms.
# See docs/sdcard-flash.md
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

# ---------------------------------------------------------------------------
# Shared helpers (formerly sdcard-common.sh)
# ---------------------------------------------------------------------------

_sd_die() {
  echo "sdcard: $*" >&2
  exit 1
}

_sd_info() {
  echo "sdcard: $*"
}

_sd_need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || _sd_die "missing command: $c"
  done
}

# Load optional SDCARD_* defaults from build-machine.env (local, not committed).
_sd_load_env() {
  if [[ -f "$REPO_ROOT/build-machine.env" ]]; then
    while IFS= read -r line; do
      [[ "$line" =~ ^SDCARD_[A-Za-z0-9_]+= ]] || continue
      # shellcheck disable=SC2163
      export "$line"
    done < <(grep -E '^SDCARD_[A-Za-z0-9_]+=' "$REPO_ROOT/build-machine.env" 2>/dev/null || true)
  fi
  : "${SDCARD_DEV:=}"
  : "${SDCARD_BOOT:=}"
  : "${SDCARD_ROOTFS:=}"
  : "${SDCARD_BOOT_PART_NUM:=}"
  : "${SDCARD_ROOT_PART_NUM:=}"
  : "${SDCARD_IP:=192.168.5.168}"
  : "${SDCARD_GW:=192.168.5.1}"
  : "${SDCARD_NETMASK:=255.255.255.0}"
  : "${SDCARD_YES:=0}"
}

# Partition index from /dev/sdb3 or /dev/mmcblk0p3.
_sd_part_number() {
  local name
  name=$(basename "$1")
  if [[ "$name" =~ p([0-9]+)$ ]]; then
    echo "${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ "$name" =~ ^[a-zA-Z]+([0-9]+)$ ]]; then
    echo "${BASH_REMATCH[1]}"
    return 0
  fi
  _sd_die "cannot parse partition index from $1"
}

# Sets SDCARD_BOOT_PART_DEV, SDCARD_ROOT_PART_DEV, SDCARD_ROOT_PARTNUM, SDCARD_LAYOUT.
_sd_find_partitions() {
  local dev=$1
  local boot="" root="" part typ fstype label partlabel

  while read -r part typ fstype label partlabel; do
    [[ "$typ" == "part" ]] || continue
    if [[ -z "$boot" && "$fstype" == "vfat" ]]; then
      if [[ "$label" == "BOOT" || "$label" == "esp" || "$partlabel" == "ESP" ]]; then
        boot=$part
      fi
    fi
    if [[ "$fstype" == "ext4" ]]; then
      if [[ "$label" == "rootfs" || "$label" == "root" ]]; then
        root=$part
      fi
    fi
  done < <(lsblk -nrpo NAME,TYPE,FSTYPE,LABEL,PARTLABEL "$dev" 2>/dev/null)

  if [[ -z "$boot" ]]; then
    boot=$(lsblk -nrpo NAME,TYPE,FSTYPE "$dev" | awk '$2 == "part" && $3 ~ /^vfat/ { print $1; exit }')
  fi
  if [[ -z "$root" ]]; then
    root=$(lsblk -nrpo NAME,TYPE,FSTYPE,LABEL "$dev" | awk '$2 == "part" && $3 ~ /^ext4/ { print $1; exit }')
  fi

  if [[ -n "${SDCARD_BOOT_PART_NUM:-}" ]]; then
    boot="${dev}${SDCARD_BOOT_PART_NUM}"
    [[ -b "$boot" ]] || boot="${dev}p${SDCARD_BOOT_PART_NUM}"
    [[ -b "$boot" ]] || _sd_die "no partition ${SDCARD_BOOT_PART_NUM} on $dev"
  fi
  if [[ -n "${SDCARD_ROOT_PART_NUM:-}" ]]; then
    root="${dev}${SDCARD_ROOT_PART_NUM}"
    [[ -b "$root" ]] || root="${dev}p${SDCARD_ROOT_PART_NUM}"
    [[ -b "$root" ]] || _sd_die "no partition ${SDCARD_ROOT_PART_NUM} on $dev"
  fi

  [[ -n "$boot" && -b "$boot" ]] || _sd_die "no FAT boot partition (label BOOT or esp) on $dev"
  [[ -n "$root" && -b "$root" ]] || _sd_die "no ext4 root partition (label root or rootfs) on $dev"

  SDCARD_BOOT_PART_DEV=$boot
  SDCARD_ROOT_PART_DEV=$root
  SDCARD_ROOT_PARTNUM=$(_sd_part_number "$root")
  case "$SDCARD_ROOT_PARTNUM" in
    2) SDCARD_LAYOUT=classic ;;
    3) SDCARD_LAYOUT=triple ;;
    *) SDCARD_LAYOUT=custom ;;
  esac
}

# Return 0 if $1 is the block device backing / or /home (refuse destructive ops).
_sd_is_system_disk() {
  local dev=$1
  local base
  base=$(lsblk -no PKNAME "$(findmnt -n -o SOURCE /)" 2>/dev/null | head -1)
  if [[ -z "$base" ]]; then
    return 1
  fi
  [[ "/dev/$base" == "$dev" ]]
}

# Find a removable disk with FAT boot (BOOT/esp) and ext4 root (rootfs/root).
_sd_guess_dev() {
  lsblk -nrpo NAME,TYPE,LABEL,FSTYPE | awk '
    $2 == "disk" { disk=$1; has_boot=0; has_root=0 }
    $2 == "part" && $4 ~ /^vfat/ && ($3 == "BOOT" || $3 == "esp") { has_boot=1 }
    $2 == "part" && $4 ~ /^ext4/ && ($3 == "rootfs" || $3 == "root") { has_root=1 }
    has_boot && has_root && disk != "" { print disk; has_boot=0; has_root=0 }
  ' | head -1
}

_sd_sysfs_ro() {
  local dev=$1
  local base=${dev#/dev/}
  if [[ -r "/sys/block/$base/ro" ]]; then
    cat "/sys/block/$base/ro"
  else
    echo "?"
  fi
}

_sd_mount_partition() {
  local part=$1
  if findmnt -rn -S "$part" >/dev/null 2>&1; then
    findmnt -rn -o TARGET -S "$part"
    return 0
  fi
  local out target
  out=$(udisksctl mount -b "$part" 2>&1) || _sd_die "mount failed for $part: $out"
  target=$(awk '{print $NF}' <<<"$out")
  [[ -n "$target" ]] || _sd_die "could not parse mount point for $part"
  printf '%s' "$target"
}

_sd_resolve_mounts() {
  local dev=$1
  _sd_find_partitions "$dev"

  if [[ -n "${SDCARD_BOOT:-}" && -d "$SDCARD_BOOT" ]]; then
    BOOT_MNT=$SDCARD_BOOT
  else
    BOOT_MNT=$(_sd_mount_partition "$SDCARD_BOOT_PART_DEV")
  fi

  if [[ -n "${SDCARD_ROOTFS:-}" && -d "$SDCARD_ROOTFS" ]]; then
    ROOTFS_MNT=$SDCARD_ROOTFS
  else
    ROOTFS_MNT=$(_sd_mount_partition "$SDCARD_ROOT_PART_DEV")
  fi
}

_sd_confirm() {
  local dev=$1
  if [[ "${SDCARD_YES:-0}" == "1" ]]; then
    return 0
  fi
  local ro
  ro=$(_sd_sysfs_ro "$dev")
  echo "About to modify SD card $dev (host RO flag=$ro)."
  echo "layout -> ${SDCARD_LAYOUT:-?}  root=/dev/mmcblk0p${SDCARD_ROOT_PARTNUM:-?}"
  echo "boot   -> ${BOOT_MNT:-?}  (${SDCARD_BOOT_PART_DEV:-?})"
  echo "root   -> ${ROOTFS_MNT:-?}  (${SDCARD_ROOT_PART_DEV:-?})"
  read -r -p "Type YES to continue: " ans
  [[ "$ans" == "YES" ]] || _sd_die "aborted"
}

_sd_run_root() {
  # Run a command that may need to write under rootfs (owned by root on Linaro images).
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

_sd_patch_dtb_disable_wp() {
  local in_dtb=$1 out_dtb=$2
  local work
  work=$(mktemp -d)
  dtc -I dtb -O dts -o "$work/in.dts" "$in_dtb" || _sd_die "dtc decompile failed"
  if grep -q 'disable-wp' "$work/in.dts"; then
    cp -a "$in_dtb" "$out_dtb"
    rm -rf "$work"
    return 0
  fi
  sed '/mmc@e0100000/,/reg = <0xe0100000/ s/\t\t\tstatus = "okay";/\t\t\tstatus = "okay";\n\t\t\tdisable-wp;/' \
    "$work/in.dts" > "$work/out.dts"
  dtc -I dts -O dtb -o "$out_dtb" "$work/out.dts" || _sd_die "dtc compile failed"
  rm -rf "$work"
}

_sd_write_uenv_ext4() {
  local boot=$1 root_partnum=$2
  [[ -n "$root_partnum" ]] || _sd_die "missing root partition number for uEnv"
  {
    cat <<'EOF'
kernel_image=uImage
devicetree_image=devicetree.dtb
uenvcmd=run adi_sdboot
adi_sdboot=echo Copying Linux from SD to RAM... && fatload mmc 0 0x3000000 ${kernel_image} && fatload mmc 0 0x2A00000 ${devicetree_image} && if fatload mmc 0 0x2000000 ${ramdisk_image}; then bootm 0x3000000 0x2000000 0x2A00000; else bootm 0x3000000 - 0x2A00000; fi
EOF
    printf 'bootargs=console=ttyPS0,115200 root=/dev/mmcblk0p%s rw earlyprintk rootfstype=ext4 rootwait\n' \
      "$root_partnum"
  } >"$boot/uEnv.txt"
}

_sd_write_uenv_ramdisk() {
  local boot=$1
  cat >"$boot/uEnv.txt" <<'EOF'
uenvcmd=run petalinux_sdboot
petalinux_sdboot=echo Booting image.ub from SD... && fatload mmc 0:1 0x10000000 image.ub && bootm 0x10000000
bootargs=console=ttyPS0,115200 earlycon root=/dev/ram0 rw
EOF
}

_sd_umount_dev() {
  local dev=$1
  local part
  while read -r part; do
    if findmnt -rn -S "$part" >/dev/null 2>&1; then
      udisksctl unmount -b "$part" >/dev/null 2>&1 || true
    fi
  done < <(lsblk -nrpo NAME,TYPE "$dev" | awk '$2 == "part" { print $1 }')
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

_sd_load_env
_sd_need_cmd lsblk findmnt udisksctl sync dtc tar

DEV="${SDCARD_DEV:-}"
IMG=""
NO_DISABLE_WP=0
POSITIONAL=()

usage() {
  sed -n '3,24p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      [[ $# -ge 2 && -n "${2:-}" ]] || _sd_die "$1 requires a value"
      DEV=$2; shift 2 ;;
    --image)
      [[ $# -ge 2 && -n "${2:-}" ]] || _sd_die "$1 requires a value"
      IMG=$2; shift 2 ;;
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

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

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
  _sd_need_cmd wipefs
  _sd_run_root wipefs -a "$DEV"
  sync
  _sd_info "erased $DEV — next: $0 write-image --dev $DEV --image <file.img[.xz]>"
}

_cmd_write_image() {
  _pick_dev
  _sd_need_cmd dd
  [[ -n "$IMG" && -f "$IMG" ]] || _sd_die "set --image to a readable .img or .img.xz"

  _sd_umount_dev "$DEV"

  if [[ "${SDCARD_YES}" != "1" ]]; then
    echo "This will DESTROY all data on $DEV and write:"
    echo "  $IMG"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL "$DEV"
    read -r -p "Type YES to continue: " ans
    [[ "$ans" == "YES" ]] || _sd_die "aborted"
  fi

  if [[ "$IMG" == *.xz ]]; then
    _sd_need_cmd unxz
    _sd_info "decompressing and writing (this takes several minutes)..."
    unxz -c "$IMG" | _sd_run_root dd of="$DEV" bs=4M status=progress conv=fsync
  else
    _sd_info "writing image (this takes several minutes)..."
    _sd_run_root dd if="$IMG" of="$DEV" bs=4M status=progress conv=fsync
  fi
  sync
  _sd_info "done. Unplug/replug the reader, then:"
  _sd_info "  $0 status --dev $DEV"
  _sd_info "  $0 openwifi-full --dev $DEV"
}

_cmd_flash_ramdisk() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  local src=$REPO_ROOT/output/petalinux
  for f in BOOT.BIN image.ub boot.scr; do
    [[ -f "$src/$f" ]] || _sd_die "missing $src/$f (prebuilt output/petalinux artifacts required)"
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

_sd_install_openwifi_rootfs() {
  local src=$1
  local dtb=${2:-$src/devicetree.dtb}
  local openwifi=$REPO_ROOT/thirdparty/open-sdr/openwifi
  [[ -d "$openwifi/user_space" ]] || _sd_die "missing openwifi user_space; run scripts/sync-repos.py thirdparty/open-sdr/openwifi"
  [[ -d "$src/modules/openwifi" ]] || _sd_die "missing $src/modules/openwifi; run scripts/adi-kuiper-linux.sh"
  [[ -d "$src/modules/kernel" ]] || _sd_die "missing $src/modules/kernel; run scripts/adi-kuiper-linux.sh"
  [[ -d "$ROOTFS_MNT/root" ]] || _sd_die "no /root directory on mounted rootfs"

  _sd_info "installing openwifi user space and locally built modules on rootfs"
  _sd_run_root rm -rf \
    "$ROOTFS_MNT/root/openwifi" \
    "$ROOTFS_MNT/root/openwifi32" \
    "$ROOTFS_MNT/root/kernel_modules32" \
    "$ROOTFS_MNT/root/openwifi_BOOT"
  _sd_run_root mkdir -p \
    "$ROOTFS_MNT/root/openwifi" \
    "$ROOTFS_MNT/root/openwifi32" \
    "$ROOTFS_MNT/root/kernel_modules32" \
    "$ROOTFS_MNT/root/openwifi_BOOT/zed_fmcs2"

  (cd "$openwifi/user_space" && tar --numeric-owner --owner=0 --group=0 -cf - .) | \
    _sd_run_root tar xf - -C "$ROOTFS_MNT/root/openwifi"
  (cd "$src/modules/openwifi" && tar --numeric-owner --owner=0 --group=0 -cf - .) | \
    _sd_run_root tar xf - -C "$ROOTFS_MNT/root/openwifi32"
  (cd "$src/modules/kernel" && tar --numeric-owner --owner=0 --group=0 -cf - .) | \
    _sd_run_root tar xf - -C "$ROOTFS_MNT/root/kernel_modules32"

  local f
  for f in BOOT.BIN system_top.bit.bin; do
    _sd_run_root cp -a "$src/$f" "$ROOTFS_MNT/root/openwifi_BOOT/zed_fmcs2/"
  done
  _sd_run_root cp -a "$dtb" "$ROOTFS_MNT/root/openwifi_BOOT/zed_fmcs2/devicetree.dtb"
  _sd_run_root chown -R root:root \
    "$ROOTFS_MNT/root/openwifi" \
    "$ROOTFS_MNT/root/openwifi32" \
    "$ROOTFS_MNT/root/kernel_modules32" \
    "$ROOTFS_MNT/root/openwifi_BOOT"
}

_cmd_flash_openwifi() {
  _pick_dev
  _sd_resolve_mounts "$DEV"
  _sd_confirm "$DEV"
  local src=$REPO_ROOT/output/openwifi-boot
  for f in BOOT.BIN uImage devicetree.dtb system_top.bit.bin; do
    [[ -f "$src/$f" ]] || _sd_die "missing $src/$f (run 'scripts/adi-kuiper-linux.sh all --skip-bootbin' locally, then 'scripts/adi-kuiper-linux.sh --remote bootbin' for BOOT.BIN if xsct/bootgen are unavailable here)"
  done
  mkdir -p "$BOOT_MNT/backup-petalinux" "$BOOT_MNT/openwifi/zed_fmcs2"
  for f in image.ub boot.scr; do
    if [[ -f "$BOOT_MNT/$f" ]]; then
      mv -f "$BOOT_MNT/$f" "$BOOT_MNT/backup-petalinux/"
    fi
  done
  local dtb_work
  dtb_work=$(mktemp -d)
  cp -a "$src/devicetree.dtb" "$dtb_work/devicetree.dtb"
  if [[ "$NO_DISABLE_WP" -eq 0 ]]; then
    _sd_patch_dtb_disable_wp "$dtb_work/devicetree.dtb" "$dtb_work/devicetree.dtb"
    _sd_info "applied disable-wp on mmc@e0100000 in devicetree.dtb"
  fi

  cp -a "$src/BOOT.BIN" "$src/uImage" "$dtb_work/devicetree.dtb" "$src/system_top.bit.bin" "$BOOT_MNT/"
  cp -a "$src/BOOT.BIN" "$dtb_work/devicetree.dtb" "$src/system_top.bit.bin" "$BOOT_MNT/openwifi/zed_fmcs2/"
  [[ -f "$BOOT_MNT/devicetree.dtb" ]] || _sd_die "devicetree.dtb was not copied to BOOT"
  _sd_write_uenv_ext4 "$BOOT_MNT" "$SDCARD_ROOT_PARTNUM"
  _sd_install_openwifi_rootfs "$src" "$dtb_work/devicetree.dtb"
  rm -rf "$dtb_work"
  sync
  _sd_info "openwifi flash done (locally built kernel/modules + zed_fmcs2 BOOT)"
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

_cmd_openwifi_full() {
  _cmd_flash_openwifi
  _cmd_network "$SDCARD_IP" "$SDCARD_GW"
  _sd_info "done. Run: $0 umount --dev ${DEV:-?}  then boot the board."
}

case "${CMD:-}" in
  status) _cmd_status ;;
  mount) _cmd_mount ;;
  umount) _cmd_umount ;;
  erase) _cmd_erase ;;
  write-image) _cmd_write_image ;;
  flash)
    sub=${1:-}
    shift || true
    case "$sub" in
      openwifi|kuiper) _cmd_flash_openwifi ;;
      ramdisk) _cmd_flash_ramdisk ;;
      *) usage 1 ;;
    esac
    ;;
  patch-disable-wp) _cmd_patch_disable_wp ;;
  network) _cmd_network "$@" ;;
  openwifi-full|kuiper-full) _cmd_openwifi_full ;;
  ""|-h|--help) usage 0 ;;
  *) _sd_die "unknown command: $CMD (use --help)" ;;
esac
