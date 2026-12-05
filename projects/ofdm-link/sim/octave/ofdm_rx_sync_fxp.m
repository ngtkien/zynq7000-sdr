function [psdu, info] = ofdm_rx_sync_fxp(rx, opts)
%OFDM_RX_SYNC_FXP  Hardware-aligned fixed-point OFDM sync/CORDIC/FFT model.
% Models the xc7z020 PL receiver datapath (projects/fpga-platform/rtl/ofdm_phy):
%   - 12-bit signed ADC quantization (peak-normalized to +-1536 if float input)
%   - Shift-add 3-segment Schmidl-Cox autocorrelator (no sqrt, no divider)
%   - 14-iter integer CORDIC vectoring & NCO rotation (ofdm_cordic20.v):
%       arithmetic right-shift (>>> via floor/2^k), <<6 rotation pre-scale,
%       K_q14=9949 + 2^19 rounding, sat12 output clamping
%   - Signed 8-bit LTF matched filter + 64-sample twin-peak LTS-pair detector
%       (rejects packet if no twin peak is found)
%   - Bit-exact 16-bit 64-pt Radix-2^2 SDF FFT (ofdm_fft_sdf.v):
%       <<2 internal scaling, +1>>1 butterfly rounding, Q1.14 quarter-wave
%       twiddles (+8192>>14), final +2>>2 output rounding + sat16
%   - Fixed-point 1-tap channel equalizer + CORDIC CPE + Type-II SFO & CP slip
%
% Bit-exact RTL comparison hook (optional 2nd arg `opts` struct):
%   - opts.trace = true      : populates info.trace (rx_i/q, dphi_*, rx1/rx2, Y1/Y2, sig_Y)
%   - opts.sfo_track_en      : enable/disable Type-II SFO + CP slip (default true)
%   - opts.op = 'fft64'      : returns [Y_i, Y_q] = fft64_fxp(opts.i, opts.q)
%   - opts.op = 'cordic_vec' : returns [ang_bam20, mag] = cordic_vec_20(opts.x, opts.y)
%   - opts.op = 'cordic_nco' : returns [yi, yq] = cordic_nco_rotate(opts.i, opts.q, opts.dphi)
%
% Documented remaining gaps vs RTL (projects/fpga-platform/rtl/ofdm_phy):
%   1) Equalizer divider (ofdm_chan_eq.v): RTL computes 1/|H|^2 via a 4-engine
%      8-cycle Radix-4 iterative divider + CLZ normalization, applies Q1.15
%      incremental CORDIC CPE+SFO derotation BEFORE ZF division, and outputs Q3.12;
%      this model computes invH via double division and rotates AFTER eq.
%   2) Viterbi backend (ofdm_demap_deint.v + ofdm_viterbi_k7.v): RTL uses
%      4-bit CSI-weighted soft LLRs and a sliding-window soft Viterbi; this
%      model feeds hard-decision demapper80211 + viterbi80211.
%   3) Sync control timing (ofdm_stf_sync.v / ofdm_lts_corr.v): RTL uses
%      min_plateau persistence and fixed-point LTF thresholds rather than
%      window-normalized peak search.

if nargin >= 2 && isstruct(opts) && isfield(opts, 'op')
  switch opts.op
    case 'fft64'
      [psdu, info] = fft64_fxp(opts.i, opts.q);
      return;
    case 'cordic_vec'
      [psdu, info] = cordic_vec_20(opts.x, opts.y);
      return;
    case 'cordic_nco'
      [psdu, info] = cordic_nco_rotate(opts.i, opts.q, opts.dphi);
      return;
    otherwise
      error('Unknown ofdm_rx_sync_fxp hook op: %s', opts.op);
  end
end

do_trace = (nargin >= 2 && isstruct(opts) && isfield(opts, 'trace') && opts.trace);
sfo_track_en = true;
if nargin >= 2 && isstruct(opts) && isfield(opts, 'sfo_track_en')
  sfo_track_en = logical(opts.sfo_track_en);
end

