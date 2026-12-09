"""Shared protocol, framing, I/O workers, and Qt bridge for QPSK live video."""
import hmac
import io
import os
import queue
import socket
import shutil
import struct
import subprocess
import threading
import time
import zlib

import numpy as np

try:
    from PIL import Image, ImageFilter
    _PIL_LANCZOS = Image.Resampling.LANCZOS if hasattr(Image, 'Resampling') else Image.LANCZOS
except ImportError:
    Image = None
    ImageFilter = None
    _PIL_LANCZOS = None

try:
    from PyQt5 import QtCore, QtGui, QtWidgets, QtMultimedia
    HAS_PYQT5 = True
except ImportError:
    QtCore = QtGui = QtWidgets = QtMultimedia = None
    HAS_PYQT5 = False

SYNC = bytes.fromhex('acdda4e2f28c20fc')
VERSION = 1
KIND_IDLE = 0
KIND_VIDEO = 1
HEADER = struct.Struct('!BBHIIHH')
PAYLOAD = 768
WIRE_SIZE = len(SYNC) + HEADER.size + PAYLOAD + 4
MAX_UNIT = 256 * 1024
MAX_PARTS = (MAX_UNIT + 4 + PAYLOAD - 1) // PAYLOAD
IDLE_PAYLOAD = np.random.default_rng(1407).integers(0, 256, PAYLOAD, dtype=np.uint8).tobytes()

DEFAULT_ANDROID_BIND = '127.0.0.1'
DEFAULT_ANDROID_PORT = 4701
DEFAULT_ANDROID_MAX_FRAME = 200000


def packet(kind, session, sequence, index, count, payload):
    """Pack one 796-byte Version-1 wire packet with SYNC header and CRC32."""
    if len(payload) > PAYLOAD:
        raise ValueError('Payload too large')
    body = HEADER.pack(VERSION, kind, len(payload), session, sequence, index, count)
    body += payload.ljust(PAYLOAD, b'\0')
    return SYNC + body + struct.pack('!I', zlib.crc32(body) & 0xffffffff)


def idle_packet(session):
    """Build a Version-1 idle filler packet for the given session."""
    return packet(KIND_IDLE, session, 0, 0, 1, IDLE_PAYLOAD)


def split_unit(data, session, sequence):
    """Prepend unit CRC32 to JPEG bytes and split into 796-byte wire packets."""
    if not 0 < len(data) <= MAX_UNIT:
        raise ValueError('Invalid compressed frame size')
    unit = struct.pack('!I', zlib.crc32(data) & 0xffffffff) + data
    count = (len(unit) + PAYLOAD - 1) // PAYLOAD
    return [
        packet(KIND_VIDEO, session, sequence, i, count, unit[i * PAYLOAD:(i + 1) * PAYLOAD])
        for i in range(count)
    ]


def newer(a, b):
    """Return True if 32-bit unsigned sequence *a* is newer than *b*."""
    return 0 < ((a - b) & 0xffffffff) < 0x80000000


class BitDeframer:
    """Search all eight bit alignments; never assumes scheduler byte alignment."""

    def __init__(self):
        self.bits = np.empty(0, dtype=np.uint8)
        self.bad_crc = 0
        self.valid_packets = 0
        self.video_packets = 0
        self.idle_packets = 0
        self.last_bit_phase = None
        self.last_header = None

    def feed(self, bits):
        self.bits = np.concatenate((self.bits, np.asarray(bits, dtype=np.uint8) & 1))
        records = []
        offset = 0
        while len(self.bits) - offset >= 64:
            view = self.bits[offset:]
            best = None
            for phase in range(8):
                pos = np.packbits(view[phase:]).tobytes().find(SYNC)
                if pos >= 0:
                    at = pos * 8 + phase
                    if best is None or at < best:
                        best = at
            if best is None:
                offset = len(self.bits) - 63
                break
            start = offset + best
            if len(self.bits) - start < WIRE_SIZE * 8:
                offset = start
                break
            raw = np.packbits(self.bits[start:start + WIRE_SIZE * 8]).tobytes()
            body = raw[8:-4]
            crc_val = int.from_bytes(raw[-4:], 'big')
            if zlib.crc32(body) & 0xffffffff != crc_val:
                self.bad_crc += 1
                offset = start + 1
                continue
            version, kind, size, session, sequence, index, count = HEADER.unpack(body[:HEADER.size])
            if (
                version != VERSION
                or kind not in (KIND_IDLE, KIND_VIDEO)
                or size > PAYLOAD
                or not 1 <= count <= MAX_PARTS
                or not 0 <= index < count
                or (kind == KIND_VIDEO and (size == 0 or (index < count - 1 and size != PAYLOAD)))
            ):
                offset = start + 1
                continue
            self.last_bit_phase = int(start % 8)
            self.last_header = {
                'kind': int(kind),
                'size': int(size),
                'session': int(session),
                'sequence': int(sequence),
                'index': int(index),
                'count': int(count),
                'crc_hex': f'0x{crc_val:08x}',
            }
            records.append((kind, session, sequence, index, count, body[HEADER.size:HEADER.size + size]))
            self.valid_packets += 1
            if kind == KIND_IDLE:
                self.idle_packets += 1
            else:
                self.video_packets += 1
            offset = start + WIRE_SIZE * 8
        if offset:
            self.bits = self.bits[offset:].copy()
        return records


