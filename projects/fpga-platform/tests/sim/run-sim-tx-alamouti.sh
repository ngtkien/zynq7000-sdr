#!/usr/bin/env bash
set -euo pipefail
sim=$(cd "$(dirname "$0")" && pwd)
base=$(cd "$sim/../.." && pwd)
root=$(cd "$base/../.." && pwd)
work="$root/output/fpga-platform/sim_tx_alamouti"
source "$base/scripts/vivado-env.sh"
fpga_platform_prepare_vivado
mkdir -p "$work"
cd "$root/projects/ofdm-link/sim/octave"
flatpak run --filesystem="$root" org.octave.Octave --no-gui --quiet \
  --eval "addpath('$sim'); gen_tx_alamouti('$work/vectors.txt')"
cd "$work"
xvlog --sv "$base/rtl/ofdm_phy/ofdm_fft_sdf.v" "$base/rtl/ofdm_phy/ofdm_tx_modulator.v" \
  "$base/rtl/ofdm_mimo/ofdm_tx_alamouti.v" "$sim/tb_tx_alamouti.sv"
xelab --debug off tb_tx_alamouti -s tx_pair
xsim tx_pair -runall | tee result.log
grep -q '^PASS: Alamouti TX 9/9' result.log
xvlog --sv "$base/rtl/ofdm_phy/ofdm_async_fifo.v" "$base/rtl/user_slot/dfe_tx_cfr_ramp.v" \
  "$base/rtl/ofdm_mimo/ofdm_tx_pair_dac.v" "$base/rtl/ofdm_mimo/ofdm_tx_mimo.v" "$sim/tb_tx_pair_dac.sv"
xelab --debug off tb_tx_pair_dac -s tx_dac
python3 -B "$sim/check_tx_mimo.py" --prepare
xsim tx_dac -runall | tee dac.log
grep -q '^PASS: paired DAC' dac.log
python3 -B "$sim/check_tx_mimo.py"
xvlog --sv "$base/rtl/ofdm_mimo/user_slot_ofdm_tx_mimo.v" "$sim/tb_tx_mimo_slot.sv"
xelab --debug off tb_tx_mimo_slot -s tx_slot
xsim tx_slot -runall | tee slot.log
grep -q '^PASS: TX slot' slot.log
head -n 31376 dac.txt > expected-slot.txt
cmp expected-slot.txt slot.txt
