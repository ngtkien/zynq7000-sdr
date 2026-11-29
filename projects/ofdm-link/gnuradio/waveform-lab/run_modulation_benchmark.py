#!/usr/bin/env python3
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import numpy as np

import digital_burst_lab as db
import waveform_lab as wl
from run_basic_waveform_demos import RESULTS, plot_rf_spectrogram, run_capture


def plot_constellation(analysis, modulation):
    z = np.load(analysis / 'rx-data-symbols.npy')
    hard = np.load(analysis / 'rx-hard-symbols.npy')
    plt.figure(figsize=(5.5, 5.5))
    plt.scatter(z.real, z.imag, s=5, alpha=0.35, label='RX samples')
    plt.scatter(hard.real, hard.imag, s=18, alpha=0.15, label='Hard decisions')
    lim = max(1.8, float(np.max(np.abs(z))) * 1.15)
    plt.xlim(-lim, lim)
    plt.ylim(-lim, lim)
    plt.grid(True, alpha=0.3)
    plt.gca().set_aspect('equal')
    plt.xlabel('In-phase')
    plt.ylabel('Quadrature')
    plt.title(f'{modulation.upper()} RF-demodulated data constellation')
    plt.tight_layout()
    plt.savefig(analysis / 'constellation.png', dpi=150)
    plt.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--tx-attenuation', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--tx-buffer-size', type=int, default=262144)
    ap.add_argument('--seconds', type=float, default=1.5)
    ap.add_argument('--generate-only', action='store_true')
    args = ap.parse_args()

    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(parents=True, exist_ok=True)
    aggregate = {
        'freq': args.freq,
        'bandwidth': args.bandwidth,
        'tx_attenuation': args.tx_attenuation,
        'rx_gain': args.rx_gain,
        'tx_buffer_size': args.tx_buffer_size,
        'symbol_rate': db.SYM_RATE,
        'modulations': {},
    }
    waveforms = {}
    for mod in ['bpsk', 'qpsk', '8psk', '16qam']:
        wf = wfdir / f'digital-{mod}.cf32'
        meta = db.generate_digital_burst(wf, mod)
        waveforms[mod] = (wf, meta)
        aggregate['modulations'][mod] = {'generation': meta}
    if args.generate_only:
        print(json.dumps(aggregate, indent=2))
        return

    for idx, (mod, (wf, meta)) in enumerate(waveforms.items()):
        if idx:
            time.sleep(1.5)
        name = f'pskmqam_{mod}'
        capture = run_capture(name, wf, args.seconds, args)
        analysis = RESULTS / f'{name}-analysis'
        metrics = db.decode_digital_burst(capture, analysis, mod)
        plot_constellation(analysis, mod)
        plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', wl.FS, f'{mod.upper()} digital-burst RF capture spectrogram', span_hz=160000)
        aggregate['modulations'][mod].update({'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics})
        print(mod, json.dumps(metrics, indent=2), flush=True)

    out = RESULTS / 'modulation-benchmark-summary.json'
    out.write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


if __name__ == '__main__':
    main()
