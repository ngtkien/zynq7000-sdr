function gen_tx_alamouti(path)
  % PSDU includes its FCS. Use asymmetric bytes, varying seeds, odd and
  % even DATA lengths, and a full video packet crossing pilot wraparound.
  rates = [6, 9, 12, 18, 24, 36, 48, 54, 6];
  codes = [11,15,10,14,9,13,8,12,11];
  sizes = [96,97,108,111,144,151,170,180,1152];
  fid = fopen(path, 'w');
  for k = 1:numel(rates)
    n = sizes(k);
    body = uint8(mod((0:n-5) * 37 + 13*k, 256));
    crc = double(crc32_80211(body));
    psdu = [body, uint8(mod(floor(crc ./ 256.^(0:3)),256))];
    seed = 7*k+3;
    tx = ofdm_mimo_2x2('tx_2x2', psdu, rates(k), seed, struct('tx_power_norm',false));
    fprintf(fid, '%d %d %d %d\n', n, codes(k), seed, columns(tx));
    padded = [double(psdu), zeros(1,mod(-n,4))];
    fprintf(fid, '%08x\n', [1 256 65536 16777216] * reshape(padded,4,[]));
    iq = [real(tx(1,:)); imag(tx(1,:)); real(tx(2,:)); imag(tx(2,:))];
    fprintf(fid, '%d %d %d %d\n', min(2047,max(-2047,round(4096*iq))));
  end
  fclose(fid);
end
