# M-D1 — GNU Radio live video over two PlutoSky boards

**Date:** 2026-11-27 · **Status:** done, vendor-demo equivalent · **Workstream:** D/application

## Goal

Demonstrate live video over the real two-board RF link using the vendor-firmware GNU Radio path after the openwifi pivot, with measurable frame rate and latency.

This is not an 802.11/openwifi transport test and does not close the original openwifi-specific M-D1 gate. It is the vendor-demo QPSK/JPEG video link running on the proven vendor FPGA/firmware. Because the host has no camera device (`/dev/video*` absent), the user explicitly chose to close this bench demo with the embedded moving test-pattern source rather than a physical camera.

## What was done

- Both boards remained on vendor firmware `v0.38`:
  - board 1 / TX: `ip:192.168.5.200`
  - board 2 / RX: `ip:192.168.5.201`
- Working copies were created under `projects/ofdm-link/gnuradio/live-video/`:
  - `TX/r2_camera_only_tx.py`
  - `TX/r2_camera_only_tx_epy_block_1.py`
  - `RX/r2_camera_only_rx.py`
  - `RX/r2_camera_only_rx_epy_block_0.py`
- The vendor TX camera archive only contained `TX_CAMERA_PC_A.grc`, not generated Python. Since GNU Radio Companion/`grcc` is not installed on the host, a minimal TX Python flowgraph was written manually. It uses the exact vendor chain:
  - extracted vendor `VideoSource` embedded block
  - differential QPSK `digital.generic_mod`
  - `iio.fmcomms2_sink_fc32`
  - no spectrum-monitor blocks in the TX working copy
- The RX flowgraph is the vendor generated Python with local URI/frequency patches and additional status/metrics logging.
- Common RF settings:
  - center frequency: 2.45 GHz
  - TX attenuation: 10 dB
  - RX manual gain: 35 dB
  - antennas at short bench distance
- Final optimized settings:
  - bit rate: 1,024,000 bit/s
  - QPSK symbol rate: 512,000 sym/s
  - samples/symbol: 4
  - I/Q sample rate: 2,048,000 samp/s
  - video: 640x360 at 8 fps target
  - JPEG quality target: 65
  - maximum compressed frame: 10,000 bytes
  - IIO TX buffer: 32,768 samples
  - video credit limit: 4,096 bytes
- The embedded source mode was `test`: a moving color gradient with a moving yellow block, encoded to JPEG in real time.
- TX/RX instrumentation recorded `CLOCK_MONOTONIC` timestamps on the same host:
  - TX event when each JPEG frame was encoded
  - RX event when the same frame was completely reassembled and CRC-validated
- Frames with sequence numbers divisible by 50 were saved as JPEG evidence.

## Evidence

Evidence directory: `projects/ofdm-link/results/gnuradio-live-video-2026-11-27/`

Final metrics summary:

- `final-video-metrics.json`

Final runs:

- `bitrate1024-fps8-credit4-summary.json`
- `bitrate1024-fps8-credit4-tx-metrics.jsonl`
- `bitrate1024-fps8-credit4-rx-metrics.jsonl`
- `bitrate1024-fps8-credit4-rx.log`
- `bitrate1024-fps8-credit4-tx.log`
- `bitrate1024-fps8-credit4-frames/`
- corresponding `bitrate1024-fps8-credit4-rep2-*` files for the repeat run

Example visual evidence:

- TX frame 200: `bitrate1024-fps8-credit4-frames/tx-frame-0200.jpg`
- RX frame 200: `bitrate1024-fps8-credit4-frames/rx-frame-0200.jpg`

The saved TX/RX frame pair shows the same moving test-pattern geometry at the same sequence number after the full RF path.

### Final accepted configuration, run 1

From `bitrate1024-fps8-credit4`:

- TX frames total: 218
- frames evaluated after excluding the final 0.5 s shutdown tail: 213
- CRC-valid RX frames matched to TX: 213
- frame delivery ratio before shutdown tail: **100%**
- receiver measured frame rate: **7.987 fps**
- end-to-end latency:
  - mean: **161.9 ms**
  - median: **161.4 ms**
  - p95: **175.0 ms**
  - min/max: **119.0 / 177.7 ms**
- JPEG payload size: mean 8,693 bytes, max 9,934 bytes
- receiver cumulative status: 1 bad CRC packet, 0 lost units
- TX status at final report: 0 dropped/overloaded frames, 0 oversized frames

### Final accepted configuration, repeat run

From `bitrate1024-fps8-credit4-rep2`:

- TX frames total: 217
- frames evaluated after excluding the final 0.5 s shutdown tail: 212
- CRC-valid RX frames matched to TX: 208
- frame delivery ratio before shutdown tail: **98.1%**
- missing frame sequences: 37, 38, 74, 75
- receiver measured frame rate: **7.837 fps**
- end-to-end latency:
  - mean: **163.2 ms**
  - median: **164.5 ms**
  - p95: **173.9 ms**
  - min/max: **124.3 / 225.5 ms**
- receiver cumulative status: 5 bad CRC packets, 4 lost units
- TX status at final report: 3 dropped/overloaded frames, 0 oversized frames

### Configuration comparison

All rows are 30-second bench runs. `U` is the count of TX underrun characters in stdout.

