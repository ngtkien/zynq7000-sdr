#!/usr/bin/env bash
# TC-HW-04 digital loopback attribute smoke check (AD9361 internal TX->RX).
# For the full >10^8-bit PRBS capture and bit-exact compare, run
# tests/hw/tc-hw-04-bitexact.py (or pass --bitexact).
set -u; PASSCOUNT=0; FAILCOUNT=0
# shellcheck source=../lib/board.sh
. "$(dirname "$0")/../lib/board.sh"

RUN_BITEXACT=${RUN_BITEXACT:-0}
if [[ ${1:-} == "--bitexact" ]]; then
  RUN_BITEXACT=1
  shift
fi

echo "== TC-HW-04 digital loopback against $BOARD_IP"
# Discover ad9361-phy by name rather than assuming iio:device0.
PHY=$(bsh 'for d in /sys/bus/iio/devices/iio:device*; do [ "$(cat "$d/name" 2>/dev/null)" = ad9361-phy ] && basename "$d" && break; done' 2>/dev/null | tr -d '\r')
echo "phy device: ${PHY:-not found}"
[ -z "$PHY" ] && { fail "no ad9361-phy iio device"; summary; exit 1; }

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

if [[ "$RUN_BITEXACT" == "1" ]]; then
  if python3 "$(dirname "$0")/tc-hw-04-bitexact.py" --board-ip "$BOARD_IP" "$@"; then
    pass "tc-hw-04-bitexact.py (>10^8 bits, 0 errors)"
  else
    fail "tc-hw-04-bitexact.py (>10^8 bits)"
  fi
else
  echo "NOTE: for the full >10^8-bit PRBS capture/compare run:"
  echo "      python3 $(dirname "$0")/tc-hw-04-bitexact.py --board-ip $BOARD_IP"
fi
summary
