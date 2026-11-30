#!/usr/bin/env python3
import argparse
import json
import os
import re
import signal
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
RESULTS = ROOT.parent.parent / 'results' / 'gnuradio-live-video-2026-11-27'
RXDIR = ROOT / 'RX'
TXDIR = ROOT / 'TX'
RXPY = RXDIR / 'r2_camera_only_rx.py'


def patch_rx_bitrate(bit_rate):
    s = RXPY.read_text()
    s2, n = re.subn(r'self\.bit_rate = bit_rate = \d+', f'self.bit_rate = bit_rate = {bit_rate}', s, count=1)
    if n != 1:
        raise RuntimeError('RX bit_rate patch failed')
    RXPY.write_text(s2)


def terminate(proc):
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3)


def parse_rx(log):
    rx_re = re.compile(r'Complete video frames (\d+) \| Displayed (\d+) \| Bad CRC packets (\d+) \| Lost video frames (\d+)')
    rows = []
    for line in log.splitlines():
        m = rx_re.search(line)
        if m:
            rows.append(tuple(map(int, m.groups())))
    if not rows:
        return {}
    first, last = rows[0], rows[-1]
    peak = max(r[1] for r in rows)
    return {
        'status_samples': len(rows),
        'first_complete': first[0],
        'final_complete': last[0],
        'final_displayed': last[1],
        'peak_displayed': peak,
        'final_bad_crc': last[2],
        'final_lost_units': last[3],
        'complete_delta': last[0] - first[0],
        'bad_crc_delta': last[2] - first[2],
        'lost_delta': last[3] - first[3],
    }


def parse_tx(log):
    tx_re = re.compile(r'Encoded (\d+) \| Dropped \(overload\) (\d+) \| Too large, not sent (\d+)')
    rows = []
    for line in log.splitlines():
        m = tx_re.search(line)
        if m:
            rows.append(tuple(map(int, m.groups())))
    result = {'tx_u_chars': log.count('U')}
    if rows:
        result.update({'tx_final_encoded': rows[-1][0], 'tx_final_dropped': rows[-1][1], 'tx_final_oversize': rows[-1][2]})
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('name')
    ap.add_argument('--bit-rate', type=int, default=2048000)
    ap.add_argument('--video-fps', type=int, default=10)
    ap.add_argument('--max-frame-bytes', type=int, default=19000)
    ap.add_argument('--iio-buffer-size', type=int, default=32768)
    ap.add_argument('--credit-bytes', type=int, default=32768)
    ap.add_argument('--duration', type=float, default=30)
    ap.add_argument('--rx-warmup', type=float, default=float(os.environ.get('VIDEO_RX_WARMUP', '12')),
                    help='Seconds to wait after starting RX before TX')
    ap.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    ap.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    args = ap.parse_args()

    RESULTS.mkdir(parents=True, exist_ok=True)
    patch_rx_bitrate(args.bit_rate)
    subprocess.run(['python3', '-m', 'py_compile', str(RXPY)], check=True)

    rx_log = RESULTS / f'{args.name}-rx.log'
    tx_log = RESULTS / f'{args.name}-tx.log'
    tx_metrics = RESULTS / f'{args.name}-tx-metrics.jsonl'
    rx_metrics = RESULTS / f'{args.name}-rx-metrics.jsonl'
    frame_dir = RESULTS / f'{args.name}-frames'
    frame_dir.mkdir(exist_ok=True)
    for old_metrics in (tx_metrics, rx_metrics):
        if old_metrics.exists():
            old_metrics.unlink()
    env = os.environ.copy()
    env['PYTHONUNBUFFERED'] = '1'
    env['VIDEO_RX_METRICS_LOG'] = str(rx_metrics)
    env['VIDEO_RX_FRAME_DIR'] = str(frame_dir)
    env['RX_URI'] = args.rx_uri
    # Headless-friendly when no Wayland/X11 is attached to this process.
    if not env.get('DISPLAY') and not env.get('WAYLAND_DISPLAY'):
        env.setdefault('QT_QPA_PLATFORM', 'offscreen')
        env.setdefault('VIDEO_TX_NOTIFY', '0')
    with rx_log.open('wb') as rf:
        rx = subprocess.Popen(
            ['python3', 'r2_camera_only_rx.py', '--rx-uri', args.rx_uri],
            cwd=RXDIR, stdout=rf, stderr=subprocess.STDOUT, env=env)
    time.sleep(max(2.0, args.rx_warmup))
    with tx_log.open('wb') as tf:
        tx = subprocess.Popen([
            'python3', 'r2_camera_only_tx.py', '--source-mode', 'test',
            '--tx-uri', args.tx_uri,
            '--bit-rate', str(args.bit_rate), '--video-fps', str(args.video_fps),
            '--max-frame-bytes', str(args.max_frame_bytes),
            '--iio-buffer-size', str(args.iio_buffer_size),
            '--credit-bytes', str(args.credit_bytes),
            '--metrics-log', str(tx_metrics),
            '--frame-dump-dir', str(frame_dir),
        ], cwd=TXDIR, stdout=tf, stderr=subprocess.STDOUT, env=env)
    time.sleep(args.duration)
    terminate(tx)
    time.sleep(1)
    terminate(rx)

    rx_text = rx_log.read_text(errors='replace') if rx_log.exists() else ''
    tx_text = tx_log.read_text(errors='replace') if tx_log.exists() else ''
    summary = {
        'name': args.name,
        'bit_rate': args.bit_rate,
        'video_fps': args.video_fps,
        'max_frame_bytes': args.max_frame_bytes,
        'iio_buffer_size': args.iio_buffer_size,
        'credit_bytes': args.credit_bytes,
        'duration_s': args.duration,
        'tx_metrics': str(tx_metrics),
        'rx_metrics': str(rx_metrics),
        'frame_dir': str(frame_dir),
        'rx_returncode': rx.poll(),
        'tx_returncode': tx.poll(),
    }
    summary.update(parse_rx(rx_text))
    summary.update(parse_tx(tx_text))
    out = RESULTS / f'{args.name}-summary.json'
    out.write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2))


if __name__ == '__main__':
    main()
