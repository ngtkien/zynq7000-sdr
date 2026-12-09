"""Multi-stage PyQt5 inspector GUI for the Long-Range OFDM Video Link (S1..S8, C1..C4, & I/Q)."""
import math
import signal
import sys
import threading
import time

import numpy as np
from PyQt5 import QtCore, QtGui, QtWidgets

import ofdm_long_range_video as lrvid
import ofdm_phy_host as phy

_STATE_STYLES = {
    'ok': ('#0f2d22', '#22c55e', '#d1fae5'),
    'warn': ('#33240d', '#f59e0b', '#fef3c7'),
    'err': ('#38131a', '#ef4444', '#fee2e2'),
    'run': ('#1e3a5f', '#38bdf8', '#e0f2fe'),
    'idle': ('#1a2230', '#475569', '#cbd5e1'),
}


def _draw_polyline(painter: QtGui.QPainter, xs, ys, color_hex: str, width: float = 1.6):
    if len(xs) < 2:
        return
    path = QtGui.QPainterPath()
    path.moveTo(float(xs[0]), float(ys[0]))
    for x, y in zip(xs[1:], ys[1:]):
        path.lineTo(float(x), float(y))
    painter.setPen(QtGui.QPen(QtGui.QColor(color_hex), width))
    painter.drawPath(path)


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
            f'border-radius:6px; padding:4px 7px; font-size:11px; font-weight:600; text-align:left; }}'
            f'QPushButton:hover {{ border-width:2px; }}'
        )


class PipelineRibbon(QtWidgets.QFrame):
    """Clickable 8-stage pipeline ribbon jumping directly to per-stage inspector tabs."""

    stage_clicked = QtCore.pyqtSignal(int)

    def __init__(self, stages, parent=None):
        super().__init__(parent)
        self.setStyleSheet('PipelineRibbon { background:#0d131d; border:1px solid #263244; border-radius:8px; }')
        layout = QtWidgets.QHBoxLayout(self)
        layout.setContentsMargins(6, 5, 6, 5)
        layout.setSpacing(3)
        self._pills = {}
        for idx, (code, title, tab_idx) in enumerate(stages):
            if idx > 0:
                arrow = QtWidgets.QLabel('→')
                arrow.setAlignment(QtCore.Qt.AlignCenter)
                arrow.setStyleSheet('color:#64748b; font-size:13px; font-weight:700; padding:0 1px;')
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
    """Compact key-value telemetry card with optional horizontal progress gauge."""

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
        self._labels = {}
        for k in keys:
            k_lbl = QtWidgets.QLabel(k + ':')
            k_lbl.setStyleSheet('color:#94a3b8; font-size:11px; font-weight:500;')
            v_lbl = QtWidgets.QLabel('--')
            v_lbl.setStyleSheet('color:#f8fafc; font-size:11px; font-family:monospace; font-weight:600;')
            v_lbl.setWordWrap(True)
            form.addRow(k_lbl, v_lbl)
            self._labels[k] = v_lbl
        vbox.addLayout(form)
        self._bar = None
        if with_bar:
            self._bar = QtWidgets.QProgressBar()
            self._bar.setMinimum(0)
            self._bar.setMaximum(1000)
            self._bar.setValue(0)
            self._bar.setMaximumHeight(16)
            self._bar.setStyleSheet(
                'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
                'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
                'QProgressBar::chunk { background:#2563eb; border-radius:3px; }'
            )
            vbox.addWidget(self._bar)

    def set_value(self, key: str, text, color: str | None = None):
        lbl = self._labels.get(key)
        if lbl is not None:
            lbl.setText(str(text))
            eff_col = color or '#f8fafc'
            weight = '700' if color else '600'
            lbl.setStyleSheet(f'color:{eff_col}; font-size:11px; font-family:monospace; font-weight:{weight};')

    def set_bar(self, value: float, max_val: float = 100.0, fmt: str | None = None, chunk_color: str = '#2563eb'):
        if self._bar is None:
            return
        max_f = max(float(max_val), 1e-6)
        frac = max(0.0, min(1.0, float(value) / max_f))
        self._bar.setValue(int(round(frac * 1000.0)))
        if fmt is not None:
            self._bar.setFormat(fmt)
        self._bar.setStyleSheet(
            'QProgressBar { background:#0b1018; border:1px solid #334155; border-radius:4px; '
            'text-align:center; color:#f8fafc; font-size:10px; font-weight:600; }'
            f'QProgressBar::chunk {{ background:{chunk_color}; border-radius:3px; }}'
        )


