%TEST_LOOPBACK  Primary 12-gate IEEE 802.11a/g TX/RX loopback regression.
% Exercises all 8 rates, random payloads incl. bytes >=128, >127 pilot symbols,
% random scrambler seeds, leading noise + random start offsets, CFO, AWGN,
% SERVICE==0, and IEEE 802.11 CRC-32 FCS. Must remain exactly 12 gates.
clear; addpath('.');
rng(20261205);

pass = 0;
total = 0;

% G1 (8 gates): all 8 rates with random high-byte payloads, FCS, random seeds,
% leading noise + random start offset; rate 6 uses 400 B (>127 pilot symbols).
rates = [6, 9, 12, 18, 24, 36, 48, 54];
seeds_seen = [];
for idx = 1:numel(rates)
  r = rates(idx);
  n_body = 60 + idx * 7;
  if r == 6
    n_body = 400;   % 404 B PSDU -> 135 data symbols (>127 pilot polarity period)
  end
  body = uint8(randi([0, 255], 1, n_body));
  body(1:16) = uint8(randi([128, 255], 1, 16));  % force high-bit bytes >= 128
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];

  [w, txinfo] = ofdm_tx(tx_psdu, r);  % default random scrambler seed
  seeds_seen(end+1, :) = txinfo.scrambler_seed; %#ok<AGROW>
  pre_pad = randi([40, 240]);
  post_pad = randi([40, 100]);
  wp = [zeros(1, pre_pad), w, zeros(1, post_pad)];
  wp = wp + 1e-4 * (randn(size(wp)) + 1i*randn(size(wp)));

  [psdu, info] = ofdm_rx(wp);
  total = total + 1;
  fcs_ok = false;
  if numel(psdu) >= 5
    crc_calc = crc32_80211(psdu(1:end-4));
    b = double(psdu(end-3:end));
    crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
             uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
    fcs_ok = (crc_calc == crc_rx);
  end
  ok = info.ok && isfield(info, 'service_ok') && info.service_ok && ...
       info.mbps == r && fcs_ok && isequal(uint8(psdu), tx_psdu);
  if r == 6
    ok = ok && (txinfo.ndata_sym > 127);
  end
  if ok, pass = pass + 1; end
  fprintf('G1 rate %2d Mbps (%3d B, %3d sym, off=%3d): %s\n', ...
          r, numel(tx_psdu), txinfo.ndata_sym, pre_pad, tern(ok));
end
if size(unique(seeds_seen, 'rows'), 1) < 2
  error('Expected random scrambler seeds to vary across G1 packets');
end

% G2 (3 gates): CFO offsets at 24 Mbps with random >=128 byte payloads + FCS + offset
for cfo = [5000, 20000, -15000]
  body = uint8(randi([128, 255], 1, 96));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, 24);
  pre_pad = randi([50, 200]);
  wp = [zeros(1, pre_pad), w, zeros(1, 60)];
  n = 0:numel(wp)-1;
  wc = wp .* exp(1i*2*pi*cfo/20e6*n) + 1e-4 * (randn(size(wp)) + 1i*randn(size(wp)));

  [psdu, info] = ofdm_rx(wc);
  total = total + 1;
  fcs_ok = numel(psdu) == numel(tx_psdu) && ...
           crc32_80211(psdu(1:end-4)) == uint32(sum(double(psdu(end-3:end)) .* [1, 256, 65536, 16777216]));
  ok = info.ok && isfield(info, 'service_ok') && info.service_ok && ...
       info.mbps == 24 && fcs_ok && isequal(uint8(psdu), tx_psdu);
  if ok, pass = pass + 1; end
  fprintf('G2 cfo %+6d Hz @24Mbps: %s (est %d Hz)\n', cfo, tern(ok), round(info.cfo_total_hz));
end

% G3 (1 gate): 6 Mbps BPSK-1/2 AWGN at 10 dB SNR x10 trials (0 failures allowed;
% 10 dB SNR gives ~7 dB Eb/N0 margin over BPSK-1/2 waterfall with random offsets/seeds)
failsnr = 0;
for trial = 1:10
  body = uint8(randi([0, 255], 1, 64));
  body(1:16) = uint8(randi([128, 255], 1, 16));
  fcs = crc32_80211(body);
  tx_psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];
  w = ofdm_tx(tx_psdu, 6);
  pre_pad = randi([40, 200]);
  wp = [zeros(1, pre_pad), w, zeros(1, 60)];
  npow = mean(abs(w).^2) * 10^(-10/10);
  wn = wp + sqrt(npow/2)*(randn(size(wp)) + 1i*randn(size(wp)));

  [psdu, info] = ofdm_rx(wn);
  fcs_ok = numel(psdu) == numel(tx_psdu) && ...
           crc32_80211(psdu(1:end-4)) == uint32(sum(double(psdu(end-3:end)) .* [1, 256, 65536, 16777216]));
  if ~(info.ok && isfield(info, 'service_ok') && info.service_ok && fcs_ok && isequal(uint8(psdu), tx_psdu))
    failsnr = failsnr + 1;
  end
end
total = total + 1;
ok = (failsnr == 0);
if ok, pass = pass + 1; end
fprintf('G3 AWGN 10dB SNR @6Mbps x10 trials: %s (%d failures)\n', tern(ok), failsnr);

fprintf('\n== %d/%d gates passed ==\n', pass, total);
if total ~= 12 || pass ~= total
  error('test_loopback failed (%d/%d gates passed)', pass, total);
end
