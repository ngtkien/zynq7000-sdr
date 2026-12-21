"""Offline loss, timing and acceptance tests for the two-board field runner."""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ofdm_long_range_video as lr
import run_long_range_field as field


def packets(seq, session=1):
    return lr.packetize_ts_block(b'\x47' + bytes(187), session, seq)


def deliver(rx, group):
    result = []
    for pkt in group:
        block = rx.feed(pkt)
        if block is not None:
            result.append(block[0])
        result.extend(seq for seq, _ in rx.drain())
    return result


class TestBlockAccounting(unittest.TestCase):
    def test_whole_missing_group_and_four_erasures(self):
        rx = lr.OlrvBlockAssembler(reorder_s=0)
        self.assertEqual(deliver(rx, packets(0)), [0])
        self.assertEqual(deliver(rx, packets(2)), [2])
        self.assertEqual(deliver(rx, packets(3)[4:]), [])
        self.assertEqual(deliver(rx, packets(4)), [4])
        self.assertEqual((rx.blocks_ok, rx.blocks_missing, rx.blocks_dropped), (3, 1, 2))

    def test_late_parity_releases_two_blocks_in_order(self):
        rx = lr.OlrvBlockAssembler(reorder_s=5)
        self.assertEqual(deliver(rx, packets(0)[:5] + packets(1)), [])
        self.assertEqual(deliver(rx, packets(0)[6:]), [0, 1])
        self.assertEqual((rx.blocks_dropped, rx.blocks_fec_recovered), (0, 1))

    def test_timeout_without_more_packets(self):
        rx = lr.OlrvBlockAssembler()
        with mock.patch.object(lr.time, 'monotonic', return_value=3):
            self.assertEqual(deliver(rx, packets(0) + packets(2)), [0])
        with mock.patch.object(lr.time, 'monotonic', return_value=3.2):
            self.assertEqual([seq for seq, _ in rx.drain()], [2])
            self.assertEqual(deliver(rx, packets(1)), [])
        self.assertEqual(rx.blocks_dropped, 1)

    def test_crc_failure_is_not_counted_twice(self):
        rx = lr.OlrvBlockAssembler()
        data = packets(0)
        data[0] = data[0][:-1] + b'\x01'
        self.assertEqual(deliver(rx, data + packets(1)), [1])
        self.assertEqual((rx.blocks_crc_err, rx.blocks_dropped), (1, 0))

    def test_late_join_restart_and_shutdown(self):
        rx = lr.OlrvBlockAssembler()
        self.assertEqual(deliver(rx, packets(100) + packets(101)[:2]), [100])
        self.assertEqual(deliver(rx, packets(0, 2) + packets(101) + packets(1, 2)), [0, 1])
        self.assertEqual((rx.partial_tail, rx.blocks_dropped), (1, 0))
        both = lr.OlrvBlockAssembler(expect_start=True)
        deliver(both, packets(1) + packets(2)[:3])
        both.drain(final=True, expected=2)
        self.assertEqual((both.blocks_missing, both.blocks_dropped, both.partial_tail), (1, 1, 1))
        rx = lr.OlrvBlockAssembler(expect_start=True)
        deliver(rx, packets(0) + packets(1)[:5])
        rx.drain(final=True, expected=3)
        self.assertEqual((rx.blocks_missing, rx.blocks_dropped), (1, 2))


