#!/usr/bin/env python3
"""imgrx - image/file receiver for the ofdm-link project.

Listens on a TCP port, receives files sent by imgtx.py, verifies sha256,
writes them to the output directory. Prints throughput stats per file.

Protocol (all integers big-endian):
  magic   4 bytes  b'IMG1'
  namelen 2 bytes  filename length N (basename only, no dirs)
  name    N bytes  utf-8 filename
  size    8 bytes  payload byte count
  sha256  32 bytes digest of payload
  payload size bytes

Usage: python3 imgrx.py [--port 5000] [--outdir rx]
"""
import socket, sys, hashlib, argparse, time, os

def recv_exact(conn, n):
    buf = b''
    while len(buf) < n:
        chunk = conn.recv(min(65536, n - len(buf)))
        if not chunk:
            raise ConnectionError('peer closed early')
        buf += chunk
    return buf

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--port', type=int, default=5000)
    ap.add_argument('--outdir', default='rx')
    args = ap.parse_args()
    os.makedirs(args.outdir, exist_ok=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('0.0.0.0', args.port))
    srv.listen(1)
    print(f'imgrx listening on :{args.port}, writing to {args.outdir}/')
    while True:
        conn, addr = srv.accept()
        print(f'connection from {addr[0]}')
        try:
            while True:
                hdr = conn.recv(4)
                if len(hdr) == 0:
                    # clean EOF at a file boundary: peer is done, normal session end
                    print('  session ended: peer closed cleanly')
                    break
                while len(hdr) < 4:
                    chunk = conn.recv(4 - len(hdr))
                    if not chunk:
                        raise ConnectionError('peer closed early')
                    hdr += chunk
                if hdr != b'IMG1':
                    raise ValueError(f'bad magic {hdr!r}')
                namelen = int.from_bytes(recv_exact(conn, 2), 'big')
                name = recv_exact(conn, namelen).decode()
                size = int.from_bytes(recv_exact(conn, 8), 'big')
                want_hash = recv_exact(conn, 32)
                base = os.path.basename(name)
                if '\x00' in name or base in ('', '.', '..'):
                    raise ValueError(f'rejecting unsafe filename {name!r}')
                t0 = time.time()
                h = hashlib.sha256()
                got = 0
                outpath = os.path.join(args.outdir, base)
                with open(outpath, 'wb') as f:
                    while got < size:
                        chunk = conn.recv(min(65536, size - got))
                        if not chunk:
                            raise ConnectionError('payload truncated')
                        f.write(chunk)
                        h.update(chunk)
                        got += len(chunk)
                dt = time.time() - t0
                ok = h.digest() == want_hash
                mbps = size * 8 / dt / 1e6 if dt > 0 else 0
                print(f'  {name}: {size} bytes in {dt:.2f}s = {mbps:.2f} Mbps  sha256 {"OK" if ok else "MISMATCH!"}')
        except (ConnectionError, ValueError) as e:
            print(f'  session ended: {e}')
        finally:
            conn.close()

if __name__ == '__main__':
    main()
