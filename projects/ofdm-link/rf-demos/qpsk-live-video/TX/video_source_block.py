"""Version 1 live JPEG video TX GNU Radio block."""
import collections
import io
import json
import os
import secrets
import sys
import threading
import time

import numpy as np
from gnuradio import gr
from PyQt5 import QtCore

LIVE_VIDEO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if LIVE_VIDEO_ROOT not in sys.path:
    sys.path.insert(0, LIVE_VIDEO_ROOT)

from qpsk_video_common import (  # noqa: E402
    BitDeframer,
    DEFAULT_ANDROID_BIND,
    DEFAULT_ANDROID_PORT,
    HEADER,
    IDLE_PAYLOAD,
    Image,
    LiveQtBridge,
    LiveVideoSurface,
    MAX_PARTS,
    MAX_UNIT,
    PAYLOAD,
    SYNC,
    UnitAssembler,
    WIRE_SIZE,
    _PIL_LANCZOS,
    _jpeg_encode_ladder,
    _pil_fit_size,
    _pil_to_qpixmap,
    _qimage_to_pil,
    idle_packet,
    live_frame_image,
    live_test_image,
    newer,
    packet,
    split_unit,
)

__all__ = [
    'SYNC', 'HEADER', 'PAYLOAD', 'WIRE_SIZE', 'MAX_UNIT', 'MAX_PARTS', 'IDLE_PAYLOAD',
    'packet', 'idle_packet', 'split_unit', 'newer', 'BitDeframer', 'UnitAssembler',
    'live_test_image', 'live_frame_image', 'LiveVideoSurface', 'LiveQtBridge', 'VideoSource',
]


