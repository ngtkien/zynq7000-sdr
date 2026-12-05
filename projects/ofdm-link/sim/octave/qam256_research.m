function varargout = qam256_research(op, varargin)
%QAM256_RESEARCH  IEEE 802.11ac/ax-inspired 256-QAM (MCS 8, 72 Mbps) research PHY.
% Usage:
%   api = qam256_research();            % returns struct of function handles
%   syms = qam256_research('map', bits);
%   bits = qam256_research('demap_hard', syms);
%   llrs = qam256_research('demap_llr', syms, noise_var);
%   [w, info] = qam256_research('tx', payload_bytes, seed);
%   [psdu, info] = qam256_research('rx', rx, opts);
%   sol = qam256_research('solve_rx_iq_q14', rx_i, rx_q);
%
% Reuses repo 802.11a helpers: convenc80211, viterbi80211, scrambler80211,
% descramble80211, crc32_80211, interleave80211, deinterleave80211,
% mapper80211, demapper80211, preamble80211, ofdm_symbol_mod, pilot_polarity127.

api = struct( ...
  'map',             @qam256_map, ...
  'demap_hard',      @qam256_demap_hard, ...
  'demap_llr',       @qam256_demap_llr, ...
  'viterbi_soft',    @viterbi_soft_80211, ...
  'tx',              @ofdm_tx_72mbps, ...
  'rx',              @ofdm_rx_72mbps, ...
  'solve_rx_iq_q14', @solve_rx_iq_q14 ...
);

if nargin == 0 || isempty(op)
  varargout{1} = api;
  return;
end

if ~isfield(api, op)
  error('qam256_research: unknown op "%s"', op);
end
fn = api.(op);
[varargout{1:max(1, nargout)}] = fn(varargin{:});
end

function [pam_tbl, inv_gray] = pam16_tables()
%PAM16_TABLES  IEEE 802.11ac/ax 16-PAM reflected Gray code for 256-QAM axes.
% 4-bit index 0..15 (MSB first) -> {-15,-13,...,+15}
pam_tbl = [-15, -13, -9, -11, -1, -3, -7, -5, 15, 13, 9, 11, 1, 3, 7, 5];
% Inverse lookup: quantized level index 0..15 (-15..+15) -> 4 Gray bits
inv_gray = [ ...
  0 0 0 0;  % -15
  0 0 0 1;  % -13
  0 0 1 1;  % -11
  0 0 1 0;  %  -9
  0 1 1 0;  %  -7
  0 1 1 1;  %  -5
  0 1 0 1;  %  -3
  0 1 0 0;  %  -1
  1 1 0 0;  %  +1
  1 1 0 1;  %  +3
  1 1 1 1;  %  +5
  1 1 1 0;  %  +7
  1 0 1 0;  %  +9
  1 0 1 1;  % +11
  1 0 0 1;  % +13
  1 0 0 0   % +15
];
end

