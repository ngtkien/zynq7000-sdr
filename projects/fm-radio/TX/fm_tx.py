#!/usr/bin/env python3
"""Split FM Radio Transmitter for PlutoSky 7020 (stock v0.38 over Ethernet libiio).

Supports WBFM (mono & 19/38 kHz stereo MPX) and NBFM modulation from 1 kHz SINAD
calibration tone, synthesized stereo demo audio, WAV/audio files, or live
Ethernet UDP PCM streams (--source udp --udp-audio-listen 0.0.0.0:9951).
"""
from __future__ import annotations

import argparse
import math
import signal
import sys
import threading
import time
from pathlib import Path

import numpy as np

_PARENT = str(Path(__file__).resolve().parent.parent)
if _PARENT not in sys.path:
    sys.path.insert(0, _PARENT)

import fm_radio_common as fmc  # noqa: E402


class FmTxEngine:
    """Thread-safe FM transmitter processing loop (live PlutoSky or --dry-run)."""

    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.mode = args.mode
        self.freq_hz = float(args.freq)
        self.tx_atten_db = min(89.75, max(0.0, abs(float(args.tx_atten))))
        self.lo_offset_hz = float(args.lo_offset)
        self.deemph_s = float(args.deemph)
        self.source = args.source
        self.tone_hz = float(args.tone_hz)
        self.tone_dev_hz = float(args.tone_dev if args.tone_dev is not None else fmc.FM_MODES[self.mode]['default_tone_dev_hz'])

        if args.stereo is None:
            self.stereo = (self.source != 'tone') and (self.mode == 'wbfm')
        else:
            self.stereo = bool(args.stereo and self.mode == 'wbfm')

        self.src_gen = fmc.AudioSourceGenerator(
            source=self.source,
            tone_hz=self.tone_hz,
            file_path=args.file or None,
            udp_listen=args.udp_audio_listen,
        )
        self.mod = fmc.FmModulator(
            mode=self.mode,
            deemph_s=self.deemph_s,
            stereo=self.stereo,
            lo_offset_hz=self.lo_offset_hz,
            speech_compressor=bool(args.speech_comp),
        )

        self.dev: fmc.PlutoFmTxDevice | None = None
        if not args.dry_run:
            tx_uri = args.tx_uri or f'ip:{args.tx_ip}'
            if args.ensure_pl_bypass:
                fmc.ensure_pl_bypass(tx_uri)
            self.dev = fmc.PlutoFmTxDevice(
                uri=tx_uri,
                freq_hz=self.freq_hz,
                lo_offset_hz=self.lo_offset_hz,
                tx_atten_db=self.tx_atten_db,
                buf_samples=48_000,
            )

        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._error: str | None = None
        self._thread: threading.Thread | None = None
        self._latest: dict = {
            'blocks': 0,
            'source': self.source,
            'mode': self.mode,
            'stereo': self.stereo,
            'tx_atten_db': self.tx_atten_db,
            'peak_dev_khz': 0.0,
            'rms_dev_khz': 0.0,
            'audio_rms_l_db': -120.0,
            'audio_rms_r_db': -120.0,
            'udp_rx_packets': 0,
            'mpx_freqs_khz': np.array([], dtype=np.float32),
            'mpx_psd_db': np.array([], dtype=np.float32),
            'rf_freqs_khz': np.array([], dtype=np.float32),
            'rf_psd_db': np.array([], dtype=np.float32),
            'audio_scope': np.zeros((240, 2), dtype=np.float32),
        }

    def update_params(
        self,
        freq_hz: float | None = None,
        tx_atten_db: float | None = None,
        mode: str | None = None,
        source: str | None = None,
        stereo: bool | None = None,
        tone_dev_hz: float | None = None,
        speech_comp: bool | None = None,
    ):
        if freq_hz is not None and float(freq_hz) != self.freq_hz:
            self.freq_hz = float(freq_hz)
            if self.dev is not None:
                self.dev.set_frequency(self.freq_hz)
        if tx_atten_db is not None:
            self.tx_atten_db = min(89.75, max(0.0, abs(float(tx_atten_db))))
            if self.dev is not None:
                self.dev.set_tx_atten(self.tx_atten_db)
        if tone_dev_hz is not None:
            self.tone_dev_hz = float(tone_dev_hz)
        if mode is not None or stereo is not None or speech_comp is not None:
            if mode is not None:
                self.mode = mode
            if stereo is not None:
                self.stereo = bool(stereo and self.mode == 'wbfm')
            self.mod.set_params(mode=self.mode, stereo=self.stereo, speech_compressor=speech_comp)
        if source is not None and source != self.source:
            self.source = source
            self.src_gen.configure(source=source)

    def _compute_psd(self, x: np.ndarray, fs: float, two_sided: bool) -> tuple[np.ndarray, np.ndarray]:
        n = min(4096, 1 << int(math.floor(math.log2(max(256, len(x))))))
        if n < 256:
            return np.array([], dtype=np.float32), np.array([], dtype=np.float32)
        seg = x[:n]
        win = np.hanning(n)
        norm = float(np.sum(win ** 2) * n)
        if two_sided:
            spec = np.fft.fftshift(np.fft.fft(seg * win, n=n))
            freqs = np.fft.fftshift(np.fft.fftfreq(n, d=1.0 / fs)) / 1000.0
        else:
            spec = np.fft.rfft(seg * win, n=n)
            freqs = np.fft.rfftfreq(n, d=1.0 / fs) / 1000.0
        psd_db = 10.0 * np.log10(np.maximum((np.abs(spec) ** 2) / norm, 1e-12))
        return freqs.astype(np.float32), psd_db.astype(np.float32)

    def step_once(self):
        aud_lr = self.src_gen.next_block(960)
        max_dev = fmc.FM_MODES[self.mode]['max_dev_hz']
        dev_scale = 1.0
        if self.source == 'tone':
            dev_scale = min(1.0, max(0.02, self.tone_dev_hz / max_dev))
            if self.mode == 'wbfm' and self.stereo:
                dev_scale = min(1.0, dev_scale / 0.90)

        iq_rf, mod_stats = self.mod.modulate_block(aud_lr, dev_scale=dev_scale)
        if self.dev is not None:
            self.dev.push_block(iq_rf)
        else:
            time.sleep(0.005)

        mpx_f, mpx_p = self._compute_psd(mod_stats['mpx_if'], float(fmc.IF_SAMPLE_RATE), two_sided=False)
        mpx_mask = mpx_f <= 65.0
        # Shift back by -lo_offset to show occupied RF Carson spectrum around +/-250 kHz
        rf_bb = iq_rf[::5] * np.exp(-1j * 2.0 * np.pi * (self.lo_offset_hz / float(fmc.IF_SAMPLE_RATE)) * np.arange(len(iq_rf) // 5))
        rf_f, rf_p = self._compute_psd(rf_bb, float(fmc.IF_SAMPLE_RATE), two_sided=True)

        rms_l = 20.0 * math.log10(max(float(np.sqrt(np.mean(aud_lr[:, 0] ** 2))), 1e-6))
        rms_r = 20.0 * math.log10(max(float(np.sqrt(np.mean(aud_lr[:, 1] ** 2))), 1e-6))

        snap = {
            'blocks': int(self._latest['blocks']) + 1,
            'source': self.source,
            'mode': self.mode,
            'stereo': self.stereo,
            'tx_atten_db': self.tx_atten_db,
            'peak_dev_khz': float(mod_stats['peak_dev_khz']),
            'rms_dev_khz': float(mod_stats['rms_dev_khz']),
            'audio_rms_l_db': rms_l,
            'audio_rms_r_db': rms_r,
            'udp_rx_packets': self.src_gen.udp_packets(),
            'mpx_freqs_khz': mpx_f[mpx_mask],
            'mpx_psd_db': mpx_p[mpx_mask],
            'rf_freqs_khz': rf_f,
            'rf_psd_db': rf_p,
            'audio_scope': aud_lr[:360].copy(),
        }
        with self._lock:
            self._latest = snap

    def start(self):
        self._stop.clear()
        self._thread = threading.Thread(target=self._run_loop, daemon=True, name='FmTxWorker')
        self._thread.start()

    def _run_loop(self):
        try:
            while not self._stop.is_set():
                self.step_once()
        except Exception as exc:
            self._error = str(exc)

    def snapshot(self) -> dict:
        with self._lock:
            return dict(self._latest)

    def stop_async(self):
        self._stop.set()
        if self.dev is not None:
            self.dev.cancel()

    def close(self):
        self.stop_async()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        if self.dev is not None:
            self.dev.close()
        self.src_gen.close()


def _launch_gui(engine: FmTxEngine, args: argparse.Namespace, stop_flag: dict) -> int:
    import fm_radio_ui as ui

    ui.auto_configure_qt_platform()
    from PyQt5 import QtCore, QtGui, QtWidgets

    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv)
    ui.apply_dark_palette(app)

    win = QtWidgets.QMainWindow()
    dst_desc = 'DRY-RUN' if args.dry_run else (args.tx_uri or f'ip:{args.tx_ip}')
    win.setWindowTitle(f'PlutoSky FM Radio TX & -80 dBm Sweep Generator [{dst_desc}]')
    win.resize(1240, 780)

    def _request_quit():
        stop_flag['stop'] = True
        engine.stop_async()
        win.close()
        app.quit()

    orig_close = win.closeEvent

    def _on_close(evt):
        stop_flag['stop'] = True
        engine.stop_async()
        if orig_close:
            orig_close(evt)
        app.quit()

    win.closeEvent = _on_close
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+Q'), win, activated=_request_quit)

    central = QtWidgets.QWidget()
    win.setCentralWidget(central)
    root = QtWidgets.QVBoxLayout(central)
    root.setContentsMargins(10, 10, 10, 10)
    root.setSpacing(8)

    ribbon = ui.PipelineRibbon([
        ('S1', 'Audio / UDP In', 0),
        ('S2', 'Pre-Emph & MPX', 0),
        ('S3', 'FM Phase Mod', 0),
        ('S4', 'AD9361 Ethernet TX', 0),
    ])
    root.addWidget(ribbon)

    ctrl = QtWidgets.QHBoxLayout()
    ctrl.setSpacing(8)

    freq_spin = QtWidgets.QDoubleSpinBox()
    freq_spin.setRange(70.0, 6000.0)
    freq_spin.setDecimals(3)
    freq_spin.setSingleStep(0.1)
    freq_spin.setSuffix(' MHz')
    freq_spin.setValue(args.freq / 1e6)

    atten_spin = QtWidgets.QDoubleSpinBox()
    atten_spin.setRange(0.0, 89.75)
    atten_spin.setDecimals(2)
    atten_spin.setSingleStep(1.0)
    atten_spin.setSuffix(' dB')
    atten_spin.setValue(engine.tx_atten_db)

    mode_cb = QtWidgets.QComboBox()
    mode_cb.addItems(['wbfm', 'nbfm'])
    mode_cb.setCurrentText(engine.mode)

    src_cb = QtWidgets.QComboBox()
    src_cb.addItems(['tone', 'demo', 'voice', 'file', 'udp'])
    src_cb.setCurrentText(engine.source)

    dev_spin = QtWidgets.QDoubleSpinBox()
    dev_spin.setRange(1.0, 75.0)
    dev_spin.setDecimals(1)
    dev_spin.setSingleStep(2.5)
    dev_spin.setSuffix(' kHz')
    dev_spin.setValue(engine.tone_dev_hz / 1000.0)

    stereo_chk = QtWidgets.QCheckBox('Stereo Pilot (19/38 kHz)')
    stereo_chk.setChecked(engine.stereo)

    comp_chk = QtWidgets.QCheckBox('Speech Comp')
    comp_chk.setChecked(engine.mod.speech_compressor)

    quit_btn = QtWidgets.QPushButton('Quit (Ctrl+Q)')
    quit_btn.setStyleSheet(
        'QPushButton { background:#7f1d1d; color:#fee2e2; border:1px solid #ef4444; '
        'border-radius:5px; padding:4px 10px; font-weight:700; }'
        'QPushButton:hover { background:#991b1b; }'
    )
    quit_btn.clicked.connect(_request_quit)

    for lbl, w in [
        ('Freq:', freq_spin), ('TX Atten:', atten_spin),
        ('Mode:', mode_cb), ('Source:', src_cb), ('Tone Dev:', dev_spin),
    ]:
        ql = QtWidgets.QLabel(lbl)
        ql.setStyleSheet('color:#94a3b8; font-weight:600;')
        ctrl.addWidget(ql)
        ctrl.addWidget(w)
    ctrl.addWidget(stereo_chk)
    ctrl.addWidget(comp_chk)
    ctrl.addStretch(1)
    ctrl.addWidget(quit_btn)
    root.addLayout(ctrl)

    def _apply():
        engine.update_params(
            freq_hz=freq_spin.value() * 1e6,
            tx_atten_db=atten_spin.value(),
            mode=mode_cb.currentText(),
            source=src_cb.currentText(),
            stereo=stereo_chk.isChecked(),
            tone_dev_hz=dev_spin.value() * 1000.0,
            speech_comp=comp_chk.isChecked(),
        )

    freq_spin.valueChanged.connect(lambda _v: _apply())
    atten_spin.valueChanged.connect(lambda _v: _apply())
    mode_cb.currentTextChanged.connect(lambda _v: _apply())
    src_cb.currentTextChanged.connect(lambda _v: _apply())
    dev_spin.valueChanged.connect(lambda _v: _apply())
    stereo_chk.stateChanged.connect(lambda _v: _apply())
    comp_chk.stateChanged.connect(lambda _v: _apply())

    cards = QtWidgets.QHBoxLayout()
    card_src = ui.StageCard('S1: Audio Input / Ethernet UDP', [
        'Source', 'Left RMS', 'Right RMS', 'UDP In Pkts',
    ])
    card_rf = ui.StageCard('S2..S4: MPX & AD9361 RF Output', [
        'Mode / Stereo', 'Peak Deviation', 'RMS Deviation', 'TX Attenuation',
    ], with_bar=True)
    cards.addWidget(card_src, 1)
    cards.addWidget(card_rf, 1)
    root.addLayout(cards)

    plots = QtWidgets.QGridLayout()
    plt_aud = ui.FastCurveCanvas('S1: Input L/R Audio Waveform', 'Time (ms)', y_range=(-1.0, 1.0))
    plt_mpx = ui.FastCurveCanvas(
        'S2: Generated Baseband MPX Spectrum (0..65 kHz)',
        'Baseband (kHz)',
        y_range=(-100.0, 0.0),
        markers_x=[(15.0, 'L+R', '#38bdf8'), (19.0, '19k Pilot', '#f59e0b'), (38.0, '38k L-R', '#a855f7')],
    )
    plt_rf = ui.FastCurveCanvas(
        'S3/S4: Transmitted FM Spectrum (±240 kHz Carson BW)',
        'RF Offset (kHz)',
        y_range=(-105.0, 0.0),
        markers_x=[(-75.0, '-75k', '#22c55e'), (75.0, '+75k', '#22c55e')],
    )
    plots.addWidget(plt_aud, 0, 0)
    plots.addWidget(plt_mpx, 0, 1)
    plots.addWidget(plt_rf, 1, 0, 1, 2)
    root.addLayout(plots, 1)

    def _tick():
        if stop_flag['stop']:
            _request_quit()
            return
        s = engine.snapshot()
        ribbon.set_stage('S1', f"{s['source']} | L {s['audio_rms_l_db']:.1f} dBFS", 'ok')
        ribbon.set_stage('S2', f"{'STEREO MPX' if s['stereo'] else 'MONO'}", 'ok')
        ribbon.set_stage('S3', f"Dev {s['peak_dev_khz']:.1f} kHz", 'ok')
        ribbon.set_stage('S4', f"-{s['tx_atten_db']:.2f} dB Atten", 'ok')

        card_src.set_value('Source', f"{s['source']} (tone={args.tone_hz:.0f} Hz)")
        card_src.set_value('Left RMS', f"{s['audio_rms_l_db']:.1f} dBFS")
        card_src.set_value('Right RMS', f"{s['audio_rms_r_db']:.1f} dBFS")
        card_src.set_value('UDP In Pkts', f"{s['udp_rx_packets']} pkts ({args.udp_audio_listen})")

        card_rf.set_value('Mode / Stereo', f"{s['mode'].upper()} / {'STEREO' if s['stereo'] else 'MONO'}")
        card_rf.set_value('Peak Deviation', f"{s['peak_dev_khz']:.2f} kHz")
        card_rf.set_value('RMS Deviation', f"{s['rms_dev_khz']:.2f} kHz")
        card_rf.set_value('TX Attenuation', f"{s['tx_atten_db']:.2f} dB (hardwaregain -{s['tx_atten_db']:.2f})")
        card_rf.set_bar(s['peak_dev_khz'] / (fmc.FM_MODES[s['mode']]['max_dev_hz'] / 1000.0), f"{s['peak_dev_khz']:.1f} kHz Dev", '#38bdf8')

        sc = s['audio_scope']
        if len(sc) > 1:
            tms = np.arange(len(sc), dtype=np.float32) * (1000.0 / float(fmc.AUDIO_SAMPLE_RATE))
            plt_aud.set_traces([(tms, sc[:, 0], '#38bdf8'), (tms, sc[:, 1], '#f472b6')])
        if len(s['mpx_freqs_khz']) > 1:
            plt_mpx.set_traces([(s['mpx_freqs_khz'], s['mpx_psd_db'], '#f59e0b')])
        if len(s['rf_freqs_khz']) > 1:
            plt_rf.set_traces([(s['rf_freqs_khz'], s['rf_psd_db'], '#22c55e')])

    win._tick_gui = _tick
    timer = QtCore.QTimer(win)
    timer.timeout.connect(_tick)
    timer.start(50)

    if args.duration > 0:
        QtCore.QTimer.singleShot(int(args.duration * 1000), _request_quit)

    _sig_notifier, _sig_cleanup = ui.install_qt_signal_wakeup(_request_quit)
    win.show()
    print('[fm-tx] GUI ready', flush=True)
    try:
        rc = app.exec_()
    finally:
        timer.stop()
        _sig_cleanup()
    return rc


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description='PlutoSky FM Radio Transmitter (Ethernet libiio + UDP PCM In)')
    p.add_argument('--tx-uri', default='', help='PlutoSky TX IIO URI (default from TX_URI / bench.env)')
    p.add_argument('--tx-ip', default=fmc.DEFAULT_TX_IP, help='PlutoSky TX IP when --tx-uri is unset')
    p.add_argument('--freq', type=float, default=100.0e6, help='Target RF center frequency in Hz (default 100.0e6)')
    p.add_argument('--mode', choices=['wbfm', 'nbfm'], default='wbfm', help='FM modulation mode')
    p.add_argument('--tx-atten', type=float, default=20.0, help='AD9361 TX attenuation in dB (0..89.75 dB)')
    p.add_argument('--lo-offset', type=float, default=fmc.DEFAULT_LO_OFFSET_HZ, help='Low-IF offset in Hz')
    p.add_argument('--source', choices=['tone', 'demo', 'voice', 'file', 'udp'], default='demo', help='Audio source')
    p.add_argument('--speech-comp', action='store_true', help='Enable TX speech bandpass + dynamics compressor/limiter')
    p.add_argument('--file', default='', help='Audio file path when --source file is selected')
    p.add_argument('--udp-audio-listen', default=f'0.0.0.0:{fmc.DEFAULT_TX_AUDIO_PORT}', help='Listen HOST:PORT for --source udp')
    p.add_argument('--tone-hz', type=float, default=1000.0, help='Calibration tone frequency in Hz (default 1000 Hz)')
    p.add_argument('--tone-dev', type=float, default=None, help='Tone deviation in Hz (default 22500 WBFM, 3000 NBFM)')
    p.add_argument('--deemph', '--preemph', dest='deemph', type=float, default=50e-6, help='Pre-emphasis time constant in s')
    p.add_argument('--stereo', dest='stereo', action='store_true', default=None, help='Enable 19/38 kHz stereo MPX')
    p.add_argument('--mono', dest='stereo', action='store_false', help='Force mono transmission')
    p.add_argument('--dry-run', action='store_true', help='Synthesize FM IQ without connecting to PlutoSky hardware')
    p.add_argument('--ensure-pl-bypass', action='store_true', help='Reset custom FPGA slot (0x43C00000) to bypass via SSH')
    p.add_argument('--headless', action='store_true', help='Run CLI telemetry without PyQt5 GUI')
    p.add_argument('--duration', type=float, default=0.0, help='Stop cleanly after N seconds (0=infinite)')
    return p


