"""Shared dark-theme PyQt5 stage widgets and fast QPainter RF/MPX/I-Q/Audio canvases."""
from __future__ import annotations

import os
import re
import signal
import socket
import stat
import sys
from collections import deque
from pathlib import Path

import numpy as np
from PyQt5 import QtCore, QtGui, QtWidgets

_STATE_STYLES = {
    'ok': ('#0f2d22', '#22c55e', '#d1fae5'),
    'warn': ('#33240d', '#f59e0b', '#fef3c7'),
    'err': ('#38131a', '#ef4444', '#fee2e2'),
    'run': ('#1e3a5f', '#38bdf8', '#e0f2fe'),
    'idle': ('#1a2230', '#475569', '#cbd5e1'),
}


class _StagePill(QtWidgets.QPushButton):
    def __init__(self, code: str, title: str, tab_index: int, parent=None):
        super().__init__(parent)
        self.code = code
        self.title = title
        self.tab_index = tab_index
        self.setCursor(QtCore.Qt.PointingHandCursor)
        self.setMinimumHeight(46)
        self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Fixed)
        self._last_state: str | None = None
        self._last_text: str | None = None
        self.set_data('--', 'idle')

    def set_data(self, value_text: str, state: str = 'idle'):
        txt = f'{self.code}  {self.title}\n{value_text}'
        if txt != self._last_text:
            self._last_text = txt
            self.setText(txt)
        if state != self._last_state:
            self._last_state = state
            bg, border, fg = _STATE_STYLES.get(state, _STATE_STYLES['idle'])
            self.setStyleSheet(
                f'QPushButton {{ background:{bg}; color:{fg}; border:1px solid {border}; '
                f'border-radius:6px; padding:4px 8px; font-size:11px; font-weight:600; text-align:left; }}'
                f'QPushButton:hover {{ border-width:2px; }}'
            )


class PipelineRibbon(QtWidgets.QFrame):
    """Clickable multi-stage pipeline header."""

    stage_clicked = QtCore.pyqtSignal(int)

    def __init__(self, stages: list[tuple[str, str, int]], parent=None):
        super().__init__(parent)
        self.setStyleSheet('PipelineRibbon { background:#0d131d; border:1px solid #263244; border-radius:8px; }')
        layout = QtWidgets.QHBoxLayout(self)
        layout.setContentsMargins(6, 5, 6, 5)
        layout.setSpacing(4)
        self._pills: dict[str, _StagePill] = {}
        for idx, (code, title, tab_idx) in enumerate(stages):
            if idx > 0:
                arrow = QtWidgets.QLabel('->')
                arrow.setAlignment(QtCore.Qt.AlignCenter)
                arrow.setStyleSheet('color:#64748b; font-size:12px; font-weight:700;')
                layout.addWidget(arrow)
            pill = _StagePill(code, title, tab_idx, self)
            pill.clicked.connect(lambda _chk=False, t=tab_idx: self.stage_clicked.emit(t))
            layout.addWidget(pill, 1)
            self._pills[code] = pill

    def set_stage(self, code: str, value_text: str, state: str = 'idle'):
        pill = self._pills.get(code)
        if pill is not None:
            pill.set_data(value_text, state)


