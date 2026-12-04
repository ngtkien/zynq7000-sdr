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
if isempty(rximg) || ~isequal(uint8(rximg), img)
  fprintf('RESULT: FAIL — reassembly mismatch\n');
  error('test_e2e_image failed');
else
  fprintf('RESULT: PASS — rx %d bytes, byte-identical=1\n', numel(rximg));
  fh = fopen('rximg.png','wb'); fwrite(fh, uint8(rximg)); fclose(fh);
end

% Verify >256 chunks (16-bit seq/total header width)
big_buf = uint8(mod(0:519, 256));
[w_big, meta_big] = xfr_image_tx(big_buf, 54, 2);
if meta_big.nchunks ~= 260
  error('Expected 260 chunks, got %d', meta_big.nchunks);
end
[rx_big, frames_big] = xfr_image_rx(w_big);
if numel(frames_big) ~= 260 || ~isequal(uint8(rx_big), big_buf)
  error('test_e2e_image >256-chunk roundtrip failed (%d frames)', numel(frames_big));
end
fprintf('RESULT: PASS — >256 chunks (%d chunks) byte-identical\n', meta_big.nchunks);
