#!/usr/bin/env python3
"""Offline unit tests for QPSK live-video shared protocol, I/O workers, and config."""
import os
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
OFDM_LINK_DIR = os.path.abspath(os.path.join(TESTS_DIR, '..', '..'))
LIVE_VIDEO_DIR = os.path.join(OFDM_LINK_DIR, 'rf-demos', 'qpsk-live-video')
TX_DIR = os.path.join(LIVE_VIDEO_DIR, 'TX')
RX_DIR = os.path.join(LIVE_VIDEO_DIR, 'RX')
REPO_DIR = os.path.abspath(os.path.join(OFDM_LINK_DIR, '..', '..'))

if LIVE_VIDEO_DIR not in sys.path:
    sys.path.insert(0, LIVE_VIDEO_DIR)

import qpsk_video_common as pvc  # noqa: E402
import numpy as np  # noqa: E402


class TestPurePythonImport(unittest.TestCase):
    def test_import_without_gnuradio_or_pyqt5(self):
        code = (
            "import sys\n"
            "sys.modules['gnuradio'] = None\n"
            "sys.modules['PyQt5'] = None\n"
            f"sys.path.insert(0, {LIVE_VIDEO_DIR!r})\n"
            "import qpsk_video_common as m\n"
            "assert m.HAS_PYQT5 is False\n"
            "assert m.WIRE_SIZE == 796\n"
            "pkts = m.split_unit(b'\\xff\\xd8test-jpeg\\xff\\xd9', 123, 0)\n"
            "assert len(pkts) == 1 and len(pkts[0]) == 796\n"
        )
        res = subprocess.run([sys.executable, '-c', code], capture_output=True, text=True, check=False)
        self.assertEqual(res.returncode, 0, msg=res.stderr or res.stdout)


class TestWireProtocol(unittest.TestCase):
    def test_constants_match_wire_spec(self):
        self.assertEqual(pvc.SYNC, bytes.fromhex('acdda4e2f28c20fc'))
        self.assertEqual(pvc.HEADER.size, 16)
        self.assertEqual(pvc.PAYLOAD, 768)
        self.assertEqual(pvc.WIRE_SIZE, 796)
        self.assertEqual(len(pvc.IDLE_PAYLOAD), pvc.PAYLOAD)

    def test_roundtrip_all_bit_alignments(self):
        payload = b'\xff\xd8' + os.urandom(2500) + b'\xff\xd9'
        pkts = pvc.split_unit(payload, session=0x12345678, sequence=7)
        self.assertGreater(len(pkts), 1)
        wire = pvc.idle_packet(0x12345678) + b''.join(pkts)
        raw_bits = np.unpackbits(np.frombuffer(wire, dtype=np.uint8))

        for bit_shift in range(8):
            deframer = pvc.BitDeframer()
            assembler = pvc.UnitAssembler()
            shifted = np.concatenate((np.zeros(bit_shift, dtype=np.uint8), raw_bits))
            records = deframer.feed(shifted)
            self.assertEqual(len(records), len(pkts) + 1)
            self.assertEqual(deframer.bad_crc, 0)
            self.assertEqual(deframer.last_bit_phase, bit_shift)
            units = [u for r in records if (u := assembler.feed(r, now=100.0)) is not None]
            self.assertEqual(len(units), 1)
            self.assertEqual(units[0], (0x12345678, 7, payload))

    def test_corrupt_packet_crc_rejected_and_recovers(self):
        p1 = bytearray(pvc.packet(pvc.KIND_VIDEO, 1, 0, 0, 1, b'abc'))
        p1[20] ^= 0x01
        p2 = pvc.idle_packet(1)
        bits = np.unpackbits(np.frombuffer(bytes(p1) + p2, dtype=np.uint8))
        deframer = pvc.BitDeframer()
        records = deframer.feed(bits)
        self.assertGreaterEqual(deframer.bad_crc, 1)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0][0], pvc.KIND_IDLE)

    def test_assembler_out_of_order_duplicates_and_bad_unit_crc(self):
        payload = b'A' * 1000
        pkts = pvc.split_unit(payload, session=99, sequence=5)
        deframer = pvc.BitDeframer()
        records = deframer.feed(np.unpackbits(np.frombuffer(b''.join(pkts), dtype=np.uint8)))
        self.assertEqual(len(records), 2)

        asm = pvc.UnitAssembler()
        # Deliver part 1 first, duplicate part 1, then part 0
        self.assertIsNone(asm.feed(records[1], now=10.0))
        self.assertIsNone(asm.feed(records[1], now=10.1))
        self.assertEqual(asm.duplicates, 1)
        out = asm.feed(records[0], now=10.2)
        self.assertEqual(out, (99, 5, payload))
        self.assertEqual(asm.units, 1)

        # Corrupt unit CRC inside valid packet
        bad_unit = struct.pack('!I', 0xdeadbeef) + b'hello'
        bad_pkt = pvc.packet(pvc.KIND_VIDEO, 99, 6, 0, 1, bad_unit)
        recs = pvc.BitDeframer().feed(np.unpackbits(np.frombuffer(bad_pkt, dtype=np.uint8)))
        self.assertIsNone(asm.feed(recs[0], now=10.3))
        self.assertEqual(asm.bad_units, 1)

    def test_newer_sequence_wraparound(self):
        self.assertTrue(pvc.newer(0, 0xffffffff))
        self.assertFalse(pvc.newer(0xffffffff, 0))
        self.assertTrue(pvc.newer(10, 5))


