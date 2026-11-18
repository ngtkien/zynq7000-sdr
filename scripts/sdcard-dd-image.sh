#!/bin/bash
# Write a raw .img to an SD card (destroys all partitions). Board powered off.
#
#   scripts/sdcard-dd-image.sh --dev /dev/sdb --image /path/to/image.img
#   scripts/sdcard-dd-image.sh --dev /dev/sdb --image /path/to/image.img.xz
#
# After a 32-bit openwifi/ADI image, refresh Zed boot files:
#   scripts/sdcard-setup.sh kuiper-full --dev /dev/sdb
#
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/sdcard-common.sh"

_sd_load_env
_sd_need_cmd dd lsblk sync

DEV=""
IMG=""
SDCARD_YES=${SDCARD_YES:-0}

usage() {
  sed -n '2,9p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev) DEV=$2; shift 2 ;;
    --image) IMG=$2; shift 2 ;;
    --yes) SDCARD_YES=1; shift ;;
    -h|--help) usage 0 ;;
    *) _sd_die "unknown argument: $1" ;;
  esac
done

[[ -n "$DEV" && -b "$DEV" ]] || _sd_die "set --dev /dev/sdX"
[[ -n "$IMG" && -f "$IMG" ]] || _sd_die "set --image to a readable .img or .img.xz"
_sd_is_system_disk "$DEV" && _sd_die "refusing system disk $DEV"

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
  unxz -c "$IMG" | sudo dd of="$DEV" bs=4M status=progress conv=fsync
else
  _sd_info "writing image (this takes several minutes)..."
  sudo dd if="$IMG" of="$DEV" bs=4M status=progress conv=fsync
fi
sync
_sd_info "done. Unplug/replug the reader, then:"
_sd_info "  scripts/sdcard-setup.sh status --dev $DEV"
_sd_info "  scripts/sdcard-setup.sh kuiper-full --dev $DEV"