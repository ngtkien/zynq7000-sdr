# PlutoSky QPSK live-video demo

JPEG video over the vendor-firmware QPSK link (same RF path as file-transfer).

**Standalone kit (OS / FPGA / portable split):** [`DEMO-KIT.md`](DEMO-KIT.md)  
**Full operator guide:** [`../../docs/live-video-streaming-demo.md`](../../docs/live-video-streaming-demo.md)  
**Datapath (TX→RX):** [`../../docs/live-video-datapath.md`](../../docs/live-video-datapath.md)  
**Milestone reports:** [live-video-qpsk.md](../../reports/rf-demos/live-video-qpsk.md), [live-video-mp4-split-pc.md](../../reports/rf-demos/live-video-mp4-split-pc.md)  
**Package tarball:** `../../scripts/package-qpsk-live-video-host.sh`

## Bench split

Both `run-qpsk-live-video-rx.sh` and `run-qpsk-live-video-tx.sh` are cross-platform (Linux + macOS) and can run on two separate PCs in either role.

| Host | Role | Board URI |
|---|---|---|
| PC A (Linux or macOS) | **TX** | `ip:192.168.5.201` |
| PC B (macOS or Linux) | **RX** | `ip:192.168.5.200` |

Accepted RF defaults: 2.45 GHz, 2.048 Mbps QPSK (`4.096 MSPS` @ `sps=4`), 640×360 @ 8 fps, stateless per-frame PIL Lanczos JPEG encoder (`quality=82`, 4:4:4 chroma subsampling when `max-frame-bytes >= 16000`, ≤22 kB/frame),
TX atten 20 dB (slider adjustable), RX gain 35 dB (`--gain-mode manual|slow_attack` or live **Auto RF Gain (AGC)** toggle), CMA step `0.0006`, Costas `phase_bw 0.045`, IIO buffer 32768, credit 8192.

## Run order (two PCs: Linux + macOS)

### 1. RX host (macOS or Linux) — start RX first

```bash
# Optional on macOS radioconda/conda if python3 is not the GNU Radio Python:
# export PYTHON=/opt/homebrew/Caskroom/miniforge/base/envs/gnuradio/bin/python
./projects/ofdm-link/scripts/run-qpsk-live-video-rx.sh --rx-uri ip:192.168.5.200 --rx-gain 35

# Or enable AD9361 slow-attack hardware AGC:
./projects/ofdm-link/scripts/run-qpsk-live-video-rx.sh --rx-uri ip:192.168.5.200 --gain-mode slow_attack
```

Wait until the **Live Video Receiver B** window opens. On macOS, `run-qpsk-live-video-rx.sh` automatically leaves `QT_QPA_PLATFORM` unset (Cocoa). The RX display uses HiDPI-aware Lanczos scaling (`Fit to panel (HiDPI Lanczos)`) and subtle detail enhancement (`Crisp detail enhance`) enabled by default.

### 2. TX host (Linux or macOS) — stream video

Default source is `projects/samples/sample.mp4` (looped via `ffmpeg` Lanczos → JPEG). No camera required.

```bash
# from repo root (2.048 Mbps HQ defaults: Q=82, max 22 kB/frame)
./projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --tx-uri ip:192.168.5.201 --duration 30

# custom bitrate / quality / frame budget:
./projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 \
  --bit-rate 2048000 --jpeg-quality 82 --max-frame-bytes 22000

# explicit MP4:
./projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 \
  --video-file projects/samples/sample.mp4

# software test pattern instead:
./projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 --source-mode test

# camera (if /dev/video* / built-in camera exists):
./projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 --source-mode camera
```

When `--duration` finishes, TX stops RF transmission and **keeps the GUI window open** so you can inspect every stage or click **Start TX** again. Use `--auto-exit` if a script needs TX to quit when the timer ends. Both TX and RX stay open until stopped cleanly or closed.

Requires host `ffmpeg` for `--source-mode file`.

### Phone camera / TCP JPEG input

The standalone Android app in [`../../android/live-video`](../../android/live-video) captures camera frames, modulates QPSK + RRC, and drives the PlutoSky TX board directly over USB-C OTG (`IIOUSBD`) or IP/Wi-Fi (`:30431`) with no host TX PC required (using the 796-byte `WireProtocol.kt` RF format).

For host-side `--source-mode net` (which listens for length-prefixed JPEGs over TCP), the receiver defaults to loopback (`127.0.0.1:4701`) for safety. To accept frames from another host or phone on the bench network, bind to a specific interface and/or require a shared token:

```bash
python3 projects/ofdm-link/rf-demos/qpsk-live-video/TX/video_tx.py \
  --source-mode net --listen-port 4701 \
  --android-bind 192.168.5.10 --android-token my-secret
```

- `--android-bind` (env `VIDEO_NET_BIND`, default `127.0.0.1`): bind address for the TCP listener; pass `0.0.0.0` only if you explicitly want all interfaces.
- `--android-token` (env `VIDEO_NET_TOKEN`, default empty): when set, the client must send the exact UTF-8 token bytes at the start of the TCP connection before `[4-byte big-endian uint32 length][JPEG bytes]` frames.

## One-host / Hyprland

```bash
projects/ofdm-link/scripts/run-qpsk-live-video-ws9.sh
```

That starts RX then TX on workspace 9 (both boards on one Linux PC).

## Per-frame latency measurement

Both `video_tx.py` and `video_rx.py` accept `--metrics-log` (and record both `mono` and UTC `wall` timestamps per frame without modifying the RF packet format):

```bash
# On RX host (start first)
projects/ofdm-link/scripts/run-qpsk-live-video-rx.sh --metrics-log /tmp/rx-metrics.jsonl

# On TX host
projects/ofdm-link/scripts/run-qpsk-live-video-tx.sh --duration 30 --metrics-log /tmp/tx-metrics.jsonl
```

Copy the RX log to the analysis host (if TX and RX ran on two separate PCs) and analyze:

```bash
# Single PC (shared monotonic clock)
python3 projects/ofdm-link/rf-demos/qpsk-live-video/analyze_benchmark.py \
  --tx-log /tmp/tx-metrics.jsonl --rx-log /tmp/rx-metrics.jsonl \
  --clock mono --per-frame-csv /tmp/per-frame-latency.csv

# Two separate distant PCs (ensure both hosts are NTP/Chrony-synced; optionally pass --clock-offset-ms)
python3 projects/ofdm-link/rf-demos/qpsk-live-video/analyze_benchmark.py \
  --tx-log /tmp/tx-metrics.jsonl --rx-log /tmp/rx-metrics.jsonl \
  --clock wall --per-frame-csv /tmp/per-frame-latency.csv
```

## Multi-stage GUI inspector

Both `Live Video Transmitter A` (`TX/video_tx.py`) and `Live Video Receiver B` (`RX/video_rx.py`) include interactive **Start / Stop** buttons, a clickable top pipeline ribbon, and stage-by-stage detail tabs (using `stage_monitor.py`):

- **Interactive Start/Stop & post-run inspection:**
  - When TX finishes its `--duration` countdown, it prints `[VIDEO TX] stream duration reached`, stops RF transmission, freezes the final preview, plots, and stage metrics, and **keeps the GUI window open** so you can inspect every tab or click **Start TX** again (adjusting **Duration (s)** between `0` continuous and timed runs). Pass `--auto-exit` if you want TX to close automatically for scripted runs.
  - RX likewise provides **Start RX** / **Stop RX** controls, recreating a clean `gr-iio` flowgraph on every restart while keeping all plots and stage metrics visible when stopped. Both support `--no-autostart` to launch idle.

- **TX (`Live Video Transmitter A`) tabs:**
  - `Live source & overview`: video source/JPEG preview + live summary cards for Stages A–E and a live `TX Attenuation (dB)` slider.
  - `Stage B & C: JPEG & 796B framing`: JPEG compression budget, 796-byte wire packet anatomy (`SYNC 8B | HDR 16B | PAYLOAD 768B | CRC32 4B`), queue/credit headroom, and video vs. idle packet duty cycle.
  - `Stage D: TX QPSK + RRC baseband`: live baseband spectrum, time-domain I/Q envelope, RRC constellation, and RMS/peak/PAPR metrics.
  - `Stage E: PlutoSky FPGA & AD9361 TX`: live AD9361 sysfs + `dfe_rf` `@0x43C00000` CSR telemetry and control buttons (disable via `--no-fpga-telemetry`).
- **RX (`Live Video Receiver B`) tabs:**
  - `Live video & overview`: live HiDPI Lanczos + detail-enhanced JPEG display (`Fit to panel (HiDPI Lanczos)`, `Crisp detail enhance`), **Auto RF Gain (AGC)** toggle (`manual` vs `slow_attack`), health summary cards for Stage E/F1 (ADC peak/clip), F4 (EVM/SNR), G1 (deframer SYNC/CRC), and G2/G3 (delivery %/FPS).
  - `Stage F1-F4: RX PHY constellations`: 4 constellation sinks (`F1: Raw AD9361 I/Q`, `F2: PFB Clock Sync`, `F3: CMA Linear Equalizer`, `F4: Costas Loop`) plus live EVM %, estimated SNR, and RMS phase error.
  - `Stage F1: RF spectrum & time domain`: I/Q time/frequency sinks plus 12-bit ADC headroom/clipping bar.
  - `Stage F5-G2: Symbols, deframer & reassembler`: QPSK symbol distribution (`00/01/10/11`), `WirePacketAnatomyWidget`, `BitDeframer` bit phase/CRC counters, active frame fragment tile grid (`FramePartsGrid`), and recent 15-frame log table.
  - `Stage E: PlutoSky FPGA & AD9361 RX`: live AD9361 sysfs + optional `dfe_rf` CSR telemetry (disable via `--no-fpga-telemetry`, set initial gain via `--rx-gain` or `--gain-mode slow_attack`).
