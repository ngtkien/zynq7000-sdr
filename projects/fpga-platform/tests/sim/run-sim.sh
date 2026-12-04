#!/usr/bin/env bash
# Tier-1 RTL simulation for user_slot_dfe_rf (TC-SIM-01..05) using Vivado xsim.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
RTL_DIR="$ROOT/projects/fpga-platform/rtl/user_slot"
SIM_DIR="$ROOT/projects/fpga-platform/tests/sim"
WORK_DIR="$ROOT/output/fpga-platform/sim"

# shellcheck source=../../scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado
command -v xvlog >/dev/null 2>&1 || { echo "ERROR: xvlog not found in PATH" >&2; exit 1; }

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "== TC-SIM-01: compiling Verilog/SystemVerilog with xvlog =="
xvlog --sv \
  "$RTL_DIR/dfe_dc_blocker.v" \
  "$RTL_DIR/dfe_iq_comp.v" \
  "$RTL_DIR/dfe_tx_cfr_ramp.v" \
  "$RTL_DIR/dfe_pwr_meter.v" \
  "$RTL_DIR/user_slot_axi_csr.v" \
  "$RTL_DIR/user_slot_dfe_rf.v" \
  "$SIM_DIR/tb_user_slot_dfe_rf.sv"

echo "== Elaborating tb_user_slot_dfe_rf =="
xelab --debug off --timescale 1ns/1ps tb_user_slot_dfe_rf -s tb_user_slot_dfe_rf_snap

echo "== Running xsim =="
xsim tb_user_slot_dfe_rf_snap -runall | tee "$WORK_DIR/xsim.log"

grep -q "PASS: TC-SIM-01..08 ALL GATES PASSED" "$WORK_DIR/xsim.log"
echo "== PASS: Tier-1 RTL simulation complete =="
