# PlutoSky QPSK live-video demo

JPEG video over the vendor-firmware QPSK link (same RF path as file-transfer).

**Standalone kit (OS / FPGA / portable split):** [`DEMO-KIT.md`](DEMO-KIT.md)  
**Full operator guide:** [`../../docs/live-video-streaming-demo.md`](../../docs/live-video-streaming-demo.md)  
**Datapath (TX→RX):** [`../../docs/live-video-datapath.md`](../../docs/live-video-datapath.md)  
**Milestone reports:** [live-video-qpsk.md](../../reports/rf-demos/live-video-qpsk.md), [live-video-mp4-split-pc.md](../../reports/rf-demos/live-video-mp4-split-pc.md)  
**Package tarball:** `../../scripts/package-live-video-host.sh`

## Bench split

| Host | Role | Board URI |
|---|---|---|
| This Linux PC | **TX** | `ip:192.168.5.201` |
| Mac | **RX** | `ip:192.168.5.200` |

Accepted RF defaults: 2.45 GHz, 1.024 Mbps QPSK, 640×360 @ 8 fps, JPEG ≤10 kB,
TX atten 10 dB, RX gain 35 dB, IIO buffer 32768, credit 4096.

## Run order

### 1. Mac — start RX first (screen / video window)

```bash
cd projects/ofdm-link/rf-demos/live-video/RX
# leave QT_QPA_PLATFORM unset on macOS
iio_info -u ip:192.168.5.200 | head
python3 video_rx.py --rx-uri ip:192.168.5.200
```

Wait until the RX GUI is up (“Live video” tab / player).

### 2. Linux PC — TX stream ≥30 s

Default source is the shared MP4 `projects/samples/sample.mp4` (looped via
ffmpeg → JPEG). No camera required.

```bash
# from repo root, with desktop display env if needed
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30

# explicit MP4:
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30 \
  --video-file projects/samples/sample.mp4

# software test pattern instead:
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30 --source-mode test

# camera (if /dev/video* exists):
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30 --source-mode camera
```

TX shows **send video done done** after `--duration` seconds and stops.
RX stays open so you can watch the stream; stop it with Ctrl-C when finished.

Requires host `ffmpeg` for `--source-mode file`.

## One-host / Hyprland

```bash
projects/ofdm-link/scripts/run-live-video-ws9.sh
```

That starts RX then TX on workspace 9 (both boards on one Linux PC).
