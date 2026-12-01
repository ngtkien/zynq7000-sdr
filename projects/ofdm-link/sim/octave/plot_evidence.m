% evidence plots for M-C0b report
clear; addpath('.');
msg = uint8('hello openwifi');
[w, info] = ofdm_tx(msg, 24);   % 16QAM rate for constellation interest
p = params_80211a();

% fig 1: time-domain magnitude + spectrum
hf = figure('visible','off');
subplot(2,1,1);
plot(abs(w)); title('|w(t)| — full packet (24 Mbps)'); xlabel('sample'); ylabel('mag');
axis tight;
subplot(2,1,2);
N = numel(w);
spec = 20*log10(abs(fftshift(fft(w(321:400+80)))));  % signal+first data region
f = linspace(-10,10,numel(spec));
plot(f, spec - max(spec)); title('spectrum (normalized dB)'); xlabel('MHz'); ylabel('dB');
axis([-10 10 -60 3]); grid on;
print(hf, '../../results/mc0b_waveform_spectrum.png', '-dpng', '-S800,500');

% fig 2: constellation of a data symbol (pre-channel)
hf2 = figure('visible','off');
datsym = w(401+16+80 : 401+79+80);  % second data symbol region hmm — use first data sym
datsym = w(401+16 : 401+79);
F = fft(datsym, 64);
datsyms = F(p.idx_data);
plot(real(datsyms), imag(datsyms), 'o');
title('data subcarriers, first data symbol (16QAM 24Mbps)'); xlabel('I'); ylabel('Q');
axis equal; grid on;
print(hf2, '../../results/mc0b_constellation.png', '-dpng', '-S600,500');
printf('plots written\n');
