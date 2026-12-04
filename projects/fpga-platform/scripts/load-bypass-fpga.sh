#!/usr/bin/env bash
# Runtime-load fpga-platform bypass bitstream onto vendor PlutoSky/Pluto firmware
# via Zynq FPGA manager. Keeps the vendor rootfs; replaces PL only.
#
# Usage:
#   BOARD_IP=192.168.5.200 ./load-bypass-fpga.sh [path/to/system_top.bit.bin]
#
# Auth: prefers key auth when available; falls back to BOARD_PASS (default
# "analog") via SSH_ASKPASS. Host keys pin in output/fpga-platform/board_known_hosts.
# Warning: do NOT unbind dma-axi-dmac before cf_axi_adc/dds — that oopses 5.15.
set -euo pipefail

BOARD_IP=${BOARD_IP:?set BOARD_IP}
BOARD_USER=${BOARD_USER:-root}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)
BIT=${1:-$ROOT/output/fpga-platform/plutosky_7020-bypass/release/system_top.bit.bin}
REMOTE_NAME=fpga_platform_bypass.bit.bin

[[ -f $BIT ]] || { echo "missing bit.bin: $BIT" >&2; exit 1; }

FPGA_SSH_TIMEOUT=${FPGA_SSH_TIMEOUT:-10}
# shellcheck source=../tests/lib/ssh-auth.sh
. "$SCRIPT_DIR/../tests/lib/ssh-auth.sh"

SSH=(ssh "${FPGA_SSH_OPTS[@]}"
     -o ServerAliveInterval=2 -o ServerAliveCountMax=60
     "$BOARD_USER@$BOARD_IP")
SCP=(scp -O "${FPGA_SSH_OPTS[@]}")

echo "== copy $BIT -> $BOARD_IP:/lib/firmware/$REMOTE_NAME"
"${SCP[@]}" "$BIT" "$BOARD_USER@$BOARD_IP:/lib/firmware/$REMOTE_NAME"

# Remote script runs on busybox /bin/sh with strict error checking.
REMOTE_SCRIPT=$(cat <<EOF
set -eu
MARKER="fpga_mgr_load_\$(date +%s)_\$\$"
if [ -w /dev/kmsg ]; then
  printf '<6>%s\n' "\$MARKER" > /dev/kmsg
else
  dmesg -c >/dev/null 2>&1 || true
  MARKER=""
fi

killall iiod 2>/dev/null || true
sleep 1
killall -9 iiod 2>/dev/null || true

# Unbind phy/data first; never unbind DMA while ADC still holds dmaengine buffers.
if [ -e /sys/bus/spi/drivers/ad9361/spi0.0 ]; then
  echo spi0.0 > /sys/bus/spi/drivers/ad9361/unbind
fi
if [ -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ]; then
  echo 79020000.cf-ad9361-lpc > /sys/bus/platform/drivers/cf_axi_adc/unbind
fi
if [ -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ]; then
  echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/unbind
fi
for d in 7c400000.dma 7c420000.dma; do
  if [ -e "/sys/bus/platform/drivers/dma-axi-dmac/\$d" ]; then
    echo "\$d" > /sys/bus/platform/drivers/dma-axi-dmac/unbind
  fi
done

echo 0 > /sys/class/fpga_manager/fpga0/flags
if ! echo "$REMOTE_NAME" > /sys/class/fpga_manager/fpga0/firmware; then
  echo "ERROR: fpga_manager failed writing $REMOTE_NAME" >&2
  exit 1
fi
load_state=\$(cat /sys/class/fpga_manager/fpga0/state)
echo "load_state=\$load_state"
if [ "\$load_state" != "operating" ]; then
  echo "ERROR: unexpected fpga0 state '\$load_state' (expected 'operating')" >&2
  exit 1
fi

# Rebind in dependency order: DMAs first so cf_axi_adc/dds do not -EPROBE_DEFER,
# then ad9361 phy, then DDS + ADC, verify cf-ad9361-lpc exists, and start iiod last.
for d in 7c400000.dma 7c420000.dma; do
  if [ ! -e "/sys/bus/platform/drivers/dma-axi-dmac/\$d" ]; then
    echo "\$d" > /sys/bus/platform/drivers/dma-axi-dmac/bind
  fi
done
if [ ! -e /sys/bus/spi/drivers/ad9361/spi0.0 ]; then
  echo spi0.0 > /sys/bus/spi/drivers/ad9361/bind
fi
sleep 2
for i in 1 2 3 4 5 6; do
  if [ ! -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ]; then
    echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/bind 2>/dev/null || true
  fi
  if [ ! -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ]; then
    echo 79020000.cf-ad9361-lpc > /sys/bus/platform/drivers/cf_axi_adc/bind 2>/dev/null || true
  fi
  if [ -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ] && \
     [ -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ]; then
    break
  fi
  sleep 1
done
if [ ! -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ] || \
   [ ! -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ]; then
  echo 'ERROR: cf_axi_dds or cf_axi_adc failed to bind after reload' >&2
  exit 1
fi
if ! grep -q cf-ad9361-lpc /sys/bus/iio/devices/iio:device*/name; then
  echo 'ERROR: cf-ad9361-lpc not present before iiod restart — aborting before starting iiod' >&2
  exit 1
fi
sleep 1
killall iiod 2>/dev/null || true
sleep 0.5
if command -v start-stop-daemon >/dev/null 2>&1; then
  start-stop-daemon -S -b -q -m -p /var/run/iiod.pid -x /usr/sbin/iiod -- -D >/dev/null 2>&1 </dev/null
else
  iiod -D >/dev/null 2>&1 </dev/null &
fi
sleep 1
echo '== iio names =='
for d in /sys/bus/iio/devices/iio:device*; do
  printf '%s ' "\$d"
  cat "\$d/name"
done
if [ -n "\$MARKER" ]; then
  new_dmesg=\$(dmesg | awk -v m="\$MARKER" 'found {print} index(\$0, m) {found=1}')
  if [ -z "\$new_dmesg" ]; then
    echo "ERROR: dmesg marker '\$MARKER' not found; cannot verify fresh load" >&2
    exit 1
  fi
else
  new_dmesg=\$(dmesg)
fi
printf '%s\n' "\$new_dmesg" | grep -E 'writing fpga|cf_axi_dds|cf_axi_adc|ad9361_probe : AD936x' | tail -10 || true
iio_attr -C fw_version
if ! grep -q cf-ad9361-lpc /sys/bus/iio/devices/iio:device*/name; then
  echo 'ERROR: cf-ad9361-lpc not present after reload' >&2
  exit 1
fi
if ! printf '%s\n' "\$new_dmesg" | grep -q "writing ${REMOTE_NAME}"; then
  echo "ERROR: fpga_manager did not log 'writing ${REMOTE_NAME}' after load marker" >&2
  exit 1
fi
EOF
)

echo "== reload FPGA on $BOARD_IP"
"${SSH[@]}" "$REMOTE_SCRIPT"
echo "== done"
