"""Version 1 live JPEG video transport, independent of the old file protocol."""
import collections
import io
import json
import struct
import threading
import time
import zlib
import numpy as np
from PyQt5 import QtCore, QtGui, QtWidgets, QtMultimedia

try:
    from PIL import Image, ImageFilter
    _PIL_LANCZOS = Image.Resampling.LANCZOS if hasattr(Image, 'Resampling') else Image.LANCZOS
except ImportError:
    Image = None
    ImageFilter = None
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
            raw = np.packbits(self.bits[start:start+WIRE_SIZE*8]).tobytes()
            body = raw[8:-4]
            crc_val = int.from_bytes(raw[-4:], 'big')
            if zlib.crc32(body) & 0xffffffff != crc_val:
                self.bad_crc += 1
                offset = start + 1
                continue
            version, kind, size, session, sequence, index, count = HEADER.unpack(body[:HEADER.size])
            if (version != 1 or kind not in (0, 1) or size > PAYLOAD
                    or not 1 <= count <= MAX_PARTS or not 0 <= index < count
                    or (kind == 1 and (size == 0 or (index < count-1 and size != PAYLOAD)))):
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
            records.append((kind, session, sequence, index, count, body[HEADER.size:HEADER.size+size]))
            self.valid_packets += 1
            if kind == 0:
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
        done_parts = self.count
        self.parts.clear()
        self.complete = True
        if len(raw) < 5 or len(raw)-4 > MAX_UNIT or zlib.crc32(raw[4:]) & 0xffffffff != int.from_bytes(raw[:4], 'big'):
            self.bad_units += 1
            self.lost_units += 1
            return None
        self.units += 1
        self.last_unit_bytes = len(raw) - 4
        self.last_complete_seq = sequence
        self.last_complete_parts = done_parts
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

    def __init__(self,block,role):
        super().__init__()
        self.block,self.role=block,role
        self.start_requested.connect(self.begin)
        self.stop_requested.connect(self.finish)
        self.panel=None
        self.camera=None
        self.video_timer=None
        self.capture_timer=None
        self.serial=None
        self.pixmap=None
        self._pil_image=None
        self.last_size=None
        self.test_index=0
        self._stopping=False
        self._preview_kind=None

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
                self.preview_choice.addItems(['Original camera image','Image sent over the air'])
                controls.addWidget(self.preview_choice)
            self.enlarge=QtWidgets.QCheckBox('Fit to panel (HiDPI Lanczos)')
            self.enlarge.setChecked(True)
            self.enlarge.toggled.connect(self._on_display_opt_changed)
            controls.addWidget(self.enlarge)
            self.sharpen_chk=QtWidgets.QCheckBox('Crisp detail enhance')
            self.sharpen_chk.setChecked(True)
            self.sharpen_chk.toggled.connect(self._on_display_opt_changed)
            controls.addWidget(self.sharpen_chk)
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
            if self.role=='tx':self.title.setText('Transmitter: original camera image' if original else 'Image sent over the air (the same JPEG as the receiver gets)')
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
            render_key=(size.width(),size.height(),round(dpr,3),self.enlarge.isChecked(),self.sharpen_chk.isChecked())
            if render_key!=self.last_size:
                if Image is not None and self._pil_image is not None:
                    src_w,src_h=self._pil_image.size
                    log_w,log_h=_pil_fit_size(src_w,src_h,size.width(),size.height(),upscale=self.enlarge.isChecked())
                    phys_w=max(1,int(round(log_w*dpr)))
                    phys_h=max(1,int(round(log_h*dpr)))
                    rendered=self._pil_image if (phys_w,phys_h)==(src_w,src_h) else self._pil_image.resize((phys_w,phys_h),_PIL_LANCZOS)
                    if self.sharpen_chk.isChecked() and ImageFilter is not None:
                        rendered=rendered.filter(ImageFilter.UnsharpMask(radius=1.1,percent=65,threshold=2))
                    self.picture.setPixmap(_pil_to_qpixmap(rendered,dpr=dpr))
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
        if self.camera:
            self.camera.stop()
            self.camera.unload()
            self.camera.deleteLater()
            self.camera=None

from gnuradio import gr


