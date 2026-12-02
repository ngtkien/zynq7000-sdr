#!/usr/bin/env bash
# TC-HW-02 AD9361 probe: driver, iio devices, revision match vs vendor.
set -u; PASSCOUNT=0; FAILCOUNT=0
. "$(dirname "$0")/../lib/board.sh"

echo "== TC-HW-02 AD9361 probe against $BOARD_IP"
check "ad9361 driver bound in dmesg"        "dmesg | grep -qi 'ad9361'"
check "cf-ad9361-lpc iio device present"    "grep -q cf-ad9361-lpc /sys/bus/iio/devices/iio:device*/name"
check "dds core present"                    "grep -q cf-ad9361-dds-core-lpc /sys/bus/iio/devices/iio:device*/name"
check "bypass fingerprint DDS 9.02.b (or note vendor 9.01.b)" \
      "dmesg | grep -q 'cf_axi_dds.*9.02.b' || dmesg | grep -q 'cf_axi_dds.*9.01.b'"
echo "revision line (compare with vendor boot log):"; bsh "dmesg | grep -iE 'ad936x|ad9361|cf_axi_dds|writing fpga' | tail -6" 2>/dev/null | sed 's/^/  /'
echo "iio devices:"; bsh 'for d in /sys/bus/iio/devices/iio:device*; do printf "%s " "$d"; cat "$d/name"; done' | sed 's/^/  /'
summary
