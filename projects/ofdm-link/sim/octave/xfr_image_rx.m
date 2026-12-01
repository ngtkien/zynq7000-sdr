function [imgbytes, frames] = xfr_image_rx(rx)
%XFR_IMAGE_RX decode all frames in waveform, reassemble image. 
% returns imgbytes (ordered by seq) and per-frame status table.
frames = {};
pos = 1;
N = numel(rx);
p = params_80211a();
ndbps_tab = [24,36,48,72,96,144,192,216];
while pos < N - 400
  [psdu, info] = ofdm_rx(rx(pos:end));
  if ~(isfield(info,'ok') && info.ok)
    pos = pos + 40;    % hunt forward in fine steps
    continue;
  end
  % frame validity: magic + crc
  magic_ok = numel(psdu) >= 8 && psdu(1) == uint8('I') && psdu(2) == uint8('M');
  if magic_ok
    len = psdu(5) + psdu(6)*256;
    body = psdu(1:6+len);
    crc_rx = psdu(7+len) + psdu(8+len)*256;
    crc_ok = crc16_ccitt(body) == crc_rx;
    frames{end+1} = struct('seq', psdu(3), 'total', psdu(4), 'len', len, 'crc_ok', crc_ok, 'payload', psdu(7:6+len));
  else
    pos = pos + 40;   % false positive on noise: fine hunt instead of consuming
    continue;
  end
  % advance past consumed samples: 320 preamble + 80 signal + nsym*80
  ri = find([p.rates.mbps] == info.mbps, 1);
  ndbps = ndbps_tab(ri);
  nsym = ceil((16 + info.nbytes*8 + 6) / ndbps);
  consumed = 320 + 80 + nsym*80;
  pos = pos + consumed + 150;   % into the gap; detection scans forward
end
% reassemble
imgbytes = [];
if isempty(frames), return; end
total = frames{1}.total + 1;
ordered = cell(1, total);
for k = 1:numel(frames)
  f = frames{k};
  if f.crc_ok, ordered{f.seq+1} = f.payload; end
end
for k = 1:total
  if isempty(ordered{k}), imgbytes = []; return; end  % missing frame
  imgbytes = [imgbytes, ordered{k}];
end
end
