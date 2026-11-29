#!/usr/bin/env python3
"""Verify a reassembled VID1 frame against the deterministic test pattern.

This is a host-side verification helper; the PlutoSky rootfs does not need or
provide Python. The pattern is documented in README.md and must remain
byte-identical to the implementation in vidtx.c.
"""

import argparse
import sys

U32_MASK = 0xFFFFFFFF

COLORS = (
    (255, 0, 0),       # red
    (0, 255, 0),       # green
    (0, 0, 255),       # blue
    (255, 255, 0),     # yellow
    (0, 255, 255),     # cyan
    (255, 0, 255),     # magenta
    (255, 255, 255),   # white
    (0, 0, 0),         # black
)


def u32(value):
    return value & U32_MASK


def generate_frame(width, height, frame_id, seed):
    frame_id = u32(frame_id)
    seed = u32(seed)
    out = bytearray(width * height * 3)

    for y in range(height):
        for x in range(width):
            xs = u32(x + u32(2 * frame_id) + seed)
            band = (xs // 32) % 8
            shade = u32(u32(3 * x) + u32(5 * y) +
                        u32(7 * frame_id) + u32(11 * seed)) & 0x3F
            pos = (y * width + x) * 3

            for channel in range(3):
                base = COLORS[band][channel]
                out[pos + channel] = 255 - shade if base == 255 else shade

            # Binary frame counter: 32 one-pixel-wide bit cells at (4,4),
            # MSB first, eight pixels tall. White is one, black is zero.
            if 4 <= x < 36 and 4 <= y < 12:
                bit_index = x - 4
                value = 255 if frame_id & (0x80000000 >> bit_index) else 0
                out[pos] = value
                out[pos + 1] = value
                out[pos + 2] = value

    return bytes(out)


def main():
    parser = argparse.ArgumentParser(
        description="compare a .rgb24 frame with the deterministic VID1 test pattern")
    parser.add_argument("frame_file")
    parser.add_argument("--width", type=int, default=320)
    parser.add_argument("--height", type=int, default=240)
    parser.add_argument("--frame-id", type=int, default=0)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args()

    if args.width <= 0 or args.height <= 0:
        print("error: width and height must be positive", file=sys.stderr)
        return 2
    if not 0 <= args.frame_id <= U32_MASK or not 0 <= args.seed <= U32_MASK:
        print("error: frame-id and seed must be uint32 values", file=sys.stderr)
        return 2

    reference = generate_frame(args.width, args.height, args.frame_id, args.seed)
    try:
        with open(args.frame_file, "rb") as fh:
            actual = fh.read()
    except OSError as exc:
        print(f"error: cannot read {args.frame_file}: {exc}", file=sys.stderr)
        return 1

    if len(actual) != len(reference):
        print(f"MISMATCH: {args.frame_file}: size {len(actual)} != expected {len(reference)}")
        return 1

    if actual != reference:
        for pos, (got, want) in enumerate(zip(actual, reference)):
            if got != want:
                print(f"MISMATCH: {args.frame_file}: first differing byte at offset {pos}: "
                      f"got 0x{got:02x}, expected 0x{want:02x}")
                return 1
        print(f"MISMATCH: {args.frame_file}: content differs")
        return 1

    print(f"OK: {args.frame_file} byte-identical to deterministic VID1 pattern "
          f"({len(reference)} bytes, {args.width}x{args.height}, "
          f"frame_id {args.frame_id}, seed {args.seed})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
