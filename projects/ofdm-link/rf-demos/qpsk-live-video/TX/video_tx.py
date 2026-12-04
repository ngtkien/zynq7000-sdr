#!/usr/bin/env python3
"""PlutoSky two-board live video transmitter with Start/Stop control and per-stage GUI."""
import argparse
import gc
import glob
import os
import signal
import sys
import time

from gnuradio import digital, gr, iio, qtgui
from gnuradio.fft import window
from PyQt5 import Qt, QtCore, QtWidgets
import sip

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
LIVE_VIDEO_ROOT = os.path.dirname(HERE)
if LIVE_VIDEO_ROOT not in sys.path:
    sys.path.insert(0, LIVE_VIDEO_ROOT)

from qpsk_video_common import DEFAULT_ANDROID_BIND, DEFAULT_ANDROID_PORT  # noqa: E402
import stage_monitor  # noqa: E402
import video_source_block as epy_block_1  # noqa: E402


def _clear_layout(layout):
    while layout.count():
        item = layout.takeAt(0)
        w = item.widget()
        if w is not None:
            w.setParent(None)
            w.deleteLater()


class TxFlowgraph(gr.top_block):
    """Recreatable GNU Radio TX flowgraph (ensures clean IIO buffer teardown/reopen)."""

    def __init__(self, args, tx_attenuation):
        gr.top_block.__init__(self, 'Live Video Transmitter A Flowgraph', catch_exceptions=True)
        self.bit_rate = args.bit_rate
        self.symbol_rate = self.bit_rate // 2
        self.sps = args.sps
        self.tx_uri = args.tx_uri
        self.tx_attenuation = float(tx_attenuation)
        self.freq = args.freq
        self.excess_bw = args.excess_bw
        self.bandwidth = int(self.symbol_rate * 1.2)
        self.samp_rate_after_constellation = int(self.symbol_rate * self.sps)
        self.qpsk = digital.constellation_rect(
            [0.707 + 0.707j, -0.707 + 0.707j, -0.707 - 0.707j, 0.707 - 0.707j],
            [0, 1, 2, 3], 4, 2, 2, 1, 1,
        ).base()

        self.epy_block_1 = epy_block_1.VideoSource(
            source_mode=args.source_mode,
            camera_name=args.camera_name,
            video_width=args.video_width,
            video_height=args.video_height,
            video_fps=args.video_fps,
            jpeg_quality=args.jpeg_quality,
            max_frame_bytes=args.max_frame_bytes,
            radio_bitrate=self.bit_rate,
            video_path=args.video_file,
            listen_port=args.listen_port,
            listen_bind=args.android_bind,
            listen_token=args.android_token,
        )
        self.digital_constellation_modulator_0 = digital.generic_mod(
            constellation=self.qpsk,
            differential=True,
            samples_per_symbol=self.sps,
            pre_diff_code=True,
            excess_bw=self.excess_bw,
            verbose=False,
            log=False,
            truncate=False,
        )
        self.r2_sink = iio.fmcomms2_sink_fc32(
            self.tx_uri if self.tx_uri else iio.get_pluto_uri(),
            [True, True],
            args.iio_buffer_size,
            False,
        )
        self.r2_sink.set_len_tag_key('')
        self.r2_sink.set_bandwidth(self.bandwidth)
        self.r2_sink.set_frequency(int(self.freq))
        self.r2_sink.set_samplerate(self.samp_rate_after_constellation)
        self.r2_sink.set_attenuation(0, self.tx_attenuation)
        self.r2_sink.set_filter_params('Auto', '', 0, 0)

        # Stage D non-blocking monitor taps
        self.tx_iq_probe = stage_monitor.IQStageProbe(
            interval_s=0.12, max_samples=2048, compute_qpsk_evm=False
        )
        self.tx_freq_sink = qtgui.freq_sink_c(
            1024, window.WIN_BLACKMAN_hARRIS, self.freq,
            self.samp_rate_after_constellation, 'Stage D: TX QPSK+RRC Spectrum', 1, None,
        )
        self.tx_freq_sink.set_update_time(0.15)
        self.tx_freq_sink.set_y_axis(-100, 10)
        self.tx_freq_sink.set_y_label('Relative Gain', 'dB')
        self.tx_freq_sink.enable_grid(True)
        self.tx_freq_sink.disable_legend()

        self.tx_time_sink = qtgui.time_sink_c(
            1024, self.samp_rate_after_constellation, 'Stage D: TX Baseband I/Q Envelope', 1, None,
        )
        self.tx_time_sink.set_update_time(0.15)
        self.tx_time_sink.set_y_axis(-1.5, 1.5)
        self.tx_time_sink.set_y_label('Amplitude', '')
        self.tx_time_sink.enable_grid(True)
        self.tx_time_sink.set_line_label(0, 'I (In-phase)')
        self.tx_time_sink.set_line_label(1, 'Q (Quadrature)')
        self.tx_time_sink.set_line_color(0, 'blue')
        self.tx_time_sink.set_line_color(1, 'red')

        self.tx_const_sink = qtgui.const_sink_c(
            1024, 'Stage D: TX Modulated Baseband (with RRC ISI)', 1, None,
        )
        self.tx_const_sink.set_update_time(0.15)
        self.tx_const_sink.set_y_axis(-1.8, 1.8)
        self.tx_const_sink.set_x_axis(-1.8, 1.8)
        self.tx_const_sink.enable_grid(True)
        self.tx_const_sink.disable_legend()

        self.connect((self.epy_block_1, 0), (self.digital_constellation_modulator_0, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.r2_sink, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.tx_iq_probe, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.tx_freq_sink, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.tx_time_sink, 0))
        self.connect((self.digital_constellation_modulator_0, 0), (self.tx_const_sink, 0))

        for name in ('bytes2chunks', 'symbol_mapper', 'diffenc', 'chunks2symbols', 'rrc_filter'):
            block = getattr(self.digital_constellation_modulator_0, name, None)
            if block is not None:
                block.set_max_noutput_items(8192)
        samples_per_byte = 4 * float(self.sps)
        self.epy_block_1._credit_bytes = args.credit_bytes
        if args.metrics_log:
            metrics_parent = os.path.dirname(args.metrics_log)
            if metrics_parent:
                os.makedirs(metrics_parent, exist_ok=True)
        self.epy_block_1._metrics_log = args.metrics_log
        self.epy_block_1._frame_dump_dir = args.frame_dump_dir
        if args.credit_bytes > 0:
            self.epy_block_1._consumed_bytes = lambda: self.r2_sink.nitems_read(0) / samples_per_byte

    def set_attenuation(self, val):
        self.tx_attenuation = float(val)
        self.r2_sink.set_attenuation(0, self.tx_attenuation)

    def qt_widgets(self):
        return (
            sip.wrapinstance(self.tx_freq_sink.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.tx_time_sink.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.tx_const_sink.qwidget(), Qt.QWidget),
        )


