%TEST_DFE_RF  Validate Phase-B dfe_rf v2.0 model and closed-loop OFDM gates.
clear; addpath('.');

pass = 0;
total = 0;

% ---- Gate 1: Bypass bit-exactness ----
total = total + 1;
rng(11);
rx_raw = randi([-2048, 2047], 1, 512);
rx_qaw = randi([-2048, 2047], 1, 512);
tx_raw = randi([-32768, 32767], 1, 512);
tx_qaw = randi([-32768, 32767], 1, 512);
cfg_byp = struct('rx_bypass', 1, 'tx_bypass', 1);
[rxi, rxq, txi, txq] = dfe_rf_model(rx_raw, rx_qaw, tx_raw, tx_qaw, cfg_byp);
g1 = isequal(rxi, rx_raw) && isequal(rxq, rx_qaw) && isequal(txi, tx_raw) && isequal(txq, tx_qaw);
if g1, pass = pass + 1; end
fprintf('Gate 1 bypass bit-exactness (512 RX+TX): %s\n', tern(g1));

% ---- Gate 2: RX DC blocker + RX 2x2 Q2.14 IQ compensator (IRR delta >= 45 dB) ----
total = total + 1;
N = 256;
kbin = 13;
pre_n = 512;
th_all = 2*pi*kbin*(0:(pre_n + N - 1))/N;
dc_i_off = 180; dc_q_off = -140;
rx_i_full = round(dc_i_off + 700*1.15*cos(th_all));
rx_q_full = round(dc_q_off + 700*0.88*sin(th_all + 7*pi/180));
th = th_all(pre_n+1:end);

cfg_off = struct('rx_bypass', 0, 'rx_dc_en', 1, 'rx_dc_shift', 6, 'rx_iq_en', 0);
[oi0, oq0] = dfe_rf_model(rx_i_full, rx_q_full, 0, 0, cfg_off);
s0i = oi0(pre_n+1:end); s0q = oq0(pre_n+1:end);
c_m = cos(th); s_m = sin(th);
p0 = sum(s0i.*c_m + s0q.*s_m) + 1i*sum(s0q.*c_m - s0i.*s_m);
n0 = sum(s0i.*c_m - s0q.*s_m) + 1i*sum(s0q.*c_m + s0i.*s_m);
irr_off = 10*log10((abs(p0)^2) / (abs(n0)^2 + 1e-12));

cfg_on = cfg_off;
cfg_on.rx_iq_en = 1;
cfg_on.rx_iq_gain_i = round(16384 / 1.15);
cfg_on.rx_iq_gain_q = round(16384 / (0.88 * cos(7*pi/180)));
cfg_on.rx_iq_phase_c = round(-16384 * tan(7*pi/180) / 1.15);
[oi1, oq1] = dfe_rf_model(rx_i_full, rx_q_full, 0, 0, cfg_on);
s1i = oi1(pre_n+1:end); s1q = oq1(pre_n+1:end);
p1 = sum(s1i.*c_m + s1q.*s_m) + 1i*sum(s1q.*c_m - s1i.*s_m);
n1 = sum(s1i.*c_m - s1q.*s_m) + 1i*sum(s1q.*c_m + s1i.*s_m);
irr_on = 10*log10((abs(p1)^2) / (abs(n1)^2 + 1e-12));
dc_res = max(abs(mean(s1i)), abs(mean(s1q)));
g2 = (irr_on - irr_off) >= 45.0 && dc_res < 3.0;
if g2, pass = pass + 1; end
fprintf('Gate 2 RX DC+IQ comp (IRR %.1fdB -> %.1fdB, +%.1fdB, dc_res=%.2f): %s\n', ...
        irr_off, irr_on, irr_on - irr_off, dc_res, tern(g2));

