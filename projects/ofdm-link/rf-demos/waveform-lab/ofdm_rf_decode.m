function ofdm_rf_decode(capture_file, outdir, rf_fs)
%OFDM_RF_DECODE Decode a cf32 capture containing a time-scaled 802.11a/g waveform.

script_dir = fileparts(mfilename('fullpath'));
addpath(script_dir);
addpath(fullfile(script_dir, '..', '..', 'sim', 'octave'));
mkdir(outdir);

fd = fopen(capture_file, 'rb');
if fd < 0, error('cannot open capture file'); end
v = fread(fd, Inf, 'float32');
fclose(fd);
n = floor(numel(v) / 2);
rx = double(v(1:2:2*n)).' + 1i * double(v(2:2:2*n)).';

[psdu, info] = ofdm_rx_scaled(rx, rf_fs);
info.capture_samples = n;
info.decoded_text = char(psdu);

fd = fopen(fullfile(outdir, 'payload.bin'), 'wb');
if fd >= 0
  fwrite(fd, uint8(psdu), 'uint8');
  fclose(fd);
end
fd = fopen(fullfile(outdir, 'payload.txt'), 'w');
if fd >= 0
  fprintf(fd, '%s', char(psdu));
  fclose(fd);
end
fd = fopen(fullfile(outdir, 'info.txt'), 'w');
names = fieldnames(info);
for k = 1:numel(names)
  val = info.(names{k});
  if isnumeric(val) && isscalar(val)
    fprintf(fd, '%s=%g\n', names{k}, val);
  elseif islogical(val) && isscalar(val)
    fprintf(fd, '%s=%d\n', names{k}, val);
  elseif ischar(val)
    fprintf(fd, '%s=%s\n', names{k}, val);
  end
end
fclose(fd);
end
