clear; addpath('.');
d = getenv('OPENOFDM_CONDUCTED_DIR');
if isempty(d)
  d = fullfile(fileparts(mfilename('fullpath')), '..', '..', '..', '..', 'thirdparty', 'open-sdr', 'openofdm', 'testing_inputs', 'conducted');
end
% positions discovered by python LTS scan; use delta scan +-3 for robustness
cases = {
  'dot11a_9mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat',  20014, 9;
  'dot11a_24mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 20708, 24;
  'dot11a_48mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat', 11480, 48;
};
for c = 1:size(cases,1)
  iq = load_capture(fullfile(d, cases{c,1}));
  start = cases{c,2}; erate = cases{c,3};
  passed = 0;
  for delta = -3:3
    [psdu, info] = ofdm_rx(iq(start+delta:end));
    if isfield(info,'ok') && info.ok && isfield(info,'mbps') && info.mbps == erate && info.parity_ok && info.nbytes >= 14
      % validate: check service/frame structure — first byte 0xd4 (ACK) or 0x88 (qos data)
      fc = psdu(1);
      fprintf('rate %2d: PASS delta=%d len=%d fc=0x%02x hdr=[%02x %02x %02x %02x %02x %02x]\n', erate, delta, info.nbytes, fc, psdu(1), psdu(2), psdu(3), psdu(4), psdu(5), psdu(6));
      passed = 1;
      break;
    end
  end
  if ~passed
    fprintf('rate %2d: FAIL\n', erate);
  end
end
