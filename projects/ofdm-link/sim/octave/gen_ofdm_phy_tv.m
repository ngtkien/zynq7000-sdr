function gen_ofdm_phy_tv(out_dir)
%GEN_OFDM_PHY_TV  Generate Phase C1 ofdm_phy simulation test vectors (.mem).
% Generates 4 hardware-accurate test vector sets in out_dir (default: /tmp/ofdm_phy_tv):
%   1) stim1_golden24.mem : Noise + real openofdm 24 Mbps capture (12-bit ADC) + noise (2048 smp)
%   2) stim2_cfo80k.mem   : Noise + generated 24 Mbps 802.11a frame w/ FCS +80 kHz CFO + noise (1536 smp)
%   3) stim3_he_rlsig.mem : Noise + synthetic 802.11ax HE frame (L-STF/L-LTF/L-SIG/RL-SIG) + noise (1024 smp)
%   4) stim4_fft_in.mem   : Known 64-pt OFDM time-domain symbol for standalone ofdm_fft_sdf (64 smp)
%      stim4_fft_ref.mem  : Exact double-precision FFT(in)/64 reference (64 smp)

if nargin < 1 || isempty(out_dir)
  out_dir = getenv('OFDM_PHY_TV_DIR');
  if isempty(out_dir)
    out_dir = '/tmp/ofdm_phy_tv';
  end
end

script_dir = fileparts(mfilename('fullpath'));
addpath(script_dir);

if ~exist(out_dir, 'dir')
  mkdir(out_dir);
end

rng(20261204);

% -------------------------------------------------------------------------
% Stimulus 1: Noise preamble + openofdm golden 24 Mbps capture + trailing noise
% -------------------------------------------------------------------------
golden_path = fullfile(script_dir, '..', '..', '..', '..', ...
  'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted', ...
  'dot11a_24mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat');
if ~exist(golden_path, 'file')
  error('Golden capture not found: %s', golden_path);
end
iq_gold = load_capture(golden_path);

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
fcs_u32 = double(crc32_80211(hdr_plus_body));
fcs_bytes = uint8([ ...
  mod(fcs_u32, 256), ...
  mod(floor(fcs_u32 / 256), 256), ...
  mod(floor(fcs_u32 / 65536), 256), ...
  mod(floor(fcs_u32 / 16777216), 256)]);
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
% Scale time-domain peak to ~12000 in signed 16-bit (headroom for R2^2SDF butterflies)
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
if ~r1.ok || ~r1.service_ok || r1.mbps ~= 24
  error('Stimulus 1 self-check failed');
end
if ~r2.ok || ~r2.service_ok || ~isequal(uint8(psdu2_rx), psdu2)
  error('Stimulus 2 self-check failed');
end
write_psdu_le32_mem(fullfile(out_dir, 'stim1_psdu.mem'), uint8(psdu1_rx));
write_psdu_le32_mem(fullfile(out_dir, 'stim2_psdu.mem'), psdu2);

% -------------------------------------------------------------------------
% Multi-rate Phase C2 Stimuli: 6, 12, 36, 48, 54 Mbps with IEEE 802.11 FCS
% -------------------------------------------------------------------------
[info5, psdu5] = gen_rate_tv(out_dir, 'stim5_6m.mem',  'stim5_6m_psdu.mem',  'OFDM_C2_06M_', 33,  6, 1792, 0.0);
[info6, psdu6] = gen_rate_tv(out_dir, 'stim6_12m.mem', 'stim6_12m_psdu.mem', 'OFDM_C2_12M_', 41, 12, 1536, 0.0);
[info7, psdu7] = gen_rate_tv(out_dir, 'stim7_36m.mem', 'stim7_36m_psdu.mem', 'OFDM_C2_36M_', 61, 36, 1024, 0.0);
[info8, psdu8] = gen_rate_tv(out_dir, 'stim8_48m.mem', 'stim8_48m_psdu.mem', 'OFDM_C2_48M_', 73, 48, 1024, 0.0);
[info9, psdu9] = gen_rate_tv(out_dir, 'stim9_54m.mem', 'stim9_54m_psdu.mem', 'OFDM_C2_54M_', 82, 54, 1024, 0.0);

fprintf('gen_ofdm_phy_tv: wrote 12 .mem files + 7 PSDU reference files to %s\n', out_dir);
fprintf('  stim1_golden24.mem : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps, cfo=%+.1f Hz)\n', ...
        numel(stim1), 1360, numel(psdu1_rx), r1.mbps, r1.cfo_total_hz);
fprintf('  stim2_cfo80k.mem   : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps, cfo_inj=+%.0f Hz, fxp_est=%+.1f Hz)\n', ...
        numel(stim2), info2.total_samples, numel(psdu2), info2.mbps, cfo_hz, r2.cfo_total_hz);
fprintf('  stim3_he_rlsig.mem : %d smp (L-STF+L-LTF+L-SIG+RL-SIG+%d HE smp)\n', ...
        numel(stim3), numel(he_body));
fprintf('  stim4_fft_in/ref   : 64 smp (max_in=%d, max_ref=%d)\n', ...
        max(max(abs(x4_i)), max(abs(x4_q))), max(max(abs(y4_ref_i)), max(abs(y4_ref_q))));
fprintf('  stim5_6m.mem       : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps)\n', 1792, info5.total_samples, numel(psdu5), info5.mbps);
fprintf('  stim6_12m.mem      : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps)\n', 1536, info6.total_samples, numel(psdu6), info6.mbps);
fprintf('  stim7_36m.mem      : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps)\n', 1024, info7.total_samples, numel(psdu7), info7.mbps);
fprintf('  stim8_48m.mem      : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps)\n', 1024, info8.total_samples, numel(psdu8), info8.mbps);
fprintf('  stim9_54m.mem      : %d smp (pkt_len=%d, psdu=%d B, rate=%d Mbps)\n', 1024, info9.total_samples, numel(psdu9), info9.mbps);
end

function [info, psdu] = gen_rate_tv(out_dir, iq_name, psdu_name, prefix, n_body, mbps, total_smp, cfo_hz)
body = zeros(1, n_body, 'uint8');
prefix_u8 = uint8(double(prefix));
np = min(n_body, numel(prefix_u8));
body(1:np) = prefix_u8(1:np);
for k = (np + 1):n_body
  body(k) = uint8(mod(k * 17 + mbps * 3 + 5, 256));
end
fcs_u32 = double(crc32_80211(body));
fcs_bytes = uint8([ ...
  mod(fcs_u32, 256), ...
  mod(floor(fcs_u32 / 256), 256), ...
  mod(floor(fcs_u32 / 65536), 256), ...
  mod(floor(fcs_u32 / 16777216), 256)]);
psdu = [body, fcs_bytes];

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
