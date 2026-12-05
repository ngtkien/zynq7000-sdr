#!/usr/bin/env python3
"""Burst OFDM RF link driver using ctypes against libiio.so and ofdm_phy v3.2..v4.2 CSRs.

Hardware mapping (default PlutoSky 7020 two-board bench):
  - TX board (.201): cf-ad9361-dds-core-lpc, ch0 voltage0 (I) + voltage1 (Q) int16
    with 12-bit DAC words in [15:4] and trailing 0+0j idle pad.
  - RX board (.200): cf-ad9361-lpc, ch0 voltage0 (I) + voltage1 (Q) int16,
    CTRL=0x00000084, OFDM_FRAME_CFG=(pre_ltf << 16) | frame_samples,
    OFDM_CTRL=0x00000017 (v3.2), 0x00000117 (v4.0/v4.1), or 0x00000917 (v4.2 + SFO).
"""
import argparse
import atexit
import ctypes
import ctypes.util
import json
import os
import shlex
import shutil
import stat
import subprocess
import tempfile
import threading
import time
from pathlib import Path

import numpy as np

import ofdm_phy_host as phy


def _ip_from_env(ip_var: str, uri_var: str, fallback: str) -> str:
    val = os.environ.get(ip_var, '').strip()
    if val:
        return val[3:] if val.startswith('ip:') else val
    uri = os.environ.get(uri_var, '').strip()
    if uri:
        return uri[3:] if uri.startswith('ip:') else uri
    return fallback


DEFAULT_TX_IP = _ip_from_env('TX_IP', 'TX_URI', '192.168.5.201')
DEFAULT_RX_IP = _ip_from_env('RX_IP', 'RX_URI', '192.168.5.200')

CSR_BASE = 0x43C00000
REG_MAGIC = 0x00
REG_VERSION = 0x04
REG_CTRL = 0x0C
REG_STAT_CTRL = 0x18
REG_STATUS = 0x1C
REG_RX_SAMPLE_CNT = 0x34
REG_TX_SAMPLE_CNT = 0x38
REG_RX_PWR_AVG = 0x3C
REG_TX_PWR_AVG = 0x40
REG_OFDM_CTRL = 0x50
REG_OFDM_THRESH = 0x54
REG_OFDM_FRAME_CFG = 0x58
REG_OFDM_STATUS = 0x5C
REG_OFDM_STF_CNT = 0x60
REG_OFDM_LTS_CNT = 0x64
REG_OFDM_HE_CNT = 0x68
REG_OFDM_LAST_CFO = 0x6C
REG_OFDM_OUT_SMP_CNT = 0x70
REG_OFDM_LSIG_CNT = 0x74
REG_OFDM_FCS_OK_CNT = 0x78
REG_OFDM_FCS_BAD_CNT = 0x7C
REG_OFDM_LAST_SIG = 0x80
REG_OFDM_PKT_FIFO_STATUS = 0x84
REG_OFDM_SFO_STATUS = 0x88

SAFE_CTRL_RESET = 0x00000083
SAFE_OFDM_CTRL_RESET = 0x00000001
SAFE_OFDM_CTRL_V4_RESET = 0x00000101
SAFE_OFDM_CTRL_V4_2_RESET = 0x00000901
SAFE_OFDM_FRAME_CFG_RESET = 0x00A00320

RX_CTRL_DC_EN = 0x00000084
RX_OFDM_CTRL_GATED_TAG = 0x00000017
RX_OFDM_CTRL_V4_DEC = 0x00000117
RX_OFDM_CTRL_V4_2_DEC = 0x00000917
V4_DEC_MIN_VERSION = 0x00040002
V4_SFO_MIN_VERSION = 0x00040202

_RATE_CODE_TO_MBPS = {
    0xB: 6, 0xF: 9, 0xA: 12, 0xE: 18,
    0x9: 24, 0xD: 36, 0x8: 48, 0xC: 54,
}


def _s32(val: int) -> int:
    val &= 0xFFFFFFFF
    return val - 0x100000000 if (val & 0x80000000) else val


def _s16(val: int) -> int:
    val &= 0xFFFF
    return val - 0x10000 if (val & 0x8000) else val


def _s8(val: int) -> int:
    val &= 0xFF
    return val - 0x100 if (val & 0x80) else val


def _safe_ofdm_ctrl_for_version(ver: int) -> int:
    if ver >= V4_SFO_MIN_VERSION:
        return SAFE_OFDM_CTRL_V4_2_RESET
    if ver >= V4_DEC_MIN_VERSION:
        return SAFE_OFDM_CTRL_V4_RESET
    return SAFE_OFDM_CTRL_RESET


class LibIIO:
    """Thin ctypes binding to libiio.so."""

    def __init__(self):
        lib_path = ctypes.util.find_library('iio') or 'libiio.so.0'
        try:
            self.lib = ctypes.CDLL(lib_path)
        except OSError:
            self.lib = ctypes.CDLL('libiio.so')

        vp = ctypes.c_void_p
        cp = ctypes.c_char_p

        self.lib.iio_create_network_context.argtypes = [cp]
        self.lib.iio_create_network_context.restype = vp

        self.lib.iio_context_destroy.argtypes = [vp]
        self.lib.iio_context_destroy.restype = None

        self.lib.iio_context_set_timeout.argtypes = [vp, ctypes.c_uint]
        self.lib.iio_context_set_timeout.restype = ctypes.c_int

        self.lib.iio_context_find_device.argtypes = [vp, cp]
        self.lib.iio_context_find_device.restype = vp

        self.lib.iio_device_find_channel.argtypes = [vp, cp, ctypes.c_bool]
        self.lib.iio_device_find_channel.restype = vp

        self.lib.iio_device_attr_write.argtypes = [vp, cp, cp]
        self.lib.iio_device_attr_write.restype = ctypes.c_ssize_t

        self.lib.iio_device_attr_write_longlong.argtypes = [vp, cp, ctypes.c_longlong]
        self.lib.iio_device_attr_write_longlong.restype = ctypes.c_int

        self.lib.iio_device_attr_write_bool.argtypes = [vp, cp, ctypes.c_bool]
        self.lib.iio_device_attr_write_bool.restype = ctypes.c_int

        self.lib.iio_channel_attr_write.argtypes = [vp, cp, cp]
        self.lib.iio_channel_attr_write.restype = ctypes.c_ssize_t

        self.lib.iio_channel_attr_write_longlong.argtypes = [vp, cp, ctypes.c_longlong]
        self.lib.iio_channel_attr_write_longlong.restype = ctypes.c_int

        self.lib.iio_channel_attr_write_bool.argtypes = [vp, cp, ctypes.c_bool]
        self.lib.iio_channel_attr_write_bool.restype = ctypes.c_int

        self.lib.iio_channel_attr_write_double.argtypes = [vp, cp, ctypes.c_double]
        self.lib.iio_channel_attr_write_double.restype = ctypes.c_int

        self.lib.iio_channel_enable.argtypes = [vp]
        self.lib.iio_channel_enable.restype = None

        self.lib.iio_channel_disable.argtypes = [vp]
        self.lib.iio_channel_disable.restype = None

        self.lib.iio_device_set_kernel_buffers_count.argtypes = [vp, ctypes.c_uint]
        self.lib.iio_device_set_kernel_buffers_count.restype = ctypes.c_int

        self.lib.iio_device_create_buffer.argtypes = [vp, ctypes.c_size_t, ctypes.c_bool]
        self.lib.iio_device_create_buffer.restype = vp

        self.lib.iio_buffer_destroy.argtypes = [vp]
        self.lib.iio_buffer_destroy.restype = None

        self.lib.iio_buffer_cancel.argtypes = [vp]
        self.lib.iio_buffer_cancel.restype = None

        self.lib.iio_buffer_refill.argtypes = [vp]
        self.lib.iio_buffer_refill.restype = ctypes.c_ssize_t

        self.lib.iio_buffer_push.argtypes = [vp]
        self.lib.iio_buffer_push.restype = ctypes.c_ssize_t

        self.lib.iio_buffer_start.argtypes = [vp]
        self.lib.iio_buffer_start.restype = vp

        self.lib.iio_buffer_end.argtypes = [vp]
        self.lib.iio_buffer_end.restype = vp

        self.lib.iio_buffer_step.argtypes = [vp]
        self.lib.iio_buffer_step.restype = ctypes.c_ssize_t


