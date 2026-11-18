# shellcheck shell=bash
# Shared helpers for host-side ZedBoard SD card setup (card out of the board).
# Source from other scripts/sdcard-*.sh — do not run directly.

_sd_repo_root() {
  local here
  here=$(cd "$(dirname "${BASH_SOURCE[1]}")/.." && pwd)
  printf '%s' "$here"
}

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
  local root
  root=$(_sd_repo_root)
  if [[ -f "$root/build-machine.env" ]]; then
    while IFS= read -r line; do
      [[ "$line" =~ ^SDCARD_[A-Za-z0-9_]+= ]] || continue
      # shellcheck disable=SC2163
      export "$line"
    done < <(grep -E '^SDCARD_[A-Za-z0-9_]+=' "$root/build-machine.env" 2>/dev/null || true)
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