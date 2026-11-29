function syms = mapper80211(bits, nbpsc)
%MAPPER80211  Gray-mapped BPSK/QPSK/16QAM/64QAM per IEEE 802.11.
% bits: row vector, length multiple of nbpsc. Returns complex row vector.
% Normalization factors: BPSK 1, QPSK 1/sqrt(2), 16QAM 1/sqrt(10), 64QAM 1/sqrt(42).
nb = numel(bits);
if mod(nb, nbpsc) ~= 0, error('bit count not multiple of nbpsc'); end
nsym = nb/nbpsc;
syms = zeros(1, nsym);
switch nbpsc
case 1   % BPSK
  syms = 2*bits - 1;
case 2   % QPSK
  for n = 1:nsym
    b = bits((n-1)*2+1 : n*2);
    syms(n) = ((2*b(1)-1) + 1i*(2*b(2)-1)) / sqrt(2);
  end
case 4   % 16QAM
  for n = 1:nsym
    b = bits((n-1)*4+1 : n*4);
    i = (2*b(1)-1) * (3 - 2*b(2));      % ±1/±3 gray: 00->-3 01->-1 11->+1 10->+3
    q = (2*b(3)-1) * (3 - 2*b(4));
    syms(n) = (i + 1i*q) / sqrt(10);
  end
case 6   % 64QAM — validated gray (M-C1c): b1 sign; (b2,b3): 10->1,11->3,01->5,00->7
  for n = 1:nsym
    b = bits((n-1)*6+1 : n*6);
    i = gray64level(b(1), b(2), b(3));
    q = gray64level(b(4), b(5), b(6));
    syms(n) = (i + 1i*q) / sqrt(42);
  end
otherwise
  error('unsupported nbpsc');
end
end

function lv = gray64level(bs, b2, b3)
% magnitude from gray bits: 10->1, 11->3, 01->5, 00->7; sign from bs
if     b2 == 1 && b3 == 0, mag = 1;
elseif b2 == 1 && b3 == 1, mag = 3;
elseif b2 == 0 && b3 == 1, mag = 5;
else,                      mag = 7;
end
lv = (2*bs - 1) * mag;
end
