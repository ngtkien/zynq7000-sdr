function tsym = ofdm_symbol_mod(sc48, pol, p)
%OFDM_SYMBOL_MOD  map 48 data subcarrier symbols + pilots into one time-domain
% OFDM symbol (80 samples = 16 CP + 64 fft). p from params_80211a().
freq = zeros(1,64);
freq(p.idx_data) = sc48;
% pilot values at sc -21,-7,+7,+21 are +1,+1,+1,-1 times polarity +/-1
freq(p.idx_pilot) = [1, 1, 1, -1] .* pol;
ts = ifft(freq, 64);
tsym = [ts(49:64), ts];
end
