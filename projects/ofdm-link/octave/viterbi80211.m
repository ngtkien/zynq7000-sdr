function out = viterbi80211(coded, crate)
%VITERBI80211  hard-decision Viterbi decoder for the 802.11 K=7, rate-1/2
% mother code (g0=133o, g1=171o) with depuncturing for rates 2/3 and 3/4.
% coded: row vector of received bits (0/1) in stream order A1 B1 A2 B2...
% crate: 1/2, 2/3 or 3/4.  out: decoded bit row vector.
% No toolbox required. Vectorized across the 64 trellis states per step.

g0 = [1 0 1 1 0 1 1]; g1 = [1 1 1 1 0 0 1];  % tap direction validated against openofdm golden captures (M-C1b)

% ---- depuncture: rebuild the pair stream with erasure flags ----
if crate == 1/2
  stream = coded; valid = ones(size(coded));
elseif crate == 2/3
  pat = [1 1 1 0];            % transmit positions; hole at 4th of each group
  [stream, valid] = depunc(coded, pat);
elseif crate == 3/4
  pat = [1 1 1 0 0 1];        % holes at positions 4,5 of each 6-group
  [stream, valid] = depunc(coded, pat);
else
  error('unsupported rate');
end

% pairs: bit-time t uses stream positions (2t-1, 2t)
npairs = floor(numel(stream)/2);
stream = stream(1:2*npairs); valid = valid(1:2*npairs);
A = stream(1:2:end); B = stream(2:2:end);
vA = valid(1:2:end);  vB = valid(2:2:end);

% ---- trellis tables ----
% state = 6-bit memory contents (newest bit first in shift reg).
% for input bit u: newstate = [u, state(1:5)]; outputs depend on [u,state]
nstates = 64;
% for each state (0..63, binary b5..b0 where bit1=newest) compute transitions
% use integer state index s in 0..63, bits = bitget positions 1..6 (bit1=MSB of sr)
outA = zeros(nstates,2); outB = zeros(nstates,2); ns_table = zeros(nstates,2);
for s = 0:nstates-1
  bits = bitget(s, 6:-1:1);        % bits(1)=MSB — treat as newest-first hmm: use consistent conv
  % shift register content newest-first: sr(1)=newest. encode state int with sr(1) in bit6(msb)
  sr = bitget(s, 6:-1:1);
  for u = 0:1
    full = [u, sr];                % 7 taps: input + 6 memory
    a = mod(sum(full .* g0), 2);
    b = mod(sum(full .* g1), 2);
    newbits = full(1:6);
    ns = sum(newbits .* (2.^(5:-1:0)));
    outA(s+1, u+1) = a; outB(s+1, u+1) = b; ns_table(s+1, u+1) = ns;
  end
end

% ---- run trellis forward, hard-decision hamming metrics ----
metric = inf(1, nstates); metric(1) = 0;   % encoder starts in state 0
% decision storage: for each time, each state: chosen input bit + prev state
dec_u  = zeros(npairs, nstates);
dec_ps = zeros(npairs, nstates);
for t = 1:npairs
  ra = A(t); rb = B(t); va = vA(t); vb = vB(t);
  candmetric = inf(2, nstates);   % candidate metrics for u=0/1 rows hmm — organize: rows u
  candstate = zeros(2, nstates);
  for uu = 1:2
    for s = 1:nstates
      if isinf(metric(s)), continue; end
      ns = ns_table(s, uu) + 1;
      d = 0;
      if va, d = d + (outA(s,uu) ~= ra); end
      if vb, d = d + (outB(s,uu) ~= rb); end
      m = metric(s) + d;
      if m < candmetric(uu, ns)
        candmetric(uu, ns) = m;
        candstate(uu, ns) = s;
      end
    end
  end
  newmetric = inf(1, nstates);
  for ns = 1:nstates
    if candmetric(1,ns) <= candmetric(2,ns)
      newmetric(ns) = candmetric(1,ns);
      dec_u(t,ns) = 0; dec_ps(t,ns) = candstate(1,ns);
    else
      newmetric(ns) = candmetric(2,ns);
      dec_u(t,ns) = 1; dec_ps(t,ns) = candstate(2,ns);
    end
  end
  metric = newmetric;
  % normalize to avoid inf growth
  mn = min(metric); metric = metric - mn;
end

% ---- traceback: encoder ends in state 0 thanks to tail bits ----
st = 1;   % state 0
if isinf(metric(1)), [~, st] = min(metric); end  % fallback
out = zeros(1, npairs);
for t = npairs:-1:1
  out(t) = dec_u(t, st);
  st = dec_ps(t, st);
end
end

function [stream, valid] = depunc(coded, pat)
%DEPUNC reinsert holes into punctured stream. pat: 1=transmitted 0=hole.
lp = numel(pat);
nholes_per = sum(pat == 0);
ngroups = ceil(numel(coded) / sum(pat == 1));
full_len = ngroups * lp;
stream = zeros(1, full_len); valid = zeros(1, full_len);
ci = 1;
for gpos = 1:full_len
  if pat(mod(gpos-1, lp) + 1) == 1
    if ci <= numel(coded)
      stream(gpos) = coded(ci); valid(gpos) = 1; ci = ci + 1;
    end
  end
end
end
