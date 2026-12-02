"""Shared GNU Radio probes and PyQt5 stage-inspector widgets for QPSK live-video demo."""
import math
import os
import re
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


class FpgaTelemetryPoller(threading.Thread):
    """Daemon thread polling AD9361 sysfs and optional dfe_rf @0x43C00000 CSRs via SSH."""

    _REMOTE_PROBE_CMD = (
        'ensm=$(cat /sys/bus/iio/devices/iio:device0/ensm_mode 2>/dev/null);'
        'rssi=$(cat /sys/bus/iio/devices/iio:device0/in_voltage0_rssi 2>/dev/null);'
        'rxg=$(cat /sys/bus/iio/devices/iio:device0/in_voltage0_hardwaregain 2>/dev/null);'
        'txg=$(cat /sys/bus/iio/devices/iio:device0/out_voltage0_hardwaregain 2>/dev/null);'
        'fs=$(cat /sys/bus/iio/devices/iio:device0/in_voltage_sampling_frequency 2>/dev/null);'
        'rxlo=$(cat /sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_frequency 2>/dev/null);'
        'txlo=$(cat /sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_frequency 2>/dev/null);'
        'magic=$(devmem 0x43C00000 32 2>/dev/null);'
        'echo "ENSM=$ensm";'
        'echo "RSSI=$rssi";'
        'echo "RXG=$rxg";'
        'echo "TXG=$txg";'
        'echo "FS=$fs";'
        'echo "RXLO=$rxlo";'
        'echo "TXLO=$txlo";'
        'echo "MAGIC=$magic";'
        'if [ "$magic" = "0x44464531" ]; then '
        '  echo "VER=$(devmem 0x43C00004 32)";'
        '  echo "CTRL=$(devmem 0x43C0000C 32)";'
        '  echo "STATUS=$(devmem 0x43C0001C 32)";'
        '  echo "RX_PEAK=$(devmem 0x43C00020 32)";'
        '  echo "RX_CLIP=$(devmem 0x43C00024 32)";'
        '  echo "TX_PEAK=$(devmem 0x43C00028 32)";'
        '  echo "TX_CLIP=$(devmem 0x43C0002C 32)";'
        '  echo "RX_DC=$(devmem 0x43C00030 32)";'
        '  echo "RX_CNT=$(devmem 0x43C00034 32)";'
        '  echo "TX_CNT=$(devmem 0x43C00038 32)";'
        'fi'
    )

    def __init__(self, board_ip, user='root', password='analog', interval_s=1.0):
        super().__init__(name=f'fpga-poll-{board_ip}', daemon=True)
        self.board_ip = board_ip
        self.user = user
        self.password = password
        self.interval_s = float(interval_s)
        self._stop_ev = threading.Event()
        self._lock = threading.Lock()
        self._askpass_path = None
        self._failures = 0
        self._snapshot = {
            'connected': False,
            'has_dfe': False,
            'status_msg': f'Connecting to {board_ip}...',
            'values': {},
            'updated_mono': 0.0,
        }

    def _ensure_askpass(self):
        if self._askpass_path and os.path.isfile(self._askpass_path):
            return self._askpass_path
        fd, path = tempfile.mkstemp(prefix='pluto-askpass-', suffix='.sh')
        os.write(fd, f'#!/bin/sh\necho "{self.password}"\n'.encode())
        os.close(fd)
        os.chmod(path, stat.S_IRUSR | stat.S_IXUSR)
        self._askpass_path = path
        return path

    def _ssh_env(self):
        env = os.environ.copy()
        env['SSH_ASKPASS'] = self._ensure_askpass()
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        env['DISPLAY'] = env.get('DISPLAY') or ':0'
        return env

    def _run_ssh(self, remote_cmd, timeout_s=4.0):
        cmd = [
            'ssh',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'ConnectTimeout=2',
            '-o', 'LogLevel=ERROR',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            f'{self.user}@{self.board_ip}',
            remote_cmd,
        ]
        return subprocess.run(
            cmd,
            env=self._ssh_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout_s,
            start_new_session=True,
        )

    def write_csr(self, offset_hex, value_hex):
        cmd = f'devmem $(printf "0x%08X" $((0x43C00000 + {offset_hex}))) 32 {value_hex}'
        try:
            res = self._run_ssh(cmd, timeout_s=4.0)
            return res.returncode == 0
        except Exception:
            return False

    def stop(self):
        self._stop_ev.set()
        self.join(timeout=1.5)
        if self._askpass_path and os.path.isfile(self._askpass_path):
            try:
                os.unlink(self._askpass_path)
            except OSError:
                pass
            self._askpass_path = None

    def get_snapshot(self):
        with self._lock:
            return {
                'connected': self._snapshot['connected'],
                'has_dfe': self._snapshot['has_dfe'],
                'status_msg': self._snapshot['status_msg'],
                'values': dict(self._snapshot['values']),
                'updated_mono': self._snapshot['updated_mono'],
            }

    def run(self):
        while not self._stop_ev.is_set():
            try:
                res = self._run_ssh(self._REMOTE_PROBE_CMD, timeout_s=4.0)
                if res.returncode == 0 and 'ENSM=' in res.stdout:
                    vals = {}
                    for line in res.stdout.splitlines():
                        if '=' in line:
                            k, v = line.split('=', 1)
                            vals[k.strip()] = v.strip()
                    has_dfe = vals.get('MAGIC', '').upper() == '0X44464531'
                    self._failures = 0
                    snap = {
                        'connected': True,
                        'has_dfe': has_dfe,
                        'status_msg': (
                            f'Connected to {self.board_ip} | PL profile: dfe_rf (0x44464531)'
                            if has_dfe else
                            f'Connected to {self.board_ip} | PL profile: bypass / vendor (no user_slot_0 CSR at 0x43C00000)'
                        ),
                        'values': vals,
                        'updated_mono': time.monotonic(),
                    }
                    with self._lock:
                        self._snapshot = snap
                else:
                    self._failures += 1
                    err = (res.stderr or res.stdout or f'rc={res.returncode}').strip().splitlines()[-1:] or ['SSH failed']
                    with self._lock:
                        self._snapshot['connected'] = False
                        self._snapshot['status_msg'] = f'SSH poll error ({self._failures}): {err[0]}'
            except Exception as exc:
                self._failures += 1
                with self._lock:
                    self._snapshot['connected'] = False
                    self._snapshot['status_msg'] = f'SSH poll error ({self._failures}): {exc}'

            wait_s = 10.0 if self._failures >= 3 else self.interval_s
            self._stop_ev.wait(wait_s)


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
             'TX Peak (I, Q)', 'TX Clip Count', 'RX DC Est (I, Q)', 'Sample Counters'],
        )
        cards_row.addWidget(self._rf_card, 1)
        cards_row.addWidget(self._dfe_card, 1)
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
            ('Safe Bypass (CTRL=0x83)', '0x0C', '0x00000083'),
            ('Enable RX DC Blocker (0x86)', '0x0C', '0x00000086'),
            ('Enable TX Clipper (0x89)', '0x0C', '0x00000089'),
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
        root.addStretch(1)

    def _send_csr(self, off_hex, val_hex):
        if self._poller is not None:
            threading.Thread(
                target=self._poller.write_csr,
                args=(off_hex, val_hex),
                daemon=True,
            ).start()

    def latest_snapshot(self):
        return self._poller.get_snapshot() if self._poller is not None else {
            'connected': False,
            'has_dfe': False,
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
        for btn in self._btns:
            btn.setEnabled(has_dfe)
        if has_dfe:
            self._dfe_card.set_value('Profile / MAGIC', f"dfe_rf ({vals.get('MAGIC', '--')}, ver {vals.get('VER', '--')})")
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
            self._dfe_card.set_value('Sample Counters', f'RX {rx_cnt:,} | TX {tx_cnt:,}')
        elif snap['connected']:
            self._dfe_card.set_value('Profile / MAGIC', f"bypass / vendor ({vals.get('MAGIC', 'N/A')})")
            for k in ('CTRL / STATUS', 'RX Peak (I, Q)', 'RX Clip Count',
                      'TX Peak (I, Q)', 'TX Clip Count', 'RX DC Est (I, Q)', 'Sample Counters'):
                self._dfe_card.set_value(k, 'N/A (no user_slot_0 CSR)')
        return snap

    def stop(self):
        if self._poller is not None:
            self._poller.stop()
