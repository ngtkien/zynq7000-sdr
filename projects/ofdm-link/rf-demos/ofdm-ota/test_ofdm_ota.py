#!/usr/bin/env python3
"""Offline unit, security, threading, and PHY cross-check tests for ofdm-ota."""
import io
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zlib
from pathlib import Path
from unittest import mock

import numpy as np
from PIL import Image

OTA_DIR = Path(__file__).resolve().parent
OFDM_LINK_DIR = OTA_DIR.parents[1]
REPO_ROOT = OTA_DIR.parents[3]
REFDEC_DIR = OFDM_LINK_DIR / 'sim' / 'refdec'
OCTAVE_DIR = OFDM_LINK_DIR / 'sim' / 'octave'
SCRIPTS_DIR = OFDM_LINK_DIR / 'scripts'

if str(OTA_DIR) not in sys.path:
    sys.path.insert(0, str(OTA_DIR))
if str(REFDEC_DIR) not in sys.path:
    sys.path.insert(0, str(REFDEC_DIR))

import iio_burst_link as link
import ofdm_file_transfer as ftx
import ofdm_live_video as vid
import ofdm_long_range_video as lrvid
import ofdm_phy_host as phy
import validate_frames as vf


class TestLazyLoadingAndCacheSecurity(unittest.TestCase):
    def test_import_is_lazy_and_help_works_without_gcc_or_libiio(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            env = {
                'PATH': '/bin:/usr/bin',
                'HOME': tmpdir,
                'XDG_CACHE_HOME': tmpdir,
            }
            # 1. Importing ofdm_phy_host / iio_burst_link must not compile or create cache dir
            code = (
                'import sys, ctypes.util; '
                'ctypes.util.find_library = lambda *a: None; '
                f'sys.path.insert(0, {str(OTA_DIR)!r}); '
                'import ofdm_phy_host, iio_burst_link; '
                'assert ofdm_phy_host._CLIB is None; '
                'assert iio_burst_link._IIO is None'
            )
            subprocess.check_call([sys.executable, '-c', code], env=env)
            self.assertFalse(os.path.exists(os.path.join(tmpdir, 'ofdm-ota')))

            # 2. --help on all CLI entrypoints must exit 0 even with gcc & libiio blocked
            fake_bin = Path(tmpdir) / 'nobin'
            fake_bin.mkdir()
            env_no_tools = {
                'PATH': str(fake_bin),
                'HOME': tmpdir,
                'XDG_CACHE_HOME': tmpdir,
            }
            for script in (
                'iio_burst_link.py',
                'ofdm_file_transfer.py',
                'ofdm_live_video.py',
                'ofdm_long_range_video.py',
            ):
                preload = (
                    'import runpy, sys, ctypes.util; '
                    'ctypes.util.find_library = lambda *a: None; '
                    f'sys.path.insert(0, {str(OTA_DIR)!r}); '
                    f'sys.argv = [{str(OTA_DIR / script)!r}, "--help"]; '
                    f'runpy.run_path({str(OTA_DIR / script)!r}, run_name="__main__")'
                )
                res = subprocess.run(
                    [sys.executable, '-c', preload],
                    env=env_no_tools,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn('--tx-ip', res.stdout, f'{script} --help missing --tx-ip')

    def test_cache_dir_permissions_and_hash_keyed_flags(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            xdg = Path(tmpdir) / 'xdg'
            with mock.patch.dict(os.environ, {'XDG_CACHE_HOME': str(xdg)}):
                with mock.patch.object(phy, '_CLIB', None):
                    cflags = phy._codec_cflags()
                    self.assertNotIn('-march=native', cflags)
                    lib = phy.get_clib()
                    self.assertIsNotNone(lib)
                    cache_dir = xdg / 'ofdm-ota'
                    st_dir = os.lstat(cache_dir)
                    self.assertTrue(stat.S_ISDIR(st_dir.st_mode))
                    self.assertEqual(st_dir.st_uid, os.getuid())
                    self.assertEqual(stat.S_IMODE(st_dir.st_mode), 0o700)
                    so_files = list(cache_dir.glob('ofdm_codec_c_*.so'))
                    self.assertEqual(len(so_files), 1)
                    self.assertRegex(so_files[0].name, r'^ofdm_codec_c_[0-9a-f]{16}\.so$')

                # Different flags must produce a distinct filename hash
                with mock.patch.dict(os.environ, {'XDG_CACHE_HOME': str(xdg), 'OFDM_CODEC_MARCH_NATIVE': '1'}):
                    with mock.patch.object(phy, '_CLIB', None):
                        cflags_native = phy._codec_cflags()
                        self.assertIn('-march=native', cflags_native)
                        phy.get_clib()
                        so_files2 = list((xdg / 'ofdm-ota').glob('ofdm_codec_c_*.so'))
                        self.assertEqual(len(so_files2), 2)

        # Ensure /tmp/ofdm_codec_c_<uid>.so is never used
        legacy_tmp = Path(tempfile.gettempdir()) / f'ofdm_codec_c_{os.getuid()}.so'
        self.assertFalse(legacy_tmp.exists())


class TestCCodecThreadSafetyAndHeapBuffers(unittest.TestCase):
    def test_concurrent_encode_decode_large_psdu(self):
        rng = np.random.default_rng(12345)
        payload = rng.integers(0, 256, 2000, dtype=np.uint8).tobytes()
        errors = []
        barrier = threading.Barrier(6)

        def worker(rate: int, seed: int):
            try:
                barrier.wait(timeout=5.0)
                wf, _, _, _ = phy.build_frame(payload, rate=rate, scrambler_seed=seed, with_fcs=True, pad_samples=32)
                res = phy.decode_gated_frame(wf, pre_ltf_samples=192, cfo_comp_done=True)
                assert res is not None and res['service_ok'] and res['fcs_ok'], f'decode fail rate={rate}: {res}'
                assert res['payload'] == payload, f'payload mismatch rate={rate}'
            except Exception as exc:
                errors.append(exc)

        threads = [
            threading.Thread(target=worker, args=(r, 1 + i * 17))
            for i, r in enumerate([6, 9, 12, 24, 36, 54])
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=15.0)
        self.assertEqual(errors, [])


class TestBoardRolesAndScripts(unittest.TestCase):
    def test_python_ip_defaults_match_shared_decision(self):
        self.assertEqual(link._ip_from_env('TX_IP', 'TX_URI', '192.168.5.201'), '192.168.5.201')
        with mock.patch.dict(os.environ, {'TX_URI': 'ip:192.168.5.201', 'RX_URI': 'ip:192.168.5.200'}, clear=True):
            self.assertEqual(link._ip_from_env('TX_IP', 'TX_URI', '192.168.5.201'), '192.168.5.201')
            self.assertEqual(link._ip_from_env('RX_IP', 'RX_URI', '192.168.5.200'), '192.168.5.200')
        with mock.patch.dict(os.environ, {'TX_IP': '10.0.0.2', 'RX_IP': '10.0.0.3'}, clear=True):
            self.assertEqual(link._ip_from_env('TX_IP', 'TX_URI', '192.168.5.201'), '10.0.0.2')
            self.assertEqual(link._ip_from_env('RX_IP', 'RX_URI', '192.168.5.200'), '10.0.0.3')

    def test_wrapper_scripts_source_bench_env_and_have_no_hardcoded_ips(self):
        scripts = sorted(SCRIPTS_DIR.glob('run-*.sh'))
        combined = SCRIPTS_DIR / 'run-long-range-field.sh'
        self.assertIn(combined, scripts)
        pairs = {sc.name[:-6] for sc in scripts if sc.name.endswith('-rx.sh')}
        self.assertGreaterEqual(len(pairs), 5)
        self.assertEqual({sc.name for sc in scripts if sc != combined},
                         {f'{stem}-{role}.sh' for stem in pairs for role in ('rx', 'tx')})
        for sc in scripts:
            text = sc.read_text()
            self.assertIn('bench-env.sh', text, f'{sc.name} does not source bench-env.sh')
            self.assertIn('ofdm_load_bench_env', text, f'{sc.name} does not call ofdm_load_bench_env')
            self.assertNotRegex(text, r'192\.168\.5\.20[01]', f'{sc.name} still hardcodes board IP')
            subprocess.check_call(['bash', '-n', str(sc)])


class TestSshHardening(unittest.TestCase):
    def test_ssh_options_and_quoted_askpass_cleanup(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            kh = Path(tmpdir) / 'known_hosts'
            fake_bin = Path(tmpdir) / 'bin'
            fake_bin.mkdir()
            captured = Path(tmpdir) / 'captured.txt'
            mock_ssh = fake_bin / 'ssh'
            mock_ssh.write_text(
                '#!/usr/bin/env bash\n'
                'pw="$("$SSH_ASKPASS")"\n'
                f'printf "DISPLAY=%s|ASKPASS=%s|PW=%s\\n" "${{DISPLAY-<UNSET>}}" "$SSH_ASKPASS" "$pw" > {str(captured)!r}\n'
                'echo "0x00040002"\n'
            )
            mock_ssh.chmod(0o755)

            weird_pw = "p@ss'w\"d $HOME ; echo pwned"
            clean_env = {'PATH': f'{fake_bin}:{os.environ["PATH"]}', 'HOME': tmpdir, 'OFDM_SSH_KNOWN_HOSTS': str(kh)}
            with mock.patch.dict(os.environ, clean_env, clear=True):
                csr = link.BoardCSR('192.168.5.200', password=weird_pw)
                try:
                    opts = ' '.join(csr._base_ssh_opts())
                    self.assertIn('StrictHostKeyChecking=accept-new', opts)
                    self.assertNotIn('StrictHostKeyChecking=no', opts)
                    self.assertNotIn('/dev/null', opts)
                    self.assertIn(str(kh), opts)

                    res = csr._run_with_askpass(['ssh', *csr._base_ssh_opts(), 'root@192.168.5.200', 'echo ok'])
                    self.assertEqual(res.stdout.strip(), '0x00040002')
                    line = captured.read_text().strip()
                    self.assertIn('DISPLAY=<UNSET>|', line)
                    self.assertTrue(line.endswith(f'|PW={weird_pw}'))
                    m = re.search(r'ASKPASS=([^|]+)\|', line)
                    self.assertIsNotNone(m)
                    self.assertFalse(os.path.exists(m.group(1)), 'askpass temp file was not cleaned up')
                finally:
                    csr.close()


class TestFileTransferSanitization(unittest.TestCase):
    def test_sanitize_basename_rejects_traversal_empty_nul(self):
        self.assertEqual(ftx.sanitize_basename('good_file-1.bin'), 'good_file-1.bin')
        self.assertEqual(ftx.sanitize_basename('/tmp/sub/report.png'), 'report.png')
        self.assertEqual(ftx.sanitize_basename(r'C:\dir\data.txt'), 'data.txt')
        for bad in ('', '   ', '.', '..', '../evil', 'a/../b', r'a\..\b', 'foo\x00bar', 'x..y', 'bad\nname'):
            self.assertIsNone(ftx.sanitize_basename(bad), f'Expected None for {bad!r}')

    def test_reassembler_never_writes_outside_out_dir(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            out_dir = Path(tmpdir) / 'rx'
            payload = b'HELLO_OFTA_PAYLOAD_' * 80
            digest = __import__('hashlib').sha256(payload).digest()
            reasm = ftx.FileReassembler(out_dir)
            meta = ftx.make_meta_payload(42, len(payload), 2, digest, '../../etc/passwd')
            self.assertFalse(reasm.feed_payload(meta))
            for i in range(2):
                chunk = payload[i * ftx.MAX_CHUNK:(i + 1) * ftx.MAX_CHUNK]
                done = reasm.feed_payload(ftx.make_data_payload(42, len(payload), 2, i, chunk))
                if i == 1:
                    self.assertTrue(done)
            self.assertTrue(reasm.verified)
            self.assertEqual(Path(reasm.out_path).parent, out_dir.resolve())
            self.assertEqual(Path(reasm.out_path).name, 'received.bin')
            self.assertEqual(Path(reasm.out_path).read_bytes(), payload)


class TestLiveVideoFixes(unittest.TestCase):
    def test_jpeg_size_capped_so_ovid_k_le_128(self):
        # Adversarial random-noise 720p frame at Q=95 that would otherwise exceed 128 chunks
        rng = np.random.default_rng(7)
        noise = rng.integers(0, 256, (720, 1280, 3), dtype=np.uint8)
        im = Image.fromarray(noise, mode='RGB')
        jpeg = vid.encode_capped_jpeg(im, target_quality=95)
        self.assertLessEqual(len(jpeg), vid.MAX_OVID_JPEG_BYTES)
        framed = vid.encode_jpeg_frame_payload(jpeg)
        pkts = vid.packetize_jpeg(framed, session_id=11, frame_seq=0, use_fec=True)
        reasm = vid.VideoFrameAssembler()
        out = None
        for p in pkts:
            res = reasm.feed(p)
            if res is not None:
                out = res
        self.assertIsNotNone(out)
        fseq, rx_jpeg = out
        self.assertEqual(fseq, 0)
        self.assertEqual(rx_jpeg, jpeg)
        dec_im = Image.open(io.BytesIO(rx_jpeg))
        self.assertGreater(dec_im.width, 0)

    def test_on_frame_cb_not_called_under_lock(self):
        eng = vid.OfdmVideoEngine(role='rx', on_frame_cb=lambda seq, jpg: eng.get_stats(include_dsp=True))
        # Build a valid OVID frame and feed through _rx_decode_loop via a single-item queue
        im = Image.new('RGB', (160, 90), (40, 180, 220))
        buf = io.BytesIO()
        im.save(buf, format='JPEG', quality=75)
        pkts = vid.packetize_jpeg(vid.encode_jpeg_frame_payload(buf.getvalue()), session_id=9, frame_seq=1, use_fec=False)
        got_seqs = []

        def cb(seq, _jpg):
            st = eng.get_stats(include_dsp=True)  # Would deadlock if _lock were held
            got_seqs.append((seq, st['rx_frames_ok']))

        eng.on_frame_cb = cb
        for pl in pkts:
            _, tx_i16, _, _ = phy.build_frame(pl, rate=24, with_fcs=True, pad_samples=32)
            tag = {'pre_ltf_samples': 192, 'cfo_comp_en': True, 'cfo_hz': 0.0}
            eng._rx_pkt_q.put((tag, tx_i16))

        eng.stop_ev.set()  # _rx_decode_loop drains _rx_pkt_q then exits
        t = threading.Thread(target=eng._rx_decode_loop)
        t.start()
        t.join(timeout=5.0)
        self.assertFalse(t.is_alive(), 'on_frame_cb deadlocked holding engine._lock')
        self.assertEqual(got_seqs, [(1, 1)])

    def test_partial_start_rollback_stops_rx_threads(self):
        fake_rx = mock.MagicMock()
        fake_rx.refill_once.side_effect = lambda: (time.sleep(0.02), None)[1]
        with mock.patch.object(link, 'OfdmBurstRx', return_value=fake_rx):
            with mock.patch.object(link, 'OfdmBurstTx', side_effect=RuntimeError('TX unreachable')):
                eng = vid.OfdmVideoEngine(role='both')
                with self.assertRaises(RuntimeError):
                    eng.start()
                self.assertIsNone(eng.rx)
                self.assertEqual(eng._threads, [])
                fake_rx.close.assert_called_once()

    def test_gui_offthread_start_stop_and_slot_exception_safety(self):
        os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
        from types import SimpleNamespace
        from PyQt5 import QtWidgets

        app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
        args = SimpleNamespace(
            role='rx',
            tx_ip='192.168.5.201',
            rx_ip='192.168.5.200',
            sample_rate=10_000_000,
            freq=2.45e9,
            rate=24,
            tx_atten=10.0,
            rx_gain=35.0,
            gain_mode='manual',
            video_file='',
            fps=10.0,
            quality=80,
            fec_ratio=0.16,
            no_autostart=True,
            gui_smoke_seconds=0.0,
        )

        gate = threading.Event()
        start_thread_names = []

        class FakeEngine:
            def __init__(self, **_kw):
                self.stopped = False

            def start(self):
                start_thread_names.append(threading.current_thread().name)
                gate.wait(timeout=2.0)

            def get_stats(self, include_dsp=True):
                return {
                    'elapsed_s': 0.1, 'rate_mbps': 24, 'sample_rate_hz': 10_000_000,
                    'tx_frames': 0, 'tx_packets': 0, 'tx_fps_avg': 0.0, 'tx_fps_inst': 0.0,
                    'rx_frames_ok': 0, 'rx_frames_dropped': 0, 'rx_frames_crc_err': 0,
                    'rx_fec_recoveries': 0, 'rx_fps_avg': 0.0, 'rx_fps_inst': 0.0,
                    'rx_packets_ok': 0, 'rx_bad_fcs': 0, 'per': 0.0,
                    'mean_evm_pct': 0.0, 'mean_evm_db': -99.0, 'mean_cfo_hz': 0.0,
                    'mean_decode_ms': 0.0, 'goodput_mbps': 0.0, 'tx_goodput_mbps': 0.0,
                    'eq_pts': None, 'eq_rate_mbps': 24, 'rx_ch_db': None, 'rx_spec_db': None,
                    'tx_wave': None, 'tx_spec_db': None, 'tx_rate_active': 24,
                    'last_rx_jpeg': None, 'last_rx_seq': -1, 'last_tx_jpeg': None,
                    'last_tx_seq': -1, 'jpeg_quality': 80, 'tx_atten_db': 10.0,
                }

            def stop(self):
                self.stopped = True

        with mock.patch.object(vid, 'OfdmVideoEngine', FakeEngine):
            with mock.patch.object(link, 'BoardCSR', return_value=mock.MagicMock()):
                win, start_fn = vid.create_ofdm_window(args)
                try:
                    t0 = time.monotonic()
                    start_fn()  # Must return immediately without waiting for gate
                    self.assertLess(time.monotonic() - t0, 0.25)
                    self.assertEqual(win._link_state, 'starting')
                    gate.set()
                    deadline = time.monotonic() + 2.0
                    while win._link_state != 'running' and time.monotonic() < deadline:
                        app.processEvents()
                        time.sleep(0.01)
                    self.assertEqual(win._link_state, 'running')
                    self.assertNotEqual(start_thread_names[0], 'MainThread')

                    win.stop_link()
                    deadline = time.monotonic() + 2.0
                    while win._link_state != 'idle' and time.monotonic() < deadline:
                        app.processEvents()
                        time.sleep(0.01)
                    self.assertEqual(win._link_state, 'idle')
                finally:
                    win.close()

        # Failing start() must be caught cleanly without crashing Qt slot
        class FailingEngine(FakeEngine):
            def start(self):
                raise RuntimeError('simulated board down')

        with mock.patch.object(vid, 'OfdmVideoEngine', FailingEngine):
            with mock.patch.object(link, 'BoardCSR', return_value=mock.MagicMock()):
                win, start_fn = vid.create_ofdm_window(args)
                try:
                    start_fn()
                    deadline = time.monotonic() + 2.0
                    while win._link_state == 'starting' and time.monotonic() < deadline:
                        app.processEvents()
                        time.sleep(0.01)
                    self.assertEqual(win._link_state, 'idle')
                    self.assertIn('Start failed', win.stats_lbl.text())
                finally:
                    win.close()

    def test_constellation_256qam_and_rate_selection(self):
        label, pts = vid._ideal_constellation_pts(72)
        self.assertEqual(label, '256-QAM')
        self.assertEqual(len(pts), 256)
        self.assertEqual(pts.dtype, np.complex64)
        self.assertAlmostEqual(float(np.mean(np.abs(pts) ** 2)), 1.0, places=5)
        expected_axis = np.array([-15, -13, -11, -9, -7, -5, -3, -1, 1, 3, 5, 7, 9, 11, 13, 15], dtype=np.float32) / np.sqrt(170.0)
        self.assertTrue(np.allclose(np.unique(np.round(pts.real, 6)), np.round(expected_axis, 6), atol=1e-5))
        self.assertIn(72, phy.ALL_RATES)
        self.assertEqual(phy.RATE_PARAMETERS[72], (8, 384, 288))
        self.assertEqual(phy.RATE_CODE_TO_MBPS[0x5], 72)

        os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')
        from types import SimpleNamespace
        from PyQt5 import QtWidgets
        _app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
        args = SimpleNamespace(
            role='rx', tx_ip='192.168.5.201', rx_ip='192.168.5.200',
            sample_rate=20_000_000, freq=2.495e9, rate=72, tx_atten=10.0,
            rx_gain=35.0, gain_mode='manual', video_file='', fps=10.0,
            quality=80, fec_ratio=0.16, no_autostart=True, gui_smoke_seconds=0.0,
        )
        with mock.patch.object(link, 'BoardCSR', return_value=mock.MagicMock()):
            win, _ = vid.create_ofdm_window(args)
            try:
                rates_in_cb = [win.rate_cb.itemData(i) for i in range(win.rate_cb.count())]
                self.assertIn(72, rates_in_cb)
                self.assertEqual(win.rate_cb.currentData(), 72)
                self.assertIn('256-QAM', win.rate_cb.currentText())
            finally:
                win.close()

    def test_udp_rx_port_reassembles_1200b_and_1196b_without_libiio(self):
        # Build deterministic JPEG frame split into OVID packets (1196 B payload, 1200 B with CRC-32 FCS)
        rng = np.random.default_rng(72256)
        arr = rng.integers(0, 256, (180, 320, 3), dtype=np.uint8)
        im = Image.fromarray(arr, mode='RGB')
        jpeg_bytes = vid.encode_capped_jpeg(im, target_quality=75)
        framed = vid.encode_jpeg_frame_payload(jpeg_bytes)
        pkts_f0 = vid.packetize_jpeg(framed, session_id=0x4242, frame_seq=0, use_fec=True)
        pkts_f1 = vid.packetize_jpeg(framed, session_id=0x4242, frame_seq=1, use_fec=False)
        self.assertTrue(all(len(p) == vid.FIXED_VIDEO_PAYLOAD for p in pkts_f0))

        got = []
        ev_f0 = threading.Event()
        ev_f1 = threading.Event()

        def on_frame(seq, jpg):
            got.append((seq, jpg))
            if seq == 0:
                ev_f0.set()
            elif seq == 1:
                ev_f1.set()

        with mock.patch.object(link, 'OfdmBurstRx', side_effect=AssertionError('libiio RX must not be opened')):
            eng = vid.OfdmVideoEngine(role='rx', rate_mbps=72, udp_rx_port=0, on_frame_cb=on_frame)
            eng.start()
            try:
                port = eng.udp_bind_port
                self.assertIsNotNone(port)
                self.assertGreater(port, 0)
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx_sock:
                    # Send beacon + one intentionally corrupted 1200 B FCS packet + valid 1200 B OVID+FCS datagrams
                    beacon = b'OFDM_FLUSH_BEACON'
                    tx_sock.sendto(beacon + (zlib.crc32(beacon) & 0xFFFFFFFF).to_bytes(4, 'little'), ('127.0.0.1', port))
                    bad_psdu = bytearray(pkts_f0[0] + (zlib.crc32(pkts_f0[0]) & 0xFFFFFFFF).to_bytes(4, 'little'))
                    bad_psdu[-1] ^= 0xFF
                    tx_sock.sendto(bytes(bad_psdu), ('127.0.0.1', port))
                    for p in pkts_f0:
                        fcs = (zlib.crc32(p) & 0xFFFFFFFF).to_bytes(4, 'little')
                        psdu = p + fcs
                        self.assertEqual(len(psdu), 1200)
                        tx_sock.sendto(psdu, ('127.0.0.1', port))
                    self.assertTrue(ev_f0.wait(timeout=3.0), 'Timed out waiting for 1200B OVID+FCS frame')

                    # Also verify raw 1196 B OVID payloads (without FCS) work on the same UDP receiver
                    for p in pkts_f1:
                        self.assertEqual(len(p), 1196)
                        tx_sock.sendto(p, ('127.0.0.1', port))
                    self.assertTrue(ev_f1.wait(timeout=3.0), 'Timed out waiting for 1196B raw OVID frame')
            finally:
                eng.stop()

        self.assertEqual([seq for seq, _ in got], [0, 1])
        self.assertEqual(got[0][1], jpeg_bytes)
        self.assertEqual(got[1][1], jpeg_bytes)
        st = eng.get_stats(include_dsp=False)
        self.assertEqual(st['rx_frames_ok'], 2)
        self.assertEqual(st['rx_bad_fcs'], 1)
        self.assertEqual(eng.rx_beacons, 1)

    def test_udp_rx_port_headless_cli_saves_frame_and_metrics(self):
        rng = np.random.default_rng(9001)
        im = Image.fromarray(rng.integers(0, 256, (120, 160, 3), dtype=np.uint8), mode='RGB')
        jpeg_bytes = vid.encode_capped_jpeg(im, target_quality=75)
        pkts = vid.packetize_jpeg(vid.encode_jpeg_frame_payload(jpeg_bytes), session_id=7, frame_seq=0, use_fec=False)

        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]

        with tempfile.TemporaryDirectory() as tmpdir:
            td = Path(tmpdir)
            metrics_path = td / 'metrics.json'
            frame_path = td / 'frame.png'
            fake_bin = td / 'nobin'
            fake_bin.mkdir()
            env = {
                'PATH': f'{fake_bin}:/bin:/usr/bin',
                'HOME': tmpdir,
                'XDG_CACHE_HOME': tmpdir,
            }
            cmd = [
                sys.executable, str(OTA_DIR / 'ofdm_live_video.py'),
                '--role', 'rx', '--udp-rx-port', str(port),
                '--rate', '72', '--headless', '--duration', '1.4',
                '--metrics-json', str(metrics_path),
                '--save-frame', str(frame_path),
            ]
            proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                time.sleep(0.35)
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx_sock:
                    for p in pkts:
                        psdu = p + (zlib.crc32(p) & 0xFFFFFFFF).to_bytes(4, 'little')
                        tx_sock.sendto(psdu, ('127.0.0.1', port))
                out, err = proc.communicate(timeout=10.0)
                self.assertEqual(proc.returncode, 0, f'headless UDP RX failed: stdout={out}\nstderr={err}')
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=2.0)

            self.assertTrue(metrics_path.is_file())
            self.assertTrue(frame_path.is_file())
            metrics = __import__('json').loads(metrics_path.read_text())
            self.assertEqual(metrics['rx_frames_ok'], 1)
            self.assertEqual(metrics['rate_mbps'], 72)
            with Image.open(frame_path) as saved:
                self.assertEqual(saved.size, (160, 120))


class TestPhyCrossCheck(unittest.TestCase):
    @staticmethod
    def _apply_sfo_and_awgn(wf: np.ndarray, ppm: float, snr_db: float, resid_cfo_hz: float, rng) -> np.ndarray:
        c_wf_pad = np.concatenate([wf, np.zeros(256, dtype=np.complex64)])
        n_in = np.arange(len(c_wf_pad), dtype=np.float64)
        t_rx = n_in * (1.0 + ppm)
        try:
            from scipy.interpolate import CubicSpline
            cs_r = CubicSpline(n_in, c_wf_pad.real, extrapolate=False)
            cs_i = CubicSpline(n_in, c_wf_pad.imag, extrapolate=False)
            wf_sfo = np.nan_to_num(cs_r(t_rx), 0.0) + 1j * np.nan_to_num(cs_i(t_rx), 0.0)
        except ImportError:
            half = 8
            taps = np.arange(-half + 1, half + 1, dtype=np.float64)
            win = np.hanning(2 * half + 1)[1:]
            idx0 = np.floor(t_rx).astype(np.int64)
            frac = t_rx - idx0
            wf_sfo = np.zeros(len(t_rx), dtype=np.complex128)
            for ti, k_off in enumerate(taps):
                src_idx = idx0 + int(k_off)
                valid = (src_idx >= 0) & (src_idx < len(c_wf_pad))
                w = np.sinc(frac - k_off) * win[ti]
                wf_sfo[valid] += c_wf_pad[src_idx[valid]] * w[valid]
        if resid_cfo_hz != 0.0:
            wf_sfo = wf_sfo * np.exp(1j * 2.0 * np.pi * (resid_cfo_hz / 20e6) * n_in)
        sig_rms = float(np.sqrt(np.mean(np.abs(wf_sfo[:len(wf)]) ** 2)))
        noise_std = sig_rms * (10.0 ** (-snr_db / 20.0)) / np.sqrt(2.0)
        noise = noise_std * (rng.standard_normal(len(wf_sfo)) + 1j * rng.standard_normal(len(wf_sfo)))
        return (wf_sfo + noise).astype(np.complex64)

    def test_c_tx_decoded_by_refdec_all_rates_and_seeds(self):
        rng = np.random.default_rng(20261205)
        seeds = (0b1011101, 0b0000001, 0b1111111, 0b0101010)
        for rate in (r for r in phy.ALL_RATES if r != 72):
            for seed in seeds:
                payload = rng.integers(0, 256, 100, dtype=np.uint8).tobytes()
                wf, _, _, _ = phy.build_frame(payload, rate=rate, scrambler_seed=seed, with_fcs=True, pad_samples=32)
                dec = vf.decode_full_frame(wf, 0)
                self.assertIsNotNone(dec, f'refdec returned None rate={rate} seed={seed}')
                self.assertEqual(dec['rate'], rate)
                self.assertTrue(dec['service_ok'], f'service_ok=False rate={rate} seed={seed}')
                self.assertTrue(dec['fcs_ok'], f'fcs_ok=False rate={rate} seed={seed}')
                self.assertEqual(dec['psdu'][:-4], payload)

    def test_octave_cross_check_tx_and_rx(self):
        if shutil.which('flatpak') is None:
            self.skipTest('flatpak/Octave not available')
        probe = subprocess.run(
            ['flatpak', 'info', 'org.octave.Octave'],
            capture_output=True,
            text=True,
        )
        if probe.returncode != 0:
            self.skipTest('org.octave.Octave flatpak not installed')

        rng = np.random.default_rng(998877)
        cache_root = OTA_DIR / '.cache'
        cache_root.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=str(cache_root)) as tmpdir:
            td = Path(tmpdir)
            # 1. Octave ofdm_tx -> C codec decode_gated_frame (rates 6, 12, 18, 24, 36, 54)
            # 2. C codec build_frame -> Octave ofdm_rx (rates 6, 12, 24, 54)
            test_rates = (6, 12, 18, 24, 36, 54)
            octave_lines = [
                f"addpath('{OCTAVE_DIR}');",
                'more off;',
            ]
            expected = {}
            for rate in test_rates:
                msg = rng.integers(0, 256, 80, dtype=np.uint8)
                fcs = (zlib.crc32(msg.tobytes()) & 0xFFFFFFFF).to_bytes(4, 'little')
                psdu = np.frombuffer(msg.tobytes() + fcs, dtype=np.uint8)
                expected[rate] = psdu.tobytes()
                psdu_vec = ' '.join(str(int(b)) for b in psdu)
                oct_wf_path = td / f'oct_tx_{rate}.bin'
                octave_lines.append(
                    f'[wf, ~] = ofdm_tx(uint8([{psdu_vec}]), {rate}); '
                    f'fid = fopen(\'{oct_wf_path}\', \'wb\'); '
                    f'fwrite(fid, [real(wf); imag(wf)], \'float32\'); fclose(fid);'
                )

                c_wf, _, _, _ = phy.build_frame(msg.tobytes(), rate=rate, scrambler_seed=0b1011101, with_fcs=True, pad_samples=32)
                c_wf_path = td / f'c_tx_{rate}.bin'
                c_ri = np.empty(len(c_wf) * 2, dtype=np.float32)
                c_ri[0::2] = c_wf.real
                c_ri[1::2] = c_wf.imag
                c_ri.tofile(c_wf_path)
                oct_rx_path = td / f'oct_rx_{rate}.bin'
                octave_lines.append(
                    f'fid = fopen(\'{c_wf_path}\', \'rb\'); raw = fread(fid, Inf, \'float32\'); fclose(fid); '
                    f'cw = raw(1:2:end).\' + 1j * raw(2:2:end).\'; '
                    f'[rx_bytes, info] = ofdm_rx(cw); '
                    f'assert(info.ok && info.service_ok, sprintf("ofdm_rx failed rate {rate}: ok=%d svc=%d", info.ok, info.service_ok)); '
                    f'fid = fopen(\'{oct_rx_path}\', \'wb\'); fwrite(fid, uint8(rx_bytes), \'uint8\'); fclose(fid);'
                )

            m_script = td / 'crosscheck.m'
            m_script.write_text('\n'.join(octave_lines) + '\n')
            subprocess.check_call(
                ['flatpak', 'run', 'org.octave.Octave', '--no-gui', '--quiet', str(m_script)],
                timeout=60,
            )

            for rate in test_rates:
                raw_oct = np.fromfile(td / f'oct_tx_{rate}.bin', dtype='<f4')
                oct_wf = raw_oct[0::2] + 1j * raw_oct[1::2]
                res = phy.decode_gated_frame(oct_wf, pre_ltf_samples=192, cfo_comp_done=True)
                self.assertIsNotNone(res, f'C decode failed on Octave TX rate={rate}')
                self.assertEqual(res['rate'], rate)
                self.assertTrue(res['service_ok'], f'service_ok=False on Octave TX rate={rate}')
                self.assertTrue(res['fcs_ok'], f'fcs_ok=False on Octave TX rate={rate}')
                self.assertEqual(res['psdu'], expected[rate])

                oct_rx_psdu = (td / f'oct_rx_{rate}.bin').read_bytes()
                self.assertEqual(oct_rx_psdu, expected[rate])

    def test_72mbps_qam256_octave_crosscheck_awgn_and_sfo(self):
        """Bidirectional cross-check of 72 Mbps (256-QAM, R=3/4) vs Octave qam256_research.m."""
        if shutil.which('flatpak') is None:
            self.skipTest('flatpak/Octave not available')
        probe = subprocess.run(
            ['flatpak', 'info', 'org.octave.Octave'],
            capture_output=True,
            text=True,
        )
        if probe.returncode != 0:
            self.skipTest('org.octave.Octave flatpak not installed')

        rng = np.random.default_rng(722026)
        cache_root = OTA_DIR / '.cache'
        cache_root.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=str(cache_root)) as tmpdir:
            td = Path(tmpdir)
            msg = rng.integers(0, 256, 1196, dtype=np.uint8)
            fcs = (zlib.crc32(msg.tobytes()) & 0xFFFFFFFF).to_bytes(4, 'little')
            expected_psdu = msg.tobytes() + fcs
            psdu_u8 = np.frombuffer(expected_psdu, dtype=np.uint8)
            psdu_vec = ' '.join(str(int(b)) for b in psdu_u8)

            seed_int = 0b1011101
            seed_vec = '[1 0 1 1 1 0 1]'

            # Build C99 TX waveform (plus padded + SFO/AWGN impaired capture for Octave RX)
            c_wf, _, n_sym, psdu_len = phy.build_frame(
                msg.tobytes(), rate=72, scrambler_seed=seed_int, with_fcs=True, pad_samples=0
            )
            self.assertEqual(psdu_len, 1200)
            self.assertEqual(n_sym, 34)

            c_wf_sfo = self._apply_sfo_and_awgn(
                np.concatenate([np.zeros(32, dtype=np.complex64), c_wf]),
                ppm=+40e-6, snr_db=31.0, resid_cfo_hz=+18000.0, rng=rng,
            )
            c_sfo_path = td / 'c_tx_72_sfo.bin'
            c_ri = np.empty(len(c_wf_sfo) * 2, dtype=np.float32)
            c_ri[0::2] = c_wf_sfo.real
            c_ri[1::2] = c_wf_sfo.imag
            c_ri.tofile(c_sfo_path)

            oct_tx_path = td / 'oct_tx_72.bin'
            oct_rx_path = td / 'oct_rx_72.bin'
            m_script = td / 'crosscheck_72.m'
            m_script.write_text('\n'.join([
                f"addpath('{OCTAVE_DIR}');",
                'more off;',
                f'[wf, info_tx] = qam256_research("tx", uint8([{psdu_vec}]), {seed_vec});',
                'assert(info_tx.mbps == 72 && info_tx.ncbps == 384 && info_tx.ndbps == 288);',
                f'fid = fopen(\'{oct_tx_path}\', \'wb\'); fwrite(fid, [real(wf); imag(wf)], \'float32\'); fclose(fid);',
                f'fid = fopen(\'{c_sfo_path}\', \'rb\'); raw = fread(fid, Inf, \'float32\'); fclose(fid);',
                'cw = raw(1:2:end).\' + 1j * raw(2:2:end).\';',
                'opts = struct("sfo_track_en", true, "soft_decode", true);',
                '[rx_bytes, info_rx] = qam256_research("rx", cw, opts);',
                'assert(info_rx.ok && info_rx.service_ok && info_rx.fcs_ok && info_rx.mbps == 72, ...',
                '  sprintf("qam256_research rx failed: ok=%d svc=%d fcs=%d mbps=%d", info_rx.ok, info_rx.service_ok, info_rx.fcs_ok, info_rx.mbps));',
                f'fid = fopen(\'{oct_rx_path}\', \'wb\'); fwrite(fid, uint8(rx_bytes), \'uint8\'); fclose(fid);',
            ]) + '\n')

            subprocess.check_call(
                ['flatpak', 'run', 'org.octave.Octave', '--no-gui', '--quiet', str(m_script)],
                timeout=60,
            )

            # 1. Verify bit-for-bit waveform match between Octave qam256_research TX and C99+NumPy TX
            raw_oct = np.fromfile(oct_tx_path, dtype='<f4')
            oct_wf = (raw_oct[0::2] + 1j * raw_oct[1::2]).astype(np.complex64)
            self.assertEqual(len(oct_wf), len(c_wf))
            self.assertLess(float(np.max(np.abs(oct_wf - c_wf))), 1e-5)

            # 2. Verify Octave TX -> C99 RX under AWGN + SFO + residual CFO
            oct_wf_sfo = self._apply_sfo_and_awgn(
                oct_wf,
                ppm=-40e-6, snr_db=31.0, resid_cfo_hz=-18000.0, rng=rng,
            )
            res = phy.decode_gated_frame(oct_wf_sfo, pre_ltf_samples=192, cfo_comp_done=False)
            self.assertIsNotNone(res, 'C99 decode failed on Octave 72 Mbps TX under AWGN+SFO')
            self.assertEqual(res['rate'], 72)
            self.assertTrue(res['service_ok'])
            self.assertTrue(res['fcs_ok'])
            self.assertEqual(res['psdu'], expected_psdu)

            # 3. Verify C99 TX -> Octave RX under AWGN + SFO + residual CFO
            oct_rx_psdu = oct_rx_path.read_bytes()
            self.assertEqual(oct_rx_psdu, expected_psdu)

    def test_72mbps_c_codec_sfo_and_multipath(self):
        """Verify C99 72 Mbps (256-QAM) across +-50ppm SFO + 2-tap multipath + AWGN + multi-seed."""
        rng = np.random.default_rng(720054)
        h_ch = np.array([0.94 + 0.04j, 0.22 - 0.10j], dtype=np.complex64)
        for nbytes, ppm, resid_cfo_hz, seed in (
            (1196, +50e-6, +25000.0, 0b1011101),
            (1196, -50e-6, -25000.0, 0b0101010),
            (1496, +45e-6, +15000.0, 0b1111111),
        ):
            msg = rng.integers(0, 256, nbytes, dtype=np.uint8).tobytes()
            fcs = (zlib.crc32(msg) & 0xFFFFFFFF).to_bytes(4, 'little')
            c_wf, _, _, _ = phy.build_frame(msg, rate=72, scrambler_seed=seed, with_fcs=True, pad_samples=32)
            wf_ch = np.convolve(c_wf, h_ch)[:len(c_wf)]
            rx = self._apply_sfo_and_awgn(wf_ch, ppm=ppm, snr_db=32.0, resid_cfo_hz=resid_cfo_hz, rng=rng)
            res = phy.decode_gated_frame(rx, pre_ltf_samples=192, cfo_comp_done=False)
            self.assertIsNotNone(res, f'72 Mbps decode returned None ppm={ppm*1e6:+.0f}')
            self.assertEqual(res['rate'], 72)
            self.assertTrue(res['service_ok'])
            self.assertTrue(res['fcs_ok'])
            self.assertEqual(res['psdu'], msg + fcs)

    def test_c_codec_sfo_long_frames(self):
        """Verify C99 Type-II SFO + CP slip across 1500B 54Mbps +-50ppm and 800B 6Mbps +-150ppm."""
        rng = np.random.default_rng(20261205)
        cases = (
            (54, 1496, +50e-6, +122500.0),
            (54, 1496, -50e-6, -122500.0),
            (6, 796, +150e-6, +45000.0),
            (6, 796, -150e-6, -45000.0),
        )
        for rate, nbytes, ppm, resid_cfo_hz in cases:
            msg = rng.integers(0, 256, nbytes, dtype=np.uint8).tobytes()
            fcs = (zlib.crc32(msg) & 0xFFFFFFFF).to_bytes(4, 'little')
            expected_psdu = msg + fcs
            c_wf, _, _, _ = phy.build_frame(msg, rate=rate, scrambler_seed=0b1010101, with_fcs=True, pad_samples=320)
            c_wf_pad = np.concatenate([c_wf, np.zeros(256, dtype=np.complex64)])
            n_in = np.arange(len(c_wf_pad), dtype=np.float64)
            t_rx = n_in * (1.0 + ppm)
            try:
                from scipy.interpolate import CubicSpline
                cs_r = CubicSpline(n_in, c_wf_pad.real, extrapolate=False)
                cs_i = CubicSpline(n_in, c_wf_pad.imag, extrapolate=False)
                wf_sfo = np.nan_to_num(cs_r(t_rx), 0.0) + 1j * np.nan_to_num(cs_i(t_rx), 0.0)
            except ImportError:
                half = 8
                taps = np.arange(-half + 1, half + 1, dtype=np.float64)
                win = np.hanning(2 * half + 1)[1:]
                idx0 = np.floor(t_rx).astype(np.int64)
                frac = t_rx - idx0
                wf_sfo = np.zeros(len(t_rx), dtype=np.complex128)
                for ti, k_off in enumerate(taps):
                    src_idx = idx0 + int(k_off)
                    valid = (src_idx >= 0) & (src_idx < len(c_wf_pad))
                    w = np.sinc(frac - k_off) * win[ti]
                    wf_sfo[valid] += c_wf_pad[src_idx[valid]] * w[valid]
            wf_sfo = (wf_sfo * np.exp(1j * 2.0 * np.pi * (resid_cfo_hz / 20e6) * n_in)).astype(np.complex64)
            res = phy.decode_gated_frame(wf_sfo, pre_ltf_samples=192, cfo_comp_done=False)
            self.assertIsNotNone(res, f'C codec returned None for rate={rate}, ppm={ppm*1e6:+.0f}')
            self.assertEqual(res['rate'], rate)
            self.assertTrue(res['service_ok'], f'service_ok=False for rate={rate}, ppm={ppm*1e6:+.0f}')
            self.assertTrue(res['fcs_ok'], f'fcs_ok=False for rate={rate}, ppm={ppm*1e6:+.0f}')
            self.assertEqual(res['psdu'], expected_psdu)

    def test_openofdm_golden_captures_if_available(self):
        cap_dir = REPO_ROOT / 'thirdparty' / 'open-sdr' / 'openofdm' / 'testing_inputs' / 'conducted'
        if not cap_dir.is_dir() and os.environ.get('OPENOFDM_CONDUCTED_DIR'):
            cap_dir = Path(os.environ['OPENOFDM_CONDUCTED_DIR'])
        if not cap_dir.is_dir():
            self.skipTest('openofdm conducted captures not present')

        files = sorted(cap_dir.glob('dot11a_*.dat'))
        self.assertGreater(len(files), 0)
        for path in files:
            m = re.search(r'(\d+)mbps', path.name)
            expect_rate = int(m.group(1))
            iq = np.fromfile(path, dtype='<i2').astype(np.float32)
            iq_c = (iq[0::2] + 1j * iq[1::2]).astype(np.complex64)
            starts = vf.find_packets(iq_c)
            matched = None
            for start, _ in starts[:16]:
                ref_r = vf.decode_full_frame(iq_c, start)
                c_r = phy.decode_gated_frame(iq_c[start:], pre_ltf_samples=192, cfo_comp_done=False)
                if (
                    ref_r and ref_r.get('fcs_ok') and ref_r.get('service_ok')
                    and c_r and c_r.get('fcs_ok') and c_r.get('service_ok')
                    and ref_r['rate'] == expect_rate and c_r['rate'] == expect_rate
                ):
                    self.assertEqual(c_r['psdu'], ref_r['psdu'], f'PSDU mismatch on {path.name}')
                    matched = c_r
                    break
            self.assertIsNotNone(matched, f'No matching golden frame decoded by C codec for {path.name}')


def _start_olrv_udp_tcp_bridge(srv, udp, stop_ev) -> threading.Thread:
    """Bridge local UDP packets into length+CRC32-framed OLRV TCP stream."""
    def _bridge():
        srv.settimeout(0.2)
        conn = None
        while not stop_ev.is_set() and conn is None:
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
        if conn is None:
            return
        with conn:
            while not stop_ev.is_set():
                try:
                    pkt, _ = udp.recvfrom(4096)
                except socket.timeout:
                    continue
                except OSError:
                    break
                psdu = pkt + (zlib.crc32(pkt) & 0xFFFFFFFF).to_bytes(4, 'little')
                try:
                    conn.sendall(len(psdu).to_bytes(2, 'big') + psdu)
                except OSError:
                    break

    t = threading.Thread(target=_bridge, daemon=True)
    t.start()
    return t


class TestLongRangeVideo(unittest.TestCase):
    def test_olrv_gf256_recovery_and_null_trim(self):
        # 7 TS packets (1,316 B) fit into k=6, m=3 with trailing null TS padding
        ts_payload = b''.join(
            bytes([0x47, 0x01, 0x00, 0x10 | (i & 0xF)]) + bytes([(i * 17 + j) & 0xFF for j in range(184)])
            for i in range(7)
        )
        pkts = lrvid.packetize_ts_block(ts_payload, session_id=42, block_seq=0, k_chunks=6, m_parity=3)
        self.assertEqual(len(pkts), 9)
        for p in pkts:
            self.assertEqual(len(p), lrvid.OLRV_PAYLOAD_BYTES)

        # Drop 3 systematic data chunks (indices 0, 2, 5) and test 1152B PSDU input (with 4B FCS)
        reasm = lrvid.OlrvBlockAssembler()
        rec_ts = None
        for idx, p in enumerate(pkts):
            if idx in (0, 2, 5):
                continue
            psdu = p + (zlib.crc32(p) & 0xFFFFFFFF).to_bytes(4, 'little')
            out = reasm.feed(psdu)
            if out is not None:
                _, rec_ts = out
                break

        self.assertEqual(rec_ts, ts_payload)
        self.assertEqual(reasm.blocks_ok, 1)
        self.assertEqual(reasm.blocks_fec_recovered, 1)
        self.assertEqual(reasm.fec_chunks_recovered, 3)

        snap = reasm.get_stage_snapshot()
        self.assertIsNotNone(snap['last_hdr'])
        self.assertEqual(snap['last_hdr']['block_seq'], 0)
        self.assertEqual(snap['last_grid']['status'], 'FEC_REC')
        self.assertEqual(snap['last_grid']['recovered_indices'], [0, 2, 5])
        self.assertEqual(len(snap['recent_blocks']), 1)
        self.assertEqual(snap['recent_blocks'][0]['status'], 'FEC_REC')

        m5 = lrvid.compute_link_metrics(12, 5_000_000)
        self.assertEqual(m5['effective_phy_mbps'], 3.0)
        self.assertAlmostEqual(m5['bw_sensitivity_gain_db'], 6.02, places=1)
        m25 = lrvid.compute_link_metrics(12, 2_500_000)
        self.assertEqual(m25['effective_phy_mbps'], 1.5)
        self.assertAlmostEqual(m25['bw_sensitivity_gain_db'], 9.03, places=1)

    def test_loopback_udp_to_tcp_h264_and_h265_decode(self):
        if not shutil.which('ffmpeg'):
            self.skipTest('ffmpeg required for H.264/H.265 loopback test')

        for codec in ('h264', 'h265'):
            with self.subTest(codec=codec):
                stop_ev = threading.Event()
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.bind(('127.0.0.1', 0))
                srv.listen(1)
                tcp_port = srv.getsockname()[1]

                udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                udp.bind(('127.0.0.1', 0))
                udp_port = udp.getsockname()[1]
                udp.settimeout(0.1)

                t = _start_olrv_udp_tcp_bridge(srv, udp, stop_ev)
                try:
                    with tempfile.TemporaryDirectory() as tmpdir:
                        td = Path(tmpdir)
                        out_json = td / f'{codec}.json'
                        out_png = td / f'{codec}.png'
                        eng = lrvid.LongRangeVideoEngine(
                            codec=codec,
                            sample_rate=5_000_000,
                            rate_mbps=12,
                            tx_udp_port=udp_port,
                            rx_tcp_port=tcp_port,
                            tx_host='127.0.0.1',
                            rx_tcp_host='127.0.0.1',
                            hw_setup=False,
                            bitrate_kbps=450,
                        )
                        try:
                            eng.start()
                            time.sleep(3.2)
                        finally:
                            eng.stop()
                        self.assertTrue(eng.decoder.save_last_png(out_png))
                        m = eng.snapshot_metrics()
                        out_json.write_text(__import__('json').dumps(m))
                        self.assertGreaterEqual(m['rx_frames_decoded'], 8)
                        self.assertGreaterEqual(m['fec']['blocks_ok'], 1)
                        with Image.open(out_png) as im:
                            self.assertEqual(im.size, (1280, 720))
                finally:
                    stop_ev.set()
                    udp.close()
                    srv.close()
                    t.join(timeout=2.0)

    def test_split_roles_ansi_render_and_mp4_remux(self):
        if not shutil.which('ffmpeg'):
            self.skipTest('ffmpeg required for split-role MP4 test')

        rgb_test = bytes([(i % 256) for i in range(64 * 32 * 3)])
        art = lrvid.render_ansi_halfblock_frame(rgb_test, 64, 32, cols=16, rows=8)
        self.assertIn('\x1b[38;2;', art)
        self.assertIn(';48;2;', art)
        self.assertIn('▀', art)
        self.assertEqual(len(art.splitlines()), 8)

        stop_ev = threading.Event()
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(('127.0.0.1', 0))
        srv.listen(1)
        tcp_port = srv.getsockname()[1]

        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(('127.0.0.1', 0))
        udp_port = udp.getsockname()[1]
        udp.settimeout(0.1)

        t = _start_olrv_udp_tcp_bridge(srv, udp, stop_ev)
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                td = Path(tmpdir)
                out_mp4 = td / 'split_rx.mp4'
                rx_eng = lrvid.LongRangeVideoEngine(
                    role='rx',
                    rx_tcp_port=tcp_port,
                    rx_tcp_host='127.0.0.1',
                    hw_setup=False,
                    out_mp4=str(out_mp4),
                )
                tx_eng = lrvid.LongRangeVideoEngine(
                    role='tx',
                    codec='h264',
                    sample_rate=5_000_000,
                    rate_mbps=12,
                    tx_udp_port=udp_port,
                    tx_host='127.0.0.1',
                    hw_setup=False,
                    bitrate_kbps=450,
                )
                self.assertIsNone(rx_eng.encoder)
                rx_eng.start()
                tx_eng.start()
                try:
                    time.sleep(3.2)
                finally:
                    tx_eng.stop()
                    rx_eng.stop()

                m_tx = tx_eng.snapshot_metrics()
                m_rx = rx_eng.snapshot_metrics()
                self.assertEqual(m_tx['role'], 'tx')
                self.assertGreater(m_tx['tx_packets'], 0)
                self.assertEqual(m_tx['rx_frames_decoded'], 0)
                self.assertEqual(m_rx['role'], 'rx')
                self.assertEqual(m_rx['tx_packets'], 0)
                self.assertGreaterEqual(m_rx['rx_frames_decoded'], 8)
                self.assertTrue(out_mp4.is_file() and out_mp4.stat().st_size > 1000)
        finally:
            stop_ev.set()
            udp.close()
            srv.close()
            t.join(timeout=2.0)

    def test_deploy_daemon_kills_first_skips_matching_md5_and_uses_atomic_mv(self):
        import hashlib

        with tempfile.TemporaryDirectory() as tmpdir:
            local_bin = Path(tmpdir) / 'mock_daemon'
            payload = b'\x7fELFmock_arm_daemon_binary'
            local_bin.write_bytes(payload)
            md5_hex = hashlib.md5(payload).hexdigest()

            class _FakeCSR:
                def __init__(self, remote_md5_out: str):
                    self.user = 'root'
                    self.ip = '10.0.0.2'
                    self._known_hosts = Path(tmpdir) / 'kh'
                    self.ssh_cmds = []
                    self.scp_argvs = []
                    self.remote_md5_out = remote_md5_out

                def _run_ssh(self, cmd: str) -> str:
                    self.ssh_cmds.append(cmd)
                    if 'md5sum' in cmd:
                        return self.remote_md5_out
                    return ''

                def _run_with_askpass(self, argv, timeout_s=25.0):
                    self.scp_argvs.append(argv)

            # Case 1: Matching MD5 stops any stale process first and skips scp
            csr_hit = _FakeCSR(f'{md5_hex}  /tmp/pluto_ofdm_rx_daemon\n')
            lrvid._deploy_daemon_binary(csr_hit, local_bin, '/tmp/pluto_ofdm_rx_daemon', 'pluto_ofdm_rx_daemon')
            self.assertEqual(len(csr_hit.scp_argvs), 0)
            self.assertGreaterEqual(len(csr_hit.ssh_cmds), 2)
            self.assertIn('killall', csr_hit.ssh_cmds[0])
            self.assertIn('md5sum', csr_hit.ssh_cmds[1])

            # Case 2: Mismatched/missing remote binary kills first, uploads to .tmp.<pid>, and moves atomically
            csr_miss = _FakeCSR('')
            lrvid._deploy_daemon_binary(csr_miss, local_bin, '/tmp/pluto_ofdm_rx_daemon', 'pluto_ofdm_rx_daemon')
            self.assertEqual(len(csr_miss.scp_argvs), 1)
            dest = csr_miss.scp_argvs[0][-1]
            self.assertIn('/tmp/pluto_ofdm_rx_daemon.tmp.', dest)
            self.assertIn('killall', csr_miss.ssh_cmds[0])
            self.assertIn('md5sum', csr_miss.ssh_cmds[1])
            self.assertIn('mv -f', csr_miss.ssh_cmds[2])
            self.assertIn('/tmp/pluto_ofdm_rx_daemon.tmp.', csr_miss.ssh_cmds[2])

    def test_board_ip_flags_and_uri_normalization(self):
        parser = lrvid.build_arg_parser()
        args_rx = parser.parse_args(['--role', 'rx', '--rx-uri', 'ip:10.0.0.2'])
        self.assertEqual(args_rx.rx_ip, 'ip:10.0.0.2')

        eng_rx = lrvid.LongRangeVideoEngine(role='rx', rx_ip=args_rx.rx_ip, hw_setup=False)
        self.assertEqual(eng_rx.rx_ip, '10.0.0.2')
        self.assertEqual(eng_rx.rx_tcp_host, '10.0.0.2')
        self.assertIn('[RX 10.0.0.2]', lrvid._startup_banner(eng_rx))

        eng_tx = lrvid.LongRangeVideoEngine(role='tx', tx_ip='ip:10.0.0.3', hw_setup=False)
        self.assertEqual(eng_tx.tx_ip, '10.0.0.3')
        self.assertEqual(eng_tx.tx_host, '10.0.0.3')
        self.assertIn('[TX 10.0.0.3]', lrvid._startup_banner(eng_tx))

        args_both = parser.parse_args(['--role', 'both', '--board-ip', '10.0.0.9'])
        with mock.patch.object(lrvid, 'build_arg_parser', return_value=parser), \
             mock.patch('sys.argv', ['ofdm_long_range_video.py', '--role', 'both', '--board-ip', '10.0.0.9']):
            with self.assertRaises(SystemExit):
                lrvid.main(['--role', 'both', '--board-ip', '10.0.0.9'])

    def test_gui_offscreen_roles_and_duration_defaults(self):
        if not shutil.which('ffmpeg'):
            self.skipTest('ffmpeg required for offscreen GUI loopback test')
        try:
            import PyQt5.QtWidgets  # noqa: F401
        except Exception:
            self.skipTest('PyQt5 required for offscreen GUI loopback test')

        parser = lrvid.build_arg_parser()
        parsed_default = parser.parse_args([])
        self.assertIsNone(parsed_default.duration)

        # Verify resolved duration defaults across GUI and CLI modes without hardware
        fake_eng = mock.MagicMock()
        fake_eng.role = 'both'
        fake_eng.snapshot_metrics.return_value = {'ok': True}
        with mock.patch.object(lrvid, 'LongRangeVideoEngine', return_value=fake_eng), \
             mock.patch.object(lrvid, '_ensure_gui_display_env', return_value=True), \
             mock.patch.object(lrvid, '_run_gui') as m_gui, \
             mock.patch.object(lrvid, '_run_cli') as m_cli:
            lrvid.main(['--no-hw-setup'])
            m_gui.assert_called_once()
            self.assertIsNone(m_gui.call_args.kwargs['duration'])
            m_cli.assert_not_called()

            m_gui.reset_mock()
            lrvid.main(['--no-hw-setup', '--headless'])
            m_cli.assert_called_once()
            self.assertEqual(m_cli.call_args.kwargs['duration'], 15.0)
            m_gui.assert_not_called()

            m_cli.reset_mock()
            lrvid.main(['--no-hw-setup', '--headless', '--role', 'rx'])
            m_cli.assert_called_once()
            self.assertEqual(m_cli.call_args.kwargs['duration'], 0.0)

        # Run real offscreen PyQt5 GUI over UDP->TCP loopback (role='both' and role='tx')
        orig_env = {k: os.environ.get(k) for k in ('OFDM_GUI_OFFSCREEN', 'QT_QPA_PLATFORM')}
        os.environ['OFDM_GUI_OFFSCREEN'] = '1'
        os.environ['QT_QPA_PLATFORM'] = 'offscreen'
        try:
            self.assertTrue(lrvid._ensure_gui_display_env())

            stop_ev = threading.Event()
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(('127.0.0.1', 0))
            srv.listen(1)
            tcp_port = srv.getsockname()[1]

            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            udp.bind(('127.0.0.1', 0))
            udp_port = udp.getsockname()[1]
            udp.settimeout(0.1)

            t = _start_olrv_udp_tcp_bridge(srv, udp, stop_ev)
            try:
                eng_both = lrvid.LongRangeVideoEngine(
                    role='both',
                    codec='h264',
                    sample_rate=5_000_000,
                    rate_mbps=12,
                    tx_udp_port=udp_port,
                    rx_tcp_port=tcp_port,
                    tx_host='127.0.0.1',
                    rx_tcp_host='127.0.0.1',
                    hw_setup=False,
                    bitrate_kbps=450,
                )
                lrvid._run_gui(eng_both, duration=5.5, quiet=True)
                m_both = eng_both.snapshot_metrics()
                self.assertGreaterEqual(m_both['rx_frames_decoded'], 3)
                self.assertIn('rx_iq_probe', m_both)
                self.assertTrue(m_both['rx_iq_probe']['burst_locked'])
                self.assertLess(m_both['rx_iq_probe']['evm_pct'], 6.0)

                eng_tx = lrvid.LongRangeVideoEngine(
                    role='tx',
                    codec='h264',
                    sample_rate=5_000_000,
                    rate_mbps=12,
                    tx_udp_port=udp_port,
                    tx_host='127.0.0.1',
                    hw_setup=False,
                    bitrate_kbps=450,
                    tx_preview=True,
                )
                lrvid._run_gui(eng_tx, duration=0.8, quiet=True)
                self.assertEqual(eng_tx.snapshot_metrics()['role'], 'tx')

                # Verify 8-stage PipelineRibbon pill navigation & 7-tab painting across both/rx/tx
                import PyQt5.QtWidgets as qw
                import ofdm_lr_stage_ui as lrui
                app = qw.QApplication.instance() or qw.QApplication(sys.argv[:1])
                for r_name in ('both', 'rx', 'tx'):
                    e_ui = lrvid.LongRangeVideoEngine(
                        role=r_name, codec='h264', sample_rate=5_000_000, rate_mbps=12,
                        hw_setup=False, tx_preview=(r_name == 'tx'),
                    )
                    w = lrui.LongRangeStageWindow(e_ui, autostart=False, quiet=True)
                    self.assertEqual(w.tabs.count(), 7)
                    for pill_code, expected_tab in (
                        ('S1', 3), ('S3', 4), ('S4', 2), ('S5', 5), ('S6', 1), ('S7', 6), ('S8', 0)
                    ):
                        w.ribbon._pills[pill_code].click()
                        self.assertEqual(w.tabs.currentIndex(), expected_tab)
                        w._refresh()
                        app.processEvents()
                    w.close()
                    w.deleteLater()
            finally:
                stop_ev.set()
                udp.close()
                srv.close()
                t.join(timeout=2.0)
        finally:
            for k, v in orig_env.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v

    def test_2r2t_iq_constellation_analyzer_and_deep_fade_mrc(self):
        rng = np.random.default_rng(20261207)
        wf, _, _ = lrvid._synthesize_burst_c64(b'UNIT_TEST_MRC_BURST', rate_mbps=12, n_data_syms=10)
        sig = np.concatenate([np.zeros(32, dtype=np.complex64), wf * 0.24])
        noise0 = 0.004 * (rng.standard_normal(len(sig)) + 1j * rng.standard_normal(len(sig)))
        noise1 = 0.004 * (rng.standard_normal(len(sig)) + 1j * rng.standard_normal(len(sig)))
        rx0 = (sig + noise0).astype(np.complex64)
        rx1 = (sig + noise1).astype(np.complex64)

        snap_ok = lrvid.analyze_2r2t_iq_snapshot(rx0, rx1, rate_mbps=12, mimo_mode='mrc')
        self.assertTrue(snap_ok['burst_locked'])
        self.assertEqual(snap_ok['p1_idx'], 224)  # 32 idle + 160 STF + 32 GI2 = T1[0]
        self.assertLess(snap_ok['evm_pct'], 3.5)
        self.assertGreater(snap_ok['snr_db'], 28.0)
        self.assertEqual(len(snap_ok['ch0_db']), 52)
        self.assertEqual(len(snap_ok['c4_mrc_pts']), 320)

        # Emulate 55 dB primary-antenna (rx0) deep fade while rx1 stays healthy
        fade_lin = 10.0 ** (-55.0 / 20.0)
        rx0_faded = (sig * fade_lin + noise0).astype(np.complex64)
        snap_mrc = lrvid.analyze_2r2t_iq_snapshot(rx0_faded, rx1, rate_mbps=12, mimo_mode='mrc')
        snap_siso = lrvid.analyze_2r2t_iq_snapshot(rx0_faded, rx1, rate_mbps=12, mimo_mode='siso')
        self.assertTrue(snap_mrc['burst_locked'])
        self.assertLess(snap_mrc['evm_pct'], 8.0)
        self.assertGreater(snap_siso['evm_pct'], 45.0)

        tx_prev = lrvid.synthesize_tx_ofdm_preview(b'TX_SCOPE_TEST', rate_mbps=12, polar_cfr=True, clip_thresh=0x00004800)
        self.assertLess(tx_prev['papr_cfr_db'], tx_prev['papr_raw_db'])
        self.assertLess(tx_prev['tx_evm_pct'], 12.0)
        self.assertEqual(len(tx_prev['tx_spec_db']), 512)

        # Packet-tail without LTS in a mostly-silent buffer must NOT false-lock onto data symbols
        tail_sig = np.concatenate([wf[480:] * 0.35, np.zeros(3200, dtype=np.complex64)])
        nt0 = 0.004 * (rng.standard_normal(len(tail_sig)) + 1j * rng.standard_normal(len(tail_sig)))
        nt1 = 0.004 * (rng.standard_normal(len(tail_sig)) + 1j * rng.standard_normal(len(tail_sig)))
        snap_tail = lrvid.analyze_2r2t_iq_snapshot(
            (tail_sig + nt0).astype(np.complex64), (tail_sig + nt1).astype(np.complex64), rate_mbps=12, mimo_mode='mrc'
        )
        self.assertFalse(snap_tail['burst_locked'])
        self.assertIsNone(snap_tail['evm_pct'])

        # Sparse burst inside a 16384-sample buffer must still lock cleanly at offset 9500 + 192
        sparse = np.zeros(16384, dtype=np.complex64)
        sparse[9500:9500 + len(wf)] = wf * 0.24
        ns0 = 0.004 * (rng.standard_normal(16384) + 1j * rng.standard_normal(16384))
        ns1 = 0.004 * (rng.standard_normal(16384) + 1j * rng.standard_normal(16384))
        snap_sparse = lrvid.analyze_2r2t_iq_snapshot(
            (sparse + ns0).astype(np.complex64), (sparse + ns1).astype(np.complex64), rate_mbps=12, mimo_mode='mrc'
        )
        self.assertTrue(snap_sparse['burst_locked'])
        self.assertEqual(snap_sparse['p1_idx'], 9500 + 192)
        self.assertLess(snap_sparse['evm_pct'], 3.5)


if __name__ == '__main__':
    unittest.main(verbosity=2)
