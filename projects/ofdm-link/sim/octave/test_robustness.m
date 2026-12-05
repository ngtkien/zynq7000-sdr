%TEST_ROBUSTNESS  Extended PHY robustness tests (QAM AWGN, multipath, SFO+CFO, invalid-packet rejection).
clear; addpath('.');
rng(20261206);

pass = 0;
total = 0;

% ---- R1: 16-QAM (24 Mbps @ 16 dB) and 64-QAM (54 Mbps @ 23 dB) in AWGN ----
for pair = {[24, 16], [54, 23]}
  r = pair{1}(1); snr = pair{1}(2);
  total = total + 1;
  fails = 0;
  for t = 1:5
    body = uint8(randi([0, 255], 1, 96));
    body(1:16) = uint8(randi([128, 255], 1, 16));
    fcs = crc32_80211(body);
    tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
    w = ofdm_tx(tx_psdu, r);
    pre = randi([40, 180]);
    wp = [zeros(1, pre), w, zeros(1, 60)];
    npow = mean(abs(w).^2) * 10^(-snr/10);
    wn = wp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));
    [psdu, info] = ofdm_rx(wn);
    fcs_ok = numel(psdu) == numel(tx_psdu) && ...
             crc32_80211(psdu(1:end-4)) == uint32(sum(double(psdu(end-3:end)) .* [1, 256, 65536, 16777216]));
    if ~(info.ok && isfield(info, 'service_ok') && info.service_ok && info.mbps == r && fcs_ok && isequal(uint8(psdu), tx_psdu))
      fails = fails + 1;
    end
  end
  ok = (fails == 0);
  if ok, pass = pass + 1; end
  fprintf('R1 %2d Mbps AWGN @%ddB x5: %s (%d failures)\n', r, snr, tern(ok), fails);
end

% ---- R2: Multipath 3-ray frequency-selective fading @ 12 & 36 Mbps ----
h3 = zeros(1, 64);
h3(1) = 1.0;
h3(5) = 0.35 * exp(-1i*0.9);
h3(10) = 0.22 * exp(1i*1.4);
for pair = {[12, 20], [36, 25]}
  r = pair{1}(1); snr = pair{1}(2);
  total = total + 1;
  fails = 0;
  for t = 1:5
    body = uint8(randi([128, 255], 1, 80));
    fcs = crc32_80211(body);
    tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
    w = ofdm_tx(tx_psdu, r);
    wp = [zeros(1, randi([40, 150])), conv(w, h3), zeros(1, 40)];
    npow = mean(abs(w).^2) * 10^(-snr/10);
    wn = wp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));
    [psdu, info] = ofdm_rx(wn);
    fcs_ok = numel(psdu) == numel(tx_psdu) && ...
             crc32_80211(psdu(1:end-4)) == uint32(sum(double(psdu(end-3:end)) .* [1, 256, 65536, 16777216]));
    if ~(info.ok && isfield(info, 'service_ok') && info.service_ok && fcs_ok && isequal(uint8(psdu), tx_psdu))
      fails = fails + 1;
    end
  end
  ok = (fails == 0);
  if ok, pass = pass + 1; end
  fprintf('R2 3-ray multipath %2d Mbps @%ddB x5: %s (%d failures)\n', r, snr, tern(ok), fails);
end

