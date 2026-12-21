"""Encode a real video packet for xsim and verify the final two DAC lanes."""
from pathlib import Path
import sys
import zlib

import numpy as np

demo = Path(__file__).resolve().parents[3] / 'ofdm-link' / 'rf-demos'
sys.path[:0] = [str(demo / 'ofdm-mimo'), str(demo / 'ofdm-ota')]
import ofdm_mimo_host as mimo
import sweep_video_link as sim


def prepare():
    ts = sim.encode(sim.video.DEFAULT_VIDEO, 1)[:sim.CAP]
    packet = sim.video.packetize_ts_block(ts, 1, 0)[0]
    psdu = packet + zlib.crc32(packet).to_bytes(4, 'little')
    if len(psdu) != 1152:
        raise ValueError('Expected 1152-byte video PSDU')
    np.savetxt('video.mem', np.frombuffer(psdu, '<u4'), fmt='%08x')


def check():
    expected = np.loadtxt('video.mem', dtype='<u4', converters={0: lambda x: int(x, 16)}).tobytes()
    iq = np.loadtxt('dac.txt').reshape(2, 31376, 4)
    for mode, samples in zip(('bypass', 'polar'), iq):
        a, b = (samples[:, ::2] + 1j * samples[:, 1::2]).T
        for branch, left, right in [('both', a, b), ('TX1', a, 0*b), ('TX2', 0*a, b)]:
            result = mimo.decode_2x2_alamouti(left, right, 192, track_phase=True)
            if not (result and result['service_ok'] and result['fcs_ok'] and
                    result['psdu'] == expected and result['rate'] == 6):
                raise RuntimeError(f'{mode} {branch} video packet failed')
            print(f"PASS: {mode} {branch} exact video PSDU, EVM {result['evm_db']:.2f} dB")


if __name__ == '__main__':
    if sys.argv[1:] == ['--prepare']:
        prepare()
    else:
        check()
