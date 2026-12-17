#!/usr/bin/env python3
"""Generate a test signal on the PlutoSky TX board (TX1) for SA validation.

Safety: keep --atten >= 20 dB and use external SMA pads. The AD9361 RX input
rating is +2.5 dBm; never cable TX1 directly into RX1/RX2.

Examples:
  ./tx_signal.py --freq 1e9 --mode cw --atten 30
  ./tx_signal.py --freq 1e9 --mode pulse --atten 30
  ./tx_signal.py --freq 100e6 --mode two-tone --spacing 50e3 --atten 30
"""
import argparse
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

import pluto_vna_sa as vna  # noqa: E402


def main(argv=None):
    p = argparse.ArgumentParser(description='PlutoSky TX test-signal generator')
    p.add_argument('--uri', default='', help='TX board libiio URI (default ip:192.168.5.201)')
    p.add_argument('--freq', type=float, default=1.0e9, help='RF carrier in Hz')
    p.add_argument('--mode', choices=['cw', 'two-tone', 'am', 'fm', 'pulse'], default='cw')
    p.add_argument('--atten', type=float, default=30.0, help='TX attenuation in dB (>=20 enforced)')
    p.add_argument('--spacing', type=float, default=50e3, help='Two-tone spacing in Hz')
    p.add_argument('--mod-freq', type=float, default=1e3, help='AM/FM modulation frequency in Hz')
    p.add_argument('--mod-depth', type=float, default=0.8, help='AM modulation depth 0..1')
    p.add_argument('--deviation', type=float, default=25e3, help='FM deviation in Hz')
    p.add_argument('--pulse-period', type=float, default=0.1, help='Pulse period in s')
    p.add_argument('--pulse-width', type=float, default=0.01, help='Pulse width in s')
    p.add_argument('--duration', type=float, default=0.0, help='Run time in s (0 = until Ctrl-C)')
    args = p.parse_args(argv)

    uri = args.uri or vna.resolve_board_uri('tx', '')
    params = dict(
        spacing=args.spacing,
        mod_freq=args.mod_freq,
        mod_depth=args.mod_depth,
        deviation=args.deviation,
        pulse_period=args.pulse_period,
        pulse_width=args.pulse_width,
    )
    print(f'[tx] {args.mode} RF={args.freq/1e6:.6f} MHz atten={args.atten:.0f} dB uri={uri}', flush=True)
    print('[tx] SAFETY: use >=20 dB TX attenuation and external pads (RX max +2.5 dBm).', flush=True)
    src = vna.TxSignalSource(uri, args.freq, args.atten, args.mode, **params)
    try:
        if args.duration > 0:
            time.sleep(args.duration)
        else:
            while True:
                time.sleep(1)
    except KeyboardInterrupt:
        pass
    finally:
        src.stop()
        print('[tx] stopped (TX muted).', flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
