#!/usr/bin/env python3
"""Quick terminal view of the sa_fft PL spectrum (no GUI).

Subscribes to sa_daemon, reads frames, and prints the peak, noise floor and a
compact ASCII trace. Useful for bench checks before launching the full GUI.

Example:
  ./tools/pl_peek.py --host 192.168.5.200 --center 1e9 --frames 5
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pluto_vna_sa as vna  # noqa: E402

CHARS = " .:-=+*#%@"


def ascii_trace(freqs_hz, psd_dbfs, width=72):
    n = len(psd_dbfs)
    if n == 0:
        return ""
    step = max(1, n // width)
    cols = []
    for start in range(0, n, step):
        block = psd_dbfs[start:start + step]
        cols.append(float(np.max(block)))
    cols = np.asarray(cols)
    top = float(np.max(cols))
    floor = float(np.median(cols))
    span = max(6.0, top - floor)
    lo = top - span
    rows = []
    for r in range(8, -1, -1):
        level = lo + span * r / 8.0
        line = "".join(
            CHARS[min(len(CHARS) - 1, max(0, int((v - lo) / span * (len(CHARS) - 1) + 0.5)))]
            if v >= level else " "
            for v in cols
        )
        rows.append(f"{level:7.1f} |{line}")
    rows.append("        +" + "-" * len(cols))
    f0, f1 = float(freqs_hz[0]) / 1e6, float(freqs_hz[-1]) / 1e6
    rows.append(f"         {f0:8.3f} MHz .. {f1:8.3f} MHz")
    return "\n".join(rows)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Terminal spectrum view for sa_daemon")
    ap.add_argument("--host", default="192.168.5.200", help="board IP running sa_daemon")
    ap.add_argument("--port", type=int, default=9902)
    ap.add_argument("--frames", type=int, default=3, help="frames to read before printing")
    ap.add_argument("--center", type=float, default=1.0e9, help="RF center (Hz) for the AD9361 LO")
    ap.add_argument("--span", type=float, default=1.0e6, help="requested span (Hz, informational)")
    ap.add_argument("--fs-in", type=float, default=61.44e6, help="AD9361 sample rate (Hz)")
    ap.add_argument("--decim", type=int, default=6, help="PL decimation log2(R)")
    ap.add_argument("--width", type=int, default=72, help="ASCII columns")
    ap.add_argument("--raw", action="store_true", help="print peak/floor only")
    ap.add_argument("--hold", action="store_true", help="enable the PL max-hold trace")
    ap.add_argument("--hold-clear", action="store_true", help="clear the PL max-hold trace")
    ap.add_argument("--rx-gain", type=float, default=35.0, help="RX gain used when this tool primes the ADC")
    args = ap.parse_args(argv)

    dev, note = vna.open_pl_rx_device(args.host, args.center, args.fs_in, args.rx_gain)
    if dev is None:
        print(f"note: RX ADC not primed by this tool ({note}); relying on an active --source pl client",
              file=sys.stderr)
    reader = vna.PlSpectrumReader(args.host, args.port, timeout=2.0)
    reader.configure(args.center, args.span, args.decim, args.fs_in)
    if args.hold:
        reader.set_hold(True)
    if args.hold_clear:
        reader.clear_hold()
    frame = None
    try:
        for _ in range(max(1, args.frames)):
            fr = reader.read_frame()
            if fr is not None:
                frame = fr
    finally:
        reader.close()
        if dev is not None:
            dev.close()

    if frame is None:
        print(f"no frames from sa_daemon at {args.host}:{args.port} "
              f"(is the sa_fft bitstream loaded and the daemon running?)", file=sys.stderr)
        return 1

    f = np.asarray(frame["freqs_hz"], dtype=np.float64)
    p = np.asarray(frame["psd_dbfs"], dtype=np.float64)
    k = int(np.argmax(p))
    floor = float(np.median(p))
    print(f"seq={frame['seq']}  n={frame['n_used']}  rbw={frame['rbw_hz']:.1f} Hz  "
          f"span={frame['span_hz']/1e6:.3f} MHz  drops={frame['drops']}")
    print(f"peak {f[k]/1e6:.6f} MHz  {p[k]:+.2f} dBFS   floor {floor:+.2f} dBFS  "
          f"p-p {p[k]-floor:.1f} dB")
    if not args.raw:
        print(ascii_trace(f, p, args.width))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
