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
            radio_bitrate=self.bit_rate,
            video_path=args.video_file)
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


def resolve_video_file(path):
    if not path:
        return ''
    path = os.path.expanduser(path)
    if os.path.isfile(path):
        return os.path.abspath(path)
    here = os.path.dirname(os.path.abspath(__file__))
    # TX/ -> live-video -> gnuradio -> ofdm-link -> projects -> repo
    ofdm_link = os.path.abspath(os.path.join(here, '..', '..', '..'))
    projects = os.path.abspath(os.path.join(ofdm_link, '..'))
    repo = os.path.abspath(os.path.join(projects, '..'))
    base = os.path.basename(path)
    candidates = [
        path,
        os.path.join(os.getcwd(), path),
        os.path.join(here, path),
        os.path.join(here, base),
        os.path.join(projects, 'samples', base),
        os.path.join(projects, 'samples', path),
        os.path.join(ofdm_link, path),
        os.path.join(repo, path),
        os.path.join(repo, 'projects', 'samples', base),
    ]
    for cand in candidates:
        cand = os.path.abspath(cand)
        if os.path.isfile(cand):
            return cand
    return os.path.abspath(os.path.join(os.getcwd(), path))


def main():
    parser = argparse.ArgumentParser(description='PlutoSky two-board live video transmitter')
    parser.add_argument('--tx-uri', default='ip:192.168.5.201')
    parser.add_argument('--freq', type=float, default=2.45e9)
    parser.add_argument('--tx-attenuation', type=float, default=10.0)
    parser.add_argument('--bit-rate', type=int, default=1024000)
    parser.add_argument('--sps', type=int, default=4)
    parser.add_argument('--excess-bw', type=float, default=0.35)
    parser.add_argument('--source-mode', choices=('camera', 'test', 'file'), default=default_mode())
    parser.add_argument('--camera-name', default='default')
    parser.add_argument('--video-file', default=os.environ.get('VIDEO_FILE', 'sample.mp4'),
                        help='MP4/media path for --source-mode file (default: sample.mp4 from projects/samples)')
    parser.add_argument('--video-width', type=int, default=640)
    parser.add_argument('--video-height', type=int, default=360)
    parser.add_argument('--video-fps', type=int, default=8)
    parser.add_argument('--jpeg-quality', type=int, default=65)
    parser.add_argument('--max-frame-bytes', type=int, default=10000)
    parser.add_argument('--iio-buffer-size', type=int, default=32768)
    parser.add_argument('--credit-bytes', type=int, default=4096)
    parser.add_argument('--metrics-log', default=None)
    parser.add_argument('--frame-dump-dir', default=None)
    parser.add_argument('--duration', type=float, default=float(os.environ.get('VIDEO_TX_DURATION', '0')),
                        help='Seconds to stream then stop (0 = until Ctrl-C). Demo default via launcher: 30')
    parser.add_argument('--notify', action='store_true', default=os.environ.get('VIDEO_TX_NOTIFY', '1') != '0',
                        help='Show Qt alert when duration ends')
    args = parser.parse_args()
    if args.source_mode == 'file':
        args.video_file = resolve_video_file(args.video_file)
        if not os.path.isfile(args.video_file):
            raise SystemExit(f'Video file not found: {args.video_file}')
    else:
        args.video_file = ''

    app = QtWidgets.QApplication(sys.argv)
    tb = LiveVideoTx(args)
    extra = f' file={args.video_file}' if args.source_mode == 'file' else ''
    print(f"TX uri={args.tx_uri} freq={args.freq/1e9:.4f} GHz mode={args.source_mode}{extra} "
          f"video={args.video_width}x{args.video_height}@{args.video_fps} "
          f"max={args.max_frame_bytes} duration={args.duration or 'infinite'}s", flush=True)

    def report_status():
        print('TX status: ' + tb.epy_block_1.get_status(), flush=True)

    timer = QtCore.QTimer()
    timer.timeout.connect(report_status)
    timer.start(2000)

    finished = {'value': False}

    def shutdown(*_):
        if finished['value']:
            return
        finished['value'] = True
        tb.stop()
        tb.wait()
        app.quit()

    def duration_done():
        print('[VIDEO TX] stream duration reached', flush=True)
        if args.notify:
            QtWidgets.QMessageBox.information(
                None, 'ofdm-link TX video', 'send video done done')
        shutdown()

    signal.signal(signal.SIGINT, shutdown)
    signal.signal(signal.SIGTERM, shutdown)
    tb.start()
    report_status()
    if args.duration and args.duration > 0:
        QtCore.QTimer.singleShot(int(args.duration * 1000), duration_done)
    app.exec_()


if __name__ == '__main__':
    main()