| run | bit rate | target fps | max frame bytes | IIO buffer | credit bytes | displayed frames | bad CRC | lost units | TX drops | U |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| base2048-buf32-credit32 | 2,048,000 | 10 | 19,000 | 32,768 | 32,768 | 233 | 256 | 50 | 12 | 25 |
| buf1282048 | 2,048,000 | 10 | 19,000 | 131,072 | 32,768 | 268 | 6 | 13 | 8 | 8 |
| buf1282048-rep2 | 2,048,000 | 10 | 19,000 | 131,072 | 32,768 | 254 | 50 | 27 | 9 | 10 |
| buf2562048 | 2,048,000 | 10 | 19,000 | 262,144 | 32,768 | 86 | 99 | 198 | 186 | 30 |
| nocredit-buf32-2048 | 2,048,000 | 10 | 19,000 | 32,768 | 0 | 270 | 22 | 11 | 6 | 12 |
| nocredit-buf128-2048 | 2,048,000 | 10 | 19,000 | 131,072 | 0 | 197 | 110 | 48 | 5 | 16 |
| bitrate1024-fps8 | 1,024,000 | 8 | 10,000 | 32,768 | 32,768 | 216 | 1 | 0 | 0 | 3 |
| bitrate1024-fps8-rep2 | 1,024,000 | 8 | 10,000 | 32,768 | 32,768 | 209 | 2 | 2 | 1 | 5 |
| bitrate1024-fps10-max8k | 1,024,000 | 10 | 8,000 | 32,768 | 32,768 | 241 | 39 | 19 | 4 | 7 |
| bitrate1024-fps8-credit16 | 1,024,000 | 8 | 10,000 | 32,768 | 16,384 | 206 | 2 | 5 | 4 | 6 |
| bitrate1024-fps8-credit8 | 1,024,000 | 8 | 10,000 | 32,768 | 8,192 | 206 | 4 | 5 | 3 | 5 |
| bitrate1024-fps8-credit4 | 1,024,000 | 8 | 10,000 | 32,768 | 4,096 | 212 | 1 | 0 | 0 | 3 |
| bitrate1024-fps8-credit4-rep2 | 1,024,000 | 8 | 10,000 | 32,768 | 4,096 | 207 | 5 | 4 | 3 | 6 |

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| Both boards use working vendor firmware | vendor `v0.38`, IIO reachable | same board setup as M-D0 GNU Radio transfer | PASS |
| Live video chain over real RF | TX encodes video, RX decodes and displays it over the two-board link | RX status `Playing live video`; displayed frame count increased continuously | PASS |
| Measurable frame rate | fps derived from received frame timestamps | 7.987 fps and 7.837 fps in two 30 s runs, target 8 fps | PASS |
| Measurable latency | end-to-end encode-to-reassembly latency | median 161.4 ms / 164.5 ms, p95 175.0 ms / 173.9 ms | PASS |
| Link integrity | low packet corruption/loss at final settings | run 1: 100% evaluated frame delivery, 1 bad CRC, 0 lost units; repeat: 98.1% delivery, 5 bad CRC, 4 lost units | PASS |
| Visual evidence | RX JPEG frames match moving TX test pattern | saved TX/RX frame pairs under `bitrate1024-fps8-credit4-frames/` | PASS |

## Deviations / surprises

- This is a vendor QPSK/JPEG demo link, not openwifi/802.11.
- The host had no camera device. The accepted source is therefore the embedded moving test pattern, not a physical camera. The camera path remains available in the same TX block if `/dev/video*` appears and `--source-mode camera` is used.
- GNU Radio Companion/`grcc` was not installed. The TX Python was hand-written around the extracted vendor embedded block rather than generated from the `.grc` file.
- The vendor default 2.048 Mbps/10 fps settings did produce video, but results were inconsistent at this bench setup: buffer/scheduler underruns and intermittent packet corruption were significant. Reducing the link to 1.024 Mbps and video to 8 fps made the result repeatable.
- Increasing the IIO buffer to 131,072 samples improved the first high-bitrate run, but 262,144 samples interacted badly with the byte-credit pacing logic and caused heavy TX frame drops. The final configuration keeps the vendor-sized 32,768-sample IIO buffer and uses a smaller 4,096-byte credit.
- The bad-CRC counter can increment even while video continues because the receiver bit-deframer searches all bit alignments and the unit assembler intentionally supersedes incomplete older frames. The decisive application-level metrics are CRC-valid complete frames, measured fps, latency, and visual continuity.
- The latency measurement is encode-to-complete-reassembly on one shared host clock. It includes TX encoding/queueing, the radio link, receiver signal processing, packet reassembly, and host scheduling. It does not include display refresh latency or camera capture latency.

## How to reproduce

Start RX first:

```bash
cd projects/ofdm-link/gnuradio/live-video/RX
PYTHONUNBUFFERED=1 python3 r2_camera_only_rx.py
```

Start TX:

```bash
cd projects/ofdm-link/gnuradio/live-video/TX
PYTHONUNBUFFERED=1 python3 r2_camera_only_tx.py --source-mode test
```

The TX defaults are now the accepted bench configuration: bit rate 1.024 Mbps, 640x360 at 8 fps, maximum 10,000 bytes/frame, IIO buffer 32,768 samples, credit 4,096 bytes, frequency 2.45 GHz, TX URI `ip:192.168.5.200`.

If a USB UVC camera is later connected and appears as `/dev/video*`, run TX with:

```bash
PYTHONUNBUFFERED=1 python3 r2_camera_only_tx.py --source-mode camera
```

## Next

- Optional: repeat with a physical USB camera if one becomes available.
- Optional: extract or loop a natural video clip through the same JPEG transport for a less synthetic source.
- Original openwifi M-D1 remains blocked pending an openwifi clg400 hardware retarget; see `M-OS2-rootcause-clg400-vs-clg484.md` and `M-OS2-hybrid-fit-clg400.md`.
