#!/usr/bin/env bash
# TC-HW-01 boot + PS health. Gates everything else in tier 3.
set -u; PASSCOUNT=0; FAILCOUNT=0
. "$(dirname "$0")/../lib/board.sh"

echo "== TC-HW-01 boot/PS health against $BOARD_IP"
check "board reachable over ssh"            "true"
check "kernel running (uname)"              "uname -a"
check "no kernel oops/panic in dmesg"       "! dmesg | grep -iE 'oops|panic|BUG:'"
check "ethernet interface has carrier"      "grep -q 1 /sys/class/net/eth0/carrier"
check "PL clock region accessible (devmem ad9361 reg)" \
      "devmem 0x79020000 32 >/dev/null 2>&1 || devmem 0x79020000 >/dev/null 2>&1"
echo "dmesg tail for review:"; bsh "dmesg | tail -5" 2>/dev/null | sed 's/^/  /'
summary