def main(argv=None) -> int:
    stop_flag = {'stop': False}

    def _on_sig(_signum, _frame):
        stop_flag['stop'] = True

    signal.signal(signal.SIGINT, _on_sig)
    signal.signal(signal.SIGTERM, _on_sig)

    args = build_parser().parse_args(argv)
    engine = FmTxEngine(args)

    engine.start()
    try:
        if args.headless:
            t0 = time.monotonic()
            last_print = 0.0
            while not stop_flag['stop']:
                if engine._error:
                    print(f'[fm-tx] ERROR: {engine._error}', file=sys.stderr)
                    return 1
                now = time.monotonic()
                if (now - last_print) >= 0.5:
                    s = engine.snapshot()
                    print(
                        f"[fm-tx] blocks={s['blocks']:4d} src={s['source']} mode={s['mode']} "
                        f"{'STEREO' if s['stereo'] else 'MONO'} atten={s['tx_atten_db']:.2f} dB "
                        f"dev={s['peak_dev_khz']:.2f} kHz udp_in={s['udp_rx_packets']}",
                        flush=True,
                    )
                    last_print = now
                if args.duration > 0 and (now - t0) >= args.duration:
                    break
                time.sleep(0.05)
            return 0
        return _launch_gui(engine, args, stop_flag)
    finally:
        engine.close()


if __name__ == '__main__':
    raise SystemExit(main())
