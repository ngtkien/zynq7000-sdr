function p = params_80211a()
%PARAMS_80211A  IEEE 802.11a/g OFDM PHY parameters (20 MHz, 64-FFT).
% MATLAB/Octave compatible. All rates from IEEE 802.11 Table.
%
% Usage: p = params_80211a();

p.fs = 20e6;             % sample rate (Hz)
p.fft_size = 64;
p.cp_len = 16;           % cyclic prefix samples (0.8 us)
p.sym_len = 80;          % fft + cp = 4 us per OFDM symbol
p.sub_spacing = 20e6/64; % 312.5 kHz

% Subcarrier indexing in MATLAB/Octave FFT order (1-based, no fftshift):
% DC bin 0 -> index 1, subcarriers +1..+26 -> indices 2..27,
% subcarriers -26..-1 -> indices 39..64 via mod(sc, 64) + 1.
% Data subcarriers (48): -26..-22, -20..-8, -6..-1, +1..+6, +8..+20, +22..+26
% Pilot subcarriers (4): -21, -7, +7, +21
sc_data = [-26:-22, -20:-8, -6:-1, 1:6, 8:20, 22:26];
sc_pilot = [-21, -7, 7, 21];
p.sc_data = sc_data;
p.sc_pilot = sc_pilot;
p.idx_data = mod(sc_data, 64) + 1;   % 1-based fft indices
p.idx_pilot = mod(sc_pilot, 64) + 1;

% pilot polarity sequence (per OFDM symbol, cyclic); order: sc -21,-7,+7,+21
p.pilot_pol = [1 1 1 -1];

% rate table: RATE in Mbps, modulation bits-per-subcarrier (nbpsc),
% coding rate (crate), coded/data bits per OFDM symbol (ncbps, ndbps),
% and SIGNAL-field RATE bits (R1..R4).
%            Mbps  mod      nbpsc crate    ncbps ndbps sigbits(4)
p.rates = struct( ...
  'name', {'6','9','12','18','24','36','48','54'}, ...
  'mbps', {6,9,12,18,24,36,48,54}, ...
  'mod',  {'BPSK','BPSK','QPSK','QPSK','16QAM','16QAM','64QAM','64QAM'}, ...
  'nbpsc',{1,1,2,2,4,4,6,6}, ...
  'crate',{1/2,3/4,1/2,3/4,1/2,3/4,2/3,3/4}, ...
  'ncbps',{48,48,96,96,192,192,288,288}, ...
  'ndbps',{24,36,48,72,96,144,192,216}, ...
  'sigbits',{[1 1 0 1],[1 1 1 1],[0 1 0 1],[0 1 1 1],[1 0 0 1],[1 0 1 1],[0 0 0 1],[0 0 1 1]});
end
