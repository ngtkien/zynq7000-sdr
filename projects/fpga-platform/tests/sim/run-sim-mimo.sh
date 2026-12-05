#!/usr/bin/env bash
# Tier-1 RTL simulation for user_slot_ofdm_mimo (TC-MIMO-01..07) using Vivado xsim
# and Octave ofdm_mimo_2x2.m golden test-vector generation.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
DFE_RTL_DIR="$ROOT/projects/fpga-platform/rtl/user_slot"
OFDM_RTL_DIR="$ROOT/projects/fpga-platform/rtl/ofdm_phy"
MIMO_RTL_DIR="$ROOT/projects/fpga-platform/rtl/ofdm_mimo"
SIM_DIR="$ROOT/projects/fpga-platform/tests/sim"
OCTAVE_DIR="$ROOT/projects/ofdm-link/sim/octave"
WORK_DIR="$ROOT/output/fpga-platform/sim_mimo"
TV_DIR="${OFDM_MIMO_TV_DIR:-$ROOT/output/ofdm_mimo_tv}"

# shellcheck source=../../scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado
command -v xvlog >/dev/null 2>&1 || { echo "ERROR: xvlog not found in PATH" >&2; exit 1; }
command -v flatpak >/dev/null 2>&1 || { echo "ERROR: flatpak not found in PATH" >&2; exit 1; }

echo "== Step 1: Generating Octave ofdm_mimo_2x2.m golden vectors in $TV_DIR =="
mkdir -p "$TV_DIR"
cat > "$TV_DIR/gen_mimo_tv.m" <<'OCTAVE'
function gen_mimo_tv(out_dir)
  addpath(pwd);
  randn('state', 12345);
  rand('state', 12345);

  % Helper to pack IEEE 802.11a PSDU bytes (with CRC32) -> .mem
  function [psdu, rnib] = make_psdu_and_nibble(n_body, mult, add_c, mbps)
    body = uint8(mod((0:(n_body-1)) * mult + add_c, 256));
    crc = double(crc32_80211(body));
    fcs = uint8([mod(crc, 256), mod(floor(crc/256), 256), ...
                 mod(floor(crc/65536), 256), mod(floor(crc/16777216), 256)]);
    psdu = [body, fcs];
    switch mbps
      case 6,  rnib = 11; % 0xB
      case 9,  rnib = 15; % 0xF
      case 12, rnib = 10; % 0xA
      case 18, rnib = 14; % 0xE
      case 24, rnib = 9;  % 0x9
      case 36, rnib = 13; % 0xD
      case 48, rnib = 8;  % 0x8
      case 54, rnib = 12; % 0xC
      otherwise, error('unsupported mbps');
    end
  end

  function write_vector(prefix, rx0, rx1, psdu, rnib)
    i0 = min(2047, max(-2048, round(real(rx0))));
    q0 = min(2047, max(-2048, round(imag(rx0))));
    i1 = min(2047, max(-2048, round(real(rx1))));
    q1 = min(2047, max(-2048, round(imag(rx1))));

    fh0 = fopen(fullfile(out_dir, [prefix '_ch0_iq.mem']), 'w');
    fh1 = fopen(fullfile(out_dir, [prefix '_ch1_iq.mem']), 'w');
    for k = 1:numel(i0)
      fprintf(fh0, '%04X%04X\n', mod(i0(k), 65536), mod(q0(k), 65536));
      fprintf(fh1, '%04X%04X\n', mod(i1(k), 65536), mod(q1(k), 65536));
    end
    fclose(fh0);
    fclose(fh1);

    nbytes = numel(psdu);
    nwords = ceil(nbytes / 4);
    fhp = fopen(fullfile(out_dir, [prefix '_psdu.mem']), 'w');
    for w = 0:(nwords - 1)
      b0 = double(psdu(w*4 + 1)); b1 = 0; b2 = 0; b3 = 0;
      if (w*4 + 2) <= nbytes, b1 = double(psdu(w*4 + 2)); end
      if (w*4 + 3) <= nbytes, b2 = double(psdu(w*4 + 3)); end
      if (w*4 + 4) <= nbytes, b3 = double(psdu(w*4 + 4)); end
      fprintf(fhp, '%08X\n', b0 + 256*b1 + 65536*b2 + 16777216*b3);
    end
    fclose(fhp);

    fhm = fopen(fullfile(out_dir, [prefix '_meta.mem']), 'w');
    fprintf(fhm, '%08X\n%08X\n%08X\n00000000\n', numel(i0), nbytes, rnib);
    fclose(fhm);
  end

  function y = apply_chan_cfo(x, h, scale, cfo_hz, sigma)
    xc = conv(x, h);
    xc = xc(1:numel(x));
    n_pre = 160;
    n_post = 96;
    z = [zeros(1, n_pre), xc, zeros(1, n_post)];
    t = 0:(numel(z)-1);
    z = z .* exp(1j * 2 * pi * (cfo_hz / 20e6) * t) * scale;
    noise = (sigma / sqrt(2)) * (randn(1, numel(z)) + 1j * randn(1, numel(z)));
    y = z + noise;
  end

  % 1) SISO 24 Mbps
  [psdu1, rn1] = make_psdu_and_nibble(124, 7, 19, 24);
  [wf1, ~] = ofdm_mimo_2x2('tx_1x2', psdu1, 24, 101);
  sc1 = 360 / sqrt(mean(abs(wf1).^2));
  rx0_s = apply_chan_cfo(wf1, [1.0], sc1, 1500, 3.0);
  rx1_s = 3.0 * (randn(1, numel(rx0_s)) + 1j * randn(1, numel(rx0_s)));
  write_vector('siso_24m', rx0_s, rx1_s, psdu1, rn1);

  % 2) 1x2 MRC recovery: deep notch on ch0 causes SISO failure; ch1 recovers (>= +2.5 dB gain)
  [psdu2, rn2] = make_psdu_and_nibble(136, 11, 5, 24);
  [wf2, ~] = ofdm_mimo_2x2('tx_1x2', psdu2, 24, 111);
  sc2 = 340 / sqrt(mean(abs(wf2).^2));
  h0_notch = 0.22 * conv([1.0, -0.98 * exp(1j * 1.1)], [1.0, -0.98 * exp(-1j * 1.1)]); % dual deep nulls in +/- data bands
  h1_good  = [1.10, 0, 0, 0, 0, 0, 0.85 * exp(-1j * 1.4)];
  rx0_m = apply_chan_cfo(wf2, h0_notch, sc2, -2500, 18.0);
  rx1_m = apply_chan_cfo(wf2, h1_good,  sc2, -2500, 18.0);
  % Self-check in Octave: SISO fails payload/FCS, 1x2 MRC recovers cleanly!
  [p_siso, inf_siso] = ofdm_rx_sync_fxp(rx0_m);
  if inf_siso.ok && inf_siso.service_ok && isequal(uint8(p_siso), psdu2)
    error('MRC test setup error: ch0 deep notch unexpectedly decoded in SISO!');
  end
  [p_mrc, inf_mrc] = ofdm_mimo_2x2('rx_1x2', rx0_m, rx1_m);
  if ~inf_mrc.ok || ~isequal(uint8(p_mrc), psdu2)
    error('MRC Octave reference failed to recover deep-notched ch0!');
  end
  write_vector('mrc_notch_24m', rx0_m, rx1_m, psdu2, rn2);

  % 3..5) 2x2 Alamouti STBC across 24M, 54M, 6M with 2-tap channels + CFO
  h00 = [1.0, zeros(1,7), 0.78 * exp(1j * 0.4)];
  h01 = [1.0, zeros(1,4), 0.78 * exp(-1j * 1.1)];
  h10 = [1.0, zeros(1,9), 0.76 * exp(1j * 1.7)];
  h11 = [1.0, zeros(1,2), 0.76 * exp(-1j * 2.2)];

  cases = {
    'alamouti_24m', 140, 13, 7,  24,  23,  2200, 3.0;
    'alamouti_54m', 176, 17, 43, 54,  47, -3100, 2.0;
    'alamouti_6m',   92,  5, 31,  6,  79,  1800, 4.0
  };
  for c = 1:size(cases, 1)
    pfx = cases{c, 1}; n_b = cases{c, 2}; m_c = cases{c, 3}; a_c = cases{c, 4};
    mb = cases{c, 5}; sd = cases{c, 6}; cfo = cases{c, 7}; sig = cases{c, 8};
    [psdu_c, rn_c] = make_psdu_and_nibble(n_b, m_c, a_c, mb);
    [tx_mat, ~] = ofdm_mimo_2x2('tx_2x2', psdu_c, mb, sd);
    x0 = tx_mat(1, :);
    x1 = tx_mat(2, :);
    y0_raw = conv(x0, h00)(1:numel(x0)) + conv(x1, h01)(1:numel(x0));
    y1_raw = conv(x0, h10)(1:numel(x0)) + conv(x1, h11)(1:numel(x0));
    sc = 280 / sqrt(mean(abs(y0_raw).^2));
    rx0_a = apply_chan_cfo(y0_raw, [1.0], sc, cfo, sig);
    rx1_a = apply_chan_cfo(y1_raw, [1.0], sc, cfo, sig);
    [p_a, inf_a] = ofdm_mimo_2x2('rx_2x2', rx0_a, rx1_a);
    if ~inf_a.ok || ~isequal(uint8(p_a), psdu_c)
      error('Alamouti Octave reference failed for %s!', pfx);
    end
    write_vector(pfx, rx0_a, rx1_a, psdu_c, rn_c);
  end
  fprintf('Octave MIMO golden vectors generated cleanly in %s\n', out_dir);