class UnitAssembler:
    """Keep at most one bounded video frame; newer frames supersede incomplete ones."""

    def __init__(self):
        self.session = None
        self.sequence = None
        self.parts = {}
        self.count = 0
        self.complete = False
        self.deadline = 0
        self.lost_units = 0
        self.duplicates = 0
        self.bad_units = 0
        self.idle_packets = 0
        self.units = 0
        self.last_unit_bytes = 0
        self.last_complete_seq = None
        self.last_complete_parts = 0

    def feed(self, record, now=None):
        now = time.monotonic() if now is None else now
        kind, session, sequence, index, count, data = record
        if kind == KIND_IDLE:
            self.idle_packets += 1
            if self.parts and now > self.deadline:
                self.parts.clear()
                self.complete = True
                self.lost_units += 1
            return None
        if session != self.session:
            self.session, self.sequence = session, None
            self.parts.clear()
        if self.sequence is None or newer(sequence, self.sequence):
            if self.sequence is not None:
                delta = (sequence - self.sequence) & 0xffffffff
                self.lost_units += delta - 1 + int(not self.complete)
            self.sequence = sequence
            self.count = count
            self.parts = {}
            self.complete = False
            self.deadline = now + 0.75
        elif sequence != self.sequence:
            return None
        if self.complete or index in self.parts:
            self.duplicates += 1
            return None
        if now > self.deadline or count != self.count:
            self.parts.clear()
            self.complete = True
            self.lost_units += 1
            return None
        self.parts[index] = data
        if len(self.parts) != self.count:
            return None
        raw = b''.join(self.parts[i] for i in range(self.count))
        done_parts = self.count
        self.parts.clear()
        self.complete = True
        if (
            len(raw) < 5
            or len(raw) - 4 > MAX_UNIT
            or zlib.crc32(raw[4:]) & 0xffffffff != int.from_bytes(raw[:4], 'big')
        ):
            self.bad_units += 1
            self.lost_units += 1
            return None
        self.units += 1
        self.last_unit_bytes = len(raw) - 4
        self.last_complete_seq = sequence
        self.last_complete_parts = done_parts
        return session, sequence, raw[4:]


def _pil_fit_size(src_w, src_h, max_w, max_h, upscale=True):
    """Compute aspect-preserving target dimensions within (max_w, max_h)."""
    if src_w <= 0 or src_h <= 0 or max_w <= 0 or max_h <= 0:
        return max(1, max_w), max(1, max_h)
    scale = min(max_w / float(src_w), max_h / float(src_h))
    if not upscale:
        scale = min(1.0, scale)
    return max(1, int(round(src_w * scale))), max(1, int(round(src_h * scale)))


def _jpeg_encode_ladder(target_q, init_sub):
    """Yield descending (quality, chroma_subsampling) steps for JPEG budget fitting."""
    specs = ((0, 68, 2), (1, 52, 5), (2, 42, 5))
    top_caps = {1: 80, 2: 70}
    seen = set()
    for sub, floor_q, step in specs:
        if sub < init_sub:
            continue
        start_q = target_q if sub == init_sub else min(target_q, top_caps[sub])
        if start_q < floor_q:
            if (start_q, sub) not in seen:
                seen.add((start_q, sub))
                yield start_q, sub
            continue
        q = start_q
        while q >= floor_q:
            if (q, sub) not in seen:
                seen.add((q, sub))
                yield q, sub
            q -= step
        if (floor_q, sub) not in seen:
            seen.add((floor_q, sub))
            yield floor_q, sub


def recv_exact_buffered(conn, buf, needed, stop_event, deadline=None):
    """Read *needed* bytes from *conn* using persistent *buf*, keeping partial bytes on timeout."""
    while len(buf) < needed and not stop_event.is_set():
        if deadline is not None and time.monotonic() >= deadline:
            return None
        try:
            chunk = conn.recv(max(1, needed - len(buf)))
        except socket.timeout:
            continue
        except OSError:
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    if len(buf) < needed:
        return None
    out = bytes(buf[:needed])
    del buf[:needed]
    return out


