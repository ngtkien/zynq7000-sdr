function [psdu, info] = ofdm_rx_sync_fxp(rx)
%OFDM_RX_SYNC_FXP  Pre-Phase-C hardware-accurate fixed-point OFDM sync/FFT model.
% Models candidate xc7z020 PL receiver datapath using strictly integer/shift-add/
% CORDIC/LUT arithmetic (feeding existing soft/hard demap+Viterbi backend):
%   - 12-bit signed ADC quantization (peak-normalized to +-1536 if float input)
%   - Shift-add 3-segment Schmidl-Cox autocorrelator (no sqrt, no divider)
%   - 14-iteration integer CORDIC vectoring & NCO rotation (20-bit BAM phase)
%   - Signed 8-bit LTF matched filter + 64-sample twin-peak LTS-pair detector
%   - 16-bit fixed-point 64-pt radix-2 DIT FFT (Q1.14 twiddles, 1/64 scaling)
%   - Fixed-point 1-tap Q1.14 channel equalizer + CORDIC common pilot phase

p = params_80211a();
polarity = pilot_polarity127();
ndbps_tab = [24,36,48,72,96,144,192,216];
fs = 20e6;
info = struct('ok', false, 'fxp', true);

rx = rx(:).';
N = numel(rx);
if N < 400
  info.err = 'input shorter than minimum 802.11a frame';
  psdu = [];
  return;
end

% ---------- 1. 12-bit ADC Quantization (AGC target peak ~1536 LSB) ----------
pk = max(1e-12, max(max(abs(real(rx))), max(abs(imag(rx)))));
if pk <= 4.0
  adc_scale = 1536.0 / pk;
elseif pk > 2047.0
  adc_scale = 1536.0 / pk;
else
  adc_scale = 1.0;
end
rx_i = min(2047, max(-2048, round(real(rx) * adc_scale)));
rx_q = min(2047, max(-2048, round(imag(rx) * adc_scale)));

% ---------- 2. Streaming Schmidl-Cox Autocorrelator (no divider, no sqrt) ----------
L = 16;
% Complex delayed conjugate product right-shifted by 4 -> 20-bit sums
pr_i = rx_i(1+L:N) .* rx_i(1:N-L) + rx_q(1+L:N) .* rx_q(1:N-L);
pr_q = rx_q(1+L:N) .* rx_i(1:N-L) - rx_i(1+L:N) .* rx_q(1:N-L);
ci = [0, cumsum(pr_i)];
cq = [0, cumsum(pr_q)];
c_i = floor((ci(1+L:N-L) - ci(1:N-2*L)) / 16);
c_q = floor((cq(1+L:N-L) - cq(1:N-2*L)) / 16);
c_mag = vec_mag_shiftadd(c_i, c_q);

pwr = rx_i.^2 + rx_q.^2;
ep = [0, cumsum(pwr)];
e1 = ep(1+L:N-L) - ep(1:N-2*L);
e2 = ep(1+2*L:N) - ep(1+L:N-L);
e_avg = floor((e1 + e2) / 32);   % floor((E1+E2)/2 / 16) matching c_i/c_q >> 4
e_floor = max(64, round(0.01 * mean(pwr)));

% Divider-free threshold: 16 * |C| >= 11 * E_avg (0.6875)
det = (16 * c_mag >= 11 * e_avg) & (e_avg >= e_floor);
above = find(det, 1);
if isempty(above)
  info.err = 'fxp Schmidl-Cox: no packet detected';
  psdu = [];
  return;
end
drop = find(~det(above:end), 1);
if isempty(drop)
  detend = numel(det);
else
  detend = above + drop - 1;
end
detstart = above;
detend_cap = min(detend, detstart + 200);
info.sc_metric_fxp = max(double(c_mag(detstart:detend_cap)) ./ max(1, double(e_avg(detstart:detend_cap))));

