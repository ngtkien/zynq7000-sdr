"""Check training detection with a failed diagonal path."""
import sys
import unittest
from pathlib import Path

import numpy as np

import replay_video_channel as replay

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'ofdm-mimo'))
import ofdm_mimo_host as mimo


class BranchLoss(unittest.TestCase):
    def test_one_branch_suffices(self):
        pkt = bytes(range(256)) * 4
        for fade in ((60, 0), (0, 60), (60, 60)):
            with self.subTest(fade=fade):
                result = replay.alamouti_packet(mimo, pkt, 6, 1, np.random.default_rng(201),
                                                9, 276, 2500000, fade)
                if min(fade) == 60:
                    self.assertIsNone(result)
                else:
                    self.assertTrue(result and result['fcs_ok'] and result['service_ok'])
                    self.assertEqual(result['payload'], pkt)
