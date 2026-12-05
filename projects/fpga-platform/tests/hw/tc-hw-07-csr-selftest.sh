#!/usr/bin/env bash
# TC-HW-07: user_slot AXI4-Lite CSR selftest against live board (@0x43C00000).
# Usage:
#   BOARD_IP=192.168.5.200 ./tc-hw-07-csr-selftest.sh [--profile auto|dfe_rf|ofdm_phy|ofdm_trx_siso|ofdm_rx_mimo] [--expected-version 0xHEX]
#   PROFILE=ofdm_phy BOARD_IP=192.168.5.200 ./tc-hw-07-csr-selftest.sh
set -euo pipefail

PASSCOUNT=0
FAILCOUNT=0

PROFILE=${PROFILE:-${FPGA_PLATFORM_PROFILE:-auto}}
EXPECTED_VERSION=${EXPECTED_VERSION:-}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      [[ $# -ge 2 ]] || { echo "missing argument for --profile" >&2; exit 2; }
      PROFILE=$2
      shift 2
      ;;
    --expected-version)
      [[ $# -ge 2 ]] || { echo "missing argument for --expected-version" >&2; exit 2; }
      EXPECTED_VERSION=$2
      shift 2
      ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

# shellcheck source=../lib/board.sh
. "$(dirname "$0")/../lib/board.sh"

BASE=0x43C00000
echo "== TC-HW-07 user_slot CSR selftest against $BOARD_IP (base $BASE, profile=$PROFILE)"

version_for_profile() {
  case "$1" in
    dfe_rf)        echo "0X00020101" ;;
    ofdm_phy)      echo "0X00040202" ;;
    ofdm_trx_siso) echo "0X00050002" ;;
    ofdm_rx_mimo)  echo "0X00050103" ;;
    *)             return 1 ;;
  esac
}

profile_for_version() {
  case "${1^^}" in
    0X00020101) echo "dfe_rf" ;;
    0X00040202) echo "ofdm_phy" ;;
    0X00050002) echo "ofdm_trx_siso" ;;
    0X00050103) echo "ofdm_rx_mimo" ;;
    *)          return 1 ;;
  esac
}

if [[ "$PROFILE" == "bypass" ]]; then
  echo "INFO: 'bypass' profile has no user_slot_0 CSR at $BASE — skipping CSR selftest." >&2
  exit 2
fi

if [[ -n "$EXPECTED_VERSION" ]]; then
  expected_ver=${EXPECTED_VERSION^^}
elif [[ "$PROFILE" != "auto" ]]; then
  expected_ver=$(version_for_profile "$PROFILE") || {
    echo "unknown profile '$PROFILE' (expected auto, dfe_rf, ofdm_phy, ofdm_trx_siso, or ofdm_rx_mimo)" >&2
    exit 2
  }
else
  expected_ver=""
fi

rd32() {
  local off=$1
  bsh "devmem $(printf '0x%08X' $((BASE + off)))" | tr -d '\r'
}

wr32() {
  local off=$1
  local val=$2
  bsh "devmem $(printf '0x%08X' $((BASE + off))) 32 $val"
}

magic=$(rd32 0x00)
if [[ "${magic^^}" == "0X44464531" ]]; then
  pass "MAGIC_ID == 0x44464531 ($magic)"
else
  fail "MAGIC_ID == 0x44464531 (got $magic)"
fi

ver=$(rd32 0x04)
detected_profile="$PROFILE"
if [[ -n "$expected_ver" ]]; then
  if [[ "${ver^^}" == "$expected_ver" ]]; then
    pass "VERSION == $expected_ver ($ver, profile=$PROFILE)"
  else
    fail "VERSION == $expected_ver for profile=$PROFILE (got $ver)"
  fi
else
  if detected_profile=$(profile_for_version "$ver"); then
    expected_ver=${ver^^}
    pass "VERSION == $ver (detected profile=$detected_profile)"
  else
    expected_ver="0X00020101_OR_0X00040202_OR_0X00050002_OR_0X00050103"
    fail "VERSION matches known profile (dfe_rf=0x00020101, ofdm_phy=0x00040202, ofdm_trx_siso=0x00050002, ofdm_rx_mimo=0x00050103; got $ver)"
  fi
fi