% ---- R3: SFO (25 ppm) with matching RF CFO at 2.45 GHz and 5.18 GHz ----
for pair = {[25e-6, 2.45e9, 24], [-25e-6, 5.18e9, 36]}
  ppm = pair{1}(1); fc = pair{1}(2); r = pair{1}(3);
  total = total + 1;
  cfo = fc * ppm;
  body = uint8(randi([0, 255], 1, 90));
  body(1:16) = uint8(randi([128, 255], 1, 16));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, r);
  wp = [zeros(1, 100), w, zeros(1, 80)];
  t_rx = (0:numel(wp)-1) * (1 + ppm);
  ws = interp1(0:numel(wp)-1, wp, t_rx, 'pchip', 0);
  ws = ws .* exp(1i*2*pi*cfo/20e6*(0:numel(ws)-1));
  [psdu, info] = ofdm_rx(ws);
  fcs_ok = numel(psdu) == numel(tx_psdu) && ...
           crc32_80211(psdu(1:end-4)) == uint32(sum(double(psdu(end-3:end)) .* [1, 256, 65536, 16777216]));
  ok = info.ok && isfield(info, 'service_ok') && info.service_ok && fcs_ok && isequal(uint8(psdu), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('R3 SFO %+.0f ppm + CFO %+d Hz @%dMbps: %s (evm=%.1fdB)\n', ...
          ppm*1e6, round(cfo), r, tern(ok), info.evm_db);
end

% ---- R3b: Long 1500B 64-QAM (54 Mbps) +-50 ppm A/B + 600B 6 Mbps +-150 ppm multi-slip ----
for ppm = [50e-6, -50e-6]
  total = total + 1;
  cfo = 2.45e9 * ppm;
  body = uint8(randi([0, 255], 1, 1496));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, 54);
  wp = [zeros(1, 128), w, zeros(1, 160)];
  t_rx = (0:numel(wp)-1) * (1 + ppm);
  ws = interp1(0:numel(wp)-1, wp, t_rx, 'spline', 0);
  ws = ws .* exp(1i*2*pi*cfo/20e6*(0:numel(ws)-1));
  [p_off, ~] = ofdm_rx(ws, struct('sfo_track_en', false));
  [p_on, i_on] = ofdm_rx(ws, struct('sfo_track_en', true));
  fcs_on = numel(p_on) == numel(tx_psdu) && ...
           crc32_80211(p_on(1:end-4)) == uint32(sum(double(p_on(end-3:end)) .* [1, 256, 65536, 16777216]));
  ok = ~isequal(uint8(p_off), tx_psdu) && i_on.ok && i_on.service_ok && fcs_on && isequal(uint8(p_on), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('R3b 1500B 54Mbps SFO %+.0f ppm A/B (off_eq=%d, on_ok=%d, evm=%.1fdB): %s\n', ...
          ppm*1e6, isequal(uint8(p_off), tx_psdu), fcs_on, i_on.evm_db, tern(ok));
end

for ppm = [150e-6, -150e-6]
  total = total + 1;
  cfo = 2.45e9 * ppm;
  body = uint8(randi([0, 255], 1, 796));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, 6);
  wp = [zeros(1, 128), w, zeros(1, 280)];
  t_rx = (0:numel(wp)-1) * (1 + ppm);
  ws = interp1(0:numel(wp)-1, wp, t_rx, 'spline', 0);
  ws = ws .* exp(1i*2*pi*cfo/20e6*(0:numel(ws)-1));
  [p_on, i_on] = ofdm_rx(ws, struct('sfo_track_en', true));
  fcs_on = numel(p_on) == numel(tx_psdu) && ...
           crc32_80211(p_on(1:end-4)) == uint32(sum(double(p_on(end-3:end)) .* [1, 256, 65536, 16777216]));
  expect_slips = (ppm > 0 && i_on.sfo_slips <= -3) || (ppm < 0 && i_on.sfo_slips >= 3);
  ok = i_on.ok && i_on.service_ok && fcs_on && expect_slips && isequal(uint8(p_on), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('R3b 800B 6Mbps SFO %+.0f ppm multi-slip (slips=%+d, est=%+.1fppm): %s\n', ...
          ppm*1e6, i_on.sfo_slips, i_on.sfo_ppm_est, tern(ok));
end

% ---- R4: Garbage, truncated, single-peak LTS, and reserved-bit rejection ----
% 4a. Pure noise rejected
total = total + 1;
noise_only = 0.1 * (randn(1, 2000) + 1i*randn(1, 2000));
[p_n, i_n] = ofdm_rx(noise_only);
[p_nf, i_nf] = ofdm_rx_sync_fxp(noise_only);
ok = ~i_n.ok && isempty(p_n) && ~i_nf.ok && isempty(p_nf);
if ok, pass = pass + 1; end
fprintf('R4a pure AWGN rejected (flt & fxp): %s\n', tern(ok));

% 4b. Single-peak LTF (no twin peak 64 samples apart) rejected by both RX models
total = total + 1;
[stf, ltf] = preamble80211();
w_ref = ofdm_tx(uint8('single-peak-test'), 6);
% Replace 160-smp LTF (GI2+T1+T2) with GI2+T1+zeros(64) so only ONE LTF peak exists
w_single_ltf = [zeros(1, 80), stf, ltf(1:96), zeros(1, 64), w_ref(321:end), zeros(1, 80)];
[p_sp, i_sp] = ofdm_rx(w_single_ltf);
[p_spf, i_spf] = ofdm_rx_sync_fxp(w_single_ltf);
ok = ~i_sp.ok && isempty(p_sp) && ~i_spf.ok && isempty(p_spf);
if ok, pass = pass + 1; end
fprintf('R4b single-peak LTF rejected without fallback (flt & fxp): %s\n', tern(ok));

% 4c. Truncated packet rejected
total = total + 1;
[p_tr, i_tr] = ofdm_rx([zeros(1, 40), w_ref(1:380)]);
[p_trf, i_trf] = ofdm_rx_sync_fxp([zeros(1, 40), w_ref(1:380)]);
ok = ~i_tr.ok && isempty(p_tr) && ~i_trf.ok && isempty(p_trf);
if ok, pass = pass + 1; end
fprintf('R4c truncated packet rejected (flt & fxp): %s\n', tern(ok));

% 4d. Non-zero SIGNAL reserved bit (bit 5 == 1, parity adjusted) rejected
total = total + 1;
p802 = params_80211a();
sig_bad = zeros(1, 24);
sig_bad(1:4) = p802.rates(1).sigbits;
sig_bad(5) = 1;  % illegal reserved bit
sig_bad(6:17) = [0 0 0 1 0 0 0 0 0 0 0 0]; % len=8
sig_bad(18) = mod(sum(sig_bad(1:17)), 2);
sig_bad_sym = ofdm_symbol_mod(mapper80211(interleave80211(convenc80211(sig_bad, 1/2), 48, 1), 1), 1, p802);
w_bad_res = [w_ref(1:320), sig_bad_sym, w_ref(401:end)];
[p_rb, i_rb] = ofdm_rx(w_bad_res);
[p_rbf, i_rbf] = ofdm_rx_sync_fxp(w_bad_res);
ok = ~i_rb.ok && isempty(p_rb) && ~i_rbf.ok && isempty(p_rbf);
if ok, pass = pass + 1; end
fprintf('R4d non-zero SIGNAL reserved bit rejected (flt & fxp): %s\n', tern(ok));

fprintf('\n== test_robustness: %d/%d gates passed ==\n', pass, total);
if pass ~= total
  error('test_robustness failed (%d/%d)', pass, total);
end
