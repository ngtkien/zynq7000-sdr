"""Shared dark-theme PyQt5 stage widgets and fast QPainter RF/MPX/I-Q/Audio canvases."""
from __future__ import annotations

import os
import re
import signal
import socket
import stat
import sys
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
        self.set_data('--', 'idle')

    def set_data(self, value_text: str, state: str = 'idle'):
        bg, border, fg = _STATE_STYLES.get(state, _STATE_STYLES['idle'])
        self.setText(f'{self.code}  {self.title}\n{value_text}')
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
        for k in keys:
            k_lbl = QtWidgets.QLabel(f'{k}:')
            k_lbl.setStyleSheet('color:#94a3b8; font-size:11px; font-weight:500;')
            v_lbl = QtWidgets.QLabel('--')
            v_lbl.setStyleSheet('color:#f8fafc; font-size:11px; font-family:monospace; font-weight:600;')
            form.addRow(k_lbl, v_lbl)
            self._labels[k] = v_lbl
        vbox.addLayout(form)
        self._bar: QtWidgets.QProgressBar | None = None
        if with_bar:
            self._bar = QtWidgets.QProgressBar()
            self._bar.setRange(0, 1000)
            self._bar.setValue(0)
            self._bar.setMaximumHeight(16)
            self._bar.setStyleSheet(
                'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
                'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
                'QProgressBar::chunk { background:#22c55e; border-radius:3px; }'
            )
            vbox.addWidget(self._bar)

    def set_value(self, key: str, value: str, color: str | None = None):
        lbl = self._labels.get(key)
        if lbl is not None:
            lbl.setText(str(value))
            if color is not None:
                lbl.setStyleSheet(f'color:{color}; font-size:11px; font-family:monospace; font-weight:700;')

    def set_bar(self, frac: float, text: str, color: str = '#22c55e'):
        if self._bar is not None:
            self._bar.setValue(int(max(0.0, min(1.0, frac)) * 1000))
            self._bar.setFormat(text)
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
        p.setRenderHint(QtGui.QPainter.Antialiasing, True)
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
            step = max(1, len(xs) // 450)
            xs_s = xs[::step]
            ys_s = ys[::step]
            pxs = pad_l + ((xs_s - x_lo) / dx) * pw
            pys = pad_t + ((self.y_max - np.clip(ys_s, self.y_min, self.y_max)) / dy) * ph
            path = QtGui.QPainterPath()
            path.moveTo(float(pxs[0]), float(pys[0]))
            for x_i, y_i in zip(pxs[1:], pys[1:]):
                path.lineTo(float(x_i), float(y_i))
            p.setPen(QtGui.QPen(QtGui.QColor(col), 1.5))
            p.drawPath(path)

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
        if len(iq) > 600:
            step = max(1, len(iq) // 600)
            self._iq = iq[::step][:600]
        else:
            self._iq = iq
        self.update()

    def paintEvent(self, _evt):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing, True)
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


def auto_configure_qt_platform():
    """Detect active Linux Wayland/X11 compositor sockets when QT_QPA_PLATFORM is unset."""
    if sys.platform == 'darwin' or os.environ.get('QT_QPA_PLATFORM'):
        return
    uid = os.getuid()
    xdg = os.environ.get('XDG_RUNTIME_DIR', '').strip() or f'/run/user/{uid}'
    if os.path.isdir(xdg):
        os.environ.setdefault('XDG_RUNTIME_DIR', xdg)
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
        if not os.environ.get('WAYLAND_DISPLAY'):
            wl = []
            try:
                for entry in Path(xdg).iterdir():
                    if re.fullmatch(r'wayland-\d+', entry.name):
                        try:
                            if stat.S_ISSOCK(entry.stat().st_mode):
                                wl.append(entry.name)
                        except OSError:
                            continue
            except OSError:
                pass
            if wl:
                wl.sort()
                os.environ['WAYLAND_DISPLAY'] = wl[0]
    if not os.environ.get('DISPLAY') and Path('/tmp/.X11-unix').is_dir():
        user_x, other_x = [], []
        try:
            for entry in Path('/tmp/.X11-unix').iterdir():
                m = re.fullmatch(r'X(\d+)', entry.name)
                if not m:
                    continue
                try:
                    st = entry.stat()
                    if not stat.S_ISSOCK(st.st_mode):
                        continue
                except OSError:
                    continue
                pair = (int(m.group(1)), f':{m.group(1)}')
                (user_x if st.st_uid == uid else other_x).append(pair)
        except OSError:
            pass
        if user_x or other_x:
            os.environ['DISPLAY'] = sorted(user_x or other_x)[0][1]
    if os.environ.get('WAYLAND_DISPLAY'):
        os.environ['QT_QPA_PLATFORM'] = 'wayland'
    elif os.environ.get('DISPLAY'):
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
