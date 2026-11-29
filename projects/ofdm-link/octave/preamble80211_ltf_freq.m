function ltfref = preamble80211_ltf_freq()
% frequency-domain LTF reference (one 64-sample replica), from own preamble model
[~, ltf] = preamble80211();
ltfref = fft(ltf(33:96), 64);
end
