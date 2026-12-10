#!/usr/bin/env python3
"""Unified 4-board SDR lab role manager for 2x PlutoSky 7020 + 2x ZedBoard (FMCOMMS2/3).

Lets any of the 4 registered boards dynamically swap roles across:
  - Digital communications (`ofdm-link`: PSK/QPSK/QAM, 802.11a/g OFDM, 1x2 MRC, standalone C daemons)
  - Broadcast / narrowband FM radio (`fm-radio`: split WBFM/NBFM TX & RX + Ethernet UDP audio)
  - RF instrumentation (`vna-sa`: 70 MHz - 6 GHz Spectrum Analyzer, 2-port S21 VNA, 1-port SOL S11 VNA)
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
SDR_LAB_DIR = Path(__file__).resolve().parent
OFDM_LINK_DIR = REPO_ROOT / 'projects' / 'ofdm-link'
FM_RADIO_DIR = REPO_ROOT / 'projects' / 'fm-radio'
VNA_SA_DIR = REPO_ROOT / 'projects' / 'vna-sa'
FPGA_PLATFORM_DIR = REPO_ROOT / 'projects' / 'fpga-platform'
TARGET_CTL_PATH = FPGA_PLATFORM_DIR / 'target' / 'sdr-node-ctl'
LOAD_FPGA_SH = FPGA_PLATFORM_DIR / 'scripts' / 'load-fpga.sh'
STANDALONE_SRC_DIR = OFDM_LINK_DIR / 'rf-demos' / 'standalone-node'
STANDALONE_BIN_DIR = REPO_ROOT / 'output' / 'sdr-lab' / 'bin'

PLUTOSKY_PA_GAIN_DB = 13.0


@dataclass
class LabNode:
    node_id: str
    ip: str
    board: str  # plutosky_7020 | zedboard_fmcomms2
    user: str = 'root'
    password: str = 'analog'
    has_pa: bool = True
    tx_pa_gain_db: float = 13.0
    cal_offset_db: float = 1.0
    label: str = ''

    @property
    def uri(self) -> str:
        return f'ip:{self.ip}'

    @property
    def expected_part(self) -> str:
        return '7z020clg400' if self.board == 'plutosky_7020' else '7z020clg484'


@dataclass(frozen=True)
class SideRequirement:
    preferred_profile: str
    compatible_profiles: tuple[str, ...]
    target_mode: str
    require_2rx: bool = False
    needs_tx_daemon: bool = False
    needs_rx_daemon: bool = False


@dataclass(frozen=True)
class RoleSpec:
    name: str
    kind: str  # 'single' or 'link'
    description: str
    default_freq_hz: float
    default_pluto_tx_atten_db: float = 18.0
    default_rx_gain_db: float = 35.0
    single_req: SideRequirement | None = None
    tx_req: SideRequirement | None = None
    rx_req: SideRequirement | None = None
    transmits: bool = False


_REQ_RAW_1RX = SideRequirement('bypass', ('vendor', 'bypass', 'dfe_rf', 'ofdm_phy', 'ofdm_trx_siso', 'ofdm_rx_mimo'), 'raw-iio')
_REQ_RAW_2RX = SideRequirement('bypass', ('vendor', 'bypass', 'dfe_rf', 'ofdm_rx_mimo'), 'raw-iio', require_2rx=True)
_REQ_OFDM_HYB_RX = SideRequirement('ofdm_phy', ('ofdm_phy', 'ofdm_trx_siso', 'ofdm_rx_mimo'), 'ofdm-hyb-rx')
_REQ_OFDM_ST_TX = SideRequirement('ofdm_trx_siso', ('ofdm_trx_siso',), 'ofdm-standalone-tx', needs_tx_daemon=True)
_REQ_OFDM_ST_RX = SideRequirement('ofdm_trx_siso', ('ofdm_phy', 'ofdm_trx_siso', 'ofdm_rx_mimo'), 'ofdm-standalone-rx', needs_rx_daemon=True)
_REQ_OFDM_MIMO_RX = SideRequirement('ofdm_rx_mimo', ('ofdm_rx_mimo',), 'ofdm-mimo-rx', require_2rx=True, needs_rx_daemon=True)

SINGLE_ROLES: dict[str, RoleSpec] = {
    'fm-rx': RoleSpec('fm-rx', 'single', 'FM Radio RX (WBFM/NBFM, Wave Lock, UDP audio)', 95.6e6, default_rx_gain_db=55.0, single_req=_REQ_RAW_1RX, transmits=False),
    'fm-tx': RoleSpec('fm-tx', 'single', 'FM Radio TX (WBFM/NBFM, file/tone/UDP audio)', 98.5e6, default_pluto_tx_atten_db=20.0, single_req=_REQ_RAW_1RX, transmits=True),
    'sa': RoleSpec('sa', 'single', '70 MHz - 6 GHz Spectrum / Signal Analyzer', 2.45e9, default_rx_gain_db=40.0, single_req=_REQ_RAW_1RX, transmits=False),
    'vna-s21': RoleSpec('vna-s21', 'single', '2-Port VNA Transmission (S21 via 2R2T)', 2.45e9, default_pluto_tx_atten_db=20.0, default_rx_gain_db=30.0, single_req=_REQ_RAW_2RX, transmits=True),
    'vna-s11': RoleSpec('vna-s11', 'single', '1-Port Antenna VNA Reflection (SOL S11)', 2.45e9, default_pluto_tx_atten_db=20.0, default_rx_gain_db=30.0, single_req=_REQ_RAW_2RX, transmits=True),
}

LINK_ROLES: dict[str, RoleSpec] = {
    'psk-bench': RoleSpec('psk-bench', 'link', 'BPSK/QPSK/8PSK/16QAM GNU Radio burst benchmark', 2.45e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_RAW_1RX, transmits=True),
    'waveform-basic': RoleSpec('waveform-basic', 'link', 'OOK/AM/NBFM/2-FSK basic modulation lab', 2.45e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_RAW_1RX, transmits=True),
    'qpsk-file': RoleSpec('qpsk-file', 'link', 'GNU Radio QPSK split TX/RX file transfer', 2.45e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_RAW_1RX, transmits=True),
    'qpsk-video': RoleSpec('qpsk-video', 'link', 'GNU Radio QPSK 360p live MJPEG video TX -> RX', 2.45e9, 20.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_RAW_1RX, transmits=True),
    'ofdm-bench': RoleSpec('ofdm-bench', 'link', 'Hybrid FPGA+Host 802.11a OFDM benchmark (6..54 Mbps)', 2.495e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_OFDM_HYB_RX, transmits=True),
    'ofdm-file': RoleSpec('ofdm-file', 'link', 'Hybrid FPGA+Host 802.11a OFDM OTA file transfer', 2.495e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_OFDM_HYB_RX, transmits=True),
    'ofdm-video': RoleSpec('ofdm-video', 'link', 'Hybrid FPGA+Host 802.11a OFDM 720p MJPEG video', 2.495e9, 18.0, 35.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_OFDM_HYB_RX, transmits=True),
    'ofdm-lr-video': RoleSpec('ofdm-lr-video', 'link', '1 km H.264/H.265 1x2 MRC OFDM video (ofdm_trx_siso -> ofdm_rx_mimo)', 2.495e9, 35.0, 55.0, tx_req=_REQ_OFDM_ST_TX, rx_req=_REQ_OFDM_MIMO_RX, transmits=True),
    'standalone-ofdm': RoleSpec('standalone-ofdm', 'link', 'On-board Cortex-A9 standalone 6..72 Mbps 256-QAM OFDM link', 2.495e9, 18.0, 35.0, tx_req=_REQ_OFDM_ST_TX, rx_req=_REQ_OFDM_ST_RX, transmits=True),
    'fm-link': RoleSpec('fm-link', 'link', 'Split FM Radio TX board -> FM Radio RX board over RF', 98.5e6, 20.0, 50.0, tx_req=_REQ_RAW_1RX, rx_req=_REQ_RAW_1RX, transmits=True),
}

ALL_ROLES: dict[str, RoleSpec] = {**SINGLE_ROLES, **LINK_ROLES}


def default_nodes() -> dict[str, LabNode]:
    return {
        'pluto-1': LabNode('pluto-1', '192.168.5.200', 'plutosky_7020', 'root', 'analog', True, 13.0, 1.0, 'PlutoSky 7020 #1'),
        'pluto-2': LabNode('pluto-2', '192.168.5.201', 'plutosky_7020', 'root', 'analog', True, 13.0, 1.0, 'PlutoSky 7020 #2'),
        'zed-1': LabNode('zed-1', '192.168.5.168', 'zedboard_fmcomms2', 'root', 'analog', False, 0.0, 1.0, 'ZedBoard FMCOMMS3 #1'),
        'zed-2': LabNode('zed-2', '192.168.5.169', 'zedboard_fmcomms2', 'root', 'analog', False, 0.0, 1.0, 'ZedBoard FMCOMMS3 #2'),
    }


def _parse_env_file(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path.is_file():
        return out
    for raw in path.read_text(encoding='utf-8').splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if line.startswith('export '):
            line = line[7:].strip()
        if '=' not in line:
            continue
        k, v = line.split('=', 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and ((v[0] == '"' and v[-1] == '"') or (v[0] == "'" and v[-1] == "'")):
            v = v[1:-1]
        out[k] = v
    return out


def load_lab_nodes(env_path: Path | None = None, overrides: list[str] | None = None) -> dict[str, LabNode]:
    if env_path is None:
        env_var = os.environ.get('SDR_LAB_NODES_ENV', '').strip()
        if env_var:
            env_path = Path(env_var)
        elif (SDR_LAB_DIR / 'lab-nodes.env').is_file():
            env_path = SDR_LAB_DIR / 'lab-nodes.env'
        elif (SDR_LAB_DIR / 'lab-nodes.env.example').is_file():
            env_path = SDR_LAB_DIR / 'lab-nodes.env.example'

    kv = _parse_env_file(env_path) if env_path else {}
    nodes: dict[str, LabNode] = {}
    defaults = default_nodes()

    raw_ids = kv.get('LAB_NODES', '').split()
    if not raw_ids:
        return defaults

    for nid in raw_ids:
        pfx = f"NODE_{nid.upper().replace('-', '_')}_"
        base = defaults.get(nid)
        board = kv.get(pfx + 'BOARD', base.board if base else 'plutosky_7020')
        has_pa_default = board == 'plutosky_7020'
        has_pa_str = kv.get(pfx + 'HAS_PA', '1' if has_pa_default else '0').lower()
        has_pa = has_pa_str in ('1', 'true', 'yes')
        pa_gain = float(kv.get(pfx + 'TX_PA_GAIN_DB', '13.0' if has_pa else '0.0'))
        nodes[nid] = LabNode(
            node_id=nid,
            ip=kv.get(pfx + 'IP', base.ip if base else '192.168.5.200'),
            board=board,
            user=kv.get(pfx + 'USER', 'root'),
            password=kv.get(pfx + 'PASS', 'analog'),
            has_pa=has_pa,
            tx_pa_gain_db=pa_gain,
            cal_offset_db=float(kv.get(pfx + 'CAL_OFFSET_DB', '1.0')),
            label=kv.get(pfx + 'LABEL', base.label if base else nid),
        )

    for ov in overrides or ():
        # Format: node_id:key=val,key=val
        if ':' not in ov:
            raise ValueError(f"Invalid --set-node '{ov}' (expected node_id:key=val,...)")
        nid, kvs = ov.split(':', 1)
        if nid not in nodes:
            raise KeyError(f"Unknown node '{nid}' in --set-node")
        node = nodes[nid]
        for pair in kvs.split(','):
            if '=' not in pair:
                raise ValueError(f"Invalid key=val '{pair}' in --set-node")
            k, v = pair.split('=', 1)
            k = k.strip()
            v = v.strip()
            if k == 'ip':
                node.ip = v
            elif k == 'board':
                node.board = v
                if v == 'zedboard_fmcomms2' and 'tx_pa_gain_db=' not in kvs:
                    node.has_pa = False
                    node.tx_pa_gain_db = 0.0
                elif v == 'plutosky_7020' and 'tx_pa_gain_db=' not in kvs:
                    node.has_pa = True
                    node.tx_pa_gain_db = 13.0
            elif k == 'user':
                node.user = v
            elif k == 'password':
                node.password = v
            elif k == 'tx_pa_gain_db':
                node.tx_pa_gain_db = float(v)
                node.has_pa = node.tx_pa_gain_db > 0.0
            elif k == 'cal_offset_db':
                node.cal_offset_db = float(v)
            else:
                raise ValueError(f"Unknown node field '{k}' in --set-node")
    return nodes


def effective_tx_atten_db(node: LabNode, role_name: str, explicit_atten: float | None = None) -> float:
    """Compute AD9361 TX attenuation compensating PlutoSky (+13 dB PA) vs ZedBoard (bare DAC).

    When explicit_atten is omitted, maps the PlutoSky reference TX attenuation down by
    (13.0 - node.tx_pa_gain_db) so a ZedBoard radiates comparable EIRP (~0..13 dB lower atten).
    """
    spec = ALL_ROLES[role_name]
    if explicit_atten is not None:
        return round(min(89.75, max(0.0, abs(float(explicit_atten)))), 2)
    adjusted = spec.default_pluto_tx_atten_db - (PLUTOSKY_PA_GAIN_DB - float(node.tx_pa_gain_db))
    return round(min(89.75, max(0.0, adjusted)), 2)


def bit_bin_for(board: str, profile: str) -> Path:
    return REPO_ROOT / 'output' / 'fpga-platform' / f'{board}-{profile}' / 'release' / 'system_top.bit.bin'


def bit_meta_for(board: str, profile: str) -> Path:
    return REPO_ROOT / 'output' / 'fpga-platform' / f'{board}-{profile}' / 'release' / 'bitstream-meta.json'


def ensure_arm_daemons(dry_run: bool = False) -> tuple[Path, Path]:
    tx_bin = STANDALONE_BIN_DIR / 'pluto_ofdm_tx_daemon_arm'
    rx_bin = STANDALONE_BIN_DIR / 'pluto_ofdm_rx_daemon_arm'
    if tx_bin.is_file() and rx_bin.is_file():
        return tx_bin, rx_bin
    if dry_run:
        return tx_bin, rx_bin

    cc = shutil.which('arm-linux-gnueabihf-gcc')
    if not cc:
        raise FileNotFoundError(
            'arm-linux-gnueabihf-gcc not found on PATH; cannot build ARMv7 standalone OFDM daemons'
        )
    STANDALONE_BIN_DIR.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            cc, '-static', '-std=c99', '-O2', '-Wall', '-Wextra', '-Werror',
            str(STANDALONE_SRC_DIR / 'pluto_ofdm_tx_daemon.c'), '-o', str(tx_bin),
        ],
        check=True,
    )
    subprocess.run(
        [
            cc, '-static', '-std=c99', '-O2', '-Wall', '-Wextra', '-Werror',
            str(STANDALONE_SRC_DIR / 'pluto_ofdm_rx_daemon.c'), '-lm', '-o', str(rx_bin),
        ],
        check=True,
    )
    return tx_bin, rx_bin


def _ssh_exec(node: LabNode, remote_cmd: str, timeout: float = 12.0) -> str:
    tmp_dir = tempfile.mkdtemp(prefix='sdrlab_ssh_')
    ask = os.path.join(tmp_dir, 'ask.sh')
    try:
        with open(ask, 'w', encoding='utf-8') as fh:
            fh.write(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(node.password)}\n")
        os.chmod(ask, 0o700)
        env = os.environ.copy()
        env['SSH_ASKPASS'] = ask
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        res = subprocess.run(
            [
                'ssh',
                '-o', 'StrictHostKeyChecking=accept-new',
                '-o', f'UserKnownHostsFile={os.path.join(tmp_dir, "known_hosts")}',
                '-o', 'ConnectTimeout=4',
                '-o', 'LogLevel=ERROR',
                f'{node.user}@{node.ip}',
                remote_cmd,
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=True,
        )
        return res.stdout.strip()
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def _scp_upload(node: LabNode, local_path: Path, remote_path: str, timeout: float = 20.0) -> None:
    tmp_dir = tempfile.mkdtemp(prefix='sdrlab_scp_')
    ask = os.path.join(tmp_dir, 'ask.sh')
    try:
        with open(ask, 'w', encoding='utf-8') as fh:
            fh.write(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(node.password)}\n")
        os.chmod(ask, 0o700)
        env = os.environ.copy()
        env['SSH_ASKPASS'] = ask
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        subprocess.run(
            [
                'scp', '-O',
                '-o', 'StrictHostKeyChecking=accept-new',
                '-o', f'UserKnownHostsFile={os.path.join(tmp_dir, "known_hosts")}',
                '-o', 'ConnectTimeout=4',
                '-o', 'LogLevel=ERROR',
                str(local_path),
                f'{node.user}@{node.ip}:{remote_path}',
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=True,
        )
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def probe_node(node: LabNode) -> dict[str, Any]:
    """Query live hardware & FPGA profile from a board using sdr-node-ctl (or iio_info fallback)."""
    try:
        _scp_upload(node, TARGET_CTL_PATH, '/tmp/sdr-node-ctl', timeout=8.0)
        out = _ssh_exec(node, 'chmod +x /tmp/sdr-node-ctl && /tmp/sdr-node-ctl status --json', timeout=8.0)
        data = json.loads(out)
        data['reachable'] = True
        data['node_id'] = node.node_id
        data['ip'] = node.ip
        return data
    except Exception as exc:
        return {
            'node_id': node.node_id,
            'ip': node.ip,
            'board_family': node.board,
            'expected_part': node.expected_part,
            'reachable': False,
            'error': str(exc),
        }


def build_prepare_plan(node: LabNode, req: SideRequirement) -> dict[str, Any]:
    bit = bit_bin_for(node.board, req.preferred_profile)
    return {
        'node_id': node.node_id,
        'ip': node.ip,
        'board': node.board,
        'expected_part': node.expected_part,
        'preferred_profile': req.preferred_profile,
        'compatible_profiles': list(req.compatible_profiles),
        'target_mode': req.target_mode,
        'require_2rx': req.require_2rx,
        'bit_path': str(bit),
        'bit_exists': bit.is_file(),
        'needs_tx_daemon': req.needs_tx_daemon,
        'needs_rx_daemon': req.needs_rx_daemon,
    }


def prepare_node(node: LabNode, req: SideRequirement, dry_run: bool = False) -> dict[str, Any]:
    plan = build_prepare_plan(node, req)
    if dry_run:
        return plan

    _scp_upload(node, TARGET_CTL_PATH, '/tmp/sdr-node-ctl', timeout=8.0)
    status = json.loads(_ssh_exec(node, 'chmod +x /tmp/sdr-node-ctl && /tmp/sdr-node-ctl status --json', timeout=8.0))
    live_board = status.get('board_family', 'unknown')
    if live_board != 'unknown' and live_board != node.board:
        raise RuntimeError(
            f"Board mismatch on {node.node_id} ({node.ip}): inventory={node.board}, hardware={live_board}"
        )
    active_prof = status.get('fpga_profile', 'unknown')
    # Normalize vendor/bypass names
    if active_prof == 'bypass_or_vendor':
        active_prof = 'vendor'

    if active_prof not in req.compatible_profiles:
        bit = bit_bin_for(node.board, req.preferred_profile)
        if not bit.is_file():
            raise FileNotFoundError(
                f"Need FPGA profile '{req.preferred_profile}' on {node.node_id} ({node.board}), "
                f"active is '{active_prof}', and bitstream is not built yet: {bit}\n"
                f"Build with: projects/fpga-platform/scripts/build.sh {node.board} {req.preferred_profile}"
            )
        subprocess.run(
            [
                str(LOAD_FPGA_SH),
                '--ip', node.ip,
                '--user', node.user,
                '--board', node.board,
                '--profile', req.preferred_profile,
                '--bit', str(bit),
            ],
            env={**os.environ, 'BOARD_PASS': node.password},
            check=True,
        )

    mode_cmd = f"/tmp/sdr-node-ctl mode {req.target_mode}"
    if req.require_2rx and req.target_mode == 'raw-iio':
        mode_cmd += ' --require-2rx'
    _ssh_exec(node, mode_cmd, timeout=10.0)

    if req.needs_tx_daemon or req.needs_rx_daemon:
        tx_bin, rx_bin = ensure_arm_daemons(dry_run=False)
        if req.needs_tx_daemon:
            _scp_upload(node, tx_bin, '/tmp/pluto_ofdm_tx_daemon', timeout=15.0)
            _ssh_exec(node, 'chmod +x /tmp/pluto_ofdm_tx_daemon', timeout=6.0)
        if req.needs_rx_daemon:
            _scp_upload(node, rx_bin, '/tmp/pluto_ofdm_rx_daemon', timeout=15.0)
            _ssh_exec(node, 'chmod +x /tmp/pluto_ofdm_rx_daemon', timeout=6.0)

    plan['prepared_active_profile'] = active_prof if active_prof in req.compatible_profiles else req.preferred_profile
    return plan


def resolve_gnuradio_python() -> str:
    env_py = os.environ.get('PYTHON', '').strip()
    if env_py:
        return env_py
    candidates = [
        sys.executable,
        os.path.expanduser('~/mamba/envs/gnuradio/bin/python'),
        os.path.expanduser('~/miniforge3/envs/gnuradio/bin/python'),
        os.path.expanduser('~/mambaforge/envs/gnuradio/bin/python'),
        os.path.expanduser('~/radioconda/bin/python'),
    ]
    for cand in candidates:
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            try:
                r = subprocess.run([cand, '-c', 'import gnuradio.iio, PyQt5'], capture_output=True, timeout=3.0)
                if r.returncode == 0:
                    return cand
            except Exception:
                pass
    return sys.executable


@dataclass
class LaunchSpec:
    label: str
    argv: list[str]
    cwd: Path
    env: dict[str, str] = field(default_factory=dict)
    startup_delay_s: float = 0.0
    ssh_node: LabNode | None = None
    ssh_cmd: str = ''


def build_single_role_launches(
    role_name: str,
    node: LabNode,
    opts: dict[str, Any],
) -> tuple[SideRequirement, list[LaunchSpec]]:
    if role_name not in SINGLE_ROLES:
        raise ValueError(f"Unknown single-board role '{role_name}' (choices: {', '.join(sorted(SINGLE_ROLES))})")
    spec = SINGLE_ROLES[role_name]
    assert spec.single_req is not None
    freq = float(opts.get('freq', spec.default_freq_hz))
    rx_gain = float(opts.get('rx_gain', spec.default_rx_gain_db))
    headless = bool(opts.get('headless', False))
    simulate = bool(opts.get('simulate', False))
    duration = opts.get('duration')
    extra = list(opts.get('extra', []))

    if role_name == 'fm-rx':
        argv = [
            sys.executable, str(FM_RADIO_DIR / 'RX' / 'fm_rx.py'),
            '--rx-uri', node.uri,
            '--freq', str(freq),
            '--rx-gain', str(rx_gain),
            '--cal-offset-db', str(node.cal_offset_db),
        ]
        if opts.get('udp_audio_dest'):
            argv += ['--udp-audio-dest', str(opts['udp_audio_dest'])]
        if simulate:
            argv += ['--simulate-dbm', str(opts.get('simulate_dbm', -60.0))]
        if headless:
            argv.append('--headless')
        if duration is not None:
            argv += ['--duration', str(float(duration))]
        argv += extra
        return spec.single_req, [LaunchSpec(f'{node.node_id}:fm-rx', argv, FM_RADIO_DIR)]

    if role_name == 'fm-tx':
        tx_atten = effective_tx_atten_db(node, role_name, opts.get('tx_atten'))
        argv = [
            sys.executable, str(FM_RADIO_DIR / 'TX' / 'fm_tx.py'),
            '--tx-uri', node.uri,
            '--freq', str(freq),
            '--tx-atten', str(tx_atten),
        ]
        if simulate:
            argv.append('--dry-run')
        if headless:
            argv.append('--headless')
        if duration is not None:
            argv += ['--duration', str(float(duration))]
        argv += extra
        return spec.single_req, [LaunchSpec(f'{node.node_id}:fm-tx', argv, FM_RADIO_DIR)]

    if role_name in ('sa', 'vna-s21', 'vna-s11'):
        vna_mode = {'sa': 'sa', 'vna-s21': 's21', 'vna-s11': 's11'}[role_name]
        tx_atten = effective_tx_atten_db(node, role_name, opts.get('tx_atten'))
        span = float(opts.get('span', 2e6))
        argv = [
            sys.executable, str(VNA_SA_DIR / 'pluto_vna_sa.py'),
            '--mode', vna_mode,
            '--uri', node.uri,
            '--center-freq', str(freq),
            '--span', str(span),
            '--rx-gain', str(rx_gain),
            '--tx-atten', str(tx_atten),
            '--cal-offset-db', str(node.cal_offset_db),
        ]
        if simulate:
            argv.append('--simulate')
        if headless:
            argv.append('--headless')
        if duration is not None:
            argv += ['--duration', str(float(duration))]
        argv += extra
        return spec.single_req, [LaunchSpec(f'{node.node_id}:{role_name}', argv, VNA_SA_DIR)]

    raise AssertionError(f'Unhandled single role {role_name}')


def build_link_launches(
    role_name: str,
    tx_node: LabNode,
    rx_node: LabNode,
    opts: dict[str, Any],
) -> tuple[SideRequirement, SideRequirement, list[LaunchSpec]]:
    if role_name not in LINK_ROLES:
        raise ValueError(f"Unknown link role '{role_name}' (choices: {', '.join(sorted(LINK_ROLES))})")
    spec = LINK_ROLES[role_name]
    assert spec.tx_req is not None and spec.rx_req is not None

    freq = float(opts.get('freq', spec.default_freq_hz))
    tx_atten = effective_tx_atten_db(tx_node, role_name, opts.get('tx_atten'))
    rx_gain = float(opts.get('rx_gain', spec.default_rx_gain_db))
    headless = bool(opts.get('headless', False))
    simulate = bool(opts.get('simulate', False))
    duration = opts.get('duration')
    sample_rate = int(opts.get('sample_rate', 20_000_000 if role_name in ('ofdm-video',) else (5_000_000 if role_name == 'ofdm-lr-video' else 10_000_000)))
    rate_mbps = int(opts.get('rate', 12 if role_name == 'ofdm-lr-video' else 24))
    extra = list(opts.get('extra', []))

    common_env = {
        'TX_URI': tx_node.uri,
        'RX_URI': rx_node.uri,
        'TX_IP': tx_node.ip,
        'RX_IP': rx_node.ip,
    }
    gr_py = resolve_gnuradio_python()

    if role_name == 'psk-bench':
        argv = [
            gr_py, str(OFDM_LINK_DIR / 'rf-demos' / 'waveform-lab' / 'waveform_lab.py'),
            'mod-bench', '--freq', str(freq),
            '--tx-attenuation', str(tx_atten), '--rx-gain', str(rx_gain),
            *extra,
        ]
        return spec.tx_req, spec.rx_req, [LaunchSpec(f'{tx_node.node_id}->{rx_node.node_id}:psk-bench', argv, OFDM_LINK_DIR / 'rf-demos' / 'waveform-lab', common_env)]

    if role_name == 'waveform-basic':
        argv = [
            gr_py, str(OFDM_LINK_DIR / 'rf-demos' / 'waveform-lab' / 'waveform_lab.py'),
            'basic', '--freq', str(freq),
            '--tx-attenuation', str(tx_atten), '--rx-gain', str(rx_gain),
            *extra,
        ]
        return spec.tx_req, spec.rx_req, [LaunchSpec(f'{tx_node.node_id}->{rx_node.node_id}:waveform-basic', argv, OFDM_LINK_DIR / 'rf-demos' / 'waveform-lab', common_env)]

    if role_name == 'qpsk-file':
        rx_argv = [str(OFDM_LINK_DIR / 'scripts' / 'run-qpsk-file-transfer-rx.sh'), '--rx-uri', rx_node.uri]
        tx_argv = [str(OFDM_LINK_DIR / 'scripts' / 'run-qpsk-file-transfer-tx.sh'), '--tx-uri', tx_node.uri]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:qpsk-file-rx', rx_argv, OFDM_LINK_DIR, common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:qpsk-file-tx', tx_argv, OFDM_LINK_DIR, common_env, 2.0),
        ]

    if role_name == 'qpsk-video':
        rx_argv = [str(OFDM_LINK_DIR / 'scripts' / 'run-qpsk-live-video-rx.sh'), '--rx-uri', rx_node.uri]
        tx_argv = [
            str(OFDM_LINK_DIR / 'scripts' / 'run-qpsk-live-video-tx.sh'),
            '--tx-uri', tx_node.uri,
            '--tx-attenuation', str(tx_atten),
        ]
        if duration is not None:
            tx_argv += ['--duration', str(float(duration))]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:qpsk-video-rx', rx_argv, OFDM_LINK_DIR, common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:qpsk-video-tx', tx_argv, OFDM_LINK_DIR, common_env, 2.0),
        ]

    if role_name == 'ofdm-bench':
        argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'iio_burst_link.py'),
            '--benchmark', '--tx-ip', tx_node.ip, '--rx-ip', rx_node.ip,
            '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--tx-atten', str(tx_atten), '--rx-gain', str(rx_gain),
            *extra,
        ]
        return spec.tx_req, spec.rx_req, [LaunchSpec(f'{tx_node.node_id}->{rx_node.node_id}:ofdm-bench', argv, OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota', common_env)]

    if role_name == 'ofdm-file':
        send_file = str(opts.get('file') or (REPO_ROOT / 'projects' / 'samples' / 'sample.mp4'))
        out_dir = str(opts.get('out_dir') or (REPO_ROOT / 'output' / 'sdr-lab' / 'ofdm-rx-files'))
        rx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_file_transfer.py'),
            '--mode', 'rx', '--out-dir', out_dir,
            '--rx-ip', rx_node.ip, '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--rx-gain', str(rx_gain),
        ]
        tx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_file_transfer.py'),
            '--mode', 'tx', '--file', send_file,
            '--tx-ip', tx_node.ip, '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--tx-atten', str(tx_atten),
        ]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:ofdm-file-rx', rx_argv, OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota', common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:ofdm-file-tx', tx_argv, OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota', common_env, 1.5),
        ]

    if role_name == 'ofdm-video':
        rx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_live_video.py'),
            '--role', 'rx', '--rx-ip', rx_node.ip, '--tx-ip', tx_node.ip,
            '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--rx-gain', str(rx_gain),
        ]
        tx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_live_video.py'),
            '--role', 'tx', '--tx-ip', tx_node.ip, '--rx-ip', rx_node.ip,
            '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--tx-atten', str(tx_atten),
        ]
        if headless:
            rx_argv.append('--headless')
            tx_argv.append('--headless')
        if duration is not None:
            rx_argv += ['--duration', str(float(duration))]
            tx_argv += ['--duration', str(float(duration))]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:ofdm-video-rx', rx_argv, REPO_ROOT, common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:ofdm-video-tx', tx_argv, REPO_ROOT, common_env, 2.0),
        ]

    if role_name == 'ofdm-lr-video':
        rx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_long_range_video.py'),
            '--role', 'rx', '--rx-ip', rx_node.ip, '--tx-ip', tx_node.ip,
            '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--rx-gain', str(rx_gain), '--no-auto-load',
        ]
        tx_argv = [
            sys.executable, str(OFDM_LINK_DIR / 'rf-demos' / 'ofdm-ota' / 'ofdm_long_range_video.py'),
            '--role', 'tx', '--tx-ip', tx_node.ip, '--rx-ip', rx_node.ip,
            '--freq', str(freq), '--sample-rate', str(sample_rate),
            '--rate', str(rate_mbps), '--tx-atten', str(tx_atten), '--no-auto-load',
        ]
        if headless:
            rx_argv.append('--headless')
            tx_argv.append('--headless')
        if duration is not None:
            rx_argv += ['--duration', str(float(duration))]
            tx_argv += ['--duration', str(float(duration))]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:ofdm-lr-video-rx', rx_argv, REPO_ROOT, common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:ofdm-lr-video-tx', tx_argv, REPO_ROOT, common_env, 2.0),
        ]

    if role_name == 'standalone-ofdm':
        frames = int(opts.get('frames', 50))
        rx_cmd = (
            f"/tmp/sdr-node-ctl rf set --freq {int(freq)} --fs {int(sample_rate)} --bw {int(sample_rate)} "
            f"--gain-mode manual --rx-gain {rx_gain} >/dev/null && "
            f"/tmp/pluto_ofdm_rx_daemon --max-polls 8000 --poll-us 200"
        )
        tx_cmd = (
            f"/tmp/sdr-node-ctl rf set --freq {int(freq)} --fs {int(sample_rate)} --bw {int(sample_rate)} "
            f"--tx-atten {tx_atten} --tx-source pl >/dev/null && "
            f"/tmp/pluto_ofdm_tx_daemon --rate {rate_mbps} --bench-frames {frames}"
        )
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:standalone-ofdm-rx', ['ssh', f'{rx_node.user}@{rx_node.ip}', rx_cmd], REPO_ROOT, {}, 0.0, rx_node, rx_cmd),
            LaunchSpec(f'{tx_node.node_id}:standalone-ofdm-tx', ['ssh', f'{tx_node.user}@{tx_node.ip}', tx_cmd], REPO_ROOT, {}, 1.0, tx_node, tx_cmd),
        ]

    if role_name == 'fm-link':
        rx_argv = [
            sys.executable, str(FM_RADIO_DIR / 'RX' / 'fm_rx.py'),
            '--rx-uri', rx_node.uri, '--freq', str(freq),
            '--rx-gain', str(rx_gain), '--cal-offset-db', str(rx_node.cal_offset_db),
        ]
        tx_argv = [
            sys.executable, str(FM_RADIO_DIR / 'TX' / 'fm_tx.py'),
            '--tx-uri', tx_node.uri, '--freq', str(freq), '--tx-atten', str(tx_atten),
        ]
        if simulate:
            rx_argv += ['--simulate-dbm', '-60.0']
            tx_argv.append('--dry-run')
        if headless:
            rx_argv.append('--headless')
            tx_argv.append('--headless')
        if duration is not None:
            rx_argv += ['--duration', str(float(duration))]
            tx_argv += ['--duration', str(float(duration))]
        return spec.tx_req, spec.rx_req, [
            LaunchSpec(f'{rx_node.node_id}:fm-link-rx', rx_argv, FM_RADIO_DIR, common_env, 0.0),
            LaunchSpec(f'{tx_node.node_id}:fm-link-tx', tx_argv, FM_RADIO_DIR, common_env, 1.5),
        ]

    raise AssertionError(f'Unhandled link role {role_name}')


def _parse_kv_spec(raw: str, is_link: bool) -> tuple[str, dict[str, str]]:
    """Parse `role:key=val,key=val` into `(role, kv_dict)`."""
    if ':' not in raw:
        raise ValueError(f"Expected '<role>:<k=v,...>' syntax, got '{raw}'")
    role, rest = raw.split(':', 1)
    kv: dict[str, str] = {}
    for item in rest.split(','):
        if not item.strip():
            continue
        if '=' not in item:
            raise ValueError(f"Expected 'key=val' in '{raw}', got '{item}'")
        k, v = item.split('=', 1)
        kv[k.strip()] = v.strip()
    if is_link and ('tx' not in kv or 'rx' not in kv):
        raise ValueError(f"--link '{raw}' requires both tx=<node> and rx=<node>")
    if not is_link and 'node' not in kv:
        raise ValueError(f"--run '{raw}' requires node=<node>")
    return role.strip(), kv


def validate_scene_assignments(
    nodes: dict[str, LabNode],
    run_specs: list[str],
    link_specs: list[str],
) -> tuple[list[dict[str, Any]], list[LaunchSpec], list[str]]:
    """Plan and conflict-check a multi-board simultaneous lab scene across up to 4 boards."""
    assigned_nodes: dict[str, str] = {}
    tx_freqs: list[tuple[str, float]] = []
    prep_plans: list[dict[str, Any]] = []
    launches: list[LaunchSpec] = []
    warnings: list[str] = []

    def claim(nid: str, tag: str) -> LabNode:
        if nid not in nodes:
            raise KeyError(f"Unknown lab node '{nid}' (available: {', '.join(nodes)})")
        if nid in assigned_nodes:
            raise ValueError(f"Node collision: '{nid}' already assigned to '{assigned_nodes[nid]}', cannot also run '{tag}'")
        assigned_nodes[nid] = tag
        return nodes[nid]

    for raw in link_specs:
        role_name, kv = _parse_kv_spec(raw, is_link=True)
        tx_id, rx_id = kv['tx'], kv['rx']
        if kv.get('swap') in ('1', 'true', 'yes'):
            tx_id, rx_id = rx_id, tx_id
        tx_n = claim(tx_id, f'{role_name}:tx')
        rx_n = claim(rx_id, f'{role_name}:rx')
        opts: dict[str, Any] = {}
        for k in ('freq', 'tx_atten', 'rx_gain', 'duration', 'sample_rate', 'rate'):
            if k in kv:
                opts[k] = float(kv[k])
        if kv.get('headless') in ('1', 'true'):
            opts['headless'] = True
        if kv.get('simulate') in ('1', 'true'):
            opts['simulate'] = True

        tx_req, rx_req, lspecs = build_link_launches(role_name, tx_n, rx_n, opts)
        prep_plans.append(build_prepare_plan(rx_n, rx_req))
        prep_plans.append(build_prepare_plan(tx_n, tx_req))
        launches.extend(lspecs)
        tx_freqs.append((f'{role_name}({tx_n.node_id})', float(opts.get('freq', LINK_ROLES[role_name].default_freq_hz))))

    for raw in run_specs:
        role_name, kv = _parse_kv_spec(raw, is_link=False)
        node = claim(kv['node'], role_name)
        opts = {}
        for k in ('freq', 'span', 'tx_atten', 'rx_gain', 'duration'):
            if k in kv:
                opts[k] = float(kv[k])
        if 'udp_audio_dest' in kv:
            opts['udp_audio_dest'] = kv['udp_audio_dest']
        if kv.get('headless') in ('1', 'true'):
            opts['headless'] = True
        if kv.get('simulate') in ('1', 'true'):
            opts['simulate'] = True

        req, lspecs = build_single_role_launches(role_name, node, opts)
        prep_plans.append(build_prepare_plan(node, req))
        launches.extend(lspecs)
        if SINGLE_ROLES[role_name].transmits:
            tx_freqs.append((f'{role_name}({node.node_id})', float(opts.get('freq', SINGLE_ROLES[role_name].default_freq_hz))))

    # Check TX-vs-TX RF frequency overlap (passive RX/SA monitors on the same RF are intentionally allowed!)
    for i in range(len(tx_freqs)):
        for j in range(i + 1, len(tx_freqs)):
            name_a, fa = tx_freqs[i]
            name_b, fb = tx_freqs[j]
            if abs(fa - fb) < 2.0e6:
                warnings.append(
                    f"TX frequency collision risk: {name_a} @ {fa/1e6:.3f} MHz and {name_b} @ {fb/1e6:.3f} MHz (< 2 MHz apart)"
                )

    return prep_plans, launches, warnings


def execute_launches(launches: list[LaunchSpec], dry_run: bool = False) -> int:
    if dry_run:
        return 0

    procs: list[tuple[LaunchSpec, subprocess.Popen]] = []
    ask_dirs: list[str] = []

    def cleanup():
        for _, p in reversed(procs):
            if p.poll() is None:
                try:
                    os.killpg(os.getpgid(p.pid), signal.SIGTERM)
                except OSError:
                    pass
        deadline = time.monotonic() + 2.0
        for _, p in reversed(procs):
            if p.poll() is None:
                rem = max(0.05, deadline - time.monotonic())
                try:
                    p.wait(timeout=rem)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(p.pid), signal.SIGKILL)
                    except OSError:
                        pass
        for d in ask_dirs:
            shutil.rmtree(d, ignore_errors=True)

    prev_sigint = signal.getsignal(signal.SIGINT)
    prev_sigterm = signal.getsignal(signal.SIGTERM)

    def _sig_handler(signum, frame):
        cleanup()
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGINT, _sig_handler)
    signal.signal(signal.SIGTERM, _sig_handler)

    try:
        for idx, spec in enumerate(launches):
            if idx > 0 and spec.startup_delay_s > 0.0:
                time.sleep(spec.startup_delay_s)
            env = os.environ.copy()
            env.update(spec.env)
            argv = spec.argv
            if spec.ssh_node is not None:
                tmp_dir = tempfile.mkdtemp(prefix='sdrlab_run_')
                ask_dirs.append(tmp_dir)
                ask = os.path.join(tmp_dir, 'ask.sh')
                with open(ask, 'w', encoding='utf-8') as fh:
                    fh.write(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(spec.ssh_node.password)}\n")
                os.chmod(ask, 0o700)
                env['SSH_ASKPASS'] = ask
                env['SSH_ASKPASS_REQUIRE'] = 'force'
                argv = [
                    'ssh',
                    '-o', 'StrictHostKeyChecking=accept-new',
                    '-o', f'UserKnownHostsFile={os.path.join(tmp_dir, "known_hosts")}',
                    '-o', 'ConnectTimeout=4',
                    '-o', 'LogLevel=ERROR',
                    f'{spec.ssh_node.user}@{spec.ssh_node.ip}',
                    spec.ssh_cmd,
                ]
            print(f"[sdr-lab] launch {spec.label}: {' '.join(shlex.quote(a) for a in argv)}", flush=True)
            p = subprocess.Popen(argv, cwd=str(spec.cwd), env=env, start_new_session=True)
            procs.append((spec, p))

        rc = 0
        for spec, p in procs:
            code = p.wait()
            if code != 0 and rc == 0:
                rc = code
                print(f"[sdr-lab] {spec.label} exited with code {code}", file=sys.stderr)
        return rc
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        signal.signal(signal.SIGTERM, prev_sigterm)
        cleanup()


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description='Unified 4-board SDR lab role manager (2x PlutoSky + 2x ZedBoard)')
    p.add_argument('--nodes-env', type=Path, default=None, help='Path to lab-nodes.env')
    p.add_argument('--set-node', action='append', default=[], help='Override node config: <id>:ip=...,board=...')
    p.add_argument('--json', action='store_true', help='Print structured JSON output')

    sub = p.add_subparsers(dest='cmd', required=True)

    sp_nodes = sub.add_parser('nodes', help='List configured 4-board lab inventory and roles')
    sp_nodes.add_argument('--json', action='store_true')

    sp_status = sub.add_parser('status', help='Probe live hardware & FPGA slot state across all boards')
    sp_status.add_argument('--offline', action='store_true', help='Show inventory without SSH/IIO probing')
    sp_status.add_argument('--node', default='', help='Probe a single node ID')
    sp_status.add_argument('--json', action='store_true')

    sp_prep = sub.add_parser('prepare', help='Load required FPGA profile / mode onto a board for a role')
    sp_prep.add_argument('--node', required=True)
    sp_prep.add_argument('--for-role', required=True, choices=sorted(ALL_ROLES))
    sp_prep.add_argument('--side', choices=['tx', 'rx'], default='rx', help='For link roles: prepare as TX or RX')
    sp_prep.add_argument('--dry-run', action='store_true')
    sp_prep.add_argument('--json', action='store_true')

    sp_run = sub.add_parser('run', help='Assign any single board to fm-rx, fm-tx, sa, vna-s21, or vna-s11')
    sp_run.add_argument('role', choices=sorted(SINGLE_ROLES))
    sp_run.add_argument('--node', required=True)
    sp_run.add_argument('--freq', type=float, default=None)
    sp_run.add_argument('--span', type=float, default=2e6)
    sp_run.add_argument('--rx-gain', type=float, default=None)
    sp_run.add_argument('--tx-atten', type=float, default=None)
    sp_run.add_argument('--udp-audio-dest', default='')
    sp_run.add_argument('--duration', type=float, default=None)
    sp_run.add_argument('--headless', action='store_true')
    sp_run.add_argument('--simulate', action='store_true')
    sp_run.add_argument('--no-prepare', action='store_true')
    sp_run.add_argument('--dry-run', action='store_true')
    sp_run.add_argument('--json', action='store_true')

    sp_link = sub.add_parser('link', help='Pair any 2 boards as TX -> RX (with --swap support)')
    sp_link.add_argument('role', choices=sorted(LINK_ROLES))
    sp_link.add_argument('--tx', required=True)
    sp_link.add_argument('--rx', required=True)
    sp_link.add_argument('--swap', action='store_true', help='Swap TX and RX nodes and auto-adjust PA TX attenuation')
    sp_link.add_argument('--freq', type=float, default=None)
    sp_link.add_argument('--sample-rate', type=int, default=None)
    sp_link.add_argument('--rate', type=int, default=None)
    sp_link.add_argument('--tx-atten', type=float, default=None)
    sp_link.add_argument('--rx-gain', type=float, default=None)
    sp_link.add_argument('--duration', type=float, default=None)
    sp_link.add_argument('--file', default=None)
    sp_link.add_argument('--headless', action='store_true')
    sp_link.add_argument('--simulate', action='store_true')
    sp_link.add_argument('--no-prepare', action='store_true')
    sp_link.add_argument('--dry-run', action='store_true')
    sp_link.add_argument('--json', action='store_true')

    sp_scene = sub.add_parser('scene', help='Assign up to all 4 boards simultaneously across custom lab roles')
    sp_scene.add_argument('--link', action='append', default=[], help='e.g. qpsk-video:tx=zed-1,rx=pluto-1,freq=2.45e9')
    sp_scene.add_argument('--run', action='append', default=[], help='e.g. fm-rx:node=pluto-2,freq=95.6e6')
    sp_scene.add_argument('--no-prepare', action='store_true')
    sp_scene.add_argument('--dry-run', action='store_true')
    sp_scene.add_argument('--json', action='store_true')
    return p


def main(argv: list[str] | None = None) -> int:
    p = build_arg_parser()
    args, extra = p.parse_known_args(argv)
    if extra and extra[0] == '--':
        extra = extra[1:]
    nodes = load_lab_nodes(args.nodes_env, args.set_node)
    want_json = bool(getattr(args, 'json', False))

    if args.cmd == 'nodes':
        payload = {
            'nodes': [
                {
                    'node_id': n.node_id, 'ip': n.ip, 'board': n.board,
                    'part': n.expected_part, 'has_pa': n.has_pa,
                    'tx_pa_gain_db': n.tx_pa_gain_db, 'label': n.label,
                }
                for n in nodes.values()
            ],
            'single_roles': {k: v.description for k, v in SINGLE_ROLES.items()},
            'link_roles': {k: v.description for k, v in LINK_ROLES.items()},
        }
        if want_json:
            print(json.dumps(payload, indent=2))
        else:
            print('== 4-Board SDR Lab Inventory ==')
            for n in nodes.values():
                pa = f"+{n.tx_pa_gain_db:.0f} dB PA" if n.has_pa else 'bare AD9361'
                print(f"  {n.node_id:<8} {n.ip:<15} {n.board:<18} {n.expected_part:<11} ({pa})  {n.label}")
            print('\n== Single-Board Roles ==')
            for k, v in SINGLE_ROLES.items():
                print(f"  {k:<16} {v.description}")
            print('\n== Two-Board Link Roles ==')
            for k, v in LINK_ROLES.items():
                print(f"  {k:<16} {v.description}")
        return 0

    if args.cmd == 'status':
        targets = [nodes[args.node]] if args.node else list(nodes.values())
        if args.offline:
            rows = [{'node_id': n.node_id, 'ip': n.ip, 'board_family': n.board, 'expected_part': n.expected_part, 'has_tx_pa': n.has_pa, 'reachable': None} for n in targets]
        else:
            rows = [probe_node(n) for n in targets]
        if want_json:
            print(json.dumps(rows, indent=2))
        else:
            for r in rows:
                state = 'OFFLINE/UNCHECKED' if r.get('reachable') is None else ('ONLINE' if r.get('reachable') else 'UNREACHABLE')
                prof = r.get('fpga_profile', '-')
                cpack = r.get('rx_channels_cpack', '-')
                print(f"  {r['node_id']:<8} {r['ip']:<15} {r.get('board_family','?'):<18} {state:<17} fpga={prof} cpack_rx={cpack}")
        return 0

    if args.cmd == 'prepare':
        node = nodes[args.node]
        spec = ALL_ROLES[args.for_role]
        req = spec.single_req if spec.kind == 'single' else (spec.tx_req if args.side == 'tx' else spec.rx_req)
        assert req is not None
        res = prepare_node(node, req, dry_run=args.dry_run)
        print(json.dumps(res, indent=2) if want_json else f"[sdr-lab] prepared {node.node_id} for {args.for_role}: profile={res['preferred_profile']} mode={res['target_mode']}")
        return 0

    if args.cmd == 'run':
        node = nodes[args.node]
        opts = {
            'span': args.span,
            'udp_audio_dest': args.udp_audio_dest,
            'headless': args.headless,
            'simulate': args.simulate,
            'extra': extra,
        }
        if args.freq is not None:
            opts['freq'] = args.freq
        if args.rx_gain is not None:
            opts['rx_gain'] = args.rx_gain
        if args.tx_atten is not None:
            opts['tx_atten'] = args.tx_atten
        if args.duration is not None:
            opts['duration'] = args.duration
        req, launches = build_single_role_launches(args.role, node, opts)
        prep = build_prepare_plan(node, req)
        if not args.dry_run and not args.no_prepare and not args.simulate:
            prep = prepare_node(node, req, dry_run=False)
        if want_json or args.dry_run:
            print(json.dumps({
                'prepare': prep,
                'commands': [{'label': l.label, 'argv': l.argv, 'env': l.env} for l in launches],
            }, indent=2))
        if args.dry_run:
            return 0
        return execute_launches(launches, dry_run=False)

    if args.cmd == 'link':
        tx_id, rx_id = (args.rx, args.tx) if args.swap else (args.tx, args.rx)
        if tx_id == rx_id:
            p.error('TX and RX nodes must be distinct')
        tx_n, rx_n = nodes[tx_id], nodes[rx_id]
        opts: dict[str, Any] = {'headless': args.headless, 'simulate': args.simulate, 'extra': extra}
        for k in ('freq', 'sample_rate', 'rate', 'tx_atten', 'rx_gain', 'duration', 'file'):
            val = getattr(args, k, None)
            if val is not None:
                opts[k] = val
        tx_req, rx_req, launches = build_link_launches(args.role, tx_n, rx_n, opts)
        prep_rx = build_prepare_plan(rx_n, rx_req)
        prep_tx = build_prepare_plan(tx_n, tx_req)
        if not args.dry_run and not args.no_prepare and not args.simulate:
            prep_rx = prepare_node(rx_n, rx_req, dry_run=False)
            prep_tx = prepare_node(tx_n, tx_req, dry_run=False)
        if want_json or args.dry_run:
            print(json.dumps({
                'tx_node': tx_n.node_id,
                'rx_node': rx_n.node_id,
                'swapped': bool(args.swap),
                'tx_atten_db': effective_tx_atten_db(tx_n, args.role, args.tx_atten),
                'prepare': [prep_rx, prep_tx],
                'commands': [{'label': l.label, 'argv': l.argv, 'env': l.env, 'ssh_cmd': l.ssh_cmd} for l in launches],
            }, indent=2))
        if args.dry_run:
            return 0
        return execute_launches(launches, dry_run=False)

    if args.cmd == 'scene':
        prep_plans, launches, warnings = validate_scene_assignments(nodes, args.run, args.link)
        for w in warnings:
            print(f"[sdr-lab] WARNING: {w}", file=sys.stderr)
        if not args.dry_run and not args.no_prepare:
            # Prepare RXs before TXs cleanly
            req_map: list[tuple[LabNode, SideRequirement]] = []
            # Re-derive exact side requirements from validated specs
            for raw in args.link:
                rname, kv = _parse_kv_spec(raw, is_link=True)
                tid, rid = (kv['rx'], kv['tx']) if kv.get('swap') in ('1', 'true', 'yes') else (kv['tx'], kv['rx'])
                spec = LINK_ROLES[rname]
                assert spec.rx_req and spec.tx_req
                req_map.append((nodes[rid], spec.rx_req))
                req_map.append((nodes[tid], spec.tx_req))
            for raw in args.run:
                rname, kv = _parse_kv_spec(raw, is_link=False)
                spec = SINGLE_ROLES[rname]
                assert spec.single_req
                req_map.append((nodes[kv['node']], spec.single_req))
            for n, rq in req_map:
                prepare_node(n, rq, dry_run=False)
        if want_json or args.dry_run:
            print(json.dumps({
                'warnings': warnings,
                'prepare': prep_plans,
                'commands': [{'label': l.label, 'argv': l.argv, 'env': l.env, 'ssh_cmd': l.ssh_cmd} for l in launches],
            }, indent=2))
        if args.dry_run:
            return 0
        return execute_launches(launches, dry_run=False)

    return 1


if __name__ == '__main__':
    raise SystemExit(main())
