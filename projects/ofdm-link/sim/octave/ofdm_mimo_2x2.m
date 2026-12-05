function [out1, out2] = ofdm_mimo_2x2(mode, varargin)
%OFDM_MIMO_2X2  Dual-channel MIMO-OFDM reference for PlutoSky AD9361 (ch0+ch1).
% Targets dual AD9361 RF chains (ch0+ch1, extending user_slot_ofdm_phy.v) over
% the IEEE 802.11a/g 20 MHz 64-FFT PHY (6..54 Mbps).
%
% Modes:
%   [waveform, info] = ofdm_mimo_2x2('tx_1x2', payload_bytes, mbps [, seed])
%       Standard 1-TX IEEE 802.11a/g waveform via ofdm_tx for 1x2 SIMO MRC.
%
%   [psdu, info] = ofdm_mimo_2x2('rx_1x2', rx0, rx1 [, opts])
%   [psdu, info] = ofdm_mimo_2x2('rx_1x2', rx_2xN [, opts])
%       1x2 SIMO Maximal Ratio Combining (MRC):
%       X_hat = (conj(H0).*Y0 + conj(H1).*Y1) ./ (|H0|^2 + |H1|^2)
%       with |H0|^2 + |H1|^2 soft CSI weights into demapper/deinterleaver/
%       Viterbi/descrambler/CRC-32 across 6..54 Mbps.
%
%   [tx_mat, info] = ofdm_mimo_2x2('tx_2x2', payload_bytes, mbps [, seed [, opts]])
%       2x2 Alamouti STBC transmitter returning 2xN baseband matrix [tx0; tx1]:
%       - STF (160 smp, 4-sample cyclic shift on tx1 to avoid STF nulls)
%       - Orthogonal 2-TX LTF ([L, L; L, -L] with per-symbol CPs, 176 smp)
%       - Alamouti-coded SIGNAL pair (2 OFDM symbols)
%       - Alamouti-coded DATA pairs ([X0, X1; -conj(X1), conj(X0)])
%
%   [psdu, info] = ofdm_mimo_2x2('rx_2x2', rx0, rx1 [, opts])
%   [psdu, info] = ofdm_mimo_2x2('rx_2x2', rx_2xN [, opts])
%       2x2 Alamouti STBC receiver:
%       - Orthogonal [L, L; L, -L] estimation of all 4 subchannels H_{r,t}[k]
%       - Linear ML combiner with order-4 CSI weights sum_{r,t} |H_{r,t}|^2
%       - Coded IEEE 802.11 decode + CRC-32 FCS verification.
%
% Optional opts fields:
%   soft_csi      (default true) : true = CSI-weighted soft LLR + soft K=7 Viterbi;
%                                  false = hard demapper80211 + viterbi80211.
%   sfo_track_en  (default true) : enable pilot CPE/SFO tracking.
%   tx_power_norm (default true) : scale each TX chain by 1/sqrt(2) in tx_2x2
%                                  so total TX0+TX1 power equals 1x SISO.

if nargin < 1 || ~ischar(mode)
  error('ofdm_mimo_2x2: first argument must be mode string');
end

switch lower(mode)
  case {'tx_1x2', 'tx_simo'}
    if numel(varargin) < 2
      error('tx_1x2 requires (payload_bytes, mbps [, seed])');
    end
    seed = [];
    if numel(varargin) >= 3
      seed = varargin{3};
    end
    [out1, out2] = ofdm_tx(varargin{1}, varargin{2}, seed);

  case {'rx_1x2', 'mrc_1x2'}
    [rx0, rx1, opts] = parse_rx_args(varargin{:});
    [out1, out2] = rx_mrc_1x2(rx0, rx1, opts);

  case {'tx_2x2', 'tx_alamouti'}
    if numel(varargin) < 2
      error('tx_2x2 requires (payload_bytes, mbps [, seed [, opts]])');
    end
    seed = [];
    opts = struct();
    if numel(varargin) >= 3, seed = varargin{3}; end
    if numel(varargin) >= 4 && isstruct(varargin{4}), opts = varargin{4}; end
    [out1, out2] = tx_alamouti_2x2(varargin{1}, varargin{2}, seed, opts);

  case {'rx_2x2', 'rx_alamouti', 'alamouti_2x2'}
    [rx0, rx1, opts] = parse_rx_args(varargin{:});
    [out1, out2] = rx_alamouti_2x2(rx0, rx1, opts);

  otherwise
    error('ofdm_mimo_2x2: unknown mode %s', mode);
end
end

% =========================================================================
% Argument & option helpers
% =========================================================================

function [rx0, rx1, opts] = parse_rx_args(varargin)
opts = struct();
if numel(varargin) == 1 || (numel(varargin) == 2 && isstruct(varargin{2}))
  mat = varargin{1};
  if size(mat, 1) == 2
    rx0 = mat(1, :);
    rx1 = mat(2, :);
  elseif size(mat, 2) == 2
    rx0 = mat(:, 1).';
    rx1 = mat(:, 2).';
  else
    error('ofdm_mimo_2x2: expected 2xN or Nx2 matrix or (rx0, rx1)');
  end
  if numel(varargin) == 2
    opts = varargin{2};
  end
elseif numel(varargin) >= 2
  rx0 = varargin{1}(:).';
  rx1 = varargin{2}(:).';
  if numel(varargin) >= 3 && isstruct(varargin{3})
    opts = varargin{3};
  end
else
  error('ofdm_mimo_2x2: invalid RX arguments');
end
n = min(numel(rx0), numel(rx1));
rx0 = rx0(1:n);
rx1 = rx1(1:n);
end

function [soft_csi, sfo_track_en, tx_power_norm] = parse_opts(opts)
soft_csi = true;
sfo_track_en = true;
tx_power_norm = true;
if nargin >= 1 && isstruct(opts)
  if isfield(opts, 'soft_csi'),      soft_csi = logical(opts.soft_csi); end
  if isfield(opts, 'sfo_track_en'),  sfo_track_en = logical(opts.sfo_track_en); end
  if isfield(opts, 'tx_power_norm'), tx_power_norm = logical(opts.tx_power_norm); end
end
end

% =========================================================================
% 1x2 SIMO Maximal Ratio Combining (MRC) Receiver
% =========================================================================

function [psdu, info] = rx_mrc_1x2(rx0, rx1, opts)
[soft_csi, sfo_track_en, ~] = parse_opts(opts);
p = params_80211a();
polarity = pilot_polarity127();
fs = p.fs;
info = struct('ok', false, 'mode', '1x2_mrc', 'soft_csi', soft_csi);
psdu = [];

