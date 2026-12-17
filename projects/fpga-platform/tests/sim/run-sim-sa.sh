#!/usr/bin/env bash
# Tier-1 RTL simulation for the sa_fft slots (4096-pt TC-SA-01..07, 8192-pt TC-SA-08).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
SA_DIR="$ROOT/projects/fpga-platform/rtl/sa_fft"
OFDM_DIR="$ROOT/projects/fpga-platform/rtl/ofdm_phy"
SIM_DIR="$ROOT/projects/fpga-platform/tests/sim"
WORK_DIR="$ROOT/output/fpga-platform/sim-sa"

# shellcheck source=../../scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado
command -v xvlog >/dev/null 2>&1 || { echo "ERROR: xvlog not found in PATH" >&2; exit 1; }

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "== TC-SA-01: compiling Verilog/SystemVerilog with xvlog =="
xvlog --sv -i "$SA_DIR" \
  "$OFDM_DIR/ofdm_async_fifo.v" \
  "$OFDM_DIR/ofdm_fft_sdf.v" \
  "$SA_DIR/sa_nco_mixer.v" \
  "$SA_DIR/sa_cic_decim.v" \
  "$SA_DIR/sa_window.v" \
  "$SA_DIR/sa_fft_engine.v" \
  "$SA_DIR/sa_zerospan.v" \
  "$SA_DIR/sa_csr.v" \
  "$SA_DIR/user_slot_sa_fft.v" \
  "$SA_DIR/user_slot_sa_fft8k.v" \
  "$SIM_DIR/tb_user_slot_sa_fft.sv" \
  "$SIM_DIR/tb_user_slot_sa_fft8k.sv"

echo "== Elaborating tb_user_slot_sa_fft =="
xelab --debug off --timescale 1ns/1ps tb_user_slot_sa_fft -s tb_user_slot_sa_fft_snap

echo "== Running xsim =="
xsim tb_user_slot_sa_fft_snap -runall | tee "$WORK_DIR/xsim.log"

grep -q "PASS: TC-SA-01..07 ALL GATES PASSED" "$WORK_DIR/xsim.log"

echo "== Elaborating tb_user_slot_sa_fft8k =="
xelab --debug off --timescale 1ns/1ps tb_user_slot_sa_fft8k -s tb_user_slot_sa_fft8k_snap
echo "== Running xsim (8192-point variant) =="
xsim tb_user_slot_sa_fft8k_snap -runall | tee "$WORK_DIR/xsim8k.log"
grep -q "PASS: TC-SA-08 8192-point FFT" "$WORK_DIR/xsim8k.log"
echo "== PASS: sa_fft Tier-1 RTL simulation complete =="
