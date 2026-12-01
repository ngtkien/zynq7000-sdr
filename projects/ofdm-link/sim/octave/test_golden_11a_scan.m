clear; addpath('.');
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
files = dir(fullfile(d, 'dot11a_*.dat'));
for f = 1:numel(files)
  cap = fullfile(d, files(f).name);
  iq = load_capture(cap);
  [stf, ltf] = preamble80211();
  lts64 = ltf(33:96);
  idxs = 1:2:(numel(iq)-64);
  cc = zeros(size(idxs));
  for k = 1:numel(idxs)
    segx = iq(idxs(k):idxs(k)+63);
    cc(k) = abs(sum(segx .* conj(lts64))) / (norm(segx)*norm(lts64) + eps);
  end
  [mv, mi] = max(cc);
  lts_pos = idxs(mi);
  start = max(1, lts_pos - 32 - 160);
  [psdu, info] = ofdm_rx(iq(start:end));
  ok = isfield(info,'ok') && info.ok;
  line = sprintf('%-22s ok=%d', files(f).name(1:22), ok);
  if isfield(info,'mbps'), line = [line, sprintf(' mbps=%2d len=%4d parity=%d', info.mbps, info.nbytes, info.parity_ok)]; end
  if ok && numel(psdu) >= 8
    line = [line, sprintf(' fc=%02x%02x', psdu(1), psdu(2))];
    fh = fopen(sprintf('/tmp/psdu_a%d.bin', f), 'wb'); fwrite(fh, uint8(psdu)); fclose(fh);
  end
  fprintf('%s\n', line);
end
