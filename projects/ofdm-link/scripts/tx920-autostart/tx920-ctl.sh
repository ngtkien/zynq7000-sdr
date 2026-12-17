#!/bin/sh
# Runtime helper for the autonomous 920 MHz TX node (PlutoSky .201).
set -eu

RAM_DIR="/tmp/tx920"
PID_WRAP="/var/run/tx920-autostart.pid"
PID_DAEMON="/var/run/tx920-daemon.pid"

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

cmd_status() {
  wrap_pid=$(cat "$PID_WRAP" 2>/dev/null || true)
  daemon_pid=$(cat "$PID_DAEMON" 2>/dev/null || true)
  wrap_alive="no"
  daemon_alive="no"
  [ -n "$wrap_pid" ] && kill -0 "$wrap_pid" 2>/dev/null && wrap_alive="yes"
  [ -n "$daemon_pid" ] && kill -0 "$daemon_pid" 2>/dev/null && daemon_alive="yes"

  phy=$(find_ad9361_phy || true)
  ver=$(devmem 0x43C00004 32 2>/dev/null || echo n/a)
  ctrl=$(devmem 0x43C0000C 32 2>/dev/null || echo n/a)
  tx_st=$(devmem 0x43C00098 32 2>/dev/null || echo 0x0)
  tx_st_dec=$(( tx_st ))
  pkt_done=$(( (tx_st_dec >> 16) & 65535 ))
  afull=$(( (tx_st_dec >> 1) & 1 ))
  busy=$(( tx_st_dec & 1 ))
  dds0=$(devmem 0x79024418 32 2>/dev/null || echo n/a)
  dds1=$(devmem 0x79024458 32 2>/dev/null || echo n/a)
  sd_mnt=$(mount | grep mmcblk0 || true)

  echo "wrap_pid=$wrap_pid alive=$wrap_alive | daemon_pid=$daemon_pid alive=$daemon_alive"
  echo "fpga_ver=$ver ctrl=$ctrl tx_st=$tx_st pkt_done=$pkt_done busy=$busy afull=$afull dds=($dds0,$dds1)"
  if [ -n "$phy" ]; then
    echo "tx_lo=$(cat "$phy/out_altvoltage1_TX_LO_frequency" 2>/dev/null || echo n/a) fs=$(cat "$phy/out_voltage_sampling_frequency" 2>/dev/null || echo n/a) bw=$(cat "$phy/out_voltage_rf_bandwidth" 2>/dev/null || echo n/a)"
    echo "tx0_gain=$(cat "$phy/out_voltage0_hardwaregain" 2>/dev/null || echo n/a) tx1_gain=$(cat "$phy/out_voltage1_hardwaregain" 2>/dev/null || echo n/a) ensm=$(cat "$phy/ensm_mode" 2>/dev/null || echo n/a)"
  fi
  echo "sd_mounted=${sd_mnt:-no}"
}

cmd_stop() {
  wrap_pid=$(cat "$PID_WRAP" 2>/dev/null || true)
  [ -n "$wrap_pid" ] && kill -TERM "$wrap_pid" 2>/dev/null || true
  sleep 0.5
  killall -INT pluto_ofdm_tx_daemon 2>/dev/null || true
  sleep 0.2
  killall -9 pluto_ofdm_tx_daemon 2>/dev/null || true
  rm -f "$PID_WRAP" "$PID_DAEMON"
  echo "Stopped tx920 autostart."
}

cmd_start() {
  cmd_stop >/dev/null 2>&1 || true
  if [ -x "$RAM_DIR/tx920-start.sh" ]; then
    "$RAM_DIR/tx920-start.sh" </dev/null >/tmp/autostart-920.log 2>&1 &
    echo "Started $RAM_DIR/tx920-start.sh in background."
  elif [ -f /mnt/jffs2/autorun.sh ]; then
    /etc/init.d/S98autostart start
    echo "Triggered /etc/init.d/S98autostart start."
  else
    echo "ERROR: neither $RAM_DIR/tx920-start.sh nor /mnt/jffs2/autorun.sh exists" >&2
    exit 1
  fi
}

cmd_set_atten() {
  att="${1:?usage: tx920-ctl.sh set-atten <dB>}"
  att=$(printf '%s' "$att" | sed 's/^-//')
  phy=$(find_ad9361_phy) || { echo "ERROR: ad9361-phy not found" >&2; exit 1; }
  printf -- '-%s\n' "$att" > "$phy/out_voltage0_hardwaregain"
  echo "tx0_hardwaregain=$(cat "$phy/out_voltage0_hardwaregain")"
}

case "${1:-status}" in
  status)    cmd_status ;;
  stop)      cmd_stop ;;
  start)     cmd_start ;;
  set-atten) shift; cmd_set_atten "$@" ;;
  *)
    echo "Usage: $0 {status|stop|start|set-atten <dB>}" >&2
    exit 2
    ;;
esac
