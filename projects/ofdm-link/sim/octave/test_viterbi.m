clear; clc; addpath('.');
rng(20261205);
ok = true;
for crate = [1/2, 2/3, 3/4]
  for trial = 1:3
    bits = randi([0 1], 1, 120);
    bits(end-5:end) = 0;   % zero tail so final state = 0
    coded = convenc80211(bits, crate);
    dec = viterbi80211(coded, crate);
    n = min(numel(dec), numel(bits));
    ndiff = sum(dec(1:n) ~= bits(1:n));
    if ndiff ~= 0
      ok = false;
      printf('rate %.2f trial %d: %d bit errors\n', crate, trial, ndiff);
    end
  end
  printf('rate %.2f: exact-decode test done\n', crate);
end
% noise tolerance probe: flip 3% of bits at rate 1/2
bits = randi([0 1], 1, 200); bits(end-5:end) = 0;
coded = convenc80211(bits, 1/2);
noisy = coded; flips = randperm(numel(coded), round(0.03*numel(coded)));
noisy(flips) = 1 - noisy(flips);
dec = viterbi80211(noisy, 1/2);
nerr = sum(dec(1:numel(bits)) ~= bits);
printf('with 3%% channel bit flips: decoded bit errors = %d (expect <= 2)\n', nerr);
if nerr > 2
  ok = false;
end
if ok
  printf('VITERBI KAT PASS\n');
else
  printf('VITERBI KAT FAIL\n');
  error('test_viterbi failed');
end
