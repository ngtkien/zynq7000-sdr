function out = viterbi80211(coded, crate, terminated)
%VITERBI80211  Hard-decision Viterbi decoder for the 802.11 K=7, rate-1/2
% mother code (g0=133o, g1=171o) with depuncturing for rates 2/3 and 3/4.
% coded: row vector of received bits (0/1) in stream order A1 B1 A2 B2...
% crate: 1/2, 2/3 or 3/4.
% terminated: true (default, trace back from state 0 — correct for SIGNAL)
%             or false (appends 6 erasure pairs and traces back from min
%             path-metric state — required for DATA with scrambled pad bits).
% out: decoded bit row vector. No toolboxes required; MATLAB-compatible.

if nargin < 3
  terminated = true;
end

g0 = [1 0 1 1 0 1 1];
g1 = [1 1 1 1 0 0 1];  % tap direction validated against openofdm golden captures (M-C1b)

% ---- depuncture: rebuild the pair stream with erasure flags ----
if abs(crate - 1/2) < 1e-9
  stream = coded;
  valid = ones(size(coded));
elseif abs(crate - 2/3) < 1e-9
  pat = [1 1 1 0];            % transmit positions; hole at 4th of each group
  [stream, valid] = depunc(coded, pat);
elseif abs(crate - 3/4) < 1e-9
  pat = [1 1 1 0 0 1];        % holes at positions 4,5 of each 6-group
  [stream, valid] = depunc(coded, pat);
else
  error('unsupported rate');
end

if ~terminated
  stream = [stream, zeros(1, 12)];
  valid  = [valid,  zeros(1, 12)];
end

% pairs: bit-time t uses stream positions (2t-1, 2t)
npairs = floor(numel(stream) / 2);
stream = stream(1:2*npairs);
valid  = valid(1:2*npairs);
A  = stream(1:2:end);
B  = stream(2:2:end);
vA = (valid(1:2:end) ~= 0);
vB = (valid(2:2:end) ~= 0);

% ---- precompute vectorized predecessor trellis tables ----
% State s in 0..63 stores newest memory bit in MSB (weight 32).
% Next state ns = [u, s(1:5)] has u = floor(ns/32) and two predecessors:
% prev0 = 2*mod(ns,32) and prev1 = 2*mod(ns,32) + 1 (1-based indices below).
nstates = 64;
prev0  = zeros(1, nstates);
prev1  = zeros(1, nstates);
outA0  = zeros(1, nstates);
outB0  = zeros(1, nstates);
outA1  = zeros(1, nstates);
outB1  = zeros(1, nstates);
u_for_ns = zeros(1, nstates);

for ns = 0:nstates-1
  u = floor(ns / 32);
  u_for_ns(ns+1) = u;
  low5 = mod(ns, 32);
  s0 = 2 * low5;
  s1 = s0 + 1;
  prev0(ns+1) = s0 + 1;
  prev1(ns+1) = s1 + 1;

  full0 = [u, bitget(s0, 6:-1:1)];
  outA0(ns+1) = mod(sum(full0 .* g0), 2);
  outB0(ns+1) = mod(sum(full0 .* g1), 2);

  full1 = [u, bitget(s1, 6:-1:1)];
  outA1(ns+1) = mod(sum(full1 .* g0), 2);
  outB1(ns+1) = mod(sum(full1 .* g1), 2);
end

% ---- vectorized forward ACS ----
metric = inf(1, nstates);
metric(1) = 0;   % encoder starts in state 0
dec_ps = zeros(npairs, nstates);

for t = 1:npairs
  ra = A(t);
  rb = B(t);
  d0 = zeros(1, nstates);
  d1 = zeros(1, nstates);
  if vA(t)
    d0 = d0 + double(outA0 ~= ra);
    d1 = d1 + double(outA1 ~= ra);
  end
  if vB(t)
    d0 = d0 + double(outB0 ~= rb);
    d1 = d1 + double(outB1 ~= rb);
  end
  m0 = metric(prev0) + d0;
  m1 = metric(prev1) + d1;
  choose1 = (m1 < m0);
  newmetric = m0;
  newmetric(choose1) = m1(choose1);
  metric = newmetric - min(newmetric);

  ps = prev0;
  ps(choose1) = prev1(choose1);
  dec_ps(t, :) = ps;
end

% ---- traceback ----
if terminated
  st = 1;   % state 0
  if isinf(metric(1))
    [~, st] = min(metric);
  end
else
  [~, st] = min(metric);
end

out = zeros(1, npairs);
for t = npairs:-1:1
  out(t) = u_for_ns(st);
  st = dec_ps(t, st);
end

if ~terminated && numel(out) >= 6
  out = out(1:end-6);
end
end

function [stream, valid] = depunc(coded, pat)
%DEPUNC Reinsert holes into punctured stream. pat: 1=transmitted, 0=hole.
lp = numel(pat);
ngroups = ceil(numel(coded) / sum(pat == 1));
full_len = ngroups * lp;
stream = zeros(1, full_len);
valid = zeros(1, full_len);
ci = 1;
for gpos = 1:full_len
  if pat(mod(gpos-1, lp) + 1) == 1
    if ci <= numel(coded)
      stream(gpos) = coded(ci);
      valid(gpos) = 1;
      ci = ci + 1;
    end
  end
end
end