class OlrvPacketAnatomyWidget(QtWidgets.QFrame):
    """Visual 5-segment breakdown of the 1,152 B IEEE 802.11a + OLRV GF(256) frame."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setStyleSheet(
            'OlrvPacketAnatomyWidget { background:#111824; border:1px solid #2a3648; border-radius:6px; }'
        )
        vbox = QtWidgets.QVBoxLayout(self)
        vbox.setContentsMargins(10, 8, 10, 8)
        vbox.setSpacing(6)

        hdr = QtWidgets.QLabel('OLRV over IEEE 802.11a PHY Frame Structure (1,152 B PSDU = 1,148 B OLRV + 4 B FCS)')
        hdr.setStyleSheet('color:#93c5fd; font-size:12px; font-weight:700;')
        vbox.addWidget(hdr)

        bar_row = QtWidgets.QHBoxLayout()
        bar_row.setSpacing(2)
        segs = [
            ('PLCP\nSTF+LTS+L-SIG', 2, '#334155'),
            ('MAGIC\n"OLRV" 4 B', 1, '#1d4ed8'),
            ('HDR (!BBHIIHH)\n16 B', 2, '#0f766e'),
            ('MPEG-TS / GF(256) Cauchy Chunk (6 x 188 B)\n1,128 B', 12, '#1e293b'),
            ('IEEE FCS\nCRC-32 4 B', 1, '#b45309'),
        ]
        for text, stretch, bg in segs:
            lbl = QtWidgets.QLabel(text)
            lbl.setAlignment(QtCore.Qt.AlignCenter)
            lbl.setStyleSheet(
                f'background:{bg}; color:#f8fafc; border:1px solid #475569; '
                f'border-radius:4px; padding:4px; font-size:10px; font-weight:700;'
            )
            bar_row.addWidget(lbl, stretch)
        vbox.addLayout(bar_row)

        self._readout = QtWidgets.QLabel('Waiting for OLRV packets...')
        self._readout.setWordWrap(True)
        self._readout.setStyleSheet('color:#cbd5e1; font-family:monospace; font-size:11px;')
        vbox.addWidget(self._readout)

    def update_header(self, hdr: dict | None):
        if not hdr:
            self._readout.setText('MAGIC: OLRV  |  Waiting for OLRV packets...')
            return
        total = hdr['k_chunks'] + hdr['m_parity']
        self._readout.setText(
            f"Session: 0x{hdr['session']:04X}  |  Block #{hdr['block_seq']}  |  "
            f"Type: {hdr['ptype']}  |  Chunk: {hdr['chunk_idx']}/{max(1, total - 1)} "
            f"(K={hdr['k_chunks']}, M={hdr['m_parity']})  |  Block CRC32: {hdr['crc_hex']}  |  "
            f"PSDU: {hdr['psdu_bytes']} B"
        )


class OlrvFecChunkGrid(QtWidgets.QGroupBox):
    """Tile grid visualizing K systematic chunks + M GF(256) parity chunks for the active block."""

    def __init__(self, max_data: int = 8, max_parity: int = 4, parent=None):
        super().__init__('Active OLRV Block & GF(256) Erasure Grid', parent)
        self._max_data = max_data
        self._max_parity = max_parity
        self.setStyleSheet(
            'OlrvFecChunkGrid { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:10px; padding-top:8px; font-weight:600; font-size:12px; }'
            'OlrvFecChunkGrid::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        vbox = QtWidgets.QVBoxLayout(self)
        vbox.setContentsMargins(10, 8, 10, 8)
        vbox.setSpacing(6)

        self._hdr_lbl = QtWidgets.QLabel('Block #--  |  Status: IDLE')
        self._hdr_lbl.setStyleSheet('color:#cbd5e1; font-family:monospace; font-size:11px; font-weight:600;')
        vbox.addWidget(self._hdr_lbl)

        tiles_row = QtWidgets.QHBoxLayout()
        tiles_row.setSpacing(4)
        self._data_tiles = []
        for i in range(max_data):
            lbl = QtWidgets.QLabel(f'D{i}')
            lbl.setAlignment(QtCore.Qt.AlignCenter)
            lbl.setMinimumSize(40, 28)
            tiles_row.addWidget(lbl)
            self._data_tiles.append(lbl)

        sep = QtWidgets.QLabel('|')
        sep.setStyleSheet('color:#64748b; font-weight:700; padding:0 4px;')
        tiles_row.addWidget(sep)

        self._parity_tiles = []
        for r in range(max_parity):
            lbl = QtWidgets.QLabel(f'P{r}')
            lbl.setAlignment(QtCore.Qt.AlignCenter)
            lbl.setMinimumSize(40, 28)
            tiles_row.addWidget(lbl)
            self._parity_tiles.append(lbl)
        tiles_row.addStretch(1)
        vbox.addLayout(tiles_row)

        legend = QtWidgets.QLabel('Legend:  Green = Direct RX  |  Blue = GF(256) Recovered  |  Teal = Parity RX  |  Amber = Missing')
        legend.setStyleSheet('color:#94a3b8; font-size:10px;')
        vbox.addWidget(legend)
        self.update_grid(None)

    @staticmethod
    def _tile_style(bg: str, fg: str, border: str, bold: bool = True) -> str:
        w = '700' if bold else '500'
        return (
            f'background:{bg}; color:{fg}; border:1px solid {border}; '
            f'border-radius:4px; font-family:monospace; font-size:11px; font-weight:{w}; padding:2px;'
        )

    def update_grid(self, grid: dict | None):
        if not grid or grid.get('block_seq', -1) < 0:
            self._hdr_lbl.setText('Block #--  |  Status: IDLE')
            for i, lbl in enumerate(self._data_tiles):
                lbl.setVisible(i < 6)
                lbl.setStyleSheet(self._tile_style('#0b1018', '#475569', '#1e293b', False))
            for r, lbl in enumerate(self._parity_tiles):
                lbl.setVisible(r < 3)
                lbl.setStyleSheet(self._tile_style('#0b1018', '#475569', '#1e293b', False))
            return

        k = max(1, int(grid.get('k_chunks', 6)))
        m = max(0, int(grid.get('m_parity', 3)))
        rec_set = set(grid.get('received_indices', []))
        gf_set = set(grid.get('recovered_indices', []))
        status = grid.get('status', 'IDLE')
        self._hdr_lbl.setText(
            f"Block #{grid['block_seq']} (K={k}, M={m})  |  Status: {status}  |  "
            f"Chunks RX={len(rec_set)}/{k}  |  GF(256) Recovered={len(gf_set)}"
        )
        for i, lbl in enumerate(self._data_tiles):
            lbl.setVisible(i < k)
            if i < k:
                if i in rec_set:
                    lbl.setStyleSheet(self._tile_style('#14532d', '#dcfce7', '#22c55e'))
                elif i in gf_set:
                    lbl.setStyleSheet(self._tile_style('#1e3a8a', '#dbeafe', '#38bdf8'))
                else:
                    lbl.setStyleSheet(self._tile_style('#451a03', '#fde68a', '#f59e0b'))
        for r, lbl in enumerate(self._parity_tiles):
            lbl.setVisible(r < m)
            if r < m:
                idx = k + r
                if idx in rec_set:
                    lbl.setStyleSheet(self._tile_style('#115e59', '#ccfbf1', '#14b8a6'))
                else:
                    lbl.setStyleSheet(self._tile_style('#0f172a', '#64748b', '#334155', False))


class VideoCanvasWidget(QtWidgets.QWidget):
    """Single-surface QPainter canvas rendering 720p RGB24 frames cleanly on Wayland & X11."""

    def __init__(self, placeholder: str = 'Initializing...', parent=None):
        super().__init__(parent)
        self.setMinimumSize(560, 320)
        self._placeholder = placeholder
        self._rgb_bytes = None
        self._img_w = 1280
        self._img_h = 720
        self._qimage = None
        self._overlay = ''
        self._is_error = False

    def set_status_message(self, text: str, is_error: bool = False):
        self._placeholder = text
        self._is_error = bool(is_error)
        self.update()

    def set_frame(self, rgb_bytes: bytes, w: int, h: int, overlay: str = ''):
        self._rgb_bytes = rgb_bytes
        self._img_w = int(w)
        self._img_h = int(h)
        self._qimage = QtGui.QImage(self._rgb_bytes, self._img_w, self._img_h, self._img_w * 3, QtGui.QImage.Format_RGB888)
        self._overlay = overlay
        self._is_error = False
        self.update()

    def clear_frame(self):
        self._rgb_bytes = None
        self._qimage = None
        self._overlay = ''
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.SmoothPixmapTransform)
        w, h = self.width(), self.height()
        bg = QtGui.QColor('#20080a' if self._is_error else '#090d14')
        p.fillRect(0, 0, w, h, bg)

        if self._qimage is not None and not self._qimage.isNull():
            iw, ih = max(1, self._qimage.width()), max(1, self._qimage.height())
            scale = min(w / float(iw), h / float(ih))
            dw, dh = int(round(iw * scale)), int(round(ih * scale))
            dx, dy = (w - dw) // 2, (h - dh) // 2
            p.drawImage(QtCore.QRect(dx, dy, dw, dh), self._qimage)
            if self._overlay:
                p.setFont(QtGui.QFont('monospace', 10, QtGui.QFont.Bold))
                fm = p.fontMetrics()
                tw = fm.horizontalAdvance(self._overlay) + 16
                th = fm.height() + 8
                p.fillRect(dx + 10, dy + 10, tw, th, QtGui.QColor(9, 13, 20, 185))
                p.setPen(QtGui.QColor('#38bdf8'))
                p.drawText(dx + 18, dy + 10 + fm.ascent() + 3, self._overlay)
        else:
            p.setPen(QtGui.QColor('#f87171' if self._is_error else '#cbd5e1'))
            p.setFont(QtGui.QFont('sans-serif', 12, QtGui.QFont.DemiBold))
            p.drawText(QtCore.QRect(24, 24, max(40, w - 48), max(40, h - 48)),
                       QtCore.Qt.AlignCenter | QtCore.Qt.TextWordWrap, self._placeholder)


class ConstellationScopeWidget(QtWidgets.QWidget):
    """Pure-QPainter I/Q constellation scatter scope with ideal reference overlay."""

    def __init__(self, title: str, rate_mbps: int = 12, show_ideal: bool = True, dual_raw: bool = False, parent=None):
        super().__init__(parent)
        self.setMinimumSize(220, 190)
        self.title = title
        self.rate_mbps = int(rate_mbps)
        self.show_ideal = bool(show_ideal)
        self.dual_raw = bool(dual_raw)
        self.pts = None
        self.pts2 = None
        self.evm_pct = None
        self.snr_db = None
        self.status_tag = 'Waiting for burst...'

    def set_snapshot(
        self,
        pts,
        rate_mbps: int | None = None,
        evm_pct: float | None = None,
        snr_db: float | None = None,
        pts2=None,
        status_tag: str = '',
    ):
        self.pts = pts
        self.pts2 = pts2
        if rate_mbps is not None:
            self.rate_mbps = int(rate_mbps)
        self.evm_pct = evm_pct
        self.snr_db = snr_db
        self.status_tag = status_tag
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

        pad_t = 22
        cx, cy = w * 0.5, pad_t + (h - pad_t) * 0.5
        sc = max(20.0, min(w - 16, h - pad_t - 12) * 0.25)

        p.fillRect(int(cx - sc * 2.0), int(cy - sc * 2.0), int(sc * 4.0), int(sc * 4.0), QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(int(cx - sc * 2.0), int(cy - sc * 2.0), int(sc * 4.0), int(sc * 4.0))
        p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
        p.drawRect(int(cx - sc), int(cy - sc), int(sc * 2.0), int(sc * 2.0))
        p.drawLine(int(cx - sc * 2.0), int(cy), int(cx + sc * 2.0), int(cy))
        p.drawLine(int(cx), int(cy - sc * 2.0), int(cx), int(cy + sc * 2.0))

        mod_name, ref_pts = lrvid.ideal_constellation_points(self.rate_mbps)
        if self.show_ideal:
            p.setPen(QtGui.QPen(QtGui.QColor('#f59e0b'), 1.3))
            arm = 2 if len(ref_pts) >= 256 else 4
            for z in ref_pts:
                rx = int(cx + float(z.real) * sc)
                ry = int(cy - float(z.imag) * sc)
                p.drawLine(rx - arm, ry, rx + arm, ry)
                p.drawLine(rx, ry - arm, rx, ry + arm)

        if self.dual_raw and self.pts2 is not None and len(self.pts2) > 0:
            p.setPen(QtGui.QPen(QtGui.QColor('#22c55e'), 2.4))
            for z in self.pts2[:240]:
                x = cx + max(-2.0, min(2.0, float(z.real))) * sc
                y = cy - max(-2.0, min(2.0, float(z.imag))) * sc
                p.drawPoint(int(x), int(y))

        if self.pts is not None and len(self.pts) > 0:
            p.setPen(QtGui.QPen(QtGui.QColor('#38bdf8'), 2.6))
            for z in self.pts[:320]:
                x = cx + max(-2.0, min(2.0, float(z.real))) * sc
                y = cy - max(-2.0, min(2.0, float(z.imag))) * sc
                p.drawPoint(int(x), int(y))

        hdr = self.title
        if self.evm_pct is not None and self.snr_db is not None:
            hdr += f' | {mod_name} EVM {self.evm_pct:.2f}% ({self.snr_db:.1f} dB)'
        elif self.evm_pct is not None:
            hdr += f' | {mod_name} EVM {self.evm_pct:.2f}%'
        elif self.status_tag:
            hdr += f' | {self.status_tag}'
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.setFont(QtGui.QFont('monospace', 8, QtGui.QFont.Bold))
        p.drawText(6, 15, hdr)


class IqWaveformScopeWidget(QtWidgets.QWidget):
    """Time-domain baseband I(t) / Q(t) oscilloscope with trigger/scale/clip-rail options."""

    def __init__(self, title: str = 'Baseband I/Q Time-Domain', parent=None):
        super().__init__(parent)
        self.setMinimumSize(220, 170)
        self.title = title
        self.wave = None
        self.nsamps = 512
        self.auto_trigger = True
        self.autoscale = True
        self.clip_thresh_fs = None
        self.subtitle = ''

    def set_waveform(
        self,
        wave,
        nsamps: int | None = None,
        auto_trigger: bool | None = None,
        autoscale: bool | None = None,
        clip_thresh_fs: float | None = None,
        subtitle: str = '',
    ):
        self.wave = wave
        if nsamps is not None:
            self.nsamps = int(nsamps)
        if auto_trigger is not None:
            self.auto_trigger = bool(auto_trigger)
        if autoscale is not None:
            self.autoscale = bool(autoscale)
        self.clip_thresh_fs = clip_thresh_fs
        self.subtitle = subtitle
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

        pad_x, pad_t, pad_b = 10, 22, 10
        bw, bh = max(20, w - 2 * pad_x), max(30, h - pad_t - pad_b)
        p.fillRect(pad_x, pad_t, bw, bh, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(pad_x, pad_t, bw, bh)

        mid_y = pad_t + bh * 0.5
        p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
        p.drawLine(pad_x, int(mid_y), pad_x + bw, int(mid_y))

        y_lim = 1.0
        seg = None
        if self.wave is not None and len(self.wave) > 0:
            off = 0 if (self.auto_trigger or len(self.wave) <= self.nsamps + 192) else 192
            seg = self.wave[off:off + self.nsamps]
            if len(seg) > 0:
                pk = float(max(np.max(np.abs(seg.real)), np.max(np.abs(seg.imag))))
                if self.autoscale:
                    y_lim = max(0.05, pk * 1.15)
                if self.clip_thresh_fs is not None and self.clip_thresh_fs > 0:
                    y_lim = max(y_lim, float(self.clip_thresh_fs) * 1.15)
                xs = np.linspace(pad_x + 2, pad_x + bw - 2, len(seg))
                yi = mid_y - np.clip(seg.real / y_lim, -1.0, 1.0) * (bh * 0.45)
                yq = mid_y - np.clip(seg.imag / y_lim, -1.0, 1.0) * (bh * 0.45)
                _draw_polyline(p, xs, yi, '#38bdf8', 1.3)
                _draw_polyline(p, xs, yq, '#f472b6', 1.3)

        if self.clip_thresh_fs is not None and 0 < float(self.clip_thresh_fs) <= y_lim:
            dy = (float(self.clip_thresh_fs) / y_lim) * (bh * 0.45)
            p.setPen(QtGui.QPen(QtGui.QColor('#f59e0b'), 1.1, QtCore.Qt.DashLine))
            p.drawLine(pad_x, int(mid_y - dy), pad_x + bw, int(mid_y - dy))
            p.drawLine(pad_x, int(mid_y + dy), pad_x + bw, int(mid_y + dy))

        hdr = f'{self.title} (I=blue Q=pink | ±{y_lim:.2f} FS)'
        if self.subtitle:
            hdr += f' | {self.subtitle}'
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.setFont(QtGui.QFont('monospace', 8, QtGui.QFont.Bold))
        p.drawText(pad_x + 2, pad_t - 6, hdr)


class SpectrumAndChannelWidget(QtWidgets.QWidget):
    """Dual RF Spectrum (-95..0 dBFS) + 52-Subcarrier LTF |H[k]| scope (with optional TX-only spectrum)."""

    def __init__(self, sample_rate_hz: int, tx_only: bool = False, parent=None):
        super().__init__(parent)
        self.setMinimumHeight(180)
        self.sample_rate_hz = int(sample_rate_hz)
        self.tx_only = bool(tx_only)
        self.spec0_db = None
        self.spec1_db = None
        self.ch0_db = None
        self.ch1_db = None

    def set_snapshot(self, spec0_db, spec1_db=None, ch0_db=None, ch1_db=None, sample_rate_hz: int | None = None):
        if sample_rate_hz is not None:
            self.sample_rate_hz = int(sample_rate_hz)
        self.spec0_db = spec0_db
        self.spec1_db = spec1_db
        self.ch0_db = ch0_db
        self.ch1_db = ch1_db
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

        gap = 10
        pad_t, pad_b = 24, 10
        bh = max(40, h - pad_t - pad_b)
        if self.tx_only:
            sx, sw = gap, max(60, w - 2 * gap)
            self._paint_spectrum(p, sx, pad_t, sw, bh)
        else:
            sw = max(60, (w - 3 * gap) // 2)
            self._paint_spectrum(p, gap, pad_t, sw, bh)
            self._paint_channel(p, gap * 2 + sw, pad_t, max(60, w - sw - 3 * gap), bh)

    def _paint_spectrum(self, p: QtGui.QPainter, x0: int, y0: int, bw: int, bh: int):
        p.fillRect(x0, y0, bw, bh, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(x0, y0, bw, bh)
        for db in (-20, -40, -60, -80):
            gy = int(y0 + (-db / 95.0) * bh)
            p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1, QtCore.Qt.DashLine))
            p.drawLine(x0, gy, x0 + bw, gy)
        occ_left = x0 + int(round(bw * (0.5 - 26.0 / 64.0)))
        occ_w = int(round(bw * (52.0 / 64.0)))
        p.fillRect(occ_left, y0 + 1, occ_w, bh - 2, QtGui.QColor(37, 99, 235, 20))

        if self.spec1_db is not None and len(self.spec1_db) > 0:
            xs1 = np.linspace(x0 + 2, x0 + bw - 2, len(self.spec1_db))
            ys1 = y0 + (-np.clip(self.spec1_db, -95.0, 0.0) / 95.0) * bh
            _draw_polyline(p, xs1, ys1, '#22c55e', 1.2)
        pk_str = ''
        if self.spec0_db is not None and len(self.spec0_db) > 0:
            xs0 = np.linspace(x0 + 2, x0 + bw - 2, len(self.spec0_db))
            ys0 = y0 + (-np.clip(self.spec0_db, -95.0, 0.0) / 95.0) * bh
            _draw_polyline(p, xs0, ys0, '#38bdf8' if not self.tx_only else '#22c55e', 1.5)
            pk_str = f' pk {float(np.max(self.spec0_db)):.1f} dBFS'

        fs_mhz = self.sample_rate_hz / 1e6
        tag = 'TX OFDM Spectrum' if self.tx_only else 'RX1A/RX2A Spectrum'
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.setFont(QtGui.QFont('monospace', 8, QtGui.QFont.Bold))
        p.drawText(x0 + 4, y0 - 6, f'{tag} (512-pt Hann ±{fs_mhz/2:.2f} MHz){pk_str}')

    def _paint_channel(self, p: QtGui.QPainter, x0: int, y0: int, bw: int, bh: int):
        p.fillRect(x0, y0, bw, bh, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(x0, y0, bw, bh)
        zero_y = int(y0 + (15.0 / 40.0) * bh)
        p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
        p.drawLine(x0, zero_y, x0 + bw, zero_y)
        p.drawLine(x0 + bw // 2, y0, x0 + bw // 2, y0 + bh)

        hdr = 'LTF Channel |H[k]| (-26..+26 SC, -25..+15 dB)'
        xs = [x0 + ((k + 26.0) / 52.0) * bw for k in phy.SUBCARRIERS]
        if self.ch1_db is not None and len(self.ch1_db) == 52:
            ys1 = [y0 + ((15.0 - max(-25.0, min(15.0, float(v)))) / 40.0) * bh for v in self.ch1_db]
            _draw_polyline(p, xs[:26], ys1[:26], '#22c55e', 1.5)
            _draw_polyline(p, xs[26:], ys1[26:], '#22c55e', 1.5)
        if self.ch0_db is not None and len(self.ch0_db) == 52:
            ys0 = [y0 + ((15.0 - max(-25.0, min(15.0, float(v)))) / 40.0) * bh for v in self.ch0_db]
            _draw_polyline(p, xs[:26], ys0[:26], '#38bdf8', 1.7)
            _draw_polyline(p, xs[26:], ys0[26:], '#38bdf8', 1.7)
            spread = float(np.max(self.ch0_db) - np.min(self.ch0_db))
            hdr += f' spread {spread:.1f} dB'
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.setFont(QtGui.QFont('monospace', 8, QtGui.QFont.Bold))
        p.drawText(x0 + 4, y0 - 6, hdr)


class MrcDiversityScopeWidget(QtWidgets.QWidget):
    """Dual-antenna RX1A/RX2A dBFS meters + rolling 1x2 MRC combining gain trend."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setMinimumHeight(200)
        self._rx0_dbfs = -120.0
        self._rx1_dbfs = -120.0
        self._rx0_rssi = '--'
        self._rx1_rssi = '--'
        self._rx0_gain = '--'
        self._rx1_gain = '--'
        self._mrc_series = []
        self._mode = 'mrc'

    def update_data(self, hw: dict, cal: dict | None, history: list[dict], mode: str):
        self._rx0_dbfs = float(hw.get('rx0_dbfs', -120.0))
        self._rx1_dbfs = float(hw.get('rx1_dbfs', -120.0))
        self._rx0_rssi = str(hw.get('rx0_rssi', '--'))
        self._rx1_rssi = str(hw.get('rx1_rssi', '--'))
        if cal:
            self._rx0_gain = f"{cal.get('rx0_gain_actual_db', '--')} dB"
            self._rx1_gain = f"{cal.get('rx1_gain_actual_db', '--')} dB"
        else:
            self._rx0_gain = str(hw.get('rx0_hw_gain', '--'))
            self._rx1_gain = str(hw.get('rx1_hw_gain', '--'))
        self._mrc_series = [float(pt.get('mrc_db', 0.0)) for pt in history]
        self._mode = str(mode)
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

        gap = 12
        left_w = max(180, int(w * 0.36))
        right_w = max(180, w - left_w - 3 * gap)
        pane_h = max(60, h - 38)
        top = 26

        lx, ly = gap, top
        p.fillRect(lx, ly, left_w, pane_h, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(lx, ly, left_w, pane_h)
        p.setFont(QtGui.QFont('monospace', 9, QtGui.QFont.Bold))
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.drawText(lx + 4, ly - 7, f'2R2T RX1A / RX2A ADC Level ({self._mode.upper()})')

        bar_area_h = max(30, pane_h - 46)
        bar_w = max(28, (left_w - 54) // 2)
        items = [
            ('RX1A ch0', self._rx0_dbfs, self._rx0_rssi, self._rx0_gain, '#38bdf8', lx + 18),
            ('RX2A ch1', self._rx1_dbfs, self._rx1_rssi, self._rx1_gain, '#22c55e', lx + 34 + bar_w),
        ]
        for label, dbfs, rssi, g_str, col, bx in items:
            by = ly + 10
            p.fillRect(bx, by, bar_w, bar_area_h, QtGui.QColor('#090d14'))
            p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1))
            p.drawRect(bx, by, bar_w, bar_area_h)
            frac = max(0.0, min(1.0, (dbfs + 90.0) / 90.0))
            fill_h = int(round(frac * (bar_area_h - 2)))
            if fill_h > 0:
                p.fillRect(bx + 1, by + bar_area_h - 1 - fill_h, bar_w - 2, fill_h, QtGui.QColor(col))
            p.setPen(QtGui.QColor('#f8fafc'))
            p.setFont(QtGui.QFont('monospace', 8, QtGui.QFont.Bold))
            p.drawText(bx, by + bar_area_h + 13, f'{label}: {dbfs:.1f}')
            p.setPen(QtGui.QColor('#94a3b8'))
            p.setFont(QtGui.QFont('monospace', 7))
            p.drawText(bx, by + bar_area_h + 26, f'G={g_str} R={rssi}')

        rx, ry = lx + left_w + gap, top
        p.fillRect(rx, ry, right_w, pane_h, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(rx, ry, right_w, pane_h)
        cur_mrc = self._mrc_series[-1] if self._mrc_series else 0.0
        p.setFont(QtGui.QFont('monospace', 9, QtGui.QFont.Bold))
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.drawText(rx + 4, ry - 7, f'1x2 MRC Diversity Gain Trend (Latest +{cur_mrc:.2f} dB)')

        y_max = max(6.0, max(self._mrc_series) * 1.15) if self._mrc_series else 6.0
        for ref_db in (0.0, 3.0):
            yy = ry + pane_h - 8 - (ref_db / y_max) * (pane_h - 16)
            p.setPen(QtGui.QPen(QtGui.QColor('#334155'), 1, QtCore.Qt.DashLine))
            p.drawLine(rx, int(yy), rx + right_w, int(yy))
        if len(self._mrc_series) >= 2:
            xs = np.linspace(rx + 6, rx + right_w - 6, len(self._mrc_series))
            ys = [ry + pane_h - 8 - max(0.0, min(1.0, v / y_max)) * (pane_h - 16) for v in self._mrc_series]
            _draw_polyline(p, xs, ys, '#38bdf8', 2.0)


class DualTraceChartWidget(QtWidgets.QWidget):
    """Reusable QPainter dual-trace rolling trend scope."""

    def __init__(self, title: str, lbl1: str, col1: str, lbl2: str, col2: str, unit1: str, unit2: str, parent=None):
        super().__init__(parent)
        self.setMinimumHeight(175)
        self.title = title
        self.lbl1, self.col1, self.unit1 = lbl1, col1, unit1
        self.lbl2, self.col2, self.unit2 = lbl2, col2, unit2
        self._s1 = []
        self._s2 = []

    def set_series(self, s1: list[float], s2: list[float]):
        self._s1 = list(s1)
        self._s2 = list(s2)
        self.update()

    def paintEvent(self, _ev):
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.Antialiasing)
        w, h = self.width(), self.height()
        p.fillRect(0, 0, w, h, QtGui.QColor('#0b1018'))

        pad_x, pad_t, pad_b = 10, 26, 10
        bw, bh = max(40, w - 2 * pad_x), max(40, h - pad_t - pad_b)
        p.fillRect(pad_x, pad_t, bw, bh, QtGui.QColor('#111824'))
        p.setPen(QtGui.QPen(QtGui.QColor('#1e293b'), 1))
        p.drawRect(pad_x, pad_t, bw, bh)

        v1 = self._s1[-1] if self._s1 else 0.0
        v2 = self._s2[-1] if self._s2 else 0.0
        p.setFont(QtGui.QFont('monospace', 9, QtGui.QFont.Bold))
        p.setPen(QtGui.QColor('#e2e8f0'))
        p.drawText(
            pad_x + 4, pad_t - 7,
            f'{self.title}  |  {self.lbl1}: {v1:.2f} {self.unit1}  |  {self.lbl2}: {v2:.2f} {self.unit2}',
        )

        for series, col in ((self._s1, self.col1), (self._s2, self.col2)):
            if len(series) < 2:
                continue
            lo, hi = min(series), max(series)
            span = max(1e-3, hi - lo)
            if hi == lo:
                lo -= 1.0
                span = 2.0
            xs = np.linspace(pad_x + 6, pad_x + bw - 6, len(series))
            ys = [pad_t + bh - 10 - ((v - lo) / span) * (bh - 20) for v in series]
            _draw_polyline(p, xs, ys, col, 1.8)