class AndroidTcpReceiver:
    """TCP length-prefixed JPEG receiver with bind control, token auth, and timeout-safe framing."""

    def __init__(
        self,
        port=DEFAULT_ANDROID_PORT,
        bind_host=DEFAULT_ANDROID_BIND,
        token='',
        on_frame=None,
        on_status=None,
        max_frame_bytes=DEFAULT_ANDROID_MAX_FRAME,
        handshake_timeout=5.0,
        frame_timeout=10.0,
        accept_timeout=0.5,
    ):
        self.port = int(port)
        self.bind_host = str(bind_host or DEFAULT_ANDROID_BIND)
        self.token_bytes = str(token or '').encode('utf-8')
        self.on_frame = on_frame
        self.on_status = on_status
        self.max_frame_bytes = int(max_frame_bytes)
        self.handshake_timeout = float(handshake_timeout)
        self.frame_timeout = float(frame_timeout)
        self.accept_timeout = float(accept_timeout)
        self.bound_port = self.port
        self._stop = threading.Event()
        self._sock = None
        self._thread = None

    def start(self):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((self.bind_host, self.port))
        sock.listen(1)
        sock.settimeout(self.accept_timeout)
        self.bound_port = sock.getsockname()[1]
        self._sock = sock
        self._stop.clear()
        if self.on_status:
            self.on_status(f'Android phone (TCP {self.bind_host}:{self.bound_port})')
        auth_note = ' (token required)' if self.token_bytes else ''
        print(
            f'[Live video] waiting for Android camera on tcp://{self.bind_host}:{self.bound_port}{auth_note}',
            flush=True,
        )
        if self.bind_host == '0.0.0.0' and not self.token_bytes:
            print(
                '[Live video] WARNING: --android-bind 0.0.0.0 without --android-token '
                'accepts unauthenticated frames from any peer',
                flush=True,
            )
        self._thread = threading.Thread(target=self._loop, name='android-jpeg', daemon=True)
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.0)
        self._thread = None

    def _serve_conn(self, conn, addr):
        conn.settimeout(self.accept_timeout)
        buf = bytearray()
        if self.token_bytes:
            got = recv_exact_buffered(
                conn,
                buf,
                len(self.token_bytes),
                self._stop,
                deadline=time.monotonic() + self.handshake_timeout,
            )
            if got is None or not hmac.compare_digest(got, self.token_bytes):
                print(f'[Live video] Android camera auth failed from {addr[0]}:{addr[1]}', flush=True)
                return
        while not self._stop.is_set():
            hdr = recv_exact_buffered(conn, buf, 4, self._stop)
            if hdr is None:
                break
            length = struct.unpack('!I', hdr)[0]
            if length <= 0 or length > self.max_frame_bytes:
                break
            jpeg = recv_exact_buffered(
                conn,
                buf,
                length,
                self._stop,
                deadline=time.monotonic() + self.frame_timeout,
            )
            if jpeg is None:
                break
            if self.on_frame is not None:
                self.on_frame(jpeg)

    def _loop(self):
        while not self._stop.is_set():
            sock = self._sock
            if sock is None:
                break
            try:
                conn, addr = sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            print(f'[Live video] Android camera connected from {addr[0]}:{addr[1]}', flush=True)
            if self.on_status:
                self.on_status(f'Android camera {addr[0]}:{addr[1]}')
            try:
                self._serve_conn(conn, addr)
            finally:
                try:
                    conn.close()
                except OSError:
                    pass
                if self.on_status and not self._stop.is_set():
                    self.on_status(f'Android phone (TCP {self.bind_host}:{self.bound_port})')
                print('[Live video] Android camera disconnected', flush=True)


