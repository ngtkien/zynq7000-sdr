#!/usr/bin/env python3
"""External TX decode test: feed Octave ofdm_tx() waveforms through sim/refdec.

Generates IEEE 802.11a/g baseband waveforms via Octave ofdm_tx() across all
8 rates (6..54 Mbps) with randomized high-byte payloads (bytes >= 128),
IEEE 802.11 FCS, random scrambler seeds (including default random and explicit
non-trivial seeds), >127 pilot symbols on 6 Mbps, and random leading/trailing
padding, then decodes them independently with sim/refdec (validate_frames.py).

Also checks whether upstream thirdparty/open-sdr/openofdm/scripts/decode.py
is runnable in this environment (Python 2 + wltrace); if not, logs the skip
explicitly and relies on sim/refdec. Exits non-zero on any mismatch.
"""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

THIS_DIR = Path(__file__).resolve().parent
OCTAVE_DIR = THIS_DIR.parent / 'octave'
REPO_ROOT = THIS_DIR.parents[3]
sys.path.insert(0, str(THIS_DIR))

from validate_frames import decode_full_frame, find_packets


def run_octave_tx(out_dir: Path) -> list[dict]:
    meta_json = out_dir / 'cases.json'
    oct_script = f"""
addpath('{OCTAVE_DIR}');
rng(20261205);
rates = [6, 9, 12, 18, 24, 36, 48, 54];
fh = fopen('{meta_json}', 'w');
fprintf(fh, '[');
for idx = 1:numel(rates)
  r = rates(idx);
  if r == 6
    n_body = 400;   % >127 pilot symbols
  else
    n_body = 70 + idx * 11;
  end
  body = uint8(randi([0, 255], 1, n_body));
  body(1:16) = uint8(randi([128, 255], 1, 16));
  fcs = crc32_80211(body);
  psdu = [body, uint8(mod(floor(double(fcs) ./ [1, 256, 65536, 16777216]), 256))];

  if mod(idx, 2) == 1
    [wf, info] = ofdm_tx(psdu, r);  % default random seed
  else
    seed_int = randi([2, 126]);
    [wf, info] = ofdm_tx(psdu, r, seed_int);
  end

  pre = randi([60, 220]);
  post = randi([40, 100]);
  wp = [zeros(1, pre), wf, zeros(1, post)];
  pk = max(max(abs(real(wp))), max(abs(imag(wp))));
  scale = 16000.0 / pk;
  iq_i = round(real(wp) * scale);
  iq_q = round(imag(wp) * scale);
  inter = zeros(1, 2 * numel(wp), 'int16');
  inter(1:2:end) = int16(iq_i);
  inter(2:2:end) = int16(iq_q);

  iq_path = fullfile('{out_dir}', sprintf('tx_%dm.dat', r));
  psdu_path = fullfile('{out_dir}', sprintf('tx_%dm.psdu', r));
  f1 = fopen(iq_path, 'wb'); fwrite(f1, inter, 'int16'); fclose(f1);
  f2 = fopen(psdu_path, 'wb'); fwrite(f2, psdu, 'uint8'); fclose(f2);

  if idx > 1, fprintf(fh, ','); end
  fprintf(fh, '{{"rate":%d,"iq":"%s","psdu":"%s","nsym":%d,"seed":"%s"}}', ...
          r, iq_path, psdu_path, info.ndata_sym, sprintf('%d', info.scrambler_seed));
end
fprintf(fh, ']\\n');
fclose(fh);
"""
    cmd = ['flatpak', 'run', f'--filesystem={out_dir}', 'org.octave.Octave',
           '--no-gui', '--quiet', '--eval', oct_script]
    res = subprocess.run(cmd, cwd=str(OCTAVE_DIR), capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f'Octave ofdm_tx failed (rc={res.returncode}):\n{res.stderr}\n{res.stdout}')
    return json.loads(meta_json.read_text())


def check_openofdm_decode_py() -> str:
    decode_py = REPO_ROOT / 'thirdparty' / 'open-sdr' / 'openofdm' / 'scripts' / 'decode.py'
    if not decode_py.is_file():
        return 'not present'
    py2 = shutil.which('python2')
    if not py2:
        return 'python2 not installed (upstream decode.py uses Python 2 + wltrace)'
    chk = subprocess.run([py2, '-c', 'import wltrace'], capture_output=True, text=True)
    if chk.returncode != 0:
        return 'wltrace module not installed for python2'
    return 'available'


def main() -> int:
    if not shutil.which('flatpak'):
        print('ERROR: flatpak is required to invoke Octave', file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix='ofdm_tx_ext_') as tmp:
        tmp_dir = Path(tmp)
        cases = run_octave_tx(tmp_dir)
        if len(cases) != 8:
            print(f'ERROR: expected 8 rates, got {len(cases)}', file=sys.stderr)
            return 1

        seeds = {c['seed'] for c in cases}
        if len(seeds) < 2:
            print(f'ERROR: scrambler seeds did not vary: {seeds}', file=sys.stderr)
            return 1

        failures = 0
        for c in cases:
            rate = int(c['rate'])
            expected_psdu = Path(c['psdu']).read_bytes()
            raw = np.fromfile(c['iq'], dtype='<i2').astype(float)
            iq = raw[0::2] + 1j * raw[1::2]
            starts = find_packets(iq)
            if not starts:
                print(f'rate={rate:2d} Mbps: FAIL (no LTS twin-peak packet found)')
                failures += 1
                continue
            dec = decode_full_frame(iq, starts[0][0])
            ok = (
                dec is not None
                and dec.get('rate') == rate
                and dec.get('service_ok') is True
                and dec.get('fcs_ok') is True
                and dec.get('psdu') == expected_psdu
            )
            status = 'PASS' if ok else 'FAIL'
            print(
                f'rate={rate:2d} Mbps nsym={c["nsym"]:3d} seed={c["seed"]} '
                f'len={len(expected_psdu):3d} service_ok={dec.get("service_ok") if dec else None} '
                f'fcs_ok={dec.get("fcs_ok") if dec else None}: {status}'
            )
            if not ok:
                failures += 1

        openofdm_status = check_openofdm_decode_py()
        print(f'openofdm scripts/decode.py status: {openofdm_status}')

        if failures:
            print(f'FAILED: {failures}/{len(cases)} rates failed external refdec decode', file=sys.stderr)
            return 1

    print(f'== {len(cases)}/{len(cases)} ofdm_tx rates verified via external sim/refdec ==')
    return 0


if __name__ == '__main__':
    sys.exit(main())