p = params_80211a();
polarity = pilot_polarity127();
fs = p.fs;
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
if pk <= 4.0 || pk > 2047.0
  adc_scale = 1536.0 / pk;
else
  adc_scale = 1.0;
end
rx_i = min(2047, max(-2048, round(real(rx) * adc_scale)));
rx_q = min(2047, max(-2048, round(imag(rx) * adc_scale)));

% ---------- 2. Streaming Schmidl-Cox Autocorrelator (no divider, no sqrt) ----------
L = 16;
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
e_avg = floor((e1 + e2) / 32);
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
[ang_bam20, ~] = cordic_vec_20(sum_re, sum_im);
dphi_coarse = floor((ang_bam20 + 8) / 16);
info.cfo_coarse_hz = double(dphi_coarse) / 1048576.0 * fs;

[rx1_i, rx1_q] = cordic_nco_rotate(rx_i, rx_q, -dphi_coarse);

% ---------- 4. Signed 8-bit LTF Correlator + LTS-Pair Detector ----------
[~, ltfref, Lseq] = preamble80211();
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
xc_re = floor((conv(seg1_i, fliplr(ltf8_i), 'valid') + conv(seg1_q, fliplr(ltf8_q), 'valid')) / 64);
xc_im = floor((conv(seg1_q, fliplr(ltf8_i), 'valid') - conv(seg1_i, fliplr(ltf8_q), 'valid')) / 64);
xc_mag = vec_mag_shiftadd(xc_re, xc_im);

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

