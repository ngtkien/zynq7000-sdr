# PlutoSky QPSK file-transfer demo (portable)

Vendor-firmware GNU Radio demo: send a file over RF between two PlutoSky /
PlutoSDR-compatible boards. Works on **Hyprland** and normal **Linux**
desktops (GNOME/KDE/X11/Wayland).

## Requirements

- Linux PC with a graphical session (Wayland or X11)
- GNU Radio 3.10+ with `gnuradio.iio` (gr-iio) and Qt GUI
- libiio, PyQt5, numpy
- Two boards reachable by IIO URI (Ethernet or USB)

Check:

```bash
./check-deps.sh
```

## Quick start (one PC, two boards)

1. Put the file to send in `TX/` (default `sample.jpg` is included).
2. Set board URIs if needed (defaults match the lab bench):

```bash
export TX_URI=ip:192.168.5.201
export RX_URI=ip:192.168.5.200
```

3. From a **desktop terminal** (so Qt has a display), or use `../../ofdm-link qpsk-file-demo`:

```bash
# Portable launcher (auto-detects Hyprland / Wayland / X11)
../../scripts/run-qpsk-file-transfer.sh

# Or Hyprland workspace 9
../../scripts/run-qpsk-file-transfer-ws9.sh

# Custom URIs / file
../../scripts/run-qpsk-file-transfer.sh \
  --tx-uri ip:192.168.2.1 \
  --rx-uri ip:192.168.2.2 \
  --file sample.jpg
```

RX starts first, TX auto-sends after ~12 s. Apps **stay open** and show a Qt
alert (`send done done` / `receive done done`). Pass `--stop` to quit on
completion instead.

Manual (two terminals):

```bash
cd RX && python3 file_rx.py --rx-uri ip:192.168.5.200
cd TX && python3 file_tx.py --tx-uri ip:192.168.5.201 --file sample.jpg
```

Verify:

```bash
sha256sum TX/sample.jpg RX/received.jpg
```

## Two PCs (one board each)

Bench split used here:

| Host | Role | Board URI |
|---|---|---|
| This Linux PC | **TX** | `ip:192.168.5.201` |
| Mac | **RX** | `ip:192.168.5.200` |

Start **RX on the Mac first**, then TX on this PC. RF: 2.45 GHz, antennas on
TX1/RX1, observe local regulations.

**Linux PC (TX):**

```bash
cd TX
python3 file_tx.py --tx-uri ip:192.168.5.201 --file sample.jpg
```

**Mac (RX)** — leave `QT_QPA_PLATFORM` unset (cocoa):

```bash
cd RX
# First check the RX board is reachable from the Mac:
#   iio_info -u ip:192.168.5.200 | head
python3 file_rx.py --rx-uri ip:192.168.5.200 --out received.jpg
```

### macOS notes

- Install GNU Radio + gr-iio via Homebrew or radioconda; PyQt5 must be present.
- Prefer Ethernet `ip:192.168.5.200` for the RX board. If that Pluto is USB-only
  to the Mac, use the USB gadget address (often `ip:192.168.2.1`) instead.
- `Unable to create context` means the Mac cannot open that IIO URI (wrong IP,
  firewall, or board not on the same LAN) — fix connectivity before blaming RF.
- After send finishes, TX idles (zeros) instead of flooding debug frames so RX
  can complete CRC. Look for Mac RX alert **receive done done**.

## Environment knobs

| Variable | Default | Meaning |
|---|---|---|
| `TX_URI` / `RX_URI` | `ip:192.168.5.201` / `.200` | IIO device URIs |
| `TX_FILE` / `RX_FILE` | `sample.jpg` / `received.jpg` | Payload paths |
| `AUTO_TX_DELAY` | `12` | Seconds before auto-send |
| `AUTO_TX_STOP` / `AUTO_RX_STOP` | `0` | Quit when done (`1` = quit; default keep open) |
| `AUTO_TX_NOTIFY` / `AUTO_RX_NOTIFY` | `1` | Qt alert box on send/receive done |
| `OFDM_DEMO_WS` | empty / `9` for ws9 wrapper | Hyprland workspace only |

## Wire frame format (protocol v2)

Pure-Python framing/deframing lives in [`qpsk_file_proto.py`](qpsk_file_proto.py)
(no GNU Radio dependency; imported by `TX/file_framer_block.py` and
`RX/file_deframer_block.py`).

Each on-wire frame is `146` bytes by default (`repet=3`, `payload_data_len=36`):

```text
[preamble: 8 B] + repet * [magic: 1 B | version: 1 B | seq_num: 4 B | payload: 36 B | crc32: 4 B]
```

- `preamble`: `ac dd a4 e2 f2 8c 20 fc` (8 bytes, bit-correlated at RX).
- `magic` / `version`: `0x51` (`'Q'`) and `0x02` (protocol v2). Legacy v1 frames
  (which start with `0x00` high sequence bytes) or mismatched versions are
  rejected cleanly before payload storage.
- `seq_num`: big-endian `uint32`:
  - `0`: debug/training frame (`0x00..0x23` pattern).
  - `1`: file header (`encoded_len: 4B`, `encoded_crc32: 4B`, `raw_len: 4B`,
    `raw_crc32: 4B`, padded with `0x55`).
  - `>= 2`: zero-run-encoded file data chunk (`0x00` + `uint8` count).
- `crc32`: big-endian `uint32` IEEE CRC-32 over `magic + version + seq_num + payload`.
- RX deframer rules:
  - Majority-votes across `repet` copies (with per-copy fallback if a burst hits
    two copies), then verifies `magic`, `version`, and per-frame `crc32`.
  - Frames failing CRC-32 or header/version checks are dropped and counted
    (`crc_failed_frames`, `version_mismatch_frames`, `invalid_frames`).
  - An already stored good frame is never overwritten by a differing copy unless
    the new copy passes per-frame CRC-32 (and never replaced by a corrupted copy).
  - Once all expected frames arrive, RX still verifies whole-file encoded
    length/CRC-32 and decoded file length/CRC-32 before writing the output file.

## Package for another PC

From the repo:

```bash
projects/ofdm-link/scripts/package-qpsk-file-transfer.sh
```

That writes a tarball under `projects/ofdm-link/dist/`. Copy it to the other
machine, extract, run `./check-deps.sh`, then `./run.sh`.
