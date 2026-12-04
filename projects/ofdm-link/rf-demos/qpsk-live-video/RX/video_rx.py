#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PlutoSky live video RX with Start/Stop control and per-stage GUI inspector."""

from argparse import ArgumentParser
import gc
import os
import signal
import sys
import threading

from PyQt5 import Qt, QtCore, QtWidgets
from gnuradio import analog, blocks, digital, gr, iio, qtgui
from gnuradio.fft import window
from gnuradio.filter import firdes
import sip

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
LIVE_VIDEO_ROOT = os.path.dirname(HERE)
if LIVE_VIDEO_ROOT not in sys.path:
    sys.path.insert(0, LIVE_VIDEO_ROOT)

import stage_monitor  # noqa: E402
import video_receiver_block as epy_block_0  # noqa: E402


def _default_rx_uri():
    if os.environ.get('RX_URI'):
        return os.environ['RX_URI']
    if os.environ.get('RX_IP'):
        return f"ip:{os.environ['RX_IP']}"
    return 'ip:192.168.5.200'


def _clear_layout(layout):
    while layout.count():
        item = layout.takeAt(0)
        w = item.widget()
        if w is not None:
            w.setParent(None)
            w.deleteLater()


def snipfcn_reduce_video_buffering(self):
    # Keep scheduler batches small; Windows rounds byte buffers to at least 64 KiB.
    for name in ('analog_agc2_xx_0', 'agc_c2f', 'agc_rail_i', 'agc_rail_q', 'agc_f2c',
                 'blocks_char_to_float_0_0_1_0', 'blocks_unpack_k_bits_bb_0',
                 'blocks_throttle2_1', 'channels_channel_model_0',
                 'digital_pfb_clock_sync_xxx_0', 'digital_linear_equalizer_0',
                 'digital_costas_loop_cc_0', 'digital_constellation_decoder_cb_0',
                 'digital_diff_decoder_bb_0', 'digital_map_bb_0'):
        block = getattr(self, name, None)
        if block is not None and hasattr(block, 'set_max_noutput_items'):
            block.set_max_noutput_items(8192)
    modulator = getattr(self, 'digital_constellation_modulator_0', None)
    if modulator is not None:
        for name in ('bytes2chunks', 'symbol_mapper', 'diffenc', 'chunks2symbols', 'rrc_filter'):
            block = getattr(modulator, name, None)
            if block is not None:
                block.set_max_noutput_items(8192)
    source = getattr(self, 'epy_block_1', None)
    if source is not None:
        consumer = getattr(self, 'r2_sink', None) or getattr(self, 'blocks_throttle2_1', None)
        if consumer is not None:
            samples_per_byte = 4 * float(self.sps)
            source._consumed_bytes = lambda: consumer.nitems_read(0) / samples_per_byte


def _make_const_sink(title):
    sink = qtgui.const_sink_c(1024, title, 1, None)
    sink.set_update_time(0.10)
    sink.set_y_axis(-2, 2)
    sink.set_x_axis(-2, 2)
    sink.set_trigger_mode(qtgui.TRIG_MODE_FREE, qtgui.TRIG_SLOPE_POS, 0.0, 0, '')
    sink.enable_autoscale(False)
    sink.enable_grid(True)
    sink.enable_axis_labels(True)
    sink.disable_legend()
    sink.set_line_width(0, 1)
    sink.set_line_color(0, 'blue')
    sink.set_line_style(0, 0)
    sink.set_line_marker(0, 0)
    sink.set_line_alpha(0, 1.0)
    return sink