% ---- Gate 3: TX Polar CFR + Burst Mute Ramp + EWMA Power ----
total = total + 1;
np = 1024;
phi = 2*pi*(0:np-1)/128;
tx_p_i = round(20000 * cos(phi));
tx_p_q = round(20000 * sin(phi));
cfg_cfr = struct('tx_bypass', 0, 'tx_clip_en', 1, 'tx_cfr_mode', 1, 'tx_clip_thresh', 8192);
[~, ~, to_i, to_q, st_cfr] = dfe_rf_model(repmat(600, 1, np), repmat(800, 1, np), tx_p_i, tx_p_q, cfg_cfr);
mag_err = max(abs(sqrt(to_i.^2 + to_q.^2) - 8192) / 8192);
ph_diff = abs(angle((to_i + 1i*to_q) .* conj(tx_p_i + 1i*tx_p_q))) * 180 / pi;
max_ph = max(ph_diff);

cfg_mute = struct('tx_bypass', 0, 'tx_gate_en', 1, 'tx_burst_mute', 1, 'tx_ramp_step', 512);
[~, ~, mo_i, mo_q] = dfe_rf_model(0, 0, repmat(16000, 1, 64), zeros(1, 64), cfg_mute);
mono_dn = all(diff(mo_i) <= 0) && all(mo_i(35:end) == 0) && all(mo_q(35:end) == 0);

exp_rx_pwr = 600^2 + 800^2;
exp_tx_pwr = (8192/16)^2;
pwr_ok = (abs(st_cfr.rx_pwr_avg - exp_rx_pwr) / exp_rx_pwr < 0.03) && ...
         (abs(st_cfr.tx_pwr_avg - exp_tx_pwr) / exp_tx_pwr < 0.05);
g3 = (mag_err < 0.03) && (max_ph < 0.05) && mono_dn && pwr_ok;
if g3, pass = pass + 1; end
fprintf('Gate 3 Polar CFR (mag_err=%.2f%%, ph_err=%.3fdeg, mute_zero=%d, pwr_ok=%d): %s\n', ...
        mag_err*100, max_ph, mono_dn, pwr_ok, tern(g3));

% ---- Gate 4: High CFO (+120kHz, -125kHz) + pad boundary checks ----
total = total + 1;
g4 = true;
for cfo_hz = [120000, -125000]
  msg = uint8('cfo-wide-check');
  w = ofdm_tx(msg, 54);
  n = 0:numel(w)-1;
  wc = [zeros(1, 100), w .* exp(1i*2*pi*cfo_hz/20e6*n), zeros(1, 40)];
  [psdu, info] = ofdm_rx(wc);
  if ~(info.ok && info.service_ok && isequal(uint8(psdu), msg))
    g4 = false;
  end
end
for pair = {[3, 6], [9, 24]}
  nb = pair{1}(1); r = pair{1}(2);
  msg = uint8(mod(1:nb, 256));
  w = ofdm_tx(msg, r);
  [psdu, info] = ofdm_rx(w);
  if ~(info.ok && info.service_ok && isequal(uint8(psdu), msg))
    g4 = false;
  end
end
if g4, pass = pass + 1; end
fprintf('Gate 4 High CFO (+-120kHz @54Mbps) & zero-pad tail boundaries: %s\n', tern(g4));

% ---- Gate 5: 54 Mbps 64-QAM OFDM over impaired RF frontend (dfe_rf OFF vs ON) ----
total = total + 1;
msg54 = uint8('PlutoSky dfe_rf v2.0 64QAM-54Mbps RF calibration proof packet!! Plus extra bytes for coded FEC!');
fcs = crc32_80211(msg54);
fcs_bytes = uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256));
psdu54 = [msg54, fcs_bytes];
w54 = ofdm_tx(psdu54, 54);
w54_pad = [zeros(1, 512), w54, zeros(1, 64)];

% Mild peak-limiting TX Polar CFR (top 0.5 dB spikes only) preserves 64-QAM EVM
tx_scale = 24000 / max(abs(w54_pad));
cfg_tx = struct('tx_bypass', 0, 'tx_clip_en', 1, 'tx_cfr_mode', 1, 'tx_clip_thresh', 22000);
[~, ~, tx_cfr_i, tx_cfr_q] = dfe_rf_model(0, 0, round(real(w54_pad)*tx_scale), round(imag(w54_pad)*tx_scale), cfg_tx);

