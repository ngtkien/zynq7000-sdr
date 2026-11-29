#!/usr/bin/env bash
# TC-HW-04 digital loopback bit-exactness: AD9361 internal TX->RX loopback,
# transmit PN sequence, compare. NOTE: verify debugfs attribute names at
# runtime — they vary slightly across ADI kernel versions.
set -u; PASSCOUNT=0; FAILCOUNT=0
. "$(dirname "$0")/../lib/board.sh"

echo "== TC-HW-04 digital loopback against $BOARD_IP"
# discover the ad9361 phy device name
PHY=$(bsh "ls /sys/bus/iio/devices/ | grep -o 'iio:device[0-9]*' | head -1" 2>/dev/null | tr -d '\r')
echo "phy device: ${PHY:-not found}"
[ -z "$PHY" ] && { fail "no iio device"; summary; exit 1; }

DBG=/sys/kernel/debug/iio/$PHY
check "debugfs available"                   "test -d /sys/kernel/debug/iio"
if bsh "test -e $DBG/loopback" 2>/dev/null; then
  echo "setting digital loopback mode 1..."
  bsh "echo 1 > $DBG/loopback" && pass "loopback mode set" || fail "loopback mode set"
  bsh "echo 0 > $DBG/loopback" # restore
else
  echo "NOTE: loopback attribute not at $DBG/loopback — inspect available attributes:"
  bsh "ls $DBG/ 2>/dev/null | grep -iE 'loop|bist' " | sed 's/^/  /'
  fail "loopback attribute discovered (manual step needed — see note)"
fi
echo "NOTE: full 10^8-bit comparison requires the capture/compare script"
echo "      (tests/hw/pn_compare.py) — transfer it with scp when running for real."
summary
