clear; addpath('.');
% multipath channel: exercises LTF channel estimation / equalization
rng(7);
total = 0; pass = 0;
% two-ray channel: direct + echo at 0.5us (10 samples) -6dB — harsh indoor-like
h = zeros(1,64); h(1) = 1; h(11) = 0.5*exp(-1i*0.7);
for trial = 1:10
  msg = uint8('hello openwifi');
  w = ofdm_tx(msg, 6);
  wc = conv(w, h);
  npow = mean(abs(w).^2) * 10^(-20/10);
  wn = wc + sqrt(npow/2)*(randn(size(wc)) + 1i*randn(size(wc)));
  [psdu, info] = ofdm_rx(wn);
  total = total + 1;
  if info.ok && info.service_ok && isequal(uint8(psdu), msg), pass = pass + 1; end
end
fprintf('multipath 2-ray echo 500ns -6dB, 20dB SNR: %d/%d correct\n', pass, total);
% timing offset robustness: prepend random padding samples
pass2 = 0;
for trial = 1:10
  msg = uint8('hello openwifi');
  w = ofdm_tx(msg, 12);
  pad = randi([50 300]);
  wp = [zeros(1,pad), w, zeros(1,100)];
  npow = mean(abs(w).^2) * 10^(-20/10);
  wn = wp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));
  [psdu, info] = ofdm_rx(wn);
  if info.ok && info.service_ok && isequal(uint8(psdu), msg), pass2 = pass2 + 1; end
end
fprintf('random timing offset + AWGN 20dB: %d/10 correct\n', pass2);
if pass < 10 || pass2 < 10
  error('test_multipath failed (mp=%d/10, timing=%d/10)', pass, pass2);
end
