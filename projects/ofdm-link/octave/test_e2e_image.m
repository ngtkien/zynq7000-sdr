clear; addpath('.');
% end-to-end image transfer over simulated OFDM link
fh = fopen('testimg.png','rb');
img = fread(fh, Inf, 'uint8').';
fclose(fh);
fprintf('image: %d bytes\n', numel(img));

% TX: fragment + waveform at 12mbps, chunk 100 bytes
tic;
[w, meta] = xfr_image_tx(img, 12, 100);
fprintf('tx waveform: %d samples, %d chunks (%.1fs gen)\n', numel(w), meta.nchunks, toc);

% channel: CFO +17kHz + multipath echo + AWGN 22dB
rng(3);
n = 0:numel(w)-1;
wc = w .* exp(1i*2*pi*17e3/20e6*n);          % CFO +17 kHz
h = zeros(1,64); h(1) = 1; h(9) = 0.4*exp(-1i*0.5);   % echo 400ns
wc = conv(wc, h);
npow = mean(abs(w).^2) * 10^(-22/10);
wc = wc + sqrt(npow/2)*(randn(size(wc)) + 1i*randn(size(wc)));

% RX: decode all frames + reassemble
tic;
[rximg, frames] = xfr_image_rx(wc);
fprintf('rx done in %.1fs: %d frames decoded\n', toc, numel(frames));
for k = 1:numel(frames)
  f = frames{k};
  fprintf('  frame seq=%d len=%d crc_ok=%d\n', f.seq, f.len, f.crc_ok);
end
if isempty(rximg)
  fprintf('RESULT: FAIL — reassembly incomplete\n');
else
  same = isequal(uint8(rximg), img);
  fprintf('RESULT: %s — rx %d bytes, byte-identical=%d\n', char('PASS'.*(same>0)+'FAIL'.*(same==0)), numel(rximg), same);
  if same
    fh = fopen('rximg.png','wb'); fwrite(fh, uint8(rximg)); fclose(fh);
  end
end