class VideoReceiver(gr.sync_block):
    """Self-contained real-time video receiver and default Qt player."""
    def __init__(self):
        gr.sync_block.__init__(self,name='Live Video Receiver + Player (Qt/JPEG)',in_sig=[np.uint8],out_sig=None)
        self.deframer=BitDeframer();self.assembler=UnitAssembler()
        self._lock=threading.Lock()
        self._latest=None;self._last_video=0;self._last_wire=0
        self._error='';self.received_frames=0;self.displayed_frames=0
        self._bridge=LiveQtBridge(self,'rx')
        self._metrics_log=None
        self._frame_dump_dir=None
        self._pkt_times=collections.deque(maxlen=256)
        self._frame_times=collections.deque(maxlen=64)
        self._recent_frames=collections.deque(maxlen=15)

    def start(self):
        self._bridge.start_requested.emit()
        return True

    def stop(self):
        self._bridge.stop_requested.emit()
        return True

    def work(self,input_items,output_items):
        incoming=input_items[0]
        for record in self.deframer.feed(incoming):
            now_mono=time.monotonic()
            self._last_wire=now_mono
            with self._lock:
                self._pkt_times.append(now_mono)
            unit=self.assembler.feed(record,now=now_mono)
            if unit is not None:
                with self._lock:
                    prev_t=self._last_video
                    dt_ms=(now_mono-prev_t)*1000.0 if prev_t else 0.0
                    self.received_frames+=1
                    self._latest=(self.received_frames,unit[2])
                    self._last_video=now_mono
                    self._frame_times.append(now_mono)
                    wall_hms=time.strftime('%H:%M:%S',time.localtime())
                    self._recent_frames.appendleft((unit[1],self.assembler.last_complete_parts,len(unit[2]),dt_ms,wall_hms))
                if self._metrics_log:
                    now_wall=time.time()
                    with open(self._metrics_log,'a') as fh:
                        fh.write(json.dumps({'event':'rx_complete','session':unit[0],'sequence':unit[1],'mono':now_mono,'wall':now_wall,'bytes':len(unit[2]),'received_frames':self.received_frames})+'\n')
                if self._frame_dump_dir and unit[1] % 50 == 0:
                    with open(str(self._frame_dump_dir)+'/rx-frame-%04d.jpg' % unit[1],'wb') as fh:
                        fh.write(unit[2])
        return len(incoming)

    def get_latest_frame(self):
        with self._lock:return self._latest

    def get_stage_stats(self):
        now=time.monotonic()
        with self._lock:
            valid_pkts=self.deframer.valid_packets
            bad_crc=self.deframer.bad_crc
            crc_total=valid_pkts+bad_crc
            crc_ok_pct=100.0*valid_pkts/max(1,crc_total)
            pkt_recent=[t for t in self._pkt_times if now-t<=2.0]
            pkt_rate=(len(pkt_recent)-1)/(pkt_recent[-1]-pkt_recent[0]) if len(pkt_recent)>=2 and pkt_recent[-1]>pkt_recent[0] else (float(len(pkt_recent))/2.0 if pkt_recent else 0.0)
            frm_recent=[t for t in self._frame_times if now-t<=2.0]
            rx_fps=(len(frm_recent)-1)/(frm_recent[-1]-frm_recent[0]) if len(frm_recent)>=2 and frm_recent[-1]>frm_recent[0] else (float(len(frm_recent))/2.0 if frm_recent else 0.0)
            total_frames=self.received_frames+self.assembler.lost_units
            delivery_pct=100.0*self.received_frames/max(1,total_frames)
            wire_age=now-self._last_wire if self._last_wire else None
            video_age=now-self._last_video if self._last_video else None
            if self._last_video and video_age<1.5:state='Playing live video'
            elif self._last_wire and wire_age>2.0:state='Video signal lost'
            elif self.assembler.idle_packets:state='Idle packets OK'
            else:state='Waiting for RF signal'
            return {
                'state':state,
                'sync_locked':bool(wire_age is not None and wire_age<2.0),
                'bit_phase':self.deframer.last_bit_phase,
                'last_header':dict(self.deframer.last_header) if self.deframer.last_header else None,
                'valid_packets':valid_pkts,
                'video_packets':self.deframer.video_packets,
                'idle_packets':self.deframer.idle_packets,
                'bad_crc':bad_crc,
                'crc_ok_pct':crc_ok_pct,
                'pkt_rate':pkt_rate,
                'active_seq':self.assembler.sequence,
                'active_count':self.assembler.count,
                'active_parts':sorted(self.assembler.parts.keys()),
                'active_complete':self.assembler.complete,
                'received_frames':self.received_frames,
                'displayed_frames':self.displayed_frames,
                'lost_frames':self.assembler.lost_units,
                'bad_units':self.assembler.bad_units,
                'duplicates':self.assembler.duplicates,
                'delivery_pct':delivery_pct,
                'rx_fps':rx_fps,
                'last_unit_bytes':self.assembler.last_unit_bytes,
                'last_complete_seq':self.assembler.last_complete_seq,
                'last_complete_parts':self.assembler.last_complete_parts,
                'recent_frames':list(self._recent_frames),
                'error':self._error,
            }

    def get_status(self):
        if self._error:return self._error
        now=time.monotonic()
        if self._last_video and now-self._last_video<1.5:label='Playing live video'
        elif self._last_wire and now-self._last_wire>2:label='Video signal lost, waiting for it to return'
        elif self.assembler.idle_packets:label='Idle packets OK, waiting for the transmitter camera image'
        else:label='Waiting for the RF signal and video packets'
        return (f'{label} | Complete video frames {self.received_frames} | Displayed {self.displayed_frames}'
                f' | Bad CRC packets {self.deframer.bad_crc} | Lost video frames {self.assembler.lost_units}')