function syms = qam256_map(bits)
%QAM256_MAP  Gray-mapped 256-QAM (8 bits/subcarrier, 1/sqrt(170) unit power).
bits = double(bits(:).');
nb = numel(bits);
if mod(nb, 8) ~= 0
  error('qam256_map: bit count (%d) must be a multiple of 8', nb);
end
[pam_tbl, ~] = pam16_tables();
B = reshape(bits, 8, []).';
idx_i = B(:, 1)*8 + B(:, 2)*4 + B(:, 3)*2 + B(:, 4) + 1;
idx_q = B(:, 5)*8 + B(:, 6)*4 + B(:, 7)*2 + B(:, 8) + 1;
syms = (pam_tbl(idx_i) + 1i * pam_tbl(idx_q)) / sqrt(170);
end

function bits = qam256_demap_hard(syms)
%QAM256_DEMAP_HARD  Hard-decision inverse of qam256_map.
[~, inv_gray] = pam16_tables();
x = syms(:).' * sqrt(170);
qi = min(15, max(0, floor((real(x) + 16) / 2))) + 1;
qq = min(15, max(0, floor((imag(x) + 16) / 2))) + 1;
B = [inv_gray(qi, :), inv_gray(qq, :)];
bits = reshape(B.', 1, []);
end

function llrs = qam256_demap_llr(syms, noise_var)
%QAM256_DEMAP_LLR  Exact max-log LLR soft demapper for Gray 256-QAM.
% Convention: LLR > 0 favors bit=1, LLR < 0 favors bit=0.
if nargin < 2 || isempty(noise_var)
  noise_var = 1.0;
end
nsym = numel(syms);
if isscalar(noise_var)
  nvar = repmat(max(double(noise_var), 1e-12), nsym, 1);
else
  nvar = max(double(noise_var(:)), 1e-12);
end

[pam_tbl, ~] = pam16_tables();
% Build A0/A1 level sets (8 levels each) for each of the 4 PAM bits
idx_0_15 = 0:15;
bits4 = [floor(idx_0_15 / 8); mod(floor(idx_0_15 / 4), 2); ...
         mod(floor(idx_0_15 / 2), 2); mod(idx_0_15, 2)];

x = syms(:).' * sqrt(170);
vi = real(x(:));
vq = imag(x(:));
L = zeros(nsym, 8);
scale = 1.0 ./ (170.0 * nvar);

for b = 1:4
  a0 = pam_tbl(bits4(b, :) == 0);
  a1 = pam_tbl(bits4(b, :) == 1);
  di0 = min(bsxfun(@minus, vi, a0).^2, [], 2);
  di1 = min(bsxfun(@minus, vi, a1).^2, [], 2);
  L(:, b) = (di0 - di1) .* scale;

  dq0 = min(bsxfun(@minus, vq, a0).^2, [], 2);
  dq1 = min(bsxfun(@minus, vq, a1).^2, [], 2);
  L(:, b + 4) = (dq0 - dq1) .* scale;
end
llrs = reshape(L.', 1, []);
end

function out = viterbi_soft_80211(llrs, crate, terminated)
%VITERBI_SOFT_80211  Soft-decision Viterbi decoder for 802.11 K=7 (133o, 171o).
% llrs: row vector of bit LLRs (>0 favors 1, <0 favors 0).
if nargin < 3
  terminated = true;
end
g0 = [1 0 1 1 0 1 1];
g1 = [1 1 1 1 0 0 1];

if abs(crate - 1/2) < 1e-9
  stream = llrs(:).';
  valid = ones(size(stream));
elseif abs(crate - 2/3) < 1e-9
  [stream, valid] = depunc_llr(llrs(:).', [1 1 1 0]);
elseif abs(crate - 3/4) < 1e-9
  [stream, valid] = depunc_llr(llrs(:).', [1 1 1 0 0 1]);
else
  error('viterbi_soft_80211: unsupported code rate');
end

if ~terminated
  stream = [stream, zeros(1, 12)];
  valid  = [valid,  zeros(1, 12)];
end

npairs = floor(numel(stream) / 2);
stream = stream(1:2*npairs);
valid  = valid(1:2*npairs);
A  = stream(1:2:end);
B  = stream(2:2:end);
vA = (valid(1:2:end) ~= 0);
vB = (valid(2:2:end) ~= 0);

nstates = 64;
prev0  = zeros(1, nstates);
prev1  = zeros(1, nstates);
outA0  = zeros(1, nstates);
outB0  = zeros(1, nstates);
outA1  = zeros(1, nstates);
outB1  = zeros(1, nstates);
u_for_ns = zeros(1, nstates);

for ns = 0:nstates-1
  u = floor(ns / 32);
  u_for_ns(ns+1) = u;
  low5 = mod(ns, 32);
  s0 = 2 * low5;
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

sA0 = 1 - 2*outA0;  sA1 = 1 - 2*outA1;
sB0 = 1 - 2*outB0;  sB1 = 1 - 2*outB1;

metric = inf(1, nstates);
metric(1) = 0;
dec_ps = zeros(npairs, nstates);

for t = 1:npairs
  d0 = zeros(1, nstates);
  d1 = zeros(1, nstates);
  if vA(t)
    ra = A(t);
    d0 = d0 + max(0, sA0 * ra);
    d1 = d1 + max(0, sA1 * ra);
  end
  if vB(t)
    rb = B(t);
    d0 = d0 + max(0, sB0 * rb);
    d1 = d1 + max(0, sB1 * rb);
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

function [stream, valid] = depunc_llr(coded, pat)
lp = numel(pat);
ngroups = ceil(numel(coded) / sum(pat == 1));
full_len = ngroups * lp;
stream = zeros(1, full_len);
valid = zeros(1, full_len);
ci = 1;
for gpos = 1:full_len
  if pat(mod(gpos - 1, lp) + 1) == 1
    if ci <= numel(coded)
      stream(gpos) = coded(ci);
      valid(gpos) = 1;
      ci = ci + 1;
    end
  end
end
end

function [waveform, info] = ofdm_tx_72mbps(payload_bytes, seed)
%OFDM_TX_72MBPS  Research 72 Mbps (256-QAM, rate-3/4, 288 ndbps) OFDM TX.
% Reuses convenc80211, scrambler80211, interleave80211, mapper80211,
% preamble80211, ofdm_symbol_mod, and pilot_polarity127.
if nargin < 2
  seed = [];
end

p = params_80211a();
nbpsc = 8;
crate = 3/4;
ncbps = 384;
ndbps = 288;
sig_rate_bits = [1 0 1 0];   % research MCS8 72 Mbps code (unused in 802.11a)

nbytes = numel(payload_bytes);
if nbytes < 1 || nbytes > 4095
  error('ofdm_tx_72mbps: PSDU length (%d) must be in 1..4095', nbytes);
end

% ---------- SIGNAL field (24 bits, BPSK-1/2) ----------
sig = zeros(1, 24);
sig(1:4) = sig_rate_bits;
sig(5) = 0;
v = double(nbytes);
for b = 1:12
  sig(5 + b) = mod(v, 2);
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
  bv = double(payload_bytes(k));   % cast before bit math per AGENTS.md
  for b = 1:8
    psdu_bits((k - 1)*8 + b) = mod(bv, 2);
    bv = floor(bv / 2);
  end
end
data_uncoded = [zeros(1, 16), psdu_bits, zeros(1, 6)];
npad = mod(-numel(data_uncoded), ndbps);
data_uncoded = [data_uncoded, zeros(1, npad)];
nsym = numel(data_uncoded) / ndbps;

[data_scr, ~, seed_used] = scrambler80211(data_uncoded, seed);
data_scr(16 + nbytes*8 + (1:6)) = 0;  % force encoder tail return to state 0
coded = convenc80211(data_scr, crate);
if mod(numel(coded), ncbps) ~= 0
  coded = [coded, zeros(1, mod(-numel(coded), ncbps))];
end
coded_int = interleave80211(coded, ncbps, nbpsc);
data_syms = qam256_map(coded_int);

% ---------- Assemble frame ----------
polarity = pilot_polarity127();
wave = ofdm_symbol_mod(sig_syms, polarity(1), p);
for s = 1:nsym
  blk = data_syms((s - 1)*48 + 1 : s*48);
  wave = [wave, ofdm_symbol_mod(blk, polarity(mod(s, 127) + 1), p)]; %#ok<AGROW>
end

[stf, ltf] = preamble80211();
waveform = [stf, ltf, wave];
info = struct('mbps', 72, 'nbytes', nbytes, 'ndata_sym', nsym, ...
              'total_samples', numel(waveform), 'ndbps', ndbps, ...
              'ncbps', ncbps, 'scrambler_seed', seed_used);
end

function [psdu, info] = ofdm_rx_72mbps(rx, opts)
%OFDM_RX_72MBPS  Research 72 Mbps (256-QAM, rate-3/4) OFDM RX.
% Reuses viterbi80211 (SIGNAL), descramble80211, crc32_80211, deinterleave80211.
if nargin < 2 || isempty(opts)
  opts = struct();
end
sfo_track_en = true;
if isfield(opts, 'sfo_track_en')
  sfo_track_en = logical(opts.sfo_track_en);
end
soft_decode = false;
if isfield(opts, 'soft_decode')
  soft_decode = logical(opts.soft_decode);
end

p = params_80211a();
polarity = pilot_polarity127();
fs = p.fs;
info = struct('ok', false, 'service_ok', false, 'fcs_ok', false, 'evm_db', NaN);

rx = rx(:).';
N = numel(rx);
L = 16;
if N < 400
  info.err = 'input shorter than minimum OFDM frame';
  psdu = [];
  return;
end

% ---------- 1. Bounded Schmidl-Cox packet detection ----------
P = rx(1+L:N) .* conj(rx(1:N-L));
cs = [0, cumsum(P)];
c = cs(1+L : N-L) - cs(1 : N-2*L);
p2 = abs(rx).^2;
ep = [0, cumsum(p2)];
e1 = ep(1+L : N-L) - ep(1 : N-2*L);
e2 = ep(1+2*L : N) - ep(1+L : N-L);
p_floor = max(1e-12, 1e-3 * mean(p2));
m = abs(c) ./ (0.5 * (e1 + e2) + p_floor);

th = 0.70;
above = find(m > th, 1);
if isempty(above)
  info.err = 'no packet detected';
  psdu = [];
  return;
end
drop = find(m(above:end) < th, 1);
detend = isempty(drop) * numel(m) + (~isempty(drop)) * (above + drop - 1);
if isempty(drop), detend = numel(m); else, detend = above + drop - 1; end
detstart = above;
detend_cap = min(detend, detstart + 200);

% ---------- 2. Coarse CFO ----------
mid = round((detstart + min(detend, detstart + 160 - 2*L)) / 2);
mid = max(1, min(mid, N - 2*L));
csum = sum(rx(mid+L:mid+2*L-1) .* conj(rx(mid:mid+L-1)));
cfo_coarse = angle(csum) / (2*pi*L) * fs;
t = (0:N-1) / fs;
rx1 = rx .* exp(-1i * 2*pi * cfo_coarse * t);

% ---------- 3. Fine LTF twin-peak sync ----------
[~, ltfref, Lseq] = preamble80211();
ltfT1 = ltfref(33:96);
ltf_norm = norm(ltfT1);
est0 = 1;
est1 = min(N - 128, detend_cap + 400);
if est1 < est0 + 64
  info.err = 'capture too short for LTF sync';
  psdu = [];
  return;
end
seg_w = rx1(est0 : est1 + 63);
xc_raw = conv(seg_w, fliplr(conj(ltfT1)), 'valid');
seg_pow = ep(est0 + 64 : est1 + 64) - ep(est0 : est1);
xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

ltf_start = -1;
bestpair = 0;
for a = 1:(numel(xc) - 64)
  if xc(a) > 0.45 && xc(a + 64) > 0.45
    score = xc(a) + xc(a + 64);
    if score > bestpair
      bestpair = score;
      ltf_start = est0 + a - 1;
    end
  end
end
if ltf_start < 0 || ltf_start + 127 + 80 > N
  info.err = 'no valid LTS twin peak found';
  psdu = [];
  return;
end

% ---------- 4. Fine CFO ----------
T1 = rx1(ltf_start : ltf_start + 63);
T2 = rx1(ltf_start + 64 : ltf_start + 127);
cfo_fine = angle(sum(T2 .* conj(T1))) / (2*pi*64) * fs;
cfo_total = cfo_coarse + cfo_fine;
rx2 = rx .* exp(-1i * 2*pi * cfo_total * t);
info.cfo_total_hz = cfo_total;

% ---------- 5. Channel estimation & LTF noise ----------
T1 = rx2(ltf_start : ltf_start + 63);
T2 = rx2(ltf_start + 64 : ltf_start + 127);
Y1 = fft(T1, 64);
Y2 = fft(T2, 64);
Yl = (Y1 + Y2) / 2;
H = zeros(1, 64);
used = [p.idx_data, p.idx_pilot];
H(used) = Yl(used) ./ Lseq(used);
noise_ltf = mean(abs(Y1(used) - Y2(used)).^2) / 2;

% ---------- 6. SIGNAL symbol ----------
pos = ltf_start + 128;
symsig = extract_sym(rx2, pos, 16, H, p, polarity(1), 0.0);
sbits = demapper80211(symsig, 1);
sdeint = deinterleave80211(sbits, 48, 1);
sigdec = viterbi80211(sdeint, 1/2, true);
sig24 = sigdec(1:24);

if ~isequal(sig24(1:4), [1 0 1 0])
  info.err = 'SIGNAL rate bits do not match 72 Mbps MCS8';
  psdu = [];
  return;
end
nbytes = 0;
for b = 1:12
  nbytes = nbytes + sig24(5 + b) * 2^(b - 1);
end
info.mbps = 72;
info.nbytes = nbytes;
info.reserved_ok = (sig24(5) == 0);
info.parity_ok = mod(sum(sig24(1:18)), 2) == 0;
info.tail_ok = all(sig24(19:24) == 0);
if ~info.reserved_ok || ~info.parity_ok || ~info.tail_ok || nbytes == 0
  info.err = 'SIGNAL header check failed';
  psdu = [];
  return;
end

% ---------- 7. DATA symbols (256-QAM, rate-3/4) ----------
nbpsc = 8;
crate = 3/4;
ncbps = 384;
ndbps = 288;
nsym = ceil((16 + nbytes*8 + 6) / ndbps);
min_sym_len = 80 - double(sfo_track_en);
if pos + 80 + min_sym_len * nsym - 1 > N
  info.err = 'truncated frame before end of DATA symbols';
  psdu = [];
  return;
end

all_eq_syms = zeros(1, nsym * 48);
pos = pos + 80;
theta_rad = 0.0;
omega_rad = 0.0;
pending_slip = 0;
alpha_sfo = 0.25;
beta_sfo = 0.03125;
two_pi_64 = 2*pi / 64.0;
pi_64 = pi / 64.0;

for s = 1:nsym
  cp_len = 16;
  if sfo_track_en && pending_slip ~= 0
    cp_len = 16 + pending_slip;
  end
  sym_len = cp_len + 64;
  if pos + sym_len - 1 > N
    info.err = 'truncated frame before end of DATA symbols';
    psdu = [];
    return;
  end
  [dsym, theta_meas] = extract_sym_sfo(rx2, pos, cp_len, H, p, polarity(mod(s, 127) + 1));
  if sfo_track_en
    theta_pred = theta_rad + omega_rad + pending_slip * two_pi_64;
    err_th = angle(exp(1i * (theta_meas - theta_pred)));
    theta_rad = angle(exp(1i * (theta_pred + alpha_sfo * err_th)));
    omega_rad = max(-0.002, min(0.002, omega_rad + beta_sfo * err_th));
    dsym = extract_sym(rx2, pos, cp_len, H, p, polarity(mod(s, 127) + 1), theta_rad);
    theta_next = theta_rad + omega_rad;
    if theta_next > pi_64
      pending_slip = -1;
    elseif theta_next < -pi_64
      pending_slip = 1;
    else
      pending_slip = 0;
    end
  end
  all_eq_syms((s - 1)*48 + 1 : s*48) = dsym;
  pos = pos + sym_len;
end

ideal_syms = qam256_map(qam256_demap_hard(all_eq_syms));
evm_err = mean(abs(all_eq_syms - ideal_syms).^2);
evm_ref = mean(abs(ideal_syms).^2);
info.evm_db = 10 * log10(max(evm_err, 1e-15) / max(evm_ref, 1e-15));

% Per-subcarrier noise variance estimate (LTF noise + H estimation variance)
nvar_sc = 1.5 * noise_ltf ./ max(abs(H(p.idx_data)).^2, 1e-12);
nvar_all = repmat(nvar_sc, 1, nsym);
all_llrs = qam256_demap_llr(all_eq_syms, nvar_all);

di_llr = deinterleave80211(all_llrs, ncbps, nbpsc);
if soft_decode
  dec = viterbi_soft_80211(di_llr, crate, false);
else
  dec = viterbi80211(double(di_llr > 0), crate, false);
end
ndec = (16 + nbytes*8 + 6) + mod(-(16 + nbytes*8 + 6), ndbps);
dec = dec(1:ndec);

% ---------- 8. Descramble + SERVICE + CRC-32 FCS ----------
descr = descramble80211(dec);
info.service_ok = all(descr(1:16) == 0);
psdubits = descr(17 : 16 + nbytes*8);
psdu = zeros(1, nbytes);
for k = 1:nbytes
  bv = 0;
  for b = 1:8
    bv = bv + psdubits((k - 1)*8 + b) * 2^(b - 1);
  end
  psdu(k) = bv;
end

if nbytes >= 5
  crc_calc = crc32_80211(psdu(1:end-4));
  b4 = double(psdu(end-3:end));
  crc_rx = uint32(b4(1)) + uint32(b4(2))*uint32(256) + ...
           uint32(b4(3))*uint32(65536) + uint32(b4(4))*uint32(16777216);
  info.fcs_ok = (crc_calc == crc_rx);
end
info.ok = info.reserved_ok && info.parity_ok && info.tail_ok;
end

function [dsym, theta_meas] = extract_sym_sfo(rx, pos, cp_len, H, p, pol)
seg = rx(pos + cp_len : pos + cp_len + 63);
Y = fft(seg, 64);
used = [p.idx_data, p.idx_pilot];
Eq = Y;
Eq(used) = Y(used) ./ H(used);
prx = Eq(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
zp = prx .* conj(pexp);
phi = angle(sum(zp));
S = zp(2)*conj(zp(1)) + zp(3)*conj(zp(2)) + zp(4)*conj(zp(3));
theta_meas = angle(S) / 14.0;
Eq = Eq .* exp(-1i * phi);
dsym = Eq(p.idx_data);
end

function dsym = extract_sym(rx, pos, cp_len, H, p, pol, theta_rad)
seg = rx(pos + cp_len : pos + cp_len + 63);
Y = fft(seg, 64);
used = [p.idx_data, p.idx_pilot];
Eq = Y;
Eq(used) = Y(used) ./ H(used);
prx = Eq(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
phi = angle(sum(prx .* conj(pexp)));
Eq(p.idx_data) = Eq(p.idx_data) .* exp(-1i * (phi + p.sc_data * theta_rad));
dsym = Eq(p.idx_data);
end

function sol = solve_rx_iq_q14(rx_i, rx_q)
%SOLVE_RX_IQ_Q14  Blind moment-based RX IQ solver targeting dfe_iq_comp.v CSRs.
xi = double(rx_i(:).');
xq = double(rx_q(:).');
xi = xi - mean(xi);
xq = xq - mean(xq);
r_ii = mean(xi .* xi);
r_qq = mean(xq .* xq);
r_iq = mean(xi .* xq);
det = r_ii * r_qq - r_iq * r_iq;
if r_ii <= 1e-12 || r_qq <= 1e-12 || det <= 1e-12
  error('solve_rx_iq_q14: degenerate I/Q capture');
end

c_i = sqrt(det) / r_ii;
c_p = -r_iq / r_ii;
c_q = 1.0;
if c_i > 1.0
  s = 1.0 / c_i;
  c_i = 1.0;
  c_q = s;
  c_p = c_p * s;
end

gi_q14 = max(-32768, min(32767, round(c_i * 16384)));
gq_q14 = max(-32768, min(32767, round(c_q * 16384)));
pc_q14 = max(-32768, min(32767, round(c_p * 16384)));

sol = struct( ...
  'gain_i_q14', gi_q14, ...
  'gain_q_q14', gq_q14, ...
  'phase_c_q14', pc_q14, ...
  'reg_0x44', bitshift(uint32(mod(pc_q14, 65536)), 16) + uint32(mod(gi_q14, 65536)), ...
  'reg_0x48', uint32(mod(gq_q14, 65536)) ...
);
end