class StageCard(QtWidgets.QGroupBox):
    """Compact key-value telemetry card with optional horizontal bar gauge."""

    def __init__(self, title: str, keys: list[str], with_bar: bool = False, parent=None):
        super().__init__(title, parent)
        self.setStyleSheet(
            'StageCard { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:10px; padding-top:8px; font-weight:600; font-size:12px; }'
            'StageCard::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        vbox = QtWidgets.QVBoxLayout(self)
        vbox.setContentsMargins(10, 8, 10, 8)
        vbox.setSpacing(4)
        form = QtWidgets.QFormLayout()
        form.setContentsMargins(0, 0, 0, 0)
        form.setVerticalSpacing(3)
        form.setHorizontalSpacing(10)
        self._labels: dict[str, QtWidgets.QLabel] = {}
        self._val_cache: dict[str, str] = {}
        self._col_cache: dict[str, str] = {}
        for k in keys:
            k_lbl = QtWidgets.QLabel(f'{k}:')
            k_lbl.setStyleSheet('color:#94a3b8; font-size:11px; font-weight:500;')
            v_lbl = QtWidgets.QLabel('--')
            v_lbl.setStyleSheet('color:#f8fafc; font-size:11px; font-family:monospace; font-weight:600;')
            form.addRow(k_lbl, v_lbl)
            self._labels[k] = v_lbl
        vbox.addLayout(form)
        self._bar: QtWidgets.QProgressBar | None = None
        self._bar_color: str | None = None
        if with_bar:
            self._bar = QtWidgets.QProgressBar()
            self._bar.setRange(0, 1000)
            self._bar.setValue(0)
            self._bar.setMaximumHeight(16)
            self._bar_color = '#22c55e'
            self._bar.setStyleSheet(
                'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
                'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
                'QProgressBar::chunk { background:#22c55e; border-radius:3px; }'
            )
            vbox.addWidget(self._bar)

    def set_value(self, key: str, value: str, color: str | None = None):
        lbl = self._labels.get(key)
        if lbl is not None:
            sval = str(value)
            if self._val_cache.get(key) != sval:
                self._val_cache[key] = sval
                lbl.setText(sval)
            if color is not None and self._col_cache.get(key) != color:
                self._col_cache[key] = color
                lbl.setStyleSheet(f'color:{color}; font-size:11px; font-family:monospace; font-weight:700;')

    def set_bar(self, frac: float, text: str, color: str = '#22c55e'):
        if self._bar is not None:
            val = int(max(0.0, min(1.0, frac)) * 1000)
            if self._bar.value() != val:
                self._bar.setValue(val)
            if self._bar.format() != text:
                self._bar.setFormat(text)
            if color != self._bar_color:
                self._bar_color = color
                self._bar.setStyleSheet(
                    'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
                    'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
                    f'QProgressBar::chunk {{ background:{color}; border-radius:3px; }}'
                )


class FastCurveCanvas(QtWidgets.QWidget):
    """Lightweight dark-theme multi-trace QPainter curve plot (PSD, MPX, or Audio)."""

    def __init__(
        self,
        title: str,
        x_label: str,
        y_range: tuple[float, float] = (-110.0, 0.0),
        markers_x: list[tuple[float, str, str]] | None = None,
        parent=None,
    ):
        super().__init__(parent)
        self.title = title
        self.x_label = x_label
        self.y_min, self.y_max = float(y_range[0]), float(y_range[1])
        self.markers_x = markers_x or []
        self._traces: list[tuple[np.ndarray, np.ndarray, str]] = []
        self.setMinimumHeight(180)
        self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Expanding)

    def set_traces(self, traces: list[tuple[np.ndarray, np.ndarray, str]], y_range: tuple[float, float] | None = None):
        self._traces = traces
        if y_range is not None:
            self.y_min, self.y_max = float(y_range[0]), float(y_range[1])
        self.update()

    def paintEvent(self, _evt):
        p = QtGui.QPainter(self)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
        p.setPen(QtGui.QPen(QtGui.QColor('#263244'), 1))
        p.drawRect(0, 0, w - 1, h - 1)

        pad_l, pad_r, pad_t, pad_b = 46, 12, 24, 22
        pw = max(20, w - pad_l - pad_r)
        ph = max(20, h - pad_t - pad_b)

        p.setPen(QtGui.QColor('#93c5fd'))
        p.setFont(QtGui.QFont('Sans', 9, QtGui.QFont.Bold))
        p.drawText(pad_l, 16, self.title)

        # Horizontal grid
        p.setFont(QtGui.QFont('Monospace', 8))
        for k in range(5):
            frac = k / 4.0
            y = pad_t + frac * ph
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
            p.drawLine(pad_l, int(y), pad_l + pw, int(y))
            val = self.y_max - frac * (self.y_max - self.y_min)
            p.setPen(QtGui.QColor('#94a3b8'))
            p.drawText(4, int(y) + 4, f'{val:5.1f}')

        x_lo, x_hi = 0.0, 1.0
        for xs, _, _ in self._traces:
            if len(xs) >= 2:
                x_lo, x_hi = float(xs[0]), float(xs[-1])
                break
        dx = max(1e-9, x_hi - x_lo)
        dy = max(1e-9, self.y_max - self.y_min)

        for mx, lbl, col in self.markers_x:
            if x_lo <= mx <= x_hi:
                px = pad_l + ((mx - x_lo) / dx) * pw
                p.setPen(QtGui.QPen(QtGui.QColor(col), 1, QtCore.Qt.DotLine))
                p.drawLine(int(px), pad_t, int(px), pad_t + ph)
                p.setPen(QtGui.QColor(col))
                p.drawText(int(px) + 3, pad_t + 12, lbl)

        for xs, ys, col in self._traces:
            if len(xs) < 2 or len(ys) < 2:
                continue
            step = max(1, len(xs) // 256)
            xs_s = xs[::step]
            ys_s = ys[::step]
            pxs = pad_l + ((xs_s - x_lo) / dx) * pw
            pys = pad_t + ((self.y_max - np.clip(ys_s, self.y_min, self.y_max)) / dy) * ph
            poly = QtGui.QPolygonF([QtCore.QPointF(float(x_i), float(y_i)) for x_i, y_i in zip(pxs, pys)])
            p.setPen(QtGui.QPen(QtGui.QColor(col), 1.5))
            p.drawPolyline(poly)

        p.setPen(QtGui.QColor('#94a3b8'))
        p.drawText(pad_l, h - 5, f'{x_lo:g}')
        p.drawText(pad_l + pw // 2 - 40, h - 5, self.x_label)
        p.drawText(pad_l + pw - 45, h - 5, f'{x_hi:g}')


class IqPhasorCanvas(QtWidgets.QWidget):
    """FM constant-envelope baseband I/Q phasor ring plot."""

    def __init__(self, title: str = 'Stage S2/S3: Channel I/Q Phasor Ring', parent=None):
        super().__init__(parent)
        self.title = title
        self._iq = np.zeros(0, dtype=np.complex64)
        self.setMinimumSize(180, 180)

    def set_iq(self, iq: np.ndarray):
        if len(iq) > 240:
            step = max(1, len(iq) // 240)
            self._iq = iq[::step][:240]
        else:
            self._iq = iq
        self.update()

    def paintEvent(self, _evt):
        p = QtGui.QPainter(self)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))
        p.setPen(QtGui.QPen(QtGui.QColor('#263244'), 1))
        p.drawRect(0, 0, w - 1, h - 1)
        p.setPen(QtGui.QColor('#93c5fd'))
        p.setFont(QtGui.QFont('Sans', 9, QtGui.QFont.Bold))
        p.drawText(8, 16, self.title)

        cx = w * 0.5
        cy = (h + 18) * 0.5
        rad = max(20.0, min(w, h - 22) * 0.40)

        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
        p.drawLine(int(cx - rad * 1.1), int(cy), int(cx + rad * 1.1), int(cy))
        p.drawLine(int(cx), int(cy - rad * 1.1), int(cx), int(cy + rad * 1.1))
        p.drawEllipse(QtCore.QPointF(cx, cy), rad * 0.78, rad * 0.78)

        if len(self._iq) == 0:
            return
        rms = float(np.sqrt(np.mean(np.abs(self._iq) ** 2))) or 1.0
        norm = self._iq / rms
        p.setPen(QtGui.QPen(QtGui.QColor('#38bdf8'), 2))
        pts = [
            QtCore.QPointF(cx + float(z.real) * rad * 0.78, cy - float(z.imag) * rad * 0.78)
            for z in norm
        ]
        p.drawPoints(QtGui.QPolygonF(pts))


_LOG_LEVEL_MAP = {
    'TRACE': 5,
    'DEBUG': 10,
    'INFO': 20,
    'WARN': 30,
    'ERROR': 40,
}

_LOG_LEVEL_COLORS = {
    5: '#64748b',   # TRACE
    10: '#a78bfa',  # DEBUG
    20: '#cbd5e1',  # INFO
    30: '#f59e0b',  # WARN
    40: '#ef4444',  # ERROR
}


class LogConsoleWidget(QtWidgets.QWidget):
    """Lightweight read-only runtime event and PlutoSky dmesg viewer."""

    dmesg_requested = QtCore.pyqtSignal()
    audio_diag_requested = QtCore.pyqtSignal()
    level_changed = QtCore.pyqtSignal(str)

    def __init__(self, initial_level: str = 'INFO', parent=None):
        super().__init__(parent)
        self._records: deque[tuple[int, str]] = deque(maxlen=1200)
        init_key = str(initial_level).upper() if str(initial_level).upper() in _LOG_LEVEL_MAP else 'INFO'
        self._min_level = _LOG_LEVEL_MAP[init_key]

        vbox = QtWidgets.QVBoxLayout(self)
        vbox.setContentsMargins(6, 6, 6, 6)
        vbox.setSpacing(6)

        bar = QtWidgets.QHBoxLayout()
        bar.setSpacing(8)
        lvl_lbl = QtWidgets.QLabel('Level:')
        lvl_lbl.setStyleSheet('color:#93c5fd; font-weight:600;')
        self.level_cb = QtWidgets.QComboBox()
        self.level_cb.addItems(['TRACE', 'DEBUG', 'INFO', 'WARN', 'ERROR'])
        self.level_cb.setCurrentText(init_key)
        self.level_cb.currentTextChanged.connect(self._on_level_changed)

        self.dmesg_btn = QtWidgets.QPushButton('Fetch Board dmesg')
        self.dmesg_btn.setToolTip('Run dmesg tail + PL CSR check over SSH on PlutoSky')
        self.audio_btn = QtWidgets.QPushButton('Audio Sink (pw-top)')
        self.audio_btn.setToolTip('Inspect host PipeWire stream quantum and XRUN ERR count')
        self.clear_btn = QtWidgets.QPushButton('Clear')
        self.autoscroll_chk = QtWidgets.QCheckBox('Auto-scroll')
        self.autoscroll_chk.setChecked(True)
        self.pause_chk = QtWidgets.QCheckBox('Pause')

        self.dmesg_btn.clicked.connect(self.dmesg_requested.emit)
        self.audio_btn.clicked.connect(self.audio_diag_requested.emit)

        for w in (lvl_lbl, self.level_cb, self.dmesg_btn, self.audio_btn, self.clear_btn, self.autoscroll_chk, self.pause_chk):
            bar.addWidget(w)
        bar.addStretch(1)
        vbox.addLayout(bar)

        self.text = QtWidgets.QPlainTextEdit()
        self.text.setReadOnly(True)
        self.text.setMaximumBlockCount(600)
        self.text.setStyleSheet(
            'QPlainTextEdit { background:#070b11; color:#cbd5e1; border:1px solid #263244; '
            'font-family:monospace; font-size:11px; }'
        )
        self.clear_btn.clicked.connect(self._clear_all)
        vbox.addWidget(self.text, 1)

    def _clear_all(self):
        self._records.clear()
        self.text.clear()

    def _on_level_changed(self, lvl_name: str):
        self._min_level = _LOG_LEVEL_MAP.get(lvl_name, 20)
        self.level_changed.emit(lvl_name)
        self._rerender()

    def _insert_colored(self, lines_by_lvl: list[tuple[int, str]]):
        if not lines_by_lvl:
            return
        cur = self.text.textCursor()
        cur.movePosition(QtGui.QTextCursor.End)
        fmt = QtGui.QTextCharFormat()
        for lvl, ln in lines_by_lvl:
            fmt.setForeground(QtGui.QColor(_LOG_LEVEL_COLORS.get(lvl, '#cbd5e1')))
            cur.setCharFormat(fmt)
            cur.insertText(ln + '\n')

    def _rerender(self):
        sb = self.text.verticalScrollBar()
        self.text.clear()
        matching = [(lvl, ln) for (lvl, ln) in self._records if lvl >= self._min_level]
        self._insert_colored(matching[-600:])
        if self.autoscroll_chk.isChecked():
            sb.setValue(sb.maximum())

    def append_records(self, records: list[tuple[int, str]]):
        if not records or self.pause_chk.isChecked():
            return
        self._records.extend(records)
        matching = [(lvl, ln) for (lvl, ln) in records if lvl >= self._min_level]
        if not matching:
            return
        sb = self.text.verticalScrollBar()
        prev_val = sb.value()
        self._insert_colored(matching)
        if self.autoscroll_chk.isChecked():
            sb.setValue(sb.maximum())
        else:
            sb.setValue(prev_val)

    def append_lines(self, lines: list[str]):
        self.append_records([(20, ln) for ln in lines])


def _unix_socket_alive(sock_path: Path) -> bool:
    """Return True if a UNIX domain socket accepts connections right now."""
    try:
        if not stat.S_ISSOCK(sock_path.stat().st_mode):
            return False
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.settimeout(0.15)
            s.connect(str(sock_path))
            return True
        finally:
            s.close()
    except OSError:
        return False


def _x11_display_alive(disp: str, xdg_x11_dir: Path) -> bool:
    m = re.match(r'^(?:unix)?:(\d+)(?:\.\d+)?$', str(disp).strip())
    if not m:
        return False
    return _unix_socket_alive(xdg_x11_dir / f'X{m.group(1)}')


def auto_configure_qt_platform():
    """Detect and verify active Linux Wayland/X11 compositor sockets for Qt5."""
    explicit_qpa = os.environ.get('QT_QPA_PLATFORM', '').strip()
    if sys.platform == 'darwin' or explicit_qpa in ('offscreen', 'minimal', 'minimalegl', 'vnc', 'eglfs', 'linuxfb'):
        return

    uid = os.getuid()
    xdg_raw = os.environ.get('XDG_RUNTIME_DIR', '').strip()
    xdg = xdg_raw if (xdg_raw and os.path.isdir(xdg_raw)) else f'/run/user/{uid}'
    if os.path.isdir(xdg):
        os.environ['XDG_RUNTIME_DIR'] = xdg
        if not os.environ.get('HYPRLAND_INSTANCE_SIGNATURE'):
            hypr_dir = Path(xdg) / 'hypr'
            if hypr_dir.is_dir():
                cands = sorted(
                    [p for p in hypr_dir.iterdir() if p.is_dir()],
                    key=lambda p: p.stat().st_mtime,
                    reverse=True,
                )
                if cands:
                    os.environ['HYPRLAND_INSTANCE_SIGNATURE'] = cands[0].name

        cur_wl = os.environ.get('WAYLAND_DISPLAY', '').strip()
        if cur_wl and not _unix_socket_alive(Path(xdg) / cur_wl):
            os.environ.pop('WAYLAND_DISPLAY', None)
            cur_wl = ''
        if not cur_wl:
            wl = []
            try:
                for entry in Path(xdg).iterdir():
                    if re.fullmatch(r'wayland-\d+', entry.name) and _unix_socket_alive(entry):
                        wl.append(entry)
            except OSError:
                pass
            if wl:
                wl.sort(key=lambda p: p.stat().st_mtime, reverse=True)
                os.environ['WAYLAND_DISPLAY'] = wl[0].name
    else:
        os.environ.pop('WAYLAND_DISPLAY', None)

    x11_dir = Path('/tmp/.X11-unix')
    cur_disp = os.environ.get('DISPLAY', '').strip()
    if cur_disp and x11_dir.is_dir() and re.match(r'^(?:unix)?:\d+', cur_disp):
        if not _x11_display_alive(cur_disp, x11_dir):
            os.environ.pop('DISPLAY', None)
            cur_disp = ''
    if not os.environ.get('DISPLAY') and x11_dir.is_dir():
        user_x, other_x = [], []
        try:
            for entry in x11_dir.iterdir():
                m = re.fullmatch(r'X(\d+)', entry.name)
                if not m or not _unix_socket_alive(entry):
                    continue
                st = entry.stat()
                pair = (int(m.group(1)), f':{m.group(1)}')
                (user_x if st.st_uid == uid else other_x).append(pair)
        except OSError:
            pass
        if user_x or other_x:
            os.environ['DISPLAY'] = sorted(user_x or other_x)[0][1]

    has_wl = bool(os.environ.get('WAYLAND_DISPLAY'))
    has_x11 = bool(os.environ.get('DISPLAY'))
    if explicit_qpa == 'xcb' and has_x11:
        return
    if explicit_qpa == 'wayland' and has_wl:
        return
    if has_wl:
        os.environ['QT_QPA_PLATFORM'] = 'wayland'
    elif has_x11:
        os.environ['QT_QPA_PLATFORM'] = 'xcb'
    else:
        os.environ['QT_QPA_PLATFORM'] = 'offscreen'


def install_qt_signal_wakeup(on_quit) -> tuple:
    """Wire SIGINT/SIGTERM directly into Qt's event loop via set_wakeup_fd + QSocketNotifier."""
    rsock, wsock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    rsock.setblocking(False)
    wsock.setblocking(False)
    prev_fd = signal.set_wakeup_fd(wsock.fileno(), warn_on_full_buffer=False)

    def _sig_handler(_signum, _frame):
        pass

    signal.signal(signal.SIGINT, _sig_handler)
    signal.signal(signal.SIGTERM, _sig_handler)

    notifier = QtCore.QSocketNotifier(rsock.fileno(), QtCore.QSocketNotifier.Read)

    def _on_wake():
        try:
            rsock.recv(64)
        except OSError:
            pass
        on_quit()

    notifier.activated.connect(_on_wake)

    def _cleanup():
        notifier.setEnabled(False)
        signal.set_wakeup_fd(prev_fd if prev_fd >= 0 else -1)
        rsock.close()
        wsock.close()

    return notifier, _cleanup


def apply_dark_palette(app: QtWidgets.QApplication):
    app.setStyle('Fusion')
    pal = QtGui.QPalette()
    pal.setColor(QtGui.QPalette.Window, QtGui.QColor('#090d14'))
    pal.setColor(QtGui.QPalette.WindowText, QtGui.QColor('#e2e8f0'))
    pal.setColor(QtGui.QPalette.Base, QtGui.QColor('#111824'))
    pal.setColor(QtGui.QPalette.AlternateBase, QtGui.QColor('#162030'))
    pal.setColor(QtGui.QPalette.Text, QtGui.QColor('#f8fafc'))
    pal.setColor(QtGui.QPalette.Button, QtGui.QColor('#1e293b'))
    pal.setColor(QtGui.QPalette.ButtonText, QtGui.QColor('#f8fafc'))
    pal.setColor(QtGui.QPalette.Highlight, QtGui.QColor('#38bdf8'))
    pal.setColor(QtGui.QPalette.HighlightedText, QtGui.QColor('#090d14'))
    app.setPalette(pal)
