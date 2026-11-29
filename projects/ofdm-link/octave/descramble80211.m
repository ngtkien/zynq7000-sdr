function out = descramble80211(bits)
%DESCRAMBLE80211 standard-compliant self-synchronizing descrambler.
% Recovers the 7-bit LFSR state from the first 7 received bits (the SERVICE
% field's leading zeros make received bits == keystream there), so it works
% with ANY transmitter seed — required for real-world captures where the seed
% is pseudorandom. Reference: openofdm scripts/decode.py descramble().
bits = bits(:).';   % row
X = zeros(1,7);
X(1) = xor(bits(3), bits(7));
X(2) = xor(bits(2), bits(6));
X(3) = xor(bits(1), bits(5));
X(4) = xor(X(1), bits(4));
X(5) = xor(X(2), bits(3));
X(6) = xor(X(3), bits(2));
X(7) = xor(X(4), bits(1));
out = zeros(size(bits));
for i = 1:numel(bits)
  feedback = xor(X(7), X(4));
  out(i) = xor(feedback, bits(i));
  X = [feedback, X(1:6)];
end
end
