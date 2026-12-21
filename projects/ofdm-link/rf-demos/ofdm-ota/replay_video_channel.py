#!/usr/bin/env python3
"""Run the paced live HEVC engine through a simulated SISO or 2x2 channel on localhost."""
import argparse
import json
import socket
import struct
import sys
import time
from pathlib import Path

import numpy as np
import sweep_video_link as sim


def alamouti_packet(mimo, pkt, rate, idx, rng, snr_db, cfo_hz, fs, fade_db=(0, 0)):
    """Two direct cables with independent noise and no cross coupling."""
    a, b, *_ = mimo.build_tx_2x2_alamouti(pkt, rate=rate, scrambler_seed=1 + idx % 127)
    start = int(rng.integers(16, 65))
    rx = np.zeros((len(a) + 128, 2), np.complex64)
    rx[start:start + len(a)] = np.column_stack((a, 1j*b))
    rx /= np.sqrt(np.mean(abs(rx[start:start + len(a)])**2))
    rx *= 10**(-np.asarray(fade_db, dtype=float)/20)
    rot = np.exp(2j*np.pi*cfo_hz*np.arange(len(rx))/fs).astype(np.complex64)
    noise = rng.standard_normal((len(rx), 4), dtype=np.float32).view(np.complex64)
    rx = rx * rot[:, None] + noise * np.float32(10**(-snr_db/20)/np.sqrt(2))
    # The orthogonal preamble inserts a 16-sample guard between 64-point LTSs.
    scores = []
    ref = sim.phy.LTS_64
    for branch in rx[:432].T:
        power = np.convolve(abs(branch)**2, np.ones(64), 'valid')
        corr = abs(np.correlate(branch, ref, 'valid'))
        score = corr / np.sqrt(np.maximum(1e-15, power * np.vdot(ref, ref).real))
        scores.append(np.minimum(score[:-80], score[80:]))
    # A failed branch must not veto a valid training pair on the other.
    peaks = np.max(scores, axis=0)
    first = int(np.argmax(peaks))
    if peaks[first] < .5:
        return None
    return mimo.decode_2x2_alamouti(rx[:, 0], rx[:, 1], first, track_phase=True)


