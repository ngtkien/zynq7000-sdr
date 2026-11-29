#!/usr/bin/env python3
"""imgtx - image/file sender for the ofdm-link project. See imgrx.py for protocol.

Usage: python3 imgtx.py <dest-ip> <file> [file2 ...] [--port 5000]
"""
import socket, sys, hashlib, argparse, os, time

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('dest')
    ap.add_argument('files', nargs='+')
    ap.add_argument('--port', type=int, default=5000)
    args = ap.parse_args()

    s = socket.create_connection((args.dest, args.port))
    t_start = time.time()
    total = 0
    for path in args.files:
        data = open(path, 'rb').read()
        name = os.path.basename(path).encode()
        hdr = b'IMG1' + len(name).to_bytes(2, 'big') + name
        hdr += len(data).to_bytes(8, 'big') + hashlib.sha256(data).digest()
        s.sendall(hdr + data)
        total += len(data)
        print(f'sent {path}: {len(data)} bytes')
    s.close()
    dt = time.time() - t_start
    if dt > 0:
        print(f'total {total} bytes in {dt:.2f}s = {total*8/dt/1e6:.2f} Mbps (including connect)')

if __name__ == '__main__':
    main()
