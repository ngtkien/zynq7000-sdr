clear; addpath('.');
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
% start positions from python LTS-pair scan
cases = {
  'dot11a_6mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat',  4282, 6;
  'dot11a_9mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat',  20014, 9;
  'dot11a_12mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 2470, 12;
  'dot11a_18mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 19722, 18;
  'dot11a_24mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 20708, 24;
  'dot11a_36mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 12644, 36;
  'dot11a_48mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 11480, 48;
};
for c = 1:size(cases,1)
  iq = load_capture(fullfile(d, cases{c,1}));
  start = cases{c,2};
  expect_rate = cases{c,3};
  bestok = 0; bestinfo = struct();
  % try small timing scan +-2 around given start
  for delta = -2:2
    seg = iq(start+delta:end);
    [psdu, info] = ofdm_rx(seg);
    if isfield(info,'ok') && info.ok && isfield(info,'mbps') && info.mbps == expect_rate && info.parity_ok
      bestok = 1; bestinfo = info; bestpsdu = psdu; bestdelta = delta;
      break;
    end
  end
  if bestok
    fprintf('rate %2d: PASS len=%d delta=%d first=[%02x %02x %02x %02x]\n', expect_rate, bestinfo.nbytes, bestdelta, bestpsdu(1), bestpsdu(2), bestpsdu(3), bestpsdu(4));
  else
    fprintf('rate %2d: FAIL\n', expect_rate);
  end
end
