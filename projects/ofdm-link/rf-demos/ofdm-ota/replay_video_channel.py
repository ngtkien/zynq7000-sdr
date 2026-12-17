#!/usr/bin/env python3
"""Run the paced live HEVC engine through a simulated SISO channel on localhost."""
import argparse
import json
import socket
import struct
import time
from pathlib import Path

import numpy as np
import sweep_video_link as sim


def run(rate, seconds, snr_db):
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
            hw_setup=False, codec='h265', sample_rate=fs, freq_hz=2450e6, rate_mbps=rate,
            bitrate_kbps=275, mimo_mode='siso', polar_cfr=False, tx_host=host, rx_tcp_host=host,
            tx_udp_port=udp.getsockname()[1], rx_tcp_port=server.getsockname()[1])
        idx = forwarded = 0
        rotation = None
        try:
            engine.start()
            conn, _ = server.accept()
            with conn:
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    try:
                        pkt = udp.recv(2048)
                    except socket.timeout:
                        continue
                    wf = sim.waveform(pkt, rate, idx)
                    seq = idx // (sim.K + sim.M)
                    phase = np.random.default_rng(sim.SEED + seq).uniform(-np.pi, np.pi)
                    echo = 10**(-10/20) * np.exp(1j * phase)
                    buf, noise = sim.channel_inputs(wf, 2, echo, rng)
                    if rotation is None:
                        rotation = np.exp(2j*np.pi*735*np.arange(len(buf))/fs).astype(np.complex64)
                    iq = buf * rotation + noise * np.float32(10**(-snr_db/20))
                    idx += 1
                    first = sim.detect(iq)
                    if first is None:
                        continue
                    decoded = sim.phy.decode_gated_frame(iq[first:], pre_ltf_samples=0, cfo_comp_done=False)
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
        stats.update(simulated=True, snr_db=snr_db, modulation=sim.RATES[rate], rejected=idx-forwarded)
        return stats


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rate', type=int, choices=sim.RATES, default=6)
    parser.add_argument('--seconds', type=int, default=60)
    parser.add_argument('--snr-db', type=float, default=8)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    if args.seconds < 3 or not np.isfinite(args.snr_db):
        parser.error('Use at least 3 seconds and a finite SNR')
    result = run(args.rate, args.seconds, args.snr_db)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + '\n')
    print(result['modulation'], result['rx_frames_decoded'], result['fec'])