class TestFieldVerdict(unittest.TestCase):
    def setUp(self):
        self.args = field.build_parser().parse_args([])
        self.metrics = dict(hw_live=dict(fcs_ok_cnt=18, fcs_bad_cnt=0),
                            hw_rx_daemon=dict(fcs_ok_cnt=18),
                            hw_tx_daemon=dict(tx_phy_en_on_exit=False, tx_busy=False, packets_tx=18),
                            rx_frames_decoded=100, rx_fps_avg=10, max_rx_gap_s=0.1,
                            max_frame_gap_s=0.2, tx_packets=18, tx_complete_blocks=2,
                            fec=dict(blocks_ok=2))

    def verdict(self, **changes):
        return field.evaluate(dict(self.metrics, **changes), [dict(lts_locked=True)],
                              self.args, {})['verdict']

    def test_no_false_pass(self):
        self.assertEqual(self.verdict(), 'PASS')
        for changes in [dict(max_rx_gap_s=3), dict(max_frame_gap_s=3),
                        dict(tx_send_errors=1), dict(tx_complete_blocks=3),
                        dict(cleanup_errors=['shutdown failed']), dict(hw_tx_daemon={}),
                        dict(fec=dict(blocks_ok=2, blocks_dropped=1)),
                        dict(fec=dict(blocks_ok=2, blocks_crc_err=1))]:
            with self.subTest(changes=changes):
                self.assertNotEqual(self.verdict(**changes), 'PASS')

    def test_airtime_and_bitrate(self):
        self.assertAlmostEqual(lr.compute_link_metrics(6, 2_500_000)['frame_air_ms'], 12.48)
        self.assertEqual(lr.auto_bitrate_kbps(6, 2_500_000, 350), 275)
        self.assertEqual(lr.auto_bitrate_kbps(12, 2_500_000, 350), 350)

    def test_bpsk_group_pacing(self):
        eng = lr.LongRangeVideoEngine(hw_setup=False, codec='h265', sample_rate=2_500_000, rate_mbps=6)
        self.assertEqual(eng.bitrate_kbps, 275)
        self.assertAlmostEqual(eng.link_metrics['ts_ceiling_kbps'], 419.18, places=2)
        self.assertGreater(eng.flush_s, eng.pkt_gap_s * 9)
        with self.assertRaises(ValueError):
            lr.LongRangeVideoEngine(hw_setup=False, k_chunks=0, m_parity=0)

    def test_m1_conducted_preset(self):
        args = field.build_parser().parse_args(['--m1-bench'])
        plan = field.m1_plan(args)
        self.assertEqual((args.freq, args.rate, args.sample_rate), (920e6, 6, 2500000))
        self.assertEqual((plan['pad_db'], args.tx_atten, args.rx_gain), (30, 70, 55))
        self.assertIsNone(args.distance_m)
        self.assertNotIn('fspl_db', plan)
        self.args = args
        self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=600), 'PASS')
        self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=599), 'FAIL')
        self.assertNotEqual(self.verdict(rx_fps_avg=14.5, duration_s=600, max_frame_gap_s=.5), 'PASS')

    def test_m1_attenuation(self):
        args = field.build_parser().parse_args(['--m1-bench', '--tx-atten', '80'])
        self.assertEqual(field.m1_plan(args)['tx_atten_db'], 80)
        for value in (69, 90, float('nan')):
            args.tx_atten = value
            with self.assertRaises(SystemExit):
                field.m1_plan(args)

    def test_m1_stops_before_radio_setup(self):
        with mock.patch.object(lr, 'LongRangeVideoEngine') as engine, \
                mock.patch('m1_bench.check_boards', return_value=['duplicate MAC']) as check:
            with self.assertRaisesRegex(SystemExit, 'physical'):
                field.main(['--m1-bench', '--video', __file__])
            check.assert_not_called()
            with self.assertRaisesRegex(SystemExit, 'duplicate MAC'):
                field.main(['--m1-bench', '--confirm-30db-pad', '--video', __file__])
            engine.assert_not_called()

    def test_m1_alamouti_preset_and_status_checks(self):
        args = field.build_parser().parse_args(['--m1-alamouti'])
        plan = field.m1_alamouti_plan(args)
        self.assertEqual((args.freq, args.rate, args.sample_rate, args.mimo_mode), (920e6, 6, 2500000, 'alamouti'))
        self.assertEqual((plan['tx_atten_pair_db'], args.rx_gain, args.duration), ((70.0, 81.0), 55.0, 600.0))
        self.assertTrue(args.no_auto_load)
        self.args = args
        good_tx = dict(tx_phy_en_on_exit=False, tx_busy=False, packets_tx=18, tx_status_raw='0x00120000')
        self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=600, hw_tx_daemon=good_tx), 'PASS')
        self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=599, hw_tx_daemon=good_tx), 'FAIL')
        for bad_st in ('0x00120004', '0x00120008', None):
            bad_tx = dict(good_tx, tx_status_raw=bad_st)
            self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=600, hw_tx_daemon=bad_tx), 'FAIL')

    def test_m1_alamouti_short_run_and_branch_guard(self):
        args = field.build_parser().parse_args(['--m1-alamouti', '--duration', '20', '--tx-branch', 'tx0'])
        plan = field.m1_alamouti_plan(args)
        self.assertEqual(plan['tx_atten_pair_db'], (70.0, 89.75))
        self.args = args
        good_tx = dict(tx_phy_en_on_exit=False, tx_busy=False, packets_tx=18, tx_status_raw='0x00120000')
        self.assertEqual(self.verdict(rx_fps_avg=14.5, duration_s=20, hw_tx_daemon=good_tx), 'PASS')
        with self.assertRaises(ValueError):
            lr.LongRangeHwController(
                tx_ip='192.168.5.201', rx_ip='192.168.5.200', sample_rate=2500000,
                freq_hz=920e6, rate_mbps=6, tx_atten_db=70.0, mimo_mode='alamouti',
                auto_load_bitstream=False, polar_clip_thresh=0x8000,
            )
        with self.assertRaises(ValueError):
            lr.LongRangeHwController(
                tx_ip='192.168.5.201', rx_ip='192.168.5.200', sample_rate=2500000,
                freq_hz=920e6, rate_mbps=6, tx_atten_db=70.0, mimo_mode='alamouti',
                auto_load_bitstream=False, tx_branch='bad',
            )

    def test_invalid_plan_never_starts_hardware(self):
        with mock.patch.object(lr, 'LongRangeVideoEngine') as engine:
            with self.assertRaisesRegex(SystemExit, 'exceeds'):
                field.main(['--tx-atten', '0'])
            with self.assertRaisesRegex(SystemExit, 'Missing video'):
                field.main(['--video', '/missing/video.mp4'])
            engine.assert_not_called()

    def test_stop_failure_returns_nonzero(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(lr, 'LongRangeVideoEngine') as engine, \
                mock.patch.object(field, 'make_plot', return_value=False):
            eng = engine.return_value
            eng.stop_ev.is_set.return_value = True
            eng.stop.side_effect = RuntimeError('simulated failure')
            eng.snapshot_metrics.return_value = self.metrics
            eng.decoder.frames_decoded = 0
            rc = field.main(['--out-dir', tmp, '--quiet', '--min-lts-locked', '0',
                             '--video', __file__])
            self.assertNotEqual(rc, 0)
            self.assertIn('engine stop failed', (Path(tmp) / 'summary.json').read_text())
