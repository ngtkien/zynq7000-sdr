%TEST_GOLDEN_ALL_CAPTURES  Consolidated golden capture verification (802.11a & 802.11n L-SIG).
% Replaces legacy test_golden_{11a_scan,12mbps,rates_matrix,spotcheck}.m.
% Scans every *.dat capture in thirdparty/open-sdr/openofdm/testing_inputs/conducted/
% using LTS twin-peak detection (no /tmp files written):
%   - dot11a_*.dat: verifies service_ok, IEEE 802.11 FCS, rate match, and MACs
%   - dot11n_*.dat: verifies legacy L-STF/L-LTF/L-SIG preamble & header checks
% Exits non-zero if any capture fails.
clear; addpath('.');

d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', ...
               'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
files = dir(fullfile(d, '*.dat'));
if isempty(files)
  error('No *.dat golden captures found in %s', d);
end

[~, ltf] = preamble80211();
lts64 = ltf(33:96);
ltf_norm = norm(lts64);

% Expected MAC addresses encoded in conducted capture filenames:
mac_rx = [228 144 126 21 42 22];  % e4:90:7e:15:2a:16
mac_tx = [232 222 39 144 110 66]; % e8:de:27:90:6e:42

pass = 0;
for f = 1:numel(files)
  fname = files(f).name;
  is_11a = strncmp(fname, 'dot11a_', 7);
  tok = regexp(fname, '(\d+(?:\.\d+)?)mbps', 'tokens');
  expect_rate = 0;
  if ~isempty(tok)
    expect_rate = str2double(tok{1}{1});
  end

  iq = load_capture(fullfile(d, fname));
  N = numel(iq);
  ep = [0, cumsum(abs(iq).^2)];
  xc_raw = conv(iq, fliplr(conj(lts64)), 'valid');
  seg_pow = ep(65:N+1) - ep(1:N-63);
  xc = abs(xc_raw) ./ (sqrt(max(seg_pow, 0)) * ltf_norm + 1e-12);

  cand_starts = [];
  cand_scores = [];
  for k = 2:(numel(xc) - 65)
    if xc(k) > 0.5 && xc(k) >= xc(k-1) && xc(k) >= xc(k+1) && xc(k+64) > 0.5
      st = k - 32 - 160;
      if st >= 1
        cand_starts(end+1) = st; %#ok<AGROW>
        cand_scores(end+1) = xc(k) + xc(k+64); %#ok<AGROW>
      end
    end
  end
  [~, order] = sort(cand_scores, 'descend');
  cand_starts = cand_starts(order);

  ok = false;
  detail = 'no valid packet';
  for idx = 1:min(16, numel(cand_starts))
    st = cand_starts(idx);
    [psdu, info] = ofdm_rx(iq(st:end));
    if is_11a
      if isfield(info, 'ok') && info.ok && isfield(info, 'service_ok') && info.service_ok && numel(psdu) >= 14
        crc_calc = crc32_80211(psdu(1:end-4));
        b = double(psdu(end-3:end));
        crc_rx = uint32(b(1)) + uint32(b(2))*uint32(256) + ...
                 uint32(b(3))*uint32(65536) + uint32(b(4))*uint32(16777216);
        p_u8 = double(psdu);
        has_rx_mac = false;
        for m = 1:(numel(p_u8) - 5)
          if isequal(p_u8(m:m+5), mac_rx), has_rx_mac = true; break; end
        end
        has_tx_mac = true;
        if info.nbytes >= 24 && p_u8(1) == hex2dec('88')
          has_tx_mac = false;
          for m = 1:(numel(p_u8) - 5)
            if isequal(p_u8(m:m+5), mac_tx), has_tx_mac = true; break; end
          end
        end
        if crc_calc == crc_rx && info.mbps == expect_rate && has_rx_mac && has_tx_mac
          ok = true;
          detail = sprintf('11a rate=%2d len=%3d fc=0x%02x fcs=1 mac=1', info.mbps, info.nbytes, p_u8(1));
          break;
        end
      end
    else
      % 802.11n capture: verify legacy L-SIG preamble decodes cleanly
      if isfield(info, 'ok') && info.ok
        ok = true;
        detail = sprintf('11n lsig rate=%2d len=%4d', info.mbps, info.nbytes);
        break;
      end
    end
  end

  if ok, pass = pass + 1; end
  short_name = regexprep(fname, '_(?:qos|98).*$', '');
  fprintf('%-18s %s: %s\n', short_name, detail, tern(ok));
end

fprintf('\n== %d/%d conducted captures passed ==\n', pass, numel(files));
if pass ~= numel(files)
  error('test_golden_all_captures failed (%d/%d)', pass, numel(files));
end
