"""Shared SSH helper for the fpga-platform Python hardware tests.

Mirrors ``ssh-auth.sh``:

* public-key auth is used when a non-interactive key login works
  (``BOARD_AUTH=key|password|auto``, default ``auto``);
* otherwise the vendor password is supplied through a temporary SSH_ASKPASS
  helper that only echoes ``$FPGA_ASKPASS_SECRET`` from its environment (the
  password is never written to disk or placed on a command line), and the
  helper file is removed on exit, including on signals;
* host keys are pinned in a project-local known_hosts file
  (``StrictHostKeyChecking=accept-new``), default
  ``<repo>/output/fpga-platform/board_known_hosts`` (git-ignored), override with
  ``FPGA_KNOWN_HOSTS``.

Usage::

    env, tmp_ask = ensure_askpass(password, ip, user)
    try:
        out = bsh(ip, user, env, 'uname -a')
    finally:
        cleanup_askpass(tmp_ask)
"""
import atexit
import os
import signal
import stat
import subprocess
import tempfile
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parents[4]
_ASKPASS_BODY = '#!/bin/sh\nprintf "%s\\n" "$FPGA_ASKPASS_SECRET"\n'

_auth_opts = None          # set by ensure_askpass()
_pending_cleanup = set()   # askpass files still on disk


def known_hosts_path():
    """Return the project-local known_hosts file, creating it (mode 600)."""
    p = Path(os.environ.get(
        'FPGA_KNOWN_HOSTS',
        _REPO_ROOT / 'output' / 'fpga-platform' / 'board_known_hosts'))
    p.parent.mkdir(parents=True, exist_ok=True)
    if not p.exists():
        p.touch(mode=0o600)
    return p


def _common_opts():
    return [
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', f'UserKnownHostsFile={known_hosts_path()}',
        '-o', f'ConnectTimeout={os.environ.get("FPGA_SSH_TIMEOUT", "5")}',
        '-o', 'LogLevel=ERROR',
    ]


def _key_login_works(ip, user):
    res = subprocess.run(
        ['ssh', *_common_opts(), '-o', 'BatchMode=yes',
         '-o', 'PreferredAuthentications=publickey',
         '-o', 'PasswordAuthentication=no', f'{user}@{ip}', 'true'],
        capture_output=True)
    return res.returncode == 0


def cleanup_askpass(path):
    """Remove the temporary askpass helper (idempotent)."""
    if path:
        _pending_cleanup.discard(path)
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass


def _cleanup_all():
    for p in list(_pending_cleanup):
        cleanup_askpass(p)


def _install_signal_cleanup():
    def handler(signum, _frame):
        _cleanup_all()
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, handler)


atexit.register(_cleanup_all)


def ensure_askpass(password, ip, user='root'):
    """Pick the auth mode; return ``(env, askpass_path_or_None)``.

    The caller removes the helper with ``cleanup_askpass`` (also done on exit
    and on SIGINT/SIGTERM as a safety net).
    """
    global _auth_opts
    env = os.environ.copy()
    mode = os.environ.get('BOARD_AUTH', 'auto')
    if mode not in ('auto', 'key', 'password'):
        raise SystemExit(f"BOARD_AUTH must be auto, key or password (got '{mode}')")
    if env.get('SSH_ASKPASS'):
        env.setdefault('SSH_ASKPASS_REQUIRE', 'force')
        _auth_opts = _common_opts()
        return env, None
    if mode == 'auto':
        mode = 'key' if _key_login_works(ip, user) else 'password'
    if mode == 'key':
        _auth_opts = _common_opts() + [
            '-o', 'BatchMode=yes', '-o', 'PreferredAuthentications=publickey']
        return env, None
    fd, path = tempfile.mkstemp(prefix='fpga_ask_')
    _pending_cleanup.add(path)
    with os.fdopen(fd, 'w') as fh:
        fh.write(_ASKPASS_BODY)
    os.chmod(path, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
    _install_signal_cleanup()
    env['SSH_ASKPASS'] = path
    env['SSH_ASKPASS_REQUIRE'] = 'force'
    env['FPGA_ASKPASS_SECRET'] = password
    env.setdefault('DISPLAY', ':0')
    _auth_opts = _common_opts() + [
        '-o', 'PreferredAuthentications=password', '-o', 'PubkeyAuthentication=no']
    print(f'note: key auth unavailable for {user}@{ip}, using password auth',
          flush=True)
    return env, path


def bsh(ip, user, env, cmd):
    """Run a shell command on the board via SSH and return stripped stdout."""
    if _auth_opts is None:
        raise RuntimeError('call ensure_askpass() before bsh()')
    res = subprocess.run(
        ['ssh', *_auth_opts, f'{user}@{ip}', cmd],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def capture_rx_iio(ip, num_samples=65536, discard=0, buf_size=16384):
    """Capture 12-bit sign-extended int16 I/Q samples via iio_readdev."""
    import numpy as np

    raw = subprocess.check_output(
        [
            'iio_readdev',
            '-u', f'ip:{ip}',
            '-b', str(buf_size),
            '-s', str(num_samples),
            'cf-ad9361-lpc',
            'voltage0',
            'voltage1',
        ]
    )
    arr = np.frombuffer(raw, dtype='<i2').reshape(-1, 2)
    return arr[discard:] if discard > 0 else arr
