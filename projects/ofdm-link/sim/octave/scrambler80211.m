function [out, state] = scrambler80211(in, seed)
%SCRAMBLER80211  802.11 data scrambler/descrambler, x^7 + x^4 + 1.
% Self-synchronizing — same function scrambles and descrambles.
% in: row vector of bits (0/1). seed: 7-bit init state (nonzero), default all-ones.
if nargin < 2, seed = ones(1,7); end
state = seed(:).';
out = zeros(size(in));
for n = 1:numel(in)
  feedback = xor(state(4), state(7));   % x^4 + x^7 taps (1-based)
  out(n) = xor(in(n), feedback);
  state = [feedback, state(1:6)];
end
end
