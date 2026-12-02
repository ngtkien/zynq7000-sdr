#!/usr/bin/env python3
"""TC-RF-01 / TC-RF-02: CW spectral purity and TX attenuation step monotonicity.

Transmits a cyclic complex CW tone at +tone_offset_hz from TX while stepping
TX attenuation, captures 131072 complex samples on RX at each step, and
measures peak frequency, CFO, tone power (dBFS), SFDR, noise floor, and
step-by-step power monotonicity. Supports both preliminary --mode ota and
50 dB coax/attenuator --mode coax runs.
"""
import argparse
import json
import os
import statistics
import time
from pathlib import Path

import numpy as np
from gnuradio import blocks, gr, iio


def capture_iq(rx_uri, freq_hz, sample_rate, bandwidth, rx_gain, num_samples, discard_samples=16384):
    """Capture *num_samples* complex64 IQ samples after discarding *discard_samples*."""
    total = int(discard_samples + num_samples)
    tb = gr.top_block()
    src = iio.fmcomms2_source_fc32(rx_uri, [True, True], 65536)
    src.set_len_tag_key('')
    src.set_frequency(int(freq_hz))
    src.set_samplerate(int(sample_rate))
    src.set_gain_mode(0, 'manual')
    src.set_gain(0, float(rx_gain))
    src.set_quadrature(True)
    src.set_rfdc(True)
    src.set_bbdc(True)
    src.set_filter_params('Auto', '', 0, 0)
    head = blocks.head(gr.sizeof_gr_complex, total)
    sink = blocks.vector_sink_c()
    tb.connect(src, head, sink)
    tb.run()
    data = np.asarray(sink.data(), dtype=np.complex64)
    if len(data) < total:
        raise RuntimeError(f'Short RX capture: got {len(data)} < {total}')
    return data[discard_samples:]


def analyze_tone(iq, sample_rate, expected_tone_hz):
    """Analyze CW spectrum using a Hann window."""
    n = len(iq)
    win = np.hanning(n).astype(np.float64)
    win_norm = np.sum(win)
    spec = np.fft.fftshift(np.fft.fft(iq.astype(np.complex128) * win)) / win_norm
    freqs = np.fft.fftshift(np.fft.fftfreq(n, d=1.0 / sample_rate))
    pwr_dbfs = 20.0 * np.log10(np.maximum(np.abs(spec), 1e-12))

    # Locate the intended tone within +/- 60 kHz of expected_tone_hz.
    tone_band = np.abs(freqs - expected_tone_hz) <= 60_000.0
    if not np.any(tone_band):
        raise RuntimeError('Expected tone band outside Nyquist span')
    tone_indices = np.flatnonzero(tone_band)
    tone_idx = int(tone_indices[np.argmax(pwr_dbfs[tone_indices])])
    peak_freq_hz = float(freqs[tone_idx])
    cfo_hz = float(peak_freq_hz - expected_tone_hz)
    tone_power_dbfs = float(pwr_dbfs[tone_idx])

    # DC bin region (|f| <= 3 kHz)
    dc_mask = np.abs(freqs) <= 3_000.0
    dc_leakage_dbfs = float(np.max(pwr_dbfs[dc_mask]))

    # Mask DC (+/- 3 kHz) and Hann tone mainlobe (+/- 8 bins) before measuring SFDR and noise floor.
    bin_mask = np.ones(n, dtype=bool)
    bin_mask[dc_mask] = False
    lo = max(0, tone_idx - 8)
    hi = min(n, tone_idx + 9)
    bin_mask[lo:hi] = False

    spur_indices = np.flatnonzero(bin_mask)
    worst_spur_idx = int(spur_indices[np.argmax(pwr_dbfs[spur_indices])])
    worst_spur_hz = float(freqs[worst_spur_idx])
    worst_spur_dbfs = float(pwr_dbfs[worst_spur_idx])
    sfdr_db = float(tone_power_dbfs - worst_spur_dbfs)
    noise_floor_dbfs = float(np.median(pwr_dbfs[bin_mask]))

    return {
        'peak_freq_hz': round(peak_freq_hz, 2),
        'cfo_hz': round(cfo_hz, 2),
        'tone_power_dbfs': round(tone_power_dbfs, 3),
        'dc_leakage_dbfs': round(dc_leakage_dbfs, 3),
        'worst_spur_hz': round(worst_spur_hz, 2),
        'worst_spur_dbfs': round(worst_spur_dbfs, 3),
        'sfdr_db': round(sfdr_db, 3),
        'noise_floor_dbfs': round(noise_floor_dbfs, 3),
        'peak_abs': round(float(np.max(np.abs(iq))), 5),
    }


