#!/usr/bin/env bash
# Tier-1 RTL simulation for user_slot_ofdm_phy + user_slot_ofdm_trx_siso (TC-OFDM-SIM-01..24) using Vivado xsim
# plus Octave test-vector generation and Python/Octave external IEEE 802.11 + 256-QAM FCS decode check.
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
CONDUCTED_DIR="${OPENOFDM_CONDUCTED_DIR:-$ROOT/thirdparty/open-sdr/openofdm/testing_inputs/conducted}"
if [[ ! -d "$CONDUCTED_DIR" ]]; then
  COMMON_GIT=$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null || true)
  if [[ -n "$COMMON_GIT" ]]; then
    COMMON_ROOT=$(cd "$COMMON_GIT/.." 2>/dev/null && pwd || true)
    if [[ -d "$COMMON_ROOT/thirdparty/open-sdr/openofdm/testing_inputs/conducted" ]]; then
      CONDUCTED_DIR="$COMMON_ROOT/thirdparty/open-sdr/openofdm/testing_inputs/conducted"
    fi
  fi
fi
export OPENOFDM_CONDUCTED_DIR="$CONDUCTED_DIR"
(
  cd "$OCTAVE_DIR"
  flatpak run --filesystem="$ROOT" --filesystem="$TV_DIR" --filesystem="$CONDUCTED_DIR" \
    --env=OPENOFDM_CONDUCTED_DIR="$CONDUCTED_DIR" \
    org.octave.Octave --no-gui --quiet \
    --eval "gen_ofdm_phy_tv('$TV_DIR')"
  flatpak run --filesystem="$ROOT" --filesystem="$TV_DIR" org.octave.Octave --no-gui --quiet --eval "
    rng(20261206);
    q = qam256_research();
    body = uint8(mod((1:996) * 23 + 17, 256));
    fcs = double(crc32_80211(body));
    psdu = [body, uint8(mod(floor(fcs ./ [1, 256, 65536, 16777216]), 256))];
    [wf, ~] = q.tx(psdu, 93);
    pk = max(max(abs(real(wf))), max(abs(imag(wf))));
    wf12 = wf * (1400.0 / pk);
    stim = [4.0*(randn(1,128)+1i*randn(1,128)), wf12, 4.0*(randn(1,128)+1i*randn(1,128))];
    si = min(2047, max(-2048, round(real(stim))));
    sq = min(2047, max(-2048, round(imag(stim))));
    fh = fopen('$TV_DIR/stim_72m_1000b.mem', 'w');
    for k = 1:numel(si), fprintf(fh, '%04X%04X\n', mod(si(k),65536), mod(sq(k),65536)); end
    fclose(fh);
    fh = fopen('$TV_DIR/stim_72m_1000b_psdu.mem', 'w');
    for w = 0:249
      v = double(psdu(w*4+1)) + 256*double(psdu(w*4+2)) + 65536*double(psdu(w*4+3)) + 16777216*double(psdu(w*4+4));
      fprintf(fh, '%08X\n', v);
    end
    fclose(fh);
    ppm = 50e-6;
    wp_pad = [zeros(1, 64), wf, zeros(1, 160)];
    t_rx = (0:(numel(wp_pad) - 1)) * (1.0 + ppm);
    wf_sfo = interp1(0:(numel(wp_pad) - 1), wp_pad, t_rx, 'spline', 0);
    cfo_hz = 2.45e9 * ppm;
    wf_sfo = wf_sfo .* exp(1i * 2 * pi * (cfo_hz / 20e6) * (0:(numel(wf_sfo) - 1)));
    wf_sfo = wf_sfo(49 : 48 + numel(wf) + 96);
    pk2 = max(max(abs(real(wf_sfo))), max(abs(imag(wf_sfo))));
    wf_sfo12 = wf_sfo * (1400.0 / pk2);
    stim_sfo = [4.0*(randn(1,128)+1i*randn(1,128)), wf_sfo12, 4.0*(randn(1,144)+1i*randn(1,144))];
    si2 = min(2047, max(-2048, round(real(stim_sfo))));
    sq2 = min(2047, max(-2048, round(imag(stim_sfo))));
    fh = fopen('$TV_DIR/stim_72m_sfo_p50.mem', 'w');
    for k = 1:numel(si2), fprintf(fh, '%04X%04X\n', mod(si2(k),65536), mod(sq2(k),65536)); end
    fclose(fh);
    copyfile('$TV_DIR/stim_72m_1000b_psdu.mem', '$TV_DIR/stim_72m_sfo_p50_psdu.mem');
  "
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
  "$OFDM_RTL_DIR/ofdm_tx_modulator.v" \
  "$OFDM_RTL_DIR/user_slot_ofdm_phy.v" \
  "$OFDM_RTL_DIR/user_slot_ofdm_trx_siso.v" \
  "$SIM_DIR/tb_user_slot_ofdm_phy.sv"

echo "== Step 3: Elaborating tb_user_slot_ofdm_phy =="
xelab --debug off --timescale 1ns/1ps tb_user_slot_ofdm_phy -s tb_user_slot_ofdm_phy_snap

echo "== Step 4: Running xsim (TC-OFDM-SIM-01..24) =="
xsim tb_user_slot_ofdm_phy_snap -testplusarg "TV_DIR=$TV_DIR" -runall | tee "$WORK_DIR/xsim_ofdm.log"

grep -q "PASS: TC-OFDM-SIM-01..24 ALL GATES PASSED" "$WORK_DIR/xsim_ofdm.log"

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
    ('dump_tx_6m.hex', 6, 100),
    ('dump_tx_24m.hex', 24, 200),
    ('dump_tx_54m.hex', 54, 300),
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

echo "== Step 6: Octave qam256_research external decode & EVM check on HW TX 72 Mbps dump =="
(
  cd "$OCTAVE_DIR"
  flatpak run --filesystem="$ROOT" --filesystem="$TV_DIR" org.octave.Octave --no-gui --quiet --eval "
    fh = fopen('$TV_DIR/dump_tx_72m.hex', 'r');
    C = textscan(fh, '%s');
    fclose(fh);
    lines = C{1};
    iq = zeros(1, numel(lines));
    for k = 1:numel(lines)
      w = hex2dec(lines{k});
      ii = floor(w / 65536); if ii >= 32768, ii = ii - 65536; end
      qq = mod(w, 65536);   if qq >= 32768, qq = qq - 65536; end
      iq(k) = ii + 1i * qq;
    end
    q = qam256_research();
    [psdu, info] = q.rx(iq);
    exp_body = uint8(mod(133 + (0:995) * 19, 256));
    if ~info.ok || ~info.service_ok || ~info.fcs_ok || info.mbps ~= 72 || numel(psdu) ~= 1000 || ~isequal(uint8(psdu(1:996)), exp_body)
      error('FAIL: dump_tx_72m.hex external qam256_research decode/payload check failed');
    end
    if info.evm_db >= -35.0
      error('FAIL: dump_tx_72m.hex EVM %.2f dB >= -35.0 dB', info.evm_db);
    end
    printf('PASS: dump_tx_72m.hex decoded rate=72 Mbps len=%d service_ok=1 fcs_ok=1 payload_match=1 evm=%.2f dB\n', numel(psdu), info.evm_db);
  "
)

echo "== PASS: Phase D1/D2 OFDM PHY/TRX RTL simulation (24/24) & external FCS/EVM decode complete =="
