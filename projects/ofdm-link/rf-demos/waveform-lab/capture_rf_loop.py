#!/usr/bin/env python3
import argparse
import json
import os
import subprocess
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def terminate(proc):
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--waveform', required=True)
    ap.add_argument('--capture', required=True)
    ap.add_argument('--name', required=True)
    ap.add_argument('--seconds', type=float, required=True)
    ap.add_argument('--sample-rate', type=int, default=1024000)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    ap.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    ap.add_argument('--tx-attenuation', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--tx-buffer-size', type=int, default=262144)
    ap.add_argument('--tx-delay', type=float, default=1.0)
    ap.add_argument('--log-dir', default=None)
    args = ap.parse_args()

    waveform = Path(args.waveform).resolve()
    capture = Path(args.capture).resolve()
    log_dir = Path(args.log_dir).resolve() if args.log_dir else capture.parent
    log_dir.mkdir(parents=True, exist_ok=True)
    capture.parent.mkdir(parents=True, exist_ok=True)
    n = int(round(args.seconds * args.sample_rate))
    env = os.environ.copy()
    env['PYTHONUNBUFFERED'] = '1'

    rx_log = log_dir / f'{args.name}-rx-capture.log'
    tx_log = log_dir / f'{args.name}-tx.log'
    with rx_log.open('wb') as rf:
        rx = subprocess.Popen([
            'python3', str(HERE / 'rx_iq_capture.py'), str(capture),
            '--num-samples', str(n), '--rx-uri', args.rx_uri, '--sample-rate', str(args.sample_rate),
            '--bandwidth', str(args.bandwidth), '--freq', str(args.freq),
            '--rx-gain', str(args.rx_gain),
        ], stdout=rf, stderr=subprocess.STDOUT, env=env)
    time.sleep(args.tx_delay)
    with tx_log.open('wb') as tf:
        tx = subprocess.Popen([
            'python3', str(HERE / 'tx_iq_file.py'), str(waveform),
            '--tx-uri', args.tx_uri, '--sample-rate', str(args.sample_rate), '--bandwidth', str(args.bandwidth),
            '--freq', str(args.freq), '--tx-attenuation', str(args.tx_attenuation),
            '--buffer-size', str(args.tx_buffer_size), '--repeat',
        ], stdout=tf, stderr=subprocess.STDOUT, env=env)
    try:
        rx_rc = rx.wait(timeout=args.seconds + args.tx_delay + 15)
    except subprocess.TimeoutExpired:
        terminate(rx)
        rx_rc = rx.wait()
    time.sleep(0.3)
    terminate(tx)
    size = capture.stat().st_size if capture.exists() else 0
    result = {
        'name': args.name,
        'waveform': str(waveform),
        'capture': str(capture),
        'seconds': args.seconds,
        'sample_rate': args.sample_rate,
        'bandwidth': args.bandwidth,
        'freq': args.freq,
        'tx_attenuation': args.tx_attenuation,
        'rx_gain': args.rx_gain,
        'tx_buffer_size': args.tx_buffer_size,
        'expected_samples': n,
        'captured_samples': size // 8,
        'capture_bytes': size,
        'rx_returncode': rx_rc,
        'tx_returncode': tx.poll(),
        'rx_log': str(rx_log),
        'tx_log': str(tx_log),
    }
    out = log_dir / f'{args.name}-capture-meta.json'
    out.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))
    if result['captured_samples'] != n:
        raise SystemExit(2)


if __name__ == '__main__':
    main()
