function [psdu, info] = ofdm_rx(rx, opts)
%OFDM_RX  IEEE 802.11a/g OFDM receiver — companion to ofdm_tx.
% rx: complex baseband at 20 MSPS, may contain noise, CFO, SFO, integer offset.
% opts: optional struct (opts.sfo_track_en, default true).
% Returns decoded PSDU bytes (row vector) and info struct.
% Stages: vectorized bounded Schmidl-Cox detect -> coarse CFO -> LTF fine sync ->
% fine CFO -> channel estimate + LTF SNR -> SIGNAL parity/tail gate ->
% per-symbol equalize + CPE & Type-II SFO pilot tracking + CP slip ->
% hard demap + EVM -> deinterleave -> depuncturing Viterbi ->
% descramble + SERVICE check -> parse.

if nargin < 2 || isempty(opts)
  opts = struct();
end
sfo_track_en = true;
if isfield(opts, 'sfo_track_en')
  sfo_track_en = logical(opts.sfo_track_en);
end

p = params_80211a();
polarity = pilot_polarity127();
fs = p.fs;
info = struct('ok', false);

rx = rx(:).';   % row
N = numel(rx);
L = 16;
if N < 400
  info.err = 'input shorter than minimum 802.11a frame';
  psdu = [];
  return;
end

% ---------- 1. Vectorized bounded Schmidl-Cox packet detection ----------
P = rx(1+L:N) .* conj(rx(1:N-L));
cs = [0, cumsum(P)];
c = cs(1+L : N-L) - cs(1 : N-2*L);

p2 = abs(rx).^2;
ep = [0, cumsum(p2)];
e1 = ep(1+L : N-L)   - ep(1 : N-2*L);
e2 = ep(1+2*L : N)   - ep(1+L : N-L);
p_floor = max(1e-12, 1e-3 * mean(p2));
m = abs(c) ./ (0.5 * (e1 + e2) + p_floor);

th = 0.70;
above = find(m > th, 1);
if isempty(above)
  info.err = 'no packet detected';
  psdu = [];
  return;
end
% plateau end: first drop below threshold after onset (capped to preamble span)
drop = find(m(above:end) < th, 1);
if isempty(drop)
  detend = numel(m);
else
  detend = above + drop - 1;
end
detstart = above;
detend_cap = min(detend, detstart + 200);
info.sc_metric_max = max(m(detstart:detend_cap));

% ---------- 2. Coarse CFO from STF autocorrelation (sign: delayed * conj(early)) ----------
mid = round((detstart + min(detend, detstart + 160 - 2*L)) / 2);
mid = max(1, min(mid, N - 2*L));
csum = sum(rx(mid+L:mid+2*L-1) .* conj(rx(mid:mid+L-1)));
cfo_coarse = angle(csum) / (2*pi*L) * fs;   % Hz (positive = +Hz)
info.cfo_coarse_hz = cfo_coarse;
t = (0:N-1) / fs;
rx1 = rx .* exp(-1i*2*pi*cfo_coarse*t);

% ---------- 3. Fine sync: vectorized LTF cross-correlation + LTS-pair check ----------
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
% conv(..., 'valid') computes sum(seg_w(n:n+63) .* conj(ltfT1)) directly
xc_raw = conv(seg_w, fliplr(conj(ltfT1)), 'valid');
seg_pow = ep(est0 + 64 : est1 + 64) - ep(est0 : est1);
xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

% LTS-pair detection: two LTF replicas produce twin peaks 64 samples apart
ltf_start = -1;
bestpair = 0;
npk = numel(xc);
for a = 1:npk-64
  if xc(a) > 0.45 && xc(a+64) > 0.45
    score = xc(a) + xc(a+64);
    if score > bestpair
      bestpair = score;
      ltf_start = est0 + a - 1;
    end
  end
end
if ltf_start < 0
  info.err = 'no LTS twin peak found';
  psdu = [];
  return;
end
info.ltf_start = ltf_start;

if ltf_start + 127 + 80 > N
  info.err = 'truncated frame before SIGNAL field';
  psdu = [];
  return;
end

% ---------- 4. Fine CFO from the two LTF halves ----------
T1 = rx1(ltf_start : ltf_start+63);
T2 = rx1(ltf_start+64 : ltf_start+127);
phi = angle(sum(T2 .* conj(T1)));
cfo_fine = phi / (2*pi*64) * fs;
info.cfo_fine_hz = cfo_fine;
cfo_total = cfo_coarse + cfo_fine;
rx2 = rx .* exp(-1i*2*pi*cfo_total*t);
info.cfo_total_hz = cfo_total;

% re-extract LTF with corrected total CFO
T1 = rx2(ltf_start : ltf_start+63);
T2 = rx2(ltf_start+64 : ltf_start+127);

% ---------- 5. Channel estimation & LTF SNR ----------
Y1 = fft(T1, 64);
Y2 = fft(T2, 64);
Yl = (Y1 + Y2) / 2;
H = zeros(1,64);
used = [p.idx_data, p.idx_pilot];
H(used) = Yl(used) ./ Lseq(used);
noise_ltf = mean(abs(Y1(used) - Y2(used)).^2) / 2;
sig_ltf   = mean(abs(Yl(used)).^2);
info.snr_proxy_db = 10 * log10(sig_ltf / max(noise_ltf, 1e-15));

% ---------- 6. SIGNAL symbol (terminated Viterbi + reserved/parity/tail gate) ----------
pos = ltf_start + 128;
symsig = extract_symbol(rx2, pos, H, p, polarity(1));
sbits = demapper80211(symsig, 1);
sdeint = deinterleave80211(sbits, 48, 1);
sigdec = viterbi80211(sdeint, 1/2, true);
sig24 = sigdec(1:24);
sigbits = sig24(1:4);
ri = [];
for k = 1:numel(p.rates)
  if isequal(sigbits, p.rates(k).sigbits)
    ri = k;
    break;
  end
