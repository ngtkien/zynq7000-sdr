import json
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


def normalize_unit(x):
    x = np.asarray(x) - np.mean(x)
    n = np.linalg.norm(x)
    return x / n if n else x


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
