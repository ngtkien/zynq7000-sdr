"""Version 1 live JPEG video transport, independent of the old file protocol."""
import collections
import io
import json
import os
import secrets
import shutil
import socket
import struct
import subprocess
import threading
import time
import zlib
import numpy as np
from PyQt5 import QtCore, QtGui, QtWidgets, QtMultimedia

try:
    from PIL import Image
    _PIL_LANCZOS = Image.Resampling.LANCZOS if hasattr(Image, 'Resampling') else Image.LANCZOS
except ImportError:
    Image = None
    _PIL_LANCZOS = None

SYNC = bytes.fromhex('acdda4e2f28c20fc')
HEADER = struct.Struct('!BBHIIHH')
PAYLOAD = 768
WIRE_SIZE = len(SYNC) + HEADER.size + PAYLOAD + 4
MAX_UNIT = 256 * 1024
MAX_PARTS = (MAX_UNIT + 4 + PAYLOAD - 1) // PAYLOAD
IDLE_PAYLOAD = np.random.default_rng(1407).integers(0, 256, PAYLOAD, dtype=np.uint8).tobytes()


def packet(kind, session, sequence, index, count, payload):
    if len(payload) > PAYLOAD:
        raise ValueError('Payload too large')
    body = HEADER.pack(1, kind, len(payload), session, sequence, index, count)
    body += payload.ljust(PAYLOAD, b'\0')
    return SYNC + body + struct.pack('!I', zlib.crc32(body) & 0xffffffff)


def idle_packet(session):
    return packet(0, session, 0, 0, 1, IDLE_PAYLOAD)


def split_unit(data, session, sequence):
    if not 0 < len(data) <= MAX_UNIT:
        raise ValueError('Invalid compressed frame size')
    unit = struct.pack('!I', zlib.crc32(data) & 0xffffffff) + data
    count = (len(unit) + PAYLOAD - 1) // PAYLOAD
    return [packet(1, session, sequence, i, count, unit[i*PAYLOAD:(i+1)*PAYLOAD])
            for i in range(count)]


def newer(a, b):
    return 0 < ((a - b) & 0xffffffff) < 0x80000000


class BitDeframer:
    """Search all eight bit alignments; never assumes scheduler byte alignment."""
    def __init__(self):
        self.bits = np.empty(0, dtype=np.uint8)
        self.bad_crc = 0
        self.valid_packets = 0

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
            raw = np.packbits(self.bits[start:start+WIRE_SIZE*8]).tobytes()
            body = raw[8:-4]
            if zlib.crc32(body) & 0xffffffff != int.from_bytes(raw[-4:], 'big'):
                self.bad_crc += 1
                offset = start + 1
                continue
            version, kind, size, session, sequence, index, count = HEADER.unpack(body[:HEADER.size])
            if (version != 1 or kind not in (0, 1) or size > PAYLOAD
                    or not 1 <= count <= MAX_PARTS or not 0 <= index < count
                    or (kind == 1 and (size == 0 or (index < count-1 and size != PAYLOAD)))):
                offset = start + 1
                continue
            records.append((kind, session, sequence, index, count, body[HEADER.size:HEADER.size+size]))
            self.valid_packets += 1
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

    def feed(self, record, now=None):
        now = time.monotonic() if now is None else now
        kind, session, sequence, index, count, data = record
        if kind == 0:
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
        self.parts.clear()
        self.complete = True
        if len(raw) < 5 or len(raw)-4 > MAX_UNIT or zlib.crc32(raw[4:]) & 0xffffffff != int.from_bytes(raw[:4], 'big'):
            self.bad_units += 1
            self.lost_units += 1
            return None
        self.units += 1
        return session, sequence, raw[4:]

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


def _pil_fit_size(src_w, src_h, max_w, max_h, upscale=True):
    if src_w <= 0 or src_h <= 0 or max_w <= 0 or max_h <= 0:
        return max(1, max_w), max(1, max_h)
    scale = min(max_w / float(src_w), max_h / float(src_h))
    if not upscale:
        scale = min(1.0, scale)
    return max(1, int(round(src_w * scale))), max(1, int(round(src_h * scale)))


def _jpeg_encode_ladder(target_q, init_sub):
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


def live_test_image(index, width, height):
    x=np.arange(width,dtype=np.uint16)[None,:]
    y=np.arange(height,dtype=np.uint16)[:,None]
    rgb=np.empty((height,width,3),dtype=np.uint8)
    rgb[:,:,0]=(x//3+index*3)%256
    rgb[:,:,1]=(y//2+index*2)%256
    rgb[:,:,2]=((x+y)//5)%256
    left=(index*7)%max(1,width-50)
    rgb[height//3:height//3+40,left:left+50]=(255,230,30)
    return QtGui.QImage(rgb.data,width,height,width*3,QtGui.QImage.Format_RGB888).copy()


def live_frame_image(frame):
    """Detach camera image, including the YUV formats common on Windows webcams."""
    if not frame.map(QtMultimedia.QAbstractVideoBuffer.ReadOnly):
        raise RuntimeError('Cannot read the camera video buffer')
    try:
        w,h,stride=frame.width(),frame.height(),frame.bytesPerLine()
        fmt=frame.pixelFormat()
        qfmt=QtMultimedia.QVideoFrame.imageFormatFromPixelFormat(fmt)
        if qfmt!=QtGui.QImage.Format_Invalid:
            return QtGui.QImage(frame.bits(),w,h,stride,qfmt).copy()
        ptr=frame.bits();ptr.setsize(frame.mappedBytes())
        raw=np.frombuffer(ptr,dtype=np.uint8)
        VF=QtMultimedia.QVideoFrame
        if fmt==VF.Format_BGR24:
            rgb=raw[:h*stride].reshape(h,stride)[:,:w*3].reshape(h,w,3)[:,:,::-1].copy()
        else:
            if fmt in (VF.Format_YUYV,VF.Format_UYVY):
                a=raw[:h*stride].reshape(h,stride)[:,:w*2].reshape(h,w//2,4)
                yy=np.empty((h,w),dtype=np.float32)
                if fmt==VF.Format_YUYV:
                    yy[:,0::2]=a[:,:,0];yy[:,1::2]=a[:,:,2]
                    uu=a[:,:,1].repeat(2,axis=1);vv=a[:,:,3].repeat(2,axis=1)
                else:
                    yy[:,0::2]=a[:,:,1];yy[:,1::2]=a[:,:,3]
                    uu=a[:,:,0].repeat(2,axis=1);vv=a[:,:,2].repeat(2,axis=1)
            elif fmt in (VF.Format_NV12,VF.Format_NV21,VF.Format_YUV420P,VF.Format_YV12):
                yy=raw[:h*stride].reshape(h,stride)[:,:w].astype(np.float32)
                if fmt in (VF.Format_NV12,VF.Format_NV21):
                    cs=frame.bytesPerLine(1)
                    p=frame.bits(1);p.setsize(cs*((h+1)//2))
                    a=np.frombuffer(p,dtype=np.uint8).reshape((h+1)//2,cs)[:,:w].reshape((h+1)//2,w//2,2)
                    uu,vv=a[:,:,0],a[:,:,1]
                    if fmt==VF.Format_NV21:uu,vv=vv,uu
                else:
                    planes=[]
                    for plane in (1,2):
                        cs=frame.bytesPerLine(plane)
                        p=frame.bits(plane);p.setsize(cs*((h+1)//2))
                        planes.append(np.frombuffer(p,dtype=np.uint8).reshape((h+1)//2,cs)[:,:w//2])
                    uu,vv=planes
                    if fmt==VF.Format_YV12:uu,vv=vv,uu
                uu=uu.repeat(2,axis=0).repeat(2,axis=1)[:h,:w]
                vv=vv.repeat(2,axis=0).repeat(2,axis=1)[:h,:w]
            else:
                raise RuntimeError('Unsupported camera pixel format: '+str(fmt))
            c=yy-16.0;d=uu.astype(np.float32)-128;e=vv.astype(np.float32)-128
            rgb=np.stack((1.164*c+1.596*e,1.164*c-.392*d-.813*e,1.164*c+2.017*d),axis=2)
            rgb=np.ascontiguousarray(np.clip(rgb,0,255),dtype=np.uint8)
        return QtGui.QImage(rgb.data,w,h,w*3,QtGui.QImage.Format_RGB888).copy()
    finally:
        frame.unmap()


class LiveVideoSurface(QtMultimedia.QAbstractVideoSurface):
    frame_ready=QtCore.pyqtSignal(QtGui.QImage)
    problem=QtCore.pyqtSignal(str)

    def __init__(self,fps,parent=None):
        super().__init__(parent)
        self.period=1.0/fps
        self.due=0
        self._image_lock=threading.Lock()
        self._latest_image=None
        self._image_serial=0

    def supportedPixelFormats(self,handleType=QtMultimedia.QAbstractVideoBuffer.NoHandle):
        if handleType!=QtMultimedia.QAbstractVideoBuffer.NoHandle:return []
        VF=QtMultimedia.QVideoFrame
        return [VF.Format_RGB32,VF.Format_ARGB32,VF.Format_ARGB32_Premultiplied,
                VF.Format_RGB24,VF.Format_BGR24,VF.Format_BGR32,VF.Format_BGRA32,
                VF.Format_YUYV,VF.Format_UYVY,VF.Format_NV12,VF.Format_NV21,
                VF.Format_YUV420P,VF.Format_YV12]

    def present(self,video_frame):
        now=time.monotonic()
        if now+0.002<self.due:return True
        if not self.due or now-self.due>self.period:self.due=now
        self.due+=self.period
        frame=QtMultimedia.QVideoFrame(video_frame)
        try:
            image=live_frame_image(frame)
            if self.surfaceFormat().scanLineDirection()==QtMultimedia.QVideoSurfaceFormat.BottomToTop:
                image=image.mirrored(False,True)
            with self._image_lock:
                self._image_serial+=1
                self._latest_image=(self._image_serial,image)
            return True
        except Exception as exc:
            self.problem.emit(str(exc))
            return False


class LiveQtBridge(QtCore.QObject):
    start_requested=QtCore.pyqtSignal()
    stop_requested=QtCore.pyqtSignal()
    android_jpeg=QtCore.pyqtSignal(QtCore.QByteArray)

    def __init__(self,block,role):
        super().__init__()
        self.block,self.role=block,role
        self.start_requested.connect(self.begin)
        self.stop_requested.connect(self.finish)
        self.android_jpeg.connect(self._on_android_jpeg)
        self._net_stop=None
        self._net_sock=None
        self._net_thread=None
        self.panel=None
        self.camera=None
        self.ffmpeg=None
        self.video_timer=None
        self.capture_timer=None
        self.serial=None
        self.pixmap=None
        self._pil_image=None
        self.last_size=None
        self.test_index=0
        self._stopping=False
        self._preview_kind=None
        self._frame_bytes=0

    @QtCore.pyqtSlot()
    def begin(self):
        self._stopping=False
        try:
            self._make_player()
            if self.role=='tx':
                if self.block._mode=='test':
                    self.capture_timer=QtCore.QTimer(self)
                    self.capture_timer.timeout.connect(self._test_tick)
                    self.capture_timer.start(max(1,round(1000/self.block._fps)))
                    self._test_tick()
                elif self.block._mode=='file':
                    self._start_file()
                elif self.block._mode=='net':
                    self._start_net()
                else:
                    self._start_camera()
        except Exception as exc:
            self.block._error='Start failed: '+str(exc)
            print('[Live video] '+self.block._error,flush=True)

    def _make_player(self):
        top=None
        for widget in QtWidgets.QApplication.topLevelWidgets():
            if getattr(widget,'epy_block_1',None) is self.block or getattr(widget,'epy_block_0',None) is self.block:
                top=widget;break
        # The combined software graph shows the received video, so it has one player.
        if self.role=='tx' and top is not None and hasattr(top,'epy_block_0'):
            return
        if self.panel is None:
            self.panel=QtWidgets.QWidget()
            layout=QtWidgets.QVBoxLayout(self.panel)
            self.title=QtWidgets.QLabel('Transmitter: original camera image' if self.role=='tx' else 'Receiver: live video')
            self.title.setStyleSheet('font-size:17px;font-weight:600;padding:4px')
            layout.addWidget(self.title)
            controls=QtWidgets.QHBoxLayout()
            if self.role=='tx':
                self.preview_choice=QtWidgets.QComboBox()
                self.preview_choice.addItems(['Original source image','Image sent over the air'])
                controls.addWidget(self.preview_choice)
            self.enlarge=QtWidgets.QCheckBox('Fit to panel (HiDPI Lanczos)')
            self.enlarge.setChecked(True)
            self.enlarge.toggled.connect(self._on_display_opt_changed)
            controls.addWidget(self.enlarge)
            controls.addStretch(1)
            layout.addLayout(controls)
            self.picture=QtWidgets.QLabel('Waiting for the camera image...' if self.role=='tx' else 'Waiting for received video...')
            self.picture.setAlignment(QtCore.Qt.AlignCenter)
            self.picture.setMinimumSize(480,360)
            self.picture.setSizePolicy(QtWidgets.QSizePolicy.Ignored,QtWidgets.QSizePolicy.Ignored)
            self.picture.setStyleSheet('background:#10151d;color:#dee8f5;font-size:20px')
            layout.addWidget(self.picture,1)
            self.status=QtWidgets.QLabel(self.block.get_status())
            self.status.setWordWrap(True)
            layout.addWidget(self.status)
            if top is not None and hasattr(top,'monitor_tabs_layout_0'):
                top.monitor_tabs_layout_0.addWidget(self.panel)
            else:
                self.panel.setWindowTitle('Live video player (built into the project)')
                self.panel.resize(800,650)
                self.panel.show()
        self.video_timer=QtCore.QTimer(self)
        self.video_timer.timeout.connect(self.update_player)
        self.video_timer.start(25)

    @QtCore.pyqtSlot()
    def _on_display_opt_changed(self):
        self.last_size=None
        self.update_player()

    @QtCore.pyqtSlot()
    def update_player(self):
        original=self.role=='tx' and self.preview_choice.currentIndex()==0
        kind='original' if original else 'transmitted'
        if kind!=self._preview_kind:
            self._preview_kind=kind;self.serial=None;self.last_size=None
            if self.role=='tx':self.title.setText('Transmitter: original source image' if original else 'Image sent over the air (the same JPEG as the receiver gets)')
        latest=self.block.get_original_frame() if original else self.block.get_latest_frame()
        if latest and latest[0]!=self.serial:
            self.serial,payload=latest
            if Image is not None:
                try:
                    if original:
                        self._pil_image=_qimage_to_pil(payload)
                    else:
                        with Image.open(io.BytesIO(payload)) as dec:
                            self._pil_image=dec.convert('RGB')
                    self.pixmap=None
                    self.last_size=None
                    if self.role=='rx':self.block.displayed_frames+=1
                except Exception:
                    self.block._error='The received image cannot be decoded'
            else:
                image=payload if original else QtGui.QImage.fromData(payload,'JPEG')
                if image.isNull():
                    self.block._error='The received image cannot be decoded'
                else:
                    self.pixmap=QtGui.QPixmap.fromImage(image)
                    self._pil_image=None
                    self.last_size=None
                    if self.role=='rx':self.block.displayed_frames+=1
        size=self.picture.size()
        if size.width()>0 and size.height()>0:
            dpr=max(1.0,float(self.picture.devicePixelRatioF()))
            render_key=(size.width(),size.height(),round(dpr,3),self.enlarge.isChecked())
            if render_key!=self.last_size:
                if Image is not None and self._pil_image is not None:
                    src_w,src_h=self._pil_image.size
                    log_w,log_h=_pil_fit_size(src_w,src_h,size.width(),size.height(),upscale=self.enlarge.isChecked())
                    phys_w=max(1,int(round(log_w*dpr)))
                    phys_h=max(1,int(round(log_h*dpr)))
                    scaled=self._pil_image if (phys_w,phys_h)==(src_w,src_h) else self._pil_image.resize((phys_w,phys_h),_PIL_LANCZOS)
                    self.picture.setPixmap(_pil_to_qpixmap(scaled,dpr=dpr))
                    self.last_size=render_key
                elif self.pixmap is not None:
                    src_w,src_h=self.pixmap.width(),self.pixmap.height()
                    log_w,log_h=_pil_fit_size(src_w,src_h,size.width(),size.height(),upscale=self.enlarge.isChecked())
                    phys_w=max(1,int(round(log_w*dpr)))
                    phys_h=max(1,int(round(log_h*dpr)))
                    pix=self.pixmap.scaled(phys_w,phys_h,QtCore.Qt.KeepAspectRatio,QtCore.Qt.SmoothTransformation)
                    pix.setDevicePixelRatio(dpr)
                    self.picture.setPixmap(pix)
                    self.last_size=render_key
        self.status.setText(self.block.get_status())

    def _test_tick(self):
        self.block.accept_image(live_test_image(self.test_index,self.block._width,self.block._height))
        self.test_index+=1

    def _on_android_jpeg(self, data):
        image=QtGui.QImage.fromData(bytes(data),'JPEG')
        if image.isNull():
            self.block._error='Android JPEG could not be decoded'
            return
        self.block.accept_image(image)

    def _recv_exact(self, conn, count):
        buf=bytearray()
        while len(buf)<count and not self._net_stop.is_set():
            chunk=conn.recv(count-len(buf))
            if not chunk:
                return None
            buf+=chunk
        return bytes(buf) if len(buf)==count else None

    def _start_net(self):
        port=int(self.block._listen_port)
        self.block._camera_label='Android phone (TCP %d)'%port
        self._net_stop=threading.Event()
        sock=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
        sock.bind(('0.0.0.0',port))
        sock.listen(1)
        sock.settimeout(0.5)
        self._net_sock=sock
        print('[Live video] waiting for Android camera on tcp://0.0.0.0:%d'%port,flush=True)
        self._net_thread=threading.Thread(target=self._net_loop,name='android-jpeg',daemon=True)
        self._net_thread.start()

    def _net_loop(self):
        while not self._net_stop.is_set():
            try:
                conn,addr=self._net_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            print('[Live video] Android camera connected from %s:%d'%addr,flush=True)
            self.block._camera_label='Android camera %s:%d'%addr
            conn.settimeout(1.0)
            try:
                while not self._net_stop.is_set():
                    try:
                        hdr=self._recv_exact(conn,4)
                    except socket.timeout:
                        continue
                    if not hdr:
                        break
                    length=struct.unpack('!I',hdr)[0]
                    if length<=0 or length>200000:
                        break
                    try:
                        jpeg=self._recv_exact(conn,length)
                    except socket.timeout:
                        break
                    if not jpeg:
                        break
                    self.android_jpeg.emit(QtCore.QByteArray(jpeg))
            finally:
                try:conn.close()
                except Exception:pass
                print('[Live video] Android camera disconnected',flush=True)

    def _start_file(self):
        path=self.block._video_path
        if not path or not os.path.isfile(path):
            raise RuntimeError('Video file not found: '+str(path))
        if shutil.which('ffmpeg') is None:
            raise RuntimeError('ffmpeg is required for --source-mode file')
        w,h=self.block._width,self.block._height
        self._frame_bytes=w*h*3
        vf=f'scale={w}:{h}:force_original_aspect_ratio=decrease:flags=lanczos,pad={w}:{h}:(ow-iw)/2:(oh-ih)/2,setsar=1'
        cmd=['ffmpeg','-hide_banner','-loglevel','error',
             '-stream_loop','-1','-i',path,
             '-vf',vf,'-r',str(self.block._fps),
             '-f','rawvideo','-pix_fmt','rgb24','-an','-']
        self.ffmpeg=subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=self._frame_bytes*4)
        self.block._camera_label='MP4 file: '+os.path.basename(path)
        print('[Live video] streaming file '+path,flush=True)
        self.capture_timer=QtCore.QTimer(self)
        self.capture_timer.timeout.connect(self._file_tick)
        self.capture_timer.start(max(1,round(1000/self.block._fps)))
        self._file_tick()

    def _file_tick(self):
        if self._stopping or self.ffmpeg is None or self.ffmpeg.stdout is None:
            return
        data=self.ffmpeg.stdout.read(self._frame_bytes)
        if data is None or len(data)<self._frame_bytes:
            self.block._error='ffmpeg ended early while reading '+os.path.basename(self.block._video_path)
            print('[Live video] '+self.block._error,flush=True)
            if self.capture_timer:self.capture_timer.stop()
            return
        image=QtGui.QImage(data,self.block._width,self.block._height,
                           self.block._width*3,QtGui.QImage.Format_RGB888).copy()
        self.block.accept_image(image)

    def _start_camera(self):
        devices=QtMultimedia.QCameraInfo.availableCameras()
        name=self.block._camera
        if name.lower()=='default':
            if not devices:raise RuntimeError('No camera found: check the connection and the Windows camera permission')
            info=QtMultimedia.QCameraInfo.defaultCamera()
            if info.isNull():info=devices[0]
        else:
            info=next((d for d in devices if d.description()==name or d.deviceName()==name),None)
            if info is None:
                raise RuntimeError('Camera not found: '+name+'; available: '+', '.join(d.description() for d in devices))
        self.block._camera_label=info.description()
        self.camera=QtMultimedia.QCamera(info,self)
        self.surface=LiveVideoSurface(self.block._fps,self)
        self._camera_serial=None
        self.capture_timer=QtCore.QTimer(self)
        self.capture_timer.timeout.connect(self.poll_camera)
        self.capture_timer.start(max(10,round(500/self.block._fps)))
        self.surface.problem.connect(self.camera_problem)
        self.camera.setViewfinder(self.surface)
        self.camera.error.connect(lambda code:self.camera_problem(self.camera.errorString() if self.camera else ''))
        self.camera.statusChanged.connect(self.camera_status)
        self._camera_configured=False
        self.camera.load()

    def camera_status(self,status):
        if self._stopping:return
        if status==QtMultimedia.QCamera.LoadedStatus and not self._camera_configured:
            self._camera_configured=True
            formats=self.surface.supportedPixelFormats()
            settings=[s for s in self.camera.supportedViewfinderSettings() if s.pixelFormat() in formats]
            if settings:
                # Use an actual supported mode; never force an unsupported camera size.
                def rank(s):
                    size=s.resolution()
                    target_w=max(1280,self.block._width);target_h=max(720,self.block._height)
                    return (size.width()<target_w or size.height()<target_h,abs(size.width()-target_w)+abs(size.height()-target_h),-s.maximumFrameRate())
                self.camera.setViewfinderSettings(min(settings,key=rank))
            QtCore.QTimer.singleShot(0,self.camera.start)

    @QtCore.pyqtSlot(QtGui.QImage)
    def camera_frame(self,image):
        if not self._stopping:self.block.accept_image(image)

    @QtCore.pyqtSlot()
    def poll_camera(self):
        with self.surface._image_lock:latest=self.surface._latest_image
        if latest is not None and latest[0]!=self._camera_serial:
            self._camera_serial=latest[0]
            self.camera_frame(latest[1])

    @QtCore.pyqtSlot(str)
    def camera_problem(self,message):
        if not self._stopping:
            self.block._error='Camera: '+message
            print('[Live camera] '+message,flush=True)

    @QtCore.pyqtSlot()
    def finish(self):
        self._stopping=True
        if self.capture_timer:self.capture_timer.stop()
        if self.video_timer:self.video_timer.stop()
        if self._net_stop is not None:
            self._net_stop.set()
        if self._net_sock is not None:
            try:self._net_sock.close()
            except Exception:pass
            self._net_sock=None
        if self.ffmpeg is not None:
            try:
                self.ffmpeg.terminate()
                self.ffmpeg.wait(timeout=2)
            except Exception:
                try:self.ffmpeg.kill()
                except Exception:pass
            self.ffmpeg=None
        if self.camera:
            self.camera.stop()
            self.camera.unload()
            self.camera.deleteLater()
            self.camera=None

from gnuradio import gr


class VideoSource(gr.sync_block):
    """Camera / test-pattern / MP4-file -> JPEG video stream over QPSK."""
    def __init__(self,source_mode='camera',camera_name='default',video_width=640,
                 video_height=360,video_fps=8,jpeg_quality=82,max_frame_bytes=22000,
                 radio_bitrate=2048000,video_path='',listen_port=4701):
        gr.sync_block.__init__(self,name='Camera Live Stream (Qt/JPEG)',in_sig=None,out_sig=[np.uint8])
        self.set_max_output_buffer(65536)
        self.set_max_noutput_items(4096)
        self._consumed_bytes=None
        self._credit_bytes=8192
        self._metrics_log=None
        self._frame_dump_dir=None
        self._mode,self._camera=str(source_mode),str(camera_name)
        self._video_path=str(video_path or '')
        self._width,self._height=int(video_width),int(video_height)
        self._fps,self._quality=int(video_fps),int(jpeg_quality)
        self._max_bytes=int(max_frame_bytes)
        self._radio_bitrate=int(radio_bitrate)
        self._listen_port=int(listen_port)
        if self._mode not in ('camera','test','file','net') or not 1<=self._fps<=30 or not 10<=self._quality<=95 or min(self._width,self._height)<64 or not 2000<=self._max_bytes<=65536:
            raise ValueError('Invalid video settings')
        if self._mode=='file' and not self._video_path:
            raise ValueError('source_mode=file requires video_path')
        if self._fps*((self._max_bytes+4+PAYLOAD-1)//PAYLOAD)*WIRE_SIZE*8>0.85*self._radio_bitrate:
            raise ValueError('The video exceeds the link budget: lower video_fps or max_frame_bytes')
        self._lock=threading.Lock()
        self._queue=collections.deque()
        self._pending=b'';self._position=0
        self._session=0;self._idle=idle_packet(0)
        self._latest=None;self._error='';self._last_frame=0
        self._original=None;self._original_serial=0;self._next_encode=0.0
        self._encode_condition=threading.Condition()
        self._raw_pending=None;self._encoder_stop=threading.Event();self._encoder_thread=None
        self._capture_size=(0,0);self._last_quality=0;self._last_size=0;self._tx_size=(0,0)
        self.oversize_frames=0
        if self._mode=='camera':
            self._camera_label='Opening the default camera'
        elif self._mode=='file':
            self._camera_label='MP4 file: '+os.path.basename(self._video_path)
        elif self._mode=='net':
            self._camera_label='Android phone (TCP %d)'%self._listen_port
        else:
            self._camera_label='Software test pattern (not the camera)'
        self.encoded_frames=0;self.dropped_frames=0;self.sent_packets=0;self.encoded_bytes=0
        self.video_packets_sent=0;self.idle_packets_sent=0
        self.last_parts_count=0;self.last_sequence=-1;self.last_encode_ms=0.0
        self.last_credit_avail=self._credit_bytes;self.last_packet_crc=0
        self._encode_times=collections.deque(maxlen=64)
        self._bridge=LiveQtBridge(self,'tx')

    def start(self):
        self._session=secrets.randbits(32)
        self._idle=idle_packet(self._session)
        self._queue.clear();self._pending=b'';self._position=0
        self._error=''
        self._next_encode=0.0
        self.video_packets_sent=0;self.idle_packets_sent=0
        self.last_parts_count=0;self.last_sequence=-1;self.last_encode_ms=0.0
        self.last_credit_avail=self._credit_bytes;self.last_packet_crc=0
        self._encode_times.clear()
        self._encoder_stop.clear();self._raw_pending=None
        self._encoder_thread=threading.Thread(target=self._encode_loop,name='live-jpeg-encoder',daemon=True)
        self._encoder_thread.start()
        self._bridge.start_requested.emit()
        return True

    def stop(self):
        self._encoder_stop.set()
        with self._encode_condition:self._encode_condition.notify_all()
        if self._encoder_thread:self._encoder_thread.join(timeout=2)
        self._bridge.stop_requested.emit()
        return True

    def accept_image(self,image):
        if image.isNull():return
        with self._lock:
            self._original_serial+=1
            self._original=(self._original_serial,image.copy())
            self._capture_size=(image.width(),image.height())
        with self._encode_condition:
            self._raw_pending=image.copy()
            self._encode_condition.notify()

    def _encode_loop(self):
        while not self._encoder_stop.is_set():
            with self._encode_condition:
                self._encode_condition.wait_for(lambda:self._raw_pending is not None or self._encoder_stop.is_set(),timeout=.1)
                if self._encoder_stop.is_set():break
                image=self._raw_pending;self._raw_pending=None
            if image is not None:self._encode_image(image)

    def _encode_image(self,image):
        try:
            now=time.monotonic()
            if now+0.002<self._next_encode:return
            if not self._next_encode or now-self._next_encode>1.0/self._fps:self._next_encode=now
            self._next_encode+=1.0/self._fps
            t_enc0=time.monotonic()
            jpeg=None
            quality=self._quality
            tx_w,tx_h=self._width,self._height
            dumped_pil=None
            dumped_qimg=None
            if Image is not None:
                pil_in=_qimage_to_pil(image)
                in_w,in_h=pil_in.size
                if (in_w,in_h)==(self._width,self._height):
                    base_img=pil_in
                else:
                    fit_w,fit_h=_pil_fit_size(in_w,in_h,self._width,self._height,upscale=True)
                    base_img=pil_in.resize((fit_w,fit_h),_PIL_LANCZOS)
                init_sub=0 if self._max_bytes>=16000 else 1
                cur_img=base_img
                while True:
                    cur_w,cur_h=cur_img.size
                    found=False
                    for cand_q,cand_sub in _jpeg_encode_ladder(self._quality,init_sub):
                        buf=io.BytesIO()
                        cur_img.save(buf,format='JPEG',quality=cand_q,subsampling=cand_sub,optimize=True)
                        cand=buf.getvalue()
                        if len(cand)<=self._max_bytes:
                            jpeg=cand
                            quality=cand_q
                            tx_w,tx_h=cur_w,cur_h
                            dumped_pil=cur_img
                            found=True
                            break
                    if found:
                        break
                    next_w,next_h=round(cur_w*0.88),round(cur_h*0.88)
                    if next_w<=160 or next_h<=90:
                        self.oversize_frames+=1
                        return
                    cur_img=base_img.resize((next_w,next_h),_PIL_LANCZOS)
            else:
                base_img=image if (image.width(),image.height())==(self._width,self._height) else image.scaled(self._width,self._height,QtCore.Qt.KeepAspectRatio,QtCore.Qt.SmoothTransformation)
                cur_img=base_img
                minimum=min(40,self._quality)
                while True:
                    quality=self._quality
                    found=False
                    while True:
                        buffer=QtCore.QBuffer()
                        buffer.open(QtCore.QIODevice.WriteOnly)
                        if not cur_img.save(buffer,'JPEG',quality):
                            raise RuntimeError('Qt JPEG encoding failed')
                        cand=bytes(buffer.data())
                        if len(cand)<=self._max_bytes:
                            jpeg=cand
                            tx_w,tx_h=cur_img.width(),cur_img.height()
                            dumped_qimg=cur_img
                            found=True
                            break
                        if quality<=minimum:
                            break
                        quality=max(minimum,quality-5)
                    if found:
                        break
                    next_w,next_h=round(cur_img.width()*0.88),round(cur_img.height()*0.88)
                    if next_w<=160 or next_h<=90:
                        self.oversize_frames+=1
                        return
                    cur_img=base_img.scaled(next_w,next_h,QtCore.Qt.KeepAspectRatio,QtCore.Qt.SmoothTransformation)
            encode_ms=(time.monotonic()-t_enc0)*1000.0
            sequence=self.encoded_frames & 0xffffffff
            pkts=split_unit(jpeg,self._session,sequence)
            wire=b''.join(pkts)
            last_crc=int.from_bytes(pkts[-1][-4:],'big') if pkts else 0
            with self._lock:
                if len(self._queue)>=1:self._queue.popleft();self.dropped_frames+=1
                self._queue.append(wire)
                self.encoded_frames+=1;self.encoded_bytes+=len(jpeg)
                self._latest=(self.encoded_frames,jpeg)
                self._last_quality=quality;self._last_size=len(jpeg);self._tx_size=(tx_w,tx_h)
                self.last_parts_count=len(pkts);self.last_sequence=sequence
                self.last_encode_ms=encode_ms;self.last_packet_crc=last_crc
                done_t=time.monotonic()
                self._last_frame=done_t
                self._encode_times.append(done_t)
            if self._metrics_log:
                now_mono=time.monotonic()
                now_wall=time.time()
                with open(self._metrics_log,'a') as fh:
                    fh.write(json.dumps({'event':'tx_encode','session':self._session,'sequence':sequence,'mono':now_mono,'wall':now_wall,'bytes':len(jpeg),'width':tx_w,'height':tx_h,'quality':quality})+'\n')
            if self._frame_dump_dir and sequence % 50 == 0:
                os.makedirs(str(self._frame_dump_dir),exist_ok=True)
                out_path=str(self._frame_dump_dir)+'/tx-frame-%04d.jpg' % sequence
                if dumped_pil is not None:
                    dumped_pil.save(out_path,'JPEG',quality=85)
                elif dumped_qimg is not None:
                    dumped_qimg.save(out_path,'JPEG',85)
        except Exception as exc:
            self._error=str(exc)

    def get_latest_frame(self):
        with self._lock:return self._latest

    def get_original_frame(self):
        with self._lock:return self._original

    def get_stage_stats(self):
        now=time.monotonic()
        with self._lock:
            recent=[t for t in self._encode_times if now-t<=2.0]
            enc_fps=(len(recent)-1)/(recent[-1]-recent[0]) if len(recent)>=2 and recent[-1]>recent[0] else (float(len(recent))/2.0 if recent else 0.0)
            total_pkts=self.video_packets_sent+self.idle_packets_sent
            video_duty=100.0*self.video_packets_sent/max(1,total_pkts)
            avg_bytes=self.encoded_bytes/max(1,self.encoded_frames)
            return {
                'mode':self._mode,
                'source_label':self._camera_label,
                'capture_size':self._capture_size,
                'tx_size':self._tx_size,
                'target_fps':self._fps,
                'encode_fps':enc_fps,
                'encoded_frames':self.encoded_frames,
                'dropped_frames':self.dropped_frames,
                'oversize_frames':self.oversize_frames,
                'last_quality':self._last_quality,
                'target_quality':self._quality,
                'last_bytes':self._last_size,
                'avg_bytes':avg_bytes,
                'max_bytes':self._max_bytes,
                'last_encode_ms':self.last_encode_ms,
                'session':self._session,
                'last_sequence':self.last_sequence,
                'last_parts':self.last_parts_count,
                'last_crc_hex':f'0x{self.last_packet_crc:08x}',
                'queue_depth':len(self._queue),
                'credit_bytes':self._credit_bytes,
                'last_credit_avail':self.last_credit_avail,
                'sent_packets':self.sent_packets,
                'video_packets':self.video_packets_sent,
                'idle_packets':self.idle_packets_sent,
                'video_duty_pct':video_duty,
                'error':self._error,
            }

    def get_status(self):
        if self._error:return self._error
        if self._last_frame and time.monotonic()-self._last_frame>3:return 'Camera image lost: check whether another program is using the camera'
        cw,ch=self._capture_size;tw,th=self._tx_size
        return (f'{self._camera_label} | Original {cw}x{ch} | Over the air {tw}x{th}, target {self._fps} fps'
                f' | JPEG quality {self._last_quality}, {self._last_size/1024:.1f}KB'
                f' | Encoded {self.encoded_frames} | Dropped (overload) {self.dropped_frames} | Too large, not sent {self.oversize_frames}')

    def work(self,input_items,output_items):
        out=output_items[0]
        if self._consumed_bytes is not None:
            # Limit bytes ahead of the actual hardware consumer, even when the OS
            # rounds GNU Radio buffers up to 64 KiB. The radio remains the clock.
            credit=self._credit_bytes+int(self._consumed_bytes())-int(self.nitems_written(0))
            wait_until=time.monotonic()+0.05
            while credit<=0 and time.monotonic()<wait_until:
                time.sleep(0.001)
                credit=self._credit_bytes+int(self._consumed_bytes())-int(self.nitems_written(0))
            self.last_credit_avail=max(0,credit)
            if credit<=0:
                return 0
            out=out[:min(len(out),4096,credit)]
        written=0
        while written<len(out):
            if self._position==len(self._pending):
                with self._lock:
                    if self._queue:
                        self._pending=self._queue.popleft()
                        n_pkts=len(self._pending)//WIRE_SIZE
                        self.video_packets_sent+=n_pkts
                    else:
                        self._pending=self._idle
                        n_pkts=len(self._pending)//WIRE_SIZE
                        self.idle_packets_sent+=n_pkts
                self._position=0;self.sent_packets+=n_pkts
            count=min(len(out)-written,len(self._pending)-self._position)
            out[written:written+count]=np.frombuffer(self._pending,dtype=np.uint8,count=count,offset=self._position)
            written+=count;self._position+=count
        return written
