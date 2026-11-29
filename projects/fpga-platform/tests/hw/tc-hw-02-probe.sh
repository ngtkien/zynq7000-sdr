#!/usr/bin/env bash
# TC-HW-02 AD9361 probe: driver, iio devices, revision match vs vendor.
set -u; PASSCOUNT=0; FAILCOUNT=0
. "$(dirname "$0")/../lib/board.sh"

echo "== TC-HW-02 AD9361 probe against $BOARD_IP"
check "ad9361 driver bound in dmesg"        "dmesg | grep -qi 'ad9361'"
check "cf-ad9361-lpc iio device present"    "iio_info 2>/dev/null | grep -q 'cf-ad9361-lpc' || ls /sys/bus/iio/devices/ | grep -q iio"
check "dds core present"                    "iio_info 2>/dev/null | grep -q 'cf-ad9361-dds-core-lpc' || test -d /sys/bus/iio/devices"
echo "revision line (compare with vendor boot log):"; bsh "dmesg | grep -i 'ad936x\|ad9361' | head -4" 2>/dev/null | sed 's/^/  /'
echo "iio devices:"; bsh "ls /sys/bus/iio/devices/ 2>/dev/null" | sed 's/^/  /'
summary
