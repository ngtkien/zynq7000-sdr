#!/usr/bin/env python3
import argparse
import json
import time
from pathlib import Path

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt

import waveform_lab as wl
from run_basic_waveform_demos import RESULTS, run_capture

TEXT = 'PLUTOSKY FSK TELEMETRY: TEMP=31.2C VOLT=5.02V SEQ=0001'
BASE = {'bit_rate': 8000, 'deviation_hz': 8000, 'tx_attenuation': 10.0, 'rx_gain': 35.0}


def experiment_matrix():
    rows = []
    def add(group, key, value):
        cfg = dict(BASE)
        cfg[key] = value
        rows.append((group, key, value, cfg))
    for v in [4000, 8000, 16000, 32000]:
        add('bit_rate', 'bit_rate', v)
    for v in [4000, 8000, 16000]:
        add('deviation', 'deviation_hz', v)
    for v in [10.0, 20.0, 30.0, 40.0]:
        add('tx_attenuation', 'tx_attenuation', v)
    for v in [25.0, 35.0, 45.0]:
        add('rx_gain', 'rx_gain', v)
    seen = set()
    out = []
    for row in rows:
        cfg = row[3]
        ident = tuple(cfg.items())
        if ident not in seen:
            seen.add(ident)
            out.append(row)
    return out


def plot_summary(rows, out):
    groups = {}
    for row in rows:
        groups.setdefault(row['group'], []).append(row)
    fig, axes = plt.subplots(2, 2, figsize=(11, 7))
    for ax, group in zip(axes.flat, ['bit_rate', 'deviation', 'tx_attenuation', 'rx_gain']):
        rr = sorted(groups[group], key=lambda r: r['value'])
        x = [str(r['value']) for r in rr]
        y = [100.0 * r['metrics']['frames_crc_ok'] / max(1, r['metrics']['frames_detected']) for r in rr]
        det = [r['metrics']['frames_detected'] for r in rr]
        ax.bar(x, y)
        ax.set_ylim(0, 105)
        ax.set_ylabel('CRC-OK frames (%)')
        ax.set_title(group.replace('_', ' '))
        for i, (yy, dd) in enumerate(zip(y, det)):
            ax.text(i, min(102, yy + 2), str(dd), ha='center', fontsize=8)
    fig.suptitle('FSK parameter sweep: CRC-OK ratio (labels: detected frame count)')
    fig.tight_layout()
    fig.savefig(out, dpi=150)
    plt.close(fig)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--tx-buffer-size', type=int, default=262144)
    ap.add_argument('--seconds', type=float, default=2.0)
    args = ap.parse_args()

    wfdir = RESULTS / 'generated-waveforms' / 'fsk-sweep'
    wfdir.mkdir(parents=True, exist_ok=True)
    results = []
    for idx, (group, key, value, cfg) in enumerate(experiment_matrix()):
        if idx:
            time.sleep(1.2)
        name = f"fsk_sweep_{group}_{str(value).replace('.', 'p')}"
        wf = wfdir / f'{name}.cf32'
        gen = wl.generate_fsk_text(
            wf, TEXT, bit_rate=int(cfg['bit_rate']), deviation_hz=float(cfg['deviation_hz']), repeats=1)
        class CaptureArgs:
            pass
        cargs = CaptureArgs()
        cargs.bandwidth = args.bandwidth
        cargs.freq = args.freq
        cargs.tx_attenuation = cfg['tx_attenuation']
        cargs.rx_gain = cfg['rx_gain']
        cargs.tx_buffer_size = args.tx_buffer_size
        capture = run_capture(name, wf, args.seconds, cargs)
        analysis = RESULTS / f'{name}-analysis'
        metrics = wl.decode_fsk_text(capture, analysis, bit_rate=int(cfg['bit_rate']))
        detected = metrics['frames_detected']
        ok = metrics['frames_crc_ok']
        row = {
            'name': name,
            'group': group,
            'key': key,
            'value': value,
            'config': cfg,
            'generation': gen,
            'capture': str(capture),
            'analysis': str(analysis),
            'metrics': metrics,
            'crc_ok_ratio': ok / detected if detected else 0.0,
        }
        results.append(row)
        print(name, json.dumps({'detected': detected, 'crc_ok': ok, 'ratio': row['crc_ok_ratio']}, indent=2), flush=True)

    summary = {'freq': args.freq, 'bandwidth': args.bandwidth, 'seconds': args.seconds, 'base': BASE, 'results': results}
    (RESULTS / 'fsk-parameter-sweep-summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    plot_summary(results, RESULTS / 'fsk-parameter-sweep.png')
    print('SUMMARY', json.dumps(summary, indent=2))


if __name__ == '__main__':
    main()
