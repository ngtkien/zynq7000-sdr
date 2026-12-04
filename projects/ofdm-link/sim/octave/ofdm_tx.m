function [waveform, info] = ofdm_tx(payload_bytes, mbps, seed)
%OFDM_TX  IEEE 802.11a/g OFDM transmitter model, 20 MHz complex baseband.
% payload_bytes: row vector of octet values (0..255), the PSDU (1..4095 bytes).
% mbps: one of 6,9,12,18,24,36,48,54.
% seed: optional 7-bit non-zero scrambler seed (or integer 1..127); default random.
% Output: [STF(160) | LTF(160) | SIGNAL(80) | DATA(80*Nsym)] at 20 MSPS.
% MATLAB/Octave compatible, no toolboxes required.

if nargin < 3
  seed = [];
end

p = params_80211a();
ri = find([p.rates.mbps] == mbps, 1);
if isempty(ri), error('unsupported rate'); end
nbpsc = p.rates(ri).nbpsc;
crate = p.rates(ri).crate;
ncbps = p.rates(ri).ncbps;
ndbps = p.rates(ri).ndbps;

% ---------- SIGNAL field (24 bits) ----------
nbytes = numel(payload_bytes);
if nbytes < 1 || nbytes > 4095
  error('PSDU length (%d bytes) must be in 1..4095', nbytes);
end
sig = zeros(1,24);
sig(1:4) = p.rates(ri).sigbits;             % R1..R4
sig(5) = 0;                                 % reserved
lenbits = zeros(1,12);
v = nbytes;
for b = 1:12
  lenbits(b) = mod(v,2); v = floor(v/2);    % LSB first
end
sig(6:17) = lenbits;
sig(18) = mod(sum(sig(1:17)), 2);           % parity: makes bits 1..18 even-parity
sig(19:24) = 0;                             % tail
sig_coded = convenc80211(sig, 1/2);         % 48 bits, not scrambled (per standard)
sig_int = interleave80211(sig_coded, 48, 1);
sig_syms = mapper80211(sig_int, 1);

% ---------- DATA: SERVICE(16) + PSDU + TAIL(6) + PAD ----------
psdu_bits = zeros(1, nbytes*8);
for k = 1:nbytes
  v = double(payload_bytes(k));  % cast: uint8 division rounds in octave/matlab!
  for b = 1:8
    psdu_bits((k-1)*8+b) = mod(v,2); v = floor(v/2);   % LSB first
  end
end
service = zeros(1,16);
tail = zeros(1,6);
data_uncoded = [service, psdu_bits, tail];
npad = mod(-numel(data_uncoded), ndbps);
data_uncoded = [data_uncoded, zeros(1,npad)];
nsym = numel(data_uncoded)/ndbps;

[data_scr, ~, seed_used] = scrambler80211(data_uncoded, seed);
% IEEE 802.11-2020 sec. 17.3.5.5: overwrite the 6 scrambled tail bits with
% zeros so the convolutional encoder returns to state 0 before pad bits.
data_scr(16 + nbytes*8 + (1:6)) = 0;
coded = convenc80211(data_scr, crate);
% punctured stream length must align to symbol boundary
if mod(numel(coded), ncbps) ~= 0
  coded = [coded, zeros(1, mod(-numel(coded), ncbps))];
end
coded_int = interleave80211(coded, ncbps, nbpsc);
data_syms = mapper80211(coded_int, nbpsc);

% ---------- assemble ----------
polarity = pilot_polarity127();
wave = ofdm_symbol_mod(sig_syms, polarity(1), p);
for s = 1:nsym
  blk = data_syms((s-1)*48+1 : s*48);
  wave = [wave, ofdm_symbol_mod(blk, polarity(mod(s,127)+1), p)];
end

[stf, ltf] = preamble80211();
waveform = [stf, ltf, wave];
info = struct('mbps', mbps, 'nbytes', nbytes, 'ndata_sym', nsym, ...
              'total_samples', numel(waveform), 'ndbps', ndbps, 'ncbps', ncbps, ...
              'scrambler_seed', seed_used);
end
