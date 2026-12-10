# ofdm-link Examples Runbook

Task-oriented guide to running every active RF transfer app (split into TX and RX), single-script standalone demo/simulation, and legacy loopback check under `projects/ofdm-link/`.

Most examples can be launched directly via [`./ofdm-link`](ofdm-link) or `make` from `projects/ofdm-link/`.

---

## Quick Index

| Example | Hardware | Command | Expected Output |
|---|---|---|---|
| **Environment & Board Check** | Optional | `./ofdm-link doctor` | All required host deps `[OK]` + IIO `fw_version` |
| **QPSK File Transfer (Split TX/RX)** | 2× PlutoSky (`v0.38`) | `./ofdm-link qpsk-file-rx` then `qpsk-file-tx` | Qt `receive done done` + `crc_ok: true` |
| **QPSK Live Video (Split TX/RX)** | 2× PlutoSky (`v0.38`) | `./ofdm-link qpsk-video-rx` then `qpsk-video-tx` | ~8 fps @ 640×360 JPEG, ~162 ms median latency |
| **802.11a OFDM OTA File Transfer (Split TX/RX)** | 2× PlutoSky (`ofdm_phy`+) | `./ofdm-link ofdm-file-rx` then `ofdm-file-tx` | >=256 KB SHA-256 verified file transfer |
| **802.11a OFDM 720p MJPEG (Split TX/RX)** | 2× PlutoSky (`ofdm_phy`+) | `./ofdm-link ofdm-video-rx` then `ofdm-video-tx` | 720p MJPEG + constellations (or `--headless`) |
| **1 km Long-Range OFDM Video (Split TX/RX)** | 2× PlutoSky (`ofdm_trx_siso` + `ofdm_rx_mimo`) | `./ofdm-link ofdm-lr-video-rx` then `ofdm-lr-video-tx` | 720p H.264/H.265 + GF(256) + `S1..S8` / `C1..C4` / I-Q GUI |
| **Multi-Rate OFDM OTA Benchmark** | 2× PlutoSky (`ofdm_phy`+) | `./ofdm-link ofdm-bench` | Standalone 6..36 Mbps OTA PER/EVM report (`iio_burst_link.py`) |
| **Basic Waveforms (OOK/AM/FM/FSK)** | 2× PlutoSky (or `--generate-only`) | `./ofdm-link waveform basic` | Standalone (`waveform_lab.py`): text/audio, WAVs, spectrograms |
| **2-FSK Parameter Sweep** | 2× PlutoSky (or `--generate-only`) | `./ofdm-link waveform fsk-sweep` | Standalone (`waveform_lab.py`): bitrate/deviation sweep plot + JSON |
| **PSK/QAM Burst Benchmark** | 2× PlutoSky (or `--generate-only`) | `./ofdm-link waveform mod-bench` | Standalone (`waveform_lab.py`): BPSK/QPSK/8-PSK/16-QAM BER, EVM |
| **Time-Scaled 802.11a OFDM (RF)** | 2× PlutoSky (or `--generate-only`) | `./ofdm-link waveform ofdm` | Standalone (`waveform_lab.py`): 94/94 bytes decoded via Octave |
| **Octave 802.11a/g PHY** | Host only | `./ofdm-link sim` / `./ofdm-link sim e2e` | `== 12/12 gates passed ==` / byte-identical `rximg.png` |
| **Python Golden Decoder (`refdec`)** | Host only (+ `openofdm`) | `./ofdm-link refdec` (`signal`) | `all 7 captures passed` (`validate_frames.py`) |
| **Legacy C99 `IMG1` / `VID1`** | Host loopback | `./ofdm-link app test-img` / `test-vid` | Byte-identical TCP image & verified UDP video frames |

---

## Prerequisites & Bench Setup

### 1. Configure `bench.env` (optional)

```bash
cd projects/ofdm-link
cp bench.env.example bench.env
```

Default bench settings (exported by `scripts/lib/bench-env.sh`; verify with `./ofdm-link config`):
- **TX board:** `TX_URI=ip:192.168.5.201` (`TX_IP=192.168.5.201`)
- **RX board:** `RX_URI=ip:192.168.5.200` (`RX_IP=192.168.5.200`)
- **RF defaults:** `2.45 GHz`, TX attenuation `10 dB`, RX manual gain `35 dB`, antennas connected on `TX1` / `RX1`.

Explicit environment variables (`TX_URI=... ./ofdm-link ...`) and CLI flags override `bench.env`.

### 2. Verify host dependencies and boards

```bash
./ofdm-link doctor             # checks host deps + probes TX_URI and RX_URI
./ofdm-link doctor --offline   # host-only check
```

> **Note:** Runtime board IPs (`192.168.5.200` / `.201`) are **not persistent** across power cycles. If a board reboots without its IP, restore it over its serial console using `/dev/serial/by-path/` (both boards share the same Digilent USB serial string, so avoid `/dev/ttyUSB*`):
> ```sh
> ip addr add 192.168.5.200/24 dev eth0   # RX; use .201 on TX
> ```

---

## 1. Over-the-Air RF Demos (2× PlutoSky `v0.38` + GNU Radio)

### 1.1 QPSK File Transfer (`rf-demos/qpsk-file-transfer/`, Split TX / RX)

Transfers any binary file over QPSK with 3× frame repetition, per-frame CRC-32 (protocol v2), and whole-file CRC-32 verification. Always start RX first:

```bash
# Terminal 1 (RX host):
./ofdm-link qpsk-file-rx --rx-uri ip:192.168.5.200 --out received.jpg

# Terminal 2 (TX host):
./ofdm-link qpsk-file-tx --tx-uri ip:192.168.5.201 --file sample.jpg
```

Wait for the Qt alert `receive done done` (or `"event": "complete"` and `"crc_ok": true` in `rf-demos/qpsk-file-transfer/RX/received.jpg.status.jsonl`), stop TX first (`Ctrl+C`), then verify:

```bash
sha256sum rf-demos/qpsk-file-transfer/TX/sample.jpg rf-demos/qpsk-file-transfer/RX/received.jpg
```

See [`rf-demos/qpsk-file-transfer/README.md`](rf-demos/qpsk-file-transfer/README.md) for environment knobs (`AUTO_TX_DELAY`, `AUTO_TX_STOP`, `QT_QPA_PLATFORM`).

---

### 1.2 QPSK Live JPEG Video (`rf-demos/qpsk-live-video/`)

Streams 640×360 @ 8 fps Motion JPEG over `1.024 Mbps` differential QPSK (`614 kHz` RF BW @ `2.45 GHz`, max frame `10 kB`, IIO buffer `32768`, credit `4096`).

**Split PC (Mac RX + Linux TX — always start RX first):**

```bash
# 1. RX host (Mac or Linux) — wait for the video window:
./ofdm-link qpsk-video-rx --rx-uri ip:192.168.5.200

# 2. TX host (Linux) — streams projects/samples/sample.mp4 for 30 s (requires ffmpeg):
./ofdm-link qpsk-video-tx --duration 30
# Or use the software test pattern (no ffmpeg needed), USB camera, or Android TCP feed:
./ofdm-link qpsk-video-tx --duration 30 --source-mode test
./ofdm-link qpsk-video-tx --duration 30 --source-mode camera
./ofdm-link qpsk-video-tx --duration 30 --source-mode net --android-bind 127.0.0.1 --listen-port 4701
```

Operator details: [`rf-demos/qpsk-live-video/live-video-streaming-demo.md`](rf-demos/qpsk-live-video/live-video-streaming-demo.md) and [`rf-demos/qpsk-live-video/live-video-datapath.md`](rf-demos/qpsk-live-video/live-video-datapath.md).

---

### 1.3 Standalone Waveform-Lab RF Tool (`rf-demos/waveform-lab/waveform_lab.py`)

```bash
# 1. OOK/CW Morse ('OFDM LINK'), AM audio, NBFM audio, 2-FSK telemetry
./ofdm-link waveform basic

# 2. 2-FSK bitrate / deviation sweep
./ofdm-link waveform fsk-sweep

# 3. Coherent BPSK / QPSK / 8-PSK / 16-QAM burst benchmark
./ofdm-link waveform mod-bench

# 4. Time-scaled 802.11a OFDM over RF (uses Flatpak Octave for TX/RX)
./ofdm-link waveform ofdm
```

Pass `--generate-only` to `basic`, `mod-bench`, or `ofdm` to run offline synthesis without RF hardware. Raw IQ utilities:

