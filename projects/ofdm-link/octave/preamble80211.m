function [stf, ltf] = preamble80211()
%PREAMBLE80211  802.11a/g legacy preamble: STF (160 smp) + LTF (160 smp incl GI2).
%
% Provenance: frequency-domain constants cross-validated against the openofdm
% reference decoder (repos/open-sdr/openofdm/scripts/decode.py) time-domain
% preamble samples — NOT from memory. Index arrangement: MATLAB-native fft
% order, subcarrier k -> index mod(k,64)+1. NO fftshift anywhere.

% ---------- STF ----------
% nonzero subcarriers at sc = +-4,+-8,...,+-24 (every 4th) => time period 16.
% complex values derived from openofdm reference time-domain samples
% (16-pt FFT of the unique 16 samples; signs verified 2026-11-27):
pos_sc  = [4, 8, 12, 16, 20, 24];
pos_val = [-(1+1i), -(1+1i), (1+1i), (1+1i), (1+1i), (1+1i)];
neg_sc  = [-4, -8, -12, -16, -20, -24];
neg_val = [(1+1i), -(1+1i), -(1+1i), (1+1i), -(1+1i), (1+1i)];
S = zeros(1,64);
for k = 1:6
  S(mod(pos_sc(k),64)+1) = pos_val(k);
  S(mod(neg_sc(k),64)+1) = neg_val(k);
end
S = S * sqrt(13/6) / 2;   % standard amplitude scaling (sqrt(13/6), /2 for sts energy)
stf64 = ifft(S, 64);      % periodic with period 16 by construction
stf = repmat(stf64(1:16), 1, 10);   % 10 short symbols = 160 samples

% ---------- LTF ----------
% LTS_REF from openofdm decode.py (identical to IEEE 802.11 Table):
% sc -26..-1:
Lneg = [1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1];
% sc +1..+26:
Lpos = [1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1];
L = zeros(1,64);
for j = 1:26
  sc_n = j - 27;                    % -26..-1
  L(mod(sc_n,64)+1) = Lneg(j);
  L(mod(j,64)+1)    = Lpos(j);      % +1..+26
end
ltf64 = ifft(L, 64);
gi2 = ltf64(33:64);                 % 32-sample long guard interval
ltf = [gi2, ltf64, ltf64];          % GI2 + T1 + T2 = 160 samples
end
