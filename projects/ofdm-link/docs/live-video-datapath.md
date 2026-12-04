# Live-video datapath

How one frame goes from the TX host to the RX display.

| | |
|---|---|
| Code | `rf-demos/qpsk-live-video/` |
| Air format | Differential QPSK @ 2.45 GHz, **1.024 Mbit/s** (not Wi-Fi) |
| DSP location | **Host PCs only** — board FPGA is AD9361 + DMA (vendor `v0.38`) |
| Kit / flash | [`DEMO-KIT.md`](../rf-demos/qpsk-live-video/DEMO-KIT.md) · [`live-video-streaming-demo.md`](live-video-streaming-demo.md) |

---

## Overview

```mermaid
flowchart LR
    subgraph TX_HOST["TX Host (Linux)"]
        direction TB
        TH1["A: Source (MP4 / test / cam)"]:::host
        TH2["B: JPEG <= 10 kB"]:::host
        TH3["C: Wire packets (796 B)"]:::host
        TH4["D: Diff QPSK + RRC"]:::host
        TH1 --> TH2 --> TH3 --> TH4
    end

    subgraph PLUTO_TX["PlutoSky TX"]
        direction TB
        PT1["PS: iiod / DMA"]:::ps
        PT2["AD9361 -> TX1"]:::rf
        PT1 --> PT2
    end

    subgraph PLUTO_RX["PlutoSky RX"]
        direction TB
        PR1["RX1 -> AD9361"]:::rf
        PR2["PS: DMA / iiod"]:::ps
        PR1 --> PR2
    end

    subgraph RX_HOST["RX Host (Mac / Linux)"]
        direction TB
        RH1["F: RX PHY -> bits"]:::host
        RH2["G: Deframe -> Qt JPEG"]:::host
        RH1 --> RH2
    end

    TX_HOST -->|"libiio"| PLUTO_TX -.->|"2.45 GHz RF"| PLUTO_RX -->|"libiio"| RX_HOST

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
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

`LiveQtBridge` in `TX/video_source_block.py`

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

`TX/video_tx.py`

```mermaid
flowchart LR
    D1["uint8 bytes"]:::host --> D2["digital.generic_mod (diff QPSK, SPS=4, a=0.35)"]:::host --> D3["complex64 @ 2.048 Msps"]:::host --> D4["iio.fmcomms2_sink (2.45 GHz, 10 dB, buf 32768)"]:::ps --> D5["PlutoSky PL DMA -> AD9361 DAC -> TX1"]:::rf

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

Differential coding: RX recovers bits from symbol *transitions*, not absolute phase. No Wi-Fi preamble/MAC.

---

## E — RF

TX1 → 2.45 GHz → RX1. Hosts exchange only I/Q over Ethernet/libiio; video never rides IP.

---

## F — RX PHY

`RX/video_rx.py` (monitor sinks omitted)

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

`RX/video_receiver_block.py`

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
| A–C | `TX/video_source_block.py` | `LiveQtBridge`, `VideoSource`, `split_unit`, `packet` |
| D | `TX/video_tx.py` | `LiveVideoTx` |
| F | `RX/video_rx.py` | connect list |
| G | `RX/video_receiver_block.py` | `VideoReceiver`, `BitDeframer`, `UnitAssembler` |

`SYNC` / `HEADER` / `PAYLOAD` / `WIRE_SIZE` must stay identical on TX and RX.

---

## Out of scope

- openwifi / 802.11 OFDM (clg400 boards cannot use upstream `plutosky_r2`)
- `sim/octave/` and `sim/refdec/` Wi-Fi models
- File-transfer demo framing (related QPSK RF, different host protocol)

---

## Related

- [`live-video-streaming-demo.md`](live-video-streaming-demo.md) — how to run  
- [`../reports/rf-demos/live-video-qpsk.md`](../reports/rf-demos/live-video-qpsk.md) — metrics  
- [`../reports/rf-demos/live-video-mp4-split-pc.md`](../reports/rf-demos/live-video-mp4-split-pc.md) — split-PC / MP4  
