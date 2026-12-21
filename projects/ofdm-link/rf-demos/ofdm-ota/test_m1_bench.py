"""Offline checks for M1 bench readiness and video acceptance."""
import unittest
from unittest.mock import patch
from pathlib import Path
from types import SimpleNamespace

import m1_bench


class BenchChecks(unittest.TestCase):
    def check(self, same_mac=False, changed_key=False):
        tx, rx = '192.0.2.1', '192.0.2.2'
        lines = ['IP address HW type Flags HW address Mask Device']
        for i, ip in enumerate((tx, rx)):
            lines.append(f'{ip} 0x1 0x2 02:00:00:00:00:0{0 if same_mac else i} * eth0')

        def fake_run(cmd, **kwargs):
            ip = cmd[2] if cmd[0] == 'ssh-keygen' else cmd[-1]
            key = 'new' if changed_key and ip == tx and cmd[0] == 'ssh-keyscan' else ip
            return SimpleNamespace(stdout=f'{ip} ssh-ed25519 {key}\n')

        with patch.object(m1_bench.subprocess, 'run', side_effect=fake_run), \
                patch.object(Path, 'read_text', return_value='\n'.join(lines)):
            return m1_bench.check_boards(tx, rx, Path('mock-pins'))

    def test_network(self):
        self.assertEqual(self.check(), [])
        self.assertIn('Duplicate MAC', self.check(same_mac=True)[0])
        self.assertIn('host key changed', self.check(changed_key=True)[0])
        self.assertTrue(m1_bench.check_boards('ip:192.0.2.1', '192.0.2.1', None))

    def test_ten_minute_thresholds(self):
        stats = dict(simulated=True, freq_hz=920e6, codec='h265', bitrate_kbps=275,
                     mimo_mode='siso', modulation='BPSK', target_fps=15, width=1280, height=720,
                     k_chunks=6, m_parity=3, link_metrics=dict(sample_rate_hz=2500000),
                     duration_s=600, rx_frames_decoded=8400, max_frame_gap_s=.49,
                     tx_complete_blocks=3900, tx_send_errors=0,
                     fec=dict(blocks_ok=3900, blocks_dropped=0, blocks_crc_err=0))
        self.assertEqual(m1_bench.score(stats), [])
        for key, value in [('freq_hz', 2450e6), ('duration_s', 599), ('max_frame_gap_s', .5),
                           ('rx_frames_decoded', 8399), ('tx_complete_blocks', 3901),
                           ('tx_send_errors', 1), ('fec', dict(stats['fec'], blocks_dropped=1))]:
            with self.subTest(key=key):
                self.assertTrue(m1_bench.score(dict(stats, **{key: value})))
        with self.assertRaises(ValueError):
            m1_bench.score(dict(stats, simulated=False))
