%TEST_RESEARCH_256QAM_IQCAL  3-gate verification for 256-QAM 72 Mbps & RX IQ calibration.
% Gates:
%   (G1) Unit constellation power & 0 noiseless hard/soft bit errors across all 256 symbols.
%   (G2) 1000-byte PSDU @ 72 Mbps (256-QAM 3/4) passes FCS-32 at 32 dB AWGN.
%   (G3) 3.5% gain / 3.0 deg phase I/Q imbalance breaks uncalibrated 72 Mbps
%        (fcs_ok == 0, EVM > -28 dB), while Q2.14 dfe_iq_comp calibration
%        restores EVM < -40 dB and fcs_ok == 1 (100% byte match).
clear; addpath('.');
rng(20261205);

q = qam256_research();
pass = 0;
total = 0;

% ---- G1: Unit constellation power & 0 noiseless hard/soft bit errors (all 256 symbols) ----
total = total + 1;
all_bits = zeros(1, 256 * 8);
for sym_idx = 0:255
  v = sym_idx;
  for b = 1:8
    all_bits(sym_idx * 8 + b) = mod(v, 2);
    v = floor(v / 2);
  end
end
syms256 = q.map(all_bits);
pwr_err = abs(mean(abs(syms256).^2) - 1.0);
hard_bits = q.demap_hard(syms256);
llrs = q.demap_llr(syms256, 0.01);
soft_bits = double(llrs > 0);
hard_errs = sum(hard_bits ~= all_bits);
soft_errs = sum(soft_bits ~= all_bits);
g1 = (numel(syms256) == 256) && (pwr_err < 1e-12) && ...
     (hard_errs == 0) && (soft_errs == 0) && all(abs(llrs) > 0);
if g1, pass = pass + 1; end
fprintf('G1 256-QAM constellation (pwr_err=%.2e, hard_err=%d, soft_err=%d): %s\n', ...
        pwr_err, hard_errs, soft_errs, tern(g1));

% ---- G2: 1000-byte PSDU @ 72 Mbps (256-QAM 3/4) passes FCS-32 at 32 dB AWGN ----
total = total + 1;
body996 = uint8(randi([0, 255], 1, 996));
body996(1:32) = uint8(randi([128, 255], 1, 32));
fcs = crc32_80211(body996);
psdu_tx = [body996, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];

[w72, txinfo] = q.tx(psdu_tx);
pre_pad = 120;
post_pad = 64;
wp = [zeros(1, pre_pad), w72, zeros(1, post_pad)];
npow = mean(abs(w72).^2) * 10^(-32 / 10);
wn = wp + sqrt(npow / 2) * (randn(size(wp)) + 1i * randn(size(wp)));

[psdu_awgn, info_awgn] = q.rx(wn);
[psdu_awgn_soft, info_awgn_soft] = q.rx(wn, struct('soft_decode', true));
g2 = (numel(psdu_tx) == 1000) && (txinfo.ndbps == 288) && (txinfo.ncbps == 384) && ...
     info_awgn.ok && info_awgn.service_ok && info_awgn.fcs_ok && ...
     (numel(psdu_awgn) == 1000) && isequal(uint8(psdu_awgn), psdu_tx) && ...
     info_awgn_soft.fcs_ok && isequal(uint8(psdu_awgn_soft), psdu_tx);
if g2, pass = pass + 1; end
fprintf('G2 72Mbps 256-QAM 1000B @32dB AWGN (evm=%.2fdB, hard_fcs=%d, soft_fcs=%d): %s\n', ...
        info_awgn.evm_db, info_awgn.fcs_ok, info_awgn_soft.fcs_ok, tern(g2));

% ---- G3: +-3.5% gain / 3.0 deg phase I/Q imbalance vs Q2.14 dfe_iq_comp calibration ----
total = total + 1;
inj_gain_i = 1.035;
inj_gain_q = 0.965;
inj_phi = 3.0 * pi / 180;

% Blind calibration from deterministic 12-bit RX loopback tone capture
n_cal = 8192;
th = 2 * pi * 400 * (0:n_cal - 1) / n_cal;
cal_tone_i = min(2047, max(-2048, round(900 * inj_gain_i * cos(th))));
cal_tone_q = min(2047, max(-2048, round(900 * inj_gain_q * (sin(inj_phi) * cos(th) + cos(inj_phi) * sin(th)))));
sol = q.solve_rx_iq_q14(cal_tone_i, cal_tone_q);

% Pass 1000-byte 72 Mbps OFDM burst through 12-bit ADC with 3.5% gain / 3.0 deg phase mismatch
w_pad = [zeros(1, 128), w72, zeros(1, 64)];
scale_12b = 380.0 / sqrt(mean(abs(w72).^2));
sig_c = w_pad * scale_12b;
adc_i = min(2047, max(-2048, round(inj_gain_i * real(sig_c))));
adc_q = min(2047, max(-2048, round(inj_gain_q * (sin(inj_phi) * real(sig_c) + cos(inj_phi) * imag(sig_c)))));

% Uncalibrated (dfe_iq_comp bypassed)
cfg_uncal = struct('rx_bypass', 0, 'rx_dc_en', 0, 'rx_iq_en', 0, 'tx_bypass', 1);
[uncal_i, uncal_q] = dfe_rf_model(adc_i, adc_q, 0, 0, cfg_uncal);
[~, info_uncal] = q.rx(uncal_i + 1i * uncal_q);

% Calibrated (bit-exact Q2.14 dfe_iq_comp enabled)
cfg_cal = struct( ...
  'rx_bypass', 0, 'rx_dc_en', 0, 'rx_iq_en', 1, 'tx_bypass', 1, ...
  'rx_iq_gain_i', sol.gain_i_q14, ...
  'rx_iq_gain_q', sol.gain_q_q14, ...
  'rx_iq_phase_c', sol.phase_c_q14 ...
);
[cal_i, cal_q] = dfe_rf_model(adc_i, adc_q, 0, 0, cfg_cal);
[psdu_cal, info_cal] = q.rx(cal_i + 1i * cal_q);

g3 = (~info_uncal.fcs_ok) && (info_uncal.evm_db > -28.0) && ...
     (info_cal.evm_db < -40.0) && info_cal.ok && info_cal.service_ok && ...
     info_cal.fcs_ok && (numel(psdu_cal) == 1000) && isequal(uint8(psdu_cal), psdu_tx);
if g3, pass = pass + 1; end
fprintf('G3 IQcal 3.5%%/3.0deg (uncal fcs=%d evm=%.2fdB -> cal fcs=%d evm=%.2fdB, Q14=[%d,%d,%d]): %s\n', ...
        info_uncal.fcs_ok, info_uncal.evm_db, info_cal.fcs_ok, info_cal.evm_db, ...
        sol.gain_i_q14, sol.gain_q_q14, sol.phase_c_q14, tern(g3));

fprintf('\n== %d/%d gates passed ==\n', pass, total);
if pass ~= total
  error('test_research_256qam_iqcal failed (%d/%d gates passed)', pass, total);
end