class FfmpegFrameReader:
    """Background worker reading raw RGB24 frames from ffmpeg without blocking Qt."""

    def __init__(self, video_path, width, height, fps, cmd=None, on_error=None, queue_size=2):
        self.video_path = str(video_path or '')
        self.width = int(width)
        self.height = int(height)
        self.fps = int(fps)
        self.frame_bytes = self.width * self.height * 3
        self._cmd_override = list(cmd) if cmd is not None else None
        self._on_error = on_error
        self._queue = queue.Queue(maxsize=max(1, int(queue_size)))
        self._stop = threading.Event()
        self._proc = None
        self._thread = None
        self.ended_early = False

    def _build_cmd(self):
        if self._cmd_override is not None:
            return self._cmd_override
        vf = (
            f'scale={self.width}:{self.height}:force_original_aspect_ratio=decrease:flags=lanczos,'
            f'pad={self.width}:{self.height}:(ow-iw)/2:(oh-ih)/2,setsar=1'
        )
        return [
            'ffmpeg', '-hide_banner', '-loglevel', 'error',
            '-stream_loop', '-1', '-i', self.video_path,
            '-vf', vf, '-r', str(self.fps),
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-an', '-',
        ]

    def start(self):
        if self._cmd_override is None:
            if not self.video_path or not os.path.isfile(self.video_path):
                raise RuntimeError('Video file not found: ' + str(self.video_path))
            if shutil.which('ffmpeg') is None:
                raise RuntimeError('ffmpeg is required for --source-mode file')
        self.ended_early = False
        self._stop.clear()
        cmd = self._build_cmd()
        # Discard stderr via DEVNULL so a full stderr pipe can never deadlock ffmpeg.
        self._proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=self.frame_bytes * 4,
        )
        self._thread = threading.Thread(target=self._reader_loop, name='ffmpeg-reader', daemon=True)
        self._thread.start()

    def _read_one_frame(self, stream):
        buf = bytearray()
        while len(buf) < self.frame_bytes and not self._stop.is_set():
            chunk = stream.read(self.frame_bytes - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf) if len(buf) == self.frame_bytes else None

    def _reader_loop(self):
        proc = self._proc
        if proc is None or proc.stdout is None:
            return
        while not self._stop.is_set():
            try:
                frame = self._read_one_frame(proc.stdout)
            except (OSError, ValueError):
                frame = None
            if frame is None:
                if not self._stop.is_set():
                    self.ended_early = True
                    msg = 'ffmpeg ended early while reading ' + os.path.basename(self.video_path)
                    if self._on_error is not None:
                        self._on_error(msg)
                break
            while not self._stop.is_set():
                try:
                    self._queue.put(frame, timeout=0.1)
                    break
                except queue.Full:
                    continue

    def get_frame_nowait(self):
        try:
            return self._queue.get_nowait()
        except queue.Empty:
            return None

    def stop(self):
        self._stop.set()
        proc = self._proc
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=1.0)
                except Exception:
                    pass
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.0)
        self._thread = None
        if proc is not None and proc.stdout is not None:
            try:
                proc.stdout.close()
            except Exception:
                pass
        self._proc = None
        while True:
            try:
                self._queue.get_nowait()
            except queue.Empty:
                break