N = numel(rx0);
L = 16;
if N < 400
  info.err = 'input shorter than minimum 802.11a frame';
  return;
end

% ---------- 1. Joint 2-RX bounded Schmidl-Cox packet detection ----------
[detstart, detend_cap, sc_max, ep0, ep1, ok_det] = detect_stf_dual(rx0, rx1, L, 0.65);
if ~ok_det
  info.err = 'no packet detected';
  return;
end
info.sc_metric_max = sc_max;

% ---------- 2. Joint 2-RX coarse CFO ----------
mid = round((detstart + min(detend_cap, detstart + 160 - 2*L)) / 2);
mid = max(1, min(mid, N - 2*L));
csum = sum(rx0(mid+L : mid+2*L-1) .* conj(rx0(mid : mid+L-1))) + ...
       sum(rx1(mid+L : mid+2*L-1) .* conj(rx1(mid : mid+L-1)));
cfo_coarse = angle(csum) / (2*pi*L) * fs;
info.cfo_coarse_hz = cfo_coarse;
t = (0:N-1) / fs;
rot_c = exp(-1i*2*pi*cfo_coarse*t);
rx0_1 = rx0 .* rot_c;
rx1_1 = rx1 .* rot_c;

% ---------- 3. Joint 2-RX LTF fine sync (twin peaks 64 samples apart) ----------
[~, ltfref, Lseq] = preamble80211();
ltfT1 = ltfref(33:96);
ltf_norm2 = sum(abs(ltfT1).^2);
est0 = 1;
est1 = min(N - 128, detend_cap + 400);
if est1 < est0 + 64
  info.err = 'capture too short for LTF sync';
  return;
end

seg0 = rx0_1(est0 : est1 + 63);
seg1 = rx1_1(est0 : est1 + 63);
xc0 = conv(seg0, fliplr(conj(ltfT1)), 'valid');
xc1 = conv(seg1, fliplr(conj(ltfT1)), 'valid');
sp0 = ep0(est0 + 64 : est1 + 64) - ep0(est0 : est1);
sp1 = ep1(est0 + 64 : est1 + 64) - ep1(est0 : est1);
xc = sqrt((abs(xc0).^2 + abs(xc1).^2) ./ (max(sp0 + sp1, 0) * ltf_norm2 + 1e-12));

ltf_start = -1;
bestpair = 0;
npk = numel(xc);
cand_scores = zeros(1, max(1, npk - 64));
for a = 1:npk-64
  if xc(a) > 0.40 && xc(a+64) > 0.40
    cand_scores(a) = xc(a) + xc(a+64);
    if cand_scores(a) > bestpair
      bestpair = cand_scores(a);
      ltf_start = est0 + a - 1;
    end
  end
end
if ltf_start < 0
  info.err = 'no LTS twin peak found';
  return;
end
% First-arrival backoff within CP span so multi-tap echoes stay inside CP
best_a = ltf_start - est0 + 1;
for a = max(1, best_a - 14) : best_a - 1
  if cand_scores(a) >= 0.55 * bestpair
    ltf_start = est0 + a - 1;
    break;
  end
end
info.ltf_start = ltf_start;

if ltf_start + 127 + 80 > N
  info.err = 'truncated frame before SIGNAL field';
  return;
end

% ---------- 4. Joint 2-RX fine CFO from two LTF halves ----------
T1_0 = rx0_1(ltf_start : ltf_start+63);
T2_0 = rx0_1(ltf_start+64 : ltf_start+127);
T1_1 = rx1_1(ltf_start : ltf_start+63);
T2_1 = rx1_1(ltf_start+64 : ltf_start+127);
phi = angle(sum(T2_0 .* conj(T1_0)) + sum(T2_1 .* conj(T1_1)));
cfo_fine = phi / (2*pi*64) * fs;
info.cfo_fine_hz = cfo_fine;
cfo_total = cfo_coarse + cfo_fine;
info.cfo_total_hz = cfo_total;
rot_tot = exp(-1i*2*pi*cfo_total*t);
rx0_2 = rx0 .* rot_tot;
rx1_2 = rx1 .* rot_tot;

T1_0 = rx0_2(ltf_start : ltf_start+63);
T2_0 = rx0_2(ltf_start+64 : ltf_start+127);
T1_1 = rx1_2(ltf_start : ltf_start+63);
T2_1 = rx1_2(ltf_start+64 : ltf_start+127);

% ---------- 5. Per-chain channel estimation & MRC LTF SNR ----------
Y1_0 = fft(T1_0, 64); Y2_0 = fft(T2_0, 64); Yl_0 = (Y1_0 + Y2_0) / 2;
Y1_1 = fft(T1_1, 64); Y2_1 = fft(T2_1, 64); Yl_1 = (Y1_1 + Y2_1) / 2;
used = [p.idx_data, p.idx_pilot];

H0 = zeros(1, 64);
H1 = zeros(1, 64);
H0(used) = Yl_0(used) ./ Lseq(used);
H1(used) = Yl_1(used) ./ Lseq(used);
H2_sum = abs(H0).^2 + abs(H1).^2;
info.H0 = H0;
info.H1 = H1;
info.csi_mean = mean(H2_sum(p.idx_data));

noise_0 = mean(abs(Y1_0(used) - Y2_0(used)).^2) / 2;
noise_1 = mean(abs(Y1_1(used) - Y2_1(used)).^2) / 2;
info.siso0_snr_db = 10 * log10(mean(abs(Yl_0(used)).^2) / max(noise_0, 1e-15));
info.siso1_snr_db = 10 * log10(mean(abs(Yl_1(used)).^2) / max(noise_1, 1e-15));

D_0 = Y1_0 - Y2_0;
D_1 = Y1_1 - Y2_1;
D_mrc = (conj(H0(used)).*D_0(used) + conj(H1(used)).*D_1(used)) ./ max(H2_sum(used), 1e-15);
L_mrc = (conj(H0(used)).*Yl_0(used) + conj(H1(used)).*Yl_1(used)) ./ max(H2_sum(used), 1e-15);
post_noise_ltf = mean(abs(D_mrc).^2) / 2;
post_sig_ltf   = mean(abs(L_mrc).^2);
info.post_snr_db  = 10 * log10(post_sig_ltf / max(post_noise_ltf, 1e-15));
info.snr_proxy_db = info.post_snr_db;

