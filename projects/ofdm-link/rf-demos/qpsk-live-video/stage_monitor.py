"""Shared GNU Radio probes and PyQt5 stage-inspector widgets for QPSK live-video demo."""
import atexit
import collections
import math
import os
import re
import shlex
import stat
import subprocess
import tempfile
import threading
import time

import numpy as np
from gnuradio import gr
from PyQt5 import QtCore, QtGui, QtWidgets


def _extract_ip_from_uri(uri):
    if not uri:
        return ''
    text = str(uri).strip()
    if text.startswith('ip:'):
        text = text[3:]
    m = re.match(r'^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$', text)
    return m.group(1) if m else ''


class IQStageProbe(gr.sync_block):
    """Non-blocking parallel tap measuring RMS, peak, DC offset, clip %, PAPR, and optional QPSK EVM."""

    def __init__(self, interval_s=0.12, max_samples=2048, compute_qpsk_evm=False):
        gr.sync_block.__init__(
            self,
            name='IQ Stage Probe',
            in_sig=[np.complex64],
            out_sig=None,
        )
        self._interval = float(interval_s)
        self._max_samples = int(max_samples)
        self._compute_qpsk_evm = bool(compute_qpsk_evm)
        self._last_t = 0.0
        self._lock = threading.Lock()
        self._snapshot = {
            'active': False,
            'rms': 0.0,
            'rms_dbfs': -120.0,
            'peak_i': 0.0,
            'peak_q': 0.0,
            'peak_lsb_i': 0,
            'peak_lsb_q': 0,
            'dc_i': 0.0,
            'dc_q': 0.0,
            'clip_pct': 0.0,
            'papr_db': 0.0,
            'evm_pct': None,
            'snr_db': None,
            'phase_err_deg': None,
            'updated_mono': 0.0,
        }

    def work(self, input_items, output_items):
        in0 = input_items[0]
        now = time.monotonic()
        if now - self._last_t < self._interval or len(in0) == 0:
            return len(in0)
        self._last_t = now

        x = np.asarray(in0[:self._max_samples], dtype=np.complex64)
        re_x = x.real.astype(np.float64)
        im_x = x.imag.astype(np.float64)
        pwr = re_x * re_x + im_x * im_x
        mean_pwr = float(np.mean(pwr))
        rms = math.sqrt(max(mean_pwr, 0.0))
        rms_dbfs = 20.0 * math.log10(max(rms, 1e-6))
        peak_i = float(np.max(np.abs(re_x)))
        peak_q = float(np.max(np.abs(im_x)))
        peak_pwr = float(np.max(pwr))
        papr_db = 10.0 * math.log10(peak_pwr / mean_pwr) if mean_pwr > 1e-12 and peak_pwr > 0.0 else 0.0
        dc_i = float(np.mean(re_x))
        dc_q = float(np.mean(im_x))
        clip_pct = 100.0 * float(np.mean((np.abs(re_x) >= 0.992) | (np.abs(im_x) >= 0.992)))

        evm_pct = None
        snr_db = None
        phase_err_deg = None
        if self._compute_qpsk_evm and rms > 1e-4:
            norm = x / np.float32(rms)
            # Ideal unit-power QPSK points at (+/-1/sqrt(2), +/-1/sqrt(2))
            s = math.sqrt(0.5)
            ref_re = np.where(norm.real >= 0.0, s, -s)
            ref_im = np.where(norm.imag >= 0.0, s, -s)
            err_re = norm.real - ref_re
            err_im = norm.imag - ref_im
            err_pwr = float(np.mean(err_re * err_re + err_im * err_im))
            evm_ratio = math.sqrt(max(err_pwr, 0.0))
            evm_pct = 100.0 * evm_ratio
            snr_raw = -20.0 * math.log10(max(evm_ratio, 1e-3))
            snr_db = max(-10.0, min(45.0, snr_raw))
            ref = ref_re + 1j * ref_im
            angle_rad = np.angle(norm * np.conj(ref))
            phase_err_deg = float(np.sqrt(np.mean(angle_rad * angle_rad)) * (180.0 / math.pi))

        snap = {
            'active': True,
            'rms': rms,
            'rms_dbfs': rms_dbfs,
            'peak_i': peak_i,
            'peak_q': peak_q,
            'peak_lsb_i': int(min(2048, round(peak_i * 2048.0))),
            'peak_lsb_q': int(min(2048, round(peak_q * 2048.0))),
            'dc_i': dc_i,
            'dc_q': dc_q,
            'clip_pct': clip_pct,
            'papr_db': papr_db,
            'evm_pct': evm_pct,
            'snr_db': snr_db,
            'phase_err_deg': phase_err_deg,
            'updated_mono': now,
        }
        with self._lock:
            self._snapshot = snap
        return len(in0)

    def get_snapshot(self):
        with self._lock:
            return dict(self._snapshot)


