clear; addpath('.');
ok = true;
for nbpsc = [1 2 4 6]
  bits = randi([0 1], 1, nbpsc*200);
  rt = demapper80211(mapper80211(bits, nbpsc), nbpsc);
  nd = sum(rt ~= bits);
  printf('nbpsc %d: mapper->demapper roundtrip errors = %d\n', nbpsc, nd);
  if nd ~= 0, ok = false; end
end
if ok
  printf('MAPPER ROUNDTRIP PASS\n');
else
  printf('MAPPER ROUNDTRIP FAIL (gray mapping bug — fix before continuing)\n');
  error('test_mapper failed');
end
