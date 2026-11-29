#!/usr/bin/env python3
import argparse
import json
import subprocess
import sys
from pathlib import Path

import digital_burst_lab as db  # noqa: F401 - ensures local package import path is explicit
import waveform_lab as wl
from run_basic_waveform_demos import RESULTS, plot_rf_spectrogram, run_capture

HERE = Path(__file__).resolve().parent
PAYLOAD_TEXT = 'PLUTOSKY OFDM DEMO: IEEE80211A-INSPIRED TIME-SCALED WAVEFORM OVER TWO-BOARD RF LINK. SEQ=0001\n'


def octave_eval(expr):
    cmd = [
        'flatpak', 'run', 'org.octave.Octave', '--no-gui', '--quiet',
        '--eval', f"cd('{HERE}'); {expr}; quit",
    ]
    return subprocess.run(cmd, text=True, capture_output=True, timeout=180)


def parse_info(path):
    info = {}
    if not Path(path).exists():
        return info
    for line in Path(path).read_text(errors='replace').splitlines():
        if '=' in line:
            k, v = line.split('=', 1)
            info[k] = v
    return info


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--sample-rate', type=int, default=2048000)
    ap.add_argument('--bandwidth', type=int, default=1800000)
    ap.add_argument('--tx-attenuation', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=15.0)
    ap.add_argument('--tx-buffer-size', type=int, default=262144)
    ap.add_argument('--seconds', type=float, default=1.5)
    ap.add_argument('--generate-only', action='store_true')
    args = ap.parse_args()

    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(parents=True, exist_ok=True)
    payload_file = wfdir / 'ofdm-payload.txt'
    payload_file.write_text(PAYLOAD_TEXT)
    waveform = wfdir / 'ofdm-80211a-scaled.cf32'
    gen = octave_eval(
        "ofdm_rf_generate('%s','%s',6,%d,5,0.004)" % (waveform, payload_file, args.sample_rate))
    (RESULTS / 'ofdm-generate-octave.log').write_text(gen.stdout + gen.stderr)
    if gen.returncode != 0 or not waveform.exists():
        raise RuntimeError('OFDM generation failed: ' + gen.stdout + gen.stderr)
    aggregate = {
        'freq': args.freq,
        'sample_rate': args.sample_rate,
        'bandwidth': args.bandwidth,
        'tx_attenuation': args.tx_attenuation,
        'rx_gain': args.rx_gain,
        'payload_text': PAYLOAD_TEXT,
        'waveform': str(waveform),
    }
    if args.generate_only:
        print(json.dumps(aggregate, indent=2))
        return

    class CaptureArgs:
        pass
    cargs = CaptureArgs()
    cargs.sample_rate = args.sample_rate
    cargs.bandwidth = args.bandwidth
    cargs.freq = args.freq
    cargs.tx_attenuation = args.tx_attenuation
    cargs.rx_gain = args.rx_gain
    cargs.tx_buffer_size = args.tx_buffer_size
    capture = run_capture('ofdm_80211a_scaled', waveform, args.seconds, cargs)
    analysis = RESULTS / 'ofdm_80211a_scaled-analysis'
    analysis.mkdir(parents=True, exist_ok=True)
    dec = octave_eval("ofdm_rf_decode('%s','%s',%d)" % (capture, analysis, args.sample_rate))
    (analysis / 'decode-octave.log').write_text(dec.stdout + dec.stderr)
    if dec.returncode != 0:
        raise RuntimeError('OFDM decode failed: ' + dec.stdout + dec.stderr)
    info = parse_info(analysis / 'info.txt')
    decoded = (analysis / 'payload.txt').read_text(errors='replace') if (analysis / 'payload.txt').exists() else ''
    metrics = {
        'info': info,
        'decoded_text': decoded,
        'payload_exact_match': decoded == PAYLOAD_TEXT,
        'payload_bytes': len(decoded.encode('utf-8')),
    }
    (analysis / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', args.sample_rate,
                        'Time-scaled 802.11a-style OFDM RF capture spectrogram', center_hz=0, span_hz=1800000,
                        max_samples=3_000_000)
    aggregate.update({'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics})
    (RESULTS / 'ofdm-demo-summary.json').write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


if __name__ == '__main__':
    main()