class TestAndroidTcpReceiver(unittest.TestCase):
    def test_default_bind_is_loopback(self):
        rx = pvc.AndroidTcpReceiver()
        self.assertEqual(rx.bind_host, '127.0.0.1')

    def test_partial_header_preserved_across_socket_timeouts(self):
        received = []
        done = threading.Event()

        def on_frame(data):
            received.append(data)
            done.set()

        rx = pvc.AndroidTcpReceiver(
            port=0,
            bind_host='127.0.0.1',
            token='secret-token',
            on_frame=on_frame,
            accept_timeout=0.05,
            handshake_timeout=2.0,
            frame_timeout=2.0,
        )
        rx.start()
        try:
            payload = b'\xff\xd8PARTIAL_TEST\xff\xd9'
            hdr = struct.pack('!I', len(payload))
            with socket.create_connection(('127.0.0.1', rx.bound_port), timeout=2.0) as cli:
                # Split token across a timeout boundary
                cli.sendall(b'secret-')
                time.sleep(0.12)
                cli.sendall(b'token')
                # Split 4-byte header across multiple timeout boundaries
                cli.sendall(hdr[:2])
                time.sleep(0.12)
                cli.sendall(hdr[2:])
                time.sleep(0.12)
                cli.sendall(payload[:5])
                time.sleep(0.12)
                cli.sendall(payload[5:])
                self.assertTrue(done.wait(timeout=2.0))
            self.assertEqual(received, [payload])
        finally:
            rx.stop()

    def test_bad_token_rejected_and_valid_client_still_accepted(self):
        received = []
        done = threading.Event()
        rx = pvc.AndroidTcpReceiver(
            port=0,
            bind_host='127.0.0.1',
            token='goodtok',
            on_frame=lambda data: (received.append(data), done.set()),
            accept_timeout=0.05,
            handshake_timeout=1.0,
        )
        rx.start()
        try:
            payload = b'\xff\xd8OK\xff\xd9'
            # Wrong token should be dropped
            with socket.create_connection(('127.0.0.1', rx.bound_port), timeout=2.0) as bad_cli:
                bad_cli.sendall(b'badtok!' + struct.pack('!I', len(payload)) + payload)
                time.sleep(0.15)
            self.assertEqual(received, [])

            # Valid token afterwards works
            with socket.create_connection(('127.0.0.1', rx.bound_port), timeout=2.0) as good_cli:
                good_cli.sendall(b'goodtok' + struct.pack('!I', len(payload)) + payload)
                self.assertTrue(done.wait(timeout=2.0))
            self.assertEqual(received, [payload])
        finally:
            rx.stop()


