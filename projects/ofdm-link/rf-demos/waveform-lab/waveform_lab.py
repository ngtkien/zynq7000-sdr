#!/usr/bin/env python3
"""Standalone PlutoSky GNU Radio waveform-lab CLI & DSP library."""
import argparse
import json
import os
import subprocess
import sys
import time
import zlib
from pathlib import Path

import numpy as np
from scipy import signal
from scipy.io import wavfile

FS = 1024000
AUDIO_FS = 48000
OFFSET_HZ = 150000.0


def write_cf32(path, x):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    np.asarray(x, dtype=np.complex64).tofile(path)


def read_cf32(path):
    return np.fromfile(path, dtype=np.complex64)


def freq_shift(x, fs, hz):
    n = np.arange(len(x), dtype=np.float64)
    return x * np.exp(2j * np.pi * hz * n / fs)


def lowpass_decimate(x, cutoff_hz, fs, down):
    taps = signal.firwin(513, cutoff_hz / (fs / 2))
    y = signal.filtfilt(taps, 1.0, x)
    return y[::down]


def normalized_xcorr_peak(rx, tx):
    rx = np.asarray(rx, dtype=np.float64)
    tx = np.asarray(tx, dtype=np.float64)
    tx = tx - np.mean(tx)
    if len(rx) < len(tx) or not np.linalg.norm(tx):
        return 0.0, 0
    corr = signal.correlate(rx - np.mean(rx), tx, mode='valid', method='fft')
    energy = np.cumsum(np.concatenate(([0.0], (rx - np.mean(rx)) ** 2)))
    win = energy[len(tx):] - energy[:-len(tx)]
    denom = np.sqrt(np.maximum(win, 1e-18)) * np.linalg.norm(tx)
    vals = corr / np.maximum(denom, 1e-18)
    k = int(np.argmax(np.abs(vals)))
    return float(vals[k]), k


def save_audio(path, audio, fs=AUDIO_FS):
    a = np.asarray(audio, dtype=np.float64)
    peak = np.max(np.abs(a)) if len(a) else 1.0
    if peak > 0:
        a = a / peak * 0.85
    wavfile.write(path, fs, (a * 32767).astype(np.int16))


def make_test_audio(duration=4.0, fs=AUDIO_FS):
    t = np.arange(int(duration * fs)) / fs
    audio = np.zeros_like(t)
    notes = [392.0, 523.25, 659.25, 783.99, 659.25, 523.25, 440.0, 587.33]
    note_len = duration / len(notes)
    for i, f in enumerate(notes):
        seg = (t >= i * note_len) & (t < (i + 1) * note_len)
        tt = t[seg] - i * note_len
        env = np.minimum(1.0, tt / 0.03) * np.minimum(1.0, (note_len - tt) / 0.04)
        audio[seg] = env * (0.75 * np.sin(2 * np.pi * f * tt) + 0.18 * np.sin(2 * np.pi * 2 * f * tt))
    audio += 0.035 * np.sin(2 * np.pi * 220 * t)
    return audio / max(1e-9, np.max(np.abs(audio))) * 0.75


def resample_audio_to_rf(audio, audio_fs, rf_fs, rf_len):
    n = np.arange(rf_len) * audio_fs / rf_fs
    xp = np.arange(len(audio))
    return np.interp(n, xp, audio, left=audio[0], right=audio[-1])


MORSE = {
    'A': '.-', 'B': '-...', 'C': '-.-.', 'D': '-..', 'E': '.', 'F': '..-.',
    'G': '--.', 'H': '....', 'I': '..', 'J': '.---', 'K': '-.-', 'L': '.-..',
    'M': '--', 'N': '-.', 'O': '---', 'P': '.--.', 'Q': '--.-', 'R': '.-.',
    'S': '...', 'T': '-', 'U': '..-', 'V': '...-', 'W': '.--', 'X': '-..-',
    'Y': '-.--', 'Z': '--..', '0': '-----', '1': '.----', '2': '..---',
    '3': '...--', '4': '....-', '5': '.....', '6': '-....', '7': '--...',
    '8': '---..', '9': '----.'
}
MORSE_INV = {v: k for k, v in MORSE.items()}


def morse_units(message):
    units = []
    for ci, ch in enumerate(message.upper()):
        if ch == ' ':
            units.append(('word', 7))
            continue
        for si, sym in enumerate(MORSE[ch]):
            units.append(('on', 1 if sym == '.' else 3))
            if si != len(MORSE[ch]) - 1:
                units.append(('off', 1))
        if ci != len(message) - 1 and message[ci + 1] != ' ':
            units.append(('off', 3))
    return units


