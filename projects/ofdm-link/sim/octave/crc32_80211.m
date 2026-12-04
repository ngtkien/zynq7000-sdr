function crc = crc32_80211(bytes)
%CRC32_80211 Reflected IEEE 802.3 / 802.11 FCS (polynomial 0xEDB88320).
% Input: uint8 or double vector of bytes (0..255). Returns uint32 FCS.
% Matches zlib.crc32() and on-air little-endian last 4 PSDU bytes.
crc = uint32(hex2dec('FFFFFFFF'));
poly = uint32(hex2dec('EDB88320'));
for k = 1:numel(bytes)
  b = uint32(mod(double(bytes(k)), 256));
  crc = bitxor(crc, b);
  for bit = 1:8
    if bitand(crc, uint32(1))
      crc = bitxor(bitshift(crc, -1), poly);
    else
      crc = bitshift(crc, -1);
    end
  end
end
crc = bitxor(crc, uint32(hex2dec('FFFFFFFF')));
end
