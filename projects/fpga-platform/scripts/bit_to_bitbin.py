#!/usr/bin/env python3
"""Convert a Xilinx .bit bitstream into a Zynq-7000 FPGA-manager .bit.bin and write metadata."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys


def parse_bit_tlv(header: bytes) -> dict[str, str]:
    """Extract TLV header fields ('a' design, 'b' part, 'c' date, 'd' time) from a Xilinx .bit."""
    meta: dict[str, str] = {}
    idx = header.find(b'\x00\x01a')
    if idx < 0:
        return meta
    pos = idx + 2
    while pos + 3 <= len(header):
        tag = chr(header[pos])
        if tag not in ('a', 'b', 'c', 'd'):
            break
        ln = struct.unpack('>H', header[pos + 1:pos + 3])[0]
        if pos + 3 + ln > len(header):
            break
        val = header[pos + 3:pos + 3 + ln].rstrip(b'\x00').decode('ascii', 'replace')
        meta[tag] = val
        pos += 3 + ln
    return meta


def convert_bit_to_bin(
    src_bit: Path,
    dst_bin: Path,
    board: str = '',
    profile: str = '',
    meta_out: Path | None = None,
) -> dict:
    """Byte-swap a Xilinx .bit payload for Zynq-7000 FPGA Manager and write bitstream-meta.json."""
    data = src_bit.read_bytes()
    sync = data.find(b'\xaa\x99\x55\x66')
    if sync < 0:
        raise ValueError(f'sync word 0xAA995566 not found in {src_bit}')

    tlv = parse_bit_tlv(data[:sync])
    payload = data[sync:]
    pad = (-len(payload)) % 4
    if pad:
        payload += b'\x00' * pad

    out = bytearray(len(payload))
    for i in range(0, len(payload), 4):
        out[i:i + 4] = payload[i:i + 4][::-1]

    dst_bin.parent.mkdir(parents=True, exist_ok=True)
    dst_bytes = bytes(out)
    dst_bin.write_bytes(dst_bytes)

    part = tlv.get('b', '').strip()
    inferred_board = board
    if not inferred_board:
        if 'clg400' in part:
            inferred_board = 'plutosky_7020'
        elif 'clg484' in part:
            inferred_board = 'zedboard_fmcomms2'

    meta = {
        'board': inferred_board,
        'profile': profile,
        'part': part,
        'design': tlv.get('a', ''),
        'built_date': f"{tlv.get('c', '')} {tlv.get('d', '')}".strip(),
        'bit_bin_bytes': len(dst_bytes),
        'bit_bin_sha256': hashlib.sha256(dst_bytes).hexdigest(),
    }
    if meta_out is None:
        meta_out = dst_bin.parent / 'bitstream-meta.json'
    meta_out.write_text(json.dumps(meta, indent=2) + '\n', encoding='utf-8')
    return meta


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description='Convert Xilinx .bit to FPGA-manager .bit.bin + metadata JSON')
    ap.add_argument('src_bit', type=Path)
    ap.add_argument('dst_bin', type=Path)
    ap.add_argument('--board', default='')
    ap.add_argument('--profile', default='')
    ap.add_argument('--meta-out', type=Path, default=None)
    args = ap.parse_args(argv)

    try:
        meta = convert_bit_to_bin(args.src_bit, args.dst_bin, args.board, args.profile, args.meta_out)
    except Exception as exc:
        print(f'ERROR: {exc}', file=sys.stderr)
        return 1

    print(
        f"   bit.bin written: {args.dst_bin} ({meta['bit_bin_bytes']} bytes, "
        f"part={meta['part'] or 'unknown'}, board={meta['board'] or 'unknown'})"
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
