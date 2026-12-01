clear; addpath('.');
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
files = dir(fullfile(d, '*.dat'));
results = {};
for f = 1:numel(files)
  cap = fullfile(d, files(f).name);
  iq = load_capture(cap);
  % find strongest LTS peak pair via xcorr (stride 2 for speed)
  [stf, ltf] = preamble80211();
  lts64 = ltf(33:96);
  idxs = 1:2:(numel(iq)-64);
  cc = zeros(size(idxs));
  for k = 1:numel(idxs)
    seg = iq(idxs(k):idxs(k)+63);
    cc(k) = abs(sum(seg .* conj(lts64))) / (norm(seg)*norm(lts64) + eps);
  end
  [mv, mi] = max(cc);
  lts_pos = idxs(mi);
  start = lts_pos - 32 - 160;
  if start < 1, start = 1; end
  seg = iq(start:end);
  [psdu, info] = ofdm_rx(seg);
  ok = isfield(info,'ok') && info.ok;
  line = sprintf('%s: ok=%d', files(f).name(1:min(20,numel(files(f).name))), ok);
  if isfield(info,'mbps'), line = [line, sprintf(' mbps=%d len=%d parity=%d', info.mbps, info.nbytes, info.parity_ok)]; end
  if ok && numel(psdu) >= 8
    line = [line, sprintf(' fc=%02x%02x', psdu(1), psdu(2))];
    % write psdu for FCS validation
    fh = fopen(sprintf('/tmp/psdu_%d.bin', f), 'wb');
    fwrite(fh, uint8(psdu));
    fclose(fh);
  end
  fprintf('%s\n', line);
end
