function [psdu, info] = ofdm_rx_scaled(rx, fs)
%OFDM_RX  IEEE 802.11a/g OFDM receiver — companion to ofdm_tx.
% rx: complex baseband at 20 MSPS, may contain noise, CFO, integer offset.
% Returns decoded PSDU bytes (row vector) and info struct.
% Stages: Schmidl-Cox detect → coarse CFO → LTF fine sync → fine CFO →
% channel estimate → per-symbol equalize + pilot derotation → hard demap →
% deinterleave → depuncturing Viterbi → descramble → parse.

p = params_80211a();
polarity = pilot_polarity127();
ndbps_tab = [24,36,48,72,96,144,192,216];
% fs is supplied by the caller for time-scaled RF captures.
info = struct('ok', false);

rx = rx(:).';   % row

% ---------- 1. Schmidl-Cox packet detection ----------
N = numel(rx);
L = 16;
c = zeros(1, N-2*L);
e = zeros(1, N-2*L);
for n = 1:N-2*L
  seg = rx(n:n+2*L-1);
  c(n) = sum(seg(1:L) .* conj(seg(L+1:2*L)));
  e(n) = sum(abs(seg(L+1:2*L)).^2);
end
m = abs(c) ./ (e + 1e-12);
th = 0.75;
above_idx = find(m > th);
if isempty(above_idx)
  info.err = 'no packet detected'; psdu = []; return;
end
% In continuous repeated captures, receiver/AGC transients can cross the
% threshold for a few samples before the real packet.  Choose the longest
% contiguous plateau instead of the first crossing.
breaks = [0, find(diff(above_idx) > 1), numel(above_idx)];
bestlen = -1; detstart = above_idx(1); detend = above_idx(end);
for r = 1:numel(breaks)-1
  ii = breaks(r)+1:breaks(r+1);
  runlen = numel(ii);
  if runlen > bestlen
    bestlen = runlen;
    detstart = above_idx(ii(1));
    detend = above_idx(ii(end));
  end
end
info.sc_metric_max = max(m);
info.sc_plateau_len = bestlen;

% ---------- 2. coarse CFO from STF autocorrelation angle ----------
% use a window inside the plateau
mid = round((detstart + detend)/2);
csum = sum(rx(mid:mid+L-1) .* conj(rx(mid+L:mid+2*L-1)));
cfo_coarse = angle(csum) / (2*pi*L) * fs;   % Hz
info.cfo_coarse_hz = cfo_coarse;
t = (0:N-1) / fs;
rx1 = rx .* exp(-1i*2*pi*cfo_coarse*t);

% ---------- 3. fine sync: cross-correlate with LTF time reference ----------
[~, ltfref] = preamble80211();
ltfT1 = ltfref(33:96);          % first 64-sample training symbol (after GI2)
% search in window around expected LTF position (STF end region)
est0 = 1;
est1 = min(N-128, detend + 400);   % wide window: LTS-pair rejects false locks
xc = zeros(1, est1-est0+1);
for n = est0:est1
  seg = rx1(n:n+63);
  xc(n-est0+1) = abs(sum(ltfT1 .* conj(seg))) / (norm(seg)*norm(ltfT1) + 1e-12);
end
% LTS-pair detection: the two LTF replicas produce twin xcorr peaks exactly
% 64 samples apart — far more robust than single-peak in continuous-signal
% captures (validated against openofdm conducted captures, M-C1c)
ltf_start = -1;
bestpair = 0;
npk = numel(xc);
for a = 1:npk-64
  if xc(a) > 0.5 && xc(a+64) > 0.5
    score = xc(a) + xc(a+64);
    if score > bestpair
      bestpair = score;
      ltf_start = est0 + a - 1;
    end
  end
end
if ltf_start < 0
  % fallback: single strongest peak
  [~, imx] = max(xc);
  ltf_start = est0 + imx - 1;
end
info.ltf_start = ltf_start;

% ---------- 4. fine CFO from the two LTF halves ----------
T1 = rx1(ltf_start : ltf_start+63);
T2 = rx1(ltf_start+64 : ltf_start+127);
phi = angle(sum(T2 .* conj(T1)));
cfo_fine = phi / (2*pi*64) * fs;
info.cfo_fine_hz = cfo_fine;
cfo_total = cfo_coarse + cfo_fine;
rx2 = rx .* exp(-1i*2*pi*cfo_total*t);
info.cfo_total_hz = cfo_total;

