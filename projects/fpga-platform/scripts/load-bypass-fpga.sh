#!/usr/bin/env bash
# Runtime-load fpga-platform bypass bitstream onto vendor PlutoSky/Pluto firmware
# via Zynq FPGA manager. Keeps the vendor rootfs; replaces PL only.
#
# Usage:
#   BOARD_IP=192.168.5.200 ./load-bypass-fpga.sh [path/to/system_top.bit.bin]
#
# Auth: password "analog" via SSH_ASKPASS, or set up key auth.
# Warning: do NOT unbind dma-axi-dmac before cf_axi_adc/dds — that oopses 5.15.
set -euo pipefail

BOARD_IP=${BOARD_IP:?set BOARD_IP}
BOARD_USER=${BOARD_USER:-root}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
BIT=${1:-$ROOT/output/fpga-platform/plutosky_7020-bypass/release/system_top.bit.bin}
REMOTE_NAME=fpga_platform_bypass.bit.bin

[[ -f $BIT ]] || { echo "missing bit.bin: $BIT" >&2; exit 1; }

if [[ -z "${SSH_ASKPASS:-}" ]]; then
  ASK=$(mktemp)
  printf '%s\n' '#!/bin/sh' 'echo analog' >"$ASK"
  chmod 700 "$ASK"
  export SSH_ASKPASS=$ASK SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0}
  trap 'rm -f "$ASK"' EXIT
fi

SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
     -o PreferredAuthentications=password -o PubkeyAuthentication=no
     -o LogLevel=ERROR -o ConnectTimeout=10
     -o ServerAliveInterval=2 -o ServerAliveCountMax=60
     "$BOARD_USER@$BOARD_IP")
SCP=(scp -O -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
     -o PreferredAuthentications=password -o PubkeyAuthentication=no
     -o LogLevel=ERROR -o ConnectTimeout=10)

echo "== copy $BIT -> $BOARD_IP:/lib/firmware/$REMOTE_NAME"
"${SCP[@]}" "$BIT" "$BOARD_USER@$BOARD_IP:/lib/firmware/$REMOTE_NAME"

# Remote script as a here-doc so quoting stays readable.
REMOTE_SCRIPT=$(cat <<EOF
set +e
killall iiod 2>/dev/null
sleep 1
killall -9 iiod 2>/dev/null
# Unbind phy/data first; never unbind DMA while ADC still holds dmaengine buffers.
[ -e /sys/bus/spi/drivers/ad9361/spi0.0 ] && echo spi0.0 > /sys/bus/spi/drivers/ad9361/unbind
[ -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ] && \\
  echo 79020000.cf-ad9361-lpc > /sys/bus/platform/drivers/cf_axi_adc/unbind
[ -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ] && \\
  echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/unbind
for d in 7c400000.dma 7c420000.dma; do
  [ -e /sys/bus/platform/drivers/dma-axi-dmac/\$d ] && echo \$d > /sys/bus/platform/drivers/dma-axi-dmac/unbind
done
echo 0 > /sys/class/fpga_manager/fpga0/flags
echo $REMOTE_NAME > /sys/class/fpga_manager/fpga0/firmware
echo load_state=\$(cat /sys/class/fpga_manager/fpga0/state)
# Rebind; ADC/DDS often return EAGAIN until the phy settles — retry with backoff.
echo spi0.0 > /sys/bus/spi/drivers/ad9361/bind
sleep 2
for i in 1 2 3 4 5 6; do
  [ -e /sys/bus/platform/drivers/cf_axi_dds/79024000.cf-ad9361-dds-core-lpc ] || \\
    echo 79024000.cf-ad9361-dds-core-lpc > /sys/bus/platform/drivers/cf_axi_dds/bind
  [ -e /sys/bus/platform/drivers/cf_axi_adc/79020000.cf-ad9361-lpc ] || \\
    echo 79020000.cf-ad9361-lpc > /sys/bus/platform/drivers/cf_axi_adc/bind
  sleep 1
done
for d in 7c400000.dma 7c420000.dma; do
  [ -e /sys/bus/platform/drivers/dma-axi-dmac/\$d ] || echo \$d > /sys/bus/platform/drivers/dma-axi-dmac/bind
done
sleep 1
killall iiod 2>/dev/null
sleep 0.5
iiod &
sleep 1
echo '== iio names =='
for d in /sys/bus/iio/devices/iio:device*; do
  printf '%s ' "\$d"
  cat "\$d/name"
done
dmesg | grep -E 'writing fpga|cf_axi_dds|cf_axi_adc|ad9361_probe : AD936x' | tail -10
iio_attr -C fw_version
if ! grep -q cf-ad9361-lpc /sys/bus/iio/devices/iio:device*/name; then
  echo 'ERROR: cf-ad9361-lpc not present after reload' >&2
  exit 1
fi
if ! dmesg | grep -q 'writing ${REMOTE_NAME}'; then
  echo 'ERROR: fpga_manager did not log bitstream write' >&2
  exit 1
fi
EOF
)

echo "== reload FPGA on $BOARD_IP"
"${SSH[@]}" "$REMOTE_SCRIPT"
echo "== done"