% ---------- 6. Fixed-Point 64-pt SDF FFT Channel Estimator ----------
% Scale 12-bit RX by << 4 (Q15.0) matching ofdm_frame_gate.v {rot_i, 4'b0}
[Y1_i, Y1_q] = fft64_fxp(rx2_i(ltf_start:ltf_start+63) * 16, rx2_q(ltf_start:ltf_start+63) * 16);
[Y2_i, Y2_q] = fft64_fxp(rx2_i(ltf_start+64:ltf_start+127) * 16, rx2_q(ltf_start+64:ltf_start+127) * 16);
Yl_i = floor((Y1_i + Y2_i) / 2);
Yl_q = floor((Y1_q + Y2_q) / 2);

Lseq_real = round(real(Lseq));
used = [p.idx_data, p.idx_pilot];
H_i = zeros(1, 64);
H_q = zeros(1, 64);
H_i(used) = Yl_i(used) .* Lseq_real(used);
H_q(used) = Yl_q(used) .* Lseq_real(used);

% Inverse channel weights: 2^28 / |H|^2 -> equalized unit carrier at ~4096 (Q2.12)
inv_sh = 16;
invH_i = zeros(1, 64);
invH_q = zeros(1, 64);
hmag2 = H_i(used).^2 + H_q(used).^2;
invH_i(used) = round(268435456.0 * H_i(used) ./ max(1.0, hmag2));
invH_q(used) = round(-268435456.0 * H_q(used) ./ max(1.0, hmag2));

% ---------- 7. SIGNAL Symbol ----------
pos = ltf_start + 128;
[symsig, sig_Y_i, sig_Y_q, ~] = extract_symbol_fxp(rx2_i, rx2_q, pos, 16, invH_i, invH_q, inv_sh, p, polarity(1), false, 0);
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
  info.err = 'SIGNAL header check failed';
  psdu = [];
  return;
end

% ---------- 8. DATA Symbols ----------
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;
nsym  = ceil((16 + nbytes*8 + 6) / ndbps);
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
pos = pos + 80;
theta_bam20 = 0;
omega_q26 = 0;
sfo_slips = 0;
pending_slip = 0;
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
  [~, ~, ~, theta_meas_bam20, eq_i_sym, eq_q_sym, phi_bam20] = ...
    extract_symbol_fxp(rx2_i, rx2_q, pos, cp_len, invH_i, invH_q, inv_sh, p, polarity(mod(s,127)+1), false, 0);
  if sfo_track_en
    theta_pred = mod(theta_bam20 + floor((omega_q26 + 32) / 64) + pending_slip * 16384 + 524288, 1048576) - 524288;
    err_bam20 = mod(theta_meas_bam20 - theta_pred + 524288, 1048576) - 524288;
    theta_bam20 = mod(theta_pred + floor((err_bam20 + 2) / 4) + 524288, 1048576) - 524288;
    omega_q26 = min(24576, max(-24576, omega_q26 + 2 * err_bam20));
    dsym = derotate_sfo_fxp(eq_i_sym(p.idx_data), eq_q_sym(p.idx_data), phi_bam20, theta_bam20);
    theta_next = mod(theta_bam20 + floor((omega_q26 + 32) / 64) + 524288, 1048576) - 524288;
    if theta_next > 8192
      pending_slip = -1;
      sfo_slips = sfo_slips - 1;
    elseif theta_next < -8192
      pending_slip = 1;
      sfo_slips = sfo_slips + 1;
    else
      pending_slip = 0;
    end
  else
    dsym = derotate_sfo_fxp(eq_i_sym(p.idx_data), eq_q_sym(p.idx_data), phi_bam20, 0);
  end
  db = demapper80211(dsym, nbpsc);
  all_eq_syms((s-1)*48+1 : s*48) = dsym;
  allbits((s-1)*ncbps+1 : s*ncbps) = db;
  pos = pos + sym_len;
end
info.sfo_omega_q26 = omega_q26;
info.sfo_ppm_est = (double(omega_q26) / 64.0 / (80.0 * 16384.0)) * 1e6;
info.sfo_slips = sfo_slips;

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
info.ok = info.reserved_ok && info.parity_ok && info.tail_ok;

if do_trace
  info.trace = struct( ...
    'rx_i', rx_i, 'rx_q', rx_q, ...
    'dphi_coarse', dphi_coarse, 'dphi_fine', dphi_fine, 'dphi_total', dphi_total, ...
    'rx1_i', rx1_i, 'rx1_q', rx1_q, ...
    'rx2_i', rx2_i, 'rx2_q', rx2_q, ...
    'Y1_i', Y1_i, 'Y1_q', Y1_q, ...
    'Y2_i', Y2_i, 'Y2_q', Y2_q, ...
    'sig_Y_i', sig_Y_i, 'sig_Y_q', sig_Y_q);
end
end

function [dsym, Y_i, Y_q, theta_meas_bam20, eq_i, eq_q, phi_bam20] = extract_symbol_fxp(rx_i, rx_q, pos, cp_len, invH_i, invH_q, inv_sh, p, pol, apply_sfo, theta_bam20)
if pos + cp_len + 63 > numel(rx_i)
  dsym = zeros(1, 48);
  Y_i = zeros(1, 64);
  Y_q = zeros(1, 64);
  theta_meas_bam20 = 0;
  eq_i = zeros(1, 64);
  eq_q = zeros(1, 64);
  phi_bam20 = 0;
  return;
end
[Y_i, Y_q] = fft64_fxp(rx_i(pos+cp_len:pos+cp_len+63) * 16, rx_q(pos+cp_len:pos+cp_len+63) * 16);
used = [p.idx_data, p.idx_pilot];
eq_i = zeros(1, 64);
eq_q = zeros(1, 64);
eq_i(used) = round((Y_i(used) .* invH_i(used) - Y_q(used) .* invH_q(used)) / (2^inv_sh));
eq_q(used) = round((Y_i(used) .* invH_q(used) + Y_q(used) .* invH_i(used)) / (2^inv_sh));

% Common pilot phase error + equal-spacing slope via 14-iter integer CORDIC
pr_i = eq_i(p.idx_pilot);
pr_q = eq_q(p.idx_pilot);
pexp = [1, 1, 1, -1] .* pol;
zp_i = pr_i .* pexp;
zp_q = pr_q .* pexp;
z_re = sum(zp_i);
z_im = sum(zp_q);
[phi_bam20, ~] = cordic_vec_20(z_re, z_im);

s_re = 0;
s_im = 0;
for m = 1:3
  s_re = s_re + zp_i(m+1)*zp_i(m) + zp_q(m+1)*zp_q(m);
  s_im = s_im + zp_q(m+1)*zp_i(m) - zp_i(m+1)*zp_q(m);
end
[s_ang_bam20, ~] = cordic_vec_20(s_re, s_im);
theta_meas_bam20 = floor((s_ang_bam20 * 18725 + 131072) / 262144);

if apply_sfo
  dsym = derotate_sfo_fxp(eq_i(p.idx_data), eq_q(p.idx_data), phi_bam20, theta_bam20);
else
  [der_i, der_q] = cordic_rot_single(eq_i(p.idx_data), eq_q(p.idx_data), -phi_bam20);
  dsym = (der_i + 1i * der_q) / 4096.0;
end
end

function [cos_q15, sin_q15] = cordic_cs_q15(phi_bam20)
%CORDIC_CS_Q15  14-cycle iterative CORDIC producing Q1.15 (cos, sin) matching RTL.
persistent atan_lut K_q17
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
  K_q17 = round(131072 * prod(1 ./ sqrt(1 + 2.^(-2*(0:13)))));  % 79594
end
ang = mod(phi_bam20 + 524288, 1048576) - 524288;
if ang > 262144
  x = 0; y = K_q17; a = ang - 262144;
elseif ang < -262144
  x = 0; y = -K_q17; a = ang + 262144;
else
  x = K_q17; y = 0; a = ang;
end
for k = 0:13
  sh = 2^k;
  if a >= 0
    xn = x - floor(y / sh);
    yn = y + floor(x / sh);
    a = a - atan_lut(k+1);
  else
    xn = x + floor(y / sh);
    yn = y - floor(x / sh);
    a = a + atan_lut(k+1);
  end
  x = xn;
  y = yn;
end
cos_q15 = min(32767, max(-32768, floor((x + 2) / 4)));
sin_q15 = min(32767, max(-32768, floor((y + 2) / 4)));
end

function dsym = derotate_sfo_fxp(eq_data_i, eq_data_q, phi_bam20, theta_bam20)
%DEROTATE_SFO_FXP  Incremental Q1.15 phasor rotation across 48 data bins.
if theta_bam20 == 0
  [der_i, der_q] = cordic_rot_single(eq_data_i, eq_data_q, -phi_bam20);
  dsym = (der_i + 1i * der_q) / 4096.0;
  return;
end
[c_cur, s_cur] = cordic_cs_q15(-phi_bam20 + 26 * theta_bam20);
[c1, s1] = cordic_cs_q15(-theta_bam20);
[c2, s2] = cordic_cs_q15(-2 * theta_bam20);
der_i = zeros(1, 48);
der_q = zeros(1, 48);
for idx = 1:48
  c14 = floor((c_cur + 1) / 2);
  s14 = floor((s_cur + 1) / 2);
  der_i(idx) = floor((eq_data_i(idx) * c14 - eq_data_q(idx) * s14 + 8192) / 16384);
  der_q(idx) = floor((eq_data_i(idx) * s14 + eq_data_q(idx) * c14 + 8192) / 16384);
  if idx == 5 || idx == 18 || idx == 24 || idx == 30 || idx == 43
    cn = floor((c_cur * c2 - s_cur * s2 + 16384) / 32768);
    sn = floor((c_cur * s2 + s_cur * c2 + 16384) / 32768);
  else
    cn = floor((c_cur * c1 - s_cur * s1 + 16384) / 32768);
    sn = floor((c_cur * s1 + s_cur * c1 + 16384) / 32768);
  end
  c_cur = min(32767, max(-32768, cn));
  s_cur = min(32767, max(-32768, sn));
end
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
%CORDIC_VEC_20  14-stage integer CORDIC vectoring matching ofdm_cordic20.v.
% 2^20 = 1048576 represents 2*pi; [-524288 .. +524287] = [-pi .. +pi).
% Uses arithmetic right-shift >>> (floor/2^k) and <<4 input scaling.
persistent atan_lut
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
end
x = round(double(xin));
y = round(double(yin));
if x == 0 && y == 0
  ang_bam20 = 0;
  mag_scaled = 0;
  return;
end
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
x = x * 16;
y = y * 16;
for k = 0:13
  sh = 2^k;
  if y < 0
    xn = x - floor(y / sh);
    yn = y + floor(x / sh);
    ang = ang - atan_lut(k+1);
  else
    xn = x + floor(y / sh);
    yn = y - floor(x / sh);
    ang = ang + atan_lut(k+1);
  end
  x = xn;
  y = yn;
end
ang_bam20 = ang;
mag_scaled = x / 16;
end

function [yi, yq] = cordic_rot_single(xi, xq, phi_bam20)
%CORDIC_ROT_SINGLE Rotate Q2.12 vector array (xi, xq) by BAM20 angle.
% Uses <<6 pre-scale, >>> truncation (floor/2^k), and +2^19 >>20 rounding.
persistent atan_lut K_q14
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
  K_q14 = round(16384 * prod(1 ./ sqrt(1 + 2.^(-2*(0:13)))));
end
ang = mod(phi_bam20 + 524288, 1048576) - 524288;
x = round(double(xi)) * 64;
y = round(double(xq)) * 64;
if ang > 262144
  xt = -y; yt = x; ang = ang - 262144; x = xt; y = yt;
elseif ang < -262144
  xt = y; yt = -x; ang = ang + 262144; x = xt; y = yt;
end
for k = 0:13
  sh = 2^k;
  if ang >= 0
    xn = x - floor(y / sh);
    yn = y + floor(x / sh);
    ang = ang - atan_lut(k+1);
  else
    xn = x + floor(y / sh);
    yn = y - floor(x / sh);
    ang = ang + atan_lut(k+1);
  end
  x = xn;
  y = yn;
end
yi = floor((x * K_q14 + 524288) / 1048576);
yq = floor((y * K_q14 + 524288) / 1048576);
end

function [yi, yq] = cordic_nco_rotate(xi, xq, dphi_bam20)
%CORDIC_NCO_ROTATE Sample-by-sample integer CORDIC NCO matching ofdm_cordic20.v.
% Uses <<6 pre-scale, >>> truncation (floor/2^k), K_q14 + 2^19 >>20 rounding,
% and 12-bit signed saturation [-2048..2047].
persistent atan_lut K_q14
if isempty(atan_lut)
  atan_lut = round(atan(2.^(-(0:13))) / (2*pi) * 1048576);
  K_q14 = round(16384 * prod(1 ./ sqrt(1 + 2.^(-2*(0:13)))));
end
n = numel(xi);
phases = mod((0:n-1) * dphi_bam20 + 524288, 1048576) - 524288;
x = round(double(xi)) * 64;
y = round(double(xq)) * 64;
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
  sh = 2^k;
  pos_m = (phases >= 0);
  sgn = ones(1, n);
  sgn(~pos_m) = -1;
  xn = x - sgn .* floor(y / sh);
  yn = y + sgn .* floor(x / sh);
  phases = phases - sgn * atan_lut(k+1);
  x = xn;
  y = yn;
end
yi = min(2047, max(-2048, floor((x * K_q14 + 524288) / 1048576)));
yq = min(2047, max(-2048, floor((y * K_q14 + 524288) / 1048576)));
end

function [Oi, Oq] = fft64_fxp(xr, xi)
%FFT64_FXP  Bit-exact 16-bit 64-pt Radix-2^2 SDF FFT matching ofdm_fft_sdf.v.
% Pre-scales 16-bit inputs <<2, performs +1>>1 butterfly rounding, -j swap on
% BF2I, Q1.14 quarter-wave twiddles (+8192>>14), bit-reversal, and final
% +2>>2 rounding with signed 16-bit saturation [-32768..32767].
persistent cos_q14_tab bitrev_idx
if isempty(cos_q14_tab)
  cos_q14_tab = round(16384 * cos(2*pi*(0:64) / 256));
  bitrev_idx = zeros(1, 64);
  for n = 0:63
    b = 0; v = n;
    for k = 1:6
      b = b * 2 + mod(v, 2);
      v = floor(v / 2);
    end
    bitrev_idx(n+1) = b + 1;
  end
end

in_i = min(32767, max(-32768, round(double(xr(:).'))));
in_q = min(32767, max(-32768, round(double(xi(:).'))));
Xi = in_i * 4;
Xq = in_q * 4;

for stage = 0:2
  S1 = 5 - 2*stage; D1 = 2^S1;
  S0 = S1 - 1;      D2 = 2^S0;
  tw_shift = 2*stage;

  % BF2I stage
  Yi = zeros(1, 64);
  Yq = zeros(1, 64);
  for blk = 0 : 2*D1 : 63
    for m = 0 : D1-1
      ui = Xi(blk + m + 1);      uq = Xq(blk + m + 1);
      vi = Xi(blk + D1 + m + 1); vq = Xq(blk + D1 + m + 1);
      Yi(blk + m + 1) = floor((ui + vi + 1) / 2);
      Yq(blk + m + 1) = floor((uq + vq + 1) / 2);
      di = floor((ui - vi + 1) / 2);
      dq = floor((uq - vq + 1) / 2);
      if m >= D2
        Yi(blk + D1 + m + 1) = dq;
        Yq(blk + D1 + m + 1) = -di;
      else
        Yi(blk + D1 + m + 1) = di;
        Yq(blk + D1 + m + 1) = dq;
      end
    end
  end

  % BF2II stage
  Zi = zeros(1, 64);
  Zq = zeros(1, 64);
  for blk = 0 : 2*D2 : 63
    for m = 0 : D2-1
      ui = Yi(blk + m + 1);      uq = Yq(blk + m + 1);
      vi = Yi(blk + D2 + m + 1); vq = Yq(blk + D2 + m + 1);
      Zi(blk + m + 1)      = floor((ui + vi + 1) / 2);
      Zq(blk + m + 1)      = floor((uq + vq + 1) / 2);
      Zi(blk + D2 + m + 1) = floor((ui - vi + 1) / 2);
      Zq(blk + D2 + m + 1) = floor((uq - vq + 1) / 2);
    end
  end

  % Quarter-wave Q1.14 twiddle multiplier (stages with S0 > 0)
  if S0 > 0
    for idx = 0:63
      q = floor(mod(idx, 2*D1) / D2);
      r = mod(idx, D2);
      if q == 0
        rs = 0;
      elseif q == 1
        rs = 2*r;
      elseif q == 2
        rs = r;
      else
        rs = 3*r;
      end
      idx256 = mod(rs * (2^tw_shift) * 4, 256);
      quad = floor(idx256 / 64);
      pos_tw = mod(idx256, 64);
      cp = cos_q14_tab(pos_tw + 1);
      cc = cos_q14_tab(64 - pos_tw + 1);
      switch quad
        case 0, wr =  cp; wi = -cc;
        case 1, wr = -cc; wi = -cp;
        case 2, wr = -cp; wi =  cc;
        otherwise, wr = cc; wi = cp;
      end
      re = Zi(idx+1)*wr - Zq(idx+1)*wi;
      im = Zi(idx+1)*wi + Zq(idx+1)*wr;
      Xi(idx+1) = floor((re + 8192) / 16384);
      Xq(idx+1) = floor((im + 8192) / 16384);
    end
  else
    Xi = Zi;
    Xq = Zq;
  end
end

% Bit-reversal reorder + final +2>>2 rounding + 16-bit saturation
Oi = zeros(1, 64);
Oq = zeros(1, 64);
Oi(bitrev_idx) = min(32767, max(-32768, floor((Xi + 2) / 4)));
Oq(bitrev_idx) = min(32767, max(-32768, floor((Xq + 2) / 4)));
end