% ---------- 3. Integer 14-iter CORDIC Coarse CFO + NCO Derotation ----------
mid = round((detstart + min(detend, detstart + 160 - 2*L)) / 2);
mid = max(1, min(mid, N - 2*L));
sum_re = sum(rx_i(mid+L:mid+2*L-1) .* rx_i(mid:mid+L-1) + rx_q(mid+L:mid+2*L-1) .* rx_q(mid:mid+L-1));
sum_im = sum(rx_q(mid+L:mid+2*L-1) .* rx_i(mid:mid+L-1) - rx_i(mid+L:mid+2*L-1) .* rx_q(mid:mid+L-1));
[ang_bam20, ~] = cordic_vec_20(sum_re, sum_im);  % signed 20-bit BAM: 2^20 == 2*pi
dphi_coarse = floor((ang_bam20 + 8) / 16);       % divide by L=16 via bitshift
info.cfo_coarse_hz = double(dphi_coarse) / 1048576.0 * fs;

[rx1_i, rx1_q] = cordic_nco_rotate(rx_i, rx_q, -dphi_coarse);

% ---------- 4. Signed 8-bit LTF Correlator + LTS-Pair Detector ----------
[~, ltfref] = preamble80211();
ltfT1 = ltfref(33:96);
ltf8_scale = 120.0 / max(max(abs(real(ltfT1))), max(abs(imag(ltfT1))));
ltf8_i = round(real(ltfT1) * ltf8_scale);
ltf8_q = round(imag(ltfT1) * ltf8_scale);

est0 = 1;
est1 = min(N - 128, detend_cap + 400);
if est1 < est0 + 64
  info.err = 'capture too short for LTF sync';
  psdu = [];
  return;
end
seg1_i = rx1_i(est0 : est1 + 63);
seg1_q = rx1_q(est0 : est1 + 63);
% Signed 8-bit matched filter correlation (shift >> 6)
xc_re = floor((conv(seg1_i, fliplr(ltf8_i), 'valid') + conv(seg1_q, fliplr(ltf8_q), 'valid')) / 64);
xc_im = floor((conv(seg1_q, fliplr(ltf8_i), 'valid') - conv(seg1_i, fliplr(ltf8_q), 'valid')) / 64);
xc_mag = vec_mag_shiftadd(xc_re, xc_im);

% Power-normalized squared comparison without sqrt/div:
% (xc_mag)^2 * 10 > 2 * e64 * ltf8_pow  (equivalent to |xc| > ~0.45)
ltf8_pow = sum(ltf8_i.^2 + ltf8_q.^2);
p2_1 = rx1_i.^2 + rx1_q.^2;
ep_1 = [0, cumsum(p2_1)];
e64  = ep_1(est0 + 64 : est1 + 64) - ep_1(est0 : est1);
xc_sq = (double(xc_mag) * 64.0).^2;
valid_pk = (xc_sq * 5.0 > double(e64) * double(ltf8_pow));

ltf_start = -1;
best_score = 0;
npk = numel(xc_mag);
for a = 1:(npk - 64)
  if valid_pk(a) && valid_pk(a+64)
    sc = double(xc_mag(a)) + double(xc_mag(a+64));
    if sc > best_score
      best_score = sc;
      ltf_start = est0 + a - 1;
    end
  end
end
if ltf_start < 0
  [~, imx] = max(xc_sq ./ max(1.0, double(e64)));
  ltf_start = est0 + imx - 1;
end
info.ltf_start = ltf_start;

if ltf_start + 127 + 80 > N
  info.err = 'truncated frame before SIGNAL field';
  psdu = [];
  return;
end

% ---------- 5. Fine CFO via Integer CORDIC (L = 64 -> bitshift >> 6) ----------
T1_i = rx1_i(ltf_start : ltf_start+63);
T1_q = rx1_q(ltf_start : ltf_start+63);
T2_i = rx1_i(ltf_start+64 : ltf_start+127);
T2_q = rx1_q(ltf_start+64 : ltf_start+127);
f_re = sum(T2_i .* T1_i + T2_q .* T1_q);
f_im = sum(T2_q .* T1_i - T2_i .* T1_q);
[fang_bam20, ~] = cordic_vec_20(f_re, f_im);
dphi_fine = floor((fang_bam20 + 32) / 64);
dphi_total = dphi_coarse + dphi_fine;
info.cfo_fine_hz  = double(dphi_fine) / 1048576.0 * fs;
info.cfo_total_hz = double(dphi_total) / 1048576.0 * fs;