def main():
    ap = argparse.ArgumentParser(description='TC-RF CW purity and TX power sweep.')
    ap.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    ap.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--sample-rate', type=int, default=2_048_000)
    ap.add_argument('--tone-offset-hz', type=float, default=200_000.0)
    ap.add_argument('--tone-amp', type=float, default=0.35)
    ap.add_argument('--rx-gain', type=float, default=30.0)
    ap.add_argument('--tx-attens', default='30,25,20,15,10',
                    help='Comma-separated TX attenuation values in dB')
    ap.add_argument('--fft-size', type=int, default=131_072)
    ap.add_argument('--mode', choices=('ota', 'coax'), default='ota')
    ap.add_argument('--output', default=None, help='Write JSON report to PATH')
    args = ap.parse_args()

    attens = [float(x.strip()) for x in args.tx_attens.split(',') if x.strip()]
    buf_len = 16384
    cycles = max(1, round(args.tone_offset_hz * buf_len / args.sample_rate))
    actual_tone_hz = cycles * args.sample_rate / buf_len
    n = np.arange(buf_len, dtype=np.float64)
    tone = (args.tone_amp * np.exp(1j * 2.0 * np.pi * cycles * n / buf_len)).astype(np.complex64)

    tx_tb = gr.top_block()
    src = blocks.vector_source_c(tone.tolist(), True)
    sink = iio.fmcomms2_sink_fc32(args.tx_uri, [True, True], buf_len, True)
    sink.set_len_tag_key('')
    sink.set_bandwidth(int(args.sample_rate * 0.8))
    sink.set_frequency(int(args.freq))
    sink.set_samplerate(int(args.sample_rate))
    sink.set_attenuation(0, attens[0])
    sink.set_filter_params('Auto', '', 0, 0)
    tx_tb.connect(src, sink)
    tx_tb.start()

    steps = []
    try:
        time.sleep(0.4)
        for atten in attens:
            sink.set_attenuation(0, atten)
            time.sleep(0.35)
            iq = capture_iq(
                args.rx_uri,
                args.freq,
                args.sample_rate,
                int(args.sample_rate * 0.8),
                args.rx_gain,
                args.fft_size,
            )
            metrics = analyze_tone(iq, args.sample_rate, actual_tone_hz)
            metrics['tx_atten_db'] = atten
            if steps:
                prev = steps[-1]
                expected_delta = prev['tx_atten_db'] - atten
                measured_delta = metrics['tone_power_dbfs'] - prev['tone_power_dbfs']
                metrics['expected_step_delta_db'] = round(expected_delta, 3)
                metrics['measured_step_delta_db'] = round(measured_delta, 3)
                metrics['step_error_db'] = round(measured_delta - expected_delta, 3)
            steps.append(metrics)
    finally:
        tx_tb.stop()
        tx_tb.wait()

    deltas = [s['measured_step_delta_db'] for s in steps if 'measured_step_delta_db' in s]
    step_errors = [abs(s['step_error_db']) for s in steps if 'step_error_db' in s]
    # Check signed monotonicity relative to expected attenuation change direction
    monotonic = all(
        (s['measured_step_delta_db'] > 0 if s['expected_step_delta_db'] > 0 else s['measured_step_delta_db'] < 0)
        for s in steps if 'measured_step_delta_db' in s
    )
    saturated = any(s['peak_abs'] >= 0.95 for s in steps)

    report = {
        'mode': args.mode,
        'tx_uri': args.tx_uri,
        'rx_uri': args.rx_uri,
        'freq_hz': int(args.freq),
        'sample_rate_hz': int(args.sample_rate),
        'requested_tone_offset_hz': float(args.tone_offset_hz),
        'actual_tone_offset_hz': float(actual_tone_hz),
        'rx_gain_db': float(args.rx_gain),
        'fft_size': int(args.fft_size),
        'steps': steps,
        'monotonic': monotonic,
        'max_abs_step_error_db': round(max(step_errors), 3) if step_errors else 0.0,
        'mean_sfdr_db': round(statistics.mean(s['sfdr_db'] for s in steps), 3),
        'rx_saturated': saturated,
        'passed': bool(monotonic and not saturated and len(steps) == len(attens)),
    }
    text = json.dumps(report, indent=2) + '\n'
    if args.output:
        out_p = Path(args.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(text)
    print(text, end='')
    raise SystemExit(0 if report['passed'] else 1)


if __name__ == '__main__':
    main()
