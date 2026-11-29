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
from scipy import signal
from scipy.io import wavfile

import waveform_lab as wl

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RESULTS = ROOT / 'results' / 'waveform-lab-2026-11-27'


def plot_rf_spectrogram(capture, out, fs, title, center_hz=150000, span_hz=180000, max_samples=3_000_000):
    x = wl.read_cf32(capture)[:max_samples]
    f, t, z = signal.stft(x, fs=fs, nperseg=4096, noverlap=3072, return_onesided=False)
    f = np.fft.fftshift(f)
    z = np.fft.fftshift(z, axes=0)
    mag = 20 * np.log10(np.abs(z) + 1e-9)
    plt.figure(figsize=(11, 5))
    plt.pcolormesh(t, f / 1000, mag, shading='auto', cmap='viridis')
    plt.ylim((center_hz - span_hz / 2) / 1000, (center_hz + span_hz / 2) / 1000)
    plt.xlabel('Time (s)')
    plt.ylabel('Baseband frequency (kHz)')
    plt.title(title)
    plt.colorbar(label='Magnitude (dB)')
    plt.tight_layout()
    plt.savefig(out, dpi=150)
    plt.close()


def plot_envelope(env_path, out, dot_s):
    env = np.load(env_path)
    t = np.arange(len(env)) / (wl.FS // 8)
    plt.figure(figsize=(11, 3.5))
    plt.plot(t, env)
    plt.xlabel('Time (s)')
    plt.ylabel('Envelope amplitude')
    plt.title('OOK/CW envelope after frequency translation and low-pass filtering')
    plt.grid(True, alpha=0.3)
    plt.tight_layout()
    plt.savefig(out, dpi=150)
    plt.close()


def plot_audio_compare(rx_wav, tx_wav, out, title):
    rx = wavfile.read(rx_wav)[1].astype(np.float32) / 32768.0
    tx = wavfile.read(tx_wav)[1].astype(np.float32) / 32768.0
    n = min(len(rx), len(tx), 5 * wl.AUDIO_FS)
    t = np.arange(n) / wl.AUDIO_FS
    plt.figure(figsize=(11, 4))
    plt.plot(t, tx[:n], label='TX reference', alpha=0.75)
    plt.plot(t, rx[:n], label='RX demodulated', alpha=0.65)
    plt.xlabel('Time (s)')
    plt.ylabel('Normalized audio amplitude')
    plt.title(title)
    plt.legend()
    plt.grid(True, alpha=0.3)
    plt.tight_layout()
    plt.savefig(out, dpi=150)
    plt.close()


def run_capture(name, waveform, seconds, args):
    capture = RESULTS / f'{name}-capture.cf32'
    cmd = [
        sys.executable, str(HERE / 'run_waveform_capture.py'),
        '--waveform', str(waveform), '--capture', str(capture), '--name', name,
        '--seconds', str(seconds), '--sample-rate', str(getattr(args, 'sample_rate', wl.FS)), '--bandwidth', str(args.bandwidth),
        '--freq', str(args.freq), '--tx-attenuation', str(args.tx_attenuation),
        '--rx-gain', str(args.rx_gain), '--tx-buffer-size', str(args.tx_buffer_size), '--log-dir', str(RESULTS),
    ]
    proc = subprocess.run(cmd, text=True, capture_output=True, timeout=seconds + 35)
    (RESULTS / f'{name}-runner.stdout.log').write_text(proc.stdout + proc.stderr)
    if proc.returncode != 0:
        raise RuntimeError(f'capture failed for {name}: {proc.stdout}\n{proc.stderr}')
    return capture


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--bandwidth', type=int, default=768000)
    ap.add_argument('--tx-attenuation', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--tx-buffer-size', type=int, default=262144)
    ap.add_argument('--generate-only', action='store_true')
    args = ap.parse_args()

    RESULTS.mkdir(parents=True, exist_ok=True)
    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(exist_ok=True)
    aggregate = {'freq': args.freq, 'bandwidth': args.bandwidth, 'tx_attenuation': args.tx_attenuation, 'rx_gain': args.rx_gain, 'tx_buffer_size': args.tx_buffer_size, 'demos': {}}

    audio = wl.make_test_audio()
    save_ref = RESULTS / 'audio-reference.wav'
    wl.save_audio(save_ref, audio)

    ook_wf = wfdir / 'ook-morse.cf32'
    am_wf = wfdir / 'am-audio.cf32'
    fm_wf = wfdir / 'nbfm-audio.cf32'
    fsk_wf = wfdir / 'fsk-text.cf32'
    aggregate['generation'] = {
        'ook': wl.generate_ook(ook_wf, pad_to_s=8.0),
        'am': wl.generate_am_audio(am_wf, audio),
        'nbfm': wl.generate_nbfm_audio(fm_wf, audio),
        'fsk': wl.generate_fsk_text(fsk_wf, 'PLUTOSKY FSK TELEMETRY: TEMP=31.2C VOLT=5.02V SEQ=0001'),
    }
    wl.save_audio(RESULTS / 'audio-reference.wav', audio)
    if args.generate_only:
        print(json.dumps(aggregate, indent=2))
        return

    demos = [
        ('ook_morse', ook_wf, 6.0),
        ('am_audio', am_wf, 5.2),
        ('nbfm_audio', fm_wf, 5.2),
        ('fsk_text', fsk_wf, 3.0),
    ]
    for idx, (name, waveform, seconds) in enumerate(demos):
        if idx:
            time.sleep(1.5)
        capture = run_capture(name, waveform, seconds, args)
        analysis = RESULTS / f'{name}-analysis'
        if name == 'ook_morse':
            metrics = wl.decode_ook(capture, analysis)
            plot_envelope(analysis / 'envelope.npy', analysis / 'envelope.png', 0.04)
        elif name == 'am_audio':
            metrics = wl.demod_am(capture, analysis, audio)
            plot_audio_compare(analysis / 'rx-am.wav', analysis / 'tx-reference.wav', analysis / 'audio-compare.png', 'AM audio: TX reference vs RF-demodulated RX')
        elif name == 'nbfm_audio':
            metrics = wl.demod_nbfm(capture, analysis, audio)
            plot_audio_compare(analysis / 'rx-nbfm.wav', analysis / 'tx-reference.wav', analysis / 'audio-compare.png', 'NBFM audio: TX reference vs RF-demodulated RX')
        else:
            metrics = wl.decode_fsk_text(capture, analysis)
        plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', wl.FS, f'{name} RF capture spectrogram')
        aggregate['demos'][name] = {'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics}
        print(name, json.dumps(metrics, indent=2), flush=True)

    (RESULTS / 'basic-waveform-demos-summary.json').write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


if __name__ == '__main__':
    main()
