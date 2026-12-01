clear; addpath('.');
pass = 0; total = 0;
% G1: noiseless loopback all rates
rates = [6,9,12,18,24,36,48,54];
for r = rates
  msg = uint8('hello openwifi');
  w = ofdm_tx(msg, r);
  [psdu, info] = ofdm_rx(w);
  total = total + 1;
  ok = info.ok && isequal(uint8(psdu), msg);
  if ok, pass = pass + 1; end
  fprintf('G1 rate %2d Mbps noiseless: %s\n', r, char('PASS'.*(ok>0) + 'FAIL'.*(ok==0)));
end
% G2: CFO offset tests
for cfo = [5000, 20000, -15000]
  msg = uint8('hello openwifi');
  w = ofdm_tx(msg, 24);
  n = 0:numel(w)-1;
  wc = w .* exp(1i*2*pi*cfo/20e6*n);
  [psdu, info] = ofdm_rx(wc);
  total = total + 1;
  ok = info.ok && isequal(uint8(psdu), msg);
  if ok, pass = pass + 1; end
  fprintf('G2 cfo %+6d Hz @24Mbps: %s (est %d Hz)\n', cfo, char('PASS'.*(ok>0)+'FAIL'.*(ok==0)), info.cfo_total_hz);
end
% G3: AWGN noise test at moderate SNR
rng(42);
failsnr = 0;
for trial = 1:10
  msg = uint8('hello openwifi');
  w = ofdm_tx(msg, 6);
  npow = mean(abs(w).^2) * 10^(-15/10);
  wn = w + sqrt(npow/2)*(randn(size(w)) + 1i*randn(size(w)));
  [psdu, info] = ofdm_rx(wn);
  if ~(info.ok && isequal(uint8(psdu), msg)), failsnr = failsnr + 1; end
end
total = total + 1;
ok = failsnr <= 2;
if ok, pass = pass + 1; end
fprintf('G3 AWGN 15dB SNR x10 trials: %s (%d failures)\n', char('PASS'.*(ok>0)+'FAIL'.*(ok==0)), failsnr);
fprintf('\n== %d/%d gates passed ==\n', pass, total);
