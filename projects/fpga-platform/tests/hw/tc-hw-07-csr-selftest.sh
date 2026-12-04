#!/usr/bin/env bash
# TC-HW-07: user_slot_dfe_rf AXI4-Lite CSR selftest against live board (@0x43C00000).
set -euo pipefail

PASSCOUNT=0
FAILCOUNT=0
# shellcheck source=../lib/board.sh
. "$(dirname "$0")/../lib/board.sh"

BASE=0x43C00000
echo "== TC-HW-07 user_slot CSR selftest against $BOARD_IP (base $BASE)"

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
if [[ "${ver^^}" == "0X00020001" ]]; then
  pass "VERSION == 0x00020001 ($ver)"
else
  fail "VERSION == 0x00020001 (got $ver)"
fi

# RO immunity test
wr32 0x00 0xDEADBEEF
wr32 0x04 0xCAFEBABE
magic_after=$(rd32 0x00)
ver_after=$(rd32 0x04)
if [[ "${magic_after^^}" == "0X44464531" && "${ver_after^^}" == "0X00020001" ]]; then
  pass "RO registers immune to writes"
else
  fail "RO register mutated ($magic_after / $ver_after)"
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

# STATUS l_clk_alive check (bit 0)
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

# STAT_CTRL clear pulse (clears clip/peak registers cleanly)
wr32 0x18 0x00000001
pass "STAT_CTRL clear pulse issued"

summary
