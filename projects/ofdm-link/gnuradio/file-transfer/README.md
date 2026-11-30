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
export TX_URI=ip:192.168.5.200
export RX_URI=ip:192.168.5.201
```

3. From a **desktop terminal** (so Qt has a display):

```bash
# Portable launcher (auto-detects Hyprland / Wayland / X11)
../../scripts/run-file-transfer.sh

# Or Hyprland workspace 9
../../scripts/run-file-transfer-ws9.sh

# Custom URIs / file
../../scripts/run-file-transfer.sh \
  --tx-uri ip:192.168.2.1 \
  --rx-uri ip:192.168.2.2 \
  --file sample.jpg
```

RX starts first, TX auto-sends after ~12 s. Apps **stay open** and show a Qt
alert (`send done done` / `receive done done`). Pass `--stop` to quit on
completion instead.

Manual (two terminals):

```bash
cd RX && python3 r2_two_pc_rx_.py --rx-uri ip:192.168.5.201
cd TX && python3 r2_two_pc_tx.py --tx-uri ip:192.168.5.200 --file sample.jpg
```

Verify:

```bash
sha256sum TX/sample.jpg RX/received.jpg
```

## Two PCs (one board each)

On PC-A (TX):

```bash
cd TX
python3 r2_two_pc_tx.py --tx-uri ip:<tx-board> --file sample.jpg
```

On PC-B (RX):

```bash
cd RX
python3 r2_two_pc_rx_.py --rx-uri ip:<rx-board> --out received.jpg
```

Use the same RF settings: 2.45 GHz, antennas on TX1/RX1, observe local regulations.

## Environment knobs

| Variable | Default | Meaning |
|---|---|---|
| `TX_URI` / `RX_URI` | `ip:192.168.5.200` / `.201` | IIO device URIs |
| `TX_FILE` / `RX_FILE` | `sample.jpg` / `received.jpg` | Payload paths |
| `AUTO_TX_DELAY` | `12` | Seconds before auto-send |
| `AUTO_TX_STOP` / `AUTO_RX_STOP` | `0` | Quit when done (`1` = quit; default keep open) |
| `AUTO_TX_NOTIFY` / `AUTO_RX_NOTIFY` | `1` | Qt alert box on send/receive done |
| `OFDM_DEMO_WS` | empty / `9` for ws9 wrapper | Hyprland workspace only |

## Package for another PC

From the repo:

```bash
projects/ofdm-link/scripts/package-file-transfer-demo.sh
```

That writes a tarball under `projects/ofdm-link/dist/`. Copy it to the other
machine, extract, run `./check-deps.sh`, then `./run.sh`.