end
OCTAVE

(
  cd "$OCTAVE_DIR"
  flatpak run --filesystem="$ROOT" --filesystem="$TV_DIR" org.octave.Octave --no-gui --quiet \
    --eval "addpath('$TV_DIR'); gen_mimo_tv('$TV_DIR')"
)
rm -f "$TV_DIR/gen_mimo_tv.m"

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "== Step 2: Compiling user_slot_ofdm_mimo RTL + testbench with xvlog =="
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
  "$OFDM_RTL_DIR/ofdm_demap_deint.v" \
  "$OFDM_RTL_DIR/ofdm_viterbi_k7.v" \
  "$OFDM_RTL_DIR/ofdm_descram_fcs.v" \
  "$OFDM_RTL_DIR/ofdm_frame_gate.v" \
  "$MIMO_RTL_DIR/ofdm_mimo_csr.v" \
  "$MIMO_RTL_DIR/ofdm_mimo_chan_eq.v" \
  "$MIMO_RTL_DIR/ofdm_mimo_rx_decoder.v" \
  "$MIMO_RTL_DIR/user_slot_ofdm_mimo.v" \
  "$SIM_DIR/tb_ofdm_mimo.v"

echo "== Step 3: Elaborating tb_ofdm_mimo =="
xelab --debug off --timescale 1ns/1ps tb_ofdm_mimo -s tb_ofdm_mimo_snap

echo "== Step 4: Running xsim (TC-MIMO-01..07) =="
xsim tb_ofdm_mimo_snap -testplusarg "TV_DIR=$TV_DIR" -runall | tee "$WORK_DIR/xsim_mimo.log"

grep -q "PASS: TC-MIMO-01..07 ALL GATES PASSED" "$WORK_DIR/xsim_mimo.log"
echo "PASS: run-sim-mimo.sh complete"
