function iq = load_capture(path)
%LOAD_CAPTURE read openofdm .dat capture: little-endian int16 interleaved I/Q.
fh = fopen(path, 'rb');
raw = fread(fh, Inf, 'int16');
fclose(fh);
i = raw(1:2:end); q = raw(2:2:end);
iq = double(i).' + 1i*double(q).';
end
