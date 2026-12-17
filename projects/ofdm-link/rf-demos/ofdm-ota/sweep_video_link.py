#!/usr/bin/env python3
"""Offline PlutoSky OFDM comparison using a real H.265 transport stream.

Run from any directory. No radio APIs, device configuration or RF transmission.
The RF center affects oscillator offset and relative free-space loss. These
baseband simulations do not include antenna or analog front-end calibration.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import subprocess
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np

import long_range_link_budget as budget
import ofdm_long_range_video as video
import ofdm_phy_host as phy

ROOT = Path(__file__).resolve().parents[2]
CENTERS_MHZ = (433.92, 920.0, 2450.0, 5800.0)
SAMPLE_RATES = (2_500_000, 5_000_000, 10_000_000, 20_000_000)
RATES = {6: 'BPSK', 12: 'QPSK'}
K, M = 6, 3
CAP = K * video.OLRV_CHUNK_BYTES
SEED = 20261216


def encode(source, seconds):
    """Match the live 275 kbps HEVC preset and emit a finite TS for comparison."""
    return subprocess.check_output([
        'ffmpeg', '-nostdin', '-loglevel', 'error', '-stream_loop', '-1', '-i', str(source),
        '-t', str(seconds), '-an', '-vf', 'scale=1280:720', '-r', '15', '-pix_fmt', 'yuv420p',
        '-b:v', '275k', '-maxrate', '355k', '-bufsize', '165k', '-g', '15', '-bf', '0',
        '-c:v', 'libx265', '-preset', 'ultrafast', '-tune', 'zerolatency', '-x265-params',
        'aud=1:repeat-headers=1:keyint=15:min-keyint=15:scenecut=0:log-level=none',
        '-mpegts_flags', 'resend_headers', '-flush_packets', '1', '-f', 'mpegts', 'pipe:1'])


def count_frames(data):
    if not data:
        return 0
    p = subprocess.run(['ffprobe', '-v', 'quiet', '-f', 'mpegts', '-select_streams',
                        'v:0', '-count_frames', '-show_entries', 'stream=nb_read_frames',
                        '-of', 'csv=p=0', 'pipe:0'], input=data, stdout=subprocess.PIPE)
    return next((int(v) for v in p.stdout.split() if v.isdigit()), 0)


def detect(samples):
    """Search a burst window for twin LTS maxima exactly 64 samples apart."""
    head = samples[:420]
    corr = np.abs(np.correlate(head, phy.LTS_64, 'valid'))
    powers = np.convolve(abs(head)**2, np.ones(64), 'valid')
    score = corr / np.sqrt(np.maximum(1e-15, powers * np.vdot(phy.LTS_64, phy.LTS_64).real))
    peaks = np.zeros(len(score), bool)
    peaks[1:-1] = ((score[1:-1] >= score[:-2]) & (score[1:-1] > score[2:]) &
                   (score[1:-1] > 0.5))
    pairs = np.where(peaks[:-64] & peaks[64:], score[:-64] + score[64:], 0)
    return int(np.argmax(pairs)) if pairs.any() else None


def waveform(packet, rate, index):
    wf, _, _, _ = phy.build_frame(packet, rate, scrambler_seed=1 + index % 127)
    return wf / np.sqrt(np.mean(abs(wf)**2))


def channel_inputs(wf, delay, echo, rng):
    """Build paired two-path signal and unit-power complex Gaussian noise."""
    n = len(wf)
    start = int(rng.integers(16, 65))
    buf = np.zeros(n + 128, dtype=np.complex64)
    buf[start:start+n] = wf
    buf[start+delay:start+delay+n] += wf * echo
    buf /= np.sqrt(1 + abs(echo)**2)
    noise = (rng.standard_normal((2, len(buf)), dtype=np.float32).T.copy()
             .view(np.complex64).ravel()) / np.float32(np.sqrt(2))
    return buf, noise


def obw(rate, ts):
    """99% equal-tail occupied bandwidth as a fraction of complex sample rate."""
    power = np.zeros(2048)
    window = np.hanning(2048)
    for n, pkt in enumerate(video.packetize_ts_block(ts[:CAP], 1, 0)):
        wf = waveform(pkt, rate, n)
        frames = np.lib.stride_tricks.sliding_window_view(wf, 2048)[::1024]
        power += (abs(np.fft.fft(frames * window))**2).sum(axis=0)
    cdf = np.cumsum(np.fft.fftshift(power))
    lo, hi = np.searchsorted(cdf / cdf[-1], [0.005, 0.995])
    return (hi - lo + 1) / len(power)


def check_reference(ts):
    sys.path.insert(0, str(ROOT / 'sim' / 'refdec'))
    from validate_frames import decode_full_frame
    pkt = video.packetize_ts_block(ts[:CAP], 1, 0)[0]
    for rate in RATES:
        wf = waveform(pkt, rate, 30)
        result = decode_full_frame(wf, 0)
        if not (result and result['fcs_ok'] and result['service_ok'] and
                result['rate'] == rate and result['psdu'][:-4] == pkt):
            raise RuntimeError(f'Independent reference decode failed at rate {rate}')


def sweep_mode(task):
    fs, rate, ts, fraction = task
    group_count = math.ceil(len(ts) / CAP)
    params = video.LongRangeVideoEngine(sample_rate=fs, rate_mbps=rate, codec='h265', mimo_mode='siso',
                                        k_chunks=K, m_parity=M, hw_setup=False)
    metrics = params.link_metrics
    scenarios = []
    for fc in CENTERS_MHZ:
        for name, reference in [('equal_rx', 9), ('weak', 6), ('nominal', 9), ('strong', 12)]:
            delta = budget.fspl_db(fc, 1) - budget.fspl_db(2450, 1)
            snr = reference - 10 * math.log10(fs / SAMPLE_RATES[0])
            if name != 'equal_rx':
                snr -= delta
            scenarios.append(dict(
                center_mhz=fc, sample_msps=fs / 1e6, obw99_mhz=round(fraction * fs / 1e6, 4),
                rf_filter_mhz=min(18, max(3, fs * 1.15 / 1e6)), modulation=RATES[rate],
                phy_mbps=metrics['effective_phy_mbps'], ts_ceiling_kbps=metrics['ts_ceiling_kbps'],
                scenario=name, ref_snr_db=reference, snr_db=round(snr, 3),
                cfo_hz=round(fc * 0.3, 3), group_count=group_count, packets=group_count * (K+M),
                no_sync=0, rejected=0, good=0, rx=video.OlrvBlockAssembler(reorder_s=0, expect_start=True),
                data=bytearray(), evm=[]))

    rng = np.random.default_rng(SEED)
    delay = round(0.8e-6 * fs)
    n = int(round(metrics['frame_air_ms'] * fs / 1000))
    # Keep noise, echo and burst arrival paired across RF centers for each packet.
    rotations = {fc: np.exp(2j * np.pi * fc * 0.3 * np.arange(n + 128) / fs).astype(np.complex64)
                 for fc in CENTERS_MHZ}
    for seq in range(group_count):
        packets = video.packetize_ts_block(ts[seq*CAP:(seq+1)*CAP], 1, seq, K, M)
        phase = np.random.default_rng(SEED + seq).uniform(-np.pi, np.pi)
        echo = 10**(-10/20) * np.exp(1j * phase)
        for idx, pkt in enumerate(packets):
            wf = waveform(pkt, rate, seq*(K+M)+idx)
            if len(wf) != n:
                raise RuntimeError('Waveform and airtime disagree')
            buf, noise = channel_inputs(wf, delay, echo, rng)
            for row in scenarios:
                iq = buf * rotations[row['center_mhz']] + noise * np.float32(10**(-row['snr_db']/20))
                t1 = detect(iq)
                if t1 is None:
                    row['no_sync'] += 1
                    continue
                result = phy.decode_gated_frame(iq[t1:], pre_ltf_samples=0, cfo_comp_done=False)
                if not (result and result['fcs_ok'] and result['service_ok'] and
                        result['rate'] == rate and result['payload'] == pkt):
                    row['rejected'] += 1
                    continue
                row['good'] += 1
                row['evm'].append(result['evm_db'])
                block = row['rx'].feed(result['payload'])
                if block:
                    row['data'].extend(block[1])

    baseline_frames = count_frames(ts)
    for row in scenarios:
        rx = row.pop('rx')
        for _, body in rx.drain(final=True, expected=group_count):
            row['data'].extend(body)
        received = row.pop('data')
        evm = row.pop('evm')
        row.update(per_pct=round(100 * (1 - row['good']/row['packets']), 3),
                   median_evm_db=round(float(np.median(evm)), 2) if evm else None,
                   fec_recovered=rx.blocks_fec_recovered, blocks_lost=rx.blocks_dropped,
                   crc_errors=rx.blocks_crc_err, ts_exact=(received == ts),
                   decoded_frames=baseline_frames if received == ts else count_frames(received))
        if row['good'] + row['rejected'] + row['no_sync'] != row['packets']:
            raise RuntimeError('Packet accounting mismatch')
        if rx.blocks_ok + rx.blocks_dropped + rx.blocks_crc_err != group_count:
            raise RuntimeError('Block accounting mismatch')
    return scenarios


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--source', type=Path, default=Path(video.DEFAULT_VIDEO))
    ap.add_argument('--out', type=Path, default=ROOT / 'results' / 'video-link-sweep')
    ap.add_argument('--seconds', type=int, default=6)
    ap.add_argument('--jobs', type=int, default=4)
    args = ap.parse_args()
    if args.seconds < 1 or args.jobs < 1:
        ap.error('seconds and jobs must be positive')
    ts = encode(args.source, args.seconds)
    frames = count_frames(ts)
    if not ts or len(ts) % 188 or frames != args.seconds * 15:
        raise RuntimeError(f'Unexpected MPEG-TS size or frame count ({len(ts)}, {frames})')
    check_reference(ts)
    fractions = {r: obw(r, ts) for r in RATES}
    print(f'Reference decode passed. Input {frames} frames, {len(ts)} TS bytes.', flush=True)
    tasks = [(fs, rate, ts, fractions[rate]) for fs in SAMPLE_RATES for rate in RATES]
    rows = []
    with ProcessPoolExecutor(max_workers=args.jobs) as pool:
        for group in pool.map(sweep_mode, tasks):
            rows.extend(group)
            print(group[0]['sample_msps'], group[0]['modulation'],
                  sum(r['ts_exact'] for r in group), 'exact of', len(group), flush=True)
    args.out.mkdir(exist_ok=True, parents=True)
    with (args.out / 'sweep.csv').open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)
    meta = dict(seed=SEED, source=args.source.name, frames=frames, ts_bytes=len(ts),
                ts_sha256=hashlib.sha256(ts).hexdigest(), ts_kbps=8*len(ts)/args.seconds/1000,
                rows=len(rows), packets=sum(r['packets'] for r in rows),
                reference='Independent refdec passed both modes',
                method='Offline complex baseband, SISO, AWGN, 0.8 us echo at -10 dB, 0.3 ppm CFO')
    (args.out / 'summary.json').write_text(json.dumps(meta, indent=2) + '\n')
    print(meta)


if __name__ == '__main__':
    main()
