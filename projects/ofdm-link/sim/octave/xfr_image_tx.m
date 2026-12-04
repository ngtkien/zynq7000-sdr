function [waveform, meta] = xfr_image_tx(imgbytes, mbps, chunk)
%XFR_IMAGE_TX fragment image bytes into OFDM frames, return concatenated waveform.
% Frame PSDU layout (8-byte header + payload + 2-byte CRC-16-CCITT):
%   magic 'IM'(2) | seq(2,LE) | total(2,LE) | len(2,LE) | payload | crc16(2,LE)
p = params_80211a();
ri = find([p.rates.mbps] == mbps, 1);
if isempty(ri), error('unsupported rate: %g', mbps); end
if chunk < 1 || 8 + chunk + 2 > 4095
  error('chunk (%d) must keep frame PSDU <= 4095 bytes', chunk);
end
nchunks = ceil(numel(imgbytes) / chunk);
if nchunks < 1 || nchunks > 65536
  error('image requires %d chunks (max 65536)', nchunks);
end
waveform = [];
meta.nchunks = nchunks;
tot_m1 = nchunks - 1;
for s = 1:nchunks
  pl = imgbytes((s-1)*chunk+1 : min(s*chunk, numel(imgbytes)));
  seq_m1 = s - 1;
  plen = numel(pl);
  hdr = [uint8('IM'), ...
         mod(seq_m1, 256), floor(seq_m1 / 256), ...
         mod(tot_m1, 256), floor(tot_m1 / 256), ...
         mod(plen, 256),   floor(plen / 256)];
  body = [hdr, pl];
  crc = crc16_ccitt(body);
  frame = [body, mod(crc, 256), floor(crc / 256)];
  w = ofdm_tx(frame, mbps);
  waveform = [waveform, w, zeros(1, 200)];   % inter-frame gap
end
end