% re-extract LTF with corrected cfo
T1 = rx2(ltf_start : ltf_start+63);
T2 = rx2(ltf_start+64 : ltf_start+127);

% ---------- 5. channel estimation ----------
Y1 = fft(T1, 64); Y2 = fft(T2, 64);
Yl = (Y1 + Y2) / 2;
% reference frequency sequence
L = zeros(1,64);
Lneg = [1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1];
Lpos = [1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1];
for j = 1:26
  L(mod(j-27,64)+1) = Lneg(j);
  L(mod(j,64)+1)    = Lpos(j);
end
H = zeros(1,64);
used = [p.idx_data, p.idx_pilot];
H(used) = Yl(used) ./ L(used);
info.snr_proxy_db = NaN;

% ---------- 6. SIGNAL symbol ----------
% SIGNAL starts right after LTF (ltf_start + 128); each symbol: 16 CP + 64
pos = ltf_start + 128;
[dbits, rate_mb, nbytes, pos, symidx] = deal(0, 0, 0, pos, 0);
symsig = extract_symbol(rx2, pos, H, p, polarity(1));
sbits = demapper80211(symsig, 1);
sdeint = deinterleave80211(sbits, 48, 1);
sigdec = viterbi80211(sdeint, 1/2);
sig24 = sigdec(1:24);
% parse: RATE(4) reserved(1) LENGTH(12) parity(1) tail(6)
sigbits = sig24(1:4);
ratesig = sprintf('%d%d%d%d', sigbits);
ratemap = containers.Map({'1101','1111','0101','0111','1001','1011','0001','0011'}, ...
                         {6,9,12,18,24,36,48,54});
if ~isKey(ratemap, ratesig)
  info.err = ['SIGNAL rate bits invalid: ' ratesig]; psdu = []; return;
end
mbps = ratemap(ratesig);
nbytes = 0;
for b = 1:12, nbytes = nbytes + sig24(5+b) * 2^(b-1); end
info.mbps = mbps; info.nbytes = nbytes;
parity_ok = mod(sum(sig24(1:18)),2) == 0;
info.parity_ok = parity_ok;

% ---------- 7. DATA symbols ----------
ri = find([p.rates.mbps] == mbps, 1);
nbpsc = p.rates(ri).nbpsc; crate = p.rates(ri).crate;
ncbps = 48*nbpsc; ndbps = ndbps_tab(ri);
nsym = ceil((16 + nbytes*8 + 6) / ndbps);
allbits = [];
pos = pos + 80;   % move past SIGNAL
for s = 1:nsym
  dsym = extract_symbol(rx2, pos, H, p, polarity(mod(s,127)+1));
  db = demapper80211(dsym, nbpsc);
  allbits = [allbits, db];
  pos = pos + 80;
end
di = deinterleave80211(allbits, ncbps, nbpsc);
dec = viterbi80211(di, crate);
ndec = (16 + nbytes*8 + 6) + mod(-(16+nbytes*8+6), ndbps);
dec = dec(1:ndec);

% ---------- 8. descramble + parse ----------
descr = descramble80211(dec);   % standard self-sync: works with any TX seed
psdubits = descr(17 : 16 + nbytes*8);
psdu = zeros(1, nbytes);
for k = 1:nbytes
  v = 0;
  for b = 1:8
    v = v + psdubits((k-1)*8+b) * 2^(b-1);
  end
  psdu(k) = v;
end
info.ok = true;
end

function dsym = extract_symbol(rx, pos, H, p, pol)
%EXTRACT_SYMBOL strip CP, FFT, equalize, pilot-derotate, return 48 data subcarriers
if pos+79 > numel(rx)
  dsym = zeros(1,48); return;
end
seg = rx(pos+16 : pos+79);   % strip CP
Y = fft(seg, 64);
% equalize
Eq = Y;
used = [p.idx_data, p.idx_pilot];
Eq(used) = Y(used) ./ H(used);
% pilot-based common phase correction
prx = Eq(p.idx_pilot);
pexp = [1,1,1,-1] .* pol;
z = sum(prx .* conj(pexp));
phi = angle(z);
Eq = Eq * exp(-1i*phi);
dsym = Eq(p.idx_data);
end