class SymbolStageProbe(gr.sync_block):
    """Non-blocking parallel tap measuring QPSK symbol distribution (0..3) after digital_map_bb."""

    def __init__(self, interval_s=0.15, max_symbols=4096):
        gr.sync_block.__init__(
            self,
            name='Symbol Stage Probe',
            in_sig=[np.uint8],
            out_sig=None,
        )
        self._interval = float(interval_s)
        self._max_symbols = int(max_symbols)
        self._last_t = 0.0
        self._lock = threading.Lock()
        self._snapshot = {
            'active': False,
            'total_sampled': 0,
            'pcts': [0.0, 0.0, 0.0, 0.0],
            'counts': [0, 0, 0, 0],
            'recent_str': '--',
            'updated_mono': 0.0,
        }

    def work(self, input_items, output_items):
        in0 = input_items[0]
        now = time.monotonic()
        if now - self._last_t < self._interval or len(in0) == 0:
            return len(in0)
        self._last_t = now

        syms = np.asarray(in0[:self._max_symbols], dtype=np.uint8) & 0x03
        counts = np.bincount(syms, minlength=4)[:4]
        n = max(1, int(len(syms)))
        pcts = [100.0 * float(counts[i]) / n for i in range(4)]
        labels = ('00', '01', '10', '11')
        recent_str = ' '.join(labels[int(v)] for v in syms[:24])

        snap = {
            'active': True,
            'total_sampled': int(len(syms)),
            'pcts': pcts,
            'counts': [int(counts[i]) for i in range(4)],
            'recent_str': recent_str,
            'updated_mono': now,
        }
        with self._lock:
            self._snapshot = snap
        return len(in0)

    def get_snapshot(self):
        with self._lock:
            return dict(self._snapshot)


_STATE_STYLES = {
    'ok': ('#0f2d22', '#22c55e', '#d1fae5'),
    'warn': ('#33240d', '#f59e0b', '#fef3c7'),
    'err': ('#38131a', '#ef4444', '#fee2e2'),
    'idle': ('#1a2230', '#475569', '#cbd5e1'),
}


class _StagePill(QtWidgets.QPushButton):
    def __init__(self, code, title, tab_index, parent=None):
        super().__init__(parent)
        self.code = code
        self.title = title
        self.tab_index = tab_index
        self.setCursor(QtCore.Qt.PointingHandCursor)
        self.setMinimumHeight(46)
        self.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Fixed)
        self.set_data('--', 'idle')

    def set_data(self, value_text, state='idle'):
        bg, border, fg = _STATE_STYLES.get(state, _STATE_STYLES['idle'])
        self.setText(f'{self.code}  {self.title}\n{value_text}')
        self.setStyleSheet(
            f'QPushButton {{ background:{bg}; color:{fg}; border:1px solid {border}; '
            f'border-radius:6px; padding:4px 8px; font-size:11px; font-weight:600; text-align:left; }}'
            f'QPushButton:hover {{ border-width:2px; }}'
        )


class PipelineRibbon(QtWidgets.QFrame):
    """Clickable horizontal pipeline ribbon showing live per-stage status and jumping to tabs."""

    stage_clicked = QtCore.pyqtSignal(int)

    def __init__(self, stages, parent=None):
        """stages: list of (code, title, tab_index)."""
        super().__init__(parent)
        self.setStyleSheet('PipelineRibbon { background:#0d131d; border:1px solid #263244; border-radius:8px; }')
        layout = QtWidgets.QHBoxLayout(self)
        layout.setContentsMargins(6, 5, 6, 5)
        layout.setSpacing(4)
        self._pills = {}
        for idx, (code, title, tab_idx) in enumerate(stages):
            if idx > 0:
                arrow = QtWidgets.QLabel('→')
                arrow.setAlignment(QtCore.Qt.AlignCenter)
                arrow.setStyleSheet('color:#64748b; font-size:14px; font-weight:700; padding:0 1px;')
                layout.addWidget(arrow)
            pill = _StagePill(code, title, tab_idx, self)
            pill.clicked.connect(lambda _chk=False, t=tab_idx: self.stage_clicked.emit(t))
            layout.addWidget(pill, 1)
            self._pills[code] = pill

    def set_stage(self, code, value_text, state='idle'):
        pill = self._pills.get(code)
        if pill is not None:
            pill.set_data(value_text, state)


class StageCard(QtWidgets.QGroupBox):
    """Compact key-value telemetry card with optional horizontal gauge bar."""

    def __init__(self, title, keys, with_bar=False, parent=None):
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

    def set_value(self, key, text, color=None):
        lbl = self._labels.get(key)
        if lbl is not None:
            lbl.setText(str(text))
            if color:
                lbl.setStyleSheet(f'color:{color}; font-size:11px; font-family:monospace; font-weight:700;')

    def set_bar(self, value, max_val=100.0, fmt=None, chunk_color='#2563eb'):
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


