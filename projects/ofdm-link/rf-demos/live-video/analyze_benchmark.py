#!/usr/bin/env python3
"""Compute summary statistics and per-frame latencies from TX/RX JSONL logs."""
import argparse
import csv
import json
import statistics
import sys
from pathlib import Path

RESULTS = Path(__file__).resolve().parents[2] / 'results' / 'gnuradio-live-video-2026-11-27'


def load_jsonl(path):
    """Load newline-delimited JSON objects from *path*, or return [] if missing."""
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def _require_clock_field(rows, clock, label):
    """Ensure every row carries the requested timestamp key."""
    missing = [idx + 1 for idx, row in enumerate(rows) if clock not in row or row[clock] is None]
    if missing:
        raise SystemExit(
            f"{label} log is missing '{clock}' timestamps (first missing at line {missing[0]}). "
            "Use '--clock mono' for older single-host logs, or re-record with updated video_tx/video_rx."
        )


def analyze_logs(
    tx_path,
    rx_path,
    name=None,
    summary_path=None,
    tail_cutoff_s=0.5,
    clock='mono',
    clock_offset_ms=0.0,
):
    """Analyze paired TX/RX JSONL logs and return ``(summary_dict, per_frame_rows)``."""
    tx_path = Path(tx_path)
    rx_path = Path(rx_path)
    tx_rows = load_jsonl(tx_path)
    rx_rows = load_jsonl(rx_path)
    summary = json.loads(Path(summary_path).read_text()) if summary_path and Path(summary_path).exists() else {}

    result = dict(summary)
    if name is not None:
        result['name'] = name
    result['clock'] = clock
    result['clock_offset_ms'] = clock_offset_ms

    if not tx_rows or not rx_rows:
        return result, []

    _require_clock_field(tx_rows, clock, f'TX ({tx_path})')
    _require_clock_field(rx_rows, clock, f'RX ({rx_path})')

    tx = {(d['session'], d['sequence']): d for d in tx_rows}
    rx = {(d['session'], d['sequence']): d for d in rx_rows}

    session_end = {}
    for (sess, _), d in tx.items():
        t = d[clock]
        if sess not in session_end or t > session_end[sess]:
            session_end[sess] = t

    eval_keys = {k for k, d in tx.items() if d[clock] <= session_end[k[0]] - tail_cutoff_s}
    matched_eval_keys = eval_keys & set(rx)
    missing_keys = eval_keys - set(rx)

    all_matched_keys = sorted(
        set(tx) & set(rx),
        key=lambda k: (tx[k][clock], k[0], k[1]),
    )
    frame_rows = []
    for k in all_matched_keys:
        tx_t = tx[k][clock]
        rx_t = rx[k][clock]
        lat_ms = (rx_t - tx_t) * 1000.0 - clock_offset_ms
        frame_rows.append({
            'session': k[0],
            'sequence': k[1],
            'jpeg_bytes': tx[k]['bytes'],
            'tx_time_s': tx_t,
            'rx_time_s': rx_t,
            'latency_ms': lat_ms,
        })

    eval_latencies = sorted(
        (rx[k][clock] - tx[k][clock]) * 1000.0 - clock_offset_ms
        for k in matched_eval_keys
    )
    rx_times = sorted(rx[k][clock] for k in matched_eval_keys)

    result.update({
        'tx_frames_total': len(tx),
        'rx_frames_total': len(rx),
        'tx_frames_evaluated': len(eval_keys),
        'rx_frames_matched': len(matched_eval_keys),
        'frames_missing_before_tail_cutoff': len(missing_keys),
        'missing_sequences': sorted(k[1] for k in missing_keys),
        'frame_delivery_ratio': len(matched_eval_keys) / len(eval_keys) if eval_keys else None,
    })
    if eval_latencies:
        result.update({
            'latency_ms_mean': statistics.mean(eval_latencies),
            'latency_ms_median': statistics.median(eval_latencies),
            'latency_ms_p95': statistics.quantiles(eval_latencies, n=100)[94] if len(eval_latencies) > 1 else eval_latencies[0],
            'latency_ms_min': min(eval_latencies),
            'latency_ms_max': max(eval_latencies),
        })
    if len(rx_times) > 1 and rx_times[-1] > rx_times[0]:
        result['rx_measured_fps'] = (len(rx_times) - 1) / (rx_times[-1] - rx_times[0])
        result['rx_span_s'] = rx_times[-1] - rx_times[0]
    sizes = [d['bytes'] for d in tx.values()]
    result['jpeg_bytes_mean'] = statistics.mean(sizes)
    result['jpeg_bytes_max'] = max(sizes)
    return result, frame_rows