def run(rate, seconds, snr_db, center_mhz=2450.0, alamouti=False, fade_db=(0, 0)):
    if alamouti:
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'ofdm-mimo'))
        import ofdm_mimo_host as mimo
    cfo_hz = center_mhz * 0.3
    host = '127.0.0.1'
    fs = 2_500_000
    rng = np.random.default_rng(sim.SEED)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp, socket.socket() as server:
        udp.bind((host, 0))
        udp.settimeout(.05)
        server.bind((host, 0))
        server.listen(1)
        server.settimeout(5)
        engine = sim.video.LongRangeVideoEngine(
            hw_setup=False, codec='h265', sample_rate=fs, freq_hz=center_mhz*1e6, rate_mbps=rate,
            bitrate_kbps=275, mimo_mode='siso', polar_cfr=False, tx_host=host, rx_tcp_host=host,
            tx_udp_port=udp.getsockname()[1], rx_tcp_port=server.getsockname()[1])
        if alamouti:
            # STBC uses a longer preamble and two L-SIG symbols.
            probe = mimo.build_tx_2x2_alamouti(bytes(sim.video.OLRV_PAYLOAD_BYTES), rate=rate)[0]
            engine.pkt_gap_s = len(probe) * 1.15 / fs
            engine.flush_s = 1.25 * (sim.K + sim.M) * engine.pkt_gap_s
            engine.link_metrics.update(frame_air_ms=len(probe)*1000/fs, flush_ms=engine.flush_s*1000,
                ts_ceiling_kbps=8*sim.CAP/(sim.K+sim.M)/engine.pkt_gap_s/1000)
        idx = forwarded = 0
        rotation = None
        try:
            engine.start()
            conn, _ = server.accept()
            with conn:
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                deadline = time.monotonic() + seconds
                next_report = time.monotonic() + 30
                while time.monotonic() < deadline:
                    if time.monotonic() >= next_report:
                        sample = engine.snapshot_metrics()
                        print(f"{sample['duration_s']:.0f}s  {sample['rx_fps_avg']} fps  "
                              f"{sample['fec']['blocks_dropped']} dropped  "
                              f"{sample['max_frame_gap_s']} s max gap", flush=True)
                        next_report += 30
                    try:
                        pkt = udp.recv(2048)
                    except socket.timeout:
                        continue
                    if alamouti:
                        decoded = alamouti_packet(mimo, pkt, rate, idx, rng, snr_db, cfo_hz, fs, fade_db)
                    else:
                        wf = sim.waveform(pkt, rate, idx)
                        seq = idx // (sim.K + sim.M)
                        phase = np.random.default_rng(sim.SEED + seq).uniform(-np.pi, np.pi)
                        echo = 10**(-10/20) * np.exp(1j * phase)
                        buf, noise = sim.channel_inputs(wf, 2, echo, rng)
                        if rotation is None:
                            rotation = np.exp(2j*np.pi*cfo_hz*np.arange(len(buf))/fs).astype(np.complex64)
                        iq = buf * rotation + noise * np.float32(10**(-snr_db/20))
                        first = sim.detect(iq)
                        if first is None:
                            idx += 1
                            continue
                        decoded = sim.phy.decode_gated_frame(iq[first:], pre_ltf_samples=0, cfo_comp_done=False)
                    idx += 1
                    if (decoded and decoded['fcs_ok'] and decoded['service_ok'] and
                            decoded['rate'] == rate and decoded['payload'] == pkt):
                        conn.sendall(struct.pack('!H', len(pkt)) + decoded['payload'])
                        forwarded += 1
                engine.stop_ev.set()
        finally:
            engine.stop()
        stats = engine.snapshot_metrics()
        if not idx or idx != stats['tx_packets'] or forwarded != stats['rx_psdu_packets']:
            raise RuntimeError('Local bridge did not keep pace with the engine')
        for key in ('target_range_profile', 'tx_ip', 'rx_ip', 'tx_atten_db', 'rx_gain_db', 'hw_live'):
            stats.pop(key, None)
        if alamouti:
            stats['mimo_mode'] = 'alamouti'
            stats['channel'] = 'Two diagonal paths, SNR per branch before added loss'
            stats['fade_db'] = list(fade_db)
        stats.update(simulated=True, cfo_hz=cfo_hz, snr_db=snr_db, modulation=sim.RATES[rate], rejected=idx-forwarded)
        return stats


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rate', type=int, choices=sim.RATES, default=6)
    parser.add_argument('--seconds', type=int, default=60)
    parser.add_argument('--snr-db', type=float, default=8)
    parser.add_argument('--center-mhz', type=float, default=2450.0,
                        help='Simulated carrier for 0.3 ppm offset at fixed SNR')
    parser.add_argument('--alamouti', action='store_true', help='Replay two balanced cable paths')
    parser.add_argument('--fade-db', nargs=2, type=float, metavar=('RX1', 'RX2'),
                        help='Extra loss on each simulated Alamouti path in dB')
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    if args.seconds < 3 or not np.isfinite(args.snr_db):
        parser.error('Use at least 3 seconds and a finite SNR')
    if not 70 <= args.center_mhz <= 6000:
        parser.error('Simulated carrier must be between 70 and 6000 MHz')
    if args.fade_db and (not args.alamouti or not all(np.isfinite(v) and v >= 0 for v in args.fade_db)):
        parser.error('--fade-db requires --alamouti and two finite nonnegative losses')
    result = run(args.rate, args.seconds, args.snr_db, args.center_mhz, args.alamouti,
                 args.fade_db or (0, 0))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + '\n')
    print(result['modulation'], result['rx_frames_decoded'], result['fec'])
