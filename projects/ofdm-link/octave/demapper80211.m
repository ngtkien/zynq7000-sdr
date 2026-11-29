function bits = demapper80211(syms, nbpsc)
%DEMAPPER80211  hard-decision inverse of mapper80211 (gray-consistent).
% Validated against openofdm golden captures (M-C1c): constellation levels are
% normalized — 16QAM +-1/+-3 scaled by 1/sqrt(10), 64QAM +-1..7 by 1/sqrt(42).
% Per-carrier bit order: [I-sign, I-mag..., Q-sign, Q-mag...] matching 802.11.
nsym = numel(syms);
switch nbpsc
case 1   % BPSK
  bits = double(real(syms) > 0);
case 2   % QPSK
  bits = zeros(1, 2*nsym);
  bits(1:2:end) = double(real(syms) > 0);
  bits(2:2:end) = double(imag(syms) > 0);
case 4   % 16QAM — gray pair: sign bit then mag bit (1=inner); stream [I1 I0 Q1 Q0]
  bits = zeros(1, 4*nsym);
  x = syms * sqrt(10);
  for n = 1:nsym
    i = real(x(n)); q = imag(x(n));
    bits((n-1)*4+1) = i > 0;
    bits((n-1)*4+2) = abs(i) < 2;
    bits((n-1)*4+3) = q > 0;
    bits((n-1)*4+4) = abs(q) < 2;
  end
case 6   % 64QAM — per reference: b1 sign; magnitude gray (b2,b3): 10->1,11->3,01->5,00->7
  bits = zeros(1, 6*nsym);
  x = syms * sqrt(42);
  for n = 1:nsym
    for half = 1:2
      if half == 1, v = real(x(n)); else, v = imag(x(n)); end
      base = (n-1)*6 + (half-1)*3;
      av = abs(v);
      bits(base+1) = v > 0;
      if av >= 6,      bits(base+2) = 0; bits(base+3) = 0;   % mag 7 -> 00
      elseif av >= 4,  bits(base+2) = 0; bits(base+3) = 1;   % mag 5 -> 01
      elseif av >= 2,  bits(base+2) = 1; bits(base+3) = 1;   % mag 3 -> 11
      else,            bits(base+2) = 1; bits(base+3) = 0;   % mag 1 -> 10
      end
    end
  end
otherwise
  error('unsupported nbpsc');
end
end
