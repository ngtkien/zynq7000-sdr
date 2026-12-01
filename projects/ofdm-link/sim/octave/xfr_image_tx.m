function [waveform, meta] = xfr_image_tx(imgbytes, mbps, chunk)
%XFR_IMAGE_TX fragment image bytes into OFDM frames, return concatenated waveform.
% frame PSDU layout: magic 'IM' seq total len(2,LE) payload crc16(2,LE over hdr+payload)
p = params_80211a();
ndbps_tab = [24,36,48,72,96,144,192,216];
ri = find([p.rates.mbps] == mbps, 1);
ndbps = ndbps_tab(ri);
nchunks = ceil(numel(imgbytes)/chunk);
waveform = [];
meta.nchunks = nchunks;
for s = 1:nchunks
  pl = imgbytes((s-1)*chunk+1 : min(s*chunk, numel(imgbytes)));
  hdr = [uint8('IM'), s-1, nchunks-1, mod(numel(pl),256), floor(numel(pl)/256)];
  body = [hdr, pl];
  crc = crc16_ccitt(body);
  frame = [body, mod(crc,256), floor(crc/256)];
  w = ofdm_tx(frame, mbps);
  waveform = [waveform, w, zeros(1, 200)];   % inter-frame gap
end
end

function crc = crc16_ccitt(bytes)
% CRC-16-CCITT (0xFFFF init, poly 0x1021)
crc = 65535;
for k = 1:numel(bytes)
  crc = bitxor(crc, bitshift(double(bytes(k)), 8));
  for b = 1:8
    if bitand(crc, 32768)
      crc = bitxor(bitshift(crc, 1), 4129);
    else
      crc = bitshift(crc, 1);
    end
    crc = bitand(crc, 65535);
  end
end
end
