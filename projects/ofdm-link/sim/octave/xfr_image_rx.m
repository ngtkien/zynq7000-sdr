function [imgbytes, frames] = xfr_image_rx(rx)
%XFR_IMAGE_RX Decode all frames in waveform and reassemble image.
% Returns imgbytes (ordered by seq) and per-frame status cell array.
frames = {};
pos = 1;
N = numel(rx);
p = params_80211a();
while pos < N - 400
  [psdu, info] = ofdm_rx(rx(pos:end));
  if ~(isfield(info, 'ok') && info.ok && isfield(info, 'service_ok') && info.service_ok)
    pos = pos + 40;
    continue;
  end
  magic_ok = numel(psdu) >= 10 && psdu(1) == uint8('I') && psdu(2) == uint8('M');
  if magic_ok
    seq = psdu(3) + psdu(4)*256;
    tot = psdu(5) + psdu(6)*256;
    len = psdu(7) + psdu(8)*256;
    if numel(psdu) < 8 + len + 2
      pos = pos + 40;
      continue;
    end
    body = psdu(1:8+len);
    crc_rx = psdu(9+len) + psdu(10+len)*256;
    crc_ok = crc16_ccitt(body) == crc_rx;
    frames{end+1} = struct('seq', seq, 'total', tot, 'len', len, ...
                           'crc_ok', crc_ok, 'payload', psdu(9:8+len));
  else
    pos = pos + 40;
    continue;
  end
  ri = find([p.rates.mbps] == info.mbps, 1);
  ndbps = p.rates(ri).ndbps;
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
  if f.crc_ok && f.seq < total && f.total == (total - 1)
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