end
if isempty(ri)
  info.err = ['SIGNAL rate bits invalid: ' sprintf('%d%d%d%d', sigbits)];
  psdu = [];
  return;
end
mbps = p.rates(ri).mbps;
nbytes = 0;
for b = 1:12
  nbytes = nbytes + sig24(5+b) * 2^(b-1);
end
info.mbps = mbps;
info.nbytes = nbytes;
reserved_ok = (sig24(5) == 0);
parity_ok = mod(sum(sig24(1:18)), 2) == 0;
tail_ok   = all(sig24(19:24) == 0);
info.reserved_ok = reserved_ok;
info.parity_ok = parity_ok;
info.tail_ok   = tail_ok;

if ~reserved_ok || ~parity_ok || ~tail_ok || nbytes == 0
  info.err = 'SIGNAL header reserved/parity/tail/length check failed';
  psdu = [];
  return;
end

% ---------- 7. DATA symbols (untruncated Viterbi for scrambled pad bits) ----------
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;
nsym  = ceil((16 + nbytes*8 + 6) / ndbps);
% Allow +/-1-sample CP slips when SFO tracking is active
min_sym_len = 79;
if ~sfo_track_en
  min_sym_len = 80;
end
if pos + 80 + min_sym_len * nsym - 1 > N
  info.err = 'truncated frame before end of DATA symbols';
  psdu = [];
  return;
end

allbits = zeros(1, nsym * ncbps);
all_eq_syms = zeros(1, nsym * 48);
pos = pos + 80;   % move past SIGNAL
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
    cp_len = 16 + pending_slip;   % 15 (-1) or 17 (+1)
  end
  sym_len = cp_len + 64;
  if pos + sym_len - 1 > N
    info.err = 'truncated frame before end of DATA symbols';
    psdu = [];
    return;
  end
  [dsym, theta_meas] = extract_symbol_sfo_track(rx2, pos, cp_len, H, p, polarity(mod(s,127)+1));
  if sfo_track_en
    theta_pred = theta_rad + omega_rad + pending_slip * two_pi_64;
    err_th = angle(exp(1i * (theta_meas - theta_pred)));
    theta_rad = angle(exp(1i * (theta_pred + alpha_sfo * err_th)));
    omega_rad = max(-0.002, min(0.002, omega_rad + beta_sfo * err_th));
    dsym = extract_symbol_apply(rx2, pos, cp_len, H, p, polarity(mod(s,127)+1), theta_rad);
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
  db = demapper80211(dsym, nbpsc);
  all_eq_syms((s-1)*48+1 : s*48) = dsym;
  allbits((s-1)*ncbps+1 : s*ncbps) = db;
  pos = pos + sym_len;
end
info.sfo_ppm_est = (omega_rad / (80.0 * two_pi_64)) * 1e6;
info.sfo_slips = sfo_slips;

ideal_syms = mapper80211(demapper80211(all_eq_syms, nbpsc), nbpsc);
evm_err = mean(abs(all_eq_syms - ideal_syms).^2);
evm_ref = mean(abs(ideal_syms).^2);
info.evm_db = 10 * log10(max(evm_err, 1e-15) / max(evm_ref, 1e-15));

di = deinterleave80211(allbits, ncbps, nbpsc);
dec = viterbi80211(di, crate, false);
ndec = (16 + nbytes*8 + 6) + mod(-(16+nbytes*8+6), ndbps);
dec = dec(1:ndec);

% ---------- 8. Descramble + parse + SERVICE gate ----------
descr = descramble80211(dec);
info.service_ok = all(descr(1:16) == 0);
psdubits = descr(17 : 16 + nbytes*8);
psdu = zeros(1, nbytes);
for k = 1:nbytes
  v = 0;
  for b = 1:8
    v = v + psdubits((k-1)*8+b) * 2^(b-1);
  end
  psdu(k) = v;
end
info.ok = info.reserved_ok && info.parity_ok && info.tail_ok;
end

function dsym = extract_symbol(rx, pos, H, p, pol)
%EXTRACT_SYMBOL Strip CP, FFT, equalize, pilot-derotate, return 48 data subcarriers.
dsym = extract_symbol_apply(rx, pos, 16, H, p, pol, 0.0);
end

function [dsym, theta_meas] = extract_symbol_sfo_track(rx, pos, cp_len, H, p, pol)
%EXTRACT_SYMBOL_SFO_TRACK Measure CPE + equal-spacing pilot slope theta_meas.
if pos + cp_len + 63 > numel(rx)
  dsym = zeros(1, 48);
  theta_meas = 0.0;
  return;
end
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

function dsym = extract_symbol_apply(rx, pos, cp_len, H, p, pol, theta_rad)
%EXTRACT_SYMBOL_APPLY Strip CP, FFT, equalize, and remove CPE + linear SFO tilt.
if pos + cp_len + 63 > numel(rx)
  dsym = zeros(1, 48);
  return;
end
seg = rx(pos + cp_len : pos + cp_len + 63);
Y = fft(seg, 64);
Eq = Y;
used = [p.idx_data, p.idx_pilot];
Eq(used) = Y(used) ./ H(used);
prx = Eq(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
phi = angle(sum(prx .* conj(pexp)));
Eq(p.idx_data) = Eq(p.idx_data) .* exp(-1i * (phi + p.sc_data * theta_rad));
dsym = Eq(p.idx_data);
end