class RxFlowgraph(gr.top_block):
    """Recreatable GNU Radio RX flowgraph (ensures clean IIO buffer teardown/reopen)."""

    def __init__(self, rx_uri, bit_rate, uhd_gain, gain_mode='manual', metrics_log=None, frame_dump_dir=None,
                 iq_nsamps=256, iq_auto_trigger=True, iq_autoscale=True):
        gr.top_block.__init__(self, 'Live Video Receiver B Flowgraph', catch_exceptions=True)
        self.bit_rate = int(bit_rate)
        self.symbol_rate = self.bit_rate / 2.0
        self.sps = 4
        self.qpsk = digital.constellation_rect(
            [0.707 + 0.707j, -0.707 + 0.707j, -0.707 - 0.707j, 0.707 - 0.707j],
            [0, 1, 2, 3], 4, 2, 2, 1, 1,
        ).base()
        self.nfilts = 32
        self.variable_adaptive_algorithm = digital.adaptive_algorithm_cma(self.qpsk, 0.0006, 4).base()
        self.uhd_gain = float(uhd_gain)
        self.gain_mode = str(gain_mode)
        self.samp_rate_after_constellation = int(self.symbol_rate * self.sps)
        self.rx_uri = rx_uri
        self.rrc_taps = firdes.root_raised_cosine(
            self.nfilts, self.nfilts, 1.0 / float(self.sps), 0.35, 11 * self.sps * self.nfilts
        )
        self.phase_bw = 0.045
        self.freq = 2.45e9
        self.excess_bw = 0.35

        # Open the IIO device before allocating gr-qtgui sinks so a connection
        # failure never leaves orphaned C++ Qt widgets to segfault on teardown.
        self.r2_source = iio.fmcomms2_source_fc32(
            self.rx_uri if self.rx_uri else iio.get_pluto_uri(), [True, True], 32768
        )
        self.r2_source.set_len_tag_key('')
        self.r2_source.set_frequency(int(self.freq))
        self.r2_source.set_samplerate(self.samp_rate_after_constellation)
        self.r2_source.set_gain_mode(0, self.gain_mode)
        if self.gain_mode == 'manual':
            self.r2_source.set_gain(0, self.uhd_gain)
        self.r2_source.set_quadrature(True)
        self.r2_source.set_rfdc(True)
        self.r2_source.set_bbdc(True)
        self.r2_source.set_filter_params('Auto', '', 0, 0)

        self.rx_iq_time = qtgui.time_sink_c(
            int(iq_nsamps), self.samp_rate_after_constellation,
            'Stage F1: Received Baseband I/Q', 1, None,
        )
        self.rx_iq_time.set_update_time(0.15)
        self.rx_iq_time.set_y_axis(-1.0, 1.0)
        self.rx_iq_time.set_y_label('Amplitude', 'FS')
        self.rx_iq_time.enable_tags(False)
        self.rx_iq_time.set_trigger_mode(
            qtgui.TRIG_MODE_AUTO if iq_auto_trigger else qtgui.TRIG_MODE_FREE,
            qtgui.TRIG_SLOPE_POS, 0.0, 0.0, 0, '',
        )
        self.rx_iq_time.enable_autoscale(bool(iq_autoscale))
        self.rx_iq_time.enable_grid(True)
        self.rx_iq_time.enable_axis_labels(True)
        self.rx_iq_time.enable_control_panel(False)
        self.rx_iq_time.enable_stem_plot(False)
        self.rx_iq_time.set_line_label(0, 'I (In-phase)')
        self.rx_iq_time.set_line_label(1, 'Q (Quadrature)')
        self.rx_iq_time.set_line_color(0, 'blue')
        self.rx_iq_time.set_line_color(1, 'red')
        self.rx_iq_time.set_line_width(0, 2)
        self.rx_iq_time.set_line_width(1, 2)
        self.rx_iq_time.set_line_alpha(0, 0.85)
        self.rx_iq_time.set_line_alpha(1, 0.85)

        self.qtgui_freq_sink_x_0 = qtgui.freq_sink_c(
            1024, window.WIN_BLACKMAN_hARRIS, self.freq,
            self.samp_rate_after_constellation, 'Received spectrum', 1, None
        )
        self.qtgui_freq_sink_x_0.set_update_time(0.10)
        self.qtgui_freq_sink_x_0.set_y_axis(-140, 10)
        self.qtgui_freq_sink_x_0.set_y_label('Relative Gain', 'dB')
        self.qtgui_freq_sink_x_0.enable_grid(True)
        self.qtgui_freq_sink_x_0.enable_axis_labels(True)
        self.qtgui_freq_sink_x_0.enable_control_panel(False)
        self.qtgui_freq_sink_x_0.disable_legend()

        self.qtgui_const_sink_x_0_0_0 = _make_const_sink('F1: Raw AD9361 I/Q')
        self.qtgui_const_sink_x_0_0_1_0 = _make_const_sink('F2: PFB Clock Sync (RRC, SPS=4->2)')
        self.qtgui_const_sink_x_0_0_2 = _make_const_sink('F3: CMA Linear Equalizer (15 taps)')
        self.qtgui_const_sink_x_0 = _make_const_sink('F4: Costas Loop (4th-order Carrier Recovery)')

        self.epy_block_0 = epy_block_0.VideoReceiver()
        self.epy_block_0._metrics_log = metrics_log
        self.epy_block_0._frame_dump_dir = frame_dump_dir

        self.analog_agc2_xx_0 = analog.agc2_cc(1e-1, 1e-3, 0.45, 1.0)
        self.analog_agc2_xx_0.set_max_gain(64.0)
        self.agc_c2f = blocks.complex_to_float(1)
        self.agc_rail_i = analog.rail_ff(-0.8, 0.8)
        self.agc_rail_q = analog.rail_ff(-0.8, 0.8)
        self.agc_f2c = blocks.float_to_complex(1)
        self.digital_pfb_clock_sync_xxx_0 = digital.pfb_clock_sync_ccf(
            self.sps, (2 * 3.14 / 100.0), self.rrc_taps, self.nfilts, 0, 0.5, 2
        )
        self.digital_map_bb_0 = digital.map_bb([0, 1, 2, 3])
        self.digital_linear_equalizer_0 = digital.linear_equalizer(
            15, 2, self.variable_adaptive_algorithm, True, [], 'corr_est'
        )
        self.digital_diff_decoder_bb_0 = digital.diff_decoder_bb(4, digital.DIFF_DIFFERENTIAL)
        self.digital_costas_loop_cc_0 = digital.costas_loop_cc(self.phase_bw, 4, False)
        self.digital_constellation_decoder_cb_0 = digital.constellation_decoder_cb(self.qpsk)
        self.blocks_unpack_k_bits_bb_0 = blocks.unpack_k_bits_bb(2)

        self.raw_probe = stage_monitor.IQStageProbe(interval_s=0.12, max_samples=2048, compute_qpsk_evm=False)
        self.costas_probe = stage_monitor.IQStageProbe(interval_s=0.12, max_samples=2048, compute_qpsk_evm=True)
        self.sym_probe = stage_monitor.SymbolStageProbe(interval_s=0.15, max_symbols=4096)

        self.connect((self.blocks_unpack_k_bits_bb_0, 0), (self.epy_block_0, 0))
        self.connect((self.digital_constellation_decoder_cb_0, 0), (self.digital_diff_decoder_bb_0, 0))
        self.connect((self.digital_costas_loop_cc_0, 0), (self.digital_constellation_decoder_cb_0, 0))
        self.connect((self.digital_costas_loop_cc_0, 0), (self.qtgui_const_sink_x_0, 0))
        self.connect((self.digital_costas_loop_cc_0, 0), (self.costas_probe, 0))
        self.connect((self.digital_diff_decoder_bb_0, 0), (self.digital_map_bb_0, 0))
        self.connect((self.digital_linear_equalizer_0, 0), (self.digital_costas_loop_cc_0, 0))
        self.connect((self.digital_linear_equalizer_0, 0), (self.qtgui_const_sink_x_0_0_2, 0))
        self.connect((self.digital_map_bb_0, 0), (self.blocks_unpack_k_bits_bb_0, 0))
        self.connect((self.digital_map_bb_0, 0), (self.sym_probe, 0))
        self.connect((self.digital_pfb_clock_sync_xxx_0, 0), (self.digital_linear_equalizer_0, 0))
        self.connect((self.digital_pfb_clock_sync_xxx_0, 0), (self.qtgui_const_sink_x_0_0_1_0, 0))
        self.connect((self.r2_source, 0), (self.analog_agc2_xx_0, 0))
        self.connect((self.analog_agc2_xx_0, 0), (self.agc_c2f, 0))
        self.connect((self.agc_c2f, 0), (self.agc_rail_i, 0))
        self.connect((self.agc_c2f, 1), (self.agc_rail_q, 0))
        self.connect((self.agc_rail_i, 0), (self.agc_f2c, 0))
        self.connect((self.agc_rail_q, 0), (self.agc_f2c, 1))
        self.connect((self.agc_f2c, 0), (self.digital_pfb_clock_sync_xxx_0, 0))
        self.connect((self.r2_source, 0), (self.qtgui_const_sink_x_0_0_0, 0))
        self.connect((self.r2_source, 0), (self.qtgui_freq_sink_x_0, 0))
        self.connect((self.r2_source, 0), (self.rx_iq_time, 0))
        self.connect((self.r2_source, 0), (self.raw_probe, 0))

        snipfcn_reduce_video_buffering(self)

    def set_uhd_gain(self, uhd_gain):
        self.uhd_gain = float(uhd_gain)
        if self.gain_mode == 'manual':
            self.r2_source.set_gain(0, self.uhd_gain)

    def set_gain_mode(self, mode):
        self.gain_mode = str(mode)
        self.r2_source.set_gain_mode(0, self.gain_mode)
        if self.gain_mode == 'manual':
            self.r2_source.set_gain(0, self.uhd_gain)

    def set_iq_nsamps(self, nsamps):
        self.rx_iq_time.set_nsamps(int(nsamps))

    def set_iq_trigger(self, auto_trigger):
        self.rx_iq_time.set_trigger_mode(
            qtgui.TRIG_MODE_AUTO if auto_trigger else qtgui.TRIG_MODE_FREE,
            qtgui.TRIG_SLOPE_POS, 0.0, 0.0, 0, '',
        )

    def set_iq_autoscale(self, enabled):
        self.rx_iq_time.enable_autoscale(bool(enabled))
        if not enabled:
            self.rx_iq_time.set_y_axis(-1.0, 1.0)

    def const_widgets(self):
        return (
            sip.wrapinstance(self.qtgui_const_sink_x_0_0_0.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.qtgui_const_sink_x_0_0_1_0.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.qtgui_const_sink_x_0_0_2.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.qtgui_const_sink_x_0.qwidget(), Qt.QWidget),
        )

    def spec_widgets(self):
        return (
            sip.wrapinstance(self.rx_iq_time.qwidget(), Qt.QWidget),
            sip.wrapinstance(self.qtgui_freq_sink_x_0.qwidget(), Qt.QWidget),
        )