```bash
./ofdm-link waveform tx-iq <waveform.cf32> --freq 2.45e9 --sample-rate 1024000
./ofdm-link waveform rx-iq <capture.cf32> --num-samples 2097152 --freq 2.45e9 --sample-rate 1024000
./ofdm-link waveform capture --waveform <in.cf32> --capture <out.cf32> --name demo --seconds 2.0
```

Outputs land under `results/waveform-lab-2026-11-27/` (`.cf32` captures are gitignored).

---

### 1.4 802.11a OFDM OTA Link (`rf-demos/ofdm-ota/`, Split TX / RX + Standalone Benchmark)

Requires `ofdm_phy` / `ofdm_trx_siso` / `ofdm_rx_mimo` loaded on the PlutoSky boards (`.201` TX -> `.200` RX, per `scripts/lib/bench-env.sh`). Start RX first for every file/video transfer:

```bash
# Standalone multi-rate 6..36 Mbps OFDM benchmark (single script iio_burst_link.py):
./ofdm-link ofdm-bench

# Split >=256 KB OTA file transfer with SHA-256 verification:
./ofdm-link ofdm-file-rx
./ofdm-link ofdm-file-tx --file ../../projects/samples/sample.mp4

# Split 720p MJPEG live video (GUI by default; pass --headless for CLI benchmark):
./ofdm-link ofdm-video-rx
./ofdm-link ofdm-video-tx

# Split 1 km narrowband H.264/H.265 1x2 MRC live video (.201 ofdm_trx_siso -> .200 ofdm_rx_mimo):
./ofdm-link ofdm-lr-video-rx --sample-rate 5000000
./ofdm-link ofdm-lr-video-tx --codec h264 --sample-rate 5000000 --tx-atten 35
```

See [`rf-demos/ofdm-ota/README.md`](rf-demos/ofdm-ota/README.md), [`reports/rf-demos/ofdm-ota-2board.md`](reports/rf-demos/ofdm-ota-2board.md), [`reports/rf-demos/long-range-video-1km.md`](reports/rf-demos/long-range-video-1km.md), and the 9-episode illustrated course at [`docs/em-to-antenna-and-ofdm-datapath.md`](docs/em-to-antenna-and-ofdm-datapath.md).

---

## 2. Host-Only Simulation & Validation (No Hardware Needed)

### 2.1 Octave 802.11a/g PHY (`sim/octave/`)

```bash
./ofdm-link sim            # primary regression: expect "== 12/12 gates passed =="
./ofdm-link sim tx         # TX preamble/occupancy checks vs results/ref_*_openofdm.csv
./ofdm-link sim e2e        # end-to-end PNG over CFO + multipath + AWGN -> sim/octave/rximg.png
./ofdm-link sim all        # run all test_*.m + plot_evidence.m with pass/fail summary (non-zero on any failure)
./ofdm-link sim gui        # open interactive Octave GUI in sim/octave/
```

Details and MATLAB API notes: [`sim/octave/README.md`](sim/octave/README.md).

### 2.2 Python Reference Decoder (`sim/refdec/`)

First ensure the pinned `openofdm` golden captures are synced (from repo root):

```bash
python3 scripts/sync-repos.py thirdparty/open-sdr/openofdm
```

Then run the validator (expects **7/7** conducted captures to pass `service_ok`, `fcs_ok`, `rate_match`):

```bash
./ofdm-link refdec         # full frame + FCS check (7/7)
./ofdm-link refdec signal  # SIGNAL-field / CFO check
```

---

## 3. Legacy / Reference (`legacy/`)

Openwifi on these PlutoSky 7020 (`clg400`) boards is **blocked** (`legacy/README.md`). The standalone C99 `IMG1` and `VID1` IP transfer apps under `legacy/app/` remain host-verified over `127.0.0.1` loopback:

```bash
./ofdm-link app build      # compile imgtx, imgrx, vidtx, vidrx
./ofdm-link app test-img   # localhost TCP IMG1 transfer + cmp verification (ephemeral port)
./ofdm-link app test-vid   # localhost UDP VID1 transfer + deterministic pattern check (ephemeral port)
make test-unit             # offline unit tests (QPSK file/video, OVID+GF256, bench-env, C99, sdcard)
```