class TestFfmpegFrameReader(unittest.TestCase):
    def test_nonblocking_read_and_large_stderr_no_deadlock(self):
        w, h = 16, 12
        frame_bytes = w * h * 3
        child_code = (
            "import sys, time\n"
            f"sys.stderr.buffer.write(b'E' * 262144)\n"
            "sys.stderr.buffer.flush()\n"
            f"frame = bytes([42]) * {frame_bytes}\n"
            "for _ in range(3):\n"
            "    sys.stdout.buffer.write(frame)\n"
            "    sys.stdout.buffer.flush()\n"
            "time.sleep(5)\n"
        )
        reader = pvc.FfmpegFrameReader(
            video_path='dummy.mp4',
            width=w,
            height=h,
            fps=10,
            cmd=[sys.executable, '-c', child_code],
        )
        reader.start()
        try:
            # Immediate poll must not block even if child hasn't written yet
            t0 = time.monotonic()
            _ = reader.get_frame_nowait()
            self.assertLess(time.monotonic() - t0, 0.05)

            frames = []
            deadline = time.monotonic() + 3.0
            while len(frames) < 3 and time.monotonic() < deadline:
                f = reader.get_frame_nowait()
                if f is not None:
                    frames.append(f)
                else:
                    time.sleep(0.01)
            self.assertEqual(len(frames), 3)
            self.assertTrue(all(len(f) == frame_bytes for f in frames))
        finally:
            t_stop = time.monotonic()
            reader.stop()
            self.assertLess(time.monotonic() - t_stop, 2.5)

    def test_real_ffmpeg_reads_repo_sample_and_stops_cleanly(self):
        import shutil
        sample = os.path.join(REPO_DIR, 'projects', 'samples', 'sample.mp4')
        if shutil.which('ffmpeg') is None or not os.path.isfile(sample):
            self.skipTest('ffmpeg or projects/samples/sample.mp4 unavailable')
        reader = pvc.FfmpegFrameReader(video_path=sample, width=640, height=360, fps=8)
        reader.start()
        try:
            frames = []
            deadline = time.monotonic() + 8.0
            while len(frames) < 2 and time.monotonic() < deadline:
                f = reader.get_frame_nowait()
                if f is not None:
                    frames.append(f)
                else:
                    time.sleep(0.01)
            self.assertEqual(len(frames), 2)
            self.assertTrue(all(len(f) == 640 * 360 * 3 for f in frames))
        finally:
            t_stop = time.monotonic()
            reader.stop()
            self.assertLess(time.monotonic() - t_stop, 2.5)


class TestEntryPointsAndSshHardening(unittest.TestCase):
    def test_tx_and_rx_blocks_import_from_own_dirs(self):
        for cwd, mod in ((TX_DIR, 'video_source_block'), (RX_DIR, 'video_receiver_block')):
            res = subprocess.run(
                [sys.executable, '-c', f'import {mod}; print({mod}.WIRE_SIZE)'],
                cwd=cwd,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0 and ('gnuradio' in res.stderr or 'PyQt5' in res.stderr):
                self.skipTest(f'gnuradio/PyQt5 unavailable for {mod}: {res.stderr.strip()}')
            self.assertEqual(res.returncode, 0, msg=res.stderr or res.stdout)
            self.assertEqual(res.stdout.strip(), '796')

    def test_default_video_file_points_to_projects_samples(self):
        res = subprocess.run(
            [sys.executable, '-c', 'import video_tx; print(video_tx.default_video_file())'],
            cwd=TX_DIR,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0 and ('gnuradio' in res.stderr or 'PyQt5' in res.stderr):
            self.skipTest(f'gnuradio/PyQt5 unavailable for video_tx: {res.stderr.strip()}')
        self.assertEqual(res.returncode, 0, msg=res.stderr or res.stdout)
        expected = os.path.join(REPO_DIR, 'projects', 'samples', 'sample.mp4')
        self.assertEqual(os.path.realpath(res.stdout.strip()), os.path.realpath(expected))

    def test_stage_monitor_ssh_hardening(self):
        try:
            import stage_monitor
        except ImportError as exc:
            self.skipTest(f'stage_monitor requires PyQt5/gnuradio: {exc}')

        with tempfile.TemporaryDirectory() as tmpdir:
            old_xdg = os.environ.get('XDG_CACHE_HOME')
            old_disp = os.environ.get('DISPLAY')
            os.environ['XDG_CACHE_HOME'] = tmpdir
            os.environ.pop('DISPLAY', None)
            try:
                poller = stage_monitor.FpgaTelemetryPoller('192.168.5.200', password='p$w"d `test`')
                cmd = poller._ssh_base_cmd()
                self.assertIn('StrictHostKeyChecking=accept-new', cmd)
                self.assertNotIn('StrictHostKeyChecking=no', cmd)
                self.assertFalse(any('/dev/null' in a for a in cmd))
                kh_args = [a for a in cmd if a.startswith('UserKnownHostsFile=')]
                self.assertEqual(len(kh_args), 1)
                self.assertTrue(kh_args[0].endswith(os.path.join('ofdm-link', 'known_hosts')))

                env = poller._ssh_env()
                self.assertNotIn('DISPLAY', env)
                askpass = env['SSH_ASKPASS']
                self.assertTrue(os.path.isfile(askpass))
                out = subprocess.run([askpass], capture_output=True, text=True, check=True)
                self.assertEqual(out.stdout.rstrip('\n'), 'p$w"d `test`')
                poller.stop()
                self.assertFalse(os.path.exists(askpass))
            finally:
                if old_xdg is None:
                    os.environ.pop('XDG_CACHE_HOME', None)
                else:
                    os.environ['XDG_CACHE_HOME'] = old_xdg
                if old_disp is not None:
                    os.environ['DISPLAY'] = old_disp


if __name__ == '__main__':
    unittest.main()
