#!/bin/bash
# Write static eth0 on a mounted Kuiper/Linaro rootfs (needs root for /etc).
# Prefer: scripts/sdcard-setup.sh network [ip] [gateway] [--dev /dev/sdb]
set -eu
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/sdcard-common.sh"
_sd_load_env

IP=${2:-$SDCARD_IP}
GW=${3:-$SDCARD_GW}
ROOT=${1:-${SDCARD_ROOTFS:-/run/media/${USER}/root}}

[[ -d "$ROOT/etc" ]] || _sd_die "rootfs not mounted at $ROOT (run: scripts/sdcard-setup.sh mount)"

_sd_run_root mkdir -p "$ROOT/etc/network/interfaces.d"
_sd_run_root tee "$ROOT/etc/network/interfaces.d/eth0" >/dev/null <<EOF
auto eth0
iface eth0 inet static
    address $IP
    netmask $SDCARD_NETMASK
    gateway $GW
EOF
sync
_sd_info "wrote $ROOT/etc/network/interfaces.d/eth0 ($IP via $GW)"