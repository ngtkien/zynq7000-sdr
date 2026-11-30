# Live-video datapath

How one frame goes from the TX host to the RX display.

| | |
|---|---|
| Code | `gnuradio/live-video/` |
| Air format | Differential QPSK @ 2.45 GHz, **1.024 Mbit/s** (not Wi-Fi) |
| DSP location | **Host PCs only** — board FPGA is AD9361 + DMA (vendor `v0.38`) |
| Kit / flash | [`DEMO-KIT.md`](../gnuradio/live-video/DEMO-KIT.md) · [`live-video-streaming-demo.md`](live-video-streaming-demo.md) |

---

## Overview

```text
 TX host (Linux)                      PlutoSky TX          air           PlutoSky RX                      RX host (Mac/Linux)
 ─────────────────                    ───────────          ───           ───────────                      ──────────────────
 A Source (MP4/test/cam)
 B JPEG ≤ 10 kB
 C Wire packets (796 B)
 D Diff QPSK + RRC  ──libiio──►  AD9361 → TX1  ······►  RX1 → AD9361  ──libiio──►  F RX PHY → bits
                                                                                   G Deframe → Qt JPEG
```

| Step | Where | Does |
|---|---|---|
| **A** | TX host | Capture RGB frame |
| **B** | TX host | Encode JPEG under size budget |
| **C** | TX host | `CRC‖JPEG` → Version-1 wire packets (+ idle / credit) |
| **D** | TX host → board | Diff QPSK + RRC → I/Q → AD9361 TX1 |
| **E** | Air | 2.45 GHz RF |
| **F** | Board → RX host | I/Q in → clock sync → EQ → Costas → diff decode → bits |
| **G** | RX host | SYNC/CRC deframe → reassemble JPEG → Qt player |

Payload on the air is a **custom JPEG unit stream** inside continuous QPSK — not Ethernet, not 802.11.

---

## Defaults (bench)

| | Value |
|---|---|
| Bit / symbol / sample rate | 1.024 Mbit/s · 512 ksym/s · **2.048 Msps** (SPS=4) |
| RRC α / RF BW | 0.35 / ~614 kHz |
| Frequency / TX atten / RX gain | 2.45 GHz / 10 dB / 35 dB |
| Video | 640×360 @ 8 fps · JPEG Q≈65 · max **10 000** B/frame |
| Wire packet | **796** B (= 8 SYNC + 16 hdr + 768 payload + 4 CRC) |
| IIO buffer / credit | 32 768 samples / 4 096 B ahead of hardware |

Start gate (TX refuses if violated):

```text
fps × ceil((max_frame + 4) / 768) × 796 × 8  ≤  0.85 × bit_rate
```

---

## A — Capture

`LiveQtBridge` in `TX/r2_camera_only_tx_epy_block_1.py`

| Mode | Input |
|---|---|
| `file` | `ffmpeg` loops MP4 → RGB24 frames |
| `test` | Software moving pattern |
| `camera` | Qt `QCamera` |

Each frame → `VideoSource.accept_image()` (preview + encoder thread). Capture is paced by `video_fps`, not by the radio.

---

## B — JPEG encode

`VideoSource._encode_image()`

1. Throttle to `1/fps`
2. Scale to target geometry
3. Qt JPEG encode; if too large → lower quality (−5) or shrink 0.85×
4. Still oversized at ≤160×90 → drop (`oversize_frames`)
5. If last frame &lt; 75% of budget → raise quality toward target

Typical size on the accepted bench: **~8–10 kB** per frame.

---

## C — Framing

Still in `VideoSource`, before the modulator.

### Unit (one video frame)

```text
unit = CRC32(jpeg)  ‖  jpeg
```

Split into N packets (`kind=1`), ≤768 B payload each.

### Wire packet (796 bytes)

| Offset | Len | Field |
|---|---|---|
| 0 | 8 | SYNC `AC DD A4 E2 F2 8C 20 FC` |
| 8 | 1 | `version` = 1 |
| 9 | 1 | `kind` 0=idle · 1=video part |
| 10 | 2 | `size` (valid payload ≤768) |
| 12 | 4 | `session` (per TX run) |
| 16 | 4 | `sequence` (frame index) |
| 20 | 2 | `index` / part number |
| 22 | 2 | `count` / parts in unit |
| 24 | 768 | payload (zero-padded) |
| 792 | 4 | CRC32 of bytes `[8:792]` |

Header packing: `struct.Struct('!BBHIIHH')` after SYNC.

- **Idle** (`kind=0`): keeps the QPSK pipe full; no video.
- **Queue**: depth 1 — a new frame drops an unsent older blob.
- **Credit**: write at most ~4 kB ahead of IIO consumption  
  (`samples/byte = 4 × sps` = 16 at SPS=4).

---

## D — TX PHY

`TX/r2_camera_only_tx.py`

```text
uint8 bytes
  →  digital.generic_mod(diff QPSK, SPS=4, α=0.35)
        [bytes2chunks → map → diffenc → symbols → RRC]
  →  complex64 @ 2.048 Msps
  →  iio.fmcomms2_sink  (2.45 GHz, atten 10 dB, buf 32768)
  →  PlutoSky PL DMA → AD9361 DAC → TX1
```

Differential coding: RX recovers bits from symbol *transitions*, not absolute phase. No Wi-Fi preamble/MAC.

---

## E — RF

TX1 → 2.45 GHz → RX1. Hosts exchange only I/Q over Ethernet/libiio; video never rides IP.

---

## F — RX PHY

`RX/r2_camera_only_rx.py` (monitor sinks omitted)

| # | Block | Role |
|---|---|---|
| 1 | `iio.fmcomms2_source` | I/Q @ 2.048 Msps, gain 35 dB |
| 2 | `pfb_clock_sync_ccf` | Matched RRC, SPS=4 → ~1 samp/sym |
| 3 | `linear_equalizer` | CMA, 15 taps |
| 4 | `costas_loop_cc` | 4th-order carrier recovery |
| 5 | `constellation_decoder_cb` | Hard QPSK decisions |
| 6 | `diff_decoder_bb(4)` | Undo TX differential coding |
| 7 | `map_bb` + `unpack_k_bits_bb(2)` | Symbols → bit stream |
| 8 | `VideoReceiver` | Application deframer |

---

## G — Deframe and display

`RX/r2_camera_only_rx_epy_block_0.py`

**BitDeframer** — search all 8 bit phases for SYNC → verify packet CRC → emit parts.  
**UnitAssembler** — collect parts for one `sequence` → verify unit CRC → JPEG bytes.  
**Qt** — poll ~25 ms, `QImage.fromData(..., 'JPEG')`, paint player.

Idle packets are counted and discarded; stuck partial frames expire after 0.75 s.

---

## One-frame budget (example)

9 000 B JPEG → unit 9 004 B → **12** packets → 9 552 B on the wire → **~75 ms** air time at 1.024 Mbit/s.

Frame period at 8 fps = 125 ms → roughly 60% of the bit pipe is useful video+framing.  
Measured encode→reassembly latency (M-D1-GR, same host): median **~161 ms**.

---

## Code map

| Stage | File | Symbols |
|---|---|---|
| A–C | `TX/r2_camera_only_tx_epy_block_1.py` | `LiveQtBridge`, `VideoSource`, `split_unit`, `packet` |
| D | `TX/r2_camera_only_tx.py` | `LiveVideoTx` |
| F | `RX/r2_camera_only_rx.py` | connect list |
| G | `RX/r2_camera_only_rx_epy_block_0.py` | `VideoReceiver`, `BitDeframer`, `UnitAssembler` |

`SYNC` / `HEADER` / `PAYLOAD` / `WIRE_SIZE` must stay identical on TX and RX.

---

## Out of scope

- openwifi / 802.11 OFDM (clg400 boards cannot use upstream `plutosky_r2`)
- Octave / `refdec` Wi-Fi models
- File-transfer demo framing (related QPSK RF, different host protocol)

---

## Related

- [`live-video-streaming-demo.md`](live-video-streaming-demo.md) — how to run  
- [`../reports/M-D1-gnuradio-live-video.md`](../reports/M-D1-gnuradio-live-video.md) — metrics  
- [`../reports/M-D1b-live-video-mp4-split-pc.md`](../reports/M-D1b-live-video-mp4-split-pc.md) — split-PC / MP4  
