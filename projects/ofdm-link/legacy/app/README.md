# ofdm-link application layer

D0/D1 applications for the PlutoSky<->PlutoSky openwifi link.

## IMG1 TCP file transfer (`imgtx` / `imgrx`)

Length-prefixed TCP file transfer with SHA-256 verification and throughput
reporting.

### IMG1 wire format

All integers are big-endian:

| Offset | Size | Field | Meaning |
|---:|---:|---|---|
| 0 | 4 | magic | ASCII `IMG1` |
| 4 | 2 | namelen | UTF-8 filename length `N` (`1..4096`, basename only) |
| 6 | `N` | name | UTF-8 filename |
| 6+N | 8 | size | payload byte count |
| 14+N | 32 | sha256 | SHA-256 digest of payload |
| 46+N | `size` | payload | raw file bytes |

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

For on-board use (no Python required), `imgtx.c` and `imgrx.c` (with shared
`sha256.c`/`sha256.h`) implement the `IMG1` wire protocol as zero-dependency
C99 binaries.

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

```sh
# receiver board:
./imgrx --port 5000 --outdir rx           # add --once for a single session
# sender board:
./imgtx <receiver-ip> --port 5000 photo.jpg [more files...]
```

Both binaries stream payloads in 64 KiB chunks (constant memory, any file
size), verify per-file SHA-256, and print per-file Mbps:

- `imgrx` strips directory prefixes from filenames, rejects empty / `.` /
  `..` / NUL-containing names, writes into a temporary file created with
  `O_CREAT | O_EXCL | O_NOFOLLOW`, checks `fwrite`/`fflush`/`fclose`, hashes
  the written bytes, deletes the temporary file on any write error, truncation,
  or SHA-256 mismatch, and publishes atomically via `link()` so existing files
  or symlinks in `--outdir` are never overwritten.
- `imgtx` ignores `SIGPIPE`, checks `ferror()` on file reads, and aborts if an
  input file's metadata (`st_dev`/`st_ino`/`st_size`/`st_mtim`) or SHA-256
  changes between pass 1 and pass 2.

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
`vidrx` bounds `--window` to `1..64`, caps per-frame buffering (`16 MiB` /
`16384` fragments) and total buffered bytes (`64 MiB`), and locks onto the
first active `VID1` sender so datagrams and EOF markers from unexpected
senders are ignored.
After a clean transport run `vidrx` exits with status 0 even when the link
dropped or corrupted frames; non-zero statuses are for local usage, socket,
memory, or polling errors. Lossy network results are data in the summary,
not local application failures.

### Offline tests

Run the offline loopback and error-handling suite from the repository root:

```sh
python3 projects/ofdm-link/tests/cimg/test_cimg.py
```

This rebuilds all four C tools with `-Wall -Wextra -Werror` and verifies CLI
validation, multi-file `IMG1` round-trip, corrupted/truncated/unsafe-filename
rejection, no-overwrite guarantees, `/dev/full`-style `ENOSPC`/`EFBIG` write
failure cleanup, `imgtx` `SIGPIPE` tolerance and pass-change abort, and `VID1`
round-trip, unexpected-sender filtering, and memory caps.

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
