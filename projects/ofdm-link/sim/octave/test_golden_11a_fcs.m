%TEST_GOLDEN_11A_FCS  Decode and FCS-verify all 7 openofdm dot11a golden captures.
% Scans each capture for LTS-pair correlation peaks, runs ofdm_rx(), checks
% service_ok + IEEE 802.11 FCS (crc32_80211) + rate match, and exits non-zero
% if any capture fails. MATLAB-compatible; writes no /tmp files.
clear; addpath('.');

d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', ...
               'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
files = dir(fullfile(d, 'dot11a_*.dat'));
if isempty(files)
  error('No dot11a_*.dat golden captures found in %s', d);
end

[~, ltf] = preamble80211();
lts64 = ltf(33:96);
ltf_norm = norm(lts64);

pass = 0;
for f = 1:numel(files)
  fname = files(f).name;
  tok = regexp(fname, '(\d+)mbps', 'tokens');
  expect_rate = 0;
  if ~isempty(tok)
    expect_rate = str2double(tok{1}{1});
  end

  iq = load_capture(fullfile(d, fname));
  N = numel(iq);
  p2 = abs(iq).^2;
  ep = [0, cumsum(p2)];
  xc_raw = conv(iq, fliplr(conj(lts64)), 'valid');
  seg_pow = ep(65:N+1) - ep(1:N-63);
  xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

  % Collect local peaks > 0.5 with twin replica 64 samples later
  cand_starts = [];
  cand_scores = [];
  npk = numel(xc);
  for k = 2:(npk - 65)
    if xc(k) > 0.5 && xc(k) >= xc(k-1) && xc(k) >= xc(k+1) && xc(k+64) > 0.5
      st = k - 32 - 160;
      if st >= 1
        cand_starts(end+1) = st;
        cand_scores(end+1) = xc(k) + xc(k+64);
      end
    end
  end
  [~, order] = sort(cand_scores, 'descend');
  cand_starts = cand_starts(order);

  ok = false;
  best = struct();
  for idx = 1:min(16, numel(cand_starts))
    st = cand_starts(idx);
    [psdu, info] = ofdm_rx(iq(st:end));
    if isfield(info, 'ok') && info.ok && isfield(info, 'service_ok') && info.service_ok && numel(psdu) >= 4
      crc_calc = crc32_80211(psdu(1:end-4));
      b = double(psdu(end-3:end));
      crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
               uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
      if crc_calc == crc_rx && info.mbps == expect_rate
        ok = true;
        best = info;
        best.psdu = psdu;
        break;
      end
    end
  end

  short_name = regexprep(fname, '_qos.*$', '');
  if ok
    pass = pass + 1;
    fprintf('%-14s rate=%2d expect=%2d len=%3d service_ok=1 fcs_ok=1 snr=%.1fdB evm=%.1fdB cfo=%+dHz: PASS\n', ...
            short_name, best.mbps, expect_rate, best.nbytes, best.snr_proxy_db, best.evm_db, round(best.cfo_total_hz));
  else
    fprintf('%-14s expect=%2d: FAIL\n', short_name, expect_rate);
  end
end

fprintf('\n== %d/%d openofdm golden captures passed ==\n', pass, numel(files));
if pass ~= numel(files)
  error('Golden capture verification failed (%d/%d)', pass, numel(files));
end
