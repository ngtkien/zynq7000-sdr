function gen_ofdm_phy_tv(out_dir)
%GEN_OFDM_PHY_TV  Generate ofdm_phy RTL simulation test vectors (.mem) and tv_manifest.txt.
% Writes hardware-accurate 12-bit IQ (.mem, %04X%04X) and LE32 PSDU (.mem, %08X)
% test vectors to out_dir (default: <repo>/output/ofdm_phy_tv, overridable via
% OFDM_PHY_TV_DIR env var or out_dir argument):
%   1) stim1_golden24.mem / stim1_psdu.mem   : Noise + openofdm 24 Mbps capture + noise (2048 smp)
%   2) stim2_cfo80k.mem   / stim2_psdu.mem   : Noise + ofdm_tx 24 Mbps w/ FCS +80 kHz CFO + noise (1536 smp)
%   3) stim3_he_rlsig.mem                    : Noise + synthetic 802.11ax HE RL-SIG frame + noise (1024 smp)
%   4) stim4_fft_in.mem   / stim4_fft_ref.mem: 64-pt OFDM time-domain symbol & double FFT/64 ref (64 smp)
%   5) stim5..stim12 (6,9,12,18,24,36,48,54) : Corrected ofdm_tx packets across all 8 rates w/ FCS
%   6) golden_<rate>m.mem / _psdu.mem        : All 7 available openofdm conducted captures (6,9,12,18,24,36,48 Mbps;
%                                              no 54 Mbps capture exists in testing_inputs/conducted/)
%   7) stim_sfo_{p50_54m,n50_54m,p150_6m,n150_6m} : Phase C3 SFO + coupled CFO stimuli (n_samples <= 32768)
%   8) tv_manifest.txt                       : Space-separated manifest for RTL testbench $fscanf:
%                                              <name> <iq_file> <psdu_file> <n_samples> <psdu_bytes> <psdu_words> <rate_mbps>

script_dir = fileparts(mfilename('fullpath'));
addpath(script_dir);
repo_root = fullfile(script_dir, '..', '..', '..', '..');

if nargin < 1 || isempty(out_dir)
  out_dir = getenv('OFDM_PHY_TV_DIR');
  if isempty(out_dir)
    out_dir = fullfile(repo_root, 'output', 'ofdm_phy_tv');
  end
end

if ~exist(out_dir, 'dir')
  mkdir(out_dir);
end

rng(20261204);

