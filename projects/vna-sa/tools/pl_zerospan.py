#!/usr/bin/env python3
"""Read and analyze a PL zero-span power trace (sa_fft ZSPAN mode).

Enables the PL zero-span engine, reads one 4096-sample time trace, measures
pulse width / period / duty above a threshold and prints an ASCII trace.

Example:
  ./tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 6
"""
from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pluto_vna_sa as vna  # noqa: E402


def analyze_pulses(times_s, power_db, threshold_db):
    if len(power_db) == 0:
        return {}
    peak = float(np.max(power_db))
    floor = float(np.median(power_db))
    thr = peak - float(threshold_db)
    above = power_db >= thr
    edges = np.flatnonzero(above & ~np.r_[False, above[:-1]])
    falls = np.flatnonzero(~above & np.r_[False, above[:-1]])
    widths = []
    periods = []
    for i, e in enumerate(edges):
        end = None
        for f in falls:
            if f > e:
                end = f
                break
        if end is not None:
            widths.append(float(times_s[end] - times_s[e]))
        if i > 0:
            periods.append(float(times_s[e] - times_s[edges[i - 1]]))
    return {
        'peak_db': peak, 'floor_db': floor, 'threshold_db': float(thr),
        'pulses': int(len(widths)),
        'width_ms': 1e3 * float(np.median(widths)) if widths else 0.0,
        'period_ms': 1e3 * float(np.median(periods)) if periods else 0.0,
        'duty_pct': 100.0 * float(np.mean(above)),
    }


def ascii_pulse(times_s, power_db, width=72, rows=8):
    n = len(power_db)
    step = max(1, n // width)
    cols = [float(np.max(power_db[i:i + step])) for i in range(0, n, step)]
    top, floor = max(cols), float(np.median(cols))
    rng = max(6.0, top - floor)
    lo = top - rng
    chars = " .:-=+*#%@"
    out = []
    for r in range(rows, -1, -1):
        lvl = lo + rng * r / rows
        line = "".join(chars[min(len(chars) - 1, max(0, int((v - lo) / rng * (len(chars) - 1) + 0.5)))]
                       if v >= lvl else " " for v in cols)
        out.append(f"{lvl:6.1f} |{line}")
    out.append("       +" + "-" * len(cols))
    out.append(f"        0 .. {times_s[-1] * 1e3:.1f} ms")
    return "\n".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description="PL zero-span trace viewer")
    ap.add_argument("--host", default="192.168.5.200")
    ap.add_argument("--port", type=int, default=9902)
    ap.add_argument("--center", type=float, default=1.0e9)
    ap.add_argument("--fs-in", type=float, default=61.44e6)
    ap.add_argument("--decim", type=int, default=6)
    ap.add_argument("--deem", type=int, default=6, help="log2 decimated samples per power sample")
    ap.add_argument("--frames", type=int, default=6)
    ap.add_argument("--threshold-db", type=float, default=10.0)
    ap.add_argument("--rx-gain", type=float, default=35.0, help="RX gain used when this tool primes the ADC")
    ap.add_argument("--trig-level-db", type=float, default=None,
                    help="enable the PL trigger at this level (dBFS, e.g. -50)")
    ap.add_argument("--trig-edge", choices=["rise", "fall"], default="rise")
    ap.add_argument("--raw", action="store_true")
    args = ap.parse_args(argv)

    dev, note = vna.open_pl_rx_device(args.host, args.center, args.fs_in, args.rx_gain)
    if dev is None:
        print(f"note: RX ADC not primed by this tool ({note}); relying on an active --source pl client",
              file=sys.stderr)
    reader = vna.PlSpectrumReader(args.host, args.port, timeout=4.0)
    frame = None
    try:
        reader.configure(args.center, args.center, args.decim, args.fs_in)
        reader.set_zerospan(True, args.deem)
        if args.trig_level_db is not None:
            reader.set_trigger(True, args.trig_edge, args.trig_level_db)
        deadline = time.monotonic() + 6.0
        while time.monotonic() < deadline:
            fr = reader.read_frame()
            if fr is not None and fr.get('zero_span'):
                frame = fr
                break
    finally:
        try:
            if args.trig_level_db is not None:
                reader.set_trigger(False, args.trig_edge, args.trig_level_db)
            reader.set_zerospan(False, args.deem)
        except OSError:
            pass
        reader.close()
        if dev is not None:
            dev.close()
    if frame is None:
        print("no zero-span frame from sa_daemon (ZSPAN enabled? bitstream current?)", file=sys.stderr)
        return 1

    t = np.asarray(frame['times_s'])
    p = np.asarray(frame['psd_dbfs'])
    res = analyze_pulses(t, p, args.threshold_db)
    print(f"seq={frame['seq']} n={len(p)} rate={frame.get('sample_rate_hz', 0):.1f} S/s "
          f"step={frame.get('time_step_s', 0) * 1e9:.1f} ns span={t[-1] * 1e3:.2f} ms")
    print(f"peak {res['peak_db']:+.2f} dBFS  floor {res['floor_db']:+.2f} dBFS  "
          f"pulses {res['pulses']}  width {res['width_ms']:.2f} ms  "
          f"period {res['period_ms']:.2f} ms  duty {res['duty_pct']:.1f}%")
    trig_t = frame.get('trigger_time_s')
    if trig_t is not None:
        print(f"PL trigger at {trig_t * 1e3:.2f} ms")
    if not args.raw:
        print(ascii_pulse(t, p))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
