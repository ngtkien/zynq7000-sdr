%TEST_OFDM_TX  Self-validation of the 802.11a/g TX model.
% Run: flatpak run org.octave.Octave --no-gui --quiet test_ofdm_tx.m
clear; clc;
addpath('.');
results_dir = '../../results';

% ---------- gate 1: preamble cross-validation vs openofdm reference ----------
[stf, ltf] = preamble80211();
d = csvread([results_dir '/ref_stf16_openofdm.csv']);
ref16 = d(:,1).' + 1i*d(:,2).';
mine16 = stf(1:16);
a = mine16 / norm(mine16); b = ref16 / norm(ref16);
xc = abs(sum(a .* conj(b))) / sqrt(sum(abs(a).^2)*sum(abs(b).^2));
stf_max_diff = max(abs(mine16 - ref16));
stf_amp_ratio = norm(mine16) / norm(ref16);
printf('  STF vs openofdm ref: corr=%.4f amp_ratio=%.4f max_abs_diff=%.4f\n', ...
       xc, stf_amp_ratio, stf_max_diff);
g1a = (xc > 0.98) && (stf_max_diff < 0.002) && (abs(stf_amp_ratio - 1.0) < 0.01);

d2 = csvread([results_dir '/ref_ltf_openofdm.csv']);
refltf = d2(:,1).' + 1i*d2(:,2).';
al = ltf / norm(ltf); bl = refltf / norm(refltf);
xcl = abs(sum(al .* conj(bl))) / sqrt(sum(abs(al).^2)*sum(abs(bl).^2));
ltf_amp_ratio = norm(ltf) / norm(refltf);
% Sample 1 of openofdm LONG_PREAMBLE is 0.5x raised-cosine windowed; samples 2..160 match unwindowed
ltf_body_diff = max(abs(ltf(2:160) - refltf(2:160)));
stf_ltf_pwr_ratio = mean(abs(stf).^2) / mean(abs(ltf(33:160)).^2);
printf('  LTF vs openofdm ref: corr=%.4f amp_ratio=%.4f body_diff=%.4f stf/ltf_pwr=%.6f\n', ...
       xcl, ltf_amp_ratio, ltf_body_diff, stf_ltf_pwr_ratio);
g1b = (xcl > 0.98) && (ltf_body_diff < 0.002) && (abs(ltf_amp_ratio - 1.0) < 0.01) && ...
      (abs(stf_ltf_pwr_ratio - 1.0) < 1e-9);
g1 = g1a && g1b;
printf('%s  G1 preamble matches openofdm amplitude & STF/LTF power ratio\n', tern(g1));

% ---------- gate 2: STF periodicity ----------
x = stf(1:64);
r16 = abs(sum(x(1:32) .* conj(x(17:48)))) / sum(abs(x(1:32)).^2);
printf('  STF autocorr at lag 16: %.4f\n', r16);
g2 = r16 > 0.9;
printf('%s  G2 STF periodicity r16>0.9\n', tern(g2));

% ---------- gate 3: subcarrier occupancy ----------
msg = uint8('hello openwifi');
[w, info] = ofdm_tx(msg, 6);
datsym = w(401+16 : 401+79);
F = fft(datsym, 64);
p = params_80211a();
used = sort([p.idx_data, p.idx_pilot]);
occ = sum(abs(F(used)) > 1e-6);
guard_idx = setdiff(1:64, used);
leak = max(abs(F(guard_idx)));
printf('  occupied bins: %d/52, max guard leakage: %.2e\n', occ, leak);
g3 = (occ == 52) && (leak < 1e-9);
printf('%s  G3 exactly 52 occupied subcarriers, zero guard leakage\n', tern(g3));

% ---------- gate 4: waveform length ----------
expect = 320 + 80*(1 + info.ndata_sym);
printf('  waveform length %d, expected %d (ndata_sym=%d)\n', numel(w), expect, info.ndata_sym);
g4 = numel(w) == expect;
printf('%s  G4 correct waveform length\n', tern(g4));

% ---------- gate 5: scrambler involution (explicit & random default seed) ----------
rng(20261205);
b = randi([0 1], 1, 200);
seed_fix = [1 0 1 1 0 1 0];
[s_rand, ~, seed_used] = scrambler80211(b);
g5 = isequal(scrambler80211(scrambler80211(b, seed_fix), seed_fix), b) && ...
     isequal(scrambler80211(s_rand, seed_used), b) && any(seed_used);
printf('%s  G5 scrambler involution\n', tern(g5));

% ---------- gate 6: interleaver reversibility ----------
g6 = true;
for nbpsc = [1 2 4 6]
  ncbps = 48*nbpsc;
  bb = randi([0 1], 1, ncbps*3);
  rr = deinterleave80211(interleave80211(bb, ncbps, nbpsc), ncbps, nbpsc);
  if ~isequal(rr, bb), g6 = false; end
end
printf('%s  G6 interleaver reversibility (bpsc 1/2/4/6)\n', tern(g6));

% ---------- gate 7: conv encoder expansion ratios ----------
inp = randi([0 1], 1, 96);
l12 = numel(convenc80211(inp, 1/2));
l23 = numel(convenc80211(inp, 2/3));
l34 = numel(convenc80211(inp, 3/4));
printf('  convenc out lengths for 96 in: r1/2=%d r2/3=%d r3/4=%d (expect 192/144/128)\n', l12, l23, l34);
g7 = (l12 == 192) && (l23 == 144) && (l34 == 128);
printf('%s  G7 conv encoder expansion ratios\n', tern(g7));

% ---------- gate 8: full integration all rates ----------
g8 = true;
for m = [6 9 12 18 24 36 48 54]
  try
    [wm, ii] = ofdm_tx(msg, m);
    if any(isnan(wm)) || any(isinf(wm)), g8 = false; printf('  rate %d: NaN/Inf!\n', m); end
  catch err
    g8 = false; printf('  rate %d error: %s\n', m, err.message);
  end
end
printf('%s  G8 all 8 rates produce finite waveforms\n', tern(g8));

all_ok = g1 && g2 && g3 && g4 && g5 && g6 && g7 && g8;
printf('\n==== summary: ');
if all_ok
  printf('ALL GATES PASS\n');
else
  printf('FAILURES PRESENT\n');
  error('test_ofdm_tx failed');
end
