clear; addpath('.');
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
cap = fullfile(d, 'dot11a_12mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat');
iq = load_capture(cap);
seg = iq(19050:end);   % lead-in before packet at 19249
[psdu, info] = ofdm_rx(seg);
fprintf('ok=%d ', isfield(info,'ok') && info.ok);
if isfield(info,'err'), fprintf('err=[%s] ', info.err); end
if isfield(info,'mbps'), fprintf('mbps=%d nbytes=%d parity=%d\n', info.mbps, info.nbytes, info.parity_ok); end
if ~isempty(psdu) && numel(psdu) >= 24
  fprintf('psdu[1:32]: %s\n', sprintf('%02x ', psdu(1:32)));
  fprintf('as ascii: [%s]\n', char(psdu(1:min(60,numel(psdu)))));
  % ground truth MACs from filename: e4:90:7e:15:2a:16 and e8:de:27:90:6e:42
  m1 = [228 144 126 21 42 22]; m2 = [232 222 39 144 110 66];
  p = double(psdu);
  hit1 = []; hit2 = [];
  for k = 1:numel(p)-5
    if isequal(p(k:k+5), m1), hit1 = [hit1 k]; end
    if isequal(p(k:k+5), m2), hit2 = [hit2 k]; end
  end
  fprintf('MAC e4:90:7e:15:2a:16 at byte offsets: %s\n', mat2str(hit1));
  fprintf('MAC e8:de:27:90:6e:42 at byte offsets: %s\n', mat2str(hit2));
end