def analyze(name, tail_cutoff_s=0.5, clock='mono', clock_offset_ms=0.0):
    """Backward-compatible wrapper returning summary dict for a named benchmark run."""
    result, _ = analyze_logs(
        RESULTS / f'{name}-tx-metrics.jsonl',
        RESULTS / f'{name}-rx-metrics.jsonl',
        name=name,
        summary_path=RESULTS / f'{name}-summary.json',
        tail_cutoff_s=tail_cutoff_s,
        clock=clock,
        clock_offset_ms=clock_offset_ms,
    )
    return result


def write_per_frame_csv(csv_path, labeled_frames):
    """Write matched per-frame latency records to CSV."""
    path = Path(csv_path)
    if path.parent and not path.parent.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
    fieldnames = ['run', 'session', 'sequence', 'jpeg_bytes', 'tx_time_s', 'rx_time_s', 'latency_ms']
    with path.open('w', newline='') as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        for run_label, row in labeled_frames:
            writer.writerow({
                'run': run_label,
                'session': row['session'],
                'sequence': row['sequence'],
                'jpeg_bytes': row['jpeg_bytes'],
                'tx_time_s': f"{row['tx_time_s']:.6f}",
                'rx_time_s': f"{row['rx_time_s']:.6f}",
                'latency_ms': f"{row['latency_ms']:.3f}",
            })


def print_frame_table(labeled_frames):
    """Print a concise per-frame latency table to stderr so stdout remains valid JSON."""
    print('run\tsession\tseq\tbytes\tlatency_ms', file=sys.stderr)
    for run_label, row in labeled_frames:
        print(
            f"{run_label}\t{row['session']}\t{row['sequence']}\t{row['jpeg_bytes']}\t{row['latency_ms']:.2f}",
            file=sys.stderr,
        )


def main():
    ap = argparse.ArgumentParser(
        description='Analyze live-video TX/RX JSONL metrics logs and per-frame latencies.'
    )
    ap.add_argument('names', nargs='*', help='Benchmark run name(s) under results/gnuradio-live-video-2026-11-27/')
    ap.add_argument('--tx-log', default=None, help='Standalone TX metrics JSONL path (requires --rx-log)')
    ap.add_argument('--rx-log', default=None, help='Standalone RX metrics JSONL path (requires --tx-log)')
    ap.add_argument('--clock', choices=('mono', 'wall'), default='mono',
                    help="Clock field used for latency: 'mono' (1 PC) or 'wall' (2 NTP-synced PCs)")
    ap.add_argument('--clock-offset-ms', type=float, default=0.0,
                    help='Clock offset (RX_clock - TX_clock) in ms subtracted from raw latency')
    ap.add_argument('--tail-cutoff', type=float, default=0.5,
                    help='Exclude TX frames within the last N seconds of each session from delivery ratio')
    ap.add_argument('--per-frame-csv', default=None,
                    help='Write per-frame matched latencies to CSV')
    ap.add_argument('--print-frames', action='store_true',
                    help='Print per-frame latency table to stderr (keeps stdout valid JSON)')
    ap.add_argument('--output', default=None, help='Write JSON summary output to PATH')
    args = ap.parse_args()

    has_pair = bool(args.tx_log or args.rx_log)
    if has_pair:
        if not (args.tx_log and args.rx_log):
            ap.error('--tx-log and --rx-log must be provided together')
        if args.names:
            ap.error('Cannot combine positional run names with --tx-log/--rx-log')
    elif not args.names:
        ap.error('Provide either benchmark run name(s) or both --tx-log and --rx-log')

    summaries = []
    labeled_frames = []

    if has_pair:
        run_label = Path(args.tx_log).stem
        summary, frames = analyze_logs(
            args.tx_log,
            args.rx_log,
            name=run_label,
            tail_cutoff_s=args.tail_cutoff,
            clock=args.clock,
            clock_offset_ms=args.clock_offset_ms,
        )
        summaries.append(summary)
        for row in frames:
            labeled_frames.append((run_label, row))
    else:
        for name in args.names:
            summary, frames = analyze_logs(
                RESULTS / f'{name}-tx-metrics.jsonl',
                RESULTS / f'{name}-rx-metrics.jsonl',
                name=name,
                summary_path=RESULTS / f'{name}-summary.json',
                tail_cutoff_s=args.tail_cutoff,
                clock=args.clock,
                clock_offset_ms=args.clock_offset_ms,
            )
            summaries.append(summary)
            for row in frames:
                labeled_frames.append((name, row))

    if args.per_frame_csv:
        write_per_frame_csv(args.per_frame_csv, labeled_frames)
    if args.print_frames:
        print_frame_table(labeled_frames)

    text = json.dumps(summaries, indent=2) + '\n'
    if args.output:
        Path(args.output).write_text(text)
    print(text)


if __name__ == '__main__':
    main()
