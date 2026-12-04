"""Version 1 live JPEG video RX GNU Radio block."""
import collections
import json
import os
import sys
import threading
import time

import numpy as np
from gnuradio import gr

LIVE_VIDEO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if LIVE_VIDEO_ROOT not in sys.path:
    sys.path.insert(0, LIVE_VIDEO_ROOT)

from qpsk_video_common import (  # noqa: E402
    BitDeframer,
    HEADER,
    IDLE_PAYLOAD,
    Image,
    ImageFilter,
    LiveQtBridge,
    LiveVideoSurface,
    MAX_PARTS,
    MAX_UNIT,
    PAYLOAD,
    SYNC,
    UnitAssembler,
    WIRE_SIZE,
    _PIL_LANCZOS,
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
    'live_test_image', 'live_frame_image', 'LiveVideoSurface', 'LiveQtBridge', 'VideoReceiver',
]


class VideoReceiver(gr.sync_block):
    """Self-contained real-time video receiver and default Qt player."""

    def __init__(self):
        gr.sync_block.__init__(self, name='Live Video Receiver + Player (Qt/JPEG)', in_sig=[np.uint8], out_sig=None)
        self.deframer = BitDeframer()
        self.assembler = UnitAssembler()
        self._lock = threading.Lock()
        self._latest = None
        self._last_video = 0
        self._last_wire = 0
        self._error = ''
        self.received_frames = 0
        self.displayed_frames = 0
        self._bridge = LiveQtBridge(self, 'rx')
        self._metrics_log = None
        self._frame_dump_dir = None
        self._pkt_times = collections.deque(maxlen=256)
        self._frame_times = collections.deque(maxlen=64)
        self._recent_frames = collections.deque(maxlen=15)

    def start(self):
        self._bridge.start_requested.emit()
        return True

    def stop(self):
        self._bridge.stop_requested.emit()
        return True

    def work(self, input_items, output_items):
        incoming = input_items[0]
        for record in self.deframer.feed(incoming):
            now_mono = time.monotonic()
            self._last_wire = now_mono
            with self._lock:
                self._pkt_times.append(now_mono)
            unit = self.assembler.feed(record, now=now_mono)
            if unit is not None:
                with self._lock:
                    prev_t = self._last_video
                    dt_ms = (now_mono - prev_t) * 1000.0 if prev_t else 0.0
                    self.received_frames += 1
                    self._latest = (self.received_frames, unit[2])
                    self._last_video = now_mono
                    self._frame_times.append(now_mono)
                    wall_hms = time.strftime('%H:%M:%S', time.localtime())
                    self._recent_frames.appendleft((unit[1], self.assembler.last_complete_parts, len(unit[2]), dt_ms, wall_hms))
                if self._metrics_log:
                    now_wall = time.time()
                    with open(self._metrics_log, 'a') as fh:
                        fh.write(
                            json.dumps({
                                'event': 'rx_complete',
                                'session': unit[0],
                                'sequence': unit[1],
                                'mono': now_mono,
                                'wall': now_wall,
                                'bytes': len(unit[2]),
                                'received_frames': self.received_frames,
                            }) + '\n'
                        )
                if self._frame_dump_dir and unit[1] % 50 == 0:
                    with open(str(self._frame_dump_dir) + '/rx-frame-%04d.jpg' % unit[1], 'wb') as fh:
                        fh.write(unit[2])
        return len(incoming)

    def get_latest_frame(self):
        with self._lock:
            return self._latest

    def get_stage_stats(self):
        now = time.monotonic()
        with self._lock:
            valid_pkts = self.deframer.valid_packets
            bad_crc = self.deframer.bad_crc
            crc_total = valid_pkts + bad_crc
            crc_ok_pct = 100.0 * valid_pkts / max(1, crc_total)
            pkt_recent = [t for t in self._pkt_times if now - t <= 2.0]
            pkt_rate = (
                (len(pkt_recent) - 1) / (pkt_recent[-1] - pkt_recent[0])
                if len(pkt_recent) >= 2 and pkt_recent[-1] > pkt_recent[0]
                else (float(len(pkt_recent)) / 2.0 if pkt_recent else 0.0)
            )
            frm_recent = [t for t in self._frame_times if now - t <= 2.0]
            rx_fps = (
                (len(frm_recent) - 1) / (frm_recent[-1] - frm_recent[0])
                if len(frm_recent) >= 2 and frm_recent[-1] > frm_recent[0]
                else (float(len(frm_recent)) / 2.0 if frm_recent else 0.0)
            )
            total_frames = self.received_frames + self.assembler.lost_units
            delivery_pct = 100.0 * self.received_frames / max(1, total_frames)
            wire_age = now - self._last_wire if self._last_wire else None
            video_age = now - self._last_video if self._last_video else None
            if self._last_video and video_age < 1.5:
                state = 'Playing live video'
            elif self._last_wire and wire_age > 2.0:
                state = 'Video signal lost'
            elif self.assembler.idle_packets:
                state = 'Idle packets OK'
            else:
                state = 'Waiting for RF signal'
            return {
                'state': state,
                'sync_locked': bool(wire_age is not None and wire_age < 2.0),
                'bit_phase': self.deframer.last_bit_phase,
                'last_header': dict(self.deframer.last_header) if self.deframer.last_header else None,
                'valid_packets': valid_pkts,
                'video_packets': self.deframer.video_packets,
                'idle_packets': self.deframer.idle_packets,
                'bad_crc': bad_crc,
                'crc_ok_pct': crc_ok_pct,
                'pkt_rate': pkt_rate,
                'active_seq': self.assembler.sequence,
                'active_count': self.assembler.count,
                'active_parts': sorted(self.assembler.parts.keys()),
                'active_complete': self.assembler.complete,
                'received_frames': self.received_frames,
                'displayed_frames': self.displayed_frames,
                'lost_frames': self.assembler.lost_units,
                'bad_units': self.assembler.bad_units,
                'duplicates': self.assembler.duplicates,
                'delivery_pct': delivery_pct,
                'rx_fps': rx_fps,
                'last_unit_bytes': self.assembler.last_unit_bytes,
                'last_complete_seq': self.assembler.last_complete_seq,
                'last_complete_parts': self.assembler.last_complete_parts,
                'recent_frames': list(self._recent_frames),
                'error': self._error,
            }

    def get_status(self):
        if self._error:
            return self._error
        now = time.monotonic()
        if self._last_video and now - self._last_video < 1.5:
            label = 'Playing live video'
        elif self._last_wire and now - self._last_wire > 2:
            label = 'Video signal lost, waiting for it to return'
        elif self.assembler.idle_packets:
            label = 'Idle packets OK, waiting for the transmitter camera image'
        else:
            label = 'Waiting for the RF signal and video packets'
        return (
            f'{label} | Complete video frames {self.received_frames} | Displayed {self.displayed_frames}'
            f' | Bad CRC packets {self.deframer.bad_crc} | Lost video frames {self.assembler.lost_units}'
        )