class LiveVideoTxWindow(QtWidgets.QWidget):
    """Persistent TX GUI window supporting Start/Stop cycles and post-run inspection."""

    def __init__(self, args, app):
        super().__init__()
        self.args = args
        self._app = app
        self.tx_uri = args.tx_uri
        self.freq = args.freq
        self.bit_rate = args.bit_rate
        self.symbol_rate = self.bit_rate // 2
        self.sps = args.sps
        self.excess_bw = args.excess_bw
        self.samp_rate_after_constellation = int(self.symbol_rate * self.sps)
        self.tx_attenuation = float(args.tx_attenuation)

        self._fg = None
        self.epy_block_1 = None  # Referenced by LiveQtBridge._make_player()
        self._running = False
        self._deadline = None
        self._active_dur = int(round(args.duration)) if args.duration and args.duration > 0 else 0
        self._closing = False

        self.setWindowTitle('Live Video Transmitter A')
        qtgui.util.check_set_qss()
        self.resize(1220, 780)
        self._build_ui()

        self._countdown_timer = QtCore.QTimer(self)
        self._countdown_timer.timeout.connect(self._on_countdown_tick)

        self._status_timer = QtCore.QTimer(self)
        self._status_timer.timeout.connect(self._report_status)
        self._status_timer.start(2000)

        self._ui_timer = QtCore.QTimer(self)
        self._ui_timer.timeout.connect(self.refresh_stages)
        self._ui_timer.start(200)

    def _build_ui(self):
        root = QtWidgets.QVBoxLayout(self)
        root.setContentsMargins(8, 8, 8, 8)
        root.setSpacing(6)

        # Top control bar: Start/Stop + Duration + State + TX Attenuation + RF summary
        top_bar = QtWidgets.QHBoxLayout()
        top_bar.setSpacing(8)

        self._start_btn = QtWidgets.QPushButton('Start TX')
        self._start_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self._start_btn.setStyleSheet(
            'QPushButton { background:#15803d; color:#f0fdf4; border:1px solid #22c55e; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#16a34a; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self._start_btn.clicked.connect(self.start_stream)
        top_bar.addWidget(self._start_btn)

        self._stop_btn = QtWidgets.QPushButton('Stop TX')
        self._stop_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self._stop_btn.setEnabled(False)
        self._stop_btn.setStyleSheet(
            'QPushButton { background:#b91c1c; color:#fef2f2; border:1px solid #ef4444; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#dc2626; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self._stop_btn.clicked.connect(lambda: self.stop_stream(reason='Stopped by user', completed=False))
        top_bar.addWidget(self._stop_btn)

        dur_lbl = QtWidgets.QLabel('Duration (s):')
        dur_lbl.setStyleSheet('font-weight:600; font-size:11px;')
        top_bar.addWidget(dur_lbl)
        self._dur_spin = QtWidgets.QSpinBox()
        self._dur_spin.setRange(0, 3600)
        self._dur_spin.setSpecialValueText('Continuous')
        self._dur_spin.setValue(self._active_dur)
        self._dur_spin.setFixedWidth(90)
        top_bar.addWidget(self._dur_spin)

        self._state_badge = QtWidgets.QLabel('STOPPED')
        self._state_badge.setStyleSheet(
            'background:#1e293b; color:#cbd5e1; border:1px solid #475569; '
            'border-radius:5px; padding:4px 8px; font-family:monospace; font-weight:700; font-size:11px;'
        )
        top_bar.addWidget(self._state_badge)

        atten_lbl = QtWidgets.QLabel('TX Atten (dB):')
        atten_lbl.setStyleSheet('font-weight:600; font-size:11px;')
        top_bar.addWidget(atten_lbl)
        self._atten_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
        self._atten_slider.setRange(0, 60)
        self._atten_slider.setValue(int(round(self.tx_attenuation)))
        self._atten_slider.setFixedWidth(130)
        top_bar.addWidget(self._atten_slider)
        self._atten_val_lbl = QtWidgets.QLabel(f'{self.tx_attenuation:.1f} dB')
        self._atten_val_lbl.setStyleSheet('font-family:monospace; font-weight:700; min-width:52px;')
        top_bar.addWidget(self._atten_val_lbl)
        self._atten_slider.valueChanged.connect(self._on_atten_changed)

        self._rf_summary_lbl = QtWidgets.QLabel(
            f'URI: {self.tx_uri} | {self.freq / 1e9:.4f} GHz | '
            f'{self.bit_rate / 1e3:.0f} kbps QPSK ({self.samp_rate_after_constellation / 1e6:.3f} MSPS)'
        )
        self._rf_summary_lbl.setStyleSheet('color:#64748b; font-size:11px; font-family:monospace;')
        top_bar.addWidget(self._rf_summary_lbl, 1)
        root.addLayout(top_bar)

        self.ribbon = stage_monitor.PipelineRibbon([
            ('A', 'Capture', 0),
            ('B', 'JPEG Encode', 1),
            ('C', '796B Framing', 1),
            ('D', 'QPSK + RRC', 2),
            ('E', 'FPGA / AD9361', 3),
        ])
        root.addWidget(self.ribbon)

        self.monitor_tabs = Qt.QTabWidget()
        root.addWidget(self.monitor_tabs, 1)
        self.ribbon.stage_clicked.connect(self.monitor_tabs.setCurrentIndex)

        # Tab 0: Live source & overview
        tab0 = QtWidgets.QWidget()
        tab0_layout = QtWidgets.QVBoxLayout(tab0)
        self._player_slot = QtWidgets.QVBoxLayout()
        self.monitor_tabs_layout_0 = self._player_slot
        tab0_layout.addLayout(self._player_slot, 1)

        strip = QtWidgets.QHBoxLayout()
        self._ov_cap = stage_monitor.StageCard('Stage A · Capture', ['Mode / Input', 'Original Res', 'Encode FPS'])
        self._ov_jpeg = stage_monitor.StageCard('Stage B · JPEG Encode', ['TX Size / Q', 'Last / Avg Bytes', 'Encode Time'])
        self._ov_frame = stage_monitor.StageCard('Stage C · Framing & Credit', ['Session / Seq', 'Video / Idle Pkts', 'Drops / Oversize'])
        self._ov_phy = stage_monitor.StageCard('Stage D & E · Baseband / RF', ['Baseband RMS', 'Peak I/Q & PAPR', 'AD9361 TX Atten'])
        for c in (self._ov_cap, self._ov_jpeg, self._ov_frame, self._ov_phy):
            strip.addWidget(c, 1)
        tab0_layout.addLayout(strip)
        self.monitor_tabs.addTab(tab0, 'Live source & overview')

        # Tab 1: Stage B & C — JPEG & 796B Framing
        tab1 = QtWidgets.QWidget()
        tab1_layout = QtWidgets.QVBoxLayout(tab1)
        self._tx_pkt_anatomy = stage_monitor.WirePacketAnatomyWidget()
        tab1_layout.addWidget(self._tx_pkt_anatomy)

        t1_cards = QtWidgets.QHBoxLayout()
        self._b_card = stage_monitor.StageCard(
            'Stage B · JPEG Compression & Size Budget',
            ['Resolution', 'JPEG Quality', 'Last / Max Bytes', 'Average Bytes', 'Encode Latency', 'Oversize Dropped'],
            with_bar=True,
        )
        self._c_card = stage_monitor.StageCard(
            'Stage C · Unit Splitting & Wire Flow Control',
            ['Session ID', 'Last Sequence', 'Parts per Unit', 'Last Wire CRC32', 'Queue Depth / Drop', 'IIO Credit Headroom'],
            with_bar=True,
        )
        self._d_duty_card = stage_monitor.StageCard(
            'Stage C -> D · Bit-Pipe Duty Cycle',
            ['Total Wire Packets', 'Video Packets (kind=1)', 'Idle Fill Packets (kind=0)', 'Video Air Duty', 'Nominal Air Bitrate'],
            with_bar=True,
        )
        for c in (self._b_card, self._c_card, self._d_duty_card):
            t1_cards.addWidget(c, 1)
        tab1_layout.addLayout(t1_cards)
        tab1_layout.addStretch(1)
        self.monitor_tabs.addTab(tab1, 'Stage B & C: JPEG & 796B framing')

        # Tab 2: Stage D — TX QPSK + RRC Baseband
        tab2 = QtWidgets.QWidget()
        tab2_layout = QtWidgets.QVBoxLayout(tab2)
        self._stage_d_plots_grid = QtWidgets.QGridLayout()
        tab2_layout.addLayout(self._stage_d_plots_grid, 1)
        self._tx_phy_card = stage_monitor.StageCard(
            f'Stage D · TX Complex Baseband Metrics (Diff QPSK + RRC, alpha={self.excess_bw:.2f}, SPS={self.sps})',
            ['Baseband RMS', 'Peak I / Q', 'PAPR', 'DC Offset (I, Q)', 'Sample Rate / IIO Buf'],
        )
        tab2_layout.addWidget(self._tx_phy_card)
        self.monitor_tabs.addTab(tab2, 'Stage D: TX QPSK + RRC baseband')

        # Tab 3: Stage E — PlutoSky FPGA & AD9361 TX
        self.fpga_tab = stage_monitor.FpgaHardwareTab(
            uri=self.tx_uri, role='tx', enabled=not self.args.no_fpga_telemetry
        )
        self.monitor_tabs.addTab(self.fpga_tab, 'Stage E: PlutoSky FPGA & AD9361 TX')

    def _set_badge(self, text, state='idle'):
        styles = {
            'running': ('#0f2d22', '#22c55e', '#d1fae5'),
            'done': ('#1e3a5f', '#38bdf8', '#e0f2fe'),
            'stopped': ('#1e293b', '#64748b', '#cbd5e1'),
        }
        bg, border, fg = styles.get(state, styles['stopped'])
        self._state_badge.setText(text)
        self._state_badge.setStyleSheet(
            f'background:{bg}; color:{fg}; border:1px solid {border}; '
            f'border-radius:5px; padding:4px 8px; font-family:monospace; font-weight:700; font-size:11px;'
        )

    def _cleanup_flowgraph(self):
        if self._fg is not None:
            _clear_layout(self._player_slot)
            _clear_layout(self._stage_d_plots_grid)
            self.epy_block_1 = None
            self._fg = None
            QtWidgets.QApplication.processEvents()
            gc.collect()

    def start_stream(self, _checked=False, *, raise_on_error=False):
        if self._running or self._closing:
            return
        self._cleanup_flowgraph()
        try:
            fg = TxFlowgraph(self.args, tx_attenuation=self.tx_attenuation)
            self._fg = fg
            self.epy_block_1 = fg.epy_block_1
            freq_win, time_win, const_win = fg.qt_widgets()
            self._stage_d_plots_grid.addWidget(freq_win, 0, 0, 1, 2)
            self._stage_d_plots_grid.addWidget(time_win, 1, 0, 1, 1)
            self._stage_d_plots_grid.addWidget(const_win, 1, 1, 1, 1)
            self._stage_d_plots_grid.setRowStretch(0, 1)
            self._stage_d_plots_grid.setRowStretch(1, 1)

            fg.start()
        except Exception as exc:
            self._cleanup_flowgraph()
            self._running = False
            self._start_btn.setEnabled(True)
            self._stop_btn.setEnabled(False)
            self._dur_spin.setEnabled(True)
            self._set_badge(f'ERROR: {exc}', 'stopped')
            print(f'[VIDEO TX] Failed to open {self.args.tx_uri}: {exc}', file=sys.stderr, flush=True)
            if raise_on_error:
                raise
            return

        self._running = True
        self._start_btn.setEnabled(False)
        self._stop_btn.setEnabled(True)
        self._dur_spin.setEnabled(False)

        dur = int(self._dur_spin.value())
        self._active_dur = dur
        if dur > 0:
            self._deadline = time.monotonic() + dur
            self._set_badge(f'RUNNING ({dur}s left)', 'running')
            self._countdown_timer.start(250)
        else:
            self._deadline = None
            self._set_badge('RUNNING (continuous)', 'running')
        self._report_status()

    @QtCore.pyqtSlot()
    def stop_stream(self, reason='STOPPED — GUI kept open', completed=False):
        self._countdown_timer.stop()
        self._deadline = None
        if self._fg is not None and self._running:
            self._fg.stop()
            self._fg.wait()
            QtWidgets.QApplication.processEvents()
        self._running = False
        self._start_btn.setEnabled(True)
        self._stop_btn.setEnabled(False)
        self._dur_spin.setEnabled(True)
        self._set_badge(reason, 'done' if completed else 'stopped')
        if completed and self.args.auto_exit:
            self.shutdown()

    def _on_countdown_tick(self):
        if not self._running or self._deadline is None:
            return
        rem = self._deadline - time.monotonic()
        if rem <= 0.0:
            print('[VIDEO TX] stream duration reached', flush=True)
            self.stop_stream(
                reason=f'DONE ({self._active_dur}s) — GUI kept open',
                completed=True,
            )
            if self.args.notify and not self.args.auto_exit:
                QtWidgets.QMessageBox.information(
                    self, 'ofdm-link TX video', 'send video done done'
                )
        else:
            self._set_badge(f'RUNNING ({rem:.0f}s left)', 'running')

    def _on_atten_changed(self, value):
        self.tx_attenuation = float(value)
        self._atten_val_lbl.setText(f'{self.tx_attenuation:.1f} dB')
        if self._fg is not None and self._running:
            self._fg.set_attenuation(self.tx_attenuation)

    def _report_status(self):
        if self.epy_block_1 is not None and self._running:
            print('TX status: ' + self.epy_block_1.get_status(), flush=True)

    def refresh_stages(self):
        fpga = self.fpga_tab.refresh()
        if fpga and fpga['connected']:
            e_tag = 'dfe_rf' if fpga['has_dfe'] else 'bypass'
            e_txt = f"{e_tag} | atten {self.tx_attenuation:.0f} dB"
            e_state = 'ok'
        else:
            e_txt = f"atten {self.tx_attenuation:.0f} dB"
            e_state = 'warn' if not self.args.no_fpga_telemetry else 'idle'
        self.ribbon.set_stage('E', e_txt, e_state)

        if self._fg is None or self.epy_block_1 is None:
            return
        st = self.epy_block_1.get_stage_stats()
        iq = self._fg.tx_iq_probe.get_snapshot()

        cw, ch = st['capture_size']
        tw, th = st['tx_size']
        enc_fps = st['encode_fps']
        a_state = 'err' if st['error'] else ('ok' if (cw > 0 and self._running) else 'idle')
        self.ribbon.set_stage('A', f"{cw}x{ch} -> {enc_fps:.1f}/{st['target_fps']} fps", a_state)
        b_state = 'warn' if st['oversize_frames'] > 0 else ('ok' if st['encoded_frames'] > 0 else 'idle')
        self.ribbon.set_stage('B', f"Q={st['last_quality']} | {st['last_bytes']/1024:.1f} kB", b_state)
        c_state = 'warn' if st['dropped_frames'] > 0 else ('ok' if st['sent_packets'] > 0 else 'idle')
        self.ribbon.set_stage('C', f"seq #{st['last_sequence']} ({st['last_parts']}p) | duty {st['video_duty_pct']:.0f}%", c_state)
        d_state = 'ok' if (iq['active'] and self._running) else 'idle'
        self.ribbon.set_stage('D', f"{iq['rms_dbfs']:.1f} dBFS | PAPR {iq['papr_db']:.1f} dB", d_state)

        self._ov_cap.set_value('Mode / Input', st['source_label'])
        self._ov_cap.set_value('Original Res', f'{cw}x{ch}')
        self._ov_cap.set_value('Encode FPS', f"{enc_fps:.2f} / {st['target_fps']} fps")

        self._ov_jpeg.set_value('TX Size / Q', f"{tw}x{th} | Q={st['last_quality']} (tgt {st['target_quality']})")
        self._ov_jpeg.set_value('Last / Avg Bytes', f"{st['last_bytes']:,} / {st['avg_bytes']:,.0f} B")
        self._ov_jpeg.set_value('Encode Time', f"{st['last_encode_ms']:.1f} ms")

        self._ov_frame.set_value('Session / Seq', f"0x{st['session']:08x} / #{st['last_sequence']}")
        self._ov_frame.set_value('Video / Idle Pkts', f"{st['video_packets']:,} / {st['idle_packets']:,}")
        self._ov_frame.set_value('Drops / Oversize', f"{st['dropped_frames']} / {st['oversize_frames']}")

        self._ov_phy.set_value('Baseband RMS', f"{iq['rms']:.3f} ({iq['rms_dbfs']:.1f} dBFS)")
        self._ov_phy.set_value('Peak I/Q & PAPR', f"({iq['peak_i']:.2f}, {iq['peak_q']:.2f}) | {iq['papr_db']:.1f} dB")
        self._ov_phy.set_value('AD9361 TX Atten', f'-{self.tx_attenuation:.1f} dB')

        self._tx_pkt_anatomy.update_fields(
            f"SYNC: acdda4e2f28c20fc  |  Session: 0x{st['session']:08x}  |  Seq: #{st['last_sequence']}  |  "
            f"Parts: {st['last_parts']}  |  Last Wire CRC32: {st['last_crc_hex']}  |  Video Duty: {st['video_duty_pct']:.1f}%"
        )
        self._b_card.set_value('Resolution', f'{cw}x{ch} -> {tw}x{th}')
        self._b_card.set_value('JPEG Quality', f"{st['last_quality']} (target {st['target_quality']})")
        self._b_card.set_value('Last / Max Bytes', f"{st['last_bytes']:,} / {st['max_bytes']:,} B")
        self._b_card.set_value('Average Bytes', f"{st['avg_bytes']:,.1f} B ({st['encoded_frames']} frames)")
        self._b_card.set_value('Encode Latency', f"{st['last_encode_ms']:.2f} ms")
        self._b_card.set_value('Oversize Dropped', str(st['oversize_frames']))
        budget_pct = 100.0 * st['last_bytes'] / max(1, st['max_bytes'])
        self._b_card.set_bar(st['last_bytes'], st['max_bytes'], f'JPEG Budget: {budget_pct:.1f}%',
                              '#f59e0b' if budget_pct > 90 else '#2563eb')

        self._c_card.set_value('Session ID', f"0x{st['session']:08x}")
        self._c_card.set_value('Last Sequence', f"#{st['last_sequence']}")
        self._c_card.set_value('Parts per Unit', f"{st['last_parts']} pkts (768 B max payload)")
        self._c_card.set_value('Last Wire CRC32', st['last_crc_hex'])
        self._c_card.set_value('Queue Depth / Drop', f"{st['queue_depth']} / {st['dropped_frames']}")
        self._c_card.set_value('IIO Credit Headroom', f"{st['last_credit_avail']:,} / {st['credit_bytes']:,} B")
        self._c_card.set_bar(st['last_credit_avail'], max(1, st['credit_bytes']),
                             f"Credit Avail: {st['last_credit_avail']:,} / {st['credit_bytes']:,} B", '#10b981')

        self._d_duty_card.set_value('Total Wire Packets', f"{st['sent_packets']:,}")
        self._d_duty_card.set_value('Video Packets (kind=1)', f"{st['video_packets']:,}")
        self._d_duty_card.set_value('Idle Fill Packets (kind=0)', f"{st['idle_packets']:,}")
        self._d_duty_card.set_value('Video Air Duty', f"{st['video_duty_pct']:.1f}%")
        self._d_duty_card.set_value('Nominal Air Bitrate', f'{self.bit_rate / 1e6:.3f} Mbps ({self.symbol_rate / 1e3:.0f} ksym/s)')
        self._d_duty_card.set_bar(st['video_duty_pct'], 100.0, f"Video Payload Duty: {st['video_duty_pct']:.1f}%", '#6366f1')

        self._tx_phy_card.set_value('Baseband RMS', f"{iq['rms']:.4f} ({iq['rms_dbfs']:.1f} dBFS)")
        self._tx_phy_card.set_value('Peak I / Q', f"({iq['peak_i']:.3f}, {iq['peak_q']:.3f})")
        self._tx_phy_card.set_value('PAPR', f"{iq['papr_db']:.2f} dB")
        self._tx_phy_card.set_value('DC Offset (I, Q)', f"({iq['dc_i']:+.4f}, {iq['dc_q']:+.4f})")
        self._tx_phy_card.set_value('Sample Rate / IIO Buf', f"{self.samp_rate_after_constellation / 1e6:.3f} MSPS / {self.args.iio_buffer_size}")

    def shutdown(self):
        if self._closing:
            return
        self._closing = True
        self._countdown_timer.stop()
        self._status_timer.stop()
        self._ui_timer.stop()
        self.stop_stream(completed=False)
        self._cleanup_flowgraph()
        self.fpga_tab.stop()
        self._app.quit()

    def closeEvent(self, event):
        if not self._closing:
            self._closing = True
            self._countdown_timer.stop()
            self._status_timer.stop()
            self._ui_timer.stop()
            self.stop_stream(completed=False)
            self._cleanup_flowgraph()
            self.fpga_tab.stop()
        event.accept()


def default_mode():
    if os.environ.get('VIDEO_SOURCE_MODE'):
        return os.environ['VIDEO_SOURCE_MODE']
    return 'camera' if glob.glob('/dev/video*') else 'test'


def default_tx_uri():
    if os.environ.get('TX_URI'):
        return os.environ['TX_URI']
    if os.environ.get('TX_IP'):
        return f"ip:{os.environ['TX_IP']}"
    return 'ip:192.168.5.201'


def default_video_file():
    here = os.path.dirname(os.path.abspath(__file__))
    # TX/ -> qpsk-live-video -> rf-demos -> ofdm-link -> projects -> repo
    projects = os.path.abspath(os.path.join(here, '..', '..', '..', '..'))
    repo_sample = os.path.join(projects, 'samples', 'sample.mp4')
    if os.path.isfile(repo_sample):
        return repo_sample
    pkg_sample = os.path.abspath(os.path.join(here, '..', 'samples', 'sample.mp4'))
    if os.path.isfile(pkg_sample):
        return pkg_sample
    return repo_sample


def resolve_video_file(path):
    if not path:
        return ''
    path = os.path.expanduser(path)
    if os.path.isfile(path):
        return os.path.abspath(path)
    here = os.path.dirname(os.path.abspath(__file__))
    # TX/ -> live-video -> rf-demos -> ofdm-link -> projects -> repo
    live_root = os.path.abspath(os.path.join(here, '..'))
    ofdm_link = os.path.abspath(os.path.join(here, '..', '..', '..'))
    projects = os.path.abspath(os.path.join(ofdm_link, '..'))
    repo = os.path.abspath(os.path.join(projects, '..'))
    base = os.path.basename(path)
    candidates = [
        path,
        os.path.join(os.getcwd(), path),
        os.path.join(projects, 'samples', base),
        os.path.join(projects, 'samples', path),
        os.path.join(repo, 'projects', 'samples', base),
        os.path.join(repo, path),
        os.path.join(live_root, 'samples', base),
        os.path.join(ofdm_link, path),
        os.path.join(here, path),
        os.path.join(here, base),
    ]
    for cand in candidates:
        cand = os.path.abspath(cand)
        if os.path.isfile(cand):
            return cand
    return os.path.abspath(os.path.join(os.getcwd(), path))


def main():
    parser = argparse.ArgumentParser(description='PlutoSky two-board live video transmitter')
    parser.add_argument('--tx-uri', default=default_tx_uri())
    parser.add_argument('--freq', type=float, default=2.45e9)
    parser.add_argument('--tx-attenuation', type=float,
                        default=float(os.environ.get('VIDEO_TX_ATTENUATION', '10.0')))
    parser.add_argument('--bit-rate', type=int, default=2048000)
    parser.add_argument('--sps', type=int, default=4)
    parser.add_argument('--excess-bw', type=float, default=0.35)
    parser.add_argument('--source-mode', choices=('camera', 'test', 'file', 'net'), default=default_mode())
    parser.add_argument('--listen-port', type=int, default=int(os.environ.get('VIDEO_NET_PORT', str(DEFAULT_ANDROID_PORT))),
                        help='TCP port for --source-mode net (sends length-prefixed JPEGs)')
    parser.add_argument('--android-bind', default=os.environ.get('VIDEO_NET_BIND', DEFAULT_ANDROID_BIND),
                        help='Bind IP/interface for --source-mode net (default: 127.0.0.1; pass bench IP or 0.0.0.0 explicitly)')
    parser.add_argument('--android-token', default=os.environ.get('VIDEO_NET_TOKEN', ''),
                        help='Optional shared token required as the first bytes on --source-mode net connections')
    parser.add_argument('--camera-name', default='default')
    parser.add_argument('--video-file', default=os.environ.get('VIDEO_FILE') or default_video_file(),
                        help='MP4/media path for --source-mode file (default: projects/samples/sample.mp4)')
    parser.add_argument('--video-width', type=int, default=640)
    parser.add_argument('--video-height', type=int, default=360)
    parser.add_argument('--video-fps', type=int, default=8)
    parser.add_argument('--jpeg-quality', type=int, default=82)
    parser.add_argument('--max-frame-bytes', type=int, default=22000)
    parser.add_argument('--iio-buffer-size', type=int, default=32768)
    parser.add_argument('--credit-bytes', type=int, default=8192)
    parser.add_argument('--metrics-log', default=None)
    parser.add_argument('--frame-dump-dir', default=None)
    parser.add_argument('--duration', type=float, default=float(os.environ.get('VIDEO_TX_DURATION', '0')),
                        help='Seconds to stream before stopping TX (0 = continuous). GUI remains open unless --auto-exit')
    parser.add_argument('--notify', action='store_true', default=os.environ.get('VIDEO_TX_NOTIFY', '0') == '1',
                        help='Show Qt alert when duration ends (with GUI open)')
    parser.add_argument('--auto-exit', action='store_true', default=os.environ.get('VIDEO_TX_AUTO_EXIT', '0') == '1',
                        help='Exit GUI automatically when --duration reaches 0 (default keeps GUI open)')
    parser.add_argument('--no-autostart', action='store_true',
                        help='Open GUI in stopped state until Start TX is clicked')
    parser.add_argument('--no-fpga-telemetry', action='store_true',
                        default=os.environ.get('VIDEO_NO_FPGA_TELEMETRY', '0') == '1',
                        help='Disable background SSH polling of PlutoSky AD9361/dfe_rf registers')
    args, qt_args = parser.parse_known_args()
    if args.source_mode == 'file':
        args.video_file = resolve_video_file(args.video_file)
        if not os.path.isfile(args.video_file):
            raise SystemExit(f'Video file not found: {args.video_file}')
    else:
        args.video_file = ''

    sys.argv = [sys.argv[0]] + qt_args
    app = QtWidgets.QApplication(sys.argv)
    win = LiveVideoTxWindow(args, app)
    extra = f' file={args.video_file}' if args.source_mode == 'file' else ''
    if args.source_mode == 'net':
        extra = f' listen={args.android_bind}:{args.listen_port}' + (' (token auth)' if args.android_token else '')
    print(f"TX uri={args.tx_uri} freq={args.freq/1e9:.4f} GHz mode={args.source_mode}{extra} "
          f"video={args.video_width}x{args.video_height}@{args.video_fps} "
          f"max={args.max_frame_bytes} duration={args.duration or 'infinite'}s", flush=True)

    signal.signal(signal.SIGINT, lambda *_: win.shutdown())
    signal.signal(signal.SIGTERM, lambda *_: win.shutdown())

    if not args.no_autostart:
        try:
            win.start_stream(raise_on_error=True)
        except Exception:
            print(
                '[VIDEO TX] Check board connectivity and list available IIO URIs with: iio_info -S',
                file=sys.stderr,
                flush=True,
            )
            win.shutdown()
            app.processEvents()
            win.deleteLater()
            app.processEvents()
            sys.exit(1)
    win.show()
    app.exec_()


if __name__ == '__main__':
    main()
