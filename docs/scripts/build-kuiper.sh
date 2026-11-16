#!/bin/bash
# Fill a mounted ADI Kuiper card for ZedBoard + FMCOMMS2/3 (openwifi board zed_fmcs2).
# Calls repos/open-sdr/openwifi/user_space/update_sdcard.sh, which needs Vitis 2022.2.
#
# Usage, after filling build-machine.env:
#   docs/scripts/build-kuiper.sh [mounted-card-root]
# The card root contains BOOT/ and rootfs/. KUIPER_SDCARD_DIR may set it instead.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
if [[ -f "$ROOT/build-machine.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/build-machine.env"
  set +a
  unset BUILD_MACHINE_SSH
fi

BOARD=zed_fmcs2
SDCARD_DIR=${1:-${KUIPER_SDCARD_DIR:-}}
if [[ -z "$SDCARD_DIR" ]]; then
  echo "Set KUIPER_SDCARD_DIR in build-machine.env, or pass the mounted card root."
  exit 1
fi
if [[ -z "${XILINX_DIR:-}" ]]; then
  echo "Set XILINX_DIR in build-machine.env to the Vitis 2022.2 parent on <build-machine>."
  exit 1
fi
HW_IMG=${OPENWIFI_HW_IMG_DIR:-$ROOT/repos/open-sdr/openwifi-hw-img}
OPENWIFI=$ROOT/repos/open-sdr/openwifi

test -f "$XILINX_DIR/Vitis/2022.2/settings64.sh"
test -f "$HW_IMG/boards/$BOARD/sdk/system_top.xsa"
test -d "$SDCARD_DIR/BOOT"
test -d "$SDCARD_DIR/rootfs"
test -f "$OPENWIFI/user_space/update_sdcard.sh"

cd "$OPENWIFI/user_space"
# 4th arg 0 builds the kernel, BOOT.BIN, and rootfs files. 5th arg is this board only.
exec ./update_sdcard.sh "$HW_IMG" "$XILINX_DIR" "$SDCARD_DIR" 0 "$BOARD"
