#!/usr/bin/env bash
# TC-HW-05 DMA streaming smoke/soak. Default 5 min smoke; SOAK_MINUTES=240 for release gate.
set -u; PASSCOUNT=0; FAILCOUNT=0
. "$(dirname "$0")/../lib/board.sh"
MINUTES=${SOAK_MINUTES:-5}

echo "== TC-HW-05 DMA ${MINUTES}-minute streaming test against $BOARD_IP"
check "no existing dma errors in dmesg"     "! dmesg | grep -iE 'dmatest|dma.*(error|fail)'"
echo "streaming for ${MINUTES} min (iio_readdev continuous capture in background)..."
END=$(( $(date +%s) + MINUTES*60 ))
while [ "$(date +%s)" -lt "$END" ]; do
  bsh "timeout 25 iio_readdev -b 65536 cf-ad9361-lpc 2>/dev/null | head -c 1048576 > /dev/null" 2>/dev/null
  sleep 5
done
check "no overflow/underrun during run"     "! dmesg | grep -iE 'overflow|underrun'"
check "no kernel warnings during run"       "! dmesg | grep -iE 'WARNING|oops' | grep -v 'grep'"
summary
