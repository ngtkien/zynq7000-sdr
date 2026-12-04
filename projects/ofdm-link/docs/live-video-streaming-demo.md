# Live video streaming demo (GNU Radio QPSK)

**Date:** 2026-11-30 · **Status:** ready for split-PC bench · **Related:** M-D1-GR

Operator guide for streaming JPEG video over the vendor-firmware PlutoSky RF
link. This is **not** 802.11/openwifi; it uses the same QPSK transport as the
file-transfer demo.

Companion code: [`../rf-demos/qpsk-live-video/`](../rf-demos/qpsk-live-video/)  
**Standalone kit (OS / FPGA / package):** [`../rf-demos/qpsk-live-video/DEMO-KIT.md`](../rf-demos/qpsk-live-video/DEMO-KIT.md)  
**Datapath (TX → RF → RX in detail):** [`live-video-datapath.md`](live-video-datapath.md)  
Earlier acceptance evidence: [`../reports/rf-demos/live-video-qpsk.md`](../reports/rf-demos/live-video-qpsk.md)

---

## 1. What this demo shows

| Item | Value |
|---|---|
| Transport | Differential QPSK over AD9361 (vendor firmware `v0.38`) |
| Payload | Motion JPEG frames (CRC-protected units) |
| Default source | Looped MP4 via `ffmpeg` → scaled RGB → JPEG |
| Alternatives | Software test pattern, or USB camera (`/dev/video*`) |
| Typical rate | ~8 fps @ 640×360, link 1.024 Mbps |
| Duration | TX streams for N seconds (demo default **30 s**), then stops with a Qt alert |

---

## 2. Hardware / host split

| Host | Role | Board IP (IIO URI) |
|---|---|---|
| **Linux PC** (this machine) | **TX** | `ip:192.168.5.201` |
| **Mac** | **RX** (display) | `ip:192.168.5.200` |

Both boards: PlutoSky 7020, vendor firmware **v0.38**, antennas on TX1/RX1,
center frequency **2.45 GHz**. Observe local radio regulations.

Runtime IPs are **not persistent** across power cycles. If a board loses its
address, set it over serial (prefer `/dev/serial/by-path/`, not `ttyUSB*`):

```text
ip addr add 192.168.5.201/24 dev eth0    # TX board
ip addr add 192.168.5.200/24 dev eth0    # RX board
```

---

## 3. Prerequisites

### Linux TX PC

- GNU Radio 3.10+ with `gnuradio.iio` / gr-iio, PyQt5, numpy
- `ffmpeg` (required for MP4 source mode)
- Graphical session (Hyprland / Wayland / X11) so Qt can open
- Board reachable: `iio_info -u ip:192.168.5.201 | head`

### Mac RX

- GNU Radio 3.10+ with gr-iio, PyQt5
- Leave `QT_QPA_PLATFORM` **unset** (use Cocoa; do not set `wayland`)
- Board reachable: `iio_info -u ip:192.168.5.200 | head`
- Repo checked out at the same revision as the TX PC (`git pull`)

### Shared media

Default clip: [`../../samples/sample.mp4`](../../samples/sample.mp4)  
Symlink for convenience: `rf-demos/qpsk-live-video/TX/sample.mp4`

---

## 4. Run order (required)

**Always start RX first**, wait until the video window is visible, then start TX.

```text
Mac RX window up  →  Linux TX streams ≥30 s  →  TX alert "send video done done"
```

### Step 1 — Mac RX (screen)

```bash
cd projects/ofdm-link/rf-demos/qpsk-live-video/RX
iio_info -u ip:192.168.5.200 | head
python3 video_rx.py --rx-uri ip:192.168.5.200
```

Or:

```bash
projects/ofdm-link/scripts/run-qpsk-live-video-rx.sh --rx-uri ip:192.168.5.200
```

Wait for the “Live video” / player window. Leave it running.

### Step 2 — Linux TX (MP4, 30 seconds)

From a **desktop** terminal (Qt needs a display). On Hyprland from Cursor, export:

```bash
export XDG_RUNTIME_DIR=/run/user/$(id -u)
export WAYLAND_DISPLAY=wayland-1
export DISPLAY=:1
export QT_QPA_PLATFORM=wayland
```

Then:

```bash
# default: loop projects/samples/sample.mp4 for 30 s
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30

# explicit file
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 \
  --video-file projects/samples/sample.mp4

# any other clip
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 \
  --video-file /path/to/your.mp4
```

Manual equivalent:

```bash
cd projects/ofdm-link/rf-demos/qpsk-live-video/TX
python3 video_tx.py \
  --tx-uri ip:192.168.5.201 \
  --source-mode file \
  --video-file ../../../../samples/sample.mp4 \
  --duration 30
```

Expected TX console lines include `mode=file`, `streaming file …`, periodic
`TX status: …`, then after 30 s: **send video done done**. RX on the Mac should
show continuous JPEG frames while TX is running.