% RF analog impairment: gain imbalance 1.22 / 0.80, quadrature 11 deg, +320/-280 LSB DC, CFO +18 kHz
n = 0:numel(tx_cfr_i)-1;
rf_c = (tx_cfr_i + 1i*tx_cfr_q) * (950 / 22000) .* exp(1i*2*pi*18000/20e6*n);
adc_i = min(2047, max(-2048, round(320 + 1.22 * real(rf_c))));
adc_q = min(2047, max(-2048, round(-280 + 0.80 * (imag(rf_c)*cos(11*pi/180) + real(rf_c)*sin(11*pi/180)))));
% Wait DC preamble so RX DC blocker settles before packet
adc_i(1:448) = 320;
adc_q(1:448) = -280;

% OFF: raw impaired RX fails 64-QAM (bad FCS/EVM)
[psdu_off, info_off] = ofdm_rx(adc_i(440:end) + 1i*adc_q(440:end));
off_fcs = isfield(info_off, 'ok') && info_off.ok && numel(psdu_off) == numel(psdu54) && isequal(uint8(psdu_off), psdu54);

% ON: dfe_rf DC blocker + 2x2 IQ compensator recovers 54 Mbps with 0 errors + valid FCS
cfg_rx_on = struct( ...
  'rx_bypass', 0, 'rx_dc_en', 1, 'rx_dc_shift', 6, 'rx_iq_en', 1, ...
  'rx_iq_gain_i', round(16384 / 1.22), ...
  'rx_iq_gain_q', round(16384 / (0.80 * cos(11*pi/180))), ...
  'rx_iq_phase_c', round(-16384 * tan(11*pi/180) / 1.22) ...
);
[cal_i, cal_q] = dfe_rf_model(adc_i, adc_q, 0, 0, cfg_rx_on);
[psdu_rx, info_on] = ofdm_rx(cal_i(440:end) + 1i*cal_q(440:end));
fcs_ok = numel(psdu_rx) == numel(psdu54) && isequal(uint8(psdu_rx), psdu54);
g5 = (~off_fcs) && info_on.ok && info_on.service_ok && fcs_ok && info_on.evm_db < -28;
if g5, pass = pass + 1; end
fprintf('Gate 5 54Mbps 64QAM impaired RF: OFF_fcs=%d (evm=%.1fdB) -> dfe_rf ON fcs=%d evm=%.1fdB: %s\n', ...
        off_fcs, info_off.evm_db, fcs_ok, info_on.evm_db, tern(g5));

% ---- Gate 6: DC-blocker 12-bit dc_est truncation & stride=1 feedback latency ----
total = total + 1;
% At stride=1, dfe_dc_blocker.v takes 4 clocks (3 sample delay) to update dc_est:
% sample 1..4 see dc_est=0 -> out=2000; sample 5 sees dc_est=floor(2000/16)=125 -> out=1875.
x_step = repmat(2000, 1, 10);
cfg_s1 = struct('rx_bypass', 0, 'rx_dc_en', 1, 'rx_dc_shift', 4, 'rx_dc_valid_stride', 1);
[y_s1, ~, ~, ~, st_s1] = dfe_rf_model(x_step, zeros(1, 10), 0, 0, cfg_s1);
cfg_s12 = struct('rx_bypass', 0, 'rx_dc_en', 1, 'rx_dc_shift', 4, 'rx_dc_valid_stride', 12);
[y_s12, ~] = dfe_rf_model(x_step, zeros(1, 10), 0, 0, cfg_s12);
% Also verify 12-bit signed dc_est range [-2048..2047]
g6 = isequal(y_s1(1:5), [2000, 2000, 2000, 2000, 1875]) && ...
     isequal(y_s12(1:3), [2000, 1875, 1758]) && ...
     (st_s1.rx_dc_est_i >= -2048 && st_s1.rx_dc_est_i <= 2047);
if g6, pass = pass + 1; end
fprintf('Gate 6 DC-blocker RTL pipeline latency (stride=1 vs 12) & 12-bit dc_est: %s\n', tern(g6));

fprintf('\n== dfe_rf_model: %d/%d gates passed ==\n', pass, total);
if pass ~= total
  error('dfe_rf_model verification failed (%d/%d)', pass, total);
end