% ---------- 6. SIGNAL symbol (MRC + CSI-weighted / hard Viterbi) ----------
pos = ltf_start + 128;
[symsig, ~] = mrc_extract_symbol(rx0_2, rx1_2, pos, 16, H0, H1, H2_sum, p, polarity(1), 0.0);
csi_data = H2_sum(p.idx_data);
if soft_csi
  sllrs = soft_demap80211(symsig, csi_data, 1);
  sdeint = deinterleave80211(sllrs, 48, 1);
  sigdec = soft_viterbi80211(sdeint, 1/2, true);
else
  sbits = demapper80211(symsig, 1);
  sdeint = deinterleave80211(sbits, 48, 1);
  sigdec = viterbi80211(sdeint, 1/2, true);
end
[ri, nbytes, sig_ok, info] = parse_signal_bits(sigdec(1:24), p, info);
if ~sig_ok
  return;
end
mbps = p.rates(ri).mbps;

% ---------- 7. DATA symbols (MRC + CPE/SFO tracking + CSI soft weights) ----------
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;
nsym  = ceil((16 + nbytes*8 + 6) / ndbps);
min_sym_len = 79;
if ~sfo_track_en, min_sym_len = 80; end
if pos + 80 + min_sym_len * nsym - 1 > N
  info.err = 'truncated frame before end of DATA symbols';
  return;
end

pos = pos + 80;
all_eq_syms = zeros(1, nsym * 48);
allbits = zeros(1, nsym * ncbps);
all_llrs = zeros(1, nsym * ncbps);

theta_rad = 0.0;
omega_rad = 0.0;
sfo_slips = 0;
pending_slip = 0;
alpha_sfo = 0.25;
beta_sfo  = 0.03125;
two_pi_64 = 2 * pi / 64.0;
pi_64     = pi / 64.0;

for s = 1:nsym
  cp_len = 16;
  if sfo_track_en && pending_slip ~= 0
    cp_len = 16 + pending_slip;
  end
  sym_len = cp_len + 64;
  if pos + sym_len - 1 > N
    info.err = 'truncated frame before end of DATA symbols';
    return;
  end
  pol = polarity(mod(s, 127) + 1);
  [dsym, theta_meas] = mrc_extract_symbol(rx0_2, rx1_2, pos, cp_len, H0, H1, H2_sum, p, pol, 0.0);
  if sfo_track_en
    theta_pred = theta_rad + omega_rad + pending_slip * two_pi_64;
    err_th = angle(exp(1i * (theta_meas - theta_pred)));
    theta_rad = angle(exp(1i * (theta_pred + alpha_sfo * err_th)));
    omega_rad = max(-0.002, min(0.002, omega_rad + beta_sfo * err_th));
    [dsym, ~] = mrc_extract_symbol(rx0_2, rx1_2, pos, cp_len, H0, H1, H2_sum, p, pol, theta_rad);
    theta_next = theta_rad + omega_rad;
    if theta_next > pi_64
      pending_slip = -1;
      sfo_slips = sfo_slips - 1;
    elseif theta_next < -pi_64
      pending_slip = 1;
      sfo_slips = sfo_slips + 1;
    else
      pending_slip = 0;
    end
  end
  all_eq_syms((s-1)*48+1 : s*48) = dsym;
  if soft_csi
    all_llrs((s-1)*ncbps+1 : s*ncbps) = soft_demap80211(dsym, csi_data, nbpsc);
  else
    allbits((s-1)*ncbps+1 : s*ncbps) = demapper80211(dsym, nbpsc);
  end
  pos = pos + sym_len;
end
info.sfo_ppm_est = (omega_rad / (80.0 * two_pi_64)) * 1e6;
info.sfo_slips = sfo_slips;

% ---------- 8. EVM, deinterleave, Viterbi, descramble, CRC-32 FCS ----------
ideal_syms = mapper80211(demapper80211(all_eq_syms, nbpsc), nbpsc);
evm_err = mean(abs(all_eq_syms - ideal_syms).^2);
evm_ref = mean(abs(ideal_syms).^2);
info.evm_db = 10 * log10(max(evm_err, 1e-15) / max(evm_ref, 1e-15));

if soft_csi
  di = deinterleave80211(all_llrs, ncbps, nbpsc);
  dec = soft_viterbi80211(di, crate, false);
else
  di = deinterleave80211(allbits, ncbps, nbpsc);
  dec = viterbi80211(di, crate, false);
end
[psdu, info] = finish_psdu_decode(dec, nbytes, ndbps, info);
info.mbps = mbps;
end

function [dsym, theta_meas] = mrc_extract_symbol(rx0, rx1, pos, cp_len, H0, H1, H2_sum, p, pol, theta_rad)
N = min(numel(rx0), numel(rx1));
if pos + cp_len + 63 > N
  dsym = zeros(1, 48);
  theta_meas = 0.0;
  return;
end
Y0 = fft(rx0(pos + cp_len : pos + cp_len + 63), 64);
Y1 = fft(rx1(pos + cp_len : pos + cp_len + 63), 64);
used = [p.idx_data, p.idx_pilot];
Eq = zeros(1, 64);
Eq(used) = (conj(H0(used)).*Y0(used) + conj(H1(used)).*Y1(used)) ./ max(H2_sum(used), 1e-15);

