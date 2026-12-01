# ofdm-link application layer

D0/D1 applications for the PlutoSky<->PlutoSky openwifi link.

## imgtx / imgrx (python reference implementation)

Length-prefixed TCP file transfer with sha256 verification and throughput
reporting. Protocol documented in `imgrx.py` docstring.

Tested on host loopback 2026-06-10:
- correct transfer reports `sha256 OK` with per-file Mbps
- corrupted-payload injection correctly reports `sha256 MISMATCH!`
- files byte-identical after transfer (cmp-verified)

## Deployment reality on the boards

The openwifi buildroot rootfs has **no python**. Present and useful:
`bash`, `dropbear` (ssh/scp), `iperf3`, `tcpdump`, `nc` (busybox), and
busybox `sha256sum`. Therefore:

### Zero-effort path (works out of the box)

```sh
# receiver board: nothing to run — dropbear is already up
# sender board:
scp photo.jpg root@<receiver-ip>:/tmp/
ssh root@<receiver-ip> sha256sum /tmp/photo.jpg   # compare with sender's

# link throughput baseline, no custom code at all:
#   receiver: iperf3 -s
#   sender:   iperf3 -c <receiver-ip> -t 20
```

### Custom-app path

`imgtx.py`/`imgrx.py` run on the host or any python-capable peer. For
on-board use there is a zero-dependency C99 port (`imgtx.c`, `imgrx.c`,
`sha256.c`/`sha256.h`) speaking the exact same `IMG1` wire protocol, so C
and python endpoints interoperate in both directions.

D1 uses the standalone C99 `vidtx`/`vidrx` pair below. It needs no Python,
cameras, codecs, or external libraries on the boards.

## C implementation (for the PlutoSky buildroot rootfs — no python)

Build natively (host or board):

```sh
make            # produces ./imgtx, ./imgrx, ./vidtx, and ./vidrx
```

Cross-compile for the boards with the buildroot toolchain, statically
linked so no rootfs library dependencies exist:

```sh
make static CROSS_COMPILE=/path/to/host/bin/arm-buildroot-linux-gnueabihf-
```

## IMG1 image transfer usage

Usage (identical CLI shape to the python versions):

```sh
# receiver board:
./imgrx --port 5000 --outdir rx           # add --once for a single session
# sender board:
./imgtx <receiver-ip> --port 5000 photo.jpg [more files...]
```

Both binaries stream payloads in 64 KiB chunks (constant memory, any file
size), verify per-file SHA-256, and print per-file Mbps. `imgrx` strips
directory prefixes from filenames and rejects empty / `.` / `..` /
NUL-containing names.

## VID1 video streaming transport

`VID1` is a loss-tolerant UDP transport for raw RGB24 test-video frames.
`vidtx` generates a deterministic moving test pattern, so the transport can
be validated before camera hardware or a video codec is involved. `vidrx`
reassembles frames, checks every fragment CRC, writes complete frames, and
reports frame loss/corruption, throughput, and completion-time jitter.

### VID1 datagram format

All integers are big-endian. The fixed-size header is 26 bytes:

| Offset | Size | Field | Meaning |
|---:|---:|---|---|
| 0 | 4 | magic | ASCII `VID1` |
| 4 | 4 | frame_id | uint32 frame counter |
| 8 | 2 | frag_id | uint16 zero-based fragment index |
| 10 | 2 | frag_count | uint16 total fragments in this frame |
| 12 | 8 | timestamp_us | uint64 sender `CLOCK_REALTIME` microseconds at frame capture |
| 20 | 2 | payload_len | uint16 payload bytes in this datagram |
| 22 | 4 | crc32 | uint32 zlib-compatible CRC-32 of this fragment payload only |
| 26 | payload_len | payload | fragment bytes, at most `--mtu` bytes |

Fragments are concatenated in `frag_id` order. The end-of-stream marker is
one datagram with `frag_count=0` and `payload_len=0`; it lets `vidrx` exit
before `--duration` when it is received.

### VID1 usage

```sh
# receiver (host or board):
./vidrx --port 5001 --outdir vrx --duration 10

# sender, default 320x240 RGB24 at 15 fps:
./vidtx <receiver-ip> --port 5001 --frames 150
```

Useful test modes:

```sh
# exercise loss tolerance without touching the link:
./vidtx <receiver-ip> --frames 150 --loss 20

# exercise the receiver CRC path:
./vidtx <receiver-ip> --frames 150 --corrupt 30

# limit the datagram transmission rate to about 8 Mbit/s:
./vidtx <receiver-ip> --frames 150 --rate 8000
```

`vidrx` writes complete frames as `frame_%08u.rgb24` (zero-padded decimal
`frame_id`) under `--outdir`. At 320x240 each file is exactly
`320*240*3 = 230400` bytes. Once per second it prints current fps,
complete/incomplete frame counts, terminal fragment loss/corruption
percentages, payload bitrate, and mean jitter of frame-completion intervals.
The final summary is printed both for `--duration` expiry and for early EOF.
After a clean transport run `vidrx` exits with status 0 even when the link
dropped or corrupted frames; non-zero statuses are for local usage, socket,
memory, or polling errors. Lossy network results are data in the summary,
not local application failures.

### Deterministic test pattern

The RGB24 pattern is intentionally simple integer arithmetic so a host-side
checker can regenerate it byte-for-byte. Pixels are row-major, three bytes
per pixel, no padding. Arithmetic is unsigned 32-bit wrapping arithmetic.
For pixel `(x,y)` in frame `frame_id` with seed `seed` (default 0):

1. `xs = u32(x + 2*frame_id + seed)`
2. `band = (xs / 32) % 8`, selecting red, green, blue, yellow, cyan,
   magenta, white, black in that order
3. `shade = u32(3*x + 5*y + 7*frame_id + 11*seed) & 0x3f`
4. for each base color channel: a 255 channel becomes `255 - shade`, and a
   0 channel becomes `shade`
5. a binary frame-counter overlay occupies `x=4..35`, `y=4..11`; bit cells
   are MSB-first, white for one and black for zero

`vidtx --seed N` selects the pattern seed. Loss/corruption randomness is a
separate test-hook RNG seeded from the current time. To verify frame zero
byte-for-byte on the host:

```sh
python3 verify_vid_pattern.py vrx/frame_00000000.rgb24 \
    --width 320 --height 240 --frame-id 0 --seed 0
```

### Why UDP for video when IMG1 uses TCP

Images are batch objects: a missing or corrupted byte makes the file useless,
so TCP retransmission plus end-to-end SHA-256 is the right trade. Video is
realtime: a retransmitted fragment normally arrives too late for its frame,
while TCP head-of-line retransmission stalls newer frames behind old losses.
VID1 therefore uses UDP, accepts that fragments can disappear, localizes
damage to incomplete frames, verifies fragment CRCs, and keeps decoding
later frames. The statistics expose the loss/corruption cost instead of
hiding it in transport retransmissions.

### Why a custom app at all when scp exists

- per-transfer throughput + integrity stats in one shot (D0 evidence)
- the length-prefix protocol is the same shape the M-C2 simulation used —
  one design language end to end
- D1 needs frame-level control (UDP, drop tolerance, per-frame expiry) that
  scp cannot express
