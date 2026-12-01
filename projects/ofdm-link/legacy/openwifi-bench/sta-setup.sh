#!/bin/sh
# sta-setup.sh — configure a PlutoSky openwifi board as the bench-link STA.
# Usage: sh sta-setup.sh [ssid]
set -eu

SSID="${1:-plutosky-bench}"
STA_IP="192.168.13.2"

if ! ip link show sdr0 >/dev/null 2>&1; then
    echo "sdr0 missing — running wgd.sh first"
    sh ~/openwifi/wgd.sh 2>/dev/null || sh /root/openwifi/wgd.sh || { echo "FAIL: wgd.sh"; exit 1; }
fi

ifconfig sdr0 down 2>/dev/null || true
ifconfig sdr0 up
# open network: iw connect is enough; wpa_supplicant not needed for bench link
iw dev sdr0 connect "${SSID}"
sleep 2
iw dev sdr0 link || echo "WARN: not associated yet"
ifconfig sdr0 "${STA_IP}"
echo "STA up: ssid=${SSID} ip=${STA_IP}"