# RO immunity test
wr32 0x00 0xDEADBEEF
wr32 0x04 0xCAFEBABE
magic_after=$(rd32 0x00)
ver_after=$(rd32 0x04)
if [[ "${magic_after^^}" == "0X44464531" && "${ver_after^^}" == "${ver^^}" && "${ver^^}" == "$expected_ver" ]]; then
  pass "RO registers immune to writes"
else
  fail "RO register mutated or unexpected ($magic_after / $ver_after, expected 0x44464531 / $expected_ver)"
fi

# SCRATCH RW test
wr32 0x08 0xA55A1234
scratch_rd=$(rd32 0x08)
wr32 0x08 0x00000000
if [[ "${scratch_rd^^}" == "0XA55A1234" ]]; then
  pass "SCRATCH RW readback == 0xA55A1234"
else
  fail "SCRATCH RW readback (got $scratch_rd)"
fi

# CTRL default or safe readback
ctrl_rd=$(rd32 0x0C)
echo "info: CTRL=$ctrl_rd"

# STATUS l_clk_alive check (bit 0, self-clearing heartbeat watchdog)
status_rd=$(rd32 0x1C)
if (( (status_rd & 1) == 1 )); then
  pass "STATUS l_clk_alive=1 ($status_rd)"
else
  fail "STATUS l_clk_alive=0 ($status_rd)"
fi

# RX and TX sample counters advancing in l_clk domain
rx1=$(rd32 0x34)
tx1=$(rd32 0x38)
sleep 0.25
rx2=$(rd32 0x34)
tx2=$(rd32 0x38)
if (( rx2 != rx1 && tx2 != tx1 )); then
  pass "RX_SAMPLE_CNT ($rx1 -> $rx2) and TX_SAMPLE_CNT ($tx1 -> $tx2) advancing"
else
  fail "sample counters static (RX $rx1->$rx2, TX $tx1->$tx2)"
fi

# RX_IQ_GAIN_PHS (0x44) RW test & power telemetry reads (0x3C, 0x40)
orig_iq=$(rd32 0x44)
wr32 0x44 0x12345678
iq_rd=$(rd32 0x44)
wr32 0x44 "$orig_iq"
if [[ "${iq_rd^^}" == "0X12345678" ]]; then
  pass "RX_IQ_GAIN_PHS RW readback == 0x12345678"
else
  fail "RX_IQ_GAIN_PHS RW readback (got $iq_rd)"
fi
rx_pwr=$(rd32 0x3C)
tx_pwr=$(rd32 0x40)
echo "info: RX_PWR_AVG=$rx_pwr TX_PWR_AVG=$tx_pwr"

if [[ "$detected_profile" == "ofdm_phy" || "$detected_profile" == "ofdm_trx_siso" || "$detected_profile" == "ofdm_rx_mimo" ]]; then
  ofdm_ctrl=$(rd32 0x50)
  ofdm_status=$(rd32 0x5C)
  ofdm_fifo=$(rd32 0x84)
  ofdm_sfo=$(rd32 0x88)
  echo "info: OFDM_CTRL=$ofdm_ctrl OFDM_STATUS=$ofdm_status OFDM_PKT_FIFO_STATUS=$ofdm_fifo OFDM_SFO_STATUS=$ofdm_sfo"
  if [[ "$detected_profile" == "ofdm_trx_siso" ]]; then
    ofdm_tx_ctrl=$(rd32 0x90)
    ofdm_tx_len=$(rd32 0x94)
    ofdm_tx_status=$(rd32 0x98)
    echo "info: OFDM_TX_CTRL=$ofdm_tx_ctrl OFDM_TX_LEN=$ofdm_tx_len OFDM_TX_STATUS=$ofdm_tx_status"
  elif [[ "$detected_profile" == "ofdm_rx_mimo" ]]; then
    mimo_ctrl=$(rd32 0xA0)
    rx1_pwr=$(rd32 0xA4)
    mimo_snr=$(rd32 0xA8)
    rx1_iq=$(rd32 0xAC)
    rx1_iq_q=$(rd32 0xB0)
    echo "info: OFDM_MIMO_CTRL=$mimo_ctrl OFDM_RX1_PWR_AVG=$rx1_pwr OFDM_MIMO_SNR_STATUS=$mimo_snr RX1_IQ_GAIN_PHS=$rx1_iq RX1_IQ_GAIN_Q=$rx1_iq_q"
  fi
fi

# STAT_CTRL clear pulse (clears clip/peak registers cleanly)
wr32 0x18 0x00000001
pass "STAT_CTRL clear pulse issued"

summary