Stop Mac RX with Ctrl-C (or close the window) when finished watching.

---

## 5. Source modes

| `--source-mode` | Input | Needs |
|---|---|---|
| `file` (default in launcher when `sample.mp4` exists) | MP4/media looped by ffmpeg | `ffmpeg` |
| `test` | Moving color test pattern | none |
| `camera` | USB UVC camera | `/dev/video*` |

```bash
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 --source-mode test
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 --source-mode camera
```

---

## 6. RF / codec defaults (accepted bench)

| Parameter | Value |
|---|---|
| Frequency | 2.45 GHz |
| Bit rate | 1,024,000 bit/s |
| Symbol rate | 512,000 sym/s |
| Samples/symbol | 4 |
| Video | 640×360 @ 8 fps |
| JPEG quality target | 65 |
| Max compressed frame | 10,000 bytes |
| IIO TX buffer | 32,768 samples |
| Video credit | 4,096 bytes |
| TX attenuation | 10 dB |
| RX gain | 35 dB (GUI slider) |

These match the closed M-D1-GR configuration that delivered ~8 fps and ~160 ms
encode-to-reassembly latency on a one-host bench.

---

## 7. Scripts reference

| Script | Purpose |
|---|---|
| [`scripts/run-qpsk-live-video-rx.sh`](../scripts/run-qpsk-live-video-rx.sh) | RX only (Mac or Linux); start first |
| [`scripts/run-qpsk-live-video-tx.sh`](../scripts/run-qpsk-live-video-tx.sh) | TX only on this PC; default 30 s + MP4 |
| [`scripts/run-qpsk-live-video-ws9.sh`](../scripts/run-qpsk-live-video-ws9.sh) | One Linux host, both boards, Hyprland workspace 9 |

Environment overrides: `TX_URI`, `RX_URI`, `VIDEO_TX_DURATION`, `VIDEO_SOURCE_MODE`,
`VIDEO_FILE`, `OFDM_DEMO_WS`.

---

## 8. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Qt / `xcb` / `wayland` plugin abort | Terminal has no display env | Use a desktop terminal, or export `WAYLAND_DISPLAY` / `DISPLAY` / `QT_QPA_PLATFORM` as above. On Mac, unset Wayland. |
| `Video file not found` | Relative path after `cd` into `TX/` | Pass an absolute path, or use the launcher (it absolutizes). Default: `projects/samples/sample.mp4`. |
| `Unable to create context` | IIO URI unreachable | `iio_info -u ip:…`; check Ethernet IP, cable, firewall. |
| RX window open but no picture | TX not started, wrong frequency/URI, or antennas | Confirm TX console is streaming; both on 2.45 GHz; antennas on TX1/RX1. |
| Mac cannot find `ffmpeg` | Only needed on **TX** for `file` mode | Install ffmpeg on the Linux TX PC; Mac RX only decodes JPEG. |
| Stale code on Mac | Repo not pulled | `git pull` on Mac to match TX revision. |

---

## 9. How it works (short)

Full stage-by-stage write-up: [`live-video-datapath.md`](live-video-datapath.md).

1. TX reads frames (MP4 via ffmpeg, test pattern, or camera).
2. Each frame is JPEG-compressed under the link budget and split into CRC’d
   radio units (`VideoSource` embedded block).
3. Units are differential-QPSK modulated and sent through `iio.fmcomms2_sink`.
4. RX recovers bits (clock sync → CMA EQ → Costas → diff decode), deframes,
   reassembles units, verifies CRC, and displays JPEG in Qt.
5. After `--duration`, TX stops and shows a Qt information dialog; RX stays up.

---

## 10. Acceptance checklist (operator)

- [ ] `iio_info` OK on `.201` (TX) and `.200` (RX)
- [ ] Mac RX GUI visible before TX starts
- [ ] Linux TX uses `--source-mode file` and finds `sample.mp4` (or chosen clip)
- [ ] Video motion visible on Mac for most of the 30 s window
- [ ] TX shows **send video done done** and exits cleanly
- [ ] No persistent RF TX after the demo (TX process stopped)

---

## 11. Related docs

- **Datapath detail:** [`live-video-datapath.md`](live-video-datapath.md)
- File-transfer demo (same RF link, different host framing): [`../rf-demos/qpsk-file-transfer/README.md`](../rf-demos/qpsk-file-transfer/README.md)
- All examples index: [`../EXAMPLES.md`](../EXAMPLES.md)
- Original M-D1-GR metrics report: [`../reports/rf-demos/live-video-qpsk.md`](../reports/rf-demos/live-video-qpsk.md)
- Package portable file-transfer tarball: [`../scripts/package-qpsk-file-transfer.sh`](../scripts/package-qpsk-file-transfer.sh)
