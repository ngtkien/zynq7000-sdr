function out = interleave80211(in, ncbps, nbpsc)
%INTERLEAVE80211  802.11a/g block interleaver (first+second permutation).
% in: bit row vector, length must be a multiple of ncbps.
% ncbps: coded bits per OFDM symbol (48/96/192/288). nbpsc: bits per subcarrier.
% MATLAB/Octave 1-based: permutation derived in 0-based then shifted.
if mod(numel(in), ncbps) ~= 0, error('input length must be multiple of ncbps'); end
s = max(nbpsc/2, 1);
out = zeros(size(in));
nblk = numel(in)/ncbps;
for b = 1:nblk
  blk = in((b-1)*ncbps+1 : b*ncbps);
  ob = zeros(size(blk));
  for k0 = 0:ncbps-1
    % first permutation (0-based)
    i0 = (ncbps/16) * mod(k0,16) + floor(k0/16);
    % second permutation (0-based)
    j0 = s*floor(i0/s) + mod(i0 + ncbps - floor(16*i0/ncbps), s);
    ob(j0+1) = blk(k0+1);
  end
  out((b-1)*ncbps+1 : b*ncbps) = ob;
end
end
