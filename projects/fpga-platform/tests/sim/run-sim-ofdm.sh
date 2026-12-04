#!/usr/bin/env bash
# Tier-1 RTL simulation for user_slot_ofdm_phy (TC-OFDM-SIM-01..17) using Vivado xsim
# plus Octave test-vector generation and Python IEEE 802.11 FCS decode check.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
DFE_RTL_DIR="$ROOT/projects/fpga-platform/rtl/user_slot"
OFDM_RTL_DIR="$ROOT/projects/fpga-platform/rtl/ofdm_phy"
SIM_DIR="$ROOT/projects/fpga-platform/tests/sim"
OCTAVE_DIR="$ROOT/projects/ofdm-link/sim/octave"
REFDEC_DIR="$ROOT/projects/ofdm-link/sim/refdec"
WORK_DIR="$ROOT/output/fpga-platform/sim_ofdm"
TV_DIR="${OFDM_PHY_TV_DIR:-$ROOT/output/ofdm_phy_tv}"

# shellcheck source=../../scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado
command -v xvlog >/dev/null 2>&1 || { echo "ERROR: xvlog not found in PATH" >&2; exit 1; }
command -v flatpak >/dev/null 2>&1 || { echo "ERROR: flatpak not found in PATH" >&2; exit 1; }

echo "== Step 1: Generating Octave golden test vectors in $TV_DIR =="
mkdir -p "$TV_DIR"
(
  cd "$OCTAVE_DIR"
  flatpak run --filesystem="$ROOT" --filesystem="$TV_DIR" org.octave.Octave --no-gui --quiet \
    --eval "gen_ofdm_phy_tv('$TV_DIR')"
)

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "== Step 2: Compiling user_slot_ofdm_phy RTL + testbench with xvlog =="
xvlog --sv \
  "$DFE_RTL_DIR/dfe_dc_blocker.v" \
  "$DFE_RTL_DIR/dfe_iq_comp.v" \
  "$DFE_RTL_DIR/dfe_tx_cfr_ramp.v" \
  "$DFE_RTL_DIR/dfe_pwr_meter.v" \
  "$OFDM_RTL_DIR/ofdm_async_fifo.v" \
  "$OFDM_RTL_DIR/ofdm_stf_sync.v" \
  "$OFDM_RTL_DIR/ofdm_cordic20.v" \
  "$OFDM_RTL_DIR/ofdm_lts_corr.v" \
  "$OFDM_RTL_DIR/ofdm_fft_sdf.v" \
  "$OFDM_RTL_DIR/ofdm_chan_eq.v" \
  "$OFDM_RTL_DIR/ofdm_demap_deint.v" \
  "$OFDM_RTL_DIR/ofdm_viterbi_k7.v" \
  "$OFDM_RTL_DIR/ofdm_descram_fcs.v" \
  "$OFDM_RTL_DIR/ofdm_rx_decoder.v" \
  "$OFDM_RTL_DIR/ofdm_frame_gate.v" \
  "$OFDM_RTL_DIR/ofdm_phy_csr.v" \
  "$OFDM_RTL_DIR/user_slot_ofdm_phy.v" \
  "$SIM_DIR/tb_user_slot_ofdm_phy.sv"

echo "== Step 3: Elaborating tb_user_slot_ofdm_phy =="
xelab --debug off --timescale 1ns/1ps tb_user_slot_ofdm_phy -s tb_user_slot_ofdm_phy_snap

echo "== Step 4: Running xsim (TC-OFDM-SIM-01..17) =="
xsim tb_user_slot_ofdm_phy_snap -testplusarg "TV_DIR=$TV_DIR" -runall | tee "$WORK_DIR/xsim_ofdm.log"

grep -q "PASS: TC-OFDM-SIM-01..17 ALL GATES PASSED" "$WORK_DIR/xsim_ofdm.log"

echo "== Step 5: Python IEEE 802.11 FCS decode on gated simulation dumps =="
python3 - "$TV_DIR" "$REFDEC_DIR" <<'PY'
import sys
from pathlib import Path
import numpy as np

tv_dir = Path(sys.argv[1])
refdec_dir = Path(sys.argv[2])
sys.path.insert(0, str(refdec_dir))
from validate_frames import find_packets, decode_full_frame

def load_hex_iq(path):
    vals = []
    for line in path.read_text().splitlines():
        s = line.strip()
        if not s:
            continue
        w = int(s, 16)
        i = (w >> 16) & 0xFFFF
        q = w & 0xFFFF
        if i & 0x8000:
            i -= 0x10000
        if q & 0x8000:
            q -= 0x10000
        vals.append(i + 1j * q)
    # Prepend 64 zero samples so find_packets finds start >= 0 even with pre_ltf=160
    return np.concatenate([np.zeros(64, dtype=complex), np.array(vals, dtype=complex)])

for fname, expect_rate, expect_min_len in (
    ('dump_stim1_gated.hex', 24, 138),
    ('dump_stim2_gated.hex', 24, 40),
):
    p = tv_dir / fname
    if not p.is_file():
        raise SystemExit(f'FAIL: missing gated IQ dump {p}')
    iq = load_hex_iq(p)
    starts = find_packets(iq)
    decoded = None
    for st, _sc in starts[:8]:
        r = decode_full_frame(iq, st)
        if r and r.get('service_ok') and r.get('fcs_ok') and r.get('rate') == expect_rate:
            decoded = r
            break
    if decoded is None:
        raise SystemExit(f'FAIL: {fname} did not decode with service_ok+fcs_ok at {expect_rate} Mbps (starts={starts[:4]})')
    if decoded['len'] < expect_min_len:
        raise SystemExit(f'FAIL: {fname} unexpected PSDU length {decoded["len"]} < {expect_min_len}')
    print(f'PASS: {fname} decoded rate={decoded["rate"]} Mbps len={decoded["len"]} service_ok=True fcs_ok=True')
PY

echo "== PASS: Phase C2 OFDM PHY RTL simulation (17/17) & FCS decode complete =="
