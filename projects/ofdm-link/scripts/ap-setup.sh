#!/bin/sh
# ap-setup.sh — configure a PlutoSky openwifi board as the bench-link AP.
# Run on the board (Buildroot rootfs, busybox sh). Requires wgd.sh already run
# (boot does this); sdr0 must exist.
# Usage: sh ap-setup.sh [channel] [ssid]
set -eu

CHANNEL="${1:-36}"
SSID="${2:-plutosky-bench}"
AP_IP="192.168.13.1"

if ! ip link show sdr0 >/dev/null 2>&1; then
    echo "sdr0 missing — running wgd.sh first"
    sh ~/openwifi/wgd.sh 2>/dev/null || sh /root/openwifi/wgd.sh || { echo "FAIL: wgd.sh"; exit 1; }
fi

cat > /tmp/hostapd-bench.conf <<CONF
interface=sdr0
driver=nl80211
ssid=${SSID}
hw_mode=a
channel=${CHANNEL}
supported_rates=60 90 120 180 240 360 480 540
basic_rates=60 90 120 180
CONF

killall hostapd 2>/dev/null || true
ifconfig sdr0 down 2>/dev/null || true
ifconfig sdr0 "${AP_IP}" up
hostapd -B /tmp/hostapd-bench.conf
echo "AP up: ssid=${SSID} channel=${CHANNEL} ip=${AP_IP}"
