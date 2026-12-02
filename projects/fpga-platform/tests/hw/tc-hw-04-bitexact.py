#!/usr/bin/env python3
"""TC-HW-04: Bit-exact AD9361 internal digital TX->RX loopback verification.

Transmits a deterministic 4096-sample 12-bit I/Q PRBS pattern using GNU Radio's
cyclic IIO DMA sink, captures >10^8 bits (>4.194M complex I/Q samples) via
``iio_readdev``, aligns on the 4096-sample boundary after the startup transient,
and asserts zero bit errors across every 12-bit I and Q word.
"""
import argparse
import json
import os
import stat
import subprocess
import tempfile
import time
from pathlib import Path

import numpy as np
from gnuradio import blocks, gr, iio

PERIOD = 4096


def ensure_askpass(password):
    """Return environment dict configured for non-interactive SSH password auth."""
    env = os.environ.copy()
    if env.get('SSH_ASKPASS'):
        env.setdefault('SSH_ASKPASS_REQUIRE', 'force')
        env.setdefault('DISPLAY', ':0')
        return env, None
    fd, path = tempfile.mkstemp(prefix='fpga_ask_')
    with os.fdopen(fd, 'w') as fh:
        fh.write(f'#!/bin/sh\necho {password}\n')
    os.chmod(path, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
    env['SSH_ASKPASS'] = path
    env['SSH_ASKPASS_REQUIRE'] = 'force'
    env.setdefault('DISPLAY', ':0')
    return env, path


def bsh(ip, user, env, cmd):
    """Run a shell command on the board via SSH and return stripped stdout."""
    res = subprocess.run(
        [
            'ssh',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'ConnectTimeout=5',
            '-o', 'LogLevel=ERROR',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            f'{user}@{ip}',
            cmd,
        ],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def run_bitexact(ip, user, password, sample_rate, num_samples, discard_samples, freq_hz):
    """Run digital TX->RX loopback on *ip* and return result summary dict."""
    env, tmp_ask = ensure_askpass(password)
    phy_dev = None
    orig_rate = None
    tb = None
    try:
        phy_dev = bsh(
            ip, user, env,
            "for d in /sys/bus/iio/devices/iio:device*; do "
            "[ \"$(cat $d/name 2>/dev/null)\" = ad9361-phy ] && basename $d && break; done",
        )
        if not phy_dev:
            raise RuntimeError(f'Could not locate ad9361-phy on {ip}')
        orig_rate = bsh(ip, user, env, f'cat /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')

        # Exact 12-bit signed PRBS words in [-2047, 2047]. Dividing by 2048.0 (exact power of 2)
        # maps val -> round((val/2048.0)*32768) = (val << 4) in float32->sc16 TX DMA cleanly.
        rng = np.random.default_rng(0x504C5554)
        iq12 = rng.integers(-2047, 2048, size=(PERIOD, 2), dtype=np.int16)
        tx_c = ((iq12[:, 0] + 1j * iq12[:, 1]) / 2048.0).astype(np.complex64)
        tx_buf = np.tile(tx_c, 4)  # 16384 complex samples = 4 exact periods

        bsh(ip, user, env, f'echo 1 > /sys/kernel/debug/iio/{phy_dev}/loopback')

        tb = gr.top_block()
        src = blocks.vector_source_c(tx_buf.tolist(), True)
        sink = iio.fmcomms2_sink_fc32(f'ip:{ip}', [True, True], len(tx_buf), True)
        sink.set_samplerate(int(sample_rate))
        sink.set_bandwidth(int(sample_rate * 0.8))
        sink.set_frequency(int(freq_hz))
        sink.set_attenuation(0, 10.0)
        sink.set_filter_params('Auto', '', 0, 0)
        tb.connect(src, sink)
        tb.start()
        time.sleep(0.35)

        raw = subprocess.check_output(
            [
                'iio_readdev',
                '-u', f'ip:{ip}',
                '-b', '65536',
                '-s', str(num_samples),
                'cf-ad9361-lpc',
                'voltage0',
                'voltage1',
            ]
        )
    finally:
        if tb is not None:
            try:
                tb.stop()
                tb.wait()
            except Exception:
                pass
        if phy_dev:
            try:
                bsh(ip, user, env, f'echo 0 > /sys/kernel/debug/iio/{phy_dev}/loopback')
            except Exception:
                pass
            if orig_rate:
                try:
                    bsh(ip, user, env, f'echo {orig_rate} > /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')
                except Exception:
                    pass
        if tmp_ask and os.path.exists(tmp_ask):
            os.unlink(tmp_ask)

    rx = np.frombuffer(raw, dtype='<i2').reshape(-1, 2)
    if len(rx) <= discard_samples + PERIOD:
        raise RuntimeError(f'Capture too short: {len(rx)} samples')

    payload = rx[discard_samples:]
    probe = payload[:PERIOD * 2]
    best_off = 0
    best_err = probe.size + 1
    probe_idx = np.arange(len(probe))
    for off in range(PERIOD):
        expected = iq12[(probe_idx + off) % PERIOD]
        errs = int(np.count_nonzero(probe != expected))
        if errs < best_err:
            best_err = errs
            best_off = off
            if errs == 0:
                break

    idx = (np.arange(len(payload)) + best_off) % PERIOD
    expected_full = iq12[idx]
    diff_mask = payload != expected_full
    word_errors = int(np.count_nonzero(diff_mask))
    sample_errors = int(np.count_nonzero(np.any(diff_mask, axis=1)))
    xor_bits = np.bitwise_xor(payload.astype(np.uint16), expected_full.astype(np.uint16)) & 0x0FFF
    bit_errors = int(np.sum(np.unpackbits(xor_bits.view(np.uint8))))

    samples_checked = int(len(payload))
    bits_checked = samples_checked * 24  # 12-bit I + 12-bit Q

    return {
        'board_ip': ip,
        'sample_rate_hz': int(sample_rate),
        'freq_hz': int(freq_hz),
        'captured_samples': int(len(rx)),
        'discarded_samples': int(discard_samples),
        'samples_checked': samples_checked,
        'bits_checked': bits_checked,
        'period_samples': PERIOD,
        'aligned_offset': int(best_off),
        'sample_errors': sample_errors,
        'word_errors': word_errors,
        'bit_errors': bit_errors,
        'passed': (word_errors == 0 and bits_checked >= 100_000_000),
    }


def main():
    ap = argparse.ArgumentParser(description='TC-HW-04 bit-exact AD9361 digital TX->RX loopback.')
    ap.add_argument('--board-ip', required=True, help='Target board IP (e.g. 192.168.5.200)')
    ap.add_argument('--user', default=os.environ.get('BOARD_USER', 'root'))
    ap.add_argument('--password', default=os.environ.get('BOARD_PASS', 'analog'))
    ap.add_argument('--sample-rate', type=int, default=4_000_000)
    ap.add_argument('--num-samples', type=int, default=4_250_000,
                    help='Total complex samples to capture (default 4,250,000 => >100M bits checked)')
    ap.add_argument('--discard-samples', type=int, default=16_384,
                    help='Initial samples to skip before comparison')
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--output', default=None, help='Write JSON summary to PATH')
    args = ap.parse_args()

    result = run_bitexact(
        args.board_ip,
        args.user,
        args.password,
        args.sample_rate,
        args.num_samples,
        args.discard_samples,
        args.freq,
    )
    text = json.dumps(result, indent=2) + '\n'
    if args.output:
        out_p = Path(args.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(text)
    print(text, end='')
    raise SystemExit(0 if result['passed'] else 1)


if __name__ == '__main__':
    main()
