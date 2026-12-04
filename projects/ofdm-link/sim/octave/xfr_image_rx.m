function [imgbytes, frames] = xfr_image_rx(rx)
%XFR_IMAGE_RX Decode all frames in waveform and reassemble image.
% Returns imgbytes (ordered by seq) and per-frame status cell array.
frames = {};
pos = 1;
N = numel(rx);
p = params_80211a();
ndbps_tab = [24,36,48,72,96,144,192,216];
while pos < N - 400
  [psdu, info] = ofdm_rx(rx(pos:end));
  if ~(isfield(info, 'ok') && info.ok && isfield(info, 'service_ok') && info.service_ok)
    pos = pos + 40;
    continue;
  end
  magic_ok = numel(psdu) >= 8 && psdu(1) == uint8('I') && psdu(2) == uint8('M');
  if magic_ok
    len = psdu(5) + psdu(6)*256;
    if numel(psdu) < 6 + len + 2
      pos = pos + 40;
      continue;
    end
    body = psdu(1:6+len);
    crc_rx = psdu(7+len) + psdu(8+len)*256;
    crc_ok = crc16_ccitt(body) == crc_rx;
    frames{end+1} = struct('seq', psdu(3), 'total', psdu(4), 'len', len, ...
                           'crc_ok', crc_ok, 'payload', psdu(7:6+len));
  else
    pos = pos + 40;
    continue;
  end
  ri = find([p.rates.mbps] == info.mbps, 1);
  ndbps = ndbps_tab(ri);
  nsym = ceil((16 + info.nbytes*8 + 6) / ndbps);
  % Account for leading noise/pad before STF + 160 STF + 160 LTF + SIGNAL + DATA
  pkt_offset = max(0, info.ltf_start - 193);
  consumed = 320 + 80 + nsym*80;
  pos = pos + pkt_offset + consumed + 20;
end

% reassemble
imgbytes = [];
if isempty(frames)
  return;
end
total = frames{1}.total + 1;
ordered = cell(1, total);
for k = 1:numel(frames)
  f = frames{k};
  if f.crc_ok
    ordered{f.seq+1} = f.payload;
  end
end
for k = 1:total
  if isempty(ordered{k})
    imgbytes = [];
    return;
  end
  imgbytes = [imgbytes, ordered{k}];
end
end