def generate_ook(path, message='OFDM LINK', fs=FS, offset=OFFSET_HZ, dot_s=0.04, amplitude=0.35, pad_to_s=None):
    units = morse_units(message)
    total_units = sum(u for _, u in units)
    total = int((total_units * dot_s + 1.0) * fs)
    if pad_to_s is not None:
        total = max(total, int(pad_to_s * fs))
    env = np.zeros(total, dtype=np.float64)
    pos = int(0.25 * fs)
    ramp_n = max(1, int(0.002 * fs))
    ramp = 0.5 - 0.5 * np.cos(np.pi * np.arange(ramp_n) / ramp_n)
    for kind, count in units:
        n = int(count * dot_s * fs)
        if kind == 'on':
            seg = np.ones(n)
            r = min(ramp_n, n // 2)
            seg[:r] *= ramp[:r]
            seg[-r:] *= ramp[:r][::-1]
            env[pos:pos+n] = np.maximum(env[pos:pos+n], seg)
        pos += n
    t = np.arange(total) / fs
    x = amplitude * env * np.exp(2j * np.pi * offset * t)
    write_cf32(path, x.astype(np.complex64))
    return {'message': message, 'fs': fs, 'offset': offset, 'dot_s': dot_s, 'duration_s': total / fs, 'samples': total, 'pad_to_s': pad_to_s}


def binary_runs(mask):
    if not len(mask):
        return []
    edges = np.flatnonzero(np.diff(mask.astype(np.int8))) + 1
    starts = np.concatenate(([0], edges))
    ends = np.concatenate((edges, [len(mask)]))
    return [(bool(mask[s]), int(s), int(e), int(e - s)) for s, e in zip(starts, ends)]


def decode_ook(capture_path, outdir, fs=FS, offset=OFFSET_HZ, dot_s=0.04):
    outdir = Path(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    x = read_cf32(capture_path)
    x = freq_shift(x, fs, -offset)
    y = lowpass_decimate(x, 10000, fs, 8)
    fsd = fs // 8
    env0 = np.abs(y)
    env = signal.filtfilt(np.ones(32) / 32, 1.0, env0)
    low = float(np.percentile(env, 30))
    high = float(np.percentile(env, 98))
    thr = low + 0.22 * (high - low)
    mask = env > thr
    runs = binary_runs(mask)
    dot_n = dot_s * fsd
    pieces = []
    cur = ''
    words = []
    events = []
    for ri, (on, s, e, n) in enumerate(runs):
        if not on:
            continue
        if n < 0.45 * dot_n:
            continue
        sym = '.' if n < 2.2 * dot_n else '-'
        cur += sym
        events.append({'start_s': s / fsd, 'duration_s': n / fsd, 'symbol': sym})
        gap = 999.0
        if ri + 1 < len(runs) and not runs[ri + 1][0]:
            gap = runs[ri + 1][3] / fsd
        if gap > 2.2 * dot_s:
            if cur in MORSE_INV:
                pieces.append(MORSE_INV[cur])
            else:
                pieces.append('?')
            cur = ''
            if gap > 5.5 * dot_s:
                pieces.append(' ')
    if cur:
        pieces.append(MORSE_INV.get(cur, '?'))
    decoded = ''.join(pieces).strip()
    np.save(outdir / 'envelope.npy', env.astype(np.float32))
    metrics = {
        'decoded_text': decoded,
        'threshold': thr,
        'envelope_low_p30': low,
        'envelope_high_p98': high,
        'events': events,
        'event_count': len(events),
        'fs': fs,
        'offset': offset,
        'dot_s': dot_s,
    }
    (outdir / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    return metrics


def generate_am_audio(path, audio, fs=FS, offset=OFFSET_HZ, audio_fs=AUDIO_FS, modulation=0.8, amplitude=0.28):
    rf_len = int(round(len(audio) * fs / audio_fs))
    a = resample_audio_to_rf(audio, audio_fs, fs, rf_len)
    t = np.arange(rf_len) / fs
    x = amplitude * (1.0 + modulation * a) * np.exp(2j * np.pi * offset * t)
    write_cf32(path, x.astype(np.complex64))
    return {'fs': fs, 'offset': offset, 'duration_s': rf_len / fs, 'samples': rf_len, 'modulation': modulation}


def demod_am(capture_path, outdir, tx_audio, fs=FS, offset=OFFSET_HZ, audio_fs=AUDIO_FS):
    outdir = Path(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    x = read_cf32(capture_path)
    x = freq_shift(x, fs, -offset)
    y = lowpass_decimate(x, 30000, fs, 8)
    fsd = fs // 8
    env = np.abs(y)
    ratio = audio_fs / fsd
    rx = signal.resample_poly(env, 3, 8)
    rx = rx - np.mean(rx)
    sos_hp = signal.butter(4, 80.0, 'highpass', fs=audio_fs, output='sos')
    sos_lp = signal.butter(6, 4000.0, 'lowpass', fs=audio_fs, output='sos')
    rx = signal.sosfiltfilt(sos_lp, signal.sosfiltfilt(sos_hp, rx))
    if len(rx) > int(len(x) * audio_fs / fs) + audio_fs:
        rx = rx[:int(len(x) * audio_fs / fs) + audio_fs]
    corr, lag = normalized_xcorr_peak(rx, tx_audio)
    save_audio(outdir / 'rx-am.wav', rx, audio_fs)
    save_audio(outdir / 'tx-reference.wav', tx_audio, audio_fs)
    metrics = {'audio_corr_peak': corr, 'audio_lag_samples': lag, 'audio_lag_ms': 1000 * lag / audio_fs, 'rx_audio_len_s': len(rx) / audio_fs}
    (outdir / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    return metrics


def generate_nbfm_audio(path, audio, fs=FS, offset=OFFSET_HZ, audio_fs=AUDIO_FS, deviation_hz=5000, amplitude=0.32):
    rf_len = int(round(len(audio) * fs / audio_fs))
    a = resample_audio_to_rf(audio, audio_fs, fs, rf_len)
    phase = 2 * np.pi * deviation_hz * np.cumsum(a) / fs
    t = np.arange(rf_len) / fs
    x = amplitude * np.exp(1j * (2 * np.pi * offset * t + phase))
    write_cf32(path, x.astype(np.complex64))
    return {'fs': fs, 'offset': offset, 'duration_s': rf_len / fs, 'samples': rf_len, 'deviation_hz': deviation_hz}


def demod_nbfm(capture_path, outdir, tx_audio, fs=FS, offset=OFFSET_HZ, audio_fs=AUDIO_FS):
    outdir = Path(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    x = read_cf32(capture_path)
    x = freq_shift(x, fs, -offset)
    y = lowpass_decimate(x, 40000, fs, 8)
    fsd = fs // 8
    demod = np.angle(y[1:] * np.conj(y[:-1])) * fsd / (2 * np.pi)
    demod = demod - np.mean(demod)
    rx = signal.resample_poly(demod, 3, 8)
    rx = rx - np.mean(rx)
    corr, lag = normalized_xcorr_peak(rx, tx_audio)
    save_audio(outdir / 'rx-nbfm.wav', rx, audio_fs)
    save_audio(outdir / 'tx-reference.wav', tx_audio, audio_fs)
    metrics = {'audio_corr_peak': corr, 'audio_lag_samples': lag, 'audio_lag_ms': 1000 * lag / audio_fs, 'rx_audio_len_s': len(rx) / audio_fs}
    (outdir / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    return metrics


def bits_for_bytes(data):
    return np.unpackbits(np.frombuffer(data, dtype=np.uint8)).astype(np.uint8)


def bytes_for_bits(bits):
    bits = np.asarray(bits, dtype=np.uint8)
    pad = (-len(bits)) % 8
    if pad:
        bits = np.concatenate((bits, np.zeros(pad, dtype=np.uint8)))
    return np.packbits(bits).tobytes()


def fsk_frame_bits(payload):
    preamble = np.tile(np.array([0, 1], dtype=np.uint8), 32)
    sync = bits_for_bytes(bytes.fromhex('acdda4e2'))
    length = bits_for_bytes(bytes([len(payload)]))
    body = bits_for_bytes(payload)
    crc = bits_for_bytes(zlib.crc32(payload).to_bytes(4, 'big'))
    tail = np.zeros(16, dtype=np.uint8)
    return np.concatenate((preamble, sync, length, body, crc, tail))


def generate_fsk_text(path, text, fs=FS, offset=OFFSET_HZ, bit_rate=8000, deviation_hz=8000, amplitude=0.32, repeats=8):
    payload = text.encode('utf-8')
    if len(payload) > 255:
        raise ValueError('FSK payload too long')
    bits = fsk_frame_bits(payload)
    sps = fs // bit_rate
    if fs % bit_rate:
        raise ValueError('sample rate must be an integer multiple of bit rate')
    one_frame = np.repeat(bits.astype(np.float64) * 2 - 1, sps)
    gap = np.zeros(int(0.02 * fs))
    unit = np.concatenate((one_frame, gap))
    vals = np.tile(unit, repeats)
    phase = 2 * np.pi * deviation_hz * np.cumsum(vals) / fs
    t = np.arange(len(vals)) / fs
    x = amplitude * np.exp(1j * (2 * np.pi * offset * t + phase))
    write_cf32(path, x.astype(np.complex64))
    return {'fs': fs, 'offset': offset, 'bit_rate': bit_rate, 'deviation_hz': deviation_hz, 'samples': len(vals), 'duration_s': len(vals) / fs, 'frame_bits': len(bits), 'text': text, 'repeats': repeats}


def decode_fsk_text(capture_path, outdir, fs=FS, offset=OFFSET_HZ, bit_rate=8000):
    outdir = Path(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    x = read_cf32(capture_path)
    x = freq_shift(x, fs, -offset)
    down = 16
    fsd = fs // down
    y = lowpass_decimate(x, 45000, fs, down)
    disc = np.angle(y[1:] * np.conj(y[:-1])) * fsd / (2 * np.pi)
    disc = disc - np.median(disc)
    sps = fsd // bit_rate
    if fsd % bit_rate:
        raise ValueError('decimated rate must be integer multiple of bit rate')
    pre_bits = np.tile(np.array([0, 1], dtype=np.uint8), 32)
    pre_syms = np.repeat(pre_bits.astype(np.float64) * 2 - 1, sps)
    corr = signal.correlate(disc, pre_syms, mode='valid', method='fft')
    corr_abs = np.abs(corr)
    peak_count = min(64, len(corr_abs))
    peak_idx = np.argsort(corr_abs)[-peak_count:][::-1]
    best = None
    for idx in peak_idx[:20]:
        sign = 1 if corr[idx] >= 0 else -1
        start = int(idx)
        bitpos = start + np.arange(160) * sps + sps // 2
        if np.max(bitpos) >= len(disc):
            continue
        vals = sign * disc[bitpos]
        bits = (vals > 0).astype(np.uint8)
        preamble_score = np.mean(bits[:64] == pre_bits)
        sync_bits = bits[64:96]
        score = preamble_score
        if best is None or score > best[0]:
            best = (score, start, sign)
    starts = []
    if best is not None:
        _, start0, sign0 = best
        step_est = int(round((len(fsk_frame_bits(b"x")) * sps)))
    threshold = np.max(corr_abs) * 0.45 if len(corr_abs) else 0
    peaks, _ = signal.find_peaks(corr_abs, height=threshold, distance=int(40 * sps))
    decoded_frames = []
    bit_rows = []
    sync_ref = bits_for_bytes(bytes.fromhex('acdda4e2'))
    for pk in peaks:
        sign = 1 if corr[pk] >= 0 else -1
        max_bits = int((len(disc) - pk - sps // 2) // sps)
        max_bits = min(max_bits, 1000)
        pos = pk + np.arange(max_bits) * sps + sps // 2
        vals = sign * disc[pos]
        bits = (vals > 0).astype(np.uint8)
        if len(bits) < 104 or np.mean(bits[:64] == pre_bits) < 0.70:
            continue
        sync = bits[64:96]
        sync_errors = int(np.sum(sync != sync_ref))
        if sync_errors > 5:
            continue
        length = int(np.packbits(bits[96:104])[0])
        need = 64 + 32 + 8 + length * 8 + 32
        if len(bits) < need:
            continue
        payload_bits = bits[104:104 + length * 8]
        crc_bits = bits[104 + length * 8:need]
        payload = bytes_for_bits(payload_bits)[:length]
        crc_rx = int.from_bytes(bytes_for_bits(crc_bits)[:4], 'big')
        crc_calc = zlib.crc32(payload) & 0xffffffff
        ok = crc_rx == crc_calc
        decoded_frames.append({
            'start_index': int(pk),
            'sync_errors': sync_errors,
            'length': length,
            'payload_text': payload.decode('utf-8', errors='replace'),
            'crc_ok': ok,
            'crc_rx': f'{crc_rx:08x}',
            'crc_calc': f'{crc_calc:08x}',
        })
        bit_rows.append(bits[:need])
    unique = []
    seen = set()
    for f in decoded_frames:
        key = (f['payload_text'], f['crc_ok'])
        if key not in seen:
            seen.add(key)
            unique.append(f)
    metrics = {
        'frames_detected': len(decoded_frames),
        'frames_crc_ok': sum(1 for f in decoded_frames if f['crc_ok']),
        'unique_payloads': unique,
        'peak_threshold': float(threshold),
        'corr_peak': float(np.max(corr_abs)) if len(corr_abs) else 0.0,
        'sps_after_decimation': sps,
    }
    (outdir / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    return metrics


HERE = Path(__file__).resolve().parent
RESULTS = HERE.parents[1] / 'results' / 'waveform-lab-2026-11-27'
FSK_TEXT = 'PLUTOSKY FSK TELEMETRY: TEMP=31.2C VOLT=5.02V SEQ=0001'
FSK_BASE = {'bit_rate': 8000, 'deviation_hz': 8000, 'tx_attenuation': 10.0, 'rx_gain': 35.0}
OFDM_PAYLOAD_TEXT = 'PLUTOSKY OFDM DEMO: IEEE80211A-INSPIRED TIME-SCALED WAVEFORM OVER TWO-BOARD RF LINK. SEQ=0001\n'


def _plt():
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    return plt


def plot_rf_spectrogram(capture, out, fs, title, center_hz=150000, span_hz=180000, max_samples=3_000_000):
    plt = _plt()
    x = read_cf32(capture)[:max_samples]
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


def _plot_envelope(env_path, out):
    plt = _plt()
    env = np.load(env_path)
    t = np.arange(len(env)) / (FS // 8)
    plt.figure(figsize=(11, 3.5))
    plt.plot(t, env)
    plt.xlabel('Time (s)')
    plt.ylabel('Envelope amplitude')
    plt.title('OOK/CW envelope after frequency translation and low-pass filtering')
    plt.grid(True, alpha=0.3)
    plt.tight_layout()
    plt.savefig(out, dpi=150)
    plt.close()


def _plot_audio_compare(rx_wav, tx_wav, out, title):
    plt = _plt()
    rx = wavfile.read(rx_wav)[1].astype(np.float32) / 32768.0
    tx = wavfile.read(tx_wav)[1].astype(np.float32) / 32768.0
    n = min(len(rx), len(tx), 5 * AUDIO_FS)
    t = np.arange(n) / AUDIO_FS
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


def _plot_fsk_sweep(rows, out):
    plt = _plt()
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


def _plot_constellation(analysis, modulation):
    plt = _plt()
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


def _terminate_proc(proc):
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3)


def _run_capture_subprocess(name, waveform, seconds, args):
    capture = RESULTS / f'{name}-capture.cf32'
    cmd = [
        sys.executable, str(Path(__file__).resolve()), 'capture',
        '--waveform', str(waveform), '--capture', str(capture), '--name', name,
        '--seconds', str(seconds), '--sample-rate', str(getattr(args, 'sample_rate', FS)),
        '--bandwidth', str(args.bandwidth), '--freq', str(args.freq),
        '--tx-attenuation', str(args.tx_attenuation), '--rx-gain', str(args.rx_gain),
        '--tx-buffer-size', str(args.tx_buffer_size), '--log-dir', str(RESULTS),
    ]
    proc = subprocess.run(cmd, text=True, capture_output=True, timeout=seconds + 35)
    (RESULTS / f'{name}-runner.stdout.log').write_text(proc.stdout + proc.stderr)
    if proc.returncode != 0:
        raise RuntimeError(f'capture failed for {name}: {proc.stdout}\n{proc.stderr}')
    return capture


def cmd_basic(args):
    RESULTS.mkdir(parents=True, exist_ok=True)
    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(exist_ok=True)
    aggregate = {
        'freq': args.freq, 'bandwidth': args.bandwidth,
        'tx_attenuation': args.tx_attenuation, 'rx_gain': args.rx_gain,
        'tx_buffer_size': args.tx_buffer_size, 'demos': {},
    }
    audio = make_test_audio()
    save_audio(RESULTS / 'audio-reference.wav', audio)
    ook_wf = wfdir / 'ook-morse.cf32'
    am_wf = wfdir / 'am-audio.cf32'
    fm_wf = wfdir / 'nbfm-audio.cf32'
    fsk_wf = wfdir / 'fsk-text.cf32'
    aggregate['generation'] = {
        'ook': generate_ook(ook_wf, pad_to_s=8.0),
        'am': generate_am_audio(am_wf, audio),
        'nbfm': generate_nbfm_audio(fm_wf, audio),
        'fsk': generate_fsk_text(fsk_wf, FSK_TEXT),
    }
    save_audio(RESULTS / 'audio-reference.wav', audio)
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
        capture = _run_capture_subprocess(name, waveform, seconds, args)
        analysis = RESULTS / f'{name}-analysis'
        if name == 'ook_morse':
            metrics = decode_ook(capture, analysis)
            _plot_envelope(analysis / 'envelope.npy', analysis / 'envelope.png')
        elif name == 'am_audio':
            metrics = demod_am(capture, analysis, audio)
            _plot_audio_compare(analysis / 'rx-am.wav', analysis / 'tx-reference.wav', analysis / 'audio-compare.png', 'AM audio: TX reference vs RF-demodulated RX')
        elif name == 'nbfm_audio':
            metrics = demod_nbfm(capture, analysis, audio)
            _plot_audio_compare(analysis / 'rx-nbfm.wav', analysis / 'tx-reference.wav', analysis / 'audio-compare.png', 'NBFM audio: TX reference vs RF-demodulated RX')
        else:
            metrics = decode_fsk_text(capture, analysis)
        plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', FS, f'{name} RF capture spectrogram')
        aggregate['demos'][name] = {'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics}
        print(name, json.dumps(metrics, indent=2), flush=True)

    (RESULTS / 'basic-waveform-demos-summary.json').write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


def _fsk_experiment_matrix():
    rows = []
    def add(group, key, value):
        cfg = dict(FSK_BASE)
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
        ident = tuple(row[3].items())
        if ident not in seen:
            seen.add(ident)
            out.append(row)
    return out


def cmd_fsk_sweep(args):
    wfdir = RESULTS / 'generated-waveforms' / 'fsk-sweep'
    wfdir.mkdir(parents=True, exist_ok=True)
    results = []
    for idx, (group, key, value, cfg) in enumerate(_fsk_experiment_matrix()):
        name = f"fsk_sweep_{group}_{str(value).replace('.', 'p')}"
        wf = wfdir / f'{name}.cf32'
        gen = generate_fsk_text(
            wf, FSK_TEXT, bit_rate=int(cfg['bit_rate']), deviation_hz=float(cfg['deviation_hz']), repeats=1)
        if args.generate_only:
            results.append({'name': name, 'group': group, 'key': key, 'value': value, 'config': cfg, 'generation': gen})
            continue
        if idx:
            time.sleep(1.2)
        cargs = argparse.Namespace(
            bandwidth=args.bandwidth,
            freq=args.freq,
            tx_attenuation=cfg['tx_attenuation'],
            rx_gain=cfg['rx_gain'],
            tx_buffer_size=args.tx_buffer_size,
        )
        capture = _run_capture_subprocess(name, wf, args.seconds, cargs)
        analysis = RESULTS / f'{name}-analysis'
        metrics = decode_fsk_text(capture, analysis, bit_rate=int(cfg['bit_rate']))
        detected = metrics['frames_detected']
        ok = metrics['frames_crc_ok']
        row = {
            'name': name, 'group': group, 'key': key, 'value': value, 'config': cfg,
            'generation': gen, 'capture': str(capture), 'analysis': str(analysis),
            'metrics': metrics, 'crc_ok_ratio': ok / detected if detected else 0.0,
        }
        results.append(row)
        print(name, json.dumps({'detected': detected, 'crc_ok': ok, 'ratio': row['crc_ok_ratio']}, indent=2), flush=True)

    summary = {'freq': args.freq, 'bandwidth': args.bandwidth, 'seconds': args.seconds, 'base': FSK_BASE, 'results': results}
    if args.generate_only:
        print(json.dumps(summary, indent=2))
        return
    (RESULTS / 'fsk-parameter-sweep-summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    _plot_fsk_sweep(results, RESULTS / 'fsk-parameter-sweep.png')
    print('SUMMARY', json.dumps(summary, indent=2))


def cmd_mod_bench(args):
    import digital_burst_lab as db

    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(parents=True, exist_ok=True)
    aggregate = {
        'freq': args.freq, 'bandwidth': args.bandwidth,
        'tx_attenuation': args.tx_attenuation, 'rx_gain': args.rx_gain,
        'tx_buffer_size': args.tx_buffer_size, 'symbol_rate': db.SYM_RATE, 'modulations': {},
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

    for idx, (mod, (wf, _)) in enumerate(waveforms.items()):
        if idx:
            time.sleep(1.5)
        name = f'pskmqam_{mod}'
        capture = _run_capture_subprocess(name, wf, args.seconds, args)
        analysis = RESULTS / f'{name}-analysis'
        metrics = db.decode_digital_burst(capture, analysis, mod)
        _plot_constellation(analysis, mod)
        plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', FS, f'{mod.upper()} digital-burst RF capture spectrogram', span_hz=160000)
        aggregate['modulations'][mod].update({'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics})
        print(mod, json.dumps(metrics, indent=2), flush=True)

    (RESULTS / 'modulation-benchmark-summary.json').write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


def _octave_eval(expr):
    cmd = [
        'flatpak', 'run', 'org.octave.Octave', '--no-gui', '--quiet',
        '--eval', f"cd('{HERE}'); {expr}; quit",
    ]
    return subprocess.run(cmd, text=True, capture_output=True, timeout=180)


def _parse_info(path):
    info = {}
    if not Path(path).exists():
        return info
    for line in Path(path).read_text(errors='replace').splitlines():
        if '=' in line:
            k, v = line.split('=', 1)
            info[k] = v
    return info


def cmd_ofdm(args):
    wfdir = RESULTS / 'generated-waveforms'
    wfdir.mkdir(parents=True, exist_ok=True)
    payload_file = wfdir / 'ofdm-payload.txt'
    payload_file.write_text(OFDM_PAYLOAD_TEXT)
    waveform = wfdir / 'ofdm-80211a-scaled.cf32'
    gen = _octave_eval("ofdm_rf_generate('%s','%s',6,%d,5,0.004)" % (waveform, payload_file, args.sample_rate))
    (RESULTS / 'ofdm-generate-octave.log').write_text(gen.stdout + gen.stderr)
    if gen.returncode != 0 or not waveform.exists():
        raise RuntimeError('OFDM generation failed: ' + gen.stdout + gen.stderr)
    aggregate = {
        'freq': args.freq, 'sample_rate': args.sample_rate, 'bandwidth': args.bandwidth,
        'tx_attenuation': args.tx_attenuation, 'rx_gain': args.rx_gain,
        'payload_text': OFDM_PAYLOAD_TEXT, 'waveform': str(waveform),
    }
    if args.generate_only:
        print(json.dumps(aggregate, indent=2))
        return

    capture = _run_capture_subprocess('ofdm_80211a_scaled', waveform, args.seconds, args)
    analysis = RESULTS / 'ofdm_80211a_scaled-analysis'
    analysis.mkdir(parents=True, exist_ok=True)
    dec = _octave_eval("ofdm_rf_decode('%s','%s',%d)" % (capture, analysis, args.sample_rate))
    (analysis / 'decode-octave.log').write_text(dec.stdout + dec.stderr)
    if dec.returncode != 0:
        raise RuntimeError('OFDM decode failed: ' + dec.stdout + dec.stderr)
    decoded = (analysis / 'payload.txt').read_text(errors='replace') if (analysis / 'payload.txt').exists() else ''
    metrics = {
        'info': _parse_info(analysis / 'info.txt'),
        'decoded_text': decoded,
        'payload_exact_match': decoded == OFDM_PAYLOAD_TEXT,
        'payload_bytes': len(decoded.encode('utf-8')),
    }
    (analysis / 'decode.json').write_text(json.dumps(metrics, indent=2) + '\n')
    plot_rf_spectrogram(capture, analysis / 'rf-spectrogram.png', args.sample_rate,
                        'Time-scaled 802.11a-style OFDM RF capture spectrogram', center_hz=0, span_hz=1800000,
                        max_samples=3_000_000)
    aggregate.update({'capture': str(capture), 'analysis': str(analysis), 'metrics': metrics})
    (RESULTS / 'ofdm-demo-summary.json').write_text(json.dumps(aggregate, indent=2) + '\n')
    print('SUMMARY', json.dumps(aggregate, indent=2))


def cmd_tx_iq(args):
    import signal as sys_signal
    from gnuradio import blocks, gr, iio

    class _TxIQ(gr.top_block):
        def __init__(self, a):
            gr.top_block.__init__(self, 'PlutoSky IQ waveform TX')
            self.src = blocks.file_source(gr.sizeof_gr_complex, a.input, a.repeat)
            self.sink = iio.fmcomms2_sink_fc32(a.tx_uri, [True, True], a.buffer_size, False)
            self.sink.set_len_tag_key('')
            self.sink.set_bandwidth(a.bandwidth)
            self.sink.set_frequency(int(a.freq))
            self.sink.set_samplerate(a.sample_rate)
            self.sink.set_attenuation(0, a.tx_attenuation)
            self.sink.set_filter_params('Auto', '', 0, 0)
            self.connect(self.src, self.sink)

    tb = _TxIQ(args)
    print(f'TX_IQ input={args.input} uri={args.tx_uri} freq={args.freq/1e9:.4f}GHz fs={args.sample_rate} bw={args.bandwidth}', flush=True)
    tb.start()

    def sig_handler(sig=None, frame=None):
        tb.stop()
        tb.wait()
        sys.exit(0)

    sys_signal.signal(sys_signal.SIGINT, sig_handler)
    sys_signal.signal(sys_signal.SIGTERM, sig_handler)
    tb.wait()


def cmd_rx_iq(args):
    from gnuradio import blocks, gr, iio

    class _RxCapture(gr.top_block):
        def __init__(self, a):
            gr.top_block.__init__(self, 'PlutoSky IQ capture RX')
            self.src = iio.fmcomms2_source_fc32(a.rx_uri, [True, True], a.buffer_size)
            self.src.set_len_tag_key('')
            self.src.set_frequency(int(a.freq))
            self.src.set_samplerate(a.sample_rate)
            self.src.set_gain_mode(0, 'manual')
            self.src.set_gain(0, a.rx_gain)
            self.src.set_quadrature(True)
            self.src.set_rfdc(True)
            self.src.set_bbdc(True)
            self.src.set_filter_params('Auto', '', 0, 0)
            self.head = blocks.head(gr.sizeof_gr_complex, a.num_samples)
            self.sink = blocks.file_sink(gr.sizeof_gr_complex, a.output, False)
            self.connect(self.src, self.head, self.sink)

    tb = _RxCapture(args)
    print(f'RX_IQ output={args.output} n={args.num_samples} uri={args.rx_uri} freq={args.freq/1e9:.4f}GHz fs={args.sample_rate} bw={args.bandwidth}', flush=True)
    tb.start()
    tb.wait()
    print('RX_IQ_DONE', flush=True)


def cmd_capture(args):
    waveform = Path(args.waveform).resolve()
    capture = Path(args.capture).resolve()
    log_dir = Path(args.log_dir).resolve() if args.log_dir else capture.parent
    log_dir.mkdir(parents=True, exist_ok=True)
    capture.parent.mkdir(parents=True, exist_ok=True)
    n = int(round(args.seconds * args.sample_rate))
    env = os.environ.copy()
    env['PYTHONUNBUFFERED'] = '1'
    self_py = str(Path(__file__).resolve())

    rx_log = log_dir / f'{args.name}-rx-capture.log'
    tx_log = log_dir / f'{args.name}-tx.log'
    with rx_log.open('wb') as rf:
        rx = subprocess.Popen([
            sys.executable, self_py, 'rx-iq', str(capture),
            '--num-samples', str(n), '--rx-uri', args.rx_uri, '--sample-rate', str(args.sample_rate),
            '--bandwidth', str(args.bandwidth), '--freq', str(args.freq), '--rx-gain', str(args.rx_gain),
        ], stdout=rf, stderr=subprocess.STDOUT, env=env)
    time.sleep(args.tx_delay)
    with tx_log.open('wb') as tf:
        tx = subprocess.Popen([
            sys.executable, self_py, 'tx-iq', str(waveform),
            '--tx-uri', args.tx_uri, '--sample-rate', str(args.sample_rate), '--bandwidth', str(args.bandwidth),
            '--freq', str(args.freq), '--tx-attenuation', str(args.tx_attenuation),
            '--buffer-size', str(args.tx_buffer_size), '--repeat',
        ], stdout=tf, stderr=subprocess.STDOUT, env=env)
    try:
        rx_rc = rx.wait(timeout=args.seconds + args.tx_delay + 15)
    except subprocess.TimeoutExpired:
        _terminate_proc(rx)
        rx_rc = rx.wait()
    time.sleep(0.3)
    _terminate_proc(tx)
    size = capture.stat().st_size if capture.exists() else 0
    result = {
        'name': args.name, 'waveform': str(waveform), 'capture': str(capture),
        'seconds': args.seconds, 'sample_rate': args.sample_rate, 'bandwidth': args.bandwidth,
        'freq': args.freq, 'tx_attenuation': args.tx_attenuation, 'rx_gain': args.rx_gain,
        'tx_buffer_size': args.tx_buffer_size, 'expected_samples': n,
        'captured_samples': size // 8, 'capture_bytes': size,
        'rx_returncode': rx_rc, 'tx_returncode': tx.poll(),
        'rx_log': str(rx_log), 'tx_log': str(tx_log),
    }
    (log_dir / f'{args.name}-capture-meta.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))
    if result['captured_samples'] != n:
        raise SystemExit(2)


def main(argv=None):
    ap = argparse.ArgumentParser(description='PlutoSky waveform-lab standalone RF tool')
    sub = ap.add_subparsers(dest='mode', required=True)

    p_basic = sub.add_parser('basic', help='OOK/CW Morse, AM audio, NBFM audio, 2-FSK telemetry')
    p_basic.add_argument('--freq', type=float, default=2.45e9)
    p_basic.add_argument('--bandwidth', type=int, default=768000)
    p_basic.add_argument('--tx-attenuation', type=float, default=10.0)
    p_basic.add_argument('--rx-gain', type=float, default=35.0)
    p_basic.add_argument('--tx-buffer-size', type=int, default=262144)
    p_basic.add_argument('--generate-only', action='store_true')
    p_basic.set_defaults(func=cmd_basic)

    p_fsk = sub.add_parser('fsk-sweep', help='2-FSK bitrate / deviation parameter sweep')
    p_fsk.add_argument('--freq', type=float, default=2.45e9)
    p_fsk.add_argument('--bandwidth', type=int, default=768000)
    p_fsk.add_argument('--tx-buffer-size', type=int, default=262144)
    p_fsk.add_argument('--seconds', type=float, default=2.0)
    p_fsk.add_argument('--generate-only', action='store_true')
    p_fsk.set_defaults(func=cmd_fsk_sweep)

    p_mod = sub.add_parser('mod-bench', help='BPSK / QPSK / 8-PSK / 16-QAM burst benchmark')
    p_mod.add_argument('--freq', type=float, default=2.45e9)
    p_mod.add_argument('--bandwidth', type=int, default=768000)
    p_mod.add_argument('--tx-attenuation', type=float, default=10.0)
    p_mod.add_argument('--rx-gain', type=float, default=35.0)
    p_mod.add_argument('--tx-buffer-size', type=int, default=262144)
    p_mod.add_argument('--seconds', type=float, default=1.5)
    p_mod.add_argument('--generate-only', action='store_true')
    p_mod.set_defaults(func=cmd_mod_bench)

    p_ofdm = sub.add_parser('ofdm', help='Time-scaled 802.11a OFDM over RF (uses Flatpak Octave)')
    p_ofdm.add_argument('--freq', type=float, default=2.45e9)
    p_ofdm.add_argument('--sample-rate', type=int, default=2048000)
    p_ofdm.add_argument('--bandwidth', type=int, default=1800000)
    p_ofdm.add_argument('--tx-attenuation', type=float, default=10.0)
    p_ofdm.add_argument('--rx-gain', type=float, default=15.0)
    p_ofdm.add_argument('--tx-buffer-size', type=int, default=262144)
    p_ofdm.add_argument('--seconds', type=float, default=1.5)
    p_ofdm.add_argument('--generate-only', action='store_true')
    p_ofdm.set_defaults(func=cmd_ofdm)

    p_tx = sub.add_parser('tx-iq', help='Transmit raw .cf32 baseband file')
    p_tx.add_argument('input')
    p_tx.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    p_tx.add_argument('--freq', type=float, default=2.45e9)
    p_tx.add_argument('--sample-rate', type=int, default=1024000)
    p_tx.add_argument('--bandwidth', type=int, default=768000)
    p_tx.add_argument('--tx-attenuation', type=float, default=10.0)
    p_tx.add_argument('--buffer-size', type=int, default=262144)
    p_tx.add_argument('--repeat', action=argparse.BooleanOptionalAction, default=True)
    p_tx.set_defaults(func=cmd_tx_iq)

    p_rx = sub.add_parser('rx-iq', help='Capture raw .cf32 baseband file')
    p_rx.add_argument('output')
    p_rx.add_argument('--num-samples', type=int, required=True)
    p_rx.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    p_rx.add_argument('--freq', type=float, default=2.45e9)
    p_rx.add_argument('--sample-rate', type=int, default=1024000)
    p_rx.add_argument('--bandwidth', type=int, default=768000)
    p_rx.add_argument('--rx-gain', type=float, default=35.0)
    p_rx.add_argument('--buffer-size', type=int, default=32768)
    p_rx.set_defaults(func=cmd_rx_iq)

    p_cap = sub.add_parser('capture', help='Synchronized TX + RX capture helper')
    p_cap.add_argument('--waveform', required=True)
    p_cap.add_argument('--capture', required=True)
    p_cap.add_argument('--name', required=True)
    p_cap.add_argument('--seconds', type=float, required=True)
    p_cap.add_argument('--sample-rate', type=int, default=1024000)
    p_cap.add_argument('--bandwidth', type=int, default=768000)
    p_cap.add_argument('--freq', type=float, default=2.45e9)
    p_cap.add_argument('--tx-uri', default=os.environ.get('TX_URI', 'ip:192.168.5.201'))
    p_cap.add_argument('--rx-uri', default=os.environ.get('RX_URI', 'ip:192.168.5.200'))
    p_cap.add_argument('--tx-attenuation', type=float, default=10.0)
    p_cap.add_argument('--rx-gain', type=float, default=35.0)
    p_cap.add_argument('--tx-buffer-size', type=int, default=262144)
    p_cap.add_argument('--tx-delay', type=float, default=1.0)
    p_cap.add_argument('--log-dir', default=None)
    p_cap.set_defaults(func=cmd_capture)

    args = ap.parse_args(argv)
    args.func(args)


if __name__ == '__main__':
    main()
