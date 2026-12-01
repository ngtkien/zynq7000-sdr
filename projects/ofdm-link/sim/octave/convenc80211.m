function out = convenc80211(in, crate)
%CONVENC80211  802.11 convolutional encoder, constraint length 7, g0=133o g1=171o.
% in: bit row vector. crate: 1/2, 2/3 or 3/4.
% Output stream order: A1 B1 A2 B2 ... (g0 output first), punctured per 802.11.
% NOTE: these vectors ARE octal 133o/171o written newest-bit-first for the
% shift register sr = [in(k), mem] (input bit at index 1). Do not reverse
% them — tap direction validated against openofdm golden captures (M-C1b).
g0 = [1 0 1 1 0 1 1]; g1 = [1 1 1 1 0 0 1];
mem = zeros(1,6);
n = numel(in);
A = zeros(1,n); B = zeros(1,n);
for k = 1:n
  sr = [in(k), mem];         % shift register, newest first
  mem = sr(1:6);
  A(k) = mod(sum(sr .* g0), 2);
  B(k) = mod(sum(sr .* g1), 2);
end
stream = reshape([A; B], 1, []);   % interleave A1 B1 A2 B2...
if abs(crate - 1/2) < 1e-9
  out = stream;
elseif abs(crate - 2/3) < 1e-9
  pat = [1 1 1 0];
  keep = repmat(pat, 1, ceil(numel(stream)/4));
  out = stream(logical(keep(1:numel(stream))));
elseif abs(crate - 3/4) < 1e-9
  pat = [1 1 1 0 0 1];
  keep = repmat(pat, 1, ceil(numel(stream)/6));
  out = stream(logical(keep(1:numel(stream))));
else
  error('unsupported code rate');
end
end
