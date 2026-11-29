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

% used subcarriers in fft indexing (1-based, fft order: DC at index 1,
% positive bins 2..33 = sc +1..+32, negative bins 34..64 = sc -31..-1 wait
% careful: matlab fft indexing maps bin k (0-based) to index k+1;
% subcarrier -26..26 with DC at bin 0)
% data subcarriers: -26..-22, -20..-8, -6..-1, +1..+6, +8..+20, +22..+26 (48 total)
% pilots at -21, -7, +7, +21
sc_data = [-26:-22, -20:-8, -6:-1, 1:6, 8:20, 22:26];
sc_pilot = [-21, -7, 7, 21];
p.sc_data = sc_data;
p.sc_pilot = sc_pilot;
p.idx_data = mod(sc_data, 64) + 1;   % 1-based fft indices
p.idx_pilot = mod(sc_pilot, 64) + 1;

% pilot polarity sequence (per OFDM symbol, cyclic); order: sc -21,-7,+7,+21
p.pilot_pol = [1 1 1 -1];

% rate table: RATE in Mbps, modulation bits-per-subcarrier (bpsc),
% coding rate, and the SIGNAL-field RATE bits (R1..R4)
%            Mbps  mod      bpsc  rate  signal_bits(4)
p.rates = struct( ...
  'name', {'6','9','12','18','24','36','48','54'}, ...
  'mbps', {6,9,12,18,24,36,48,54}, ...
  'mod',  {'BPSK','BPSK','QPSK','QPSK','16QAM','16QAM','64QAM','64QAM'}, ...
  'nbpsc',{1,1,2,2,4,4,6,6}, ...
  'crate',{1/2,3/4,1/2,3/4,1/2,3/4,2/3,3/4}, ...
  'sigbits',{[1 1 0 1],[1 1 1 1],[0 1 0 1],[0 1 1 1],[1 0 0 1],[1 0 1 1],[0 0 0 1],[0 0 1 1]});

% convolutional code generator polynomials (octal): g0=133, g1=171
p.g0 = [1 1 0 1 1 0 1];   % 133 octal, msb..lsb time order
p.g1 = [1 0 1 1 1 1 1];   % 171 octal
% puncturing patterns (1=transmit, 0=omit) read as stream over encoder output
p.punc_34 = [1 1 1 0 0 1];
p.punc_23 = [1 1 1 0];
end
