# Two-Board Hybrid FPGA+Host IEEE 802.11a OFDM OTA Link (`ofdm_phy` v3.2)

**Date:** 2026-12-04 · **Status:** done · **Workstream:** D / RF Application + `ofdm_phy` v3.2

## Goal

Demonstrate a complete, live over-the-air (OTA) two-board IEEE 802.11a/g OFDM link between two PlutoSky 7020 boards (`192.168.5.200` TX -> `192.168.5.201` RX) using the `ofdm_phy` v3.2 FPGA user slot (`VERSION = 0x00030002` @ `0x43C00000`) for hardware packet synchronization, CFO derotation, packet-gated DMA capture, and 4-word `0x07A5` frame tagging, paired with a C99 + NumPy host PHY supporting all 8 IEEE 802.11a rates (`6..54` Mbps), chunked file transfer, and HD 720p MJPEG live video streaming.

## Hardware Bring-Up & Bitstream Verification

- `192.168.5.200` (TX): confirmed `MAGIC_ID = 0x44464531`, `VERSION = 0x00030002` (`ofdm_phy` v3.2).
- `192.168.5.201` (RX): loaded `output/fpga-platform/plutosky_7020-ofdm_phy/release/system_top.bit.bin` via `projects/fpga-platform/scripts/load-bypass-fpga.sh`.
- Verified `.201` with `python3 projects/fpga-platform/tests/hw/tc-hw-ofdm-phy.py --board-ip 192.168.5.201`:
  - `passed: true` (`20 MSPS` digital loopback: `idle_gate_check.out_smp_cnt = 0` over `46,015,453` samples; `dot11a_24mbps` `service_ok=true`, `fcs_ok=true`, `payload_match=true`, `gate_duty_ratio = 0.0261`; `wifi6_he_rlsig.he_cnt = 976`).

## Architecture & Implemented Files

- `projects/ofdm-link/rf-demos/ofdm-ota/ofdm_codec_c.c` — Zero-dependency C99 inner PHY & FEC library auto-compiled (`gcc -O3 -march=native -std=c99 -shared -fPIC`) into `.cache/ofdm_codec_c.so`:
  - 64-pt radix-2 DIT FFT, LTF channel estimation, and 4-pilot CPE + linear phase-slope tracking.
  - Scrambler / self-synchronizing descrambler (`x^7 + x^4 + 1`), K=7 (`0155`/`0117`) encoder, `R=1/2, 2/3, 3/4` puncturer/depuncturer, IEEE interleaver/deinterleaver.
  - CSI-weighted max-log soft-LLR demapper (BPSK, QPSK, 16-QAM, 64-QAM), AVX2-accelerated 64-state soft Viterbi decoder, reflected IEEE CRC-32 FCS, and GF(256) Cauchy MDS erasure FEC (`ofdm_gf256_encode` / `ofdm_gf256_decode`).
- `projects/ofdm-link/rf-demos/ofdm-ota/ofdm_phy_host.py` — NumPy/ctypes PHY covering all 8 IEEE 802.11a rates (`6, 9, 12, 18, 24, 36, 48, 54` Mbps) and AD9361 `[15:4]` DAC int16 packing (`+-1400 << 4 = +-22400`).
- `projects/ofdm-link/rf-demos/ofdm-ota/iio_burst_link.py` — Direct `ctypes` driver against `libiio.so`:
  - `cf-ad9361-dds-core-lpc` (TX `.200`) and `cf-ad9361-lpc` (RX `.201`), ch0 `voltage0` + `voltage1` only (`4 B/sample`).
  - Configures `ad9361-phy` channel attributes (`filter_fir_en=0`, `sampling_frequency`, `rf_bandwidth`, LO `2.45 GHz`, `tx_atten=10 dB`, `rx_gain=35 dB` manual).
  - Configures RX CSR `CTRL=0x00000084`, `OFDM_FRAME_CFG`, `OFDM_CTRL=0x00000017` (`mon|gate|cfo_comp|tag`), parses `0x07A5` 4-word HW tags across DMA buffer boundaries, and emits lightweight flush/keepalive beacons so `OFDM_GATE_EN=1` flushes `iio_buffer_refill` immediately at EOF/idle.
- `projects/ofdm-link/rf-demos/ofdm-ota/ofdm_file_transfer.py` — `OFTA` chunked file transfer (`1200B` PSDU) with carousel retransmission and full 32-byte SHA-256 verification.
- `projects/ofdm-link/rf-demos/ofdm-ota/ofdm_live_video.py` — `OVID` 1280x720 MJPEG (`Q=80`, `sample.mp4` via `ffmpeg`) over 18/24 Mbps OFDM with GF(256) MDS erasure FEC, decoupled RX I/O thread, `--headless` JSON+PNG capture, and PyQt5 GUI (live 720p view + constellation scatter + telemetry).
- `projects/ofdm-link/scripts/run-ofdm-ota-demo.sh`, `run-ofdm-ota-file-transfer.sh`, `run-ofdm-ota-live-video-rx.sh`, `run-ofdm-ota-live-video-tx.sh` — CLI/GUI launchers.

## Measured Results

### 1. Host PHY 8-Rate Verification & Decode Latency (`ofdm_phy_host.py`)

Tested on 1200B frames (2-tap multipath + +25 kHz CFO + timing slope + AWGN, and `int16` gated RX benchmark):