class VideoSource(gr.sync_block):
    """Camera / test-pattern / MP4-file -> JPEG video stream over QPSK."""

    def __init__(
        self,
        source_mode='camera',
        camera_name='default',
        video_width=640,
        video_height=360,
        video_fps=8,
        jpeg_quality=82,
        max_frame_bytes=22000,
        radio_bitrate=2048000,
        video_path='',
        listen_port=DEFAULT_ANDROID_PORT,
        listen_bind=DEFAULT_ANDROID_BIND,
        listen_token='',
    ):
        gr.sync_block.__init__(self, name='Camera Live Stream (Qt/JPEG)', in_sig=None, out_sig=[np.uint8])
        self.set_max_output_buffer(65536)
        self.set_max_noutput_items(4096)
        self._consumed_bytes = None
        self._credit_bytes = 8192
        self._metrics_log = None
        self._frame_dump_dir = None
        self._mode, self._camera = str(source_mode), str(camera_name)
        self._video_path = str(video_path or '')
        self._width, self._height = int(video_width), int(video_height)
        self._fps, self._quality = int(video_fps), int(jpeg_quality)
        self._max_bytes = int(max_frame_bytes)
        self._radio_bitrate = int(radio_bitrate)
        self._listen_port = int(listen_port)
        self._listen_bind = str(listen_bind or DEFAULT_ANDROID_BIND)
        self._listen_token = str(listen_token or '')
        if (
            self._mode not in ('camera', 'test', 'file', 'net')
            or not 1 <= self._fps <= 30
            or not 10 <= self._quality <= 95
            or min(self._width, self._height) < 64
            or not 2000 <= self._max_bytes <= 65536
        ):
            raise ValueError('Invalid video settings')
        if self._mode == 'file' and not self._video_path:
            raise ValueError('source_mode=file requires video_path')
        if self._fps * ((self._max_bytes + 4 + PAYLOAD - 1) // PAYLOAD) * WIRE_SIZE * 8 > 0.85 * self._radio_bitrate:
            raise ValueError('The video exceeds the link budget: lower video_fps or max_frame_bytes')
        self._lock = threading.Lock()
        self._queue = collections.deque()
        self._pending = b''
        self._position = 0
        self._session = 0
        self._idle = idle_packet(0)
        self._latest = None
        self._error = ''
        self._last_frame = 0
        self._original = None
        self._original_serial = 0
        self._next_encode = 0.0
        self._encode_condition = threading.Condition()
        self._raw_pending = None
        self._encoder_stop = threading.Event()
        self._encoder_thread = None
        self._capture_size = (0, 0)
        self._last_quality = 0
        self._last_size = 0
        self._tx_size = (0, 0)
        self.oversize_frames = 0
        if self._mode == 'camera':
            self._camera_label = 'Opening the default camera'
        elif self._mode == 'file':
            self._camera_label = 'MP4 file: ' + os.path.basename(self._video_path)
        elif self._mode == 'net':
            self._camera_label = f'Android phone (TCP {self._listen_bind}:{self._listen_port})'
        else:
            self._camera_label = 'Software test pattern (not the camera)'
        self.encoded_frames = 0
        self.dropped_frames = 0
        self.sent_packets = 0
        self.encoded_bytes = 0
        self.video_packets_sent = 0
        self.idle_packets_sent = 0
        self.last_parts_count = 0
        self.last_sequence = -1
        self.last_encode_ms = 0.0
        self.last_credit_avail = self._credit_bytes
        self.last_packet_crc = 0
        self._encode_times = collections.deque(maxlen=64)
        self._bridge = LiveQtBridge(self, 'tx')

    def start(self):
        self._session = secrets.randbits(32)
        self._idle = idle_packet(self._session)
        self._queue.clear()
        self._pending = b''
        self._position = 0
        self._error = ''
        self._next_encode = 0.0
        self.video_packets_sent = 0
        self.idle_packets_sent = 0
        self.last_parts_count = 0
        self.last_sequence = -1
        self.last_encode_ms = 0.0
        self.last_credit_avail = self._credit_bytes
        self.last_packet_crc = 0
        self._encode_times.clear()
        self._encoder_stop.clear()
        self._raw_pending = None
        self._encoder_thread = threading.Thread(target=self._encode_loop, name='live-jpeg-encoder', daemon=True)
        self._encoder_thread.start()
        self._bridge.start_requested.emit()
        return True

    def stop(self):
        self._encoder_stop.set()
        with self._encode_condition:
            self._encode_condition.notify_all()
        if self._encoder_thread:
            self._encoder_thread.join(timeout=2)
        self._bridge.stop_requested.emit()
        return True

    def accept_image(self, image):
        if image.isNull():
            return
        with self._lock:
            self._original_serial += 1
            self._original = (self._original_serial, image.copy())
            self._capture_size = (image.width(), image.height())
        with self._encode_condition:
            self._raw_pending = image.copy()
            self._encode_condition.notify()

    def _encode_loop(self):
        while not self._encoder_stop.is_set():
            with self._encode_condition:
                self._encode_condition.wait_for(
                    lambda: self._raw_pending is not None or self._encoder_stop.is_set(),
                    timeout=0.1,
                )
                if self._encoder_stop.is_set():
                    break
                image = self._raw_pending
                self._raw_pending = None
            if image is not None:
                self._encode_image(image)

    def _encode_image(self, image):
        try:
            now = time.monotonic()
            if now + 0.002 < self._next_encode:
                return
            if not self._next_encode or now - self._next_encode > 1.0 / self._fps:
                self._next_encode = now
            self._next_encode += 1.0 / self._fps
            t_enc0 = time.monotonic()
            jpeg = None
            quality = self._quality
            tx_w, tx_h = self._width, self._height
            dumped_pil = None
            dumped_qimg = None
            if Image is not None:
                pil_in = _qimage_to_pil(image)
                in_w, in_h = pil_in.size
                if (in_w, in_h) == (self._width, self._height):
                    base_img = pil_in
                else:
                    fit_w, fit_h = _pil_fit_size(in_w, in_h, self._width, self._height, upscale=True)
                    base_img = pil_in.resize((fit_w, fit_h), _PIL_LANCZOS)
                init_sub = 0 if self._max_bytes >= 16000 else 1
                cur_img = base_img
                while True:
                    cur_w, cur_h = cur_img.size
                    found = False
                    for cand_q, cand_sub in _jpeg_encode_ladder(self._quality, init_sub):
                        buf = io.BytesIO()
                        cur_img.save(buf, format='JPEG', quality=cand_q, subsampling=cand_sub, optimize=True)
                        cand = buf.getvalue()
                        if len(cand) <= self._max_bytes:
                            jpeg = cand
                            quality = cand_q
                            tx_w, tx_h = cur_w, cur_h
                            dumped_pil = cur_img
                            found = True
                            break
                    if found:
                        break
                    next_w, next_h = round(cur_w * 0.88), round(cur_h * 0.88)
                    if next_w <= 160 or next_h <= 90:
                        self.oversize_frames += 1
                        return
                    cur_img = base_img.resize((next_w, next_h), _PIL_LANCZOS)
            else:
                base_img = (
                    image
                    if (image.width(), image.height()) == (self._width, self._height)
                    else image.scaled(self._width, self._height, QtCore.Qt.KeepAspectRatio, QtCore.Qt.SmoothTransformation)
                )
                cur_img = base_img
                minimum = min(40, self._quality)
                while True:
                    quality = self._quality
                    found = False
                    while True:
                        buffer = QtCore.QBuffer()
                        buffer.open(QtCore.QIODevice.WriteOnly)
                        if not cur_img.save(buffer, 'JPEG', quality):
                            raise RuntimeError('Qt JPEG encoding failed')
                        cand = bytes(buffer.data())
                        if len(cand) <= self._max_bytes:
                            jpeg = cand
                            tx_w, tx_h = cur_img.width(), cur_img.height()
                            dumped_qimg = cur_img
                            found = True
                            break
                        if quality <= minimum:
                            break
                        quality = max(minimum, quality - 5)
                    if found:
                        break
                    next_w, next_h = round(cur_img.width() * 0.88), round(cur_img.height() * 0.88)
                    if next_w <= 160 or next_h <= 90:
                        self.oversize_frames += 1
                        return
                    cur_img = base_img.scaled(next_w, next_h, QtCore.Qt.KeepAspectRatio, QtCore.Qt.SmoothTransformation)
            encode_ms = (time.monotonic() - t_enc0) * 1000.0
            sequence = self.encoded_frames & 0xffffffff
            pkts = split_unit(jpeg, self._session, sequence)
            wire = b''.join(pkts)
            last_crc = int.from_bytes(pkts[-1][-4:], 'big') if pkts else 0
            with self._lock:
                if len(self._queue) >= 1:
                    self._queue.popleft()
                    self.dropped_frames += 1
                self._queue.append(wire)
                self.encoded_frames += 1
                self.encoded_bytes += len(jpeg)
                self._latest = (self.encoded_frames, jpeg)
                self._last_quality = quality
                self._last_size = len(jpeg)
                self._tx_size = (tx_w, tx_h)
                self.last_parts_count = len(pkts)
                self.last_sequence = sequence
                self.last_encode_ms = encode_ms
                self.last_packet_crc = last_crc
                done_t = time.monotonic()
                self._last_frame = done_t
                self._encode_times.append(done_t)
            if self._metrics_log:
                now_mono = time.monotonic()
                now_wall = time.time()
                with open(self._metrics_log, 'a') as fh:
                    fh.write(
                        json.dumps({
                            'event': 'tx_encode',
                            'session': self._session,
                            'sequence': sequence,
                            'mono': now_mono,
                            'wall': now_wall,
                            'bytes': len(jpeg),
                            'width': tx_w,
                            'height': tx_h,
                            'quality': quality,
                        }) + '\n'
                    )
            if self._frame_dump_dir and sequence % 50 == 0:
                os.makedirs(str(self._frame_dump_dir), exist_ok=True)
                out_path = str(self._frame_dump_dir) + '/tx-frame-%04d.jpg' % sequence
                if dumped_pil is not None:
                    dumped_pil.save(out_path, 'JPEG', quality=85)
                elif dumped_qimg is not None:
                    dumped_qimg.save(out_path, 'JPEG', 85)
        except Exception as exc:
            self._error = str(exc)

    def get_latest_frame(self):
        with self._lock:
            return self._latest

    def get_original_frame(self):
        with self._lock:
            return self._original

    def get_stage_stats(self):
        now = time.monotonic()
        with self._lock:
            recent = [t for t in self._encode_times if now - t <= 2.0]
            enc_fps = (
                (len(recent) - 1) / (recent[-1] - recent[0])
                if len(recent) >= 2 and recent[-1] > recent[0]
                else (float(len(recent)) / 2.0 if recent else 0.0)
            )
            total_pkts = self.video_packets_sent + self.idle_packets_sent
            video_duty = 100.0 * self.video_packets_sent / max(1, total_pkts)
            avg_bytes = self.encoded_bytes / max(1, self.encoded_frames)
            return {
                'mode': self._mode,
                'source_label': self._camera_label,
                'capture_size': self._capture_size,
                'tx_size': self._tx_size,
                'target_fps': self._fps,
                'encode_fps': enc_fps,
                'encoded_frames': self.encoded_frames,
                'dropped_frames': self.dropped_frames,
                'oversize_frames': self.oversize_frames,
                'last_quality': self._last_quality,
                'target_quality': self._quality,
                'last_bytes': self._last_size,
                'avg_bytes': avg_bytes,
                'max_bytes': self._max_bytes,
                'last_encode_ms': self.last_encode_ms,
                'session': self._session,
                'last_sequence': self.last_sequence,
                'last_parts': self.last_parts_count,
                'last_crc_hex': f'0x{self.last_packet_crc:08x}',
                'queue_depth': len(self._queue),
                'credit_bytes': self._credit_bytes,
                'last_credit_avail': self.last_credit_avail,
                'sent_packets': self.sent_packets,
                'video_packets': self.video_packets_sent,
                'idle_packets': self.idle_packets_sent,
                'video_duty_pct': video_duty,
                'error': self._error,
            }

    def get_status(self):
        if self._error:
            return self._error
        if self._last_frame and time.monotonic() - self._last_frame > 3:
            return 'Camera image lost: check whether another program is using the camera'
        cw, ch = self._capture_size
        tw, th = self._tx_size
        return (
            f'{self._camera_label} | Original {cw}x{ch} | Over the air {tw}x{th}, target {self._fps} fps'
            f' | JPEG quality {self._last_quality}, {self._last_size / 1024:.1f}KB'
            f' | Encoded {self.encoded_frames} | Dropped (overload) {self.dropped_frames} | Too large, not sent {self.oversize_frames}'
        )

    def work(self, input_items, output_items):
        out = output_items[0]
        if self._consumed_bytes is not None:
            # Limit bytes ahead of the actual hardware consumer, even when the OS
            # rounds GNU Radio buffers up to 64 KiB. The radio remains the clock.
            credit = self._credit_bytes + int(self._consumed_bytes()) - int(self.nitems_written(0))
            wait_until = time.monotonic() + 0.05
            while credit <= 0 and time.monotonic() < wait_until:
                time.sleep(0.001)
                credit = self._credit_bytes + int(self._consumed_bytes()) - int(self.nitems_written(0))
            self.last_credit_avail = max(0, credit)
            if credit <= 0:
                return 0
            out = out[:min(len(out), 4096, credit)]
        written = 0
        while written < len(out):
            if self._position == len(self._pending):
                with self._lock:
                    if self._queue:
                        self._pending = self._queue.popleft()
                        n_pkts = len(self._pending) // WIRE_SIZE
                        self.video_packets_sent += n_pkts
                    else:
                        self._pending = self._idle
                        n_pkts = len(self._pending) // WIRE_SIZE
                        self.idle_packets_sent += n_pkts
                self._position = 0
                self.sent_packets += n_pkts
            count = min(len(out) - written, len(self._pending) - self._position)
            out[written:written + count] = np.frombuffer(
                self._pending, dtype=np.uint8, count=count, offset=self._position
            )
            written += count
            self._position += count
        return written