[rx2_i, rx2_q] = cordic_nco_rotate(rx_i, rx_q, -dphi_total);

% ---------- 6. Fixed-Point 64-pt FFT Channel Estimator ----------
% Scale 12-bit RX by << 4 (Q15.0) before 16-bit 1/64 DIT FFT so small signals retain resolution
[Y1_i, Y1_q] = fft64_fxp(rx2_i(ltf_start:ltf_start+63) * 16, rx2_q(ltf_start:ltf_start+63) * 16);
[Y2_i, Y2_q] = fft64_fxp(rx2_i(ltf_start+64:ltf_start+127) * 16, rx2_q(ltf_start+64:ltf_start+127) * 16);
Yl_i = floor((Y1_i + Y2_i) / 2);
Yl_q = floor((Y1_q + Y2_q) / 2);

Lneg = [1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1];
Lpos = [1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1];
Lseq = zeros(1, 64);
for j = 1:26
  Lseq(mod(j-27, 64)+1) = Lneg(j);
  Lseq(mod(j, 64)+1)    = Lpos(j);
end
used = [p.idx_data, p.idx_pilot];
H_i = zeros(1, 64);
H_q = zeros(1, 64);
H_i(used) = Yl_i(used) .* Lseq(used);
H_q(used) = Yl_q(used) .* Lseq(used);

% Precompute Q1.14 fixed-point inverse channel weights: 1/H in Q2.14-ish fixed-point
% Normalized so equalized unit carrier maps to Q2.12 integer = 4096 (4096 == 1.0)
invH_i = zeros(1, 64);
invH_q = zeros(1, 64);
hmag2 = H_i(used).^2 + H_q(used).^2;
invH_i(used) = round(4096.0 * H_i(used) ./ max(1.0, hmag2));
invH_q(used) = round(-4096.0 * H_q(used) ./ max(1.0, hmag2));
% Adaptive fractional shift to keep subcarriers in Q2.12 (invH scale = 2^16 -> eq scale = 2^12)
inv_sh = 16;
invH_i(used) = round(268435456.0 * H_i(used) ./ max(1.0, hmag2)); % 2^28 / |H|^2
invH_q(used) = round(-268435456.0 * H_q(used) ./ max(1.0, hmag2));

% ---------- 7. SIGNAL Symbol ----------
pos = ltf_start + 128;
symsig = extract_symbol_fxp(rx2_i, rx2_q, pos, invH_i, invH_q, inv_sh, p, polarity(1));
sbits = demapper80211(symsig, 1);
sdeint = deinterleave80211(sbits, 48, 1);
sigdec = viterbi80211(sdeint, 1/2, true);
sig24 = sigdec(1:24);
ratesig = sprintf('%d%d%d%d', sig24(1:4));
ratemap = containers.Map({'1101','1111','0101','0111','1001','1011','0001','0011'}, ...
                         {6,9,12,18,24,36,48,54});
if ~isKey(ratemap, ratesig)
  info.err = ['SIGNAL rate bits invalid: ' ratesig];
  psdu = [];
  return;
end
mbps = ratemap(ratesig);
nbytes = 0;
for b = 1:12
  nbytes = nbytes + sig24(5+b) * 2^(b-1);
end
info.mbps = mbps;
info.nbytes = nbytes;
parity_ok = mod(sum(sig24(1:18)), 2) == 0;
tail_ok   = all(sig24(19:24) == 0);
info.parity_ok = parity_ok;
info.tail_ok   = tail_ok;
if ~parity_ok || ~tail_ok || nbytes == 0 || nbytes > 4095
  info.err = 'SIGNAL header check failed';
  psdu = [];
  return;
end

% ---------- 8. DATA Symbols ----------
ri = find([p.rates.mbps] == mbps, 1);
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = 48 * nbpsc;
ndbps = ndbps_tab(ri);
nsym  = ceil((16 + nbytes*8 + 6) / ndbps);
if pos + 80*(1 + nsym) - 1 > N
  info.err = 'truncated frame before end of DATA symbols';
  psdu = [];
  return;
end