class LiveVideoRxWindow(Qt.QWidget):
    """Persistent RX GUI window supporting Start/Stop cycles and post-stop inspection."""

    def __init__(self, rx_uri=None, bit_rate=None, rx_gain=35.0, gain_mode='manual', metrics_log=None,
                 frame_dump_dir=None, no_fpga_telemetry=False, app=None):
        super().__init__()
        self._app = app
        self.rx_uri = rx_uri or _default_rx_uri()
        self.bit_rate = int(bit_rate or os.environ.get('VIDEO_BIT_RATE', '2048000'))
        self.symbol_rate = self.bit_rate / 2.0
        self.sps = 4
        self.samp_rate_after_constellation = int(self.symbol_rate * self.sps)
        self.freq = 2.45e9
        self.uhd_gain = float(rx_gain)
        self.gain_mode = str(gain_mode or os.environ.get('VIDEO_RX_GAIN_MODE', 'manual'))
        self._metrics_log = metrics_log
        self._frame_dump_dir = frame_dump_dir
        self._no_fpga_telemetry = bool(no_fpga_telemetry)

        self._fg = None
        self.epy_block_0 = None  # Referenced by LiveQtBridge._make_player()
        self._running = False
        self._closing = False
        self.flowgraph_started = threading.Event()
        self._iq_nsamps = 256
        self._iq_auto_trigger = True
        self._iq_autoscale = True

        self.setWindowTitle('Live Video Receiver B')
        qtgui.util.check_set_qss()
        self.resize(1280, 820)
        try:
            self.setWindowIcon(Qt.QIcon.fromTheme('gnuradio-grc'))
        except BaseException as exc:
            print(f'Qt GUI: Could not set Icon: {exc}', file=sys.stderr)

        self.settings = Qt.QSettings('gnuradio/flowgraphs', 'r2_camera_only_rx')
        try:
            geometry = self.settings.value('geometry')
            if geometry:
                self.restoreGeometry(geometry)
        except BaseException as exc:
            print(f'Qt GUI: Could not restore geometry: {exc}', file=sys.stderr)

        self._build_ui()

        self._keepalive_timer = QtCore.QTimer(self)
        self._keepalive_timer.timeout.connect(lambda: None)
        self._keepalive_timer.start(500)

        self._status_timer = QtCore.QTimer(self)
        self._status_timer.timeout.connect(self._report_status)
        self._status_timer.start(2000)

        self._ui_timer = QtCore.QTimer(self)
        self._ui_timer.timeout.connect(self.refresh_stages)
        self._ui_timer.start(200)

    def _build_ui(self):
        self.top_scroll_layout = Qt.QVBoxLayout(self)
        self.top_scroll = Qt.QScrollArea()
        self.top_scroll.setFrameStyle(Qt.QFrame.NoFrame)
        self.top_scroll_layout.addWidget(self.top_scroll)
        self.top_scroll.setWidgetResizable(True)
        self.top_widget = Qt.QWidget()
        self.top_scroll.setWidget(self.top_widget)
        self.top_layout = Qt.QVBoxLayout(self.top_widget)
        self.top_grid_layout = Qt.QGridLayout()
        self.top_layout.addLayout(self.top_grid_layout)

        # Row 0: Start/Stop + State + RX Gain slider + RF summary
        top_bar = QtWidgets.QHBoxLayout()
        top_bar.setSpacing(8)

        self._start_btn = QtWidgets.QPushButton('Start RX')
        self._start_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self._start_btn.setStyleSheet(
            'QPushButton { background:#15803d; color:#f0fdf4; border:1px solid #22c55e; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#16a34a; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self._start_btn.clicked.connect(self.start_stream)
        top_bar.addWidget(self._start_btn)

        self._stop_btn = QtWidgets.QPushButton('Stop RX')
        self._stop_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self._stop_btn.setEnabled(False)
        self._stop_btn.setStyleSheet(
            'QPushButton { background:#b91c1c; color:#fef2f2; border:1px solid #ef4444; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#dc2626; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self._stop_btn.clicked.connect(lambda: self.stop_stream(reason='STOPPED — GUI kept open'))
        top_bar.addWidget(self._stop_btn)

        self._state_badge = QtWidgets.QLabel('STOPPED')
        self._state_badge.setStyleSheet(
            'background:#1e293b; color:#cbd5e1; border:1px solid #475569; '
            'border-radius:5px; padding:4px 8px; font-family:monospace; font-weight:700; font-size:11px;'
        )
        top_bar.addWidget(self._state_badge)

        gain_lbl = QtWidgets.QLabel('RX Gain (dB):')
        gain_lbl.setStyleSheet('font-weight:600; font-size:11px;')
        top_bar.addWidget(gain_lbl)
        self._gain_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
        self._gain_slider.setRange(0, 70)
        self._gain_slider.setValue(int(round(self.uhd_gain)))
        self._gain_slider.setFixedWidth(140)
        self._gain_slider.setEnabled(self.gain_mode == 'manual')
        top_bar.addWidget(self._gain_slider)
        self._gain_val_lbl = QtWidgets.QLabel('AGC' if self.gain_mode == 'slow_attack' else f'{self.uhd_gain:.0f} dB')
        self._gain_val_lbl.setStyleSheet('font-family:monospace; font-weight:700; min-width:44px;')
        top_bar.addWidget(self._gain_val_lbl)
        self._gain_slider.valueChanged.connect(self.set_uhd_gain)

        self._agc_chk = QtWidgets.QCheckBox('Auto RF Gain (AGC)')
        self._agc_chk.setChecked(self.gain_mode == 'slow_attack')
        self._agc_chk.toggled.connect(self._on_gain_mode_toggled)
        top_bar.addWidget(self._agc_chk)

        self._rf_banner_lbl = QtWidgets.QLabel(
            f'URI: {self.rx_uri} | {self.freq/1e9:.4f} GHz | '
            f'{self.bit_rate/1e3:.0f} kbps QPSK ({self.samp_rate_after_constellation/1e6:.3f} MSPS, SPS={self.sps})'
        )
        self._rf_banner_lbl.setStyleSheet('color:#64748b; font-size:11px; font-family:monospace;')
        top_bar.addWidget(self._rf_banner_lbl, 1)
        self.top_grid_layout.addLayout(top_bar, 0, 0, 1, 4)

        # Row 1: Pipeline Ribbon
        self.ribbon = stage_monitor.PipelineRibbon([
            ('E', 'RF / FPGA', 4),
            ('F1', 'Raw I/Q', 2),
            ('F2', 'Timing', 1),
            ('F3', 'CMA EQ', 1),
            ('F4', 'Costas', 1),
            ('F5', 'Symbols', 3),
            ('G1', 'Deframer', 3),
            ('G2', 'Assembler', 3),
            ('G3', 'Video', 0),
        ])
        self.top_grid_layout.addWidget(self.ribbon, 1, 0, 1, 4)

        # Row 2: Tabs
        self.monitor_tabs = Qt.QTabWidget()
        self.ribbon.stage_clicked.connect(self.monitor_tabs.setCurrentIndex)

        # Tab 0: Live video & overview
        self.monitor_tabs_widget_0 = Qt.QWidget()
        tab0_v = QtWidgets.QVBoxLayout(self.monitor_tabs_widget_0)
        self._player_slot = QtWidgets.QVBoxLayout()
        self.monitor_tabs_layout_0 = self._player_slot
        tab0_v.addLayout(self._player_slot, 1)
        self._ov_strip = QtWidgets.QHBoxLayout()
        self._ov_rf_card = stage_monitor.StageCard('Stage E & F1 · RF ADC', ['AD9361 Peak (I, Q)', 'RMS / Headroom', 'Clip % / Gain'])
        self._ov_phy_card = stage_monitor.StageCard('Stage F4 · Costas Lock', ['Costas EVM', 'Est. SNR', 'Phase Error RMS'])
        self._ov_def_card = stage_monitor.StageCard('Stage G1 · Deframer', ['SYNC / Phase', 'Valid / Bad CRC', 'CRC Pass Rate'])
        self._ov_asm_card = stage_monitor.StageCard('Stage G2 & G3 · Video', ['Frames RX / Disp', 'Lost / Bad Units', 'Delivery % / FPS'])
        for c in (self._ov_rf_card, self._ov_phy_card, self._ov_def_card, self._ov_asm_card):
            self._ov_strip.addWidget(c, 1)
        tab0_v.addLayout(self._ov_strip)
        self.monitor_tabs.addTab(self.monitor_tabs_widget_0, 'Live video & overview')

        # Tab 1: Constellations
        self.monitor_tabs_widget_1 = Qt.QWidget()
        self.monitor_tabs_layout_1 = Qt.QBoxLayout(Qt.QBoxLayout.TopToBottom, self.monitor_tabs_widget_1)
        self.monitor_tabs_grid_layout_1 = Qt.QGridLayout()
        self.monitor_tabs_layout_1.addLayout(self.monitor_tabs_grid_layout_1, 1)
        phy_row = QtWidgets.QHBoxLayout()
        self._f1_card = stage_monitor.StageCard('Stage F1 · Raw AD9361 Baseband', ['Peak (I, Q)', 'RMS / dBFS', 'DC Offset', 'Clip %'])
        self._f4_card = stage_monitor.StageCard('Stage F4 · Post-Costas QPSK Quality', ['EVM (%)', 'Est. SNR (dB)', 'RMS Phase Err', 'Symbol Rate'], with_bar=True)
        phy_row.addWidget(self._f1_card, 1)
        phy_row.addWidget(self._f4_card, 1)
        self.monitor_tabs_layout_1.addLayout(phy_row)
        self.monitor_tabs.addTab(self.monitor_tabs_widget_1, 'Stage F1-F4: RX PHY constellations')

        # Tab 2: Spectrum & time domain
        self.monitor_tabs_widget_2 = Qt.QWidget()
        self.monitor_tabs_layout_2 = Qt.QBoxLayout(Qt.QBoxLayout.TopToBottom, self.monitor_tabs_widget_2)

        iq_ctrl_bar = QtWidgets.QHBoxLayout()
        iq_ctrl_bar.setSpacing(12)
        scope_lbl = QtWidgets.QLabel('I/Q Scope:')
        scope_lbl.setStyleSheet('font-weight:700; font-size:11px;')
        iq_ctrl_bar.addWidget(scope_lbl)

        self._iq_nsamps_combo = QtWidgets.QComboBox()
        for n in (128, 256, 512, 2048):
            sym_cnt = n // self.sps
            win_us = n / self.samp_rate_after_constellation * 1e6
            self._iq_nsamps_combo.addItem(f'{n} samples ({sym_cnt} sym, {win_us:.0f} us)', n)
        self._iq_nsamps_combo.setCurrentIndex(1)
        self._iq_nsamps_combo.currentIndexChanged.connect(self._on_iq_nsamps_changed)
        iq_ctrl_bar.addWidget(self._iq_nsamps_combo)

        self._iq_trig_chk = QtWidgets.QCheckBox('Auto Trigger (I rising 0)')
        self._iq_trig_chk.setChecked(self._iq_auto_trigger)
        self._iq_trig_chk.toggled.connect(self._on_iq_trigger_changed)
        iq_ctrl_bar.addWidget(self._iq_trig_chk)

        self._iq_scale_chk = QtWidgets.QCheckBox('Autoscale Y (uncheck: ±1.0 FS)')
        self._iq_scale_chk.setChecked(self._iq_autoscale)
        self._iq_scale_chk.toggled.connect(self._on_iq_autoscale_changed)
        iq_ctrl_bar.addWidget(self._iq_scale_chk)
        iq_ctrl_bar.addStretch(1)
        self.monitor_tabs_layout_2.addLayout(iq_ctrl_bar)

        self.monitor_tabs_grid_layout_2 = Qt.QGridLayout()
        self.monitor_tabs_layout_2.addLayout(self.monitor_tabs_grid_layout_2, 1)
        self._adc_card = stage_monitor.StageCard(
            'Stage F1 · ADC Dynamic Range & Headroom (12-bit AD9361)',
            ['Peak LSB (I, Q)', 'RMS Level', 'DC Offset (I, Q)', 'Clipped Samples %', 'PAPR'],
            with_bar=True,
        )
        self.monitor_tabs_layout_2.addWidget(self._adc_card)
        self.monitor_tabs.addTab(self.monitor_tabs_widget_2, 'Stage F1: RF spectrum & time domain')

        # Tab 3: Stage F5-G2 — Symbols, Deframer & Reassembler
        tab3 = QtWidgets.QWidget()
        t3_layout = QtWidgets.QVBoxLayout(tab3)
        t3_layout.setSpacing(8)

        self._rx_pkt_anatomy = stage_monitor.WirePacketAnatomyWidget()
        t3_layout.addWidget(self._rx_pkt_anatomy)

        mid_row = QtWidgets.QHBoxLayout()
        f5_box = QtWidgets.QGroupBox('Stage F5 · Differential QPSK Symbols')
        f5_box.setStyleSheet(
            'QGroupBox { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:10px; padding-top:8px; font-weight:600; font-size:12px; }'
            'QGroupBox::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        f5_v = QtWidgets.QVBoxLayout(f5_box)
        self._sym_bars = []
        for lbl_txt, color in (('00', '#3b82f6'), ('01', '#10b981'), ('10', '#f59e0b'), ('11', '#ec4899')):
            h = QtWidgets.QHBoxLayout()
            sym_l = QtWidgets.QLabel(lbl_txt)
            sym_l.setStyleSheet('color:#e2e8f0; font-family:monospace; font-weight:700; min-width:22px;')
            bar = QtWidgets.QProgressBar()
            bar.setRange(0, 1000)
            bar.setMaximumHeight(16)
            bar.setFormat('-- %')
            bar.setStyleSheet(
                'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
                'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
                f'QProgressBar::chunk {{ background:{color}; border-radius:3px; }}'
            )
            h.addWidget(sym_l)
            h.addWidget(bar, 1)
            f5_v.addLayout(h)
            self._sym_bars.append(bar)
        self._sym_recent_lbl = QtWidgets.QLabel('Recent: --')
        self._sym_recent_lbl.setWordWrap(True)
        self._sym_recent_lbl.setStyleSheet('color:#cbd5e1; font-family:monospace; font-size:11px;')
        f5_v.addWidget(self._sym_recent_lbl)
        mid_row.addWidget(f5_box, 1)

        self._g1_card = stage_monitor.StageCard(
            'Stage G1 · SYNC / CRC32 BitDeframer',
            ['SYNC Status', 'Matched Bit Phase', 'Valid Pkts (Video / Idle)', 'Bad CRC Packets', 'Packet Rate', 'CRC Pass %'],
            with_bar=True,
        )
        mid_row.addWidget(self._g1_card, 1)

        g2_box = QtWidgets.QGroupBox('Stage G2 · Frame Part Assembler')
        g2_box.setStyleSheet(
            'QGroupBox { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:10px; padding-top:8px; font-weight:600; font-size:12px; }'
            'QGroupBox::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        g2_v = QtWidgets.QVBoxLayout(g2_box)
        self._g2_card = stage_monitor.StageCard(
            'Active & Completed Frame Units',
            ['Active Seq / Parts', 'Complete / Displayed', 'Lost / Bad Units', 'Duplicates', 'Delivery Ratio', 'Live RX FPS'],
        )
        g2_v.addWidget(self._g2_card)
        self._parts_grid = stage_monitor.FramePartsGrid(max_tiles=24)
        g2_v.addWidget(self._parts_grid)
        mid_row.addWidget(g2_box, 1)
        t3_layout.addLayout(mid_row)

        self._recent_tbl = QtWidgets.QTableWidget(0, 5)
        self._recent_tbl.setHorizontalHeaderLabels(['Seq #', 'Parts', 'JPEG Size (kB)', 'Inter-Frame (ms)', 'Time'])
        self._recent_tbl.horizontalHeader().setStretchLastSection(True)
        self._recent_tbl.horizontalHeader().setSectionResizeMode(QtWidgets.QHeaderView.Stretch)
        self._recent_tbl.setEditTriggers(QtWidgets.QAbstractItemView.NoEditTriggers)
        self._recent_tbl.setSelectionMode(QtWidgets.QAbstractItemView.NoSelection)
        self._recent_tbl.verticalHeader().setVisible(False)
        self._recent_tbl.setMaximumHeight(230)
        self._recent_tbl.setStyleSheet(
            'QTableWidget { background:#0f172a; color:#e2e8f0; gridline-color:#1e293b; font-family:monospace; font-size:11px; }'
            'QHeaderView::section { background:#1e293b; color:#93c5fd; font-weight:700; border:1px solid #334155; padding:3px; }'
        )
        t3_layout.addWidget(self._recent_tbl, 1)
        self.monitor_tabs.addTab(tab3, 'Stage F5-G2: Symbols, deframer & reassembler')

        # Tab 4: Stage E — PlutoSky FPGA & AD9361 RX
        self.fpga_tab = stage_monitor.FpgaHardwareTab(
            uri=self.rx_uri, role='rx', enabled=not self._no_fpga_telemetry
        )
        self.monitor_tabs.addTab(self.fpga_tab, 'Stage E: PlutoSky FPGA & AD9361 RX')

        self.top_grid_layout.addWidget(self.monitor_tabs, 2, 0, 1, 4)
        self.top_grid_layout.setRowStretch(2, 1)
        for c in range(4):
            self.top_grid_layout.setColumnStretch(c, 1)

    def _set_badge(self, text, state='stopped'):
        styles = {
            'running': ('#0f2d22', '#22c55e', '#d1fae5'),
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
            _clear_layout(self.monitor_tabs_grid_layout_1)
            _clear_layout(self.monitor_tabs_grid_layout_2)
            self.epy_block_0 = None
            self._fg = None
            self.flowgraph_started.clear()
            QtWidgets.QApplication.processEvents()
            gc.collect()

    def start_stream(self, _checked=False, *, raise_on_error=False):
        if self._running or self._closing:
            return
        self._cleanup_flowgraph()
        try:
            fg = RxFlowgraph(
                rx_uri=self.rx_uri,
                bit_rate=self.bit_rate,
                uhd_gain=self.uhd_gain,
                gain_mode=self.gain_mode,
                metrics_log=self._metrics_log,
                frame_dump_dir=self._frame_dump_dir,
                iq_nsamps=self._iq_nsamps,
                iq_auto_trigger=self._iq_auto_trigger,
                iq_autoscale=self._iq_autoscale,
            )
            self._fg = fg
            self.epy_block_0 = fg.epy_block_0

            raw_w, pfb_w, eq_w, cos_w = fg.const_widgets()
            self.monitor_tabs_grid_layout_1.addWidget(raw_w, 0, 0, 1, 1)
            self.monitor_tabs_grid_layout_1.addWidget(pfb_w, 0, 1, 1, 1)
            self.monitor_tabs_grid_layout_1.addWidget(eq_w, 1, 0, 1, 1)
            self.monitor_tabs_grid_layout_1.addWidget(cos_w, 1, 1, 1, 1)
            self.monitor_tabs_grid_layout_1.setRowStretch(0, 1)
            self.monitor_tabs_grid_layout_1.setRowStretch(1, 1)
            self.monitor_tabs_grid_layout_1.setColumnStretch(0, 1)
            self.monitor_tabs_grid_layout_1.setColumnStretch(1, 1)

            time_w, freq_w = fg.spec_widgets()
            self.monitor_tabs_grid_layout_2.addWidget(time_w, 0, 0, 1, 1)
            self.monitor_tabs_grid_layout_2.addWidget(freq_w, 1, 0, 1, 1)
            self.monitor_tabs_grid_layout_2.setRowStretch(0, 1)
            self.monitor_tabs_grid_layout_2.setRowStretch(1, 1)
            self.monitor_tabs_grid_layout_2.setColumnStretch(0, 1)

            fg.start()
        except Exception as exc:
            self._cleanup_flowgraph()
            self._running = False
            self.flowgraph_started.clear()
            self._start_btn.setEnabled(True)
            self._stop_btn.setEnabled(False)
            self._set_badge(f'ERROR: {exc}', 'stopped')
            print(f'[VIDEO RX] Failed to open {self.rx_uri}: {exc}', file=sys.stderr, flush=True)
            if raise_on_error:
                raise
            return

        self.flowgraph_started.set()
        self._running = True
        self._start_btn.setEnabled(False)
        self._stop_btn.setEnabled(True)
        self._set_badge('RUNNING', 'running')
        self._report_status()

    @QtCore.pyqtSlot()
    def stop_stream(self, reason='STOPPED — GUI kept open'):
        if self._fg is not None and self._running:
            self._fg.stop()
            self._fg.wait()
            QtWidgets.QApplication.processEvents()
        self._running = False
        self.flowgraph_started.clear()
        self._start_btn.setEnabled(True)
        self._stop_btn.setEnabled(False)
        self._set_badge(reason, 'stopped')

    def set_uhd_gain(self, uhd_gain):
        self.uhd_gain = float(uhd_gain)
        if self.gain_mode == 'manual':
            self._gain_val_lbl.setText(f'{self.uhd_gain:.0f} dB')
        if self._fg is not None and self._running:
            self._fg.set_uhd_gain(self.uhd_gain)

    def _on_gain_mode_toggled(self, checked):
        self.gain_mode = 'slow_attack' if checked else 'manual'
        self._gain_slider.setEnabled(not checked)
        self._gain_val_lbl.setText('AGC' if checked else f'{self.uhd_gain:.0f} dB')
        if self._fg is not None and self._running:
            self._fg.set_gain_mode(self.gain_mode)

    def _on_iq_nsamps_changed(self, _index):
        nsamps = self._iq_nsamps_combo.currentData()
        if nsamps is None:
            return
        self._iq_nsamps = int(nsamps)
        if self._fg is not None:
            self._fg.set_iq_nsamps(self._iq_nsamps)

    def _on_iq_trigger_changed(self, checked):
        self._iq_auto_trigger = bool(checked)
        if self._fg is not None:
            self._fg.set_iq_trigger(self._iq_auto_trigger)

    def _on_iq_autoscale_changed(self, checked):
        self._iq_autoscale = bool(checked)
        if self._fg is not None:
            self._fg.set_iq_autoscale(self._iq_autoscale)

    def _report_status(self):
        if self.epy_block_0 is not None and self._running:
            print('RX status: ' + self.epy_block_0.get_status(), flush=True)

    def refresh_stages(self):
        fpga = self.fpga_tab.refresh()
        if fpga and fpga['connected']:
            e_tag = 'dfe_rf' if fpga['has_dfe'] else 'bypass'
            e_txt = f"{e_tag} | {fpga['values'].get('RSSI', '--')}"
            e_state = 'ok'
        else:
            e_txt = 'AGC (slow)' if self.gain_mode == 'slow_attack' else f'gain {self.uhd_gain:.0f} dB'
            e_state = 'warn' if not self._no_fpga_telemetry else 'idle'
        self.ribbon.set_stage('E', e_txt, e_state)

        if self._fg is None or self.epy_block_0 is None:
            return
        raw = self._fg.raw_probe.get_snapshot()
        cos = self._fg.costas_probe.get_snapshot()
        sym = self._fg.sym_probe.get_snapshot()
        st = self.epy_block_0.get_stage_stats()

        peak_lsb = max(raw['peak_lsb_i'], raw['peak_lsb_q'])
        f1_state = 'err' if raw['clip_pct'] > 1.0 else ('warn' if peak_lsb > 1800 else ('ok' if (raw['active'] and self._running) else 'idle'))
        self.ribbon.set_stage('F1', f"pk {peak_lsb} | clip {raw['clip_pct']:.1f}%", f1_state)

        phy_active = raw['active'] and self._running
        self.ribbon.set_stage('F2', 'SPS 4->2' if phy_active else 'paused', 'ok' if phy_active else 'idle')
        self.ribbon.set_stage('F3', 'CMA 15t' if phy_active else 'paused', 'ok' if phy_active else 'idle')

        evm = cos['evm_pct']
        snr = cos['snr_db']
        if evm is not None and snr is not None:
            f4_state = 'ok' if (evm < 18.0 and self._running) else ('warn' if evm < 30.0 else ('err' if self._running else 'idle'))
            self.ribbon.set_stage('F4', f'EVM {evm:.1f}% | SNR {snr:.1f} dB', f4_state)
        else:
            self.ribbon.set_stage('F4', '--', 'idle')

        self.ribbon.set_stage('F5', f"{sym['total_sampled']} sym" if sym['active'] else '--', 'ok' if (sym['active'] and self._running) else 'idle')

        g1_state = 'ok' if (st['sync_locked'] and st['crc_ok_pct'] >= 90.0 and self._running) else ('warn' if st['sync_locked'] else 'idle')
        self.ribbon.set_stage('G1', f"CRC {st['crc_ok_pct']:.1f}% | {st['pkt_rate']:.0f} p/s", g1_state)

        g2_state = 'ok' if (st['received_frames'] > 0 and st['delivery_pct'] >= 90.0) else ('warn' if st['received_frames'] > 0 else 'idle')
        self.ribbon.set_stage('G2', f"{st['received_frames']} frm | {st['delivery_pct']:.1f}%", g2_state)

        g3_state = 'ok' if (st['state'] == 'Playing live video' and self._running) else ('warn' if st['received_frames'] > 0 else 'idle')
        self.ribbon.set_stage('G3', f"{st['rx_fps']:.1f} fps", g3_state)

        # Tab 0 overview strip
        self._ov_rf_card.set_value('AD9361 Peak (I, Q)', f"({raw['peak_lsb_i']}, {raw['peak_lsb_q']}) / 2048")
        self._ov_rf_card.set_value('RMS / Headroom', f"{raw['rms_dbfs']:.1f} dBFS")
        gain_txt = 'AGC' if self.gain_mode == 'slow_attack' else f'{self.uhd_gain:.0f} dB'
        self._ov_rf_card.set_value('Clip % / Gain', f"{raw['clip_pct']:.2f}% | {gain_txt}",
                                   '#ef4444' if raw['clip_pct'] > 1.0 else '#f8fafc')

        self._ov_phy_card.set_value('Costas EVM', f'{evm:.1f}%' if evm is not None else '--')
        self._ov_phy_card.set_value('Est. SNR', f'{snr:.1f} dB' if snr is not None else '--')
        self._ov_phy_card.set_value('Phase Error RMS', f"{cos['phase_err_deg']:.1f} deg" if cos['phase_err_deg'] is not None else '--')

        self._ov_def_card.set_value('SYNC / Phase', ('LOCKED' if st['sync_locked'] else 'SEARCHING') + f" (ph {st['bit_phase']})")
        self._ov_def_card.set_value('Valid / Bad CRC', f"{st['valid_packets']:,} / {st['bad_crc']:,}")
        self._ov_def_card.set_value('CRC Pass Rate', f"{st['crc_ok_pct']:.2f}% ({st['pkt_rate']:.0f} pkt/s)")

        self._ov_asm_card.set_value('Frames RX / Disp', f"{st['received_frames']} / {st['displayed_frames']}")
        self._ov_asm_card.set_value('Lost / Bad Units', f"{st['lost_frames']} / {st['bad_units']}")
        self._ov_asm_card.set_value('Delivery % / FPS', f"{st['delivery_pct']:.1f}% @ {st['rx_fps']:.1f} fps")

        # Tab 1 & Tab 2 PHY cards
        self._f1_card.set_value('Peak (I, Q)', f"({raw['peak_lsb_i']}, {raw['peak_lsb_q']}) LSB")
        self._f1_card.set_value('RMS / dBFS', f"{raw['rms']:.3f} ({raw['rms_dbfs']:.1f} dBFS)")
        self._f1_card.set_value('DC Offset', f"({raw['dc_i']:+.4f}, {raw['dc_q']:+.4f})")
        self._f1_card.set_value('Clip %', f"{raw['clip_pct']:.2f}%")

        self._f4_card.set_value('EVM (%)', f'{evm:.2f}%' if evm is not None else '--')
        self._f4_card.set_value('Est. SNR (dB)', f'{snr:.1f} dB' if snr is not None else '--')
        self._f4_card.set_value('RMS Phase Err', f"{cos['phase_err_deg']:.2f} deg" if cos['phase_err_deg'] is not None else '--')
        self._f4_card.set_value('Symbol Rate', f'{self.symbol_rate/1e3:.0f} ksym/s')
        if snr is not None:
            self._f4_card.set_bar(max(0.0, snr), 30.0, f'Est. SNR: {snr:.1f} dB',
                                  '#22c55e' if snr >= 15.0 else '#f59e0b')

        self._adc_card.set_value('Peak LSB (I, Q)', f"({raw['peak_lsb_i']}, {raw['peak_lsb_q']}) / 2048")
        self._adc_card.set_value('RMS Level', f"{raw['rms']:.4f} ({raw['rms_dbfs']:.1f} dBFS)")
        self._adc_card.set_value('DC Offset (I, Q)', f"({raw['dc_i']:+.4f}, {raw['dc_q']:+.4f})")
        self._adc_card.set_value('Clipped Samples %', f"{raw['clip_pct']:.2f}%")
        self._adc_card.set_value('PAPR', f"{raw['papr_db']:.2f} dB")
        self._adc_card.set_bar(peak_lsb, 2048.0, f'ADC Full-Scale Peak: {100.0*peak_lsb/2048.0:.1f}%',
                               '#ef4444' if raw['clip_pct'] > 1.0 else ('#f59e0b' if peak_lsb > 1800 else '#2563eb'))

        # Tab 3: Symbols, Deframer, Assembler
        for i, bar in enumerate(self._sym_bars):
            pct = sym['pcts'][i]
            bar.setValue(int(round(pct * 10.0)))
            bar.setFormat(f'{pct:5.1f}% ({sym["counts"][i]})')
        self._sym_recent_lbl.setText(f'Recent: {sym["recent_str"]}')

        lh = st['last_header']
        if lh:
            kind_str = '1:VIDEO' if lh['kind'] == 1 else '0:IDLE'
            self._rx_pkt_anatomy.update_fields(
                f"SYNC: acdda4e2f28c20fc (phase={st['bit_phase']})  |  kind={kind_str}  |  "
                f"size={lh['size']} B  |  session=0x{lh['session']:08x}  |  "
                f"seq=#{lh['sequence']}  |  part={lh['index']+1}/{lh['count']}  |  CRC32={lh['crc_hex']}"
            )
        self._g1_card.set_value('SYNC Status', 'LOCKED' if st['sync_locked'] else 'SEARCHING')
        self._g1_card.set_value('Matched Bit Phase', str(st['bit_phase']) if st['bit_phase'] is not None else '--')
        self._g1_card.set_value('Valid Pkts (Video / Idle)', f"{st['valid_packets']:,} ({st['video_packets']:,} / {st['idle_packets']:,})")
        self._g1_card.set_value('Bad CRC Packets', f"{st['bad_crc']:,}")
        self._g1_card.set_value('Packet Rate', f"{st['pkt_rate']:.1f} pkt/s")
        self._g1_card.set_value('CRC Pass %', f"{st['crc_ok_pct']:.2f}%")
        self._g1_card.set_bar(st['crc_ok_pct'], 100.0, f"Packet CRC OK: {st['crc_ok_pct']:.1f}%",
                              '#22c55e' if st['crc_ok_pct'] >= 95.0 else '#f59e0b')

        self._g2_card.set_value('Active Seq / Parts', f"#{st['active_seq']} ({len(st['active_parts'])}/{st['active_count']})")
        self._g2_card.set_value('Complete / Displayed', f"{st['received_frames']} / {st['displayed_frames']}")
        self._g2_card.set_value('Lost / Bad Units', f"{st['lost_frames']} / {st['bad_units']}")
        self._g2_card.set_value('Duplicates', str(st['duplicates']))
        self._g2_card.set_value('Delivery Ratio', f"{st['delivery_pct']:.2f}%")
        self._g2_card.set_value('Live RX FPS', f"{st['rx_fps']:.2f} fps")
        self._parts_grid.update_parts(st['active_count'], st['active_parts'], st['active_complete'])

        recent = st['recent_frames']
        self._recent_tbl.setRowCount(len(recent))
        for r_idx, (seq, parts_c, nbytes, dt_ms, hms) in enumerate(recent):
            for c_idx, val in enumerate((f'#{seq}', str(parts_c), f'{nbytes/1024:.2f}', f'{dt_ms:.1f}', hms)):
                item = QtWidgets.QTableWidgetItem(val)
                item.setTextAlignment(QtCore.Qt.AlignCenter)
                self._recent_tbl.setItem(r_idx, c_idx, item)

    def shutdown(self):
        if self._closing:
            return
        self._closing = True
        self._keepalive_timer.stop()
        self._status_timer.stop()
        self._ui_timer.stop()
        self.stop_stream()
        self._cleanup_flowgraph()
        self.fpga_tab.stop()
        if self._app is not None:
            self._app.quit()

    def closeEvent(self, event):
        self.settings = Qt.QSettings('gnuradio/flowgraphs', 'r2_camera_only_rx')
        self.settings.setValue('geometry', self.saveGeometry())
        if not self._closing:
            self._closing = True
            self._keepalive_timer.stop()
            self._status_timer.stop()
            self._ui_timer.stop()
            self.stop_stream()
            self._cleanup_flowgraph()
            self.fpga_tab.stop()
        event.accept()


r2_camera_only_rx = LiveVideoRxWindow


def main(top_block_cls=LiveVideoRxWindow, options=None):
    parser = ArgumentParser(description='PlutoSky live video RX')
    parser.add_argument('--rx-uri', default=_default_rx_uri())
    parser.add_argument('--bit-rate', type=int, default=int(os.environ.get('VIDEO_BIT_RATE', '2048000')))
    parser.add_argument('--rx-gain', type=float, default=float(os.environ.get('VIDEO_RX_GAIN', '35.0')))
    parser.add_argument('--gain-mode', choices=('manual', 'slow_attack'),
                        default=os.environ.get('VIDEO_RX_GAIN_MODE', 'manual'))
    parser.add_argument('--metrics-log', default=os.environ.get('VIDEO_RX_METRICS_LOG'))
    parser.add_argument('--no-autostart', action='store_true',
                        help='Open GUI in stopped state until Start RX is clicked')
    parser.add_argument('--no-fpga-telemetry', action='store_true',
                        default=os.environ.get('VIDEO_NO_FPGA_TELEMETRY', '0') == '1',
                        help='Disable background SSH polling of PlutoSky AD9361/dfe_rf registers')
    args, qt_args = parser.parse_known_args()
    os.environ['RX_URI'] = args.rx_uri
    os.environ['VIDEO_BIT_RATE'] = str(args.bit_rate)
    sys.argv = [sys.argv[0]] + qt_args

    qapp = Qt.QApplication(sys.argv)
    if args.metrics_log:
        metrics_parent = os.path.dirname(args.metrics_log)
        if metrics_parent:
            os.makedirs(metrics_parent, exist_ok=True)

    win = top_block_cls(
        rx_uri=args.rx_uri,
        bit_rate=args.bit_rate,
        rx_gain=args.rx_gain,
        gain_mode=args.gain_mode,
        metrics_log=args.metrics_log,
        frame_dump_dir=os.environ.get('VIDEO_RX_FRAME_DIR'),
        no_fpga_telemetry=args.no_fpga_telemetry,
        app=qapp,
    )
    signal.signal(signal.SIGINT, lambda *_: win.shutdown())
    signal.signal(signal.SIGTERM, lambda *_: win.shutdown())

    if not args.no_autostart:
        try:
            win.start_stream(raise_on_error=True)
        except Exception:
            print(
                '[VIDEO RX] Check board connectivity and list available IIO URIs with: iio_info -S',
                file=sys.stderr,
                flush=True,
            )
            win.shutdown()
            qapp.processEvents()
            win.deleteLater()
            qapp.processEvents()
            sys.exit(1)
    win.show()
    print(f'RX uri={win.rx_uri} freq={win.freq/1e9:.4f} GHz bitrate={win.bit_rate} gain_mode={win.gain_mode}', flush=True)
    qapp.exec_()


if __name__ == '__main__':
    main()
