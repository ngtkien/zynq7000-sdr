#!/bin/sh
# Standalone 920 MHz OFDM video TX launcher (runs entirely from RAM in /tmp/tx920).
set -eu

RAM_DIR="/tmp/tx920"
CONF_FILE="$RAM_DIR/tx920.conf"
PID_WRAP="/var/run/tx920-autostart.pid"
PID_DAEMON="/var/run/tx920-daemon.pid"
FW_BIN="/lib/firmware/fpga_plutosky_7020_ofdm_trx_siso.bit.bin"

# Defaults if omitted in tx920.conf
ENABLED=0
MODE=olrv
FREQ_HZ=920000000
SAMPLE_RATE_HZ=2500000
RF_BW_HZ=3000000
TX_ATTEN_DB=15
TX2_ATTEN_DB=89.75
RATE_MBPS=6
GAP_SMP=128
PACING_US=16103
POLAR_CFR=1
POLAR_CLIP_THRESH=0x00004800

if [ -f "$CONF_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONF_FILE"
fi

if [ "$ENABLED" != "1" ]; then
  echo "[tx920-start] ENABLED=$ENABLED; autostart disabled."
  exit 0
fi

if [ "$MODE" = olrv ] && [ ! -s "$RAM_DIR/olrv_920_720p.bin" ]; then
  echo "[tx920-start] Missing video clip" >&2
  exit 1
fi

# Stop any previous supervisor or TX daemon before taking over.
if [ -f "$PID_WRAP" ]; then
  old_wrap=$(cat "$PID_WRAP" 2>/dev/null || true)
  if [ -n "$old_wrap" ] && [ "$old_wrap" != "$$" ]; then
    kill "$old_wrap" 2>/dev/null || true
    sleep 0.2
    kill -9 "$old_wrap" 2>/dev/null || true
  fi
fi
killall -INT pluto_ofdm_tx_daemon 2>/dev/null || true
sleep 0.2
killall -9 pluto_ofdm_tx_daemon 2>/dev/null || true
rm -f "$PID_DAEMON"

mkdir -p /var/run
echo "$$" > "$PID_WRAP"

find_ad9361_phy() {
  for d in /sys/bus/iio/devices/iio:device*; do
    [ -d "$d" ] || continue
    if [ "$(cat "$d/name" 2>/dev/null || true)" = "ad9361-phy" ]; then
      printf '%s' "$d"
      return 0
    fi
  done
  return 1
}

echo "[tx920-start] Waiting for ad9361-phy..."
PHY=""
i=0
while [ "$i" -lt 30 ]; do
  PHY=$(find_ad9361_phy || true)
  [ -n "$PHY" ] && break
  i=$((i + 1))
  sleep 0.5
done
[ -n "$PHY" ] || { echo "[tx920-start] ERROR: ad9361-phy not found"; exit 1; }

need_load=1
if [ -e /dev/uio0 ] || [ -f /var/run/sdr-node-profile ]; then
  cur_magic=$(devmem 0x43C00000 32 2>/dev/null || true)
  cur_ver=$(devmem 0x43C00004 32 2>/dev/null || true)
  if [ "$cur_magic" = "0x44464531" ] && [ "$cur_ver" = "0x00050002" ]; then
    need_load=0
  fi
fi

if [ "$need_load" -eq 1 ]; then
  [ -f "$FW_BIN" ] || { echo "[tx920-start] ERROR: missing $FW_BIN"; exit 1; }
  echo "[tx920-start] Loading FPGA ofdm_trx_siso..."
  "$RAM_DIR/sdr-node-ctl" load-fpga "$FW_BIN" --expected-board plutosky_7020 --part 7z020clg400
fi

cur_magic=$(devmem 0x43C00000 32 2>/dev/null || true)
cur_ver=$(devmem 0x43C00004 32 2>/dev/null || true)
if [ "$cur_magic" != "0x44464531" ] || [ "$cur_ver" != "0x00050002" ]; then
  echo "[tx920-start] ERROR: unexpected FPGA slot magic=$cur_magic ver=$cur_ver"
  exit 1
fi
echo "[tx920-start] FPGA verified: magic=$cur_magic ver=$cur_ver"

PHY=$(find_ad9361_phy || true)
[ -n "$PHY" ] || { echo "[tx920-start] ERROR: ad9361-phy missing after FPGA load"; exit 1; }

echo "[tx920-start] Configuring AD9361 at $PHY..."
printf '0\n' > "$PHY/in_voltage_filter_fir_en" 2>/dev/null || true
printf '0\n' > "$PHY/out_voltage_filter_fir_en" 2>/dev/null || true
printf '%s\n' "$SAMPLE_RATE_HZ" > "$PHY/in_voltage_sampling_frequency"
printf '%s\n' "$SAMPLE_RATE_HZ" > "$PHY/out_voltage_sampling_frequency"
printf '%s\n' "$RF_BW_HZ" > "$PHY/in_voltage_rf_bandwidth"
printf '%s\n' "$RF_BW_HZ" > "$PHY/out_voltage_rf_bandwidth"
printf '%s\n' "$FREQ_HZ" > "$PHY/out_altvoltage0_RX_LO_frequency"
printf '%s\n' "$FREQ_HZ" > "$PHY/out_altvoltage1_TX_LO_frequency"

atten_tx1=$(printf '%s' "$TX_ATTEN_DB" | sed 's/^-//')
atten_tx2=$(printf '%s' "$TX2_ATTEN_DB" | sed 's/^-//')
printf -- '-%s\n' "$atten_tx1" > "$PHY/out_voltage0_hardwaregain"
[ -e "$PHY/out_voltage1_hardwaregain" ] && printf -- '-%s\n' "$atten_tx2" > "$PHY/out_voltage1_hardwaregain"
printf 'fdd\n' > "$PHY/ensm_mode"

# Apply OFDM TX CSRs and Polar CFR, then route DAC_DDS_SEL=2 AFTER AD9361 rate/LO updates.
if [ "$POLAR_CFR" = "1" ]; then
  devmem 0x43C0000C 32 0x00000289 >/dev/null
  devmem 0x43C00010 32 "$POLAR_CLIP_THRESH" >/dev/null
else
  devmem 0x43C0000C 32 0x00000083 >/dev/null
  devmem 0x43C00010 32 0x00007FF0 >/dev/null
fi
devmem 0x43C00050 32 0x00001901 >/dev/null
devmem 0x43C00018 32 0x00000001 >/dev/null
devmem 0x79024418 32 2 >/dev/null
devmem 0x79024458 32 2 >/dev/null

echo "[tx920-start] RF ready: tx_lo=$(cat "$PHY/out_altvoltage1_TX_LO_frequency") fs=$(cat "$PHY/out_voltage_sampling_frequency") bw=$(cat "$PHY/out_voltage_rf_bandwidth") tx0=$(cat "$PHY/out_voltage0_hardwaregain") tx1=$(cat "$PHY/out_voltage1_hardwaregain" 2>/dev/null || echo n/a)"
echo "[tx920-start] DAC_DDS_SEL: ch0=$(devmem 0x79024418 32) ch1=$(devmem 0x79024458 32)"

DAEMON_PID=""
STOP_REQ=0

cleanup() {
  STOP_REQ=1
  if [ -n "$DAEMON_PID" ]; then
    kill -INT "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -f "$PID_DAEMON" "$PID_WRAP"
  if [ -n "$PHY" ] && [ -w "$PHY/out_voltage0_hardwaregain" ]; then
    printf -- '-89.75\n' > "$PHY/out_voltage0_hardwaregain" 2>/dev/null || true
  fi
  echo "[tx920-start] Stopped cleanly."
  exit 0
}
trap cleanup INT TERM

while [ "$STOP_REQ" -eq 0 ]; do
  # Re-assert DAC_DDS_SEL=2 in case an external tool touched AD9361 rate.
  devmem 0x79024418 32 2 >/dev/null
  devmem 0x79024458 32 2 >/dev/null

  if [ "$MODE" = "olrv" ] && [ -f "$RAM_DIR/olrv_920_720p.bin" ]; then
    echo "[tx920-start] Launching OLRV loop daemon (rate=${RATE_MBPS} gap_smp=${GAP_SMP} gap_us=${PACING_US})"
    "$RAM_DIR/pluto_ofdm_tx_daemon" \
      --loop-olrv "$RAM_DIR/olrv_920_720p.bin" \
      --rate "$RATE_MBPS" \
      --gap-smp "$GAP_SMP" \
      --gap-us "$PACING_US" >/tmp/tx920-daemon.json 2>>/tmp/tx920-daemon.err &
  else
    echo "[tx920-start] Launching bench frame loop daemon (rate=${RATE_MBPS} gap_smp=${GAP_SMP} gap_us=${PACING_US})"
    "$RAM_DIR/pluto_ofdm_tx_daemon" \
      --bench-frames 1000000 \
      --bench-len 1148 \
      --rate "$RATE_MBPS" \
      --gap-smp "$GAP_SMP" \
      --gap-us "$PACING_US" >/tmp/tx920-daemon.json 2>>/tmp/tx920-daemon.err &
  fi
  DAEMON_PID=$!
  echo "$DAEMON_PID" > "$PID_DAEMON"
  rc=0
  wait "$DAEMON_PID" || rc=$?
  DAEMON_PID=""
  rm -f "$PID_DAEMON"
  [ "$STOP_REQ" -eq 1 ] && break
  echo "[tx920-start] Daemon exited (rc=$rc); restarting in 1s..."
  sleep 1
done