prx = Eq(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
zp = prx .* conj(pexp);
phi = angle(sum(zp));
S = zp(2)*conj(zp(1)) + zp(3)*conj(zp(2)) + zp(4)*conj(zp(3));
theta_meas = angle(S) / 14.0;
Eq(p.idx_data) = Eq(p.idx_data) .* exp(-1i * (phi + p.sc_data * theta_rad));
dsym = Eq(p.idx_data);
end

% =========================================================================
% 2x2 Alamouti STBC Transmitter
% =========================================================================

function [tx_mat, info] = tx_alamouti_2x2(payload_bytes, mbps, seed, opts)
[~, ~, tx_power_norm] = parse_opts(opts);
p = params_80211a();
ri = find([p.rates.mbps] == mbps, 1);
if isempty(ri), error('unsupported rate'); end
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;

% ---------- SIGNAL field (24 bits) ----------
nbytes = numel(payload_bytes);
if nbytes < 1 || nbytes > 4095
  error('PSDU length (%d bytes) must be in 1..4095', nbytes);
end
sig = zeros(1, 24);
sig(1:4) = p.rates(ri).sigbits;
sig(5) = 0;
v = double(nbytes);
for b = 1:12
  sig(5+b) = mod(v, 2);
  v = floor(v / 2);
end
sig(18) = mod(sum(sig(1:17)), 2);
sig(19:24) = 0;
sig_coded = convenc80211(sig, 1/2);
sig_int = interleave80211(sig_coded, 48, 1);
sig_syms = mapper80211(sig_int, 1);

% ---------- DATA: SERVICE(16) + PSDU + TAIL(6) + PAD ----------
psdu_bits = zeros(1, nbytes * 8);
for k = 1:nbytes
  vb = double(payload_bytes(k));   % cast to double before bit arithmetic
  for b = 1:8
    psdu_bits((k-1)*8 + b) = mod(vb, 2);
    vb = floor(vb / 2);
  end
end
data_uncoded = [zeros(1, 16), psdu_bits, zeros(1, 6)];
npad = mod(-numel(data_uncoded), ndbps);
data_uncoded = [data_uncoded, zeros(1, npad)];
nsym = numel(data_uncoded) / ndbps;

[data_scr, ~, seed_used] = scrambler80211(data_uncoded, seed);
data_scr(16 + nbytes*8 + (1:6)) = 0;   % return trellis to state 0 before pad
coded = convenc80211(data_scr, crate);
if mod(numel(coded), ncbps) ~= 0
  coded = [coded, zeros(1, mod(-numel(coded), ncbps))];
end
coded_int = interleave80211(coded, ncbps, nbpsc);
data_syms = mapper80211(coded_int, nbpsc);

% Pad to an even number of OFDM symbols for Alamouti symbol-pair framing
nsym_tx = 2 * ceil(nsym / 2);
if nsym_tx > nsym
  data_syms = [data_syms, zeros(1, 48)];
end

% ---------- Orthogonal 2-TX Preamble: STF + [L, L; L, -L] LTF ----------
[stf, ~, Lseq] = preamble80211();
stf_tx0 = stf;
stf_tx1 = [stf(5:160), stf(1:4)];   % 4-sample CSD prevents TX0+TX1 STF nulls

ltf64 = ifft(Lseq, 64);
gi2 = ltf64(33:64);
gi1 = ltf64(49:64);
% Each LTF symbol has its own CP so [L, L; L, -L] stays orthogonal in multipath
ltf_tx0 = [gi2, ltf64,  gi1,  ltf64];
ltf_tx1 = [gi2, ltf64, -gi1, -ltf64];

% ---------- Alamouti SIGNAL pair: [sig, sig; -conj(sig), conj(sig)] ----------
polarity = pilot_polarity127();
F_sig = build_freq_sym(sig_syms, polarity(1), p);
tx0_sig = [ifft_with_cp(F_sig), ifft_with_cp(-conj(F_sig))];
tx1_sig = [ifft_with_cp(F_sig), ifft_with_cp( conj(F_sig))];

% ---------- Alamouti DATA pairs: [X0, X1; -conj(X1), conj(X0)] ----------
npairs = nsym_tx / 2;
tx0_data = zeros(1, npairs * 160);
tx1_data = zeros(1, npairs * 160);
for m = 1:npairs
  s_a = 2*m - 1;
  s_b = 2*m;
  X0 = data_syms((s_a-1)*48+1 : s_a*48);
  X1 = data_syms((s_b-1)*48+1 : s_b*48);
  pol_a = polarity(mod(s_a, 127) + 1);
  pol_b = polarity(mod(s_b, 127) + 1);
  F0 = build_freq_sym(X0, pol_a, p);
  F1 = build_freq_sym(X1, pol_b, p);
  idx_out = (m-1)*160 + (1:160);
  tx0_data(idx_out) = [ifft_with_cp( F0), ifft_with_cp(-conj(F1))];
  tx1_data(idx_out) = [ifft_with_cp( F1), ifft_with_cp( conj(F0))];
end

scale = 1.0;
if tx_power_norm
  scale = 1.0 / sqrt(2.0);
end
tx0 = scale * [stf_tx0, ltf_tx0, tx0_sig, tx0_data];
tx1 = scale * [stf_tx1, ltf_tx1, tx1_sig, tx1_data];
tx_mat = [tx0; tx1];

info = struct('mbps', mbps, 'nbytes', nbytes, 'ndata_sym', nsym, ...
              'ndata_sym_tx', nsym_tx, 'total_samples', size(tx_mat, 2), ...
              'ndbps', ndbps, 'ncbps', ncbps, 'scrambler_seed', seed_used, ...
              'tx_power_norm', tx_power_norm);
end

function F = build_freq_sym(sc48, pol, p)
F = zeros(1, 64);
F(p.idx_data) = sc48;
F(p.idx_pilot) = [1, 1, 1, -1] .* pol;
end

function ts_cp = ifft_with_cp(F)
ts = ifft(F, 64);
ts_cp = [ts(49:64), ts];
end

% =========================================================================
% 2x2 Alamouti STBC Receiver
% =========================================================================

function [psdu, info] = rx_alamouti_2x2(rx0, rx1, opts)
[soft_csi, sfo_track_en, ~] = parse_opts(opts);
p = params_80211a();
polarity = pilot_polarity127();
fs = p.fs;
info = struct('ok', false, 'mode', '2x2_alamouti', 'soft_csi', soft_csi);
psdu = [];

N = numel(rx0);
L = 16;
if N < 500
  info.err = 'input shorter than minimum 2x2 Alamouti frame';
  return;
end

% ---------- 1. Joint 2-RX bounded Schmidl-Cox packet detection ----------
[detstart, detend_cap, sc_max, ep0, ep1, ok_det] = detect_stf_dual(rx0, rx1, L, 0.65);
if ~ok_det
  info.err = 'no packet detected';
  return;
end
info.sc_metric_max = sc_max;

% ---------- 2. Joint 2-RX coarse CFO ----------
mid = round((detstart + min(detend_cap, detstart + 160 - 2*L)) / 2);
mid = max(1, min(mid, N - 2*L));
csum = sum(rx0(mid+L : mid+2*L-1) .* conj(rx0(mid : mid+L-1))) + ...
       sum(rx1(mid+L : mid+2*L-1) .* conj(rx1(mid : mid+L-1)));
cfo_coarse = angle(csum) / (2*pi*L) * fs;
info.cfo_coarse_hz = cfo_coarse;
t = (0:N-1) / fs;
rot_c = exp(-1i*2*pi*cfo_coarse*t);
rx0_1 = rx0 .* rot_c;
rx1_1 = rx1 .* rot_c;

% ---------- 3. Orthogonal 2-TX LTF fine sync (LTF1 at a, LTF2 at a+80) ----------
[~, ltfref, Lseq] = preamble80211();
ltfT1 = ltfref(33:96);
ltf_norm2 = sum(abs(ltfT1).^2);
est0 = 1;
est1 = min(N - 144, detend_cap + 420);
if est1 < est0 + 80
  info.err = 'capture too short for 2x2 LTF sync';
  return;
end

seg0 = rx0_1(est0 : est1 + 63);
seg1 = rx1_1(est0 : est1 + 63);
xc0 = conv(seg0, fliplr(conj(ltfT1)), 'valid');
xc1 = conv(seg1, fliplr(conj(ltfT1)), 'valid');
sp0 = ep0(est0 + 64 : est1 + 64) - ep0(est0 : est1);
sp1 = ep1(est0 + 64 : est1 + 64) - ep1(est0 : est1);

npk = numel(xc0);
score = zeros(1, max(1, npk - 80));
for a = 33 : npk - 80
  num = abs(xc0(a))^2 + abs(xc1(a))^2 + abs(xc0(a+80))^2 + abs(xc1(a+80))^2;
  den = (sp0(a) + sp1(a) + sp0(a+80) + sp1(a+80)) * ltf_norm2 + 1e-12;
  score(a) = num / den;
end
[best_score, best_a] = max(score);
if best_score < 0.40
  info.err = 'no 2x2 orthogonal LTF peak found';
  return;
end
% First-arrival backoff within 14-sample CP span for multi-tap channels
ltf_start = est0 + best_a - 1;
for a = max(33, best_a - 14) : best_a - 1
  if score(a) >= 0.30 * best_score
    ltf_start = est0 + a - 1;
    break;
  end
end
info.ltf_start = ltf_start;

if ltf_start + 144 + 160 > N
  info.err = 'truncated frame before SIGNAL pair';
  return;
end

% ---------- 4. Fine CFO from GI2(17:32)<->T1(49:64) and T2_cp<->T2(49:64) ----------
c_gi2 = sum(rx0_1(ltf_start+48 : ltf_start+63) .* conj(rx0_1(ltf_start-16 : ltf_start-1))) + ...
        sum(rx1_1(ltf_start+48 : ltf_start+63) .* conj(rx1_1(ltf_start-16 : ltf_start-1)));
c_cp2 = sum(rx0_1(ltf_start+140 : ltf_start+143) .* conj(rx0_1(ltf_start+76 : ltf_start+79))) + ...
        sum(rx1_1(ltf_start+140 : ltf_start+143) .* conj(rx1_1(ltf_start+76 : ltf_start+79)));
e_ltf1 = sum(abs(rx0_1(ltf_start : ltf_start+63)).^2) + sum(abs(rx1_1(ltf_start : ltf_start+63)).^2);
e_ltf2 = sum(abs(rx0_1(ltf_start+80 : ltf_start+143)).^2) + sum(abs(rx1_1(ltf_start+80 : ltf_start+143)).^2);
if abs(c_gi2) > 0.05 * (e_ltf1 + e_ltf2)
  cfo_fine = angle(c_gi2) / (2*pi*64) * fs;
else
  cfo_fine = angle(c_gi2 + c_cp2) / (2*pi*64) * fs;
end
info.cfo_fine_hz = cfo_fine;
cfo_total = cfo_coarse + cfo_fine;
info.cfo_total_hz = cfo_total;
rot_tot = exp(-1i*2*pi*cfo_total*t);
rx0_2 = rx0 .* rot_tot;
rx1_2 = rx1 .* rot_tot;

% ---------- 5. Orthogonal [L, L; L, -L] channel estimation (all 2x2 paths) ----------
T1_0 = rx0_2(ltf_start      : ltf_start+63);
T2_0 = rx0_2(ltf_start+80   : ltf_start+143);
T1_1 = rx1_2(ltf_start      : ltf_start+63);
T2_1 = rx1_2(ltf_start+80   : ltf_start+143);

Y_01 = fft(T1_0, 64); Y_02 = fft(T2_0, 64);
Y_11 = fft(T1_1, 64); Y_12 = fft(T2_1, 64);
used = [p.idx_data, p.idx_pilot];
null_idx = setdiff(1:64, used);

H = zeros(2, 2, 64);
H(1, 1, used) = ((Y_01(used) + Y_02(used)) / 2) ./ Lseq(used);   % H_{0,0}
H(1, 2, used) = ((Y_01(used) - Y_02(used)) / 2) ./ Lseq(used);   % H_{0,1}
H(2, 1, used) = ((Y_11(used) + Y_12(used)) / 2) ./ Lseq(used);   % H_{1,0}
H(2, 2, used) = ((Y_11(used) - Y_12(used)) / 2) ./ Lseq(used);   % H_{1,1}

H00 = reshape(H(1, 1, :), 1, 64);
H01 = reshape(H(1, 2, :), 1, 64);
H10 = reshape(H(2, 1, :), 1, 64);
H11 = reshape(H(2, 2, :), 1, 64);
G = abs(H00).^2 + abs(H01).^2 + abs(H10).^2 + abs(H11).^2;
info.H = H;
info.csi_mean = mean(G(p.idx_data));

noise_r0 = mean(abs([Y_01(null_idx), Y_02(null_idx)]).^2);
noise_r1 = mean(abs([Y_11(null_idx), Y_12(null_idx)]).^2);
noise_avg = 0.5 * (noise_r0 + noise_r1);
info.post_snr_db  = 10 * log10(mean(G(used)) / max(noise_avg, 1e-15));
info.snr_proxy_db = info.post_snr_db;

% ---------- 6. Alamouti SIGNAL pair decode ----------
pos = ltf_start + 144;
[X0_sig, X1_sig, ~, ~] = alamouti_extract_pair( ...
    rx0_2, rx1_2, pos, 16, 16, H00, H01, H10, H11, G, p, ...
    polarity(1), polarity(1), 0.0, 0.0, sfo_track_en);
symsig = 0.5 * (X0_sig + X1_sig);
csi_data = G(p.idx_data);
if soft_csi
  sllrs = soft_demap80211(symsig, csi_data, 1);
  sdeint = deinterleave80211(sllrs, 48, 1);
  sigdec = soft_viterbi80211(sdeint, 1/2, true);
else
  sbits = demapper80211(symsig, 1);
  sdeint = deinterleave80211(sbits, 48, 1);
  sigdec = viterbi80211(sdeint, 1/2, true);
end
[ri, nbytes, sig_ok, info] = parse_signal_bits(sigdec(1:24), p, info);
if ~sig_ok
  return;
end
mbps = p.rates(ri).mbps;

% ---------- 7. Alamouti DATA pairs decode ----------
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;
nsym  = ceil((16 + nbytes*8 + 6) / ndbps);
npairs_data = ceil(nsym / 2);
nsym_tx = 2 * npairs_data;

min_pair_len = 158;
if ~sfo_track_en, min_pair_len = 160; end
if pos + 160 + min_pair_len * npairs_data - 1 > N
  info.err = 'truncated frame before end of DATA pairs';
  return;
end

pos = pos + 160;
all_eq_syms = zeros(1, nsym_tx * 48);
allbits     = zeros(1, nsym_tx * ncbps);
all_llrs    = zeros(1, nsym_tx * ncbps);

theta_rad = 0.0;
omega_rad = 0.0;
sfo_slips = 0;
pending_slip = 0;
alpha_sfo = 0.25;
beta_sfo  = 0.03125;
two_pi_64 = 2 * pi / 64.0;
pi_64     = pi / 64.0;

for m = 1:npairs_data
  cp0 = 16;
  if sfo_track_en && pending_slip ~= 0
    cp0 = 16 + pending_slip;
    pending_slip = 0;
  end
  cp1 = 16;
  if pos + cp0 + 64 + cp1 + 63 > N
    info.err = 'truncated frame before end of DATA pairs';
    return;
  end

  s_a = 2*m - 1;
  s_b = 2*m;
  pol_a = polarity(mod(s_a, 127) + 1);
  pol_b = polarity(mod(s_b, 127) + 1);

  if sfo_track_en
    [~, ~, th0_meas, th1_meas] = alamouti_extract_pair( ...
        rx0_2, rx1_2, pos, cp0, cp1, H00, H01, H10, H11, G, p, ...
        pol_a, pol_b, 0.0, 0.0, true);
    theta_pred0 = theta_rad + omega_rad + (cp0 - 16) * two_pi_64;
    err0 = angle(exp(1i * (th0_meas - theta_pred0)));
    theta0 = angle(exp(1i * (theta_pred0 + alpha_sfo * err0)));
    omega_rad = max(-0.002, min(0.002, omega_rad + beta_sfo * err0));

    theta_pred1 = theta0 + omega_rad;
    err1 = angle(exp(1i * (th1_meas - theta_pred1)));
    theta1 = angle(exp(1i * (theta_pred1 + alpha_sfo * err1)));
    omega_rad = max(-0.002, min(0.002, omega_rad + beta_sfo * err1));
    theta_rad = theta1;

    [X0_hat, X1_hat, ~, ~] = alamouti_extract_pair( ...
        rx0_2, rx1_2, pos, cp0, cp1, H00, H01, H10, H11, G, p, ...
        pol_a, pol_b, theta0, theta1, true);

    theta_next = theta_rad + omega_rad;
    if theta_next > pi_64
      pending_slip = -1;
      sfo_slips = sfo_slips - 1;
    elseif theta_next < -pi_64
      pending_slip = 1;
      sfo_slips = sfo_slips + 1;
    end
  else
    [X0_hat, X1_hat, ~, ~] = alamouti_extract_pair( ...
        rx0_2, rx1_2, pos, cp0, cp1, H00, H01, H10, H11, G, p, ...
        pol_a, pol_b, 0.0, 0.0, false);
  end

  all_eq_syms((s_a-1)*48+1 : s_a*48) = X0_hat;
  all_eq_syms((s_b-1)*48+1 : s_b*48) = X1_hat;
  if soft_csi
    all_llrs((s_a-1)*ncbps+1 : s_a*ncbps) = soft_demap80211(X0_hat, csi_data, nbpsc);
    all_llrs((s_b-1)*ncbps+1 : s_b*ncbps) = soft_demap80211(X1_hat, csi_data, nbpsc);
  else
    allbits((s_a-1)*ncbps+1 : s_a*ncbps) = demapper80211(X0_hat, nbpsc);
    allbits((s_b-1)*ncbps+1 : s_b*ncbps) = demapper80211(X1_hat, nbpsc);
  end
  pos = pos + cp0 + 64 + cp1 + 64;
end
info.sfo_ppm_est = (omega_rad / (80.0 * two_pi_64)) * 1e6;
info.sfo_slips = sfo_slips;

% Trim dummy padded symbol (if nsym was odd) before EVM & Viterbi
all_eq_syms = all_eq_syms(1 : nsym * 48);
ideal_syms = mapper80211(demapper80211(all_eq_syms, nbpsc), nbpsc);
evm_err = mean(abs(all_eq_syms - ideal_syms).^2);
evm_ref = mean(abs(ideal_syms).^2);
info.evm_db = 10 * log10(max(evm_err, 1e-15) / max(evm_ref, 1e-15));

if soft_csi
  di = deinterleave80211(all_llrs(1 : nsym * ncbps), ncbps, nbpsc);
  dec = soft_viterbi80211(di, crate, false);
else
  di = deinterleave80211(allbits(1 : nsym * ncbps), ncbps, nbpsc);
  dec = viterbi80211(di, crate, false);
end
[psdu, info] = finish_psdu_decode(dec, nbytes, ndbps, info);
info.mbps = mbps;
end

function [X0_hat, X1_hat, th0_meas, th1_meas] = alamouti_extract_pair( ...
    rx0, rx1, pos, cp0, cp1, H00, H01, H10, H11, G, p, ...
    pol_a, pol_b, th0_apply, th1_apply, track_en)
%ALAMOUTI_EXTRACT_PAIR  Extract pair of OFDM symbols, track/remove CPE+SFO,
% and apply linear ML Alamouti combiner across both RX antennas.
used = [p.idx_data, p.idx_pilot];
pos0 = pos + cp0;
pos1 = pos + cp0 + 64 + cp1;

Y0_0 = fft(rx0(pos0 : pos0 + 63), 64);
Y1_0 = fft(rx1(pos0 : pos0 + 63), 64);
Y0_1 = fft(rx0(pos1 : pos1 + 63), 64);
Y1_1 = fft(rx1(pos1 : pos1 + 63), 64);

% Measure and derotate per-slot CPE+SFO BEFORE conjugation in Alamouti combiner
P_a = [1, 1, 1, -1] .* pol_a;
P_b = [1, 1, 1, -1] .* pol_b;
ip = p.idx_pilot;
exp_p0_r0 = H00(ip).*P_a + H01(ip).*P_b;
exp_p0_r1 = H10(ip).*P_a + H11(ip).*P_b;
zp0 = Y0_0(ip).*conj(exp_p0_r0) + Y1_0(ip).*conj(exp_p0_r1);
phi0 = angle(sum(zp0));

exp_p1_r0 = H00(ip).*(-conj(P_b)) + H01(ip).*conj(P_a);
exp_p1_r1 = H10(ip).*(-conj(P_b)) + H11(ip).*conj(P_a);
zp1 = Y0_1(ip).*conj(exp_p1_r0) + Y1_1(ip).*conj(exp_p1_r1);
phi1 = angle(sum(zp1));

if track_en
  S0 = zp0(2)*conj(zp0(1)) + zp0(3)*conj(zp0(2)) + zp0(4)*conj(zp0(3));
  S1 = zp1(2)*conj(zp1(1)) + zp1(3)*conj(zp1(2)) + zp1(4)*conj(zp1(3));
  th0_meas = angle(S0) / 14.0;
  th1_meas = angle(S1) / 14.0;
else
  th0_meas = 0.0;
  th1_meas = 0.0;
end

id = p.idx_data;
rot0 = exp(-1i * (phi0 + p.sc_data * th0_apply));
rot1 = exp(-1i * (phi1 + p.sc_data * th1_apply));
Y0_0d = Y0_0(id) .* rot0;
Y1_0d = Y1_0(id) .* rot0;
Y0_1d = Y0_1(id) .* rot1;
Y1_1d = Y1_1(id) .* rot1;

Gd = max(G(id), 1e-15);
X0_num = conj(H00(id)).*Y0_0d + H01(id).*conj(Y0_1d) + ...
         conj(H10(id)).*Y1_0d + H11(id).*conj(Y1_1d);
X1_num = conj(H01(id)).*Y0_0d - H00(id).*conj(Y0_1d) + ...
         conj(H11(id)).*Y1_0d - H10(id).*conj(Y1_1d);
X0_hat = X0_num ./ Gd;
X1_hat = X1_num ./ Gd;
end

% =========================================================================
% Shared PHY / Sync / Soft-CSI Viterbi Helpers
% =========================================================================

function [detstart, detend_cap, sc_max, ep0, ep1, ok] = detect_stf_dual(rx0, rx1, L, th)
N = numel(rx0);
P0 = rx0(1+L:N) .* conj(rx0(1:N-L));
P1 = rx1(1+L:N) .* conj(rx1(1:N-L));
cs0 = [0, cumsum(P0)];
cs1 = [0, cumsum(P1)];
c_sum = (cs0(1+L:N-L) - cs0(1:N-2*L)) + (cs1(1+L:N-L) - cs1(1:N-2*L));

p2_0 = abs(rx0).^2; p2_1 = abs(rx1).^2;
ep0 = [0, cumsum(p2_0)];
ep1 = [0, cumsum(p2_1)];
e_sum = 0.5 * ((ep0(1+L:N-L) - ep0(1:N-2*L)) + (ep0(1+2*L:N) - ep0(1+L:N-L)) + ...
               (ep1(1+L:N-L) - ep1(1:N-2*L)) + (ep1(1+2*L:N) - ep1(1+L:N-L)));
p_floor = max(1e-12, 1e-3 * mean(p2_0 + p2_1));
m = abs(c_sum) ./ (e_sum + p_floor);

above = find(m > th, 1);
if isempty(above)
  detstart = 0; detend_cap = 0; sc_max = 0; ok = false;
  return;
end
drop = find(m(above:end) < th, 1);
if isempty(drop)
  detend = numel(m);
else
  detend = above + drop - 1;
end
detstart = above;
detend_cap = min(detend, detstart + 200);
sc_max = max(m(detstart:detend_cap));
ok = true;
end

function [ri, nbytes, ok, info] = parse_signal_bits(sig24, p, info)
ok = false;
ri = [];
nbytes = 0;
sigbits = sig24(1:4);
for k = 1:numel(p.rates)
  if isequal(sigbits, p.rates(k).sigbits)
    ri = k;
    break;
  end
end
if isempty(ri)
  info.err = ['SIGNAL rate bits invalid: ' sprintf('%d%d%d%d', sigbits)];
  return;
end
info.mbps = p.rates(ri).mbps;
for b = 1:12
  nbytes = nbytes + sig24(5+b) * 2^(b-1);
end
info.nbytes = nbytes;
info.reserved_ok = (sig24(5) == 0);
info.parity_ok   = (mod(sum(sig24(1:18)), 2) == 0);
info.tail_ok     = all(sig24(19:24) == 0);
if ~info.reserved_ok || ~info.parity_ok || ~info.tail_ok || nbytes == 0
  info.err = 'SIGNAL header reserved/parity/tail/length check failed';
  return;
end
ok = true;
end

function [psdu, info] = finish_psdu_decode(dec, nbytes, ndbps, info)
ndec = (16 + nbytes*8 + 6) + mod(-(16 + nbytes*8 + 6), ndbps);
dec = dec(1:ndec);
descr = descramble80211(dec);
info.service_ok = all(descr(1:16) == 0);
psdubits = descr(17 : 16 + nbytes*8);
psdu = zeros(1, nbytes);
for k = 1:nbytes
  v = 0;
  for b = 1:8
    v = v + psdubits((k-1)*8 + b) * 2^(b-1);
  end
  psdu(k) = v;
end
info.fcs_ok = false;
if numel(psdu) >= 5
  crc_calc = crc32_80211(psdu(1:end-4));
  b = double(psdu(end-3:end));
  crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
           uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
  info.fcs_ok = (crc_calc == crc_rx);
end
info.ok = info.reserved_ok && info.parity_ok && info.tail_ok;
end

function llrs = soft_demap80211(syms, csi_w, nbpsc)
%SOFT_DEMAP80211  CSI-weighted max-log bit LLRs matching mapper80211/demapper80211.
% Sign convention: LLR > 0 => bit 1, LLR < 0 => bit 0.
% Bit order per subcarrier matches demapper80211: [I-sign, I-mag..., Q-sign, Q-mag...].
nsym = numel(syms);
csi = csi_w(:).';
switch nbpsc
  case 1   % BPSK
    llrs = real(syms) .* csi;

  case 2   % QPSK
    llrs = zeros(1, 2 * nsym);
    llrs(1:2:end) = real(syms) .* sqrt(2) .* csi;
    llrs(2:2:end) = imag(syms) .* sqrt(2) .* csi;

  case 4   % 16QAM: levels [-3 -1 +1 +3]/sqrt(10), labels [b1 b2]
    lv  = [-3; -1; 1; 3];
    lbl = [0 0; 0 1; 1 1; 1 0];   % matches mapper80211
    x = syms * sqrt(10);
    [bi0, bi1] = pam_llrs(real(x), lv, lbl);
    [bq0, bq1] = pam_llrs(imag(x), lv, lbl);
    llrs = zeros(1, 4 * nsym);
    scale = csi / 10.0;
    llrs(1:4:end) = bi0 .* scale;
    llrs(2:4:end) = bi1 .* scale;
    llrs(3:4:end) = bq0 .* scale;
    llrs(4:4:end) = bq1 .* scale;

  case 6   % 64QAM: levels [-7 -5 -3 -1 +1 +3 +5 +7]/sqrt(42), labels [b1 b2 b3]
    lv  = [-7; -5; -3; -1; 1; 3; 5; 7];
    lbl = [0 0 0; 0 0 1; 0 1 1; 0 1 0; 1 1 0; 1 1 1; 1 0 1; 1 0 0];
    x = syms * sqrt(42);
    [bi0, bi1, bi2] = pam_llrs(real(x), lv, lbl);
    [bq0, bq1, bq2] = pam_llrs(imag(x), lv, lbl);
    llrs = zeros(1, 6 * nsym);
    scale = csi / 42.0;
    llrs(1:6:end) = bi0 .* scale;
    llrs(2:6:end) = bi1 .* scale;
    llrs(3:6:end) = bi2 .* scale;
    llrs(4:6:end) = bq0 .* scale;
    llrs(5:6:end) = bq1 .* scale;
    llrs(6:6:end) = bq2 .* scale;

  otherwise
    error('unsupported nbpsc');
end
end

function varargout = pam_llrs(v, lv, lbl)
%PAM_LLRS  Vectorized 1-D max-log LLR = min_{b=0}(v-lv)^2 - min_{b=1}(v-lv)^2.
d2 = (v(:).' - lv).^2;   % [n_levels x n_syms]
nb = size(lbl, 2);
varargout = cell(1, nb);
for m = 1:nb
  d0 = min(d2(lbl(:, m) == 0, :), [], 1);
  d1 = min(d2(lbl(:, m) == 1, :), [], 1);
  varargout{m} = (d0 - d1) / 4.0;
end
end

function out = soft_viterbi80211(llrs, crate, terminated)
%SOFT_VITERBI80211  Soft-decision K=7 (133o/171o) Viterbi matching viterbi80211.
% llrs: row vector of soft LLRs (>0 means bit 1, <0 means bit 0).
if nargin < 3
  terminated = true;
end
g0 = [1 0 1 1 0 1 1];
g1 = [1 1 1 1 0 0 1];

if abs(crate - 1/2) < 1e-9
  stream = llrs;
  valid = ones(size(llrs));
elseif abs(crate - 2/3) < 1e-9
  [stream, valid] = depunc_soft(llrs, [1 1 1 0]);
elseif abs(crate - 3/4) < 1e-9
  [stream, valid] = depunc_soft(llrs, [1 1 1 0 0 1]);
else
  error('unsupported rate');
end

if ~terminated
  stream = [stream, zeros(1, 12)];
  valid  = [valid,  zeros(1, 12)];
end

npairs = floor(numel(stream) / 2);
stream = stream(1 : 2*npairs);
valid  = valid(1 : 2*npairs);
A  = stream(1:2:end);
B  = stream(2:2:end);
vA = (valid(1:2:end) ~= 0);
vB = (valid(2:2:end) ~= 0);

nstates = 64;
prev0 = zeros(1, nstates); prev1 = zeros(1, nstates);
outA0 = zeros(1, nstates); outB0 = zeros(1, nstates);
outA1 = zeros(1, nstates); outB1 = zeros(1, nstates);
u_for_ns = zeros(1, nstates);
for ns = 0:nstates-1
  u = floor(ns / 32);
  u_for_ns(ns+1) = u;
  s0 = 2 * mod(ns, 32);
  s1 = s0 + 1;
  prev0(ns+1) = s0 + 1;
  prev1(ns+1) = s1 + 1;
  full0 = [u, bitget(s0, 6:-1:1)];
  outA0(ns+1) = mod(sum(full0 .* g0), 2);
  outB0(ns+1) = mod(sum(full0 .* g1), 2);
  full1 = [u, bitget(s1, 6:-1:1)];
  outA1(ns+1) = mod(sum(full1 .* g0), 2);
  outB1(ns+1) = mod(sum(full1 .* g1), 2);
end

metric = inf(1, nstates);
metric(1) = 0;
dec_ps = zeros(npairs, nstates);

for t = 1:npairs
  la = A(t); lb = B(t);
  ba = (la > 0); bb = (lb > 0);
  wa = abs(la);  wb = abs(lb);
  d0 = zeros(1, nstates);
  d1 = zeros(1, nstates);
  if vA(t)
    d0 = d0 + double(outA0 ~= ba) * wa;
    d1 = d1 + double(outA1 ~= ba) * wa;
  end
  if vB(t)
    d0 = d0 + double(outB0 ~= bb) * wb;
    d1 = d1 + double(outB1 ~= bb) * wb;
  end
  m0 = metric(prev0) + d0;
  m1 = metric(prev1) + d1;
  choose1 = (m1 < m0);
  newmetric = m0;
  newmetric(choose1) = m1(choose1);
  metric = newmetric - min(newmetric);
  ps = prev0;
  ps(choose1) = prev1(choose1);
  dec_ps(t, :) = ps;
end

if terminated
  st = 1;
  if isinf(metric(1))
    [~, st] = min(metric);
  end
else
  [~, st] = min(metric);
end

out = zeros(1, npairs);
for t = npairs:-1:1
  out(t) = u_for_ns(st);
  st = dec_ps(t, st);
end
if ~terminated && numel(out) >= 6
  out = out(1:end-6);
end
end

function [stream, valid] = depunc_soft(coded, pat)
lp = numel(pat);
ngroups = ceil(numel(coded) / sum(pat == 1));
full_len = ngroups * lp;
stream = zeros(1, full_len);
valid = zeros(1, full_len);
ci = 1;
for gpos = 1:full_len
  if pat(mod(gpos-1, lp) + 1) == 1
    if ci <= numel(coded)
      stream(gpos) = coded(ci);
      valid(gpos) = 1;
      ci = ci + 1;
    end
  end
end
end