_IIO = None
_IIO_LOCK = threading.Lock()


def get_libiio() -> LibIIO:
    """Lazily bind libiio.so via ctypes so --help works without libiio installed."""
    global _IIO
    if _IIO is None:
        with _IIO_LOCK:
            if _IIO is None:
                _IIO = LibIIO()
    return _IIO


def _project_known_hosts() -> Path:
    """Return a writable, project-local known_hosts file path."""
    override = os.environ.get('OFDM_SSH_KNOWN_HOSTS', '').strip()
    if override:
        p = Path(override)
        p.parent.mkdir(parents=True, exist_ok=True)
        return p
    local_cache = Path(__file__).resolve().parent / '.cache'
    try:
        local_cache.mkdir(parents=True, exist_ok=True)
        os.chmod(local_cache, 0o700)
        return local_cache / 'known_hosts'
    except OSError:
        xdg = os.environ.get('XDG_CACHE_HOME', '').strip()
        base = Path(xdg) if (xdg and os.path.isabs(xdg)) else (Path.home() / '.cache')
        user_cache = base / 'ofdm-ota'
        user_cache.mkdir(parents=True, exist_ok=True)
        os.chmod(user_cache, 0o700)
        return user_cache / 'known_hosts'


class BoardCSR:
    """SSH devmem helper for PlutoSky user_slot_ofdm_phy (@0x43C00000)."""

    def __init__(self, ip: str, user: str = 'root', password: str = 'analog'):
        self.ip = ip.replace('ip:', '')
        self.user = user
        self.password = password
        self._rx_cnt_base = None
        self._version = None
        self._ssh_lock = threading.Lock()
        self._known_hosts = _project_known_hosts()
        self._mux_dir = tempfile.mkdtemp(prefix='ofdm_ssh_')
        self._mux_path = os.path.join(self._mux_dir, 'mux.sock')
        self._closed = False
        atexit.register(self.close)

    def _base_ssh_opts(self):
        return [
            '-o', 'StrictHostKeyChecking=accept-new',
            '-o', f'UserKnownHostsFile={self._known_hosts}',
            '-o', 'ConnectTimeout=4',
            '-o', 'LogLevel=ERROR',
            '-o', 'PreferredAuthentications=publickey,password',
        ]

    def _run_with_askpass(self, argv, timeout_s: float = 6.0, detach: bool = False):
        env = os.environ.copy()
        tmp_ask = None
        if not env.get('SSH_ASKPASS'):
            fd, tmp_ask = tempfile.mkstemp(prefix='ofdm_ask_', dir=self._mux_dir)
            try:
                with os.fdopen(fd, 'w') as fh:
                    fh.write(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(self.password)}\n")
                os.chmod(tmp_ask, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
            except Exception:
                if os.path.exists(tmp_ask):
                    os.unlink(tmp_ask)
                raise
            env['SSH_ASKPASS'] = tmp_ask
        env.setdefault('SSH_ASKPASS_REQUIRE', 'force')
        try:
            if detach:
                return subprocess.run(
                    argv,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=timeout_s,
                    check=True,
                )
            return subprocess.run(
                argv,
                env=env,
                capture_output=True,
                text=True,
                timeout=timeout_s,
                check=True,
            )
        finally:
            if tmp_ask and os.path.exists(tmp_ask):
                os.unlink(tmp_ask)

    def _mux_alive(self) -> bool:
        if not os.path.exists(self._mux_path):
            return False
        res = subprocess.run(
            ['ssh', '-S', self._mux_path, '-O', 'check', f'{self.user}@{self.ip}'],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        )
        return res.returncode == 0

    def _ensure_mux(self) -> bool:
        if self._closed:
            return False
        if self._mux_alive():
            return True
        if os.path.exists(self._mux_path):
            try:
                os.unlink(self._mux_path)
            except OSError:
                pass
        try:
            self._run_with_askpass(
                [
                    'ssh', '-fMN',
                    '-S', self._mux_path,
                    '-o', 'ControlPersist=30',
                    *self._base_ssh_opts(),
                    f'{self.user}@{self.ip}',
                ],
                timeout_s=6.0,
                detach=True,
            )
            return self._mux_alive()
        except Exception:
            return False

    def _run_ssh(self, cmd: str) -> str:
        with self._ssh_lock:
            if self._ensure_mux():
                try:
                    res = subprocess.run(
                        [
                            'ssh',
                            '-S', self._mux_path,
                            '-o', 'ControlMaster=no',
                            '-o', 'ConnectTimeout=4',
                            '-o', 'LogLevel=ERROR',
                            f'{self.user}@{self.ip}',
                            cmd,
                        ],
                        capture_output=True,
                        text=True,
                        timeout=5.0,
                        check=True,
                    )
                    return res.stdout.strip()
                except Exception:
                    try:
                        if os.path.exists(self._mux_path):
                            os.unlink(self._mux_path)
                    except OSError:
                        pass
            res = self._run_with_askpass(
                [
                    'ssh',
                    *self._base_ssh_opts(),
                    f'{self.user}@{self.ip}',
                    cmd,
                ],
                timeout_s=6.0,
                detach=False,
            )
            return res.stdout.strip()

    def close(self):
        if self._closed:
            return
        self._closed = True
        try:
            if os.path.exists(self._mux_path):
                subprocess.run(
                    ['ssh', '-S', self._mux_path, '-O', 'exit', f'{self.user}@{self.ip}'],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=2.0,
                )
        except Exception:
            pass
        try:
            if os.path.exists(self._mux_path):
                os.unlink(self._mux_path)
        except OSError:
            pass
        if getattr(self, '_mux_dir', None) and os.path.isdir(self._mux_dir):
            shutil.rmtree(self._mux_dir, ignore_errors=True)

    def read(self, offset: int) -> int:
        return int(self._run_ssh(f'devmem 0x{CSR_BASE + offset:08X}'), 16)

    def read_version(self, force: bool = False) -> int:
        if self._version is None or force:
            self._version = self.read(REG_VERSION)
        return self._version

    def write(self, offset: int, val: int):
        self._run_ssh(f'devmem 0x{CSR_BASE + offset:08X} 32 0x{val & 0xFFFFFFFF:08X}')

    def write_many(self, pairs):
        cmds = '; '.join(f'devmem 0x{CSR_BASE + off:08X} 32 0x{val & 0xFFFFFFFF:08X}' for off, val in pairs)
        self._run_ssh(cmds)

    def clear_stats(self):
        self.write(REG_STAT_CTRL, 0x00000001)
        self._rx_cnt_base = self.read(REG_RX_SAMPLE_CNT)

    def set_loopback(self, enable: bool):
        val = 1 if enable else 0
        self._run_ssh(
            'for d in /sys/kernel/debug/iio/iio:device*; do '
            f'[ -e "$d/loopback" ] && echo {val} > "$d/loopback" && break; done'
        )

    def configure_tx(self, clear_stats: bool = True):
        ver = self.read_version()
        ofdm_ctrl_safe = _safe_ofdm_ctrl_for_version(ver)
        pairs = [
            (REG_CTRL, SAFE_CTRL_RESET),
            (REG_OFDM_CTRL, ofdm_ctrl_safe),
        ]
        if clear_stats:
            pairs.append((REG_STAT_CTRL, 0x00000001))
        self.write_many(pairs)

    def configure_rx(
        self,
        pre_ltf_samples: int = 160,
        frame_samples: int = 8288,
        clear_stats: bool = True,
        sfo_track: bool = True,
    ):
        ver = self.read_version()
        if ver >= V4_SFO_MIN_VERSION:
            ofdm_ctrl_val = RX_OFDM_CTRL_V4_2_DEC if sfo_track else RX_OFDM_CTRL_V4_DEC
        elif ver >= V4_DEC_MIN_VERSION:
            ofdm_ctrl_val = RX_OFDM_CTRL_V4_DEC
        else:
            ofdm_ctrl_val = RX_OFDM_CTRL_GATED_TAG
        frame_cfg = ((int(pre_ltf_samples) & 0x3FF) << 16) | (int(frame_samples) & 0xFFFF)
        pairs = [
            (REG_CTRL, RX_CTRL_DC_EN),
            (REG_OFDM_FRAME_CFG, frame_cfg),
            (REG_OFDM_CTRL, ofdm_ctrl_val),
        ]
        if clear_stats:
            pairs.append((REG_STAT_CTRL, 0x00000001))
        self.write_many(pairs)
        if clear_stats:
            self._rx_cnt_base = self.read(REG_RX_SAMPLE_CNT)

    def restore_safe_defaults(self):
        try:
            ver = self._version if self._version is not None else self.read_version()
        except Exception:
            ver = 0
        ofdm_ctrl_safe = _safe_ofdm_ctrl_for_version(ver)
        self.write_many([
            (REG_CTRL, SAFE_CTRL_RESET),
            (REG_OFDM_CTRL, ofdm_ctrl_safe),
            (REG_OFDM_FRAME_CFG, SAFE_OFDM_FRAME_CFG_RESET),
        ])

    def read_ofdm_stats(self, sample_rate_hz: int = 10_000_000) -> dict:
        offs = [
            REG_MAGIC, REG_VERSION, REG_CTRL, REG_STATUS,
            REG_RX_SAMPLE_CNT, REG_TX_SAMPLE_CNT,
            REG_RX_PWR_AVG, REG_TX_PWR_AVG,
            REG_OFDM_CTRL, REG_OFDM_FRAME_CFG, REG_OFDM_STATUS,
            REG_OFDM_STF_CNT, REG_OFDM_LTS_CNT, REG_OFDM_HE_CNT,
            REG_OFDM_LAST_CFO, REG_OFDM_OUT_SMP_CNT,
            REG_OFDM_LSIG_CNT, REG_OFDM_FCS_OK_CNT,
            REG_OFDM_FCS_BAD_CNT, REG_OFDM_LAST_SIG,
        ]
        cmd = '; '.join(f'devmem 0x{CSR_BASE + o:08X}' for o in offs)
        vals = [int(x, 16) for x in self._run_ssh(cmd).splitlines() if x.strip()]
        d = dict(zip(offs, vals))
        self._version = d[REG_VERSION]
        rx_cnt = d[REG_RX_SAMPLE_CNT]
        if self._rx_cnt_base is not None:
            delta_rx = (rx_cnt - self._rx_cnt_base) & 0xFFFFFFFF
        else:
            delta_rx = rx_cnt
        out_cnt = d[REG_OFDM_OUT_SMP_CNT]
        cfo_bam20 = _s32(d[REG_OFDM_LAST_CFO])
        last_sig = d[REG_OFDM_LAST_SIG]
        last_sig_rate_code = (last_sig >> 24) & 0xF
        stats = {
            'magic': f'0x{d[REG_MAGIC]:08X}',
            'version': f'0x{d[REG_VERSION]:08X}',
            'ctrl': f'0x{d[REG_CTRL]:08X}',
            'ofdm_ctrl': f'0x{d[REG_OFDM_CTRL]:08X}',
            'ofdm_frame_cfg': f'0x{d[REG_OFDM_FRAME_CFG]:08X}',
            'ofdm_status': f'0x{d[REG_OFDM_STATUS]:08X}',
            'rx_sample_cnt': delta_rx,
            'rx_sample_cnt_raw': rx_cnt,
            'tx_sample_cnt': d[REG_TX_SAMPLE_CNT],
            'rx_pwr_avg': d[REG_RX_PWR_AVG],
            'tx_pwr_avg': d[REG_TX_PWR_AVG],
            'stf_cnt': d[REG_OFDM_STF_CNT],
            'lts_cnt': d[REG_OFDM_LTS_CNT],
            'he_cnt': d[REG_OFDM_HE_CNT],
            'out_smp_cnt': out_cnt,
            'gate_duty_ratio': float(out_cnt) / max(1.0, float(delta_rx)),
            'last_cfo_bam20': cfo_bam20,
            'last_cfo_hz': (cfo_bam20 / 1048576.0) * float(sample_rate_hz),
            'lsig_cnt': d[REG_OFDM_LSIG_CNT],
            'fcs_ok_cnt': d[REG_OFDM_FCS_OK_CNT],
            'fcs_bad_cnt': d[REG_OFDM_FCS_BAD_CNT],
            'last_sig_hex': f'0x{last_sig:08X}',
            'last_sig_psdu_len': last_sig & 0xFFF,
            'last_sig_rate_code': last_sig_rate_code,
            'last_sig_rate_mbps': _RATE_CODE_TO_MBPS.get(last_sig_rate_code, 0),
            'last_sig_fcs_ok': bool((last_sig >> 31) & 1),
            'last_sig_he': bool((last_sig >> 30) & 1),
        }
        if d[REG_VERSION] >= V4_SFO_MIN_VERSION:
            sfo_raw = self.read(REG_OFDM_SFO_STATUS)
            omega_q26 = _s16(sfo_raw)
            stats.update({
                'sfo_status': f'0x{sfo_raw:08X}',
                'sfo_total_slips': (sfo_raw >> 24) & 0xFF,
                'sfo_last_net_slips': _s8(sfo_raw >> 16),
                'sfo_last_omega_q26': omega_q26,
                'sfo_ppm_est': round(omega_q26 / 83.88608, 2),
            })
        return stats


def _chk_iio(rc: int, what: str):
    if rc < 0:
        raise RuntimeError(f'libiio {what} failed with rc={rc}')


def _cfg_ad9361_phy(
    ctx,
    sample_rate: int,
    freq_hz: float,
    tx_atten_db: float | None = None,
    rx_gain_db: float | None = None,
    gain_mode: str = 'manual',
):
    iio = get_libiio().lib
    phy_dev = iio.iio_context_find_device(ctx, b'ad9361-phy')
    if not phy_dev:
        raise RuntimeError('ad9361-phy not found')

    rx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', False)
    tx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', True)
    if not rx0 or not tx0:
        raise RuntimeError('ad9361-phy voltage0 channel not found')

    # Disable AD9361 FIR first so raw FPGA l_clk matches AD9361 sample rate (up to 20 MSPS)
    iio.iio_channel_attr_write_bool(rx0, b'filter_fir_en', False)
    iio.iio_channel_attr_write_bool(tx0, b'filter_fir_en', False)

    _chk_iio(iio.iio_channel_attr_write_longlong(rx0, b'sampling_frequency', int(sample_rate)), 'rx sampling_frequency')
    _chk_iio(iio.iio_channel_attr_write_longlong(tx0, b'sampling_frequency', int(sample_rate)), 'tx sampling_frequency')

    rf_bw = int(min(18_000_000, max(1_000_000, sample_rate * 0.9)))
    _chk_iio(iio.iio_channel_attr_write_longlong(rx0, b'rf_bandwidth', rf_bw), 'rx rf_bandwidth')
    _chk_iio(iio.iio_channel_attr_write_longlong(tx0, b'rf_bandwidth', rf_bw), 'tx rf_bandwidth')

    rx_lo = iio.iio_device_find_channel(phy_dev, b'altvoltage0', True)
    tx_lo = iio.iio_device_find_channel(phy_dev, b'altvoltage1', True)
    if rx_lo:
        _chk_iio(iio.iio_channel_attr_write_longlong(rx_lo, b'frequency', int(freq_hz)), 'rx lo frequency')
    if tx_lo:
        _chk_iio(iio.iio_channel_attr_write_longlong(tx_lo, b'frequency', int(freq_hz)), 'tx lo frequency')

    if tx_atten_db is not None:
        _chk_iio(iio.iio_channel_attr_write_double(tx0, b'hardwaregain', -abs(float(tx_atten_db))), 'tx hardwaregain')

    if rx_gain_db is not None:
        _chk_iio(iio.iio_channel_attr_write(rx0, b'gain_control_mode', gain_mode.encode()), 'rx gain_control_mode')
        if gain_mode == 'manual':
            _chk_iio(iio.iio_channel_attr_write_double(rx0, b'hardwaregain', float(rx_gain_db)), 'rx hardwaregain')


def _enable_only_ch0_iq(dev, is_output: bool):
    iio = get_libiio().lib
    for name in (b'voltage2', b'voltage3'):
        ch = iio.iio_device_find_channel(dev, name, is_output)
        if ch:
            iio.iio_channel_disable(ch)
    ch_i = iio.iio_device_find_channel(dev, b'voltage0', is_output)
    ch_q = iio.iio_device_find_channel(dev, b'voltage1', is_output)
    if not ch_i or not ch_q:
        raise RuntimeError('Failed to find voltage0/voltage1 channels')
    iio.iio_channel_enable(ch_i)
    iio.iio_channel_enable(ch_q)
    return ch_i, ch_q


class RxTagStreamParser:
    """Reassembles 0x07A5 4-word tagged frames across arbitrary DMA buffer boundaries."""

    def __init__(self, sample_rate_hz: int = 10_000_000, expected_pre_ltf: int | None = None, expected_frame_samples: int | None = None):
        self.sample_rate_hz = int(sample_rate_hz)
        self.expected_pre_ltf = expected_pre_ltf
        self.expected_frame_samples = expected_frame_samples
        self._tail = np.empty((0, 2), dtype=np.int16)
        self.tags_parsed = 0
        self.false_magic_hits = 0

    def reset(self):
        self._tail = np.empty((0, 2), dtype=np.int16)

    def feed(self, samples_i16: np.ndarray):
        """Feed (N, 2) int16 RX samples and return list of (tag_dict, iq_i16_slice)."""
        if samples_i16 is None or len(samples_i16) == 0:
            return []
        if len(self._tail) > 0:
            buf = np.concatenate([self._tail, samples_i16], axis=0)
        else:
            buf = samples_i16

        n = len(buf)
        i = 0
        out = []
        while i + 4 <= n:
            hits = np.flatnonzero(buf[i:, 0] == 0x07A5)
            if len(hits) == 0:
                i = n
                break
            pos = i + int(hits[0])
            if pos + 4 > n:
                self._tail = buf[pos:].copy()
                return out

            w0_q = int(buf[pos, 1]) & 0xFFFF
            w1_i = int(buf[pos + 1, 0]) & 0xFFFF
            w1_q = int(buf[pos + 1, 1]) & 0xFFFF
            w2_i = int(buf[pos + 2, 0]) & 0xFFFF
            w2_q = int(buf[pos + 2, 1]) & 0xFFFF
            w3_i = int(buf[pos + 3, 0]) & 0xFFFF
            w3_q = int(buf[pos + 3, 1]) & 0xFFFF

            # Validate all deterministic fields of the 4-word 0x07A5 tag
            valid = ((w0_q & 0xFFF2) == 0x0002) and ((w1_q >> 4) in (0x000, 0xFFF))
            if self.expected_pre_ltf is not None and w3_q != self.expected_pre_ltf:
                valid = False
            if self.expected_frame_samples is not None and w3_i != self.expected_frame_samples:
                valid = False
            if w3_i < 208 or w3_q > 1023:
                valid = False

            if not valid:
                self.false_magic_hits += 1
                i = pos + 1
                continue

            total_len = 4 + w3_q + w3_i
            if pos + total_len > n:
                self._tail = buf[pos:].copy()
                return out

            dphi_u32 = (w1_q << 16) | w1_i
            dphi_bam20 = dphi_u32 - 0x100000000 if (dphi_u32 & 0x80000000) else dphi_u32
            tag = {
                'he_rlsig': bool(w0_q & 0x1),
                'cfo_comp_en': bool(w0_q & 0x4),
                'out_fft_en': bool(w0_q & 0x8),
                'dphi_bam20': dphi_bam20,
                'cfo_hz': (dphi_bam20 / 1048576.0) * float(self.sample_rate_hz),
                'lts_score': w2_i,
                'hw_seq': w2_q,
                'frame_samples': w3_i,
                'pre_ltf_samples': w3_q,
            }
            self.tags_parsed += 1
            frame_iq = buf[pos + 4:pos + total_len].copy()
            out.append((tag, frame_iq))
            i = pos + total_len

        self._tail = buf[i:].copy() if i < n else np.empty((0, 2), dtype=np.int16)
        return out


class OfdmBurstTx:
    """Non-cyclic burst OFDM TX driver over libiio ctypes."""

    def __init__(
        self,
        board_ip: str = DEFAULT_TX_IP,
        sample_rate: int = 10_000_000,
        freq_hz: float = 2.45e9,
        tx_atten_db: float = 10.0,
        tx_buf_samples: int = 32768,
        configure_csr: bool = True,
        timeout_ms: int = 5000,
    ):
        self.board_ip = board_ip.replace('ip:', '')
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.tx_atten_db = float(tx_atten_db)
        self.tx_buf_samples = int(tx_buf_samples)
        self.csr = BoardCSR(self.board_ip)
        self._phy_lock = threading.Lock()
        self._phy_tx0 = None
        self.ctx = None
        self.tx_buf = None
        self._buf_ptr = None
        self._buf_bytes = 0
        self._tx_view = None
        self.pushes = 0
        self.frames_sent = 0
        self.last_tx_ts = time.monotonic()

        try:
            iio = get_libiio().lib
            if configure_csr:
                self.csr.configure_tx(clear_stats=True)
            self.ctx = iio.iio_create_network_context(self.board_ip.encode())
            if not self.ctx:
                raise RuntimeError(f'Failed to open TX IIO context ip:{self.board_ip}')
            iio.iio_context_set_timeout(self.ctx, int(timeout_ms))
            _cfg_ad9361_phy(self.ctx, self.sample_rate, self.freq_hz, tx_atten_db=self.tx_atten_db)
            phy_dev = iio.iio_context_find_device(self.ctx, b'ad9361-phy')
            if phy_dev:
                self._phy_tx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', True)

            self.tx_dev = iio.iio_context_find_device(self.ctx, b'cf-ad9361-dds-core-lpc')
            if not self.tx_dev:
                raise RuntimeError('cf-ad9361-dds-core-lpc not found')
            _enable_only_ch0_iq(self.tx_dev, is_output=True)
            iio.iio_device_set_kernel_buffers_count(self.tx_dev, 4)

            self._alloc_buffer(self.tx_buf_samples)
            time.sleep(0.05)
            # Push one silent buffer immediately so cf_axi_dds stops emitting any startup DDS tone
            self._tx_view.fill(0)
            self._safe_push()
        except Exception:
            self.close()
            raise

    def set_tx_atten(self, tx_atten_db: float):
        """Update TX attenuation (dB) live on ad9361-phy without recreating buffers."""
        with self._phy_lock:
            self.tx_atten_db = float(tx_atten_db)
            if self._phy_tx0:
                _chk_iio(
                    get_libiio().lib.iio_channel_attr_write_double(self._phy_tx0, b'hardwaregain', -abs(self.tx_atten_db)),
                    'tx hardwaregain',
                )

    def _safe_push(self):
        iio = get_libiio().lib
        for attempt in range(4):
            rc = iio.iio_buffer_push(self.tx_buf)
            if rc >= 0:
                return rc
            if attempt == 3:
                raise RuntimeError(f'iio_buffer_push failed: {rc}')
            saved = self._tx_view.copy()
            time.sleep(0.08 * (attempt + 1))
            self._alloc_buffer(self.tx_buf_samples)
            self._tx_view[:] = saved
        return 0

    def _alloc_buffer(self, n_samples: int):
        iio = get_libiio().lib
        if self.tx_buf:
            iio.iio_buffer_destroy(self.tx_buf)
            self.tx_buf = None
        self.tx_buf_samples = int(n_samples)
        self.tx_buf = iio.iio_device_create_buffer(self.tx_dev, self.tx_buf_samples, False)
        if not self.tx_buf:
            raise RuntimeError(f'Failed to create TX IIO buffer of {self.tx_buf_samples} samples')
        step = iio.iio_buffer_step(self.tx_buf)
        if step != 4:
            raise RuntimeError(f'Expected 4 B/sample on TX ch0, got step={step}')
        self._buf_ptr = iio.iio_buffer_start(self.tx_buf)
        self._buf_bytes = self.tx_buf_samples * 4
        arr_type = ctypes.c_int16 * (self.tx_buf_samples * 2)
        self._tx_view = np.ctypeslib.as_array(arr_type.from_address(self._buf_ptr)).reshape(self.tx_buf_samples, 2)

    def push_samples(self, iq_i16: np.ndarray, trailing_zeros: int = 512):
        """Push one (N, 2) int16 array followed by trailing zero idle samples."""
        need = len(iq_i16) + max(256, int(trailing_zeros))
        if need > self.tx_buf_samples:
            new_sz = ((need + 4095) // 4096) * 4096
            self._alloc_buffer(new_sz)
        self._tx_view.fill(0)
        self._tx_view[:len(iq_i16)] = iq_i16
        self._safe_push()
        self.pushes += 1
        self.last_tx_ts = time.monotonic()

    def send_frames_packed(self, frames_i16, inter_frame_gap: int = 512, pace: bool = True):
        """Pack multiple (Ni, 2) int16 frames with >= inter_frame_gap zeros into minimal DMA pushes."""
        idx = 0
        n_frames = len(frames_i16)
        last_push_samples = getattr(self, '_last_push_samples', 0)
        while idx < n_frames:
            first_len = len(frames_i16[idx])
            if first_len + inter_frame_gap > self.tx_buf_samples:
                self.push_samples(frames_i16[idx], trailing_zeros=inter_frame_gap)
                self.frames_sent += 1
                idx += 1
                last_push_samples = first_len + inter_frame_gap
                self._last_push_samples = last_push_samples
                if pace:
                    time.sleep(max(0.001, (last_push_samples / float(self.sample_rate)) * 0.85))
                continue

            if pace and last_push_samples > 0:
                min_period = (last_push_samples / float(self.sample_rate)) * 0.85
                dt = time.monotonic() - self.last_tx_ts
                if dt < min_period:
                    time.sleep(min_period - dt)

            self._tx_view.fill(0)
            pos = 0
            while idx < n_frames:
                f = frames_i16[idx]
                flen = len(f)
                if pos + flen + inter_frame_gap > self.tx_buf_samples:
                    break
                self._tx_view[pos:pos + flen] = f
                pos += flen + inter_frame_gap
                self.frames_sent += 1
                idx += 1
            self._safe_push()
            self.pushes += 1
            self.last_tx_ts = time.monotonic()
            last_push_samples = pos
            self._last_push_samples = pos

    def send_frame(self, payload_bytes: bytes, rate: int = 24, inter_frame_gap: int = 512, peak_lsb: float = 1400.0):
        _, tx_i16, _, _ = phy.build_frame(payload_bytes, rate=rate, with_fcs=True, peak_lsb=peak_lsb)
        self.push_samples(tx_i16, trailing_zeros=inter_frame_gap)
        self.frames_sent += 1

    def send_flush_beacons(
        self,
        rate: int = 24,
        count: int | None = None,
        rx_buf_samples: int = 16384,
        frame_samples: int = 8288,
        pre_ltf_samples: int = 160,
        inter_frame_gap: int = 512,
        beacon_payload: bytes = b'OFDM_FLUSH_BEACON',
    ):
        """Emit lightweight flush beacons so RX gated DMA buffer completes immediately."""
        gated_per_trig = 4 + int(pre_ltf_samples) + int(frame_samples)
        if count is None:
            count = max(2, (int(rx_buf_samples) + gated_per_trig - 1) // gated_per_trig + 1)
        _, b_i16, _, _ = phy.build_frame(beacon_payload, rate=rate, with_fcs=True)
        # Ensure inter-beacon gap covers the entire HW gate drain window
        safe_gap = max(inter_frame_gap, pre_ltf_samples + frame_samples + 256 - len(b_i16))
        self.send_frames_packed([b_i16] * int(count), inter_frame_gap=max(512, safe_gap))

    def close(self, restore_csr: bool = True):
        if self.tx_buf:
            iio = get_libiio().lib
            try:
                # Push one zero-filled buffer so DAC ends cleanly at 0+0j
                if self._tx_view is not None:
                    self._tx_view.fill(0)
                    iio.iio_buffer_push(self.tx_buf)
                    time.sleep(0.03)
            except Exception:
                pass
            iio.iio_buffer_destroy(self.tx_buf)
            self.tx_buf = None
        if self.ctx:
            get_libiio().lib.iio_context_destroy(self.ctx)
            self.ctx = None
            self._phy_tx0 = None
            time.sleep(0.05)
        if restore_csr:
            try:
                self.csr.restore_safe_defaults()
            except Exception:
                pass
        self.csr.close()


class OfdmBurstRx:
    """Packet-gated 0x07A5 tagged OFDM RX driver over libiio ctypes."""

    def __init__(
        self,
        board_ip: str = DEFAULT_RX_IP,
        sample_rate: int = 10_000_000,
        freq_hz: float = 2.45e9,
        rx_gain_db: float = 35.0,
        gain_mode: str = 'manual',
        pre_ltf_samples: int = 160,
        frame_samples: int = 8288,
        rx_buf_samples: int = 16384,
        configure_csr: bool = True,
        strict_tag_cfg: bool = True,
        sfo_track: bool = True,
        timeout_ms: int = 3000,
    ):
        self.board_ip = board_ip.replace('ip:', '')
        self.sample_rate = int(sample_rate)
        self.freq_hz = float(freq_hz)
        self.rx_gain_db = float(rx_gain_db)
        self.gain_mode = str(gain_mode)
        self.pre_ltf_samples = int(pre_ltf_samples)
        self.frame_samples = int(frame_samples)
        self.rx_buf_samples = int(rx_buf_samples)
        self.sfo_track = bool(sfo_track)
        self.csr = BoardCSR(self.board_ip)
        self._phy_lock = threading.Lock()
        self._phy_rx0 = None
        self.ctx = None
        self.rx_buf = None
        self.parser = RxTagStreamParser(
            sample_rate_hz=self.sample_rate,
            expected_pre_ltf=self.pre_ltf_samples if strict_tag_cfg else None,
            expected_frame_samples=self.frame_samples if strict_tag_cfg else None,
        )
        self.refills = 0

        try:
            iio = get_libiio().lib
            if configure_csr:
                self.csr.configure_rx(
                    pre_ltf_samples=self.pre_ltf_samples,
                    frame_samples=self.frame_samples,
                    clear_stats=True,
                    sfo_track=self.sfo_track,
                )
            self.ctx = iio.iio_create_network_context(self.board_ip.encode())
            if not self.ctx:
                raise RuntimeError(f'Failed to open RX IIO context ip:{self.board_ip}')
            iio.iio_context_set_timeout(self.ctx, int(timeout_ms))
            _cfg_ad9361_phy(
                self.ctx,
                self.sample_rate,
                self.freq_hz,
                rx_gain_db=self.rx_gain_db,
                gain_mode=self.gain_mode,
            )
            phy_dev = iio.iio_context_find_device(self.ctx, b'ad9361-phy')
            if phy_dev:
                self._phy_rx0 = iio.iio_device_find_channel(phy_dev, b'voltage0', False)

            self.rx_dev = iio.iio_context_find_device(self.ctx, b'cf-ad9361-lpc')
            if not self.rx_dev:
                raise RuntimeError('cf-ad9361-lpc not found')
            _enable_only_ch0_iq(self.rx_dev, is_output=False)
            iio.iio_device_set_kernel_buffers_count(self.rx_dev, 4)

            self.rx_buf = iio.iio_device_create_buffer(self.rx_dev, self.rx_buf_samples, False)
            if not self.rx_buf:
                raise RuntimeError(f'Failed to create RX IIO buffer of {self.rx_buf_samples} samples')
            step = iio.iio_buffer_step(self.rx_buf)
            if step != 4:
                raise RuntimeError(f'Expected 4 B/sample on RX ch0, got step={step}')
        except Exception:
            self.close()
            raise

    def set_rx_gain(self, rx_gain_db: float, gain_mode: str = 'manual'):
        """Update RX gain (dB) and gain_control_mode live on ad9361-phy without recreating buffers."""
        mode = str(gain_mode)
        if mode not in ('manual', 'slow_attack'):
            raise ValueError(f'Unsupported gain_mode: {mode}')
        with self._phy_lock:
            self.gain_mode = mode
            self.rx_gain_db = float(rx_gain_db)
            if self._phy_rx0:
                iio = get_libiio().lib
                _chk_iio(
                    iio.iio_channel_attr_write(self._phy_rx0, b'gain_control_mode', mode.encode()),
                    'rx gain_control_mode',
                )
                if mode == 'manual':
                    _chk_iio(
                        iio.iio_channel_attr_write_double(self._phy_rx0, b'hardwaregain', self.rx_gain_db),
                        'rx hardwaregain',
                    )

    def reconfigure_frame_cfg(
        self,
        pre_ltf_samples: int,
        frame_samples: int,
        clear_stats: bool = True,
        sfo_track: bool | None = None,
    ):
        self.pre_ltf_samples = int(pre_ltf_samples)
        self.frame_samples = int(frame_samples)
        if sfo_track is not None:
            self.sfo_track = bool(sfo_track)
        self.parser.expected_pre_ltf = self.pre_ltf_samples
        self.parser.expected_frame_samples = self.frame_samples
        self.parser.reset()
        self.csr.configure_rx(
            self.pre_ltf_samples,
            self.frame_samples,
            clear_stats=clear_stats,
            sfo_track=self.sfo_track,
        )

    def refill_once(self):
        """Refill RX buffer once. Returns list of (tag, iq_i16) or None on timeout."""
        iio = get_libiio().lib
        n_bytes = iio.iio_buffer_refill(self.rx_buf)
        if n_bytes == -110:
            return None
        if n_bytes < 0:
            raise RuntimeError(f'iio_buffer_refill failed: {n_bytes}')
        self.refills += 1
        start_ptr = iio.iio_buffer_start(self.rx_buf)
        raw = ctypes.string_at(start_ptr, int(n_bytes))
        samples = np.frombuffer(raw, dtype='<i2').reshape(-1, 2)
        return self.parser.feed(samples)

    def cancel(self):
        if self.rx_buf:
            try:
                get_libiio().lib.iio_buffer_cancel(self.rx_buf)
            except Exception:
                pass

    def close(self, restore_csr: bool = True):
        if self.rx_buf:
            iio = get_libiio().lib
            try:
                iio.iio_buffer_cancel(self.rx_buf)
            except Exception:
                pass
            iio.iio_buffer_destroy(self.rx_buf)
            self.rx_buf = None
        if self.ctx:
            get_libiio().lib.iio_context_destroy(self.ctx)
            self.ctx = None
            self._phy_rx0 = None
        if restore_csr:
            try:
                self.csr.restore_safe_defaults()
            except Exception:
                pass
        self.csr.close()


def _selftest(tx_ip: str, rx_ip: str, sample_rate: int, freq_hz: float, rate_mbps: int):
    payload = b'PLUTOSKY_OTA_BURST_LINK_TEST_0123456789_' + os.urandom(1156)
    psdu_len = len(payload) + 4
    # +32 trailing guard samples accommodates positive cur_cp_len=17 SFO sample slips within >=512 zero gap
    frame_samples = phy.compute_frame_samples(psdu_len, rate_mbps) + 32
    pre_ltf = 160

    rx = OfdmBurstRx(
        board_ip=rx_ip,
        sample_rate=sample_rate,
        freq_hz=freq_hz,
        rx_gain_db=35.0,
        pre_ltf_samples=pre_ltf,
        frame_samples=frame_samples,
        rx_buf_samples=16384,
    )
    tx = OfdmBurstTx(
        board_ip=tx_ip,
        sample_rate=sample_rate,
        freq_hz=freq_hz,
        tx_atten_db=10.0,
    )
    try:
        _, tx_i16, _, _ = phy.build_frame(payload, rate=rate_mbps, with_fcs=True)
        # Send 5 data frames + EOF flush beacons so the final frame flushes immediately
        tx.send_frames_packed([tx_i16] * 5, inter_frame_gap=512)
        tx.send_flush_beacons(
            rate=rate_mbps,
            rx_buf_samples=16384,
            frame_samples=frame_samples,
            pre_ltf_samples=pre_ltf,
        )

        decoded = []
        beacons = 0
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline and len(decoded) < 5:
            pkts = rx.refill_once()
            if not pkts:
                continue
            for tag, iq in pkts:
                res = phy.decode_gated_frame(iq, pre_ltf_samples=tag['pre_ltf_samples'], cfo_comp_done=tag['cfo_comp_en'])
                if res and res.get('fcs_ok'):
                    if res['payload'] == b'OFDM_FLUSH_BEACON':
                        beacons += 1
                    elif res['payload'] == payload:
                        decoded.append((tag, res))

        stats = rx.csr.read_ofdm_stats(sample_rate_hz=sample_rate)
        out = {
            'tx_ip': tx_ip,
            'rx_ip': rx_ip,
            'sample_rate_hz': sample_rate,
            'rate_mbps': rate_mbps,
            'frames_matched': len(decoded),
            'beacons_decoded': beacons,
            'tags_parsed': rx.parser.tags_parsed,
            'false_magic_hits': rx.parser.false_magic_hits,
            'mean_evm_pct': round(float(np.mean([r['evm_pct'] for _, r in decoded])), 2) if decoded else None,
            'mean_decode_ms': round(float(np.mean([r['decode_ms'] for _, r in decoded])), 3) if decoded else None,
            'last_tag_cfo_hz': round(decoded[-1][0]['cfo_hz'], 1) if decoded else None,
            'rx_csr_stats': stats,
        }
        print(json.dumps(out, indent=2))
        if len(decoded) < 5:
            raise SystemExit(1)
    finally:
        tx.close()
        rx.close(restore_csr=True)


def run_multirate_benchmark(
    tx_ip: str = DEFAULT_TX_IP,
    rx_ip: str = DEFAULT_RX_IP,
    sample_rate: int = 10_000_000,
    freq_hz: float = 2.45e9,
    rates=(6, 12, 18, 24, 36),
    frames_per_rate: int = 20,
    payload_bytes: int = 1196,
    tx_atten_db: float = 10.0,
    rx_gain_db: float = 35.0,
    output_json: str | None = None,
):
    """Benchmark live OTA PER, EVM, HW CFO, and gate_duty_ratio across IEEE rates."""
    rng = np.random.default_rng(0x0FD32026)
    pre_ltf = 160
    rx_buf_samples = 16384

    # Use largest frame_samples? No, reconfigure per rate so frame_samples matches exact burst (+32 SFO slip guard)!
    first_frame_samples = phy.compute_frame_samples(payload_bytes + 4, rates[0]) + 32
    rx = OfdmBurstRx(
        board_ip=rx_ip,
        sample_rate=sample_rate,
        freq_hz=freq_hz,
        rx_gain_db=rx_gain_db,
        pre_ltf_samples=pre_ltf,
        frame_samples=first_frame_samples,
        rx_buf_samples=rx_buf_samples,
    )
    tx = OfdmBurstTx(
        board_ip=tx_ip,
        sample_rate=sample_rate,
        freq_hz=freq_hz,
        tx_atten_db=tx_atten_db,
    )
    import threading

    results = []
    try:
        for rate in rates:
            psdu_len = payload_bytes + 4
            frame_samples = phy.compute_frame_samples(psdu_len, rate) + 32
            rx.reconfigure_frame_cfg(pre_ltf, frame_samples, clear_stats=True)

            # Prepare unique numbered payloads so duplicates/misses are exact
            tx_frames = []
            expected = {}
            for seq in range(frames_per_rate):
                hdr = f'BM{rate:02d}:{seq:04d}:'.encode()
                body = rng.integers(0, 256, payload_bytes - len(hdr), dtype=np.uint8).tobytes()
                pl = hdr + body
                expected[seq] = pl
                _, tx_i16, _, _ = phy.build_frame(pl, rate=rate, with_fcs=True)
                tx_frames.append(tx_i16)

            ok_seqs = set()
            evms = []
            cfos = []
            dec_ms = []
            bad_fcs = 0
            beacons = 0
            rate_prefix = f'BM{rate:02d}:'.encode()
            rx_stop = threading.Event()
            rx_done = threading.Event()
            rx_lock = threading.Lock()

            def _rx_drain():
                nonlocal bad_fcs, beacons
                while not rx_stop.is_set():
                    pkts = rx.refill_once()
                    if pkts is None:
                        continue
                    for tag, iq in pkts:
                        res = phy.decode_gated_frame(
                            iq,
                            pre_ltf_samples=tag['pre_ltf_samples'],
                            cfo_comp_done=tag['cfo_comp_en'],
                        )
                        if not res:
                            continue
                        with rx_lock:
                            cfos.append(tag['cfo_hz'])
                            if res.get('fcs_ok'):
                                pl = res['payload']
                                if pl == b'OFDM_FLUSH_BEACON':
                                    beacons += 1
                                elif pl.startswith(rate_prefix):
                                    seq = int(pl[5:9])
                                    if expected.get(seq) == pl:
                                        ok_seqs.add(seq)
                                        evms.append(res['evm_pct'])
                                        dec_ms.append(res['decode_ms'])
                            else:
                                bad_fcs += 1
                            if len(ok_seqs) >= frames_per_rate and beacons >= 1:
                                rx_done.set()

            th = threading.Thread(target=_rx_drain, daemon=True)
            th.start()

            # Transmit with >= 4x idle gap so gate_duty_ratio < 0.25
            for f_i16 in tx_frames:
                tx.push_samples(f_i16, trailing_zeros=1024)
                tx.frames_sent += 1
                time.sleep(max(0.008, (len(f_i16) * 5.0) / float(sample_rate)))

            # Flush final DMA buffer
            tx.send_flush_beacons(
                rate=min(rate, 24),
                rx_buf_samples=rx_buf_samples,
                frame_samples=frame_samples,
                pre_ltf_samples=pre_ltf,
            )

            rx_done.wait(timeout=2.5)
            rx_stop.set()
            # Push one extra beacon if rx_buf_refill is mid-wait so it exits immediately without waiting for timeout
            if not rx_done.is_set():
                tx.send_flush_beacons(
                    rate=min(rate, 24),
                    rx_buf_samples=rx_buf_samples,
                    frame_samples=frame_samples,
                    pre_ltf_samples=pre_ltf,
                )
            th.join(timeout=4.0)

            csr = rx.csr.read_ofdm_stats(sample_rate_hz=sample_rate)
            per = 1.0 - (len(ok_seqs) / float(frames_per_rate))
            row = {
                'rate_mbps': rate,
                'tx_frames': frames_per_rate,
                'rx_ok': len(ok_seqs),
                'bad_fcs': bad_fcs,
                'per': round(per, 4),
                'mean_evm_pct': round(float(np.mean(evms)), 2) if evms else None,
                'mean_evm_db': round(20.0 * float(np.log10(max(1e-6, np.mean(evms) / 100.0))), 2) if evms else None,
                'mean_cfo_hz': round(float(np.mean(cfos)), 1) if cfos else round(csr['last_cfo_hz'], 1),
                'hw_last_cfo_hz': round(csr['last_cfo_hz'], 1),
                'gate_duty_ratio': round(csr['gate_duty_ratio'], 5),
                'stf_cnt': csr['stf_cnt'],
                'lts_cnt': csr['lts_cnt'],
                'out_smp_cnt': csr['out_smp_cnt'],
                'mean_decode_ms': round(float(np.mean(dec_ms)), 3) if dec_ms else None,
            }
            results.append(row)
            print(json.dumps(row))

        summary = {
            'tx_ip': tx_ip,
            'rx_ip': rx_ip,
            'sample_rate_hz': sample_rate,
            'freq_hz': freq_hz,
            'tx_atten_db': tx_atten_db,
            'rx_gain_db': rx_gain_db,
            'payload_bytes': payload_bytes,
            'results': results,
        }
        if output_json:
            p = Path(output_json)
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(json.dumps(summary, indent=2) + '\n')
        return summary
    finally:
        tx.close()
        rx.close(restore_csr=True)


def main():
    ap = argparse.ArgumentParser(description='2-board OTA burst OFDM link over libiio ctypes.')
    ap.add_argument('--tx-ip', default=DEFAULT_TX_IP)
    ap.add_argument('--rx-ip', default=DEFAULT_RX_IP)
    ap.add_argument('--sample-rate', type=int, default=10_000_000, choices=[10_000_000, 20_000_000])
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--rate', type=int, default=24, choices=phy.ALL_RATES)
    ap.add_argument('--frames', type=int, default=20)
    ap.add_argument('--tx-atten', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--output-json', default=None)
    ap.add_argument('--selftest', action='store_true')
    ap.add_argument('--benchmark', action='store_true')
    args = ap.parse_args()
    if args.selftest:
        _selftest(args.tx_ip, args.rx_ip, args.sample_rate, args.freq, args.rate)
    elif args.benchmark:
        run_multirate_benchmark(
            tx_ip=args.tx_ip,
            rx_ip=args.rx_ip,
            sample_rate=args.sample_rate,
            freq_hz=args.freq,
            frames_per_rate=args.frames,
            tx_atten_db=args.tx_atten,
            rx_gain_db=args.rx_gain,
            output_json=args.output_json,
        )


if __name__ == '__main__':
    main()