allbits = zeros(1, nsym * ncbps);
all_eq_syms = zeros(1, nsym * 48);
pos = pos + 80;
for s = 1:nsym
  dsym = extract_symbol_fxp(rx2_i, rx2_q, pos, invH_i, invH_q, inv_sh, p, polarity(mod(s,127)+1));
  db = demapper80211(dsym, nbpsc);
  all_eq_syms((s-1)*48+1 : s*48) = dsym;
  allbits((s-1)*ncbps+1 : s*ncbps) = db;
  pos = pos + 80;
end

ideal_syms = mapper80211(demapper80211(all_eq_syms, nbpsc), nbpsc);
evm_err = mean(abs(all_eq_syms - ideal_syms).^2);
evm_ref = mean(abs(ideal_syms).^2);
info.evm_db = 10 * log10(max(evm_err, 1e-15) / max(evm_ref, 1e-15));

di = deinterleave80211(allbits, ncbps, nbpsc);
dec = viterbi80211(di, crate, false);
ndec = (16 + nbytes*8 + 6) + mod(-(16+nbytes*8+6), ndbps);
dec = dec(1:ndec);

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
info.ok = info.parity_ok && info.tail_ok;
end

function dsym = extract_symbol_fxp(rx_i, rx_q, pos, invH_i, invH_q, inv_sh, p, pol)
if pos + 79 > numel(rx_i)
  dsym = zeros(1, 48);
  return;
end
[Y_i, Y_q] = fft64_fxp(rx_i(pos+16:pos+79) * 16, rx_q(pos+16:pos+79) * 16);
used = [p.idx_data, p.idx_pilot];
% Equalize: (Y * invH) >> inv_sh -> ~Q2.12 (4096 == 1.0)
eq_i = zeros(1, 64);
eq_q = zeros(1, 64);
eq_i(used) = round((Y_i(used) .* invH_i(used) - Y_q(used) .* invH_q(used)) / (2^inv_sh));
eq_q(used) = round((Y_i(used) .* invH_q(used) + Y_q(used) .* invH_i(used)) / (2^inv_sh));

