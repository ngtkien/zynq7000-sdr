#!/usr/bin/env python3
import argparse
import glob
import os
import signal
import sys
import time

from gnuradio import digital, gr, iio
from PyQt5 import QtCore, QtWidgets

import r2_camera_only_tx_epy_block_1 as epy_block_1


class LiveVideoTx(gr.top_block):
    def __init__(self, args):
        gr.top_block.__init__(self, 'PlutoSky live video TX')
        self.bit_rate = args.bit_rate
        self.symbol_rate = self.bit_rate // 2
        self.sps = args.sps
        self.tx_uri = args.tx_uri
        self.tx_attenuation = args.tx_attenuation
        self.freq = args.freq
        self.excess_bw = args.excess_bw
        self.bandwidth = int(self.symbol_rate * 1.2)
        self.samp_rate_after_constellation = int(self.symbol_rate * self.sps)
        self.qpsk = digital.constellation_rect(
            [0.707+0.707j, -0.707+0.707j, -0.707-0.707j, 0.707-0.707j],
            [0, 1, 2, 3], 4, 2, 2, 1, 1).base()

        self.epy_block_1 = epy_block_1.VideoSource(
            source_mode=args.source_mode,
            camera_name=args.camera_name,
            video_width=args.video_width,
            video_height=args.video_height,
            video_fps=args.video_fps,
            jpeg_quality=args.jpeg_quality,
            max_frame_bytes=args.max_frame_bytes,
            radio_bitrate=self.bit_rate)
        self.digital_constellation_modulator_0 = digital.generic_mod(
            constellation=self.qpsk,
            differential=True,
            samples_per_symbol=self.sps,
            pre_diff_code=True,
            excess_bw=self.excess_bw,
            verbose=False,
            log=False,
            truncate=False)
        self.r2_sink = iio.fmcomms2_sink_fc32(
            self.tx_uri if self.tx_uri else iio.get_pluto_uri(), [True, True], args.iio_buffer_size, False)
        self.r2_sink.set_len_tag_key('')
        self.r2_sink.set_bandwidth(self.bandwidth)
        self.r2_sink.set_frequency(int(self.freq))
        self.r2_sink.set_samplerate(self.samp_rate_after_constellation)
        self.r2_sink.set_attenuation(0, self.tx_attenuation)
        self.r2_sink.set_filter_params('Auto', '', 0, 0)

        self.connect((self.epy_block_1, 0), (self.digital_constellation_modulator_0, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.r2_sink, 0))

        for name in ('bytes2chunks', 'symbol_mapper', 'diffenc', 'chunks2symbols', 'rrc_filter'):
            block = getattr(self.digital_constellation_modulator_0, name, None)
            if block is not None:
                block.set_max_noutput_items(8192)
        samples_per_byte = 4 * float(self.sps)
        self.epy_block_1._credit_bytes = args.credit_bytes
        self.epy_block_1._metrics_log = args.metrics_log
        self.epy_block_1._frame_dump_dir = args.frame_dump_dir
        if args.credit_bytes > 0:
            self.epy_block_1._consumed_bytes = lambda: self.r2_sink.nitems_read(0) / samples_per_byte


def default_mode():
    if os.environ.get('VIDEO_SOURCE_MODE'):
        return os.environ['VIDEO_SOURCE_MODE']
    return 'camera' if glob.glob('/dev/video*') else 'test'


def main():
    parser = argparse.ArgumentParser(description='PlutoSky two-board live video transmitter')
    parser.add_argument('--tx-uri', default='ip:192.168.5.201')
    parser.add_argument('--freq', type=float, default=2.45e9)
    parser.add_argument('--tx-attenuation', type=float, default=10.0)
    parser.add_argument('--bit-rate', type=int, default=1024000)
    parser.add_argument('--sps', type=int, default=4)
    parser.add_argument('--excess-bw', type=float, default=0.35)
    parser.add_argument('--source-mode', choices=('camera', 'test'), default=default_mode())
    parser.add_argument('--camera-name', default='default')
    parser.add_argument('--video-width', type=int, default=640)
    parser.add_argument('--video-height', type=int, default=360)
    parser.add_argument('--video-fps', type=int, default=8)
    parser.add_argument('--jpeg-quality', type=int, default=65)
    parser.add_argument('--max-frame-bytes', type=int, default=10000)
    parser.add_argument('--iio-buffer-size', type=int, default=32768)
    parser.add_argument('--credit-bytes', type=int, default=4096)
    parser.add_argument('--metrics-log', default=None)
    parser.add_argument('--frame-dump-dir', default=None)
    args = parser.parse_args()

    app = QtWidgets.QApplication(sys.argv)
    tb = LiveVideoTx(args)
    print(f"TX uri={args.tx_uri} freq={args.freq/1e9:.4f} GHz mode={args.source_mode} video={args.video_width}x{args.video_height}@{args.video_fps} max={args.max_frame_bytes}", flush=True)

    def report_status():
        print('TX status: ' + tb.epy_block_1.get_status(), flush=True)

    timer = QtCore.QTimer()
    timer.timeout.connect(report_status)
    timer.start(2000)

    def shutdown(*_):
        tb.stop()
        tb.wait()
        app.quit()

    signal.signal(signal.SIGINT, shutdown)
    signal.signal(signal.SIGTERM, shutdown)
    tb.start()
    report_status()
    app.exec_()


if __name__ == '__main__':
    main()
