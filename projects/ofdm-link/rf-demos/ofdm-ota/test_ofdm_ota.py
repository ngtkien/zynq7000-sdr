#!/usr/bin/env python3
"""Offline unit, security, threading, and PHY cross-check tests for ofdm-ota."""
import ctypes.util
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
                'record_ofdm_gui_demo.py',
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
        scripts = sorted(SCRIPTS_DIR.glob('run-ofdm-ota-*.sh'))
        self.assertEqual(len(scripts), 5)
        for sc in scripts:
            text = sc.read_text()
            self.assertIn('bench-env.sh', text, f'{sc.name} does not source bench-env.sh')
            self.assertIn('ofdm_load_bench_env', text, f'{sc.name} does not call ofdm_load_bench_env')
            self.assertNotRegex(text, r'192\.168\.5\.20[01]', f'{sc.name} still hardcodes board IP')
            subprocess.check_call(['bash', '-n', str(sc)])

        demo_text = (SCRIPTS_DIR / 'run-ofdm-ota-demo.sh').read_text()
        self.assertNotIn("open('$TRANSFER_SRC'", demo_text)
        self.assertIn('sys.argv[1]', demo_text)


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
        if not cap_dir.is_dir():
            cap_dir = Path('/home/kienngo/work/wifi/zynq7000-sdr/thirdparty/open-sdr/openofdm/testing_inputs/conducted')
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


if __name__ == '__main__':
    unittest.main(verbosity=2)