- C99 gated `int16` frame decode (`1200B`): `9..54` Mbps decode in **`0.199 - 0.274 ms`** (`18 Mbps: 0.201 ms`, `24 Mbps: 0.252 ms`, `36 Mbps: 0.216 ms`, `54 Mbps: 0.199 ms`, all `< 0.3 ms`).
- All 8 rates (`6, 9, 12, 18, 24, 36, 48, 54` Mbps) pass `service_ok=True, fcs_ok=True` and cross-validate against `projects/ofdm-link/sim/refdec/phy_blocks.py` and `tc-hw-ofdm-phy.py`.

### 2. Multi-Rate Live OTA Benchmark (`2.45 GHz`, `10 MSPS`, `tx_atten=10 dB`, `rx_gain=35 dB`)

From `projects/ofdm-link/results/ofdm-ota/multirate-benchmark.json` (20 burst frames/rate, `1196B` payload / `1200B` PSDU):

| Rate (Mbps) | RX OK / TX | Bad FCS | PER | Mean EVM | HW CFO (Hz) | Gate Duty Ratio | Mean Decode (ms) |
|---|---|---|---|---|---|---|---|
| 6 | 18 / 20 | 1 | 0.10 | 10.95% (-19.21 dB) | -724.8 | 0.02293 | 1.443 |
| 12 | 16 / 20 | 3 | 0.20 | 18.36% (-14.72 dB) | +2479.6 | 0.01284 | 1.034 |
| 18 | 14 / 20 | 5 | 0.30 | 9.18% (-20.75 dB) | -648.5 | 0.00944 | 0.744 |
| 24 | 10 / 20 | 9 | 0.50 | 7.54% (-22.45 dB) | -381.5 | 0.00720 | 1.131 |
| 36 | 10 / 20 | 10 | 0.50 | 7.27% (-22.77 dB) | -257.5 | 0.00546 | 0.972 |

Note on `2.45 GHz` RF environment: idle spectrum checks on `.201` measured ambient 2.4 GHz Wi-Fi traffic at `2.450 GHz` (`med_p99 = 217.3` LSB, `max = 723.4` LSB, `stf_cnt = 2977`), compared to `2.495 GHz` (`med_p99 = 20.6` LSB, `0.01%` PER). All `gate_duty_ratio` values stayed `< 0.023` (`<< 0.25` target).

### 3. Live OTA File Transfer (`2.45 GHz`, `10 MSPS`, `24 Mbps`)

From `projects/ofdm-link/results/ofdm-ota/file-transfer-metrics.json` (plus 3/3 back-to-back stress runs immediately after `--benchmark`):

- Payload size: **`262,144 bytes`** (256 KiB, `224` chunks of `1172B` / `1200B` PSDU)
- Rounds used: `8` (carousel repeat with tail-chunk 2x diversity + flush beacons)
- Elapsed time: **`5.07 s`** (**`413.6 kbps`** goodput)
- Mean EVM: **`9.25% (-20.68 dB)`**, Mean CFO: **`-415.2 Hz`**, Gate duty ratio: **`0.07670`**
- SHA-256 verification: **`sha256_match = true`** (`0dc47696e6e1f98cf4cc4a0fe6d3cda5ae8eaace58fe5c20636adb8d0f8a44a5`)
- Back-to-back stress test (`--benchmark --frames 5` followed immediately by `ofdm_file_transfer.py` x3): **3/3 PASS** (`sha256_match = true`, `rounds_used = 7, 9, 6`, `elapsed = 4.409 s, 5.669 s, 3.770 s`, `gate_duty_ratio = 0.08597, 0.07341, 0.09034`).

### 4. Live 720p MJPEG Video Streaming (`1280x720`, `Q=80`, `24 Mbps` 16-QAM)

- **Default clean ISM streaming configuration (`20 MSPS`, `2.495 GHz`, `24 Mbps` 16-QAM, `fps=13.5`, `fec_ratio=0.16`)** (`projects/ofdm-link/results/ofdm-ota/live-video-720p-metrics.json`, 15.02 s headless):
  - TX: `202` frames (**`13.45 fps`** avg, `13.50 fps` inst)
  - RX decoded: **`202 / 202` frames (`13.45 fps >= 12 fps`, `0` dropped, `0` CRC errors, `PER = 0.0001`, `1` GF(256) FEC recovery)**
  - Mean EVM: **`10.30% (-19.75 dB)`**, Mean decode: **`0.477 ms`**, Goodput: **`4.398 Mbps`**
  - Gate duty ratio: **`0.20030` (`< 0.25`)**, Decoded PNG: `projects/ofdm-link/results/ofdm-ota/live-video-720p-frame.png` (`1280x720`).
- **Co-channel `2.45 GHz` reference (`10 MSPS`, `24 Mbps`, `fec_ratio=0.52`, 15.02 s headless)**:
  - TX `198` frames (`13.18 fps`), RX decoded `148` frames (`9.85 fps` avg / `13.30 fps` inst, `0` CRC errors, `1,250` GF(256) chunk recoveries under `PER = 0.2239` ambient Wi-Fi interference), `goodput = 3.227 Mbps`.
- **PyQt5 GUI**: verified launching (`QT_QPA_PLATFORM=offscreen`) with clean shutdown and CSR restore (`CTRL=0x00000083`, `OFDM_CTRL=0x00000001` confirmed on both `.200` and `.201`).
