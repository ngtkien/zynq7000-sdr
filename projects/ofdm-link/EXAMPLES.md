# Project Examples Runbook

Complete guide to running every example in `projects/ofdm-link/` (over-the-air two-board RF demos, host-only PHY simulations/decoders, and standalone network transfer apps), plus cross-links to the other workspace subprojects.

---

## Quick Index

| Example | Hardware Required | Entrypoint | Expected Output |
|---|---|---|---|
| **QPSK Image / File Transfer (RF)** | 2x PlutoSky 7020 (`v0.38`) | [gnuradio/file-transfer/](gnuradio/file-transfer/TX/r2_two_pc_tx.py) | Byte-identical received file (`crc_ok: true`, matching `sha256sum`) |
| **QPSK Live Video Streaming (RF)** | 2x PlutoSky 7020 (`v0.38`) | [docs/live-video-streaming-demo.md](docs/live-video-streaming-demo.md) | ~8 fps @ 640x360 JPEG video, ~162 ms median latency |
| **Live Video Benchmark Harness** | 2x PlutoSky 7020 (`v0.38`) | [run_video_experiment.py](gnuradio/live-video/run_video_experiment.py) | JSONL metrics + summary JSON + sampled JPEG frames |
| **Basic Waveform Demos (OOK, AM, NBFM, 2-FSK)** | 2x PlutoSky 7020 (or `--generate-only`) | [run_basic_waveform_demos.py](gnuradio/waveform-lab/run_basic_waveform_demos.py) | Decoded text/audio, WAVs, spectrograms, JSON summary |
| **2-FSK Parameter Sweep** | 2x PlutoSky 7020 (`v0.38`) | [run_fsk_parameter_sweep.py](gnuradio/waveform-lab/run_fsk_parameter_sweep.py) | Bitrate/deviation sweep plot + JSON summary |
| **PSK/QAM Burst Benchmark** | 2x PlutoSky 7020 (or `--generate-only`) | [run_modulation_benchmark.py](gnuradio/waveform-lab/run_modulation_benchmark.py) | BPSK/QPSK/8-PSK/16-QAM BER, EVM, constellations |
| **Time-Scaled 802.11a OFDM (RF)** | 2x PlutoSky 7020 (or `--generate-only`) | [run_ofdm_demo.py](gnuradio/waveform-lab/run_ofdm_demo.py) | 94/94 payload bytes decoded over RF via Octave |
| **Raw IQ Playback / Capture** | 1-2x PlutoSky 7020 (`v0.38`) | [tx_iq_file.py](gnuradio/waveform-lab/tx_iq_file.py) / [rx_iq_capture.py](gnuradio/waveform-lab/rx_iq_capture.py) | `.cf32` complex64 baseband IQ file |
| **Octave 802.11a/g PHY & E2E Image Sim** | Host only | [octave/test_loopback.m](octave/test_loopback.m), [octave/test_e2e_image.m](octave/test_e2e_image.m) | `12/12 gates passed`; byte-identical `rximg.png` |
| **Python Golden-Capture Decoder (`refdec`)** | Host only (+ synced `openofdm`) | [refdec/validate_full.py](refdec/validate_full.py) | `all 7 captures passed` (`service_ok` + `fcs_ok`) |
| **`IMG1` TCP File/Image Transfer App** | Host loopback or IP link | [app/imgtx.c](app/imgtx.c) / [app/imgrx.c](app/imgrx.c) | Streamed file transfer with `sha256 OK` |
| **`VID1` UDP Video Transport App** | Host loopback or IP link | [app/vidtx.c](app/vidtx.c) / [app/vidrx.c](app/vidrx.c) | Reassembled `.rgb24` frames + pattern verification |

---

## Prerequisites & Two-Board Bench Setup

### Host tools

- **Python 3** with `numpy`, `scipy`, `matplotlib`
- **GNU Radio 3.10+** with `gr-iio` (FMCOMMS/Pluto blocks) and `PyQt5` (for the RF flowgraphs)
- **`libiio` CLI** (`iio_info`)
- **Flatpak GNU Octave** (`flatpak run org.octave.Octave`) for Octave PHY models and `run_ofdm_demo.py`
- **`gcc` and `make`** for the standalone C99 apps under `app/`

### Two-PlutoSky bench defaults

Both boards run vendor firmware **`v0.38`**:

- **TX board (this Linux PC):** `ip:192.168.5.201`
- **RX board (Mac):** `ip:192.168.5.200`
- **Accepted RF defaults:** center frequency `2.45 GHz`, TX attenuation `10.0 dB`, RX manual gain `35 dB`, antennas (or coax + attenuators) connected.

Verify both boards before starting any RF example:

```bash
iio_info -u ip:192.168.5.201 | grep -E "fw_version|ad9361-phy"   # TX
iio_info -u ip:192.168.5.200 | grep -E "fw_version|ad9361-phy"   # RX
```

> **Note:** Runtime IP addresses (`192.168.5.200` / `192.168.5.201`) are **not persistent** across power cycles. If a board reboots without its bench IP, restore it over its serial console using `/dev/serial/by-path/` (avoid `/dev/ttyUSB*` since both boards share the same USB serial string):
> ```sh
> ip addr add 192.168.5.200/24 dev eth0   # RX; use .201 on the TX board
> ```
> Always stop the **TX** process first when a demo completes to end RF transmission cleanly.

---

## 1. Two-PlutoSky Over-the-Air RF Examples (Vendor Firmware + GNU Radio)

### 1.1 Image / File Transfer (QPSK)

Working directory: [gnuradio/file-transfer/](gnuradio/file-transfer/TX/r2_two_pc_tx.py) (report: [M-D0-gnuradio-file-transfer.md](reports/M-D0-gnuradio-file-transfer.md)).

The flowgraphs transfer any binary file (`.jpg`, `.png`, `.mp4`, etc.) over QPSK with 3x frame repetition and CRC-32 verification:

