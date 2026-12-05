%TEST_RESEARCH_MIMO_2X2  Verification gates for 1x2 MRC and 2x2 Alamouti MIMO-OFDM.
% Gates:
%   G1: Noiseless 1x2 MRC and 2x2 Alamouti pass FCS-32 bit-exactly across 6, 24, 54 Mbps
%       (plus full 6..54 Mbps sweep and hard demapper80211+viterbi80211 cross-check).
%   G2: 1x2 MRC achieves >= 2.5 dB post-combiner SNR and EVM improvement over 1x1 SISO in AWGN.
%   G3: In severe 2-tap frequency-selective multipath fading where 1x1 SISO 24/54 Mbps
%       fails FCS or has high PER, 1x2 MRC and 2x2 Alamouti achieve clean FCS-32 recovery.
clear; addpath('.');
rng(20261205);

pass = 0;
total = 0;

% =========================================================================
% G1: Noiseless 1x2 MRC & 2x2 Alamouti bit-exact FCS-32 across 6..54 Mbps
% =========================================================================
rates_g1 = [6, 9, 12, 18, 24, 36, 48, 54];
g1_core_rates = [6, 24, 54];

% Non-trivial complex 2x2 flat matrix (unit-power rows) + CFO
H_g1 = [0.80*exp(1i*0.3), 0.60*exp(-1i*0.9); ...
        0.60*exp(1i*1.2), 0.80*exp(-1i*0.4)];

g1_mrc_ok = true;
g1_ala_ok = true;
g1_hard_ok = true;

for idx = 1:numel(rates_g1)
  r = rates_g1(idx);
  n_body = 75 + idx * 9;   % exercises odd/even symbol counts
  body = uint8(randi([0, 255], 1, n_body));
  body(1:16) = uint8(randi([128, 255], 1, 16));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  pre_pad = randi([40, 180]);
  post_pad = randi([40, 100]);

  % --- 1x2 MRC noiseless ---
  w1 = ofdm_mimo_2x2('tx_1x2', tx_psdu, r);
  rx0_mrc = H_g1(1, 1) * [zeros(1, pre_pad), w1, zeros(1, post_pad)];
  rx1_mrc = H_g1(2, 1) * [zeros(1, pre_pad), w1, zeros(1, post_pad)];
  [psdu_mrc, info_mrc] = ofdm_mimo_2x2('rx_1x2', rx0_mrc, rx1_mrc);
  ok_mrc = info_mrc.ok && info_mrc.service_ok && info_mrc.fcs_ok && ...
           info_mrc.mbps == r && isequal(uint8(psdu_mrc), tx_psdu);
  if ~ok_mrc
    g1_mrc_ok = false;
    err_s = 'unknown';
    if isfield(info_mrc, 'err'), err_s = info_mrc.err; end
    fprintf('G1 1x2 MRC FAIL at %d Mbps: %s\n', r, err_s);
  end

  % --- 2x2 Alamouti noiseless ---
  tx_mat = ofdm_mimo_2x2('tx_2x2', tx_psdu, r);
  tx0_p = [zeros(1, pre_pad), tx_mat(1, :), zeros(1, post_pad)];
  tx1_p = [zeros(1, pre_pad), tx_mat(2, :), zeros(1, post_pad)];
  rx0_ala = H_g1(1, 1) * tx0_p + H_g1(1, 2) * tx1_p;
  rx1_ala = H_g1(2, 1) * tx0_p + H_g1(2, 2) * tx1_p;
  [psdu_ala, info_ala] = ofdm_mimo_2x2('rx_2x2', rx0_ala, rx1_ala);
  ok_ala = info_ala.ok && info_ala.service_ok && info_ala.fcs_ok && ...
           info_ala.mbps == r && isequal(uint8(psdu_ala), tx_psdu);
  if ~ok_ala
    g1_ala_ok = false;
    err_s = 'unknown';
    if isfield(info_ala, 'err'), err_s = info_ala.err; end
    fprintf('G1 2x2 Alamouti FAIL at %d Mbps: %s\n', r, err_s);
  end

  % --- Hard-decision demapper80211+viterbi80211 cross-check on core rates ---
  if ismember(r, g1_core_rates)
    opts_hard = struct('soft_csi', false);
    [psdu_mh, info_mh] = ofdm_mimo_2x2('rx_1x2', rx0_mrc, rx1_mrc, opts_hard);
    [psdu_ah, info_ah] = ofdm_mimo_2x2('rx_2x2', rx0_ala, rx1_ala, opts_hard);
    if ~(info_mh.ok && info_mh.fcs_ok && isequal(uint8(psdu_mh), tx_psdu) && ...
         info_ah.ok && info_ah.fcs_ok && isequal(uint8(psdu_ah), tx_psdu))
      g1_hard_ok = false;
      fprintf('G1 hard-Viterbi cross-check FAIL at %d Mbps\n', r);
    end
  end