conducted_dir = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(conducted_dir)
  conducted_dir = fullfile(repo_root, 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
if ~exist(conducted_dir, 'dir')
  error('openofdm conducted captures directory not found: %s', conducted_dir);
end

manifest_rows = {};

% -------------------------------------------------------------------------
% Stimulus 1: Noise preamble + openofdm golden 24 Mbps capture + trailing noise
% -------------------------------------------------------------------------
golden24_path = fullfile(conducted_dir, 'dot11a_24mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat');
if ~exist(golden24_path, 'file')
  error('Golden capture not found: %s', golden24_path);
end
iq_gold = load_capture(golden24_path);

% First FCS-valid packet starts at sample 12, total_pkt_smp = 1360 (24 Mbps, 138 B)
pkt1 = iq_gold(12 : 12 + 1360 + 39);  % 1400 samples (includes short post-packet tail)
pk1 = max(max(abs(real(pkt1))), max(abs(imag(pkt1))));
pkt1_12b = pkt1 * (1536.0 / pk1);

pre_noise1  = 5.0 * (randn(1, 256) + 1i * randn(1, 256));
post_noise1 = 8.0 * (randn(1, 392) + 1i * randn(1, 392));
stim1 = [pre_noise1, pkt1_12b, post_noise1];  % 256 + 1400 + 392 = 2048 samples
[s1_i, s1_q] = quantize_12b(stim1);
write_iq_mem(fullfile(out_dir, 'stim1_golden24.mem'), s1_i, s1_q);

% -------------------------------------------------------------------------
% Stimulus 2: Clean ofdm_tx 24 Mbps packet w/ IEEE 802.11 FCS + +80 kHz CFO
% -------------------------------------------------------------------------
hdr_plus_body = uint8([ ...
  hex2dec('08'), hex2dec('02'), hex2dec('00'), hex2dec('00'), ...
  hex2dec('00'), hex2dec('11'), hex2dec('22'), hex2dec('33'), hex2dec('44'), hex2dec('55'), ...
  hex2dec('00'), hex2dec('AA'), hex2dec('BB'), hex2dec('CC'), hex2dec('DD'), hex2dec('EE'), ...
  hex2dec('00'), hex2dec('11'), hex2dec('22'), hex2dec('33'), hex2dec('44'), hex2dec('55'), ...
  hex2dec('10'), hex2dec('00'), ...
  double('OFDM_PHY_C1_')]);  % 24 + 12 = 36 bytes
fcs_bytes = fcs32_le(hdr_plus_body);
psdu2 = [hdr_plus_body, fcs_bytes];  % 40 bytes -> 16+320+6=342 bits -> 4 data sym -> 720 smp

[wf2, info2] = ofdm_tx(psdu2, 24);
n2 = 0:(numel(wf2) - 1);
cfo_hz = 80000.0;
fs = 20e6;
wf2_cfo = wf2 .* exp(1i * 2 * pi * (cfo_hz / fs) * n2);
pk2 = max(max(abs(real(wf2_cfo))), max(abs(imag(wf2_cfo))));
wf2_12b = wf2_cfo * (1400.0 / pk2);

pre_noise2  = 5.0 * (randn(1, 128) + 1i * randn(1, 128));
post_noise2 = 8.0 * (randn(1, 1536 - 128 - numel(wf2_12b)) + ...
                     1i * randn(1, 1536 - 128 - numel(wf2_12b)));
stim2 = [pre_noise2, wf2_12b, post_noise2];  % 1536 samples total
[s2_i, s2_q] = quantize_12b(stim2);
write_iq_mem(fullfile(out_dir, 'stim2_cfo80k.mem'), s2_i, s2_q);

% -------------------------------------------------------------------------
% Stimulus 3: Synthetic Wi-Fi 6 (802.11ax HE) frame with RL-SIG repeat
%   L-STF (160) + L-LTF (160) + L-SIG (80) + RL-SIG (80) + HE body (160)
% -------------------------------------------------------------------------
wf_ref = ofdm_tx(uint8('WIFI6_HE_RLSIG_TEST_PAYLOAD_01'), 6);
l_stf_ltf_lsig = wf_ref(1 : 400);      % 160 L-STF + 160 L-LTF + 80 L-SIG
rlsig          = wf_ref(321 : 400);    % Exact 80-sample repeat of L-SIG
he_body        = wf_ref(401 : 560);    % Trailing 2 OFDM symbols
wf3 = [l_stf_ltf_lsig, rlsig, he_body];
pk3 = max(max(abs(real(wf3))), max(abs(imag(wf3))));
wf3_12b = wf3 * (1400.0 / pk3);

pre_noise3  = 5.0 * (randn(1, 128) + 1i * randn(1, 128));
post_noise3 = 8.0 * (randn(1, 1024 - 128 - numel(wf3_12b)) + ...
                     1i * randn(1, 1024 - 128 - numel(wf3_12b)));
stim3 = [pre_noise3, wf3_12b, post_noise3];  % 1024 samples total
[s3_i, s3_q] = quantize_12b(stim3);
write_iq_mem(fullfile(out_dir, 'stim3_he_rlsig.mem'), s3_i, s3_q);

% -------------------------------------------------------------------------
% Stimulus 4: Known 64-pt OFDM symbol for standalone ofdm_fft_sdf EVM check
% -------------------------------------------------------------------------
p = params_80211a();
qpsk_pts = [1+1i, 1-1i, -1+1i, -1-1i] / sqrt(2);
sc48 = qpsk_pts(mod(0:47, 4) + 1);
freq4 = zeros(1, 64);
freq4(p.idx_data)  = sc48;
freq4(p.idx_pilot) = [1, 1, 1, -1];
x4_time = ifft(freq4, 64);
pk4 = max(max(abs(real(x4_time))), max(abs(imag(x4_time))));
scale4 = 12000.0 / pk4;
x4_i = round(real(x4_time) * scale4);
x4_q = round(imag(x4_time) * scale4);
y4_ref = fft(x4_i + 1i * x4_q, 64) / 64.0;
y4_ref_i = round(real(y4_ref));
y4_ref_q = round(imag(y4_ref));
write_iq_mem(fullfile(out_dir, 'stim4_fft_in.mem'), x4_i, x4_q);
write_iq_mem(fullfile(out_dir, 'stim4_fft_ref.mem'), y4_ref_i, y4_ref_q);

% Self-check Stimulus 1 and Stimulus 2 with ofdm_rx_sync_fxp
[psdu1_rx, r1] = ofdm_rx_sync_fxp(double(s1_i) + 1i * double(s1_q));
[psdu2_rx, r2] = ofdm_rx_sync_fxp(double(s2_i) + 1i * double(s2_q));
if ~r1.ok || ~r1.service_ok || r1.mbps ~= 24 || ~check_fcs(psdu1_rx)
  error('Stimulus 1 self-check failed');
end
if ~r2.ok || ~r2.service_ok || ~isequal(uint8(psdu2_rx), psdu2)
  error('Stimulus 2 self-check failed');
end
write_psdu_le32_mem(fullfile(out_dir, 'stim1_psdu.mem'), uint8(psdu1_rx));
write_psdu_le32_mem(fullfile(out_dir, 'stim2_psdu.mem'), psdu2);
manifest_rows{end+1} = {'stim1_golden24', 'stim1_golden24.mem', 'stim1_psdu.mem', numel(stim1), numel(psdu1_rx), ceil(numel(psdu1_rx)/4), 24};
manifest_rows{end+1} = {'stim2_cfo80k',   'stim2_cfo80k.mem',   'stim2_psdu.mem', numel(stim2), numel(psdu2),    ceil(numel(psdu2)/4),    24};

% -------------------------------------------------------------------------
% Corrected ofdm_tx Stimuli across all 8 rates: 6, 9, 12, 18, 24, 36, 48, 54 Mbps
% -------------------------------------------------------------------------
tx_specs = {
  'stim5_6m',  'stim5_6m.mem',  'stim5_6m_psdu.mem',  'OFDM_C2_06M_', 33,  6, 1792;
  'stim6_12m', 'stim6_12m.mem', 'stim6_12m_psdu.mem', 'OFDM_C2_12M_', 41, 12, 1536;
  'stim7_36m', 'stim7_36m.mem', 'stim7_36m_psdu.mem', 'OFDM_C2_36M_', 61, 36, 1024;
  'stim8_48m', 'stim8_48m.mem', 'stim8_48m_psdu.mem', 'OFDM_C2_48M_', 73, 48, 1024;
  'stim9_54m', 'stim9_54m.mem', 'stim9_54m_psdu.mem', 'OFDM_C2_54M_', 82, 54, 1024;
  'stim10_9m', 'stim10_9m.mem', 'stim10_9m_psdu.mem', 'OFDM_C2_09M_', 37,  9, 1536;
  'stim11_18m','stim11_18m.mem','stim11_18m_psdu.mem','OFDM_C2_18M_', 49, 18, 1280;
  'stim12_24m','stim12_24m.mem','stim12_24m_psdu.mem','OFDM_C2_24M_', 55, 24, 1280;
};
for k = 1:size(tx_specs, 1)
  name_k = tx_specs{k, 1}; iq_f = tx_specs{k, 2}; ps_f = tx_specs{k, 3};
  pref_k = tx_specs{k, 4}; nb_k = tx_specs{k, 5}; rate_k = tx_specs{k, 6}; tsmp_k = tx_specs{k, 7};
  [~, psdu_k] = gen_rate_tv(out_dir, iq_f, ps_f, pref_k, nb_k, rate_k, tsmp_k, 0.0);
  if tsmp_k > 16384 || numel(psdu_k) > 2044
    error('%s exceeds RTL bounds', name_k);
  end
  manifest_rows{end+1} = {name_k, iq_f, ps_f, tsmp_k, numel(psdu_k), ceil(numel(psdu_k)/4), rate_k}; %#ok<AGROW>
end

% -------------------------------------------------------------------------
% Real openofdm conducted captures for every available 802.11a rate (6..48 Mbps)
% -------------------------------------------------------------------------
[~, ltf_ref] = preamble80211();
lts64 = ltf_ref(33:96);
ltf_norm = norm(lts64);

avail_rates = [6, 9, 12, 18, 24, 36, 48];
for ri = 1:numel(avail_rates)
  rate_r = avail_rates(ri);
  pat = sprintf('dot11a_%dmbps_*.dat', rate_r);
  hits = dir(fullfile(conducted_dir, pat));
  if isempty(hits)
    error('Missing conducted capture matching %s', pat);
  end
  iq = load_capture(fullfile(conducted_dir, hits(1).name));
  N = numel(iq);
  ep = [0, cumsum(abs(iq).^2)];
  xc_raw = conv(iq, fliplr(conj(lts64)), 'valid');
  seg_pow = ep(65:N+1) - ep(1:N-63);
  xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

  cand_starts = [];
  cand_scores = [];
  for k = 2:(numel(xc) - 65)
    if xc(k) > 0.5 && xc(k) >= xc(k-1) && xc(k) >= xc(k+1) && xc(k+64) > 0.5
      st = k - 32 - 160;
      if st >= 1
        cand_starts(end+1) = st; %#ok<AGROW>
        cand_scores(end+1) = xc(k) + xc(k+64); %#ok<AGROW>
      end
    end
  end
  [~, order] = sort(cand_scores, 'descend');
  cand_starts = cand_starts(order);

  picked = false;
  for idx = 1:min(16, numel(cand_starts))
    st = cand_starts(idx);
    [psdu_g, info_g] = ofdm_rx(iq(st:end));
    if isfield(info_g, 'ok') && info_g.ok && isfield(info_g, 'service_ok') && ...
       info_g.service_ok && info_g.mbps == rate_r && check_fcs(psdu_g)
      ri_p = find([p.rates.mbps] == rate_r, 1);
      nsym_g = ceil((16 + info_g.nbytes*8 + 6) / p.rates(ri_p).ndbps);
      pkt_len_g = (info_g.ltf_start - 1) + 128 + 80 * (1 + nsym_g);
      end_idx = min(N, st + pkt_len_g + 47);
      pkt_seg = iq(st : end_idx);
      pk_g = max(max(abs(real(pkt_seg))), max(abs(imag(pkt_seg))));
      pkt_12b = pkt_seg * (1536.0 / pk_g);
      pre_n = 5.0 * (randn(1, 128) + 1i * randn(1, 128));
      post_n = 8.0 * (randn(1, 256) + 1i * randn(1, 256));
      stim_g = [pre_n, pkt_12b, post_n];
      [sg_i, sg_q] = quantize_12b(stim_g);

      [psdu_chk, info_chk] = ofdm_rx_sync_fxp(double(sg_i) + 1i * double(sg_q));
      if ~info_chk.ok || ~info_chk.service_ok || info_chk.mbps ~= rate_r || ...
         ~isequal(uint8(psdu_chk), uint8(psdu_g))
        error('golden_%dm self-check failed in ofdm_rx_sync_fxp', rate_r);
      end

      iq_name = sprintf('golden_%dm.mem', rate_r);
      psdu_name = sprintf('golden_%dm_psdu.mem', rate_r);
      write_iq_mem(fullfile(out_dir, iq_name), sg_i, sg_q);
      write_psdu_le32_mem(fullfile(out_dir, psdu_name), uint8(psdu_g));
      if numel(stim_g) > 16384 || numel(psdu_g) > 2044
        error('golden_%dm exceeds RTL bounds (smp=%d, bytes=%d)', rate_r, numel(stim_g), numel(psdu_g));
      end
      manifest_rows{end+1} = {sprintf('golden_%dm', rate_r), iq_name, psdu_name, ...
                              numel(stim_g), numel(psdu_g), ceil(numel(psdu_g)/4), rate_r}; %#ok<AGROW>
      picked = true;
      break;
    end
  end
  if ~picked
    error('Failed to extract FCS-valid packet from %s', hits(1).name);
  end
end

% -------------------------------------------------------------------------
% Phase C3 SFO + coupled CFO stimuli (max 32768 samples, <= 2044 PSDU bytes)
% -------------------------------------------------------------------------
sfo_specs = {
  'stim_sfo_p50_54m',  'stim_sfo_p50_54m.mem',  'stim_sfo_p50_54m_psdu.mem',  'SFO_P50_54M_',  1496, 54,  50e-6, 5200;
  'stim_sfo_n50_54m',  'stim_sfo_n50_54m.mem',  'stim_sfo_n50_54m_psdu.mem',  'SFO_N50_54M_',  1496, 54, -50e-6, 5200;
  'stim_sfo_p150_6m',  'stim_sfo_p150_6m.mem',  'stim_sfo_p150_6m_psdu.mem',  'SFO_P150_06M_',  796,  6, 150e-6, 22400;
  'stim_sfo_n150_6m',  'stim_sfo_n150_6m.mem',  'stim_sfo_n150_6m_psdu.mem',  'SFO_N150_06M_',  796,  6,-150e-6, 22400;
};
for k = 1:size(sfo_specs, 1)
  name_k = sfo_specs{k, 1}; iq_f = sfo_specs{k, 2}; ps_f = sfo_specs{k, 3};
  pref_k = sfo_specs{k, 4}; nb_k = sfo_specs{k, 5}; rate_k = sfo_specs{k, 6};
  ppm_k  = sfo_specs{k, 7}; tsmp_k = sfo_specs{k, 8};
  psdu_k = gen_sfo_tv(out_dir, iq_f, ps_f, pref_k, nb_k, rate_k, ppm_k, tsmp_k);
  if tsmp_k > 32768 || numel(psdu_k) > 2044
    error('%s exceeds RTL bounds', name_k);
  end
  manifest_rows{end+1} = {name_k, iq_f, ps_f, tsmp_k, numel(psdu_k), ceil(numel(psdu_k)/4), rate_k}; %#ok<AGROW>
end

% Write space-separated tv_manifest.txt for RTL $fscanf
mfh = fopen(fullfile(out_dir, 'tv_manifest.txt'), 'w');
if mfh < 0
  error('Cannot write tv_manifest.txt in %s', out_dir);
end
for k = 1:numel(manifest_rows)
  row = manifest_rows{k};
  fprintf(mfh, '%s %s %s %d %d %d %d\n', row{1}, row{2}, row{3}, row{4}, row{5}, row{6}, row{7});
end
fclose(mfh);

fprintf('gen_ofdm_phy_tv: wrote %d manifest entries + stim3/stim4 to %s\n', numel(manifest_rows), out_dir);
end

function [info, psdu] = gen_rate_tv(out_dir, iq_name, psdu_name, prefix, n_body, mbps, total_smp, cfo_hz)
body = zeros(1, n_body, 'uint8');
prefix_u8 = uint8(double(prefix));
np = min(n_body, numel(prefix_u8));
body(1:np) = prefix_u8(1:np);
for k = (np + 1):n_body
  body(k) = uint8(mod(k * 17 + mbps * 3 + 5, 256));
end
psdu = [body, fcs32_le(body)];

[wf, info] = ofdm_tx(psdu, mbps);
if cfo_hz ~= 0.0
  n = 0:(numel(wf) - 1);
  wf = wf .* exp(1i * 2 * pi * (cfo_hz / 20e6) * n);
end
pk = max(max(abs(real(wf))), max(abs(imag(wf))));
wf_12b = wf * (1400.0 / pk);

n_pre = 128;
n_post = total_smp - n_pre - numel(wf_12b);
if n_post < 64
  error('total_smp=%d too small for rate %d Mbps (wf=%d)', total_smp, mbps, numel(wf_12b));
end
pre_noise  = 5.0 * (randn(1, n_pre)  + 1i * randn(1, n_pre));
post_noise = 8.0 * (randn(1, n_post) + 1i * randn(1, n_post));
stim = [pre_noise, wf_12b, post_noise];
[si, sq] = quantize_12b(stim);

[psdu_rx, rx_info] = ofdm_rx_sync_fxp(double(si) + 1i * double(sq));
if ~rx_info.ok || ~rx_info.service_ok || rx_info.mbps ~= mbps || ~isequal(uint8(psdu_rx), psdu)
  error('Multi-rate self-check failed at %d Mbps', mbps);
end

write_iq_mem(fullfile(out_dir, iq_name), si, sq);
write_psdu_le32_mem(fullfile(out_dir, psdu_name), psdu);
end

function psdu = gen_sfo_tv(out_dir, iq_name, psdu_name, prefix, n_body, mbps, ppm, total_smp)
body = zeros(1, n_body, 'uint8');
prefix_u8 = uint8(double(prefix));
np = min(n_body, numel(prefix_u8));
body(1:np) = prefix_u8(1:np);
for k = (np + 1):n_body
  body(k) = uint8(mod(k * 29 + mbps * 7 + 13, 256));
end
psdu = [body, fcs32_le(body)];

[wf, ~] = ofdm_tx(psdu, mbps);
wp_pad = [zeros(1, 64), wf, zeros(1, 160)];
t_rx = (0:(numel(wp_pad) - 1)) * (1.0 + ppm);
wf_sfo = interp1(0:(numel(wp_pad) - 1), wp_pad, t_rx, 'spline', 0);
cfo_hz = 2.45e9 * ppm;
wf_sfo = wf_sfo .* exp(1i * 2 * pi * (cfo_hz / 20e6) * (0:(numel(wf_sfo) - 1)));
% Trim leading zero pad back to 16 samples before STF while keeping trailing guard
wf_sfo = wf_sfo(49 : 48 + numel(wf) + 96);
pk = max(max(abs(real(wf_sfo))), max(abs(imag(wf_sfo))));
wf_12b = wf_sfo * (1400.0 / pk);

n_pre = 128;
n_post = total_smp - n_pre - numel(wf_12b);
if n_post < 48
  error('total_smp=%d too small for SFO vector %s (wf_sfo=%d)', total_smp, iq_name, numel(wf_12b));
end
pre_noise  = 5.0 * (randn(1, n_pre)  + 1i * randn(1, n_pre));
post_noise = 8.0 * (randn(1, n_post) + 1i * randn(1, n_post));
stim = [pre_noise, wf_12b, post_noise];
[si, sq] = quantize_12b(stim);

[psdu_rx, rx_info] = ofdm_rx_sync_fxp(double(si) + 1i * double(sq), struct('sfo_track_en', true));
if ~rx_info.ok || ~rx_info.service_ok || rx_info.mbps ~= mbps || ~isequal(uint8(psdu_rx), psdu)
  error('SFO vector self-check failed for %s', iq_name);
end
if mbps == 54
  [psdu_off, ~] = ofdm_rx_sync_fxp(double(si) + 1i * double(sq), struct('sfo_track_en', false));
  if isequal(uint8(psdu_off), psdu)
    error('SFO A/B sanity check failed: %s decoded without SFO tracking', iq_name);
  end
end

write_iq_mem(fullfile(out_dir, iq_name), si, sq);
write_psdu_le32_mem(fullfile(out_dir, psdu_name), psdu);
end

function fcs_bytes = fcs32_le(body)
fcs_u32 = double(crc32_80211(body));
fcs_bytes = uint8([ ...
  mod(fcs_u32, 256), ...
  mod(floor(fcs_u32 / 256), 256), ...
  mod(floor(fcs_u32 / 65536), 256), ...
  mod(floor(fcs_u32 / 16777216), 256)]);
end

function ok = check_fcs(psdu)
ok = false;
if numel(psdu) < 5
  return;
end
crc_calc = crc32_80211(psdu(1:end-4));
b = double(psdu(end-3:end));
crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
         uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
ok = (crc_calc == crc_rx);
end

function write_psdu_le32_mem(filepath, psdu_bytes)
fh = fopen(filepath, 'w');
if fh < 0
  error('Cannot open %s for writing', filepath);
end
nbytes = numel(psdu_bytes);
nwords = ceil(nbytes / 4);
for w = 0:(nwords - 1)
  b0 = double(psdu_bytes(w * 4 + 1));
  b1 = 0; b2 = 0; b3 = 0;
  if (w * 4 + 2) <= nbytes, b1 = double(psdu_bytes(w * 4 + 2)); end
  if (w * 4 + 3) <= nbytes, b2 = double(psdu_bytes(w * 4 + 3)); end
  if (w * 4 + 4) <= nbytes, b3 = double(psdu_bytes(w * 4 + 4)); end
  word = b0 + 256 * b1 + 65536 * b2 + 16777216 * b3;
  fprintf(fh, '%08X\n', word);
end
fclose(fh);
end

function [iq_i, iq_q] = quantize_12b(z)
iq_i = min(2047, max(-2048, round(real(z))));
iq_q = min(2047, max(-2048, round(imag(z))));
end

function write_iq_mem(filepath, iq_i, iq_q)
fh = fopen(filepath, 'w');
if fh < 0
  error('Cannot open %s for writing', filepath);
end
for k = 1:numel(iq_i)
  ui = mod(round(double(iq_i(k))), 65536);
  uq = mod(round(double(iq_q(k))), 65536);
  fprintf(fh, '%04X%04X\n', ui, uq);
end
fclose(fh);
end