- TX reads `self.file_name` from [TX/r2_two_pc_tx.py](gnuradio/file-transfer/TX/r2_two_pc_tx.py#L80) (default `'sample.mp4'` inside `TX/`).
- RX writes `self.output_file_name` from [RX/r2_two_pc_rx_.py](gnuradio/file-transfer/RX/r2_two_pc_rx_.py#L87) (default `'received.mp4'` inside `RX/`).

**Step 1 — Stage your image:**
Either overwrite `TX/sample.mp4` for a zero-edit test (and rename `RX/received.mp4` afterward), or copy your image into `TX/` (e.g. `photo.jpg`) and update `file_name` in `TX/r2_two_pc_tx.py` and `output_file_name` in `RX/r2_two_pc_rx_.py`.

**Step 2 — Start RX first (Terminal 1):**

```bash
cd projects/ofdm-link/gnuradio/file-transfer/RX
python3 r2_two_pc_rx_.py
```

**Step 3 — Start TX (Terminal 2):**

```bash
cd projects/ofdm-link/gnuradio/file-transfer/TX
AUTO_TX_DELAY=12 python3 r2_two_pc_tx.py
```

- For headless runs without a desktop session, prepend `QT_QPA_PLATFORM=offscreen` to both commands.
- During the first `12` seconds (`AUTO_TX_DELAY`), TX sends training frames so RX locks carrier and symbol timing, then prints `[QPSK TX] auto-starting file transfer`. Set `AUTO_TX_DELAY=0` to trigger transmission manually from the TX GUI button.

**Step 4 — Watch completion and verify integrity:**

```bash
tail -f projects/ofdm-link/gnuradio/file-transfer/RX/received.mp4.status.jsonl
```

Wait for `"event": "complete"` and `"crc_ok": true`, stop TX (`Ctrl+C`) then RX, and compare hashes:

```bash
sha256sum projects/ofdm-link/gnuradio/file-transfer/TX/<sent_file> \
          projects/ofdm-link/gnuradio/file-transfer/RX/<received_file>
```

---

### 1.2 Live Video Streaming (QPSK + JPEG)

Working directory: [gnuradio/live-video/](gnuradio/live-video/).  
**Operator guide:** [docs/live-video-streaming-demo.md](docs/live-video-streaming-demo.md) · **datapath:** [docs/live-video-datapath.md](docs/live-video-datapath.md) · short runbook: [live-video/README.md](gnuradio/live-video/README.md) · reports: [M-D1-GR](reports/M-D1-gnuradio-live-video.md), [M-D1b](reports/M-D1b-live-video-mp4-split-pc.md).

**Split bench:** Mac = RX `ip:192.168.5.200` (start first), this Linux PC = TX `ip:192.168.5.201` (≥30 s).

```bash
# Mac RX first — wait until the video window is up
cd projects/ofdm-link/gnuradio/live-video/RX
python3 r2_camera_only_rx.py --rx-uri ip:192.168.5.200

# Linux TX — loop projects/samples/sample.mp4 for 30 seconds (needs ffmpeg)
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30 --video-file projects/samples/sample.mp4
```


Accepted bench defaults: `1.024 Mbps` QPSK, `640x360` @ `8 fps`, JPEG quality `65`, max frame `10,000` bytes, IIO buffer `32,768` samples, credit `4,096` bytes, `2.45 GHz`. TX stops after `--duration` with alert **send video done done**.

**Automated timed benchmark + metrics analysis (one Linux host):**

```bash
python3 projects/ofdm-link/gnuradio/live-video/run_video_experiment.py bench-demo \
  --bit-rate 1024000 --video-fps 8 --max-frame-bytes 10000 \
  --iio-buffer-size 32768 --credit-bytes 4096 --duration 30

python3 projects/ofdm-link/gnuradio/live-video/analyze_video_metrics.py bench-demo
```

> **Note:** `run_video_experiment.py` writes outputs under `projects/ofdm-link/results/gnuradio-live-video-2026-11-27/` and patches `self.bit_rate` in `RX/r2_camera_only_rx.py` in place to match `--bit-rate`. Keep `--bit-rate 1024000` (the default tracked value) or restore the file afterward if your working tree should stay clean.

---

### 1.3 Waveform-Lab RF Campaign

Working directory: [gnuradio/waveform-lab/](gnuradio/waveform-lab/waveform_lab.py) (report: [waveform-lab-rf-demo-campaign.md](reports/waveform-lab-rf-demo-campaign.md)).

Run all commands from `projects/ofdm-link/gnuradio/waveform-lab/` (pass `--generate-only` where supported to run offline waveform synthesis without RF boards):

```bash
cd projects/ofdm-link/gnuradio/waveform-lab

# 1. OOK/CW Morse ('OFDM LINK'), AM audio, NBFM audio, and 2-FSK telemetry
python3 run_basic_waveform_demos.py

# 2. 2-FSK bitrate / deviation parameter sweep
python3 run_fsk_parameter_sweep.py

# 3. Coherent BPSK / QPSK / 8-PSK / 16-QAM burst benchmark
python3 run_modulation_benchmark.py

# 4. Time-scaled 802.11a-style OFDM over RF (uses Flatpak Octave for TX/RX)
python3 run_ofdm_demo.py
```

Standalone complex-baseband IQ utilities (useful for custom waveforms):

```bash
# Transmit an arbitrary .cf32 waveform on Board 1
python3 tx_iq_file.py <waveform.cf32> --tx-uri ip:192.168.5.200 --freq 2.45e9 --sample-rate 1024000

# Capture raw IQ samples on Board 2
python3 rx_iq_capture.py <capture.cf32> --num-samples 2097152 --rx-uri ip:192.168.5.201 --freq 2.45e9 --sample-rate 1024000

# Synchronized TX + RX capture helper
python3 run_waveform_capture.py --waveform <in.cf32> --capture <out.cf32> --name demo --seconds 2.0
```

Outputs are written under `projects/ofdm-link/results/waveform-lab-2026-11-27/` (large `.cf32` captures are gitignored).

---

## 2. Host-Only Simulation & Validation Examples (No Hardware Needed)

### 2.1 Octave 802.11a/g PHY & End-to-End Image Transfer

Working directory: [octave/](octave/ofdm_rx.m).

```bash
cd projects/ofdm-link/octave

# 12/12 core PHY regression gates (24/36/48/54 Mbps, CFO +/-20 kHz, 15 dB AWGN)
flatpak run org.octave.Octave --no-gui --quiet test_loopback.m

# TX self-checks, mapper roundtrip, Viterbi KAT, and multipath channel tests
flatpak run org.octave.Octave --no-gui --quiet test_ofdm_tx.m
flatpak run org.octave.Octave --no-gui --quiet test_mapper.m
flatpak run org.octave.Octave --no-gui --quiet test_viterbi.m
flatpak run org.octave.Octave --no-gui --quiet test_multipath.m

# End-to-end 558-byte PNG transfer over simulated CFO + multipath + AWGN
flatpak run org.octave.Octave --no-gui --quiet test_e2e_image.m
```

Expected result for `test_e2e_image.m`: 6/6 chunks decoded with `crc_ok=1` and `RESULT: PASS — rx 558 bytes, byte-identical=1` (writes `rximg.png`).

> **Note on golden-capture Octave scripts:** `test_11a_only.m`, `test_all_captures.m`, `test_final_proof.m`, `test_golden_final.m`, and `test_rates_matrix.m` still contain a hardcoded legacy `repos/open-sdr/openofdm/...` path on line 2. Update that path to `thirdparty/open-sdr/openofdm/testing_inputs/conducted/` after syncing `openofdm` before running them.

### 2.2 Independent Python Reference Decoder (`refdec`)

First make sure the pinned `openofdm` golden captures exist locally:

```bash
python3 scripts/sync-repos.py thirdparty/open-sdr/openofdm
```

Then run the full-frame validator (expects **7/7** conducted captures to pass with `service_ok=True`, `fcs_ok=True`, `rate_match=True`):

```bash
python3 projects/ofdm-link/refdec/validate_full.py \
  --input-dir thirdparty/open-sdr/openofdm/testing_inputs/conducted

# SIGNAL-field / rate decode check across the same captures
python3 projects/ofdm-link/refdec/validate_all.py \
  --input-dir thirdparty/open-sdr/openofdm/testing_inputs/conducted
```

---

## 3. Standalone C99 & Python Network Transfer Apps (`app/`)

Working directory: [app/](app/README.md). These tools run over any IP network (or `127.0.0.1` loopback for host testing) and are designed to be zero-dependency on embedded boards.

Build the C99 binaries:

```bash
make -C projects/ofdm-link/app
# Optional static cross-build for ARM Linux targets:
# make -C projects/ofdm-link/app static CROSS_COMPILE=arm-linux-gnueabihf-
```

### 3.1 `IMG1` TCP File / Image Transfer

```bash
# Terminal 1 — Receiver (C99)
./projects/ofdm-link/app/imgrx --port 5000 --outdir /tmp/imgrx-out --once

# Terminal 2 — Sender (C99)
./projects/ofdm-link/app/imgtx 127.0.0.1 --port 5000 projects/ofdm-link/octave/testimg.png
```

The Python reference pair speaks the exact same `IMG1` protocol and interoperates with the C binaries in either direction:

```bash
python3 projects/ofdm-link/app/imgrx.py --port 5000 --outdir /tmp/imgrx-out
python3 projects/ofdm-link/app/imgtx.py 127.0.0.1 projects/ofdm-link/octave/testimg.png --port 5000
```

### 3.2 `VID1` UDP Video Transport + Pattern Verification

```bash
# Terminal 1 — UDP receiver (writes completed .rgb24 frames)
./projects/ofdm-link/app/vidrx --port 5001 --outdir /tmp/vidrx-out --duration 10

# Terminal 2 — Deterministic moving-pattern UDP sender (supports --loss / --corrupt / --rate)
./projects/ofdm-link/app/vidtx 127.0.0.1 --port 5001 --fps 15 --width 320 --height 240 --frames 30
```

Verify any reassembled frame is byte-identical to the deterministic `VID1` test pattern:

```bash
python3 projects/ofdm-link/app/verify_vid_pattern.py \
  /tmp/vidrx-out/frame_00000000.rgb24 --frame-id 0 --width 320 --height 240
```

---

## 4. Other Workspace Examples & Blocked Paths

- **openwifi AP/STA bench link (`projects/ofdm-link/scripts/`):** [ap-setup.sh](scripts/ap-setup.sh), [sta-setup.sh](scripts/sta-setup.sh), and [bench-test.sh](scripts/bench-test.sh) (guide: [scripts/README.md](scripts/README.md)) are **blocked** on these PlutoSky 7020 (`clg400`) boards because the upstream `plutosky_r2` bitstream targets `clg484` (see [M-OS2-rootcause-clg400-vs-clg484.md](reports/M-OS2-rootcause-clg400-vs-clg484.md)).
- **Reusable Zynq + AD9361 FPGA platform:** Vivado 2026.1 batch build, packaging, and Tier-3 hardware bring-up scripts live in [projects/fpga-platform/README.md](../fpga-platform/README.md).
- **ZedBoard + AD-FMCOMMS3 course labs & I/Q streaming:** See [docs/course/README.md](../../docs/course/README.md), [docs/datapath-and-iq-streaming.md](../../docs/datapath-and-iq-streaming.md), and [projects/openwifi-zed/README.md](../openwifi-zed/README.md).
