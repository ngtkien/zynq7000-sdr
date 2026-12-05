%TEST_PHASE_C_SYNC_FXP  Pre-Phase-C fixed-point OFDM RX sync + CORDIC + FFT signoff.
% Validates ofdm_rx_sync_fxp across:
%   1) All 8 802.11a/g rates (6..54 Mbps) noiseless + fixed-point EVM floor
%   2) Wide CFO sweep (+5k, -15k, +65k, -120k Hz) via 20-bit BAM CORDIC
%   3) 2-ray multipath + 20 dB AWGN x10 trials
%   4) All 7/7 real openofdm conducted hardware captures with IEEE 802.11 FCS
clear; addpath('.');

pass = 0;
total = 0;

% ---- 1. All 8 rates noiseless + EVM floor ----
rates = [6, 9, 12, 18, 24, 36, 48, 54];
msg = uint8('Phase-C fixed-point 64-pt FFT & CORDIC signoff message');
worst_evm = -999;
for r = rates
  total = total + 1;
  w = ofdm_tx(msg, r);
  [psdu, info] = ofdm_rx_sync_fxp(w);
  ok = info.ok && info.service_ok && isequal(uint8(psdu), msg);
  if isfield(info, 'evm_db'), worst_evm = max(worst_evm, info.evm_db); end
  if ok, pass = pass + 1; end
  fprintf('FXP G1 rate %2d Mbps: %s (evm=%.1f dB)\n', r, tern(ok), info.evm_db);
end

% ---- 2. Wide CFO sweep (+5k, -15k, +65k, -120k Hz) @ 24 & 54 Mbps ----
for pair = {[5000, 24], [-15000, 24], [65000, 54], [-120000, 54]}
  cfo = pair{1}(1); r = pair{1}(2);
  total = total + 1;
  w = ofdm_tx(msg, r);
  n = 0:numel(w)-1;
  wc = [zeros(1, 80), w .* exp(1i*2*pi*cfo/20e6*n), zeros(1, 32)];
  [psdu, info] = ofdm_rx_sync_fxp(wc);
  ok = info.ok && info.service_ok && isequal(uint8(psdu), msg);
  if ok, pass = pass + 1; end
  fprintf('FXP G2 CFO %+7d Hz @%2dMbps (est %+d Hz, evm=%.1f dB): %s\n', ...
          cfo, r, round(info.cfo_total_hz), info.evm_db, tern(ok));
end

% ---- 3. 2-ray multipath + 20 dB AWGN x10 ----
total = total + 1;
rng(7);
h = zeros(1, 64); h(1) = 1; h(11) = 0.5*exp(-1i*0.7);
mp_pass = 0;
for trial = 1:10
  w = ofdm_tx(uint8('hello openwifi'), 6);
  wc = conv(w, h);
  npow = mean(abs(w).^2) * 10^(-20/10);
  wn = wc + sqrt(npow/2)*(randn(size(wc)) + 1i*randn(size(wc)));
  [psdu, info] = ofdm_rx_sync_fxp(wn);
  if info.ok && info.service_ok && isequal(uint8(psdu), uint8('hello openwifi'))
    mp_pass = mp_pass + 1;
  end
end
g3 = (mp_pass >= 9);
if g3, pass = pass + 1; end
fprintf('FXP G3 2-ray multipath @20dB SNR: %d/10: %s\n', mp_pass, tern(g3));

% ---- 4. All 7/7 real openofdm conducted captures ----
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', ...
               'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
files = dir(fullfile(d, 'dot11a_*.dat'));
if isempty(files)
  error('No dot11a_*.dat captures found in %s', d);
end
[~, ltf] = preamble80211();
lts64 = ltf(33:96);
ltf_norm = norm(lts64);

for f = 1:numel(files)
  total = total + 1;
  fname = files(f).name;
  tok = regexp(fname, '(\d+)mbps', 'tokens');
  expect_rate = str2double(tok{1}{1});
  iq = load_capture(fullfile(d, fname));
  N = numel(iq);
  p2 = abs(iq).^2;
  ep = [0, cumsum(p2)];
  xc_raw = conv(iq, fliplr(conj(lts64)), 'valid');
  seg_pow = ep(65:N+1) - ep(1:N-63);
  xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

  cand_starts = [];
  cand_scores = [];
  for k = 2:(numel(xc) - 65)
    if xc(k) > 0.5 && xc(k) >= xc(k-1) && xc(k) >= xc(k+1) && xc(k+64) > 0.5
      st = k - 32 - 160;
      if st >= 1
        cand_starts(end+1) = st;
        cand_scores(end+1) = xc(k) + xc(k+64);
      end
    end
  end
  [~, order] = sort(cand_scores, 'descend');
  cand_starts = cand_starts(order);

  ok = false;
  best = struct('evm_db', 0, 'cfo_total_hz', 0, 'mbps', 0);
  for idx = 1:min(16, numel(cand_starts))
    st = cand_starts(idx);
    [psdu, info] = ofdm_rx_sync_fxp(iq(st:end));
    if isfield(info, 'ok') && info.ok && isfield(info, 'service_ok') && info.service_ok && numel(psdu) >= 4
      crc_calc = crc32_80211(psdu(1:end-4));
      b = double(psdu(end-3:end));
      crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
               uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
      if crc_calc == crc_rx && info.mbps == expect_rate
        ok = true;
        best = info;
        break;
      end
    end
  end
  if ok, pass = pass + 1; end
  short_name = regexprep(fname, '_qos.*$', '');
  fprintf('FXP G4 %-12s rate=%2d fcs_ok=%d evm=%.1fdB cfo=%+dHz: %s\n', ...
          short_name, best.mbps, ok, best.evm_db, round(best.cfo_total_hz), tern(ok));
