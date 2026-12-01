#!/usr/bin/env python3
import argparse
import json
import statistics
from pathlib import Path

RESULTS = Path(__file__).resolve().parents[2] / 'results' / 'gnuradio-live-video-2026-11-27'


def load_jsonl(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def analyze(name, tail_cutoff_s=0.5):
    tx_rows = load_jsonl(RESULTS / f'{name}-tx-metrics.jsonl')
    rx_rows = load_jsonl(RESULTS / f'{name}-rx-metrics.jsonl')
    summary_path = RESULTS / f'{name}-summary.json'
    summary = json.loads(summary_path.read_text()) if summary_path.exists() else {}
    tx = {(d['session'], d['sequence']): d for d in tx_rows}
    rx = {(d['session'], d['sequence']): d for d in rx_rows}
    result = dict(summary)
    result['name'] = name
    if not tx or not rx:
        return result
    tx_end = max(d['mono'] for d in tx.values())
    eval_keys = {k for k, d in tx.items() if d['mono'] <= tx_end - tail_cutoff_s}
    matched_keys = eval_keys & set(rx)
    missing_keys = eval_keys - set(rx)
    latencies = sorted((rx[k]['mono'] - tx[k]['mono']) * 1000 for k in matched_keys)
    rx_times = sorted(rx[k]['mono'] for k in matched_keys)
    result.update({
        'tx_frames_total': len(tx),
        'rx_frames_total': len(rx),
        'tx_frames_evaluated': len(eval_keys),
        'rx_frames_matched': len(matched_keys),
        'frames_missing_before_tail_cutoff': len(missing_keys),
        'missing_sequences': sorted(k[1] for k in missing_keys),
        'frame_delivery_ratio': len(matched_keys) / len(eval_keys) if eval_keys else None,
    })
    if latencies:
        result.update({
            'latency_ms_mean': statistics.mean(latencies),
            'latency_ms_median': statistics.median(latencies),
            'latency_ms_p95': statistics.quantiles(latencies, n=100)[94] if len(latencies) > 1 else latencies[0],
            'latency_ms_min': min(latencies),
            'latency_ms_max': max(latencies),
        })
    if len(rx_times) > 1:
        result['rx_measured_fps'] = (len(rx_times) - 1) / (rx_times[-1] - rx_times[0])
        result['rx_span_s'] = rx_times[-1] - rx_times[0]
    sizes = [d['bytes'] for d in tx.values()]
    result['jpeg_bytes_mean'] = statistics.mean(sizes)
    result['jpeg_bytes_max'] = max(sizes)
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('names', nargs='+')
    ap.add_argument('--output', default=None)
    args = ap.parse_args()
    rows = [analyze(name) for name in args.names]
    text = json.dumps(rows, indent=2) + '\n'
    if args.output:
        Path(args.output).write_text(text)
    print(text)


if __name__ == '__main__':
    main()
