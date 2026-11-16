#!/bin/bash
# PetaLinux 2022.2 console image for ZedBoard from the zed_fmcs2 XSA.
# Serial console and Ethernet. No AD9361 driver and no openwifi sdr0.
#
# Usage, after filling build-machine.env:
#   docs/scripts/build-petalinux.sh [work-directory]
# The first petalinux-config asks for a root password, so run this in a terminal.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
if [[ -f "$ROOT/build-machine.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/build-machine.env"
  set +a
  unset BUILD_MACHINE_SSH
fi

WORK=${1:-${PETALINUX_WORK:-"$HOME/zed7020-petalinux"}}
XSA=$ROOT/repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa
if [[ -z "${PETALINUX_SETTINGS:-}" || -z "${VIVADO_SETTINGS:-}" ]]; then
  echo "Set PETALINUX_SETTINGS and VIVADO_SETTINGS in build-machine.env for <build-machine>."
  exit 1
fi

test -f "$XSA"
test -f "$PETALINUX_SETTINGS"
test -f "$VIVADO_SETTINGS"
# shellcheck disable=SC1090
source "$PETALINUX_SETTINGS"
# shellcheck disable=SC1090
source "$VIVADO_SETTINGS"

mkdir -p "$WORK"
cd "$WORK"
if [[ ! -d zed7020-quick ]]; then
  petalinux-create -t project -n zed7020-quick --template zynq
fi
cd zed7020-quick

if [[ ! -f project-spec/configs/config ]]; then
  if [[ ! -t 0 ]]; then
    echo "Run docs/scripts/build-petalinux.sh on <build-machine> in a terminal so petalinux-config can set the root password."
    exit 1
  fi
  petalinux-config --get-hw-description="$(dirname "$XSA")"
else
  petalinux-config --get-hw-description="$(dirname "$XSA")" --silentconfig
fi

petalinux-build

bit=$(echo images/linux/*.bit)
petalinux-package --boot \
  --fsbl images/linux/zynq_fsbl.elf \
  --fpga "$bit" \
  --u-boot images/linux/u-boot.elf \
  --force

echo "BOOT.BIN and image.ub: $PWD/images/linux/"
ls -lh images/linux/BOOT.BIN images/linux/image.ub images/linux/boot.scr
