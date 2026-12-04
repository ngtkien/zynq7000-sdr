#!/usr/bin/env bash
# TC-HW-03: AD9361 LVDS digital interface timing analysis + hardware PN9 PRBS check
# at 30.72 MSPS and 61.44 MSPS (2R2T LVDS, up to 245.76 MHz DDR l_clk).
set -euo pipefail

PASSCOUNT=0
FAILCOUNT=0
# shellcheck source=../lib/board.sh
. "$(dirname "$0")/../lib/board.sh"

mkdir -p "$(dirname "$0")/../../../../output/fpga-platform/plutosky_7020-bypass/release"

echo "== TC-HW-03 PRBS & timing eye scan against $BOARD_IP"

PHY_DEV=$(bsh "for d in /sys/bus/iio/devices/iio:device*; do [ \"\$(cat \$d/name 2>/dev/null)\" = ad9361-phy ] && basename \$d && break; done" | tr -d '\r')
ADC_DEV=$(bsh "for d in /sys/bus/iio/devices/iio:device*; do [ \"\$(cat \$d/name 2>/dev/null)\" = cf-ad9361-lpc ] && basename \$d && break; done" | tr -d '\r')

if [[ -z "$PHY_DEV" || -z "$ADC_DEV" ]]; then
  echo "FAIL: could not locate ad9361-phy ($PHY_DEV) or cf-ad9361-lpc ($ADC_DEV)"
  exit 1
fi

PHY_SYS="/sys/bus/iio/devices/$PHY_DEV"
PHY_DBG="/sys/kernel/debug/iio/$PHY_DEV"
ADC_DBG="/sys/kernel/debug/iio/$ADC_DEV"

ORIG_RATE=$(bsh "cat $PHY_SYS/in_voltage_sampling_frequency" | tr -d '\r')
echo "devices: phy=$PHY_DEV adc=$ADC_DEV orig_rate=${ORIG_RATE} Hz"

cleanup() {
  bsh "echo 0 > $PHY_DBG/bist_prbs 2>/dev/null || true; echo $ORIG_RATE > $PHY_SYS/in_voltage_sampling_frequency 2>/dev/null || true" >/dev/null 2>&1 || true
  fpga_ssh_cleanup
}
trap cleanup EXIT

run_rate_check() {
  local rate="$1"
  local min_width="$2"
  echo "--- Rate: ${rate} Hz ---"
  if ! bsh "echo $rate > $PHY_SYS/in_voltage_sampling_frequency" >/dev/null 2>&1; then
    # Disable FIR if an earlier GNU Radio run left a rate-incompatible decimation active.
    bsh "echo 0 > $PHY_SYS/in_out_voltage_filter_fir_en 2>/dev/null || true; echo $rate > $PHY_SYS/in_voltage_sampling_frequency" >/dev/null 2>&1 || {
      fail "set sampling_frequency=${rate} Hz"
      return
    }
  fi
  local actual_rate
  actual_rate=$(bsh "cat $PHY_SYS/in_voltage_sampling_frequency" | tr -d '\r')
  pass "sampling_frequency set to ${actual_rate} Hz"

  # 1) ADI 16x16 clock/data delay timing analysis matrix
  local matrix
  matrix=$(bsh "echo 1 > $PHY_DBG/bist_timing_analysis && cat $PHY_DBG/bist_timing_analysis" | tr -d '\r')
  printf '%s\n' "$matrix"

  local stats
  stats=$(python3 - "$matrix" <<'PY'
import re, sys
rows = []
for line in sys.argv[1].splitlines():
    m = re.match(r'^[0-9a-fA-F]:(.*)$', line.strip())
    if m:
        cells = m.group(1).split()
        best = cur = 0
        for c in cells:
            if c == 'o':
                cur += 1
                best = max(best, cur)
            else:
                cur = 0
        rows.append((len(cells), sum(1 for c in cells if c == 'o'), best))
if not rows:
    print("0 0 0 0")
else:
    total = sum(r[0] for r in rows)
    passed = sum(r[1] for r in rows)
    min_run = min(r[2] for r in rows)
    max_run = max(r[2] for r in rows)
    print(f"{passed} {total} {min_run} {max_run}")
PY
)
  read -r pass_cells total_cells min_run max_run <<<"$stats"
  echo "eye summary @ ${rate} Hz: pass_cells=${pass_cells}/${total_cells}, min_row_contiguous_o=${min_run}/16, max_row_contiguous_o=${max_run}/16"
  if [[ "$max_run" -ge "$min_width" ]]; then
    pass "timing eye @ ${rate} Hz max contiguous window ${max_run}/16 >= ${min_width}"
  else
    fail "timing eye @ ${rate} Hz max contiguous window ${max_run}/16 < ${min_width}"
  fi

  # 2) Hardware PN9 PRBS check (AD9361 bist_prbs=2 -> PN9 injected to cf_axi_adc checker)
  local prbs_out
  prbs_out=$(bsh "echo 2 > $PHY_DBG/bist_prbs && cat $ADC_DBG/pseudorandom_err_check >/dev/null && sleep 0.5 && cat $ADC_DBG/pseudorandom_err_check && echo 0 > $PHY_DBG/bist_prbs" | tr -d '\r')
  printf '%s\n' "$prbs_out"
  if printf '%s\n' "$prbs_out" | grep -q "In Sync : OK" \
     && ! printf '%s\n' "$prbs_out" | grep -qE "Out of Sync|PN Error"; then
    pass "hardware PN9 PRBS @ ${rate} Hz (all channels In Sync : OK)"
  else
    fail "hardware PN9 PRBS @ ${rate} Hz"
  fi
}

run_rate_check 30720000 8
run_rate_check 61440000 4

summary