class LongRangeStageWindow(QtWidgets.QMainWindow):
    """8-Stage PyQt5 DSP & FPGA Inspector Window with Live C1..C4 Constellations & I/Q Scopes."""

    def __init__(
        self,
        eng,
        duration: float | None = None,
        quiet: bool = False,
        engine_factory=None,
        autostart: bool = True,
        format_cli_status=None,
        startup_banner=None,
    ):
        super().__init__()
        self.engine = eng
        self.engine.capture_iq = True
        self.duration = float(duration) if (duration is not None and duration > 0) else None
        self.quiet = bool(quiet)
        self.engine_factory = engine_factory
        self._format_cli_status = format_cli_status
        self._startup_banner = startup_banner

        self._tx_atten = float(eng.tx_atten_db)
        self._rx_gain = float(eng.rx_gain_db)
        self._mimo_mode = str(eng.mimo_mode)
        self._polar_cfr = bool(eng.polar_cfr)
        self._rx0_fade_db = float(eng.rx0_fade_db)
        self._closing = False

        self._state_lock = threading.Lock()
        self._phase = 'idle'
        self._err = None
        self._close_at = None
        self._banner_logged = False
        self._err_logged = False
        self._last_log_ts = 0.0
        self._last_shown_idx = -1
        self._last_locked_rx_snap = None
        self._lifecycle_thread = None

        self.setWindowTitle(
            f"PlutoSky 1 km Long-Range OFDM Video [{eng.role.upper()}] "
            f"({eng.codec.upper()} | {eng.sample_rate/1e6:.1f} MSPS | {eng.mimo_mode.upper()})"
        )
        self.resize(1420, 860)
        self.setStyleSheet('QMainWindow { background:#090d14; color:#e2e8f0; }')
        self._build_ui()

        self._timer = QtCore.QTimer(self)
        self._timer.timeout.connect(self._refresh)
        self._timer.start(40)

        if autostart:
            self._start_active_engine()

    def _build_ui(self):
        central = QtWidgets.QWidget()
        self.setCentralWidget(central)
        root = QtWidgets.QVBoxLayout(central)
        root.setContentsMargins(8, 8, 8, 8)
        root.setSpacing(6)

        # Row 0: Persistent Start/Stop + State + Live RF Controls + Link Summary
        top_bar = QtWidgets.QHBoxLayout()
        top_bar.setSpacing(8)

        self.start_btn = QtWidgets.QPushButton('Start')
        self.start_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self.start_btn.setStyleSheet(
            'QPushButton { background:#15803d; color:#f0fdf4; border:1px solid #22c55e; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#16a34a; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self.start_btn.clicked.connect(self._on_start_clicked)
        top_bar.addWidget(self.start_btn)

        self.stop_btn = QtWidgets.QPushButton('Stop')
        self.stop_btn.setCursor(QtCore.Qt.PointingHandCursor)
        self.stop_btn.setStyleSheet(
            'QPushButton { background:#b91c1c; color:#fef2f2; border:1px solid #ef4444; '
            'border-radius:5px; padding:5px 12px; font-weight:700; font-size:12px; }'
            'QPushButton:hover:enabled { background:#dc2626; }'
            'QPushButton:disabled { background:#1e293b; color:#64748b; border-color:#334155; }'
        )
        self.stop_btn.clicked.connect(self._on_stop_clicked)
        top_bar.addWidget(self.stop_btn)

        self.state_badge = QtWidgets.QLabel('IDLE')
        top_bar.addWidget(self.state_badge)
        self._set_badge('IDLE', 'idle')

        self.atten_slider = None
        self.atten_val_lbl = None
        self.cfr_chk = None
        if self.engine.role in ('both', 'tx'):
            lbl = QtWidgets.QLabel('TX Atten:')
            lbl.setStyleSheet('font-weight:600; font-size:11px;')
            top_bar.addWidget(lbl)
            self.atten_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
            self.atten_slider.setRange(0, 80)
            self.atten_slider.setValue(int(round(self._tx_atten)))
            self.atten_slider.setFixedWidth(110)
            self.atten_val_lbl = QtWidgets.QLabel(f'{self._tx_atten:.0f} dB')
            self.atten_val_lbl.setStyleSheet('font-family:monospace; font-weight:700; min-width:42px;')
            self.atten_slider.valueChanged.connect(self._on_atten_changed)
            top_bar.addWidget(self.atten_slider)
            top_bar.addWidget(self.atten_val_lbl)

            self.cfr_chk = QtWidgets.QCheckBox('Polar CFR')
            self.cfr_chk.setChecked(self._polar_cfr)
            self.cfr_chk.toggled.connect(self._on_cfr_toggled)
            top_bar.addWidget(self.cfr_chk)

        self.gain_slider = None
        self.gain_val_lbl = None
        self.mrc_chk = None
        if self.engine.role in ('both', 'rx'):
            lbl = QtWidgets.QLabel('RX Gain:')
            lbl.setStyleSheet('font-weight:600; font-size:11px;')
            top_bar.addWidget(lbl)
            self.gain_slider = QtWidgets.QSlider(QtCore.Qt.Horizontal)
            self.gain_slider.setRange(0, 71)
            self.gain_slider.setValue(int(round(self._rx_gain)))
            self.gain_slider.setFixedWidth(110)
            self.gain_val_lbl = QtWidgets.QLabel(f'{self._rx_gain:.0f} dB')
            self.gain_val_lbl.setStyleSheet('font-family:monospace; font-weight:700; min-width:42px;')
            self.gain_slider.valueChanged.connect(self._on_rx_gain_changed)
            top_bar.addWidget(self.gain_slider)
            top_bar.addWidget(self.gain_val_lbl)

            self.mrc_chk = QtWidgets.QCheckBox('1x2 MRC')
            self.mrc_chk.setChecked(self._mimo_mode == 'mrc')
            self.mrc_chk.toggled.connect(self._on_mrc_toggled)
            top_bar.addWidget(self.mrc_chk)

        self.rf_summary_lbl = QtWidgets.QLabel(
            f"{self.engine.tx_ip} -> {self.engine.rx_ip} | "
            f"{self.engine.freq_hz/1e9:.3f} GHz | {self.engine.sample_rate/1e6:.1f} MSPS | "
            f"{self.engine.codec.upper()} + GF(256)"
        )
        self.rf_summary_lbl.setStyleSheet('color:#94a3b8; font-family:monospace; font-size:11px;')
        top_bar.addWidget(self.rf_summary_lbl, 1)
        root.addLayout(top_bar)

        # Row 1: 8-Stage Pipeline Ribbon
        self.ribbon = PipelineRibbon([
            ('S1', 'Video Codec', 3),
            ('S2', 'OLRV Framing', 3),
            ('S3', 'TX I/Q & CFR', 4),
            ('S4', 'RX I/Q & Spec', 2),
            ('S5', '2R2T 1x2 MRC', 5),
            ('S6', 'Constellations', 1),
            ('S7', 'GF(256) Reasm', 6),
            ('S8', '720p Video Out', 0),
        ])
        root.addWidget(self.ribbon)

        # Row 2: 7 Inspector Tabs
        self.tabs = QtWidgets.QTabWidget()
        self.tabs.setStyleSheet(
            'QTabWidget::pane { border:1px solid #1e293b; background:#0b1018; border-radius:6px; }'
            'QTabBar::tab { background:#111827; color:#94a3b8; padding:6px 10px; border:1px solid #1e293b; margin-right:2px; font-size:11px; }'
            'QTabBar::tab:selected { background:#1e293b; color:#f8fafc; font-weight:700; }'
        )
        self.ribbon.stage_clicked.connect(self.tabs.setCurrentIndex)
        root.addWidget(self.tabs, 1)

        # --- Tab 0: Live 720p video + Mini Constellation & I/Q Dock + Overview ---
        tab0 = QtWidgets.QWidget()
        t0 = QtWidgets.QVBoxLayout(tab0)
        t0.setSpacing(6)
        t0_upper = QtWidgets.QHBoxLayout()
        t0_upper.setSpacing(8)
        init_msg = (
            f"Starting {self.engine.role.upper()} TX hardware & source preview (~5-10s)..."
            if self.engine.role == 'tx'
            else f"Starting {self.engine.role.upper()} 1 km OFDM hardware link (~5-12s)..."
        )
        self.video_w = VideoCanvasWidget(init_msg)
        t0_upper.addWidget(self.video_w, 3)

        mini_dock = QtWidgets.QWidget()
        mini_dock.setMinimumWidth(310)
        mini_v = QtWidgets.QVBoxLayout(mini_dock)
        mini_v.setContentsMargins(0, 0, 0, 0)
        mini_v.setSpacing(6)
        home_c_title = 'TX Post-CFR Constellation' if self.engine.role == 'tx' else 'C4: Live Post-MRC Constellation'
        home_iq_title = 'TX Baseband I/Q' if self.engine.role == 'tx' else 'Live RX1A I/Q Burst'
        self.home_const = ConstellationScopeWidget(home_c_title, rate_mbps=self.engine.rate_mbps, show_ideal=True)
        self.home_iq = IqWaveformScopeWidget(home_iq_title)
        mini_v.addWidget(self.home_const, 1)
        mini_v.addWidget(self.home_iq, 1)
        t0_upper.addWidget(mini_dock, 1)
        t0.addLayout(t0_upper, 1)

        ov_row = QtWidgets.QHBoxLayout()
        self.ov_s12 = StageCard('S1-S2 · Codec & OLRV', ['Codec / Bitrate', 'PHY Rate / CP', 'TX Blocks / Pkts'])
        self.ov_s34 = StageCard('S3-S4 · FPGA TX & RF', ['TX Atten / Power', 'Polar CORDIC CFR', 'FPGA TX Done'])
        self.ov_s56 = StageCard('S5-S6 · 1x2 MRC & PHY', ['Diversity Mode', '1x2 MRC / EVM', 'CFO / SFO Est'])
        self.ov_s78 = StageCard('S7-S8 · GF(256) & Video', ['Blocks OK / FEC Rec', 'Dropped / CRC Err', 'Video FPS / Goodput'])
        for c in (self.ov_s12, self.ov_s34, self.ov_s56, self.ov_s78):
            ov_row.addWidget(c, 1)
        t0.addLayout(ov_row)
        self.tabs.addTab(tab0, 'Live 720p video && overview')

        # --- Tab 1: Stage C1-C4 RX PHY Constellations ---
        tab1_c = QtWidgets.QWidget()
        t1c = QtWidgets.QVBoxLayout(tab1_c)
        t1c.setSpacing(6)
        c_grid = QtWidgets.QGridLayout()
        c_grid.setSpacing(6)
        self.c1_const = ConstellationScopeWidget('C1: Raw AD9361 I/Q (RX1A+RX2A)', rate_mbps=self.engine.rate_mbps, show_ideal=False, dual_raw=True)
        self.c2_const = ConstellationScopeWidget('C2: Post-64-FFT Un-Equalized Y0[k]', rate_mbps=self.engine.rate_mbps, show_ideal=False)
        self.c3_const = ConstellationScopeWidget('C3: SISO Ch0 LTF Equalized (No MRC)', rate_mbps=self.engine.rate_mbps, show_ideal=True)
        self.c4_const = ConstellationScopeWidget('C4: Post-1x2 MRC + Pilot CPE/SFO', rate_mbps=self.engine.rate_mbps, show_ideal=True)
        c_grid.addWidget(self.c1_const, 0, 0)
        c_grid.addWidget(self.c2_const, 0, 1)
        c_grid.addWidget(self.c3_const, 1, 0)
        c_grid.addWidget(self.c4_const, 1, 1)
        c_grid.setRowStretch(0, 1)
        c_grid.setRowStretch(1, 1)
        t1c.addLayout(c_grid, 1)

        c_cards = QtWidgets.QHBoxLayout()
        self.c12_card = StageCard('Stage C1-C2 · 2R2T Burst & LTF Channel', ['Burst Lock / T1', 'RX1A / RX2A dBFS', 'Peak LSB (I, Q)', 'LTF Channel Spread'])
        self.c34_card = StageCard('Stage C3-C4 · Post-MRC Constellation Quality', ['Modulation / Rate', 'EVM (%)', 'Est. SNR (dB)', 'Diversity Mode'], with_bar=True)
        c_cards.addWidget(self.c12_card, 1)
        c_cards.addWidget(self.c34_card, 1)
        t1c.addLayout(c_cards)
        self.tabs.addTab(tab1_c, 'Stage C1-C4: Constellations')

        # --- Tab 2: Stage RF Baseband I/Q & Spectrum ---
        tab2_iq = QtWidgets.QWidget()
        t2iq = QtWidgets.QVBoxLayout(tab2_iq)
        t2iq.setSpacing(6)
        iq_bar = QtWidgets.QHBoxLayout()
        iq_bar.setSpacing(10)
        sc_lbl = QtWidgets.QLabel('I/Q Scope:')
        sc_lbl.setStyleSheet('font-weight:700; font-size:11px;')
        iq_bar.addWidget(sc_lbl)

        self.iq_nsamps_cb = QtWidgets.QComboBox()
        for n in (128, 256, 512, 2048):
            us = n / max(1, self.engine.sample_rate) * 1e6
            self.iq_nsamps_cb.addItem(f'{n} samples ({us:.0f} us)', n)
        self.iq_nsamps_cb.setCurrentIndex(2)
        iq_bar.addWidget(self.iq_nsamps_cb)

        self.iq_chan_cb = QtWidgets.QComboBox()
        self.iq_chan_cb.addItem('RX1A (ch0)', 'rx0')
        self.iq_chan_cb.addItem('RX2A (ch1)', 'rx1')
        self.iq_chan_cb.addItem('TX Baseband', 'tx')
        if self.engine.role == 'tx':
            self.iq_chan_cb.setCurrentIndex(2)
        iq_bar.addWidget(self.iq_chan_cb)

        self.iq_trig_chk = QtWidgets.QCheckBox('Auto Trigger (STF/LTS)')
        self.iq_trig_chk.setChecked(True)
        iq_bar.addWidget(self.iq_trig_chk)

        self.iq_scale_chk = QtWidgets.QCheckBox('Autoscale Y')
        self.iq_scale_chk.setChecked(True)
        iq_bar.addWidget(self.iq_scale_chk)
        iq_bar.addStretch(1)
        t2iq.addLayout(iq_bar)

        self.rf_iq_scope = IqWaveformScopeWidget('Baseband I/Q Time-Domain Waveform')
        self.rf_spec_ch = SpectrumAndChannelWidget(self.engine.sample_rate, tx_only=False)
        t2iq.addWidget(self.rf_iq_scope, 1)
        t2iq.addWidget(self.rf_spec_ch, 1)
        self.adc_card = StageCard(
            'ADC Dynamic Range & Headroom (12-bit AD9361)',
            ['Peak LSB (I, Q)', 'RMS RX1A / RX2A', 'DC Offset (I, Q)', 'Clipped % / PAPR', 'Sample Rate / RF BW'],
            with_bar=True,
        )
        t2iq.addWidget(self.adc_card)
        self.tabs.addTab(tab2_iq, 'Stage RF: Baseband I/Q && spectrum')

        # --- Tab 3: Stage S1-S2 Codec & OLRV GF(256) Framing ---
        tab3_s12 = QtWidgets.QWidget()
        t1 = QtWidgets.QVBoxLayout(tab3_s12)
        t1.setSpacing(8)
        self.pkt_anatomy = OlrvPacketAnatomyWidget()
        t1.addWidget(self.pkt_anatomy)
        t1_cards = QtWidgets.QHBoxLayout()
        self.s1_card = StageCard(
            'Stage S1 · Low-Latency MPEG-TS Encoder',
            ['Codec / Profile', 'Target Resolution', 'Target Bitrate', 'Actual TX Rate', 'Live Output FPS'],
            with_bar=True,
        )
        self.s2_card = StageCard(
            'Stage S2 · OLRV 1,128 B Slicer & UDP Pacing',
            ['Session / Block #', 'Chunk Size / PSDU', 'Packets Sent', 'Air Time / Pacing Gap', 'Wire Overhead'],
            with_bar=True,
        )
        self.s2_fec_card = StageCard(
            'Stage S2 · GF(256) Cauchy MDS Budget',
            ['RS Scheme (K, M)', 'Tolerable Erasures', 'Effective PHY Rate', 'PHY Utilization', 'RX FEC Recoveries'],
            with_bar=True,
        )
        for c in (self.s1_card, self.s2_card, self.s2_fec_card):
            t1_cards.addWidget(c, 1)
        t1.addLayout(t1_cards)
        self.throughput_chart = DualTraceChartWidget(
            'Goodput & Video FPS Trend', 'Goodput', '#22c55e', 'Live FPS', '#38bdf8', 'kbps', 'fps'
        )
        t1.addWidget(self.throughput_chart, 1)
        self.tabs.addTab(tab3_s12, 'Stage S1-S2: Codec && OLRV GF(256)')

        # --- Tab 4: Stage S3 FPGA TX, Polar CFR & TX I/Q ---
        tab4_tx = QtWidgets.QWidget()
        t4x = QtWidgets.QVBoxLayout(tab4_tx)
        t4x.setSpacing(8)
        tx_scopes_row = QtWidgets.QHBoxLayout()
        tx_scopes_row.setSpacing(6)
        self.tx_iq_scope = IqWaveformScopeWidget('TX Baseband I/Q + Polar CFR Rails')
        self.tx_const_scope = ConstellationScopeWidget('TX Post-CFR Constellation', rate_mbps=self.engine.rate_mbps, show_ideal=True)
        self.tx_spec_scope = SpectrumAndChannelWidget(self.engine.sample_rate, tx_only=True)
        tx_scopes_row.addWidget(self.tx_iq_scope, 2)
        tx_scopes_row.addWidget(self.tx_const_scope, 1)
        tx_scopes_row.addWidget(self.tx_spec_scope, 2)
        t4x.addLayout(tx_scopes_row, 1)

        t2_cards = QtWidgets.QHBoxLayout()
        self.s3_mod_card = StageCard(
            'Stage S3 · FPGA ofdm_trx_siso (@0x90)',
            ['Version / IP', 'OFDM_TX_CTRL / ENSM', 'TX Packets Done', 'TX Sample Count', 'FIFO / Busy Flags'],
        )
        self.s3_cfr_card = StageCard(
            'Stage S3 · Polar CORDIC CFR (@0x0C / 0x10)',
            ['DFE CTRL / Threshold', 'CFR Mode / PAPR', 'TX Peak (I, Q)', 'CFR Clip Count', 'TX Avg Power'],
            with_bar=True,
        )
        self.s4_rf_card = StageCard(
            'Stage S4 · AD9361 RF & Narrowband Budget',
            ['Center Freq / Rate', 'AD9361 TX Atten', 'BW Sensitivity Gain', 'CP Guard / Multipath', 'TX Daemon UDP'],
            with_bar=True,
        )
        for c in (self.s3_mod_card, self.s3_cfr_card, self.s4_rf_card):
            t2_cards.addWidget(c, 1)
        t4x.addLayout(t2_cards)
        self.tabs.addTab(tab4_tx, 'Stage S3: FPGA TX && Polar CFR')

        # --- Tab 5: Stage S5-S6 2R2T 1x2 MRC & OFDM PHY Sync ---
        tab5_mimo = QtWidgets.QWidget()
        t3 = QtWidgets.QVBoxLayout(tab5_mimo)
        t3.setSpacing(8)
        self.mrc_scope = MrcDiversityScopeWidget()
        t3.addWidget(self.mrc_scope, 1)
        self.cfo_sfo_chart = DualTraceChartWidget(
            'Hardware Carrier & Timing Tracking', 'CFO', '#f59e0b', 'SFO', '#38bdf8', 'kHz', 'ppm'
        )
        t3.addWidget(self.cfo_sfo_chart, 1)
        t3_cards = QtWidgets.QHBoxLayout()
        self.s5_card = StageCard(
            'Stage S5 · 2R2T Noise-Whitened 1x2 MRC (@0xA0)',
            ['RX IP / Version', 'MIMO_CTRL / Mode', 'RX1A / RX2A Gain', 'Idle Noise Imbalance', 'MRC Gain / Ch1 H Pwr'],
            with_bar=True,
        )
        self.s6_sync_card = StageCard(
            'Stage S6 · STF / LTS & CORDIC Sync (@0x50)',
            ['OFDM_CTRL / STATUS', 'STF / LTS Counts', 'Last LTS Score', 'CORDIC CFO Estimate', 'RX Peak / DC Offset'],
        )
        self.s6_dec_card = StageCard(
            'Stage S6 · 100 MHz HW Viterbi & SFO (@0x74)',
            ['L-SIG / Last Sig', 'FCS OK / Bad Cnt', 'RF PER (%)', 'Type-II SFO Rate', 'Total / Net CP Slips'],
            with_bar=True,
        )
        for c in (self.s5_card, self.s6_sync_card, self.s6_dec_card):
            t3_cards.addWidget(c, 1)
        t3.addLayout(t3_cards)
        self.tabs.addTab(tab5_mimo, 'Stage S5-S6: 2R2T MRC && OFDM PHY')

        # --- Tab 6: Stage S7 GF(256) Reassembler & FPGA CSR Controls ---
        tab6_fec = QtWidgets.QWidget()
        t4 = QtWidgets.QVBoxLayout(tab6_fec)
        t4.setSpacing(8)
        self.fec_grid = OlrvFecChunkGrid()
        t4.addWidget(self.fec_grid)

        t4_cards = QtWidgets.QHBoxLayout()
        self.s7_rx_card = StageCard(
            'Stage S7 · TCP Stream & OLRV Ingress',
            ['RX TCP Endpoint', 'PSDU Packets RX', 'Data / FEC Chunks RX', 'TS Bytes Reassembled', 'Delivered Goodput'],
        )
        self.s7_fec_card = StageCard(
            'Stage S7 · Block Completion & Erasure Stats',
            ['Blocks Completed', 'Direct (0 Erasure)', 'FEC Recovered Blks', 'Chunks Reconstructed', 'Dropped / CRC Err'],
            with_bar=True,
        )
        t4_cards.addWidget(self.s7_rx_card, 1)
        t4_cards.addWidget(self.s7_fec_card, 1)
        t4.addLayout(t4_cards)

        self.blocks_tbl = QtWidgets.QTableWidget(0, 7)
        self.blocks_tbl.setHorizontalHeaderLabels([
            'Block #', 'Data RX', 'Parity Used', 'TS Bytes', 'Inter-Block (ms)', 'Status', 'Time'
        ])
        self.blocks_tbl.horizontalHeader().setSectionResizeMode(QtWidgets.QHeaderView.Stretch)
        self.blocks_tbl.setEditTriggers(QtWidgets.QAbstractItemView.NoEditTriggers)
        self.blocks_tbl.setSelectionMode(QtWidgets.QAbstractItemView.NoSelection)
        self.blocks_tbl.verticalHeader().setVisible(False)
        self.blocks_tbl.setMinimumHeight(165)
        self.blocks_tbl.setStyleSheet(
            'QTableWidget { background:#0f172a; color:#e2e8f0; gridline-color:#1e293b; font-family:monospace; font-size:11px; }'
            'QHeaderView::section { background:#1e293b; color:#93c5fd; font-weight:700; border:1px solid #334155; padding:3px; }'
        )
        t4.addWidget(self.blocks_tbl, 1)

        csr_box = QtWidgets.QGroupBox('FPGA Hardware Quick Controls')
        csr_box.setStyleSheet(
            'QGroupBox { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:8px; padding-top:8px; font-weight:600; font-size:12px; }'
            'QGroupBox::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        csr_row = QtWidgets.QHBoxLayout(csr_box)
        btn_style = (
            'QPushButton { background:#1e293b; color:#f8fafc; border:1px solid #475569; '
            'border-radius:5px; padding:5px 10px; font-size:11px; font-weight:600; }'
            'QPushButton:hover:enabled { background:#334155; }'
            'QPushButton:checked { background:#7c2d12; border-color:#f97316; color:#ffedd5; }'
            'QPushButton:disabled { background:#0f172a; color:#475569; border-color:#1e293b; }'
        )
        self.csr_btns = []
        self.fade_btn = QtWidgets.QPushButton('Emulate RX1A 55dB Deep Fade')
        self.fade_btn.setCheckable(True)
        self.fade_btn.setChecked(self._rx0_fade_db > 0.0)
        specs = [
            ('Clear FPGA Stats (0x18)', self._on_clear_stats, self.engine.role in ('both', 'rx', 'tx')),
            ('1x2 MRC (0x05)', lambda: self._set_mimo('mrc'), self.engine.role in ('both', 'rx')),
            ('SISO Ch0 (0x04)', lambda: self._set_mimo('siso'), self.engine.role in ('both', 'rx')),
            ('Polar CFR ON (0x289)', lambda: self._set_cfr(True), self.engine.role in ('both', 'tx')),
            ('Polar CFR Bypass (0x83)', lambda: self._set_cfr(False), self.engine.role in ('both', 'tx')),
        ]
        for label, cb, allowed in specs:
            b = QtWidgets.QPushButton(label)
            b.setStyleSheet(btn_style)
            b.setEnabled(allowed)
            b.clicked.connect(cb)
            csr_row.addWidget(b)
            if allowed:
                self.csr_btns.append(b)
        self.fade_btn.setStyleSheet(btn_style)
        self.fade_btn.setEnabled(self.engine.role in ('both', 'rx'))
        self.fade_btn.toggled.connect(self._on_fade_toggled)
        csr_row.addWidget(self.fade_btn)
        if self.engine.role in ('both', 'rx'):
            self.csr_btns.append(self.fade_btn)
        t4.addWidget(csr_box)
        self.tabs.addTab(tab6_fec, 'Stage S7: GF(256) Reasm && FPGA CSR')

    def _set_badge(self, text: str, state: str = 'idle'):
        bg, border, fg = _STATE_STYLES.get(state, _STATE_STYLES['idle'])
        self.state_badge.setText(text)
        self.state_badge.setStyleSheet(
            f'background:{bg}; color:{fg}; border:1px solid {border}; '
            f'border-radius:5px; padding:4px 9px; font-family:monospace; font-weight:700; font-size:11px;'
        )

    def _run_hw_async(self, fn, *args):
        eng = self.engine
        if eng is None or eng.hw is None:
            return
        threading.Thread(target=lambda: self._safe_hw_call(fn, *args), daemon=True).start()

    @staticmethod
    def _safe_hw_call(fn, *args):
        try:
            fn(*args)
        except Exception as exc:
            sys.stderr.write(f'[GUI HW CTRL] {exc}\n')
            sys.stderr.flush()

    def _on_atten_changed(self, val: int):
        self._tx_atten = float(val)
        if self.atten_val_lbl is not None:
            self.atten_val_lbl.setText(f'{val} dB')
        if self.engine is not None:
            self.engine.tx_atten_db = self._tx_atten
            if self.engine.hw is not None:
                self._run_hw_async(self.engine.hw.set_tx_atten, self._tx_atten)

    def _on_rx_gain_changed(self, val: int):
        self._rx_gain = float(val)
        if self.gain_val_lbl is not None:
            self.gain_val_lbl.setText(f'{val} dB')
        if self.engine is not None:
            self.engine.rx_gain_db = self._rx_gain
            if self.engine.hw is not None:
                self._run_hw_async(self.engine.hw.set_rx_gain, self._rx_gain)

    def _set_mimo(self, mode: str):
        self._mimo_mode = mode
        if self.mrc_chk is not None:
            self.mrc_chk.blockSignals(True)
            self.mrc_chk.setChecked(mode == 'mrc')
            self.mrc_chk.blockSignals(False)
        if self.engine is not None:
            self.engine.mimo_mode = mode
            if self.engine.hw is not None:
                self._run_hw_async(self.engine.hw.set_mimo_mode, mode)

    def _on_mrc_toggled(self, checked: bool):
        self._set_mimo('mrc' if checked else 'siso')

    def _set_cfr(self, enabled: bool):
        self._polar_cfr = bool(enabled)
        if self.cfr_chk is not None:
            self.cfr_chk.blockSignals(True)
            self.cfr_chk.setChecked(self._polar_cfr)
            self.cfr_chk.blockSignals(False)
        if self.engine is not None:
            self.engine.polar_cfr = self._polar_cfr
            if self.engine.hw is not None:
                self._run_hw_async(self.engine.hw.set_polar_cfr, self._polar_cfr)

    def _on_cfr_toggled(self, checked: bool):
        self._set_cfr(checked)

    def _on_clear_stats(self):
        if self.engine is not None and self.engine.hw is not None:
            self._run_hw_async(self.engine.hw.clear_fpga_stats)

    def _on_fade_toggled(self, checked: bool):
        self._rx0_fade_db = 55.0 if checked else 0.0
        if self.engine is not None:
            self.engine.rx0_fade_db = self._rx0_fade_db
            if self.engine.hw is not None:
                self._run_hw_async(self.engine.hw.set_rx0_fade, self._rx0_fade_db)

    def _start_active_engine(self):
        with self._state_lock:
            if self._phase in ('starting', 'running', 'stopping'):
                return
            self._phase = 'starting'
            self._err = None
            self._close_at = None
            self._banner_logged = False
            self._err_logged = False
            self._last_shown_idx = -1
            self._last_locked_rx_snap = None
        self.start_btn.setEnabled(False)
        self.stop_btn.setEnabled(True)
        self._set_badge('STARTING...', 'run')
        self.video_w.clear_frame()
        self.video_w.set_status_message(
            f"Starting {self.engine.role.upper()} link ({self.engine.tx_ip} -> {self.engine.rx_ip}, "
            f"{self.engine.sample_rate/1e6:.1f} MSPS, {self.engine.freq_hz/1e6:.1f} MHz)..."
        )

        eng_target = self.engine
        dur = self.duration

        def _bg_start():
            try:
                eng_target.start()
                now = time.monotonic()
                with self._state_lock:
                    if eng_target is self.engine and self._phase == 'starting':
                        self._phase = 'running'
                        if dur is not None and dur > 0:
                            self._close_at = now + dur
            except Exception as exc:
                with self._state_lock:
                    if eng_target is self.engine:
                        self._phase = 'error'
                        self._err = f'{type(exc).__name__}: {exc}'
                        if dur is not None and dur > 0:
                            self._close_at = time.monotonic() + 1.0

        self._lifecycle_thread = threading.Thread(target=_bg_start, name='lr-ui-start', daemon=True)
        self._lifecycle_thread.start()

    def _on_start_clicked(self):
        with self._state_lock:
            phase = self._phase
        if phase not in ('idle', 'stopped', 'error') or self.engine_factory is None:
            return
        self.engine = self.engine_factory(
            tx_atten_db=self._tx_atten,
            rx_gain_db=self._rx_gain,
            mimo_mode=self._mimo_mode,
            polar_cfr=self._polar_cfr,
            rx0_fade_db=self._rx0_fade_db,
        )
        self.engine.capture_iq = True
        self._start_active_engine()

    def _on_stop_clicked(self):
        with self._state_lock:
            if self._phase not in ('starting', 'running'):
                return
            self._phase = 'stopping'
        self.start_btn.setEnabled(False)
        self.stop_btn.setEnabled(False)
        self._set_badge('STOPPING...', 'warn')
        eng_target = self.engine
        prev_thread = self._lifecycle_thread

        def _bg_stop():
            eng_target.stop_ev.set()
            if prev_thread is not None and prev_thread.is_alive():
                prev_thread.join(timeout=8.0)
            try:
                eng_target.stop()
            except Exception:
                pass
            with self._state_lock:
                if eng_target is self.engine and self._phase == 'stopping':
                    self._phase = 'stopped'

        self._lifecycle_thread = threading.Thread(target=_bg_stop, name='lr-ui-stop', daemon=True)
        self._lifecycle_thread.start()

    def _refresh(self):
        eng = self.engine
        if eng is not None and eng.stop_ev.is_set() and self._phase in ('starting', 'running'):
            if self.duration is not None or self._closing:
                self.close()
                return

        now = time.monotonic()
        with self._state_lock:
            phase = self._phase
            err = self._err
            close_at = self._close_at
            banner_logged = self._banner_logged
            err_logged = self._err_logged
            last_log_ts = self._last_log_ts
            last_idx = self._last_shown_idx

        if close_at is not None and now >= close_at:
            self.close()
            return

        if phase == 'starting':
            return

        if phase == 'error':
            self._set_badge('ERROR', 'err')
            self.start_btn.setEnabled(self.engine_factory is not None)
            self.stop_btn.setEnabled(False)
            self.video_w.set_status_message(f'Hardware startup failed:\n{err}', is_error=True)
            if not err_logged:
                with self._state_lock:
                    self._err_logged = True
                if not self.quiet:
                    sys.stderr.write(f'[GUI ERROR] {err}\n')
                    sys.stderr.flush()
            return

        if phase == 'stopped':
            self._set_badge('STOPPED', 'idle')
            self.start_btn.setEnabled(self.engine_factory is not None)
            self.stop_btn.setEnabled(False)
        elif phase == 'running':
            self._set_badge('RUNNING', 'ok')
            self.start_btn.setEnabled(False)
            self.stop_btn.setEnabled(True)
            if not banner_logged:
                with self._state_lock:
                    self._banner_logged = True
                if not self.quiet and self._startup_banner is not None:
                    sys.stderr.write(self._startup_banner(eng) + '\n')
                    sys.stderr.flush()

        # Video frame update
        with eng.decoder._frame_lock:
            idx = eng.decoder.frames_decoded
            rgb = eng.decoder.last_rgb if idx != last_idx else None
        if rgb is not None:
            with self._state_lock:
                self._last_shown_idx = idx
            tag = 'TX PREVIEW 720p' if eng.role == 'tx' else 'RX LIVE 720p'
            self.video_w.set_frame(
                rgb, eng.width, eng.height,
                overlay=f"{tag} | #{idx} | {eng.decoder.fps_estimate():.1f} fps | {eng.codec.upper()}",
            )
        elif phase == 'running' and idx == 0:
            if eng.role == 'tx':
                self.video_w.set_status_message(f"Encoding {eng.codec.upper()} 720p preview & streaming to {eng.tx_ip}...")
            else:
                self.video_w.set_status_message(
                    f"Waiting for 1 km OFDM video stream from TX ({eng.freq_hz/1e6:.1f} MHz, "
                    f"{eng.sample_rate/1e6:.1f} MSPS)..."
                )

        m = eng.snapshot_metrics()
        asm = eng.assembler.get_stage_snapshot()
        hw = m.get('hw_live', {})
        lm = m['link_metrics']
        hist = eng.record_history_point(min_interval_s=0.40) if phase == 'running' else eng.record_history_point(min_interval_s=999.0)
        cal = m.get('rx_gain_calibration') or {}
        rx_iq, tx_iq = eng.get_iq_snapshots()
        if rx_iq is not None and rx_iq.get('burst_locked'):
            self._last_locked_rx_snap = rx_iq
        rx_phy_snap = rx_iq if (rx_iq is not None and rx_iq.get('burst_locked')) else (self._last_locked_rx_snap or rx_iq)

        if tx_iq is None and eng.role != 'rx':
            tx_iq = lrvid.synthesize_tx_ofdm_preview(
                b'OLRV_TX_SCOPE', rate_mbps=eng.rate_mbps,
                polar_cfr=self._polar_cfr, clip_thresh=eng.polar_clip_thresh,
            )

        el = max(0.01, m['duration_s'])
        tx_kbps = round((m['tx_ts_bytes'] * 8.0) / el / 1000.0, 1)
        rx_kbps = float(m['rx_goodput_kbps'])
        fps_live = float(m['rx_fps_live'])
        eff_phy = float(lm['effective_phy_mbps'])
        mrc_db = float(hw.get('mrc_gain_db', 0.0))
        sfo_ppm = float(hw.get('sfo_ppm_est', 0.0))
        cfr_clips = int(hw.get('tx_clip_cnt', 0))
        fcs_ok = int(hw.get('fcs_ok_cnt', 0))
        fcs_bad = int(hw.get('fcs_bad_cnt', 0))
        tot_fcs = fcs_ok + fcs_bad
        per_pct = (100.0 * fcs_bad / tot_fcs) if tot_fcs > 0 else 0.0
        iq_evm = rx_phy_snap.get('evm_pct') if rx_phy_snap else None
        iq_snr = rx_phy_snap.get('snr_db') if rx_phy_snap else None

        # 1. Pipeline Ribbon S1..S8
        self.ribbon.set_stage(
            'S1', f"{m['codec'].upper()} {m['bitrate_kbps']}k" if eng.role != 'rx' else 'TX Side',
            'ok' if (eng.role != 'rx' and m['tx_blocks'] > 0) else 'idle',
        )
        self.ribbon.set_stage(
            'S2', f"K={m['k_chunks']} M={m['m_parity']} ({m['tx_packets']})" if eng.role != 'rx' else 'PKT 1152B',
            'ok' if (m['tx_packets'] > 0 or m['rx_psdu_packets'] > 0) else 'idle',
        )
        cfr_txt = f"{'CFR' if self._polar_cfr else 'BYP'} {cfr_clips:,}" if eng.role != 'rx' else 'RX Only'
        self.ribbon.set_stage('S3', cfr_txt, 'ok' if (eng.role != 'rx' and hw.get('tx_pkt_done_cnt', 0) > 0) else 'idle')
        if eng.role == 'tx':
            self.ribbon.set_stage('S4', f"{m['freq_hz']/1e9:.3f}G Att {self._tx_atten:.0f}dB", 'ok' if phase == 'running' else 'idle')
        else:
            r0_db = rx_iq['rms0_dbfs'] if rx_iq else hw.get('rx0_dbfs', '--')
            self.ribbon.set_stage('S4', f"RX0 {r0_db} dBFS", 'ok' if rx_iq is not None else 'idle')

        if eng.role != 'tx':
            self.ribbon.set_stage(
                'S5', f"{self._mimo_mode.upper()} +{mrc_db:.2f}dB",
                'ok' if self._mimo_mode == 'mrc' and (hw.get('rx0_pwr_avg', 0) > 0 or hw.get('rx1_pwr_avg', 0) > 0) else ('warn' if self._mimo_mode == 'siso' else 'idle'),
            )
            c_txt = f"EVM {iq_evm:.1f}%" if iq_evm is not None else f"OK={fcs_ok}"
            self.ribbon.set_stage(
                'S6', c_txt,
                'ok' if (iq_evm is not None and iq_evm < 18.0) or (fcs_ok > 0 and per_pct < 15.0) else ('warn' if fcs_ok > 0 else 'idle'),
            )
            self.ribbon.set_stage(
                'S7', f"Blk={asm['blocks_ok']} FEC={asm['fec_chunks_recovered']}",
                'ok' if asm['blocks_ok'] > 0 and asm['blocks_dropped'] == 0 else ('warn' if asm['blocks_ok'] > 0 else 'idle'),
            )
        else:
            self.ribbon.set_stage('S5', 'RX Side', 'idle')
            tx_e = tx_iq.get('tx_evm_pct') if tx_iq else None
            self.ribbon.set_stage('S6', f"TX EVM {tx_e:.1f}%" if tx_e is not None else 'TX Side', 'ok' if tx_e is not None else 'idle')
            self.ribbon.set_stage('S7', 'RX Side', 'idle')

        self.ribbon.set_stage(
            'S8', f"{m['rx_frames_decoded']}f ({fps_live:.1f}fps)",
            'ok' if m['rx_frames_decoded'] > 0 and fps_live >= 8.0 else ('warn' if m['rx_frames_decoded'] > 0 else 'idle'),
        )

        # 2. Tab 0 Home Mini Constellation + Mini I/Q Dock + Overview Strip
        nsamps = int(self.iq_nsamps_cb.currentData() or 512)
        auto_trig = self.iq_trig_chk.isChecked()
        autoscale = self.iq_scale_chk.isChecked()

        if eng.role == 'tx' and tx_iq is not None:
            self.home_const.set_snapshot(
                tx_iq['tx_const_pts'], rate_mbps=eng.rate_mbps,
                evm_pct=tx_iq['tx_evm_pct'], status_tag='TX Post-CFR',
            )
            self.home_iq.set_waveform(
                tx_iq['tx_wave'], nsamps=min(nsamps, 512), auto_trigger=True, autoscale=True,
                clip_thresh_fs=tx_iq['clip_thresh_fs'] if self._polar_cfr else None,
                subtitle=f"PAPR {tx_iq['papr_cfr_db']:.1f} dB",
            )
        elif rx_iq is not None:
            self.home_const.set_snapshot(
                rx_phy_snap['c4_mrc_pts'] if rx_phy_snap else None,
                rate_mbps=eng.rate_mbps,
                evm_pct=iq_evm,
                snr_db=iq_snr,
                status_tag='Idle / Seeking LTS' if not (rx_phy_snap and rx_phy_snap.get('burst_locked')) else 'Locked',
            )
            self.home_iq.set_waveform(
                rx_iq['wave_rx0'], nsamps=min(nsamps, 512), auto_trigger=auto_trig, autoscale=autoscale,
                subtitle=f"{rx_iq['rms0_dbfs']:.1f} dBFS | PAPR {rx_iq['papr0_db']:.1f} dB",
            )

        self.ov_s12.set_value('Codec / Bitrate', f"{m['codec'].upper()} @ {m['bitrate_kbps']} kbps")
        self.ov_s12.set_value('PHY Rate / CP', f"{eff_phy} Mbps | CP {lm['cp_guard_us']} us")
        self.ov_s12.set_value('TX Blocks / Pkts', f"{m['tx_blocks']:,} / {m['tx_packets']:,}")

        self.ov_s34.set_value('TX Atten / Power', f"{self._tx_atten:.1f} dB | {hw.get('tx_pwr_dbfs', '--')} dBFS")
        self.ov_s34.set_value('Polar CORDIC CFR', f"{'ON' if self._polar_cfr else 'BYPASS'} | {cfr_clips:,} clips")
        self.ov_s34.set_value('FPGA TX Done', f"{hw.get('tx_pkt_done_cnt', 0):,} pkts")

        self.ov_s56.set_value('Diversity Mode', f"{self._mimo_mode.upper()} (RX0 fade {self._rx0_fade_db:.0f} dB)")
        evm_txt = f"+{mrc_db:.2f} dB | EVM {iq_evm:.1f}%" if iq_evm is not None else f"+{mrc_db:.2f} dB"
        self.ov_s56.set_value('1x2 MRC / EVM', evm_txt if eng.role != 'tx' else '--', '#22c55e' if mrc_db > 0.5 else None)
        self.ov_s56.set_value('CFO / SFO Est', f"{hw.get('cfo_hz', 0.0)/1e3:+.2f} kHz | {sfo_ppm:+.2f} ppm")

        self.ov_s78.set_value('Blocks OK / FEC Rec', f"{asm['blocks_ok']:,} / {asm['fec_chunks_recovered']:,} chks")
        self.ov_s78.set_value('Dropped / CRC Err', f"{asm['blocks_dropped']} / {asm['blocks_crc_err']}",
                              '#f59e0b' if asm['blocks_dropped'] > 0 or asm['blocks_crc_err'] > 0 else '#22c55e')
        self.ov_s78.set_value('Video FPS / Goodput', f"{fps_live:.1f} fps | {rx_kbps:.1f} kbps")

        # 3. Tab 1: C1..C4 Multi-Stage Constellations
        if rx_iq is not None:
            self.c1_const.set_snapshot(
                rx_iq['c1_rx0_pts'], rate_mbps=eng.rate_mbps, pts2=rx_iq['c1_rx1_pts'],
                status_tag=f"RX0 {rx_iq['rms0_dbfs']:.1f} / RX1 {rx_iq['rms1_dbfs']:.1f} dBFS",
            )
        if rx_phy_snap is not None:
            locked = bool(rx_phy_snap.get('burst_locked'))
            self.c2_const.set_snapshot(
                rx_phy_snap.get('c2_fft_pts'), rate_mbps=eng.rate_mbps,
                status_tag='64-FFT Un-EQ' if locked else 'Waiting for burst...',
            )
            self.c3_const.set_snapshot(
                rx_phy_snap.get('c3_siso_pts'), rate_mbps=eng.rate_mbps,
                status_tag='SISO Ch0 EQ' if locked else 'Waiting for burst...',
            )
            self.c4_const.set_snapshot(
                rx_phy_snap.get('c4_mrc_pts'), rate_mbps=eng.rate_mbps,
                evm_pct=rx_phy_snap.get('evm_pct'), snr_db=rx_phy_snap.get('snr_db'),
                status_tag='Waiting for burst...',
            )
            ch0_spread = (
                f"{float(np.max(rx_phy_snap['ch0_db']) - np.min(rx_phy_snap['ch0_db'])):.1f} dB"
                if rx_phy_snap.get('ch0_db') is not None else '--'
            )
            self.c12_card.set_value(
                'Burst Lock / T1',
                f"LOCKED @ samp {rx_phy_snap['p1_idx']}" if locked else 'Seeking LTS twin-peak...',
                '#22c55e' if locked else '#f59e0b',
            )
            self.c12_card.set_value('RX1A / RX2A dBFS', f"{rx_phy_snap['rms0_dbfs']:.1f} / {rx_phy_snap['rms1_dbfs']:.1f} dBFS")
            self.c12_card.set_value('Peak LSB (I, Q)', f"({rx_phy_snap['peak_lsb_i0']}, {rx_phy_snap['peak_lsb_q0']}) / 2048")
            self.c12_card.set_value('LTF Channel Spread', ch0_spread)

            self.c34_card.set_value('Modulation / Rate', f"{rx_phy_snap['mod_name']} (L-SIG {eng.rate_mbps}M -> {eff_phy} Mbps)")
            self.c34_card.set_value('EVM (%)', f"{iq_evm:.2f}%" if iq_evm is not None else '--')
            self.c34_card.set_value('Est. SNR (dB)', f"{iq_snr:.2f} dB" if iq_snr is not None else '--', '#38bdf8' if iq_snr else None)
            self.c34_card.set_value('Diversity Mode', f"{self._mimo_mode.upper()} (+{mrc_db:.2f} dB)")
            self.c34_card.set_bar(max(0.0, iq_snr or 0.0), 35.0, f"Post-MRC SNR {iq_snr:.1f} dB" if iq_snr is not None else 'No Lock', '#22c55e')

        # 4. Tab 2: Stage RF Baseband I/Q & Spectrum
        chan_sel = self.iq_chan_cb.currentData() or 'rx0'
        if chan_sel == 'tx' and tx_iq is not None:
            self.rf_iq_scope.set_waveform(
                tx_iq['tx_wave'], nsamps=nsamps, auto_trigger=True, autoscale=autoscale,
                clip_thresh_fs=tx_iq['clip_thresh_fs'] if self._polar_cfr else None,
                subtitle=f"TX Synth | PAPR {tx_iq['papr_cfr_db']:.1f} dB",
            )
            self.rf_spec_ch.set_snapshot(tx_iq['tx_spec_db'], None, None, None, sample_rate_hz=eng.sample_rate)
        elif rx_iq is not None:
            w_arr = rx_iq['wave_rx1'] if chan_sel == 'rx1' else rx_iq['wave_rx0']
            lbl_c = 'RX2A ch1' if chan_sel == 'rx1' else 'RX1A ch0'
            dbfs_c = rx_iq['rms1_dbfs'] if chan_sel == 'rx1' else rx_iq['rms0_dbfs']
            self.rf_iq_scope.set_waveform(
                w_arr, nsamps=nsamps, auto_trigger=auto_trig, autoscale=autoscale,
                clip_thresh_fs=None,
                subtitle=f"{lbl_c} {dbfs_c:.1f} dBFS | {'LOCKED' if rx_iq['burst_locked'] else 'IDLE'}",
            )
            ch0_plot = rx_phy_snap['ch0_db'] if rx_phy_snap else None
            ch1_plot = rx_phy_snap['ch1_db'] if rx_phy_snap else None
            self.rf_spec_ch.set_snapshot(rx_iq['spec0_db'], rx_iq['spec1_db'], ch0_plot, ch1_plot, sample_rate_hz=eng.sample_rate)

            headroom_db = max(0.0, -20.0 * math.log10(max(rx_iq['peak_i0'], rx_iq['peak_q0'], 1e-4)))
            self.adc_card.set_value('Peak LSB (I, Q)', f"({rx_iq['peak_lsb_i0']}, {rx_iq['peak_lsb_q0']}) / 2048")
            self.adc_card.set_value('RMS RX1A / RX2A', f"{rx_iq['rms0_dbfs']:.1f} / {rx_iq['rms1_dbfs']:.1f} dBFS")
            self.adc_card.set_value('DC Offset (I, Q)', f"({rx_iq['dc_i0']:+.4f}, {rx_iq['dc_q0']:+.4f}) FS")
            self.adc_card.set_value('Clipped % / PAPR', f"{rx_iq['clip_pct0']:.3f}% / {rx_iq['papr0_db']:.2f} dB")
            rf_bw_mhz = min(18.0, max(3.0, eng.sample_rate / 1e6 * 1.15))
            self.adc_card.set_value('Sample Rate / RF BW', f"{eng.sample_rate/1e6:.1f} MSPS / {rf_bw_mhz:.1f} MHz")
            self.adc_card.set_bar(min(100.0, max(0.0, 100.0 - rx_iq['clip_pct0'])), 100.0,
                                  f"ADC Headroom {headroom_db:.1f} dB", '#38bdf8' if rx_iq['clip_pct0'] < 0.5 else '#ef4444')

        # 5. Tab 3: S1-S2 Codec & OLRV Framing
        hdr_show = asm['last_hdr'] if asm['last_hdr'] is not None else eng.last_tx_hdr
        self.pkt_anatomy.update_header(hdr_show)

        self.s1_card.set_value('Codec / Profile', f"{m['codec'].upper()} zerolatency MPEG-TS")
        self.s1_card.set_value('Target Resolution', f"{m['width']}x{m['height']} @ {m['target_fps']:.1f} fps")
        self.s1_card.set_value('Target Bitrate', f"{m['bitrate_kbps']} kbps")
        self.s1_card.set_value('Actual TX Rate', f"{tx_kbps:.1f} kbps" if eng.role != 'rx' else '--')
        self.s1_card.set_value('Live Output FPS', f"{fps_live:.1f} fps")
        self.s1_card.set_bar(fps_live, max(1.0, m['target_fps']), f"{fps_live:.1f} / {m['target_fps']:.0f} fps", '#22c55e')

        self.s2_card.set_value('Session / Block #', f"0x{hdr_show['session']:04X} / #{hdr_show['block_seq']}" if hdr_show else '--')
        self.s2_card.set_value('Chunk Size / PSDU', '6 x 188 = 1,128 B / 1,152 B')
        self.s2_card.set_value('Packets Sent', f"{m['tx_packets']:,}" if eng.role != 'rx' else '--')
        gap_ms = lm['frame_air_ms'] * 1.15
        self.s2_card.set_value('Air Time / Pacing Gap', f"{lm['frame_air_ms']:.2f} ms / {gap_ms:.2f} ms")
        self.s2_card.set_value('Wire Overhead', f"{round((m['k_chunks']+m['m_parity'])/max(1,m['k_chunks']), 2):.2f}x (20B hdr + 4B FCS)")
        buf_fill = min(100.0, (tx_kbps / max(1.0, m['bitrate_kbps'])) * 100.0) if eng.role != 'rx' else min(100.0, (rx_kbps / max(1.0, m['bitrate_kbps'])) * 100.0)
        self.s2_card.set_bar(buf_fill, 120.0, f"{tx_kbps if eng.role != 'rx' else rx_kbps:.0f} kbps stream", '#38bdf8')

        k, par = m['k_chunks'], m['m_parity']
        tot_km = max(1, k + par)
        phy_util = min(100.0, ((rx_kbps if eng.role == 'rx' else tx_kbps) * (tot_km / k)) / max(1.0, eff_phy * 1000.0) * 100.0)
        self.s2_fec_card.set_value('RS Scheme (K, M)', f"GF(256) Cauchy MDS K={k}, M={par}")
        self.s2_fec_card.set_value('Tolerable Erasures', f"Up to {par}/{tot_km} ({100.0*par/tot_km:.1f}% loss)")
        self.s2_fec_card.set_value('Effective PHY Rate', f"{eff_phy} Mbps (L-SIG {lm['lsig_rate_mbps']}M @ {eng.sample_rate/1e6:.1f}M)")
        self.s2_fec_card.set_value('PHY Utilization', f"{phy_util:.1f}%")
        self.s2_fec_card.set_value('RX FEC Recoveries', f"{asm['blocks_fec_recovered']} blks / {asm['fec_chunks_recovered']} chunks")
        self.s2_fec_card.set_bar(phy_util, 100.0, f"PHY Duty {phy_util:.1f}%", '#f59e0b' if phy_util > 75.0 else '#10b981')

        self.throughput_chart.set_series(
            [pt['goodput_kbps'] if eng.role != 'tx' else pt['tx_kbps'] for pt in hist],
            [pt['fps'] for pt in hist],
        )

        # 6. Tab 4: S3 FPGA TX, Polar CFR & TX I/Q
        if tx_iq is not None:
            self.tx_iq_scope.set_waveform(
                tx_iq['tx_wave'], nsamps=512, auto_trigger=True, autoscale=True,
                clip_thresh_fs=tx_iq['clip_thresh_fs'] if self._polar_cfr else None,
                subtitle=f"PAPR {tx_iq['papr_raw_db']:.1f}->{tx_iq['papr_cfr_db']:.1f} dB | clips={cfr_clips:,}",
            )
            self.tx_const_scope.set_snapshot(
                tx_iq['tx_const_pts'], rate_mbps=eng.rate_mbps, evm_pct=tx_iq['tx_evm_pct'],
            )
            self.tx_spec_scope.set_snapshot(tx_iq['tx_spec_db'], None, None, None, sample_rate_hz=eng.sample_rate)

        self.s3_mod_card.set_value('Version / IP', f"{hw.get('tx_version', '--')} @ {eng.tx_ip}")
        self.s3_mod_card.set_value('OFDM_TX_CTRL / ENSM', f"{hw.get('tx_mod_ctrl', '--')} / {hw.get('tx_ensm', '--')}")
        self.s3_mod_card.set_value('TX Packets Done', f"{hw.get('tx_pkt_done_cnt', 0):,}")
        self.s3_mod_card.set_value('TX Sample Count', f"{hw.get('tx_smp_cnt', 0):,}")
        self.s3_mod_card.set_value('FIFO / Busy Flags', f"busy={int(bool(hw.get('tx_busy', False)))} afull={int(bool(hw.get('tx_fifo_afull', False)))}")

        papr_str = f"{tx_iq['papr_raw_db']:.1f}->{tx_iq['papr_cfr_db']:.1f} dB" if tx_iq else '--'
        self.s3_cfr_card.set_value('DFE CTRL / Threshold', f"{hw.get('tx_ctrl', '--')} / {hw.get('tx_clip_thresh_reg', '--')}")
        self.s3_cfr_card.set_value('CFR Mode / PAPR', f"{'Polar CFR (0x289)' if self._polar_cfr else 'Bypass (0x083)'} | {papr_str}")
        self.s3_cfr_card.set_value('TX Peak (I, Q)', f"({hw.get('tx_peak_i', 0)}, {hw.get('tx_peak_q', 0)})")
        self.s3_cfr_card.set_value('CFR Clip Count', f"{cfr_clips:,}")
        self.s3_cfr_card.set_value('TX Avg Power', f"{hw.get('tx_pwr_dbfs', '--')} dBFS ({hw.get('tx_pwr_avg', 0)})")
        pk_norm = min(100.0, max(int(hw.get('tx_peak_i', 0)), int(hw.get('tx_peak_q', 0))) / 32768.0 * 100.0)
        self.s3_cfr_card.set_bar(pk_norm, 100.0, f"TX Peak Envelope {pk_norm:.1f}% FS", '#38bdf8')

        self.s4_rf_card.set_value('Center Freq / Rate', f"{eng.freq_hz/1e9:.4f} GHz @ {eng.sample_rate/1e6:.1f} MSPS")
        self.s4_rf_card.set_value('AD9361 TX Atten', f"-{self._tx_atten:.1f} dB (hw={hw.get('tx_hw_gain', '--')})")
        self.s4_rf_card.set_value('BW Sensitivity Gain', f"+{lm['bw_sensitivity_gain_db']:.2f} dB vs 20M")
        self.s4_rf_card.set_value('CP Guard / Multipath', f"{lm['cp_guard_us']:.1f} us ({lm['cp_multipath_m']:.0f} m)")
        self.s4_rf_card.set_value('TX Daemon UDP', f"{eng.tx_ip}:{eng.tx_udp_port} ({m['tx_packets']:,} pkts)")
        self.s4_rf_card.set_bar(max(0.0, 80.0 - self._tx_atten), 80.0, f"TX Output Drive {max(0.0, 80.0 - self._tx_atten):.0f}/80 dB", '#22c55e')

        # 7. Tab 5: S5-S6 2R2T 1x2 MRC & OFDM PHY Sync
        self.mrc_scope.update_data(hw, cal, hist, self._mimo_mode)
        self.cfo_sfo_chart.set_series(
            [pt['cfo_khz'] for pt in hist],
            [pt['sfo_ppm'] for pt in hist],
        )
        self.s5_card.set_value('RX IP / Version', f"{eng.rx_ip} | {hw.get('rx_version', '--')}")
        self.s5_card.set_value('MIMO_CTRL / Mode', f"{hw.get('mimo_ctrl', '--')} | {self._mimo_mode.upper()}")
        rx0_g = cal.get('rx0_gain_actual_db', hw.get('rx0_hw_gain', '--'))
        rx1_g = cal.get('rx1_gain_actual_db', hw.get('rx1_hw_gain', '--'))
        self.s5_card.set_value('RX1A / RX2A Gain', f"{rx0_g} / {rx1_g} dB (RSSI {hw.get('rx0_rssi', '--')}/{hw.get('rx1_rssi', '--')})")
        self.s5_card.set_value('Idle Noise Imbalance', f"{cal.get('idle_noise_imbalance_db', 0.0):+.2f} dB (whiten={'ON' if eng.rx1_whiten else 'OFF'})")
        self.s5_card.set_value('MRC Gain / Ch1 H Pwr', f"+{mrc_db:.2f} dB / {hw.get('ch1_h_pwr_avg', 0)}")
        self.s5_card.set_bar(max(0.0, mrc_db), 6.0, f"MRC Gain +{mrc_db:.2f} dB", '#38bdf8')

        self.s6_sync_card.set_value('OFDM_CTRL / STATUS', f"{hw.get('ofdm_ctrl', '--')} / {hw.get('ofdm_status', '--')}")
        self.s6_sync_card.set_value('STF / LTS Counts', f"{hw.get('stf_cnt', 0):,} / {hw.get('lts_cnt', 0):,}")
        self.s6_sync_card.set_value('Last LTS Score', f"{hw.get('lts_score', 0):,} (stf={int(bool(hw.get('stf_active', False)))} lts={int(bool(hw.get('lts_locked', False)))})")
        self.s6_sync_card.set_value('CORDIC CFO Estimate', f"{hw.get('cfo_hz', 0.0):+.1f} Hz (bam={hw.get('cfo_bam20', 0)})")
        self.s6_sync_card.set_value('RX Peak / DC Offset', f"({hw.get('rx_peak_i', 0)},{hw.get('rx_peak_q', 0)}) / ({hw.get('rx_dc_i', 0)},{hw.get('rx_dc_q', 0)})")

        self.s6_dec_card.set_value('L-SIG / Last Sig', f"{hw.get('lsig_cnt', 0):,} / {hw.get('last_sig', '--')}")
        self.s6_dec_card.set_value('FCS OK / Bad Cnt', f"{fcs_ok:,} / {fcs_bad:,}")
        self.s6_dec_card.set_value('RF PER (%)', f"{per_pct:.2f}%", '#22c55e' if per_pct < 5.0 else '#f59e0b')
        self.s6_dec_card.set_value('Type-II SFO Rate', f"{sfo_ppm:+.2f} ppm")
        self.s6_dec_card.set_value('Total / Net CP Slips', f"{hw.get('sfo_total_slips', 0)} / {hw.get('sfo_net_slips', 0):+d}")
        fcs_pass_pct = (100.0 * fcs_ok / tot_fcs) if tot_fcs > 0 else 0.0
        self.s6_dec_card.set_bar(fcs_pass_pct, 100.0, f"HW FCS Pass {fcs_pass_pct:.1f}%", '#22c55e' if fcs_pass_pct >= 90.0 else '#f59e0b')

        # 8. Tab 6: S7 GF(256) Reassembler & Blocks Table
        self.fec_grid.update_grid(asm['last_grid'])
        self.s7_rx_card.set_value('RX TCP Endpoint', f"{eng.rx_tcp_host}:{eng.rx_tcp_port}" if eng.role != 'tx' else 'TX Only')
        self.s7_rx_card.set_value('PSDU Packets RX', f"{m['rx_psdu_packets']:,}")
        self.s7_rx_card.set_value('Data / FEC Chunks RX', f"{asm['data_pkts_rx']:,} / {asm['fec_pkts_rx']:,}")
        self.s7_rx_card.set_value('TS Bytes Reassembled', f"{m['rx_ts_bytes']:,} B")
        self.s7_rx_card.set_value('Delivered Goodput', f"{rx_kbps:.1f} kbps")

        tot_blks = asm['blocks_ok'] + asm['blocks_dropped'] + asm['blocks_crc_err']
        deliv_pct = (100.0 * asm['blocks_ok'] / tot_blks) if tot_blks > 0 else 0.0
        direct_blks = max(0, asm['blocks_ok'] - asm['blocks_fec_recovered'])
        self.s7_fec_card.set_value('Blocks Completed', f"{asm['blocks_ok']:,}")
        self.s7_fec_card.set_value('Direct (0 Erasure)', f"{direct_blks:,}")
        self.s7_fec_card.set_value('FEC Recovered Blks', f"{asm['blocks_fec_recovered']:,}")
        self.s7_fec_card.set_value('Chunks Reconstructed', f"{asm['fec_chunks_recovered']:,}")
        self.s7_fec_card.set_value('Dropped / CRC Err', f"{asm['blocks_dropped']} / {asm['blocks_crc_err']}")
        self.s7_fec_card.set_bar(deliv_pct, 100.0, f"Block Delivery {deliv_pct:.1f}%", '#22c55e' if deliv_pct >= 95.0 else '#f59e0b')

        recent = asm['recent_blocks']
        self.blocks_tbl.setRowCount(len(recent))
        for r_idx, b in enumerate(recent):
            vals = [
                f"#{b['seq']}",
                f"{b['data_rx']}/{b['k']}",
                f"{b['fec_rec']} (of {b['m']})",
                f"{b['ts_bytes']:,}",
                f"{b['inter_ms']:.1f}",
                b['status'],
                b['time_str'],
            ]
            for c_idx, txt in enumerate(vals):
                it = QtWidgets.QTableWidgetItem(txt)
                it.setTextAlignment(QtCore.Qt.AlignCenter)
                if c_idx == 5:
                    if b['status'] == 'DIRECT':
                        it.setForeground(QtGui.QColor('#4ade80'))
                    elif b['status'] == 'FEC_REC':
                        it.setForeground(QtGui.QColor('#38bdf8'))
                    else:
                        it.setForeground(QtGui.QColor('#f87171'))
                self.blocks_tbl.setItem(r_idx, c_idx, it)

        # 9. Periodic 1 Hz CLI status on stderr while running
        if phase == 'running' and not self.quiet and self._format_cli_status is not None and (now - last_log_ts) >= 1.0:
            with self._state_lock:
                self._last_log_ts = now
            sys.stderr.write(self._format_cli_status(eng) + '\n')
            sys.stderr.flush()

    def closeEvent(self, ev):
        self._closing = True
        self._timer.stop()
        if self.engine is not None:
            self.engine.stop_ev.set()
        super().closeEvent(ev)


def run_stage_gui(
    eng,
    duration: float | None = None,
    quiet: bool = False,
    engine_factory=None,
    autostart: bool = True,
    format_cli_status=None,
    startup_banner=None,
):
    """Launch the 8-stage Long-Range OFDM PyQt5 inspector window and return the latest engine."""
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv[:1])
    win = LongRangeStageWindow(
        eng=eng,
        duration=duration,
        quiet=quiet,
        engine_factory=engine_factory,
        autostart=autostart,
        format_cli_status=format_cli_status,
        startup_banner=startup_banner,
    )

    def _on_sig(_sig, _frame):
        if win.engine is not None:
            win.engine.stop_ev.set()
        win._closing = True

    prev_term = signal.signal(signal.SIGTERM, _on_sig)
    prev_int = signal.signal(signal.SIGINT, _on_sig)
    prev_hup = signal.signal(signal.SIGHUP, _on_sig) if hasattr(signal, 'SIGHUP') else None

    win.show()
    app.processEvents()
    try:
        app.exec_()
    finally:
        win._timer.stop()
        if win.engine is not None:
            win.engine.stop_ev.set()
        if win._lifecycle_thread is not None and win._lifecycle_thread.is_alive():
            win._lifecycle_thread.join(timeout=15.0)
        if prev_hup is not None:
            signal.signal(signal.SIGHUP, prev_hup)
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)
        if win.engine is not None:
            win.engine.stop()

    with win._state_lock:
        err = win._err
    if err is not None:
        raise RuntimeError(err)
    return win.engine