end

% ---- 5. Bit-exact RTL hook checks (fft64, cordic_vec, cordic_nco, trace) ----
total = total + 1;
[ang_chk, ~] = ofdm_rx_sync_fxp([], struct('op', 'cordic_vec', 'x', 123456, 'y', -78910));
[rot_i, rot_q] = ofdm_rx_sync_fxp([], struct('op', 'cordic_nco', 'i', [500, -300], 'q', [100, 400], 'dphi', 4194));
p802 = params_80211a();
qpsk4 = [1+1i, 1-1i, -1+1i, -1-1i] / sqrt(2);
f4 = zeros(1, 64); f4(p802.idx_data) = qpsk4(mod(0:47, 4)+1); f4(p802.idx_pilot) = [1 1 1 -1];
x4 = ifft(f4, 64);
sc4 = 12000 / max(max(abs(real(x4))), max(abs(imag(x4))));
xi4 = round(real(x4) * sc4); xq4 = round(imag(x4) * sc4);
[Yi4, Yq4] = ofdm_rx_sync_fxp([], struct('op', 'fft64', 'i', xi4, 'q', xq4));
yref4 = fft(xi4 + 1i*xq4, 64) / 64.0;
fft_evm = 10*log10(mean(abs((Yi4 + 1i*Yq4) - yref4).^2) / mean(abs(yref4).^2));
[pt, it] = ofdm_rx_sync_fxp(ofdm_tx(uint8('hook-trace-check'), 12), struct('trace', true));
g5 = (ang_chk == -94917) && numel(rot_i) == 2 && numel(rot_q) == 2 && ...
     (fft_evm < -60.0) && it.ok && it.service_ok && isfield(it, 'trace') && ...
     isfield(it.trace, 'dphi_total') && numel(it.trace.Y1_i) == 64;
if g5, pass = pass + 1; end
fprintf('FXP G5 RTL bit-exact hooks (vec=%d, fft_evm=%.2fdB, trace=1): %s\n', ...
        ang_chk, fft_evm, tern(g5));

% ---- 6. Phase C3 FXP SFO & CP-slip gates (1500B 54M +-50ppm, 600B 6M +-150ppm) ----
rng(20261205);
for ppm = [50e-6, -50e-6]
  total = total + 1;
  cfo = 2.45e9 * ppm;
  body = uint8(randi([0, 255], 1, 1496));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, 54);
  wp = [zeros(1, 128), w, zeros(1, 160)];
  t_rx = (0:numel(wp)-1) * (1 + ppm);
  ws = interp1(0:numel(wp)-1, wp, t_rx, 'spline', 0) .* exp(1i*2*pi*cfo/20e6*(0:numel(wp)-1));
  [p_off, ~] = ofdm_rx_sync_fxp(ws, struct('sfo_track_en', false));
  [p_on, i_on] = ofdm_rx_sync_fxp(ws, struct('sfo_track_en', true));
  ok = ~isequal(uint8(p_off), tx_psdu) && i_on.ok && i_on.service_ok && isequal(uint8(p_on), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('FXP G6 1500B 54Mbps SFO %+.0f ppm A/B (off_eq=%d, on_ok=%d, evm=%.1fdB): %s\n', ...
          ppm*1e6, isequal(uint8(p_off), tx_psdu), ok, i_on.evm_db, tern(ok));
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
  ws = interp1(0:numel(wp)-1, wp, t_rx, 'spline', 0) .* exp(1i*2*pi*cfo/20e6*(0:numel(wp)-1));
  [p_on, i_on] = ofdm_rx_sync_fxp(ws, struct('sfo_track_en', true));
  expect_slips = (ppm > 0 && i_on.sfo_slips <= -3) || (ppm < 0 && i_on.sfo_slips >= 3);
  ok = i_on.ok && i_on.service_ok && expect_slips && isequal(uint8(p_on), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('FXP G6 800B 6Mbps SFO %+.0f ppm multi-slip (slips=%+d, est=%+.1fppm): %s\n', ...
          ppm*1e6, i_on.sfo_slips, i_on.sfo_ppm_est, tern(ok));
end

fprintf('\n== Phase-C Fixed-Point Sync/FFT Signoff: %d/%d gates passed (worst noiseless EVM=%.1f dB) ==\n', ...
        pass, total, worst_evm);
if pass ~= total || worst_evm > -34.0
  error('Phase-C fixed-point verification failed (%d/%d, worst_evm=%.1f)', pass, total, worst_evm);
end