end

total = total + 1;
g1_pass = g1_mrc_ok && g1_ala_ok && g1_hard_ok;
if g1_pass, pass = pass + 1; end
fprintf('G1 Noiseless 1x2 MRC & 2x2 Alamouti (6..54 Mbps incl. 6/24/54): %s\n', tern(g1_pass));

% =========================================================================
% G2: 1x2 MRC >= 2.5 dB post-combiner SNR and EVM gain over 1x1 SISO in AWGN
% =========================================================================
ntrials_g2 = 20;
snr_awgn_db = 15;
siso_evm = zeros(1, ntrials_g2);
mrc_evm  = zeros(1, ntrials_g2);
siso_snr = zeros(1, ntrials_g2);
mrc_snr  = zeros(1, ntrials_g2);
g2_fcs_ok = 0;

for tr = 1:ntrials_g2
  body = uint8(randi([0, 255], 1, 128));
  body(1:16) = uint8(randi([128, 255], 1, 16));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_mimo_2x2('tx_1x2', tx_psdu, 24);
  pre_pad = randi([50, 150]);
  wp = [zeros(1, pre_pad), w, zeros(1, 60)];
  npow = mean(abs(w).^2) * 10^(-snr_awgn_db / 10);

  n0 = sqrt(npow / 2) * (randn(size(wp)) + 1i * randn(size(wp)));
  n1 = sqrt(npow / 2) * (randn(size(wp)) + 1i * randn(size(wp)));
  rx0 = wp + n0;
  rx1 = wp * exp(1i * 0.7) + n1;

  [psdu_s, info_s] = ofdm_rx(rx0);
  [psdu_m, info_m] = ofdm_mimo_2x2('rx_1x2', rx0, rx1);

  if ~info_s.ok || ~info_m.ok
    error('G2 sync/decode failed at trial %d', tr);
  end
  siso_evm(tr) = info_s.evm_db;
  mrc_evm(tr)  = info_m.evm_db;
  siso_snr(tr) = info_s.snr_proxy_db;
  mrc_snr(tr)  = info_m.post_snr_db;
  if info_m.service_ok && info_m.fcs_ok && isequal(uint8(psdu_m), tx_psdu)
    g2_fcs_ok = g2_fcs_ok + 1;
  end
end

evm_gain_db = mean(siso_evm - mrc_evm);
snr_gain_db = mean(mrc_snr - siso_snr);
total = total + 1;
g2_pass = (evm_gain_db >= 2.5) && (snr_gain_db >= 2.5) && (g2_fcs_ok == ntrials_g2);
if g2_pass, pass = pass + 1; end
fprintf('G2 AWGN 15 dB @24Mbps (%d trials): EVM gain = %+.2f dB, SNR gain = %+.2f dB, MRC FCS %d/%d: %s\n', ...
        ntrials_g2, evm_gain_db, snr_gain_db, g2_fcs_ok, ntrials_g2, tern(g2_pass));

% =========================================================================
% G3: Severe 2-tap frequency-selective multipath fading (24 & 54 Mbps)
% =========================================================================
% Two-tap channels within 16-sample CP with ~28 dB spectral notches at distinct bins:
h00 = [1, zeros(1, 7),  0.92 * exp(1i *  0.4)]; h00 = h00 / norm(h00);
h01 = [1, zeros(1, 4),  0.92 * exp(1i * -1.1)]; h01 = h01 / norm(h01);
h10 = [1, zeros(1, 10), 0.90 * exp(1i *  1.7)]; h10 = h10 / norm(h10);
h11 = [1, zeros(1, 2),  0.90 * exp(1i * -2.2)]; h11 = h11 / norm(h11);

g3_rates = [24, 54];
g3_snrs  = [15, 22];   % ~3 dB above AWGN threshold for 16QAM-1/2 and 64QAM-3/4
ntrials_g3 = 10;

