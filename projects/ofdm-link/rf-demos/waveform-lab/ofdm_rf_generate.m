function ofdm_rf_generate(outfile, payload_file, mbps, rf_fs, repeats, gap_s)
%OFDM_RF_GENERATE Write a repeated time-scaled 802.11a/g OFDM test waveform as cf32.
% The validated transmitter produces a sequence of complex baseband samples.  In
% this bench waveform those same sample indexes are played at rf_fs rather than
% 20 MSPS, which time-scales the occupied bandwidth into the PlutoSky RF span.

script_dir = fileparts(mfilename('fullpath'));
addpath(fullfile(script_dir, '..', '..', 'sim', 'octave'));

fd = fopen(payload_file, 'rb');
if fd < 0, error('cannot open payload file'); end
payload = fread(fd, Inf, 'uint8').';
fclose(fd);

[wave, info] = ofdm_tx(payload, mbps);
peak = max(abs(wave));
if peak > 0
  wave = wave / peak * 0.20;
end
gap = zeros(1, round(gap_s * rf_fs));
one = [wave, gap];
bb = repmat(one, 1, repeats);
lead = zeros(1, round(0.05 * rf_fs));
trail = zeros(1, round(0.05 * rf_fs));
bb = [lead, bb, trail];

fd = fopen(outfile, 'wb');
if fd < 0, error('cannot open output file'); end
interleaved = zeros(1, 2 * numel(bb), 'single');
interleaved(1:2:end) = single(real(bb));
interleaved(2:2:end) = single(imag(bb));
fwrite(fd, interleaved, 'float32');
fclose(fd);

metafile = [outfile '.meta'];
fd = fopen(metafile, 'w');
fprintf(fd, 'mbps=%g\nrf_fs=%g\npayload_bytes=%d\nbase_samples=%d\none_samples=%d\ntotal_samples=%d\nrepeats=%d\ngap_s=%.9f\n', ...
  mbps, rf_fs, numel(payload), numel(wave), numel(one), numel(bb), repeats, gap_s);
fclose(fd);
end