class WirePacketAnatomyWidget(QtWidgets.QFrame):
    """Visual 4-segment breakdown of the 796-byte version-1 wire packet."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setStyleSheet(
            'WirePacketAnatomyWidget { background:#111824; border:1px solid #2a3648; border-radius:6px; }'
        )
        vbox = QtWidgets.QVBoxLayout(self)
        vbox.setContentsMargins(10, 8, 10, 8)
        vbox.setSpacing(6)

        hdr = QtWidgets.QLabel('Wire Packet Structure (796 bytes = 6,368 bits per packet)')
        hdr.setStyleSheet('color:#93c5fd; font-size:12px; font-weight:700;')
        vbox.addWidget(hdr)

        bar_row = QtWidgets.QHBoxLayout()
        bar_row.setSpacing(2)
        segs = [
            ('SYNC\n8 B', 1, '#1d4ed8'),
            ('HDR (!BBHIIHH)\n16 B', 2, '#0f766e'),
            ('PAYLOAD (JPEG / Idle chunk, zero-padded)\n768 B', 12, '#334155'),
            ('CRC32\n4 B', 1, '#b45309'),
        ]
        for text, stretch, bg in segs:
            lbl = QtWidgets.QLabel(text)
            lbl.setAlignment(QtCore.Qt.AlignCenter)
            lbl.setStyleSheet(
                f'background:{bg}; color:#f8fafc; border-radius:4px; padding:4px; '
                f'font-size:10px; font-weight:700;'
            )
            bar_row.addWidget(lbl, stretch)
        vbox.addLayout(bar_row)

        self._readout = QtWidgets.QLabel(
            'SYNC: acdda4e2f28c20fc  |  Waiting for packets...'
        )
        self._readout.setWordWrap(True)
        self._readout.setStyleSheet('color:#cbd5e1; font-family:monospace; font-size:11px;')
        vbox.addWidget(self._readout)

    def update_fields(self, text):
        self._readout.setText(text)


class FramePartsGrid(QtWidgets.QWidget):
    """Compact tile grid showing fragment arrival state for the active assembled video frame."""

    def __init__(self, max_tiles=24, parent=None):
        super().__init__(parent)
        self._max_tiles = int(max_tiles)
        grid = QtWidgets.QGridLayout(self)
        grid.setContentsMargins(0, 2, 0, 2)
        grid.setSpacing(3)
        self._tiles = []
        cols = 12
        for i in range(self._max_tiles):
            lbl = QtWidgets.QLabel(str(i))
            lbl.setAlignment(QtCore.Qt.AlignCenter)
            lbl.setFixedSize(26, 20)
            lbl.setStyleSheet(
                'background:#0f172a; color:#475569; border:1px solid #1e293b; border-radius:3px; font-size:10px;'
            )
            grid.addWidget(lbl, i // cols, i % cols)
            self._tiles.append(lbl)

    def update_parts(self, count, received_indices, complete=False):
        cnt = max(0, int(count or 0))
        rec = set(received_indices or ())
        for i, lbl in enumerate(self._tiles):
            if cnt == 0 or i >= cnt:
                lbl.setStyleSheet(
                    'background:#0b1018; color:#334155; border:1px solid #1e293b; border-radius:3px; font-size:10px;'
                )
            elif complete or i in rec:
                lbl.setStyleSheet(
                    'background:#14532d; color:#dcfce7; border:1px solid #22c55e; border-radius:3px; font-size:10px; font-weight:700;'
                )
            else:
                lbl.setStyleSheet(
                    'background:#451a03; color:#fde68a; border:1px solid #f59e0b; border-radius:3px; font-size:10px; font-weight:600;'
                )


def _known_hosts_path():
    """Return a user-private known_hosts path under XDG_CACHE_HOME/ofdm-link."""
    cache_root = os.environ.get('XDG_CACHE_HOME') or os.path.join(os.path.expanduser('~'), '.cache')
    cache_dir = os.path.join(cache_root, 'ofdm-link')
    try:
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        os.chmod(cache_dir, 0o700)
    except OSError:
        cache_dir = os.path.join(tempfile.gettempdir(), f'ofdm-link-{os.getuid()}')
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        os.chmod(cache_dir, 0o700)
    kh_path = os.path.join(cache_dir, 'known_hosts')
    if not os.path.exists(kh_path):
        fd = os.open(kh_path, os.O_CREAT | os.O_WRONLY, 0o600)
        os.close(fd)
    return kh_path


class FpgaTelemetryPoller(threading.Thread):
    """Daemon thread maintaining one persistent SSH shell for AD9361 & dfe_rf telemetry."""

    _REMOTE_SHELL = (
        'PHY="";'
        'for d in /sys/bus/iio/devices/iio:device*; do '
        '  [ "$(cat $d/name 2>/dev/null)" = "ad9361-phy" ] && PHY="$d" && break; '
        'done;'
        'DDS=$(devmem 0x79024000 32 2>/dev/null || echo 0x0);'
        'MAGIC="0x0";'
        'if [ "$DDS" != "0x00090162" ]; then '
        '  MAGIC=$(devmem 0x43C00000 32 2>/dev/null || echo 0x0); '
        'fi;'
        'while IFS= read -r cmd; do '
        '  case "$cmd" in '
        '    Q) exit 0 ;; '
        '    W\\ *) set -- $cmd; devmem "$2" 32 "$3" >/dev/null 2>&1 || true ;; '
        '    R) MAGIC=$(devmem 0x43C00000 32 2>/dev/null || echo 0x0) ;; '
        '  esac;'
        '  ensm=$(cat $PHY/ensm_mode 2>/dev/null);'
        '  rssi=$(cat $PHY/in_voltage0_rssi 2>/dev/null);'
        '  rxg=$(cat $PHY/in_voltage0_hardwaregain 2>/dev/null);'
        '  txg=$(cat $PHY/out_voltage0_hardwaregain 2>/dev/null);'
        '  fs=$(cat $PHY/in_voltage_sampling_frequency 2>/dev/null);'
        '  rxlo=$(cat $PHY/out_altvoltage0_RX_LO_frequency 2>/dev/null);'
        '  txlo=$(cat $PHY/out_altvoltage1_TX_LO_frequency 2>/dev/null);'
        '  echo "ENSM=$ensm";'
        '  echo "RSSI=$rssi";'
        '  echo "RXG=$rxg";'
        '  echo "TXG=$txg";'
        '  echo "FS=$fs";'
        '  echo "RXLO=$rxlo";'
        '  echo "TXLO=$txlo";'
        '  echo "DDS=$DDS";'
        '  echo "MAGIC=$MAGIC";'
        '  if [ "$MAGIC" = "0x44464531" ]; then '
        '    ver=$(devmem 0x43C00004 32);'
        '    echo "VER=$ver";'
        '    echo "CTRL=$(devmem 0x43C0000C 32)";'
        '    echo "STATUS=$(devmem 0x43C0001C 32)";'
        '    echo "RX_PEAK=$(devmem 0x43C00020 32)";'
        '    echo "RX_CLIP=$(devmem 0x43C00024 32)";'
        '    echo "TX_PEAK=$(devmem 0x43C00028 32)";'
        '    echo "TX_CLIP=$(devmem 0x43C0002C 32)";'
        '    echo "RX_DC=$(devmem 0x43C00030 32)";'
        '    echo "RX_CNT=$(devmem 0x43C00034 32)";'
        '    echo "TX_CNT=$(devmem 0x43C00038 32)";'
        '    case "$ver" in '
        '      0x0002*|0X0002*) '
        '        echo "RX_PWR=$(devmem 0x43C0003C 32)";'
        '        echo "TX_PWR=$(devmem 0x43C00040 32)";;'
        '      0x0003*|0X0003*) '
        '        echo "RX_PWR=$(devmem 0x43C0003C 32)";'
        '        echo "TX_PWR=$(devmem 0x43C00040 32)";'
        '        echo "OFDM_CTRL=$(devmem 0x43C00050 32)";'
        '        echo "OFDM_STATUS=$(devmem 0x43C0005C 32)";'
        '        echo "OFDM_STF_CNT=$(devmem 0x43C00060 32)";'
        '        echo "OFDM_LTS_CNT=$(devmem 0x43C00064 32)";'
        '        echo "OFDM_HE_CNT=$(devmem 0x43C00068 32)";'
        '        echo "OFDM_LAST_CFO=$(devmem 0x43C0006C 32)";'
        '        echo "OFDM_OUT_SMP_CNT=$(devmem 0x43C00070 32)";;'
        '    esac;'
        '  fi;'
        '  echo "===END===";'
        'done'
    )

    def __init__(self, board_ip, user='root', password='analog', interval_s=1.0):
        super().__init__(name=f'fpga-poll-{board_ip}', daemon=True)
        self.board_ip = board_ip
        self.user = user
        self.password = password
        self.interval_s = float(interval_s)
        self._stop_ev = threading.Event()
        self._lock = threading.Lock()
        self._cmd_q = collections.deque()
        self._wake_ev = threading.Event()
        self._proc = None
        self._askpass_path = None
        self._atexit_registered = False
        self._failures = 0
        self._snapshot = {
            'connected': False,
            'has_dfe': False,
            'has_ofdm': False,
            'status_msg': f'Connecting to {board_ip}...',
            'values': {},
            'updated_mono': 0.0,
        }

    def _cleanup_askpass(self):
        path = getattr(self, '_askpass_path', None)
        self._askpass_path = None
        if path:
            try:
                if os.path.isfile(path):
                    os.unlink(path)
            except Exception:
                pass

    def __del__(self):
        try:
            self._cleanup_askpass()
        except Exception:
            pass

    def _ensure_askpass(self):
        if self._askpass_path and os.path.isfile(self._askpass_path):
            return self._askpass_path
        fd, path = tempfile.mkstemp(prefix='pluto-askpass-', suffix='.sh')
        try:
            os.write(fd, f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(self.password)}\n".encode('utf-8'))
        finally:
            os.close(fd)
        os.chmod(path, stat.S_IRUSR | stat.S_IXUSR)
        self._askpass_path = path
        if not self._atexit_registered:
            atexit.register(self._cleanup_askpass)
            self._atexit_registered = True
        return path

    def _ssh_env(self):
        env = os.environ.copy()
        env['SSH_ASKPASS'] = self._ensure_askpass()
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        return env

    def _ssh_base_cmd(self):
        return [
            'ssh',
            '-o', 'StrictHostKeyChecking=accept-new',
            '-o', f'UserKnownHostsFile={_known_hosts_path()}',
            '-o', 'ConnectTimeout=2',
            '-o', 'ServerAliveInterval=2',
            '-o', 'ServerAliveCountMax=2',
            '-o', 'LogLevel=ERROR',
            f'{self.user}@{self.board_ip}',
        ]

    def _open_proc(self):
        self._close_proc()
        self._proc = subprocess.Popen(
            self._ssh_base_cmd() + [self._REMOTE_SHELL],
            env=self._ssh_env(),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
            start_new_session=True,
        )

    def _close_proc(self):
        if self._proc is not None:
            try:
                if self._proc.stdin and not self._proc.stdin.closed:
                    self._proc.stdin.write('Q\n')
                    self._proc.stdin.flush()
            except Exception:
                pass
            try:
                self._proc.terminate()
                self._proc.wait(timeout=0.8)
            except Exception:
                try:
                    self._proc.kill()
                except Exception:
                    pass
            self._proc = None

    def _exchange(self, line_cmd):
        if self._proc is None or self._proc.poll() is not None:
            self._open_proc()
        self._proc.stdin.write(line_cmd + '\n')
        self._proc.stdin.flush()
        vals = {}
        while True:
            ln = self._proc.stdout.readline()
            if not ln:
                raise EOFError('Persistent SSH telemetry stream closed')
            s = ln.strip()
            if s == '===END===':
                break
            if '=' in s:
                k, v = s.split('=', 1)
                vals[k.strip()] = v.strip()
        return vals

    def write_csr(self, offset_hex, value_hex):
        addr = 0x43C00000 + int(offset_hex, 16)
        val = int(value_hex, 16)
        self._cmd_q.append(f'W 0x{addr:08X} 0x{val:08X}')
        self._wake_ev.set()
        return True

    def stop(self):
        self._stop_ev.set()
        self._wake_ev.set()
        if self.is_alive():
            self.join(timeout=1.5)
        self._close_proc()
        self._cleanup_askpass()

    def get_snapshot(self):
        with self._lock:
            return {
                'connected': self._snapshot['connected'],
                'has_dfe': self._snapshot['has_dfe'],
                'has_ofdm': self._snapshot.get('has_ofdm', False),
                'status_msg': self._snapshot['status_msg'],
                'values': dict(self._snapshot['values']),
                'updated_mono': self._snapshot['updated_mono'],
            }

    def run(self):
        while not self._stop_ev.is_set():
            self._wake_ev.clear()
            try:
                cmd = self._cmd_q.popleft() if self._cmd_q else 'P'
                vals = self._exchange(cmd)
                if 'ENSM' in vals:
                    has_dfe = vals.get('MAGIC', '').upper() == '0X44464531'
                    ver_str = vals.get('VER', '')
                    has_ofdm = has_dfe and ver_str.upper().startswith('0X0003')
                    self._failures = 0
                    if has_ofdm:
                        profile_msg = f'Connected to {self.board_ip} | PL profile: ofdm_phy ({ver_str})'
                    elif has_dfe:
                        profile_msg = f'Connected to {self.board_ip} | PL profile: dfe_rf (0x44464531)'
                    else:
                        profile_msg = f'Connected to {self.board_ip} | PL profile: bypass / vendor (no user_slot_0 CSR at 0x43C00000)'
                    snap = {
                        'connected': True,
                        'has_dfe': has_dfe,
                        'has_ofdm': has_ofdm,
                        'status_msg': profile_msg,
                        'values': vals,
                        'updated_mono': time.monotonic(),
                    }
                    with self._lock:
                        self._snapshot = snap
                else:
                    raise RuntimeError('Incomplete telemetry frame')
            except Exception as exc:
                self._close_proc()
                self._failures += 1
                with self._lock:
                    self._snapshot['connected'] = False
                    self._snapshot['status_msg'] = f'SSH poll error ({self._failures}): {exc}'

            if self._cmd_q and not self._stop_ev.is_set():
                continue
            wait_s = 10.0 if self._failures >= 3 else self.interval_s
            self._wake_ev.wait(wait_s)


def _decode_s16_pair(hex_str):
    try:
        v = int(hex_str, 16)
    except (TypeError, ValueError):
        return (0, 0)
    lo = v & 0xFFFF
    hi = (v >> 16) & 0xFFFF
    if lo & 0x8000:
        lo -= 0x10000
    if hi & 0x8000:
        hi -= 0x10000
    return (lo, hi)


def _decode_u16_pair(hex_str):
    try:
        v = int(hex_str, 16)
    except (TypeError, ValueError):
        return (0, 0)
    return (v & 0xFFFF, (v >> 16) & 0xFFFF)


def _decode_s32(hex_str):
    try:
        v = int(hex_str, 16) & 0xFFFFFFFF
    except (TypeError, ValueError):
        return 0
    return v - 0x100000000 if (v & 0x80000000) else v


class FpgaHardwareTab(QtWidgets.QWidget):
    """Stage E FPGA & AD9361 hardware inspector tab with optional dfe_rf CSR controls."""

    def __init__(self, uri, role='rx', enabled=True, parent=None):
        super().__init__(parent)
        self._uri = str(uri or '')
        self._role = role
        self._ip = _extract_ip_from_uri(self._uri)
        self._poller = None
        if enabled and self._ip:
            self._poller = FpgaTelemetryPoller(self._ip)
            self._poller.start()

        root = QtWidgets.QVBoxLayout(self)
        root.setContentsMargins(10, 10, 10, 10)
        root.setSpacing(10)

        self._banner = QtWidgets.QLabel(
            f'Target: {self._uri}  |  ' + (
                'Hardware telemetry disabled (--no-fpga-telemetry)' if not enabled else
                f'Polling {self._ip} @ 1 Hz...' if self._ip else 'Non-IP URI (hardware SSH polling disabled)'
            )
        )
        self._banner.setWordWrap(True)
        self._banner.setStyleSheet(
            'background:#111824; color:#e2e8f0; border:1px solid #334155; '
            'border-radius:6px; padding:8px; font-weight:600; font-size:12px;'
        )
        root.addWidget(self._banner)

        cards_row = QtWidgets.QHBoxLayout()
        cards_row.setSpacing(10)
        self._rf_card = StageCard(
            'AD9361 RFIC Telemetry',
            ['ENSM Mode', 'RX / TX LO', 'Sample Rate', 'RX Gain', 'TX Atten', 'AD9361 RSSI'],
        )
        self._dfe_card = StageCard(
            'PlutoSky PL user_slot_0 (@0x43C00000)',
            ['Profile / MAGIC', 'CTRL / STATUS', 'RX Peak (I, Q)', 'RX Clip Count',
             'TX Peak (I, Q)', 'TX Clip Count', 'RX DC Est (I, Q)',
             'RX / TX Power', 'Sample Counters'],
        )
        self._ofdm_card = StageCard(
            'OFDM PHY Telemetry (@0x43C00050)',
            ['OFDM_CTRL / STATUS', 'Sync / Gate Flags', 'STF / LTS / HE Cnt',
             'Last LTS Score', 'Last CFO (BAM20 / Hz)', 'Gated Out Samples'],
        )
        self._ofdm_card.setVisible(False)
        cards_row.addWidget(self._rf_card, 1)
        cards_row.addWidget(self._dfe_card, 1)
        cards_row.addWidget(self._ofdm_card, 1)
        root.addLayout(cards_row)

        ctrl_box = QtWidgets.QGroupBox('dfe_rf Hardware Controls (0x43C00000)')
        ctrl_box.setStyleSheet(
            'QGroupBox { background:#111824; color:#e2e8f0; border:1px solid #2a3648; '
            'border-radius:6px; margin-top:10px; padding-top:8px; font-weight:600; font-size:12px; }'
            'QGroupBox::title { subcontrol-origin: margin; left:10px; padding:0 4px; color:#93c5fd; }'
        )
        btn_row = QtWidgets.QHBoxLayout(ctrl_box)
        self._btns = []
        specs = [
            ('Clear Stats (STAT_CLR)', '0x18', '0x00000001'),
            ('Safe Bypass (0x83)', '0x0C', '0x00000083'),
            ('RX DC Blocker (0x86)', '0x0C', '0x00000086'),
            ('TX Rect Clip (0x89)', '0x0C', '0x00000089'),
            ('TX Polar CFR (0x289)', '0x0C', '0x00000289'),
            ('TX Smooth Mute (0xC81)', '0x0C', '0x00000C81'),
            ('TX Unmute (0x481)', '0x0C', '0x00000481'),
        ]
        for label, off, val in specs:
            btn = QtWidgets.QPushButton(label)
            btn.setEnabled(False)
            btn.setStyleSheet(
                'QPushButton { background:#1e293b; color:#f8fafc; border:1px solid #475569; '
                'border-radius:5px; padding:6px 10px; font-size:11px; font-weight:600; }'
                'QPushButton:hover:enabled { background:#334155; }'
                'QPushButton:disabled { background:#0f172a; color:#475569; border-color:#1e293b; }'
            )
            btn.clicked.connect(lambda _chk=False, o=off, v=val: self._send_csr(o, v))
            btn_row.addWidget(btn)
            self._btns.append(btn)
        root.addWidget(ctrl_box)

        self._ofdm_ctrl_box = QtWidgets.QGroupBox('ofdm_phy Hardware Controls (0x43C00050)')
        self._ofdm_ctrl_box.setStyleSheet(ctrl_box.styleSheet())
        ofdm_btn_row = QtWidgets.QHBoxLayout(self._ofdm_ctrl_box)
        self._ofdm_btns = []
        ofdm_specs = [
            ('Monitor Only (0x01)', '0x50', '0x00000001'),
            ('Gate + CFO (0x07)', '0x50', '0x00000007'),
            ('Gate + CFO + Tag (0x17)', '0x50', '0x00000017'),
            ('Gate + CFO + HE (0x27)', '0x50', '0x00000027'),
            ('Gate + FFT Out (0x0F)', '0x50', '0x0000000F'),
        ]
        for label, off, val in ofdm_specs:
            btn = QtWidgets.QPushButton(label)
            btn.setEnabled(False)
            btn.setStyleSheet(self._btns[0].styleSheet())
            btn.clicked.connect(lambda _chk=False, o=off, v=val: self._send_csr(o, v))
            ofdm_btn_row.addWidget(btn)
            self._ofdm_btns.append(btn)
        self._ofdm_ctrl_box.setVisible(False)
        root.addWidget(self._ofdm_ctrl_box)
        root.addStretch(1)

    def _send_csr(self, off_hex, val_hex):
        if self._poller is not None:
            self._poller.write_csr(off_hex, val_hex)

    def latest_snapshot(self):
        return self._poller.get_snapshot() if self._poller is not None else {
            'connected': False,
            'has_dfe': False,
            'has_ofdm': False,
            'status_msg': 'Hardware telemetry disabled',
            'values': {},
            'updated_mono': 0.0,
        }

    def refresh(self):
        if self._poller is None:
            return None
        snap = self._poller.get_snapshot()
        self._banner.setText(f'Target: {self._uri}  |  {snap["status_msg"]}')
        vals = snap['values']
        if snap['connected']:
            self._rf_card.set_value('ENSM Mode', vals.get('ENSM', '--'))
            try:
                rx_ghz = int(vals.get('RXLO', '0')) / 1e9
                tx_ghz = int(vals.get('TXLO', '0')) / 1e9
                lo_txt = f'{rx_ghz:.4f} / {tx_ghz:.4f} GHz'
            except ValueError:
                lo_txt = '--'
            self._rf_card.set_value('RX / TX LO', lo_txt)
            try:
                fs_msps = int(vals.get('FS', '0')) / 1e6
                fs_txt = f'{fs_msps:.3f} MSPS'
            except ValueError:
                fs_txt = vals.get('FS', '--')
            self._rf_card.set_value('Sample Rate', fs_txt)
            self._rf_card.set_value('RX Gain', vals.get('RXG', '--'))
            self._rf_card.set_value('TX Atten', vals.get('TXG', '--'))
            self._rf_card.set_value('AD9361 RSSI', vals.get('RSSI', '--'))

        has_dfe = snap['has_dfe']
        has_ofdm = snap.get('has_ofdm', False)
        for btn in self._btns:
            btn.setEnabled(has_dfe)
        self._ofdm_card.setVisible(has_ofdm)
        self._ofdm_ctrl_box.setVisible(has_ofdm)
        for btn in self._ofdm_btns:
            btn.setEnabled(has_ofdm)
        if has_dfe:
            profile_name = 'ofdm_phy' if has_ofdm else 'dfe_rf'
            self._dfe_card.set_value('Profile / MAGIC', f"{profile_name} ({vals.get('MAGIC', '--')}, ver {vals.get('VER', '--')})")
            self._dfe_card.set_value('CTRL / STATUS', f"{vals.get('CTRL', '--')} / {vals.get('STATUS', '--')}")
            rx_pi, rx_pq = _decode_u16_pair(vals.get('RX_PEAK', '0'))
            tx_pi, tx_pq = _decode_u16_pair(vals.get('TX_PEAK', '0'))
            dc_i, dc_q = _decode_s16_pair(vals.get('RX_DC', '0'))
            try:
                rx_clip = int(vals.get('RX_CLIP', '0'), 16)
                tx_clip = int(vals.get('TX_CLIP', '0'), 16)
                rx_cnt = int(vals.get('RX_CNT', '0'), 16)
                tx_cnt = int(vals.get('TX_CNT', '0'), 16)
            except ValueError:
                rx_clip = tx_clip = rx_cnt = tx_cnt = 0
            self._dfe_card.set_value('RX Peak (I, Q)', f'({rx_pi}, {rx_pq}) LSB')
            self._dfe_card.set_value('RX Clip Count', f'{rx_clip:,} ({vals.get("RX_CLIP", "0")})')
            self._dfe_card.set_value('TX Peak (I, Q)', f'({tx_pi}, {tx_pq}) raw')
            self._dfe_card.set_value('TX Clip Count', f'{tx_clip:,} ({vals.get("TX_CLIP", "0")})')
            self._dfe_card.set_value('RX DC Est (I, Q)', f'({dc_i:+d}, {dc_q:+d}) LSB')
            if 'RX_PWR' in vals and 'TX_PWR' in vals:
                try:
                    rx_p = int(vals['RX_PWR'], 16)
                    tx_p = int(vals['TX_PWR'], 16)
                    fs_pwr = 2048.0 * 2048.0
                    rx_db = 10.0 * math.log10(max(rx_p, 1) / fs_pwr)
                    tx_db = 10.0 * math.log10(max(tx_p, 1) / fs_pwr)
                    self._dfe_card.set_value('RX / TX Power', f'{rx_db:.1f} / {tx_db:.1f} dBFS')
                except ValueError:
                    self._dfe_card.set_value('RX / TX Power', '--')
            else:
                self._dfe_card.set_value('RX / TX Power', 'N/A (v1 CSR)')
            self._dfe_card.set_value('Sample Counters', f'RX {rx_cnt:,} | TX {tx_cnt:,}')
            if has_ofdm:
                try:
                    ofdm_st = int(vals.get('OFDM_STATUS', '0'), 16)
                    stf_cnt = int(vals.get('OFDM_STF_CNT', '0'), 16)
                    lts_cnt = int(vals.get('OFDM_LTS_CNT', '0'), 16)
                    he_cnt = int(vals.get('OFDM_HE_CNT', '0'), 16)
                    out_smp = int(vals.get('OFDM_OUT_SMP_CNT', '0'), 16)
                except ValueError:
                    ofdm_st = stf_cnt = lts_cnt = he_cnt = out_smp = 0
                stf_act = (ofdm_st >> 0) & 1
                lts_lck = (ofdm_st >> 1) & 1
                gate_bsy = (ofdm_st >> 2) & 1
                he_flg = (ofdm_st >> 3) & 1
                lts_score = (ofdm_st >> 4) & 0xFFFF
                cfo_bam = _decode_s32(vals.get('OFDM_LAST_CFO', '0'))
                try:
                    fs_hz = int(vals.get('FS', '20000000') or 20000000)
                except ValueError:
                    fs_hz = 20000000
                cfo_hz = (cfo_bam / 1048576.0) * fs_hz
                self._ofdm_card.set_value(
                    'OFDM_CTRL / STATUS',
                    f"{vals.get('OFDM_CTRL', '--')} / {vals.get('OFDM_STATUS', '--')}",
                )
                self._ofdm_card.set_value(
                    'Sync / Gate Flags',
                    f'STF={stf_act} LTS={lts_lck} GATE={gate_bsy} HE_RLSIG={he_flg}',
                )
                self._ofdm_card.set_value(
                    'STF / LTS / HE Cnt',
                    f'{stf_cnt:,} / {lts_cnt:,} / {he_cnt:,}',
                )
                self._ofdm_card.set_value('Last LTS Score', f'{lts_score:,} (0x{lts_score:04X})')
                self._ofdm_card.set_value('Last CFO (BAM20 / Hz)', f'{cfo_bam:+d} ({cfo_hz:+,.0f} Hz)')
                self._ofdm_card.set_value('Gated Out Samples', f'{out_smp:,}')
        elif snap['connected']:
            self._dfe_card.set_value('Profile / MAGIC', f"bypass / vendor ({vals.get('MAGIC', 'N/A')})")
            for k in ('CTRL / STATUS', 'RX Peak (I, Q)', 'RX Clip Count',
                      'TX Peak (I, Q)', 'TX Clip Count', 'RX DC Est (I, Q)',
                      'RX / TX Power', 'Sample Counters'):
                self._dfe_card.set_value(k, 'N/A (no user_slot_0 CSR)')
        return snap

    def stop(self):
        if self._poller is not None:
            self._poller.stop()