for ridx = 1:numel(g3_rates)
  r = g3_rates(ridx);
  snr_mp_db = g3_snrs(ridx);
  siso_ok_cnt = 0;
  mrc_ok_cnt  = 0;
  ala_ok_cnt  = 0;

  for tr = 1:ntrials_g3
    body = uint8(randi([0, 255], 1, 120));
    body(1:16) = uint8(randi([128, 255], 1, 16));
    fcs = crc32_80211(body);
    tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
    pre_pad = randi([50, 160]);
    post_pad = 60;

    % --- 1x1 SISO & 1x2 MRC share exact same TX waveform and rx0 channel h00 ---
    w = ofdm_mimo_2x2('tx_1x2', tx_psdu, r);
    wp = [zeros(1, pre_pad), w, zeros(1, post_pad)];
    npow = mean(abs(w).^2) * 10^(-snr_mp_db / 10);

    rx0_mp = conv(wp, h00); rx0_mp = rx0_mp(1:numel(wp));
    rx1_mp = conv(wp, h01); rx1_mp = rx1_mp(1:numel(wp));
    rx0_mp = rx0_mp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));
    rx1_mp = rx1_mp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));

    [psdu_s, info_s] = ofdm_rx(rx0_mp);
    if info_s.ok && isfield(info_s, 'service_ok') && info_s.service_ok && numel(psdu_s) == numel(tx_psdu)
      crc_calc = crc32_80211(psdu_s(1:end-4));
      b = double(psdu_s(end-3:end));
      crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
               uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
      if (crc_calc == crc_rx) && isequal(uint8(psdu_s), tx_psdu)
        siso_ok_cnt = siso_ok_cnt + 1;
      end
    end

    [psdu_m, info_m] = ofdm_mimo_2x2('rx_1x2', rx0_mp, rx1_mp);
    if info_m.ok && info_m.service_ok && info_m.fcs_ok && isequal(uint8(psdu_m), tx_psdu)
      mrc_ok_cnt = mrc_ok_cnt + 1;
    end

    % --- 2x2 Alamouti over 2x2 severe 2-tap frequency-selective matrix ---
    tx_mat = ofdm_mimo_2x2('tx_2x2', tx_psdu, r);
    t0 = [zeros(1, pre_pad), tx_mat(1, :), zeros(1, post_pad)];
    t1 = [zeros(1, pre_pad), tx_mat(2, :), zeros(1, post_pad)];
    npow_2x2 = mean(abs(tx_mat(1, :)).^2 + abs(tx_mat(2, :)).^2) * 10^(-snr_mp_db / 10);

    c00 = conv(t0, h00); c01 = conv(t1, h01);
    y0 = c00(1:numel(t0)) + c01(1:numel(t0));
    c10 = conv(t0, h10); c11 = conv(t1, h11);
    y1 = c10(1:numel(t0)) + c11(1:numel(t0));
    y0 = y0 + sqrt(npow_2x2/2)*(randn(size(t0)) + 1i*randn(size(t0)));
    y1 = y1 + sqrt(npow_2x2/2)*(randn(size(t0)) + 1i*randn(size(t0)));

    [psdu_a, info_a] = ofdm_mimo_2x2('rx_2x2', y0, y1);
    if info_a.ok && info_a.service_ok && info_a.fcs_ok && isequal(uint8(psdu_a), tx_psdu)
      ala_ok_cnt = ala_ok_cnt + 1;
    end
  end

  total = total + 1;
  g3_r_pass = (siso_ok_cnt <= 3) && (mrc_ok_cnt == ntrials_g3) && (ala_ok_cnt == ntrials_g3);
  if g3_r_pass, pass = pass + 1; end
  fprintf('G3 2-tap multipath @%2d Mbps (%d dB SNR): 1x1 SISO %d/%d, 1x2 MRC %d/%d, 2x2 Alamouti %d/%d: %s\n', ...
          r, snr_mp_db, siso_ok_cnt, ntrials_g3, mrc_ok_cnt, ntrials_g3, ala_ok_cnt, ntrials_g3, tern(g3_r_pass));
end

fprintf('\n== %d/%d gates passed ==\n', pass, total);
if pass ~= total
  error('test_research_mimo_2x2 failed (%d/%d gates passed)', pass, total);
end
