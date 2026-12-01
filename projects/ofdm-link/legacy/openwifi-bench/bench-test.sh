#!/bin/sh
# bench-test.sh — M-B0/M-D0 bench verification, run from the HOST.
# Assumes: AP board reachable at $AP_MGMT, STA board reachable at $STA_MGMT
# (management interfaces, vendor eth0 addresses or USB ssh), both already
# configured with ap-setup.sh / sta-setup.sh.
#
# Bench-link addresses: AP 192.168.13.1, STA 192.168.13.2.
#
# Usage: sh bench-test.sh <sta_mgmt_ip> [testfile]
# Example: sh bench-test.sh 192.168.5.201 projects/ofdm-link/sim/octave/testimg.png
set -eu

STA_MGMT="${1:?need STA management ip}"
TESTFILE="${2:-$(dirname "$0")/../../sim/octave/testimg.png}"
AP_LINK="192.168.13.1"
STA_LINK="192.168.13.2"
SSH="ssh -o StrictHostKeyChecking=no root@${STA_MGMT}"

echo "== 1. association state on STA =="
$SSH 'iw dev sdr0 link' || { echo "FAIL: STA not reachable/associated"; exit 1; }

echo "== 2. ping STA->AP over bench link =="
$SSH "ping -c 5 -W 2 ${AP_LINK}" | tail -2

echo "== 3. iperf3 throughput (AP=server implied: start iperf3 -s on AP first!) =="
echo "   NOTE: run 'iperf3 -s -D' on the AP board before this step"
$SSH "iperf3 -c ${AP_LINK} -t 10" 2>/dev/null | tail -4 || echo "iperf3 skipped/failed"

echo "== 4. D0 image transfer over bench link =="
# push sender binary + test file to STA, run receiver on AP
echo "   (manual: scp bin/imgtx bin/imgrx to boards, imgrx on AP, imgtx on STA)"
echo "   reference commands:"
echo "     scp legacy/app/bin/imgrx root@<ap_mgmt>:/tmp/ && ssh root@<ap_mgmt> /tmp/imgrx --port 5000 --outdir /tmp/rx &"
echo "     scp legacy/app/bin/imgtx ${TESTFILE} root@${STA_MGMT}:/tmp/"
echo "     ssh root@${STA_MGMT} '/tmp/imgtx ${AP_LINK} --port 5000 /tmp/$(basename "${TESTFILE}")'"
