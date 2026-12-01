function crc = crc16_ccitt(bytes)
crc = 65535;
for k = 1:numel(bytes)
  crc = bitxor(crc, bitshift(double(bytes(k)), 8));
  for b = 1:8
    if bitand(crc, 32768)
      crc = bitxor(bitshift(crc, 1), 4129);
    else
      crc = bitshift(crc, 1);
    end
    crc = bitand(crc, 65535);
  end
end
end