if HAS_PYQT5:
    def _qimage_to_pil(image):
        rgb = image if image.format() == QtGui.QImage.Format_RGB888 else image.convertToFormat(QtGui.QImage.Format_RGB888)
        w, h = rgb.width(), rgb.height()
        bpl = rgb.bytesPerLine()
        ptr = rgb.constBits()
        ptr.setsize(h * bpl)
        arr = np.frombuffer(ptr, dtype=np.uint8).reshape(h, bpl)[:, :w * 3].reshape(h, w, 3)
        return Image.fromarray(np.ascontiguousarray(arr), mode='RGB')

    def _pil_to_qpixmap(pil_img, dpr=1.0):
        rgb = pil_img if pil_img.mode == 'RGB' else pil_img.convert('RGB')
        w, h = rgb.size
        raw = rgb.tobytes()
        qimg = QtGui.QImage(raw, w, h, w * 3, QtGui.QImage.Format_RGB888).copy()
        pix = QtGui.QPixmap.fromImage(qimg)
        pix.setDevicePixelRatio(dpr)
        return pix

    def live_test_image(index, width, height):
        x = np.arange(width, dtype=np.uint16)[None, :]
        y = np.arange(height, dtype=np.uint16)[:, None]
        rgb = np.empty((height, width, 3), dtype=np.uint8)
        rgb[:, :, 0] = (x // 3 + index * 3) % 256
        rgb[:, :, 1] = (y // 2 + index * 2) % 256
        rgb[:, :, 2] = ((x + y) // 5) % 256
        left = (index * 7) % max(1, width - 50)
        rgb[height // 3:height // 3 + 40, left:left + 50] = (255, 230, 30)
        return QtGui.QImage(rgb.data, width, height, width * 3, QtGui.QImage.Format_RGB888).copy()

    def live_frame_image(frame):
        """Detach camera image, including the YUV formats common on Windows webcams."""
        if not frame.map(QtMultimedia.QAbstractVideoBuffer.ReadOnly):
            raise RuntimeError('Cannot read the camera video buffer')
        try:
            w, h, stride = frame.width(), frame.height(), frame.bytesPerLine()
            fmt = frame.pixelFormat()
            qfmt = QtMultimedia.QVideoFrame.imageFormatFromPixelFormat(fmt)
            if qfmt != QtGui.QImage.Format_Invalid:
                return QtGui.QImage(frame.bits(), w, h, stride, qfmt).copy()
            ptr = frame.bits()
            ptr.setsize(frame.mappedBytes())
            raw = np.frombuffer(ptr, dtype=np.uint8)
            VF = QtMultimedia.QVideoFrame
            if fmt == VF.Format_BGR24:
                rgb = raw[:h * stride].reshape(h, stride)[:, :w * 3].reshape(h, w, 3)[:, :, ::-1].copy()
            else:
                if fmt in (VF.Format_YUYV, VF.Format_UYVY):
                    a = raw[:h * stride].reshape(h, stride)[:, :w * 2].reshape(h, w // 2, 4)
                    yy = np.empty((h, w), dtype=np.float32)
                    if fmt == VF.Format_YUYV:
                        yy[:, 0::2] = a[:, :, 0]
                        yy[:, 1::2] = a[:, :, 2]
                        uu = a[:, :, 1].repeat(2, axis=1)
                        vv = a[:, :, 3].repeat(2, axis=1)
                    else:
                        yy[:, 0::2] = a[:, :, 1]
                        yy[:, 1::2] = a[:, :, 3]
                        uu = a[:, :, 0].repeat(2, axis=1)
                        vv = a[:, :, 2].repeat(2, axis=1)
                elif fmt in (VF.Format_NV12, VF.Format_NV21, VF.Format_YUV420P, VF.Format_YV12):
                    yy = raw[:h * stride].reshape(h, stride)[:, :w].astype(np.float32)
                    if fmt in (VF.Format_NV12, VF.Format_NV21):
                        cs = frame.bytesPerLine(1)
                        p = frame.bits(1)
                        p.setsize(cs * ((h + 1) // 2))
                        a = np.frombuffer(p, dtype=np.uint8).reshape((h + 1) // 2, cs)[:, :w].reshape((h + 1) // 2, w // 2, 2)
                        uu, vv = a[:, :, 0], a[:, :, 1]
                        if fmt == VF.Format_NV21:
                            uu, vv = vv, uu
                    else:
                        planes = []
                        for plane in (1, 2):
                            cs = frame.bytesPerLine(plane)
                            p = frame.bits(plane)
                            p.setsize(cs * ((h + 1) // 2))
                            planes.append(np.frombuffer(p, dtype=np.uint8).reshape((h + 1) // 2, cs)[:, :w // 2])
                        uu, vv = planes
                        if fmt == VF.Format_YV12:
                            uu, vv = vv, uu
                    uu = uu.repeat(2, axis=0).repeat(2, axis=1)[:h, :w]
                    vv = vv.repeat(2, axis=0).repeat(2, axis=1)[:h, :w]
                else:
                    raise RuntimeError('Unsupported camera pixel format: ' + str(fmt))
                c = yy - 16.0
                d = uu.astype(np.float32) - 128
                e = vv.astype(np.float32) - 128
                rgb = np.stack((1.164 * c + 1.596 * e, 1.164 * c - 0.392 * d - 0.813 * e, 1.164 * c + 2.017 * d), axis=2)
                rgb = np.ascontiguousarray(np.clip(rgb, 0, 255), dtype=np.uint8)
            return QtGui.QImage(rgb.data, w, h, w * 3, QtGui.QImage.Format_RGB888).copy()
        finally:
            frame.unmap()

    class LiveVideoSurface(QtMultimedia.QAbstractVideoSurface):
        frame_ready = QtCore.pyqtSignal(QtGui.QImage)
        problem = QtCore.pyqtSignal(str)

        def __init__(self, fps, parent=None):
            super().__init__(parent)
            self.period = 1.0 / fps
            self.due = 0
            self._image_lock = threading.Lock()
            self._latest_image = None
            self._image_serial = 0

        def supportedPixelFormats(self, handleType=QtMultimedia.QAbstractVideoBuffer.NoHandle):
            if handleType != QtMultimedia.QAbstractVideoBuffer.NoHandle:
                return []
            VF = QtMultimedia.QVideoFrame
            return [
                VF.Format_RGB32, VF.Format_ARGB32, VF.Format_ARGB32_Premultiplied,
                VF.Format_RGB24, VF.Format_BGR24, VF.Format_BGR32, VF.Format_BGRA32,
                VF.Format_YUYV, VF.Format_UYVY, VF.Format_NV12, VF.Format_NV21,
                VF.Format_YUV420P, VF.Format_YV12,
            ]

        def present(self, video_frame):
            now = time.monotonic()
            if now + 0.002 < self.due:
                return True
            if not self.due or now - self.due > self.period:
                self.due = now
            self.due += self.period
            frame = QtMultimedia.QVideoFrame(video_frame)
            try:
                image = live_frame_image(frame)
                if self.surfaceFormat().scanLineDirection() == QtMultimedia.QVideoSurfaceFormat.BottomToTop:
                    image = image.mirrored(False, True)
                with self._image_lock:
                    self._image_serial += 1
                    self._latest_image = (self._image_serial, image)
                return True
            except Exception as exc:
                self.problem.emit(str(exc))
                return False

    class LiveQtBridge(QtCore.QObject):
        """Shared Qt preview player, capture sources, and lifecycle bridge for TX and RX."""

        start_requested = QtCore.pyqtSignal()
        stop_requested = QtCore.pyqtSignal()
        android_jpeg = QtCore.pyqtSignal(QtCore.QByteArray)

        def __init__(self, block, role):
            super().__init__()
            self.block, self.role = block, role
            self.start_requested.connect(self.begin)
            self.stop_requested.connect(self.finish)
            self.android_jpeg.connect(self._on_android_jpeg)
            self._net_receiver = None
            self._file_reader = None
            self.panel = None
            self.camera = None
            self.video_timer = None
            self.capture_timer = None
            self.serial = None
            self.pixmap = None
            self._pil_image = None
            self.last_size = None
            self.test_index = 0
            self._stopping = False
            self._preview_kind = None
            self.sharpen_chk = None

        @QtCore.pyqtSlot()
        def begin(self):
            self._stopping = False
            try:
                self._make_player()
                if self.role == 'tx':
                    if self.block._mode == 'test':
                        self.capture_timer = QtCore.QTimer(self)
                        self.capture_timer.timeout.connect(self._test_tick)
                        self.capture_timer.start(max(1, round(1000 / self.block._fps)))
                        self._test_tick()
                    elif self.block._mode == 'file':
                        self._start_file()
                    elif self.block._mode == 'net':
                        self._start_net()
                    else:
                        self._start_camera()
            except Exception as exc:
                self.block._error = 'Start failed: ' + str(exc)
                print('[Live video] ' + self.block._error, flush=True)

        def _make_player(self):
            top = None
            for widget in QtWidgets.QApplication.topLevelWidgets():
                if getattr(widget, 'epy_block_1', None) is self.block or getattr(widget, 'epy_block_0', None) is self.block:
                    top = widget
                    break
            # The combined software graph shows the received video, so it has one player.
            if self.role == 'tx' and top is not None and hasattr(top, 'epy_block_0'):
                return
            if self.panel is None:
                self.panel = QtWidgets.QWidget()
                layout = QtWidgets.QVBoxLayout(self.panel)
                self.title = QtWidgets.QLabel(
                    'Transmitter: original camera image' if self.role == 'tx' else 'Receiver: live video'
                )
                self.title.setStyleSheet('font-size:17px;font-weight:600;padding:4px')
                layout.addWidget(self.title)
                controls = QtWidgets.QHBoxLayout()
                if self.role == 'tx':
                    self.preview_choice = QtWidgets.QComboBox()
                    self.preview_choice.addItems(['Original source image', 'Image sent over the air'])
                    controls.addWidget(self.preview_choice)
                self.enlarge = QtWidgets.QCheckBox('Fit to panel (HiDPI Lanczos)')
                self.enlarge.setChecked(True)
                self.enlarge.toggled.connect(self._on_display_opt_changed)
                controls.addWidget(self.enlarge)
                if self.role == 'rx':
                    self.sharpen_chk = QtWidgets.QCheckBox('Crisp detail enhance')
                    self.sharpen_chk.setChecked(True)
                    self.sharpen_chk.toggled.connect(self._on_display_opt_changed)
                    controls.addWidget(self.sharpen_chk)
                controls.addStretch(1)
                layout.addLayout(controls)
                self.picture = QtWidgets.QLabel(
                    'Waiting for the camera image...' if self.role == 'tx' else 'Waiting for received video...'
                )
                self.picture.setAlignment(QtCore.Qt.AlignCenter)
                self.picture.setMinimumSize(480, 360)
                self.picture.setSizePolicy(QtWidgets.QSizePolicy.Ignored, QtWidgets.QSizePolicy.Ignored)
                self.picture.setStyleSheet('background:#10151d;color:#dee8f5;font-size:20px')
                layout.addWidget(self.picture, 1)
                self.status = QtWidgets.QLabel(self.block.get_status())
                self.status.setWordWrap(True)
                layout.addWidget(self.status)
                if top is not None and hasattr(top, 'monitor_tabs_layout_0'):
                    top.monitor_tabs_layout_0.addWidget(self.panel)
                else:
                    self.panel.setWindowTitle('Live video player (built into the project)')
                    self.panel.resize(800, 650)
                    self.panel.show()
            self.video_timer = QtCore.QTimer(self)
            self.video_timer.timeout.connect(self.update_player)
            self.video_timer.start(25)

        @QtCore.pyqtSlot()
        def _on_display_opt_changed(self):
            self.last_size = None
            self.update_player()

        @QtCore.pyqtSlot()
        def update_player(self):
            original = self.role == 'tx' and self.preview_choice.currentIndex() == 0
            kind = 'original' if original else 'transmitted'
            if kind != self._preview_kind:
                self._preview_kind = kind
                self.serial = None
                self.last_size = None
                if self.role == 'tx':
                    self.title.setText(
                        'Transmitter: original source image'
                        if original
                        else 'Image sent over the air (the same JPEG as the receiver gets)'
                    )
            latest = self.block.get_original_frame() if original else self.block.get_latest_frame()
            if latest and latest[0] != self.serial:
                self.serial, payload = latest
                if Image is not None:
                    try:
                        if original:
                            self._pil_image = _qimage_to_pil(payload)
                        else:
                            with Image.open(io.BytesIO(payload)) as dec:
                                self._pil_image = dec.convert('RGB')
                        self.pixmap = None
                        self.last_size = None
                        if self.role == 'rx':
                            self.block.displayed_frames += 1
                    except Exception:
                        self.block._error = 'The received image cannot be decoded'
                else:
                    image = payload if original else QtGui.QImage.fromData(payload, 'JPEG')
                    if image.isNull():
                        self.block._error = 'The received image cannot be decoded'
                    else:
                        self.pixmap = QtGui.QPixmap.fromImage(image)
                        self._pil_image = None
                        self.last_size = None
                        if self.role == 'rx':
                            self.block.displayed_frames += 1
            size = self.picture.size()
            if size.width() > 0 and size.height() > 0:
                dpr = max(1.0, float(self.picture.devicePixelRatioF()))
                sharpen = bool(self.sharpen_chk is not None and self.sharpen_chk.isChecked())
                render_key = (size.width(), size.height(), round(dpr, 3), self.enlarge.isChecked(), sharpen)
                if render_key != self.last_size:
                    if Image is not None and self._pil_image is not None:
                        src_w, src_h = self._pil_image.size
                        log_w, log_h = _pil_fit_size(src_w, src_h, size.width(), size.height(), upscale=self.enlarge.isChecked())
                        phys_w = max(1, int(round(log_w * dpr)))
                        phys_h = max(1, int(round(log_h * dpr)))
                        rendered = (
                            self._pil_image
                            if (phys_w, phys_h) == (src_w, src_h)
                            else self._pil_image.resize((phys_w, phys_h), _PIL_LANCZOS)
                        )
                        if sharpen and ImageFilter is not None:
                            rendered = rendered.filter(ImageFilter.UnsharpMask(radius=1.1, percent=65, threshold=2))
                        self.picture.setPixmap(_pil_to_qpixmap(rendered, dpr=dpr))
                        self.last_size = render_key
                    elif self.pixmap is not None:
                        src_w, src_h = self.pixmap.width(), self.pixmap.height()
                        log_w, log_h = _pil_fit_size(src_w, src_h, size.width(), size.height(), upscale=self.enlarge.isChecked())
                        phys_w = max(1, int(round(log_w * dpr)))
                        phys_h = max(1, int(round(log_h * dpr)))
                        pix = self.pixmap.scaled(phys_w, phys_h, QtCore.Qt.KeepAspectRatio, QtCore.Qt.SmoothTransformation)
                        pix.setDevicePixelRatio(dpr)
                        self.picture.setPixmap(pix)
                        self.last_size = render_key
            self.status.setText(self.block.get_status())

        def _test_tick(self):
            self.block.accept_image(live_test_image(self.test_index, self.block._width, self.block._height))
            self.test_index += 1

        def _on_android_jpeg(self, data):
            image = QtGui.QImage.fromData(bytes(data), 'JPEG')
            if image.isNull():
                self.block._error = 'Android JPEG could not be decoded'
                return
            self.block.accept_image(image)

        def _start_net(self):
            port = int(self.block._listen_port)
            bind_host = getattr(self.block, '_listen_bind', DEFAULT_ANDROID_BIND)
            token = getattr(self.block, '_listen_token', '')

            def _set_label(label):
                self.block._camera_label = label

            self._net_receiver = AndroidTcpReceiver(
                port=port,
                bind_host=bind_host,
                token=token,
                on_frame=lambda jpeg: self.android_jpeg.emit(QtCore.QByteArray(jpeg)),
                on_status=_set_label,
            )
            self._net_receiver.start()

        def _on_ffmpeg_error(self, msg):
            self.block._error = msg
            print('[Live video] ' + msg, flush=True)

        def _start_file(self):
            path = self.block._video_path
            self._file_reader = FfmpegFrameReader(
                video_path=path,
                width=self.block._width,
                height=self.block._height,
                fps=self.block._fps,
                on_error=self._on_ffmpeg_error,
            )
            self._file_reader.start()
            self.block._camera_label = 'MP4 file: ' + os.path.basename(path)
            print('[Live video] streaming file ' + path, flush=True)
            self.capture_timer = QtCore.QTimer(self)
            self.capture_timer.timeout.connect(self._file_tick)
            self.capture_timer.start(max(1, round(1000 / self.block._fps)))
            self._file_tick()

        def _file_tick(self):
            if self._stopping or self._file_reader is None:
                return
            data = self._file_reader.get_frame_nowait()
            if data is None:
                if self._file_reader.ended_early and self.capture_timer:
                    self.capture_timer.stop()
                return
            image = QtGui.QImage(
                data, self.block._width, self.block._height,
                self.block._width * 3, QtGui.QImage.Format_RGB888,
            ).copy()
            self.block.accept_image(image)

        def _start_camera(self):
            devices = QtMultimedia.QCameraInfo.availableCameras()
            name = self.block._camera
            if name.lower() == 'default':
                if not devices:
                    raise RuntimeError('No camera found: check the connection and the Windows camera permission')
                info = QtMultimedia.QCameraInfo.defaultCamera()
                if info.isNull():
                    info = devices[0]
            else:
                info = next((d for d in devices if d.description() == name or d.deviceName() == name), None)
                if info is None:
                    raise RuntimeError('Camera not found: ' + name + '; available: ' + ', '.join(d.description() for d in devices))
            self.block._camera_label = info.description()
            self.camera = QtMultimedia.QCamera(info, self)
            self.surface = LiveVideoSurface(self.block._fps, self)
            self._camera_serial = None
            self.capture_timer = QtCore.QTimer(self)
            self.capture_timer.timeout.connect(self.poll_camera)
            self.capture_timer.start(max(10, round(500 / self.block._fps)))
            self.surface.problem.connect(self.camera_problem)
            self.camera.setViewfinder(self.surface)
            self.camera.error.connect(lambda code: self.camera_problem(self.camera.errorString() if self.camera else ''))
            self.camera.statusChanged.connect(self.camera_status)
            self._camera_configured = False
            self.camera.load()

        def camera_status(self, status):
            if self._stopping:
                return
            if status == QtMultimedia.QCamera.LoadedStatus and not self._camera_configured:
                self._camera_configured = True
                formats = self.surface.supportedPixelFormats()
                settings = [s for s in self.camera.supportedViewfinderSettings() if s.pixelFormat() in formats]
                if settings:
                    # Use an actual supported mode; never force an unsupported camera size.
                    def rank(s):
                        size = s.resolution()
                        target_w = max(1280, self.block._width)
                        target_h = max(720, self.block._height)
                        return (
                            size.width() < target_w or size.height() < target_h,
                            abs(size.width() - target_w) + abs(size.height() - target_h),
                            -s.maximumFrameRate(),
                        )
                    self.camera.setViewfinderSettings(min(settings, key=rank))
                QtCore.QTimer.singleShot(0, self.camera.start)

        @QtCore.pyqtSlot(QtGui.QImage)
        def camera_frame(self, image):
            if not self._stopping:
                self.block.accept_image(image)

        @QtCore.pyqtSlot()
        def poll_camera(self):
            with self.surface._image_lock:
                latest = self.surface._latest_image
            if latest is not None and latest[0] != self._camera_serial:
                self._camera_serial = latest[0]
                self.camera_frame(latest[1])

        @QtCore.pyqtSlot(str)
        def camera_problem(self, message):
            if not self._stopping:
                self.block._error = 'Camera: ' + message
                print('[Live camera] ' + message, flush=True)

        @QtCore.pyqtSlot()
        def finish(self):
            self._stopping = True
            if self.capture_timer:
                self.capture_timer.stop()
            if self.video_timer:
                self.video_timer.stop()
            if self._net_receiver is not None:
                self._net_receiver.stop()
                self._net_receiver = None
            if self._file_reader is not None:
                self._file_reader.stop()
                self._file_reader = None
            if self.camera:
                self.camera.stop()
                self.camera.unload()
                self.camera.deleteLater()
                self.camera = None


def clear_qt_layout(layout):
    """Remove and schedule deletion of all widget items inside a Qt layout."""
    while layout.count():
        item = layout.takeAt(0)
        w = item.widget()
        if w is not None:
            w.setParent(None)
            w.deleteLater()


def set_state_badge(badge_widget, text, state='stopped'):
    """Style a QLabel state badge consistently across QPSK TX/RX windows."""
    styles = {
        'running': ('#0f2d22', '#22c55e', '#d1fae5'),
        'done': ('#1e3a5f', '#38bdf8', '#e0f2fe'),
        'stopped': ('#1e293b', '#64748b', '#cbd5e1'),
    }
    bg, border, fg = styles.get(state, styles['stopped'])
    badge_widget.setText(text)
    badge_widget.setStyleSheet(
        f'background:{bg}; color:{fg}; border:1px solid {border}; '
        f'border-radius:5px; padding:4px 8px; font-family:monospace; font-weight:700; font-size:11px;'
    )
