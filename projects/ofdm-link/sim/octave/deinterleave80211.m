function out = deinterleave80211(in, ncbps, nbpsc)
%DEINTERLEAVE80211  inverse of interleave80211 (for reversibility tests and RX).
if mod(numel(in), ncbps) ~= 0, error('input length must be multiple of ncbps'); end
s = max(nbpsc/2, 1);
out = zeros(size(in));
nblk = numel(in)/ncbps;
for b = 1:nblk
  blk = in((b-1)*ncbps+1 : b*ncbps);
  ob = zeros(size(blk));
  for k0 = 0:ncbps-1
    i0 = (ncbps/16) * mod(k0,16) + floor(k0/16);
    j0 = s*floor(i0/s) + mod(i0 + ncbps - floor(16*i0/ncbps), s);
    ob(k0+1) = blk(j0+1);   % inverse mapping
  end
  out((b-1)*ncbps+1 : b*ncbps) = ob;
end
end