% Common pilot phase error via 14-iter integer CORDIC
pr_i = eq_i(p.idx_pilot);
pr_q = eq_q(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
z_re = sum(pr_i .* pexp);
z_im = sum(pr_q .* pexp);
[phi_bam20, ~] = cordic_vec_20(z_re, z_im);

[der_i, der_q] = cordic_rot_single(eq_i(p.idx_data), eq_q(p.idx_data), -phi_bam20);
dsym = (der_i + 1i * der_q) / 4096.0;
end

function mag = vec_mag_shiftadd(vi, vq)
ai = abs(vi);
aq = abs(vq);
mx = max(ai, aq);
mn = min(ai, aq);
l1 = mx + floor(mn / 8) - floor(mx / 128);
l2 = mx - floor(mx / 16) + floor(mn / 4) + floor(mn / 8);
l3 = mx - (floor(mx / 8) + floor(mx / 16)) + floor(mn / 2) + floor(mn / 8);
mag = max(mx, max(l1, max(l2, l3)));
end

function [ang_bam20, mag_scaled] = cordic_vec_20(xin, yin)
%CORDIC_VEC_20  14-iteration integer CORDIC vectoring mode (20-bit BAM angle).
% 2^20 = 1048576 represents 2*pi; [-524288 .. +524287] = [-pi .. +pi).
persistent atan_lut
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
end
x = double(xin);
y = double(yin);
ang = 0;
if x < 0
  if y >= 0
    xt = y; yt = -x; ang = 262144;    % +pi/2
  else
    xt = -y; yt = x; ang = -262144;   % -pi/2
  end
  x = xt;
  y = yt;
end
% Scale up modestly if inputs are tiny to preserve LSBs during right shifts
x = x * 16;
y = y * 16;
for k = 0:13
  if y < 0
    xn = x - round(y / (2^k));
    yn = y + round(x / (2^k));
    ang = ang - atan_lut(k+1);
  else
    xn = x + round(y / (2^k));
    yn = y - round(x / (2^k));
    ang = ang + atan_lut(k+1);
  end
  x = xn;
  y = yn;
end
ang_bam20 = ang;
mag_scaled = x / 16;
end

function [yi, yq] = cordic_rot_single(xi, xq, phi_bam20)
%CORDIC_ROT_SINGLE Rotate vector array (xi, xq) by uniform BAM20 angle.
persistent atan_lut K_q14
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
  K_q14 = round(16384 * prod(1 ./ sqrt(1 + 2.^(-2*(0:13)))));
end
ang = mod(phi_bam20 + 524288, 1048576) - 524288;
x = xi * 16;
y = xq * 16;
if ang > 262144
  xt = -y; yt = x; ang = ang - 262144; x = xt; y = yt;
elseif ang < -262144
  xt = y; yt = -x; ang = ang + 262144; x = xt; y = yt;
end
for k = 0:13
  if ang >= 0
    xn = x - round(y / (2^k));
    yn = y + round(x / (2^k));
    ang = ang - atan_lut(k+1);
  else
    xn = x + round(y / (2^k));
    yn = y - round(x / (2^k));
    ang = ang + atan_lut(k+1);
  end
  x = xn;
  y = yn;
end
yi = round((x * K_q14) / (16 * 16384));
yq = round((y * K_q14) / (16 * 16384));
end

function [yi, yq] = cordic_nco_rotate(xi, xq, dphi_bam20)
%CORDIC_NCO_ROTATE Sample-by-sample integer CORDIC NCO frequency shift.
persistent atan_lut K_q14
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
  K_q14 = round(16384 * prod(1 ./ sqrt(1 + 2.^(-2*(0:13)))));
end
n = numel(xi);
phases = mod((0:n-1) * dphi_bam20 + 524288, 1048576) - 524288;
x = xi * 16;
y = xq * 16;
q_pos = (phases > 262144);
q_neg = (phases < -262144);
if any(q_pos)
  xt = -y(q_pos); yt = x(q_pos);
  x(q_pos) = xt; y(q_pos) = yt;
  phases(q_pos) = phases(q_pos) - 262144;
end
if any(q_neg)
  xt = y(q_neg); yt = -x(q_neg);
  x(q_neg) = xt; y(q_neg) = yt;
  phases(q_neg) = phases(q_neg) + 262144;
end
for k = 0:13
  pos_m = (phases >= 0);
  sgn = ones(1, n);
  sgn(~pos_m) = -1;
  xn = x - sgn .* round(y / (2^k));
  yn = y + sgn .* round(x / (2^k));
  phases = phases - sgn * atan_lut(k+1);
  x = xn;
  y = yn;
end
yi = round((x * K_q14) / (16 * 16384));
yq = round((y * K_q14) / (16 * 16384));
end

function [Yr, Yi] = fft64_fxp(xr, xi)
%FFT64_FXP  16-bit fixed-point 64-pt radix-2 DIT FFT (Q1.14 twiddles, /2 per stage).
persistent bitrev W_re W_im
if isempty(bitrev)
  bitrev = zeros(1, 64);
  for n = 0:63
    b = 0; v = n;
    for k = 1:6
      b = b*2 + mod(v, 2);
      v = floor(v / 2);
    end
    bitrev(n+1) = b + 1;
  end
  W_re = round(16384 * cos(2*pi*(0:31)/64));
  W_im = round(-16384 * sin(2*pi*(0:31)/64));
end
Yr = round(double(xr(bitrev)));
Yi = round(double(xi(bitrev)));
for stage = 1:6
  m = 2^stage;
  half = m / 2;
  stride = 64 / m;
  for k = 0:m:63
    for j = 0:half-1
      tw_idx = j * stride + 1;
      wr = W_re(tw_idx);
      wi = W_im(tw_idx);
      ia = k + j + 1;
      ib = k + j + half + 1;
      % Q1.14 complex multiply -> scale back to integer
      tr = round((Yr(ib)*wr - Yi(ib)*wi) / 16384);
      ti = round((Yr(ib)*wi + Yi(ib)*wr) / 16384);
      ur = Yr(ia);
      ui = Yi(ia);
      % /2 stage scaling -> net 1/64 scaling at FFT output (matches 64-pt DFT scaling)
      Yr(ia) = round((ur + tr) / 2);
      Yi(ia) = round((ui + ti) / 2);
      Yr(ib) = round((ur - tr) / 2);
      Yi(ib) = round((ui - ti) / 2);
    end
  end
end
end
