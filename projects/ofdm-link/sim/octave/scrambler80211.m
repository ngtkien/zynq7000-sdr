function [out, state, seed_used] = scrambler80211(in, seed)
%SCRAMBLER80211  802.11 data scrambler/descrambler, x^7 + x^4 + 1.
% Self-synchronizing — same function scrambles and descrambles.
% in: row vector of bits (0/1).
% seed: optional 7-bit non-zero init state vector or scalar integer in 1..127.
%       Defaults to a random non-zero 7-bit seed when omitted or empty.
if nargin < 2 || isempty(seed)
  seed_int = randi([1, 127]);
  state = mod(floor(seed_int ./ (2.^(0:6))), 2);
elseif isscalar(seed)
  seed_int = round(double(seed));
  if seed_int < 1 || seed_int > 127
    error('scrambler80211 scalar seed must be in 1..127');
  end
  state = mod(floor(seed_int ./ (2.^(0:6))), 2);
else
  state = double(seed(:).');
  if numel(state) ~= 7 || any(state ~= 0 & state ~= 1) || ~any(state)
    error('scrambler80211 vector seed must be 7 bits and non-zero');
  end
end
seed_used = state;
out = zeros(size(in));
for n = 1:numel(in)
  feedback = xor(state(4), state(7));   % x^4 + x^7 taps (1-based)
  out(n) = xor(in(n), feedback);
  state = [feedback, state(1:6)];
end
end
