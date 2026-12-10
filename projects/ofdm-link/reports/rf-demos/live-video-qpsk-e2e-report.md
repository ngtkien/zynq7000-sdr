# End-to-End Technical Report — Live JPEG Video over Differential QPSK (PlutoSky 7020)

| Field | Value |
|---|---|
| **Topic** | Real-time JPEG video over a differential QPSK RF link between two PlutoSky 7020 boards |
| **Milestones** | M-D1-GR (RF baseline & metrics), M-D1b (MP4 input, split-PC operation, standalone bundle) |
| **Date** | 2026-11-30 (rewritten in English and updated for current layout on 2026-12-01) |
| **Status** | Accepted on bench with repeated 30 s RF measurements |
| **RF Hardware** | 2× PlutoSky 7020 (`XC7Z020` **clg400**), AD9361 transceiver |
| **Board Firmware** | Vendor PlutoSDR-compatible **v0.38** (PS Linux + PL bitstream inside `BOOT.bin`) |
| **TX Host** | Linux (tested on Arch/CachyOS + Hyprland/Wayland) · GNU Radio 3.10 · `gr-iio` · PyQt5 · `ffmpeg` · `libiio` |
| **RX Host** | macOS or Linux · GNU Radio 3.10 · `gr-iio` · PyQt5 · `libiio` |
| **Offline OFDM Models** | GNU Octave 802.11a/g PHY (`projects/ofdm-link/sim/octave/`, 12/12 gates) & Python `sim/refdec/` (7/7 golden captures) — not on the live-video RF datapath |

> [!IMPORTANT]
> **Scope statement:** The live-video air interface is **continuous differential QPSK + RRC pulse shaping + Version-1 JPEG units**, with all DSP running on the **host PCs** via GNU Radio. The PlutoSky boards act strictly as networked AD9361 I/Q front-ends running vendor firmware `v0.38`. This demo does **not** use openwifi, 802.11 MAC/PHY, or FPGA IFFT/CP processing on the RF link. All quantitative video RF numbers in Section 6 come from `projects/ofdm-link/results/gnuradio-live-video-2026-11-27/` and [live-video-qpsk.md](live-video-qpsk.md).

---

## 1. System Architecture & Hardware Context

### 1.1 Architecture pivot (why QPSK instead of openwifi)

The original `ofdm-link` plan targeted 802.11a/g over `openwifi`. On 2026-11-27, root-cause analysis proved that both lab boards are original **PlutoSky 7020 (`xc7z020clg400`)** units rather than PlutoSky R2 (`clg484`), so the upstream `plutosky_r2` openwifi bitstream cannot probe the AD9361 over EMIO SPI (see [clg400-vs-clg484-rootcause.md](../hardware-openwifi/clg400-vs-clg484-rootcause.md) and [hybrid-fit-control-experiment.md](../hardware-openwifi/hybrid-fit-control-experiment.md)). To close the application-layer video goal on real RF hardware without waiting for an FPGA retarget, the active demo path runs GNU Radio differential QPSK over vendor `v0.38`, while the validated 802.11a/g PHY models (`sim/octave/`, `sim/refdec/`) remain the specification for future PL implementation.

### 1.2 End-to-end topology

```mermaid
flowchart LR
    subgraph TX_HOST["TX Host (Linux)"]
        direction TB
        TH1["ffmpeg / test / camera"]:::host
        TH2["JPEG encode + Version-1"]:::host
        TH3["Diff QPSK + RRC (GR)"]:::host
        TH1 --> TH2 --> TH3
    end

    subgraph B_TX["PlutoSky TX (.201)"]
        direction TB
        BT1["PS: Linux v0.38"]:::ps
        BT2["PL: vendor FPGA"]:::fpga
        BT3["RF: AD9361 -> TX1"]:::rf
        BT1 --> BT2 --> BT3
    end

    subgraph B_RX["PlutoSky RX (.200)"]
        direction TB
        BR1["RF: RX1 -> AD9361"]:::rf
        BR2["PL: vendor FPGA"]:::fpga
        BR3["PS: Linux v0.38"]:::ps
        BR1 --> BR2 --> BR3
    end

    subgraph RX_HOST["RX Host (macOS or Linux)"]
        direction TB
        RH1["PFB sync, CMA, Costas"]:::host
        RH2["Diff decode -> bits"]:::host
        RH3["BitDeframer / Assembler"]:::host
        RH4["Qt JPEG player"]:::host
        RH1 --> RH2 --> RH3 --> RH4
    end

    TX_HOST -->|"Ethernet / libiio (2.048 Msps)"| B_TX -.->|"2.45 GHz RF (diff QPSK)"| B_RX -->|"Ethernet / libiio (2.048 Msps)"| RX_HOST

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

Video traffic does **not** cross IP between the two boards: Ethernet carries only complex baseband I/Q samples (`complex64`) between each host and its attached PlutoSky; the actual video payload travels over the 2.45 GHz RF link.

### 1.3 Scope boundaries

| In scope | Out of scope |
|---|---|
| 2× PlutoSky 7020 (`clg400`), vendor `v0.38` | `openwifi` `plutosky_r2` (`clg484`) |
| Continuous differential QPSK + Version-1 JPEG units | 802.11 CSMA/MAC or over-the-air OFDM frames |
| Short bench RF link (`2.45 GHz`, `TX1`/`RX1` antennas) | Long-range (20–30 m / 1 km) characterization |
| Measured fps, encode→reassembly latency, frame CRC delivery | Per-bit BER instrumentation or split-PC NTP clock sync |

---

## 2. OFDM Reference Context vs. Live-Video Transport

Although the live-video demo uses single-carrier differential QPSK, the project maintains a validated IEEE 802.11a/g reference model (`sim/octave/params_80211a.m`, `ofdm_tx.m`, `ofdm_rx.m`) and an independent Python decoder (`sim/refdec/`):

| Parameter / Property | Reference 802.11a/g OFDM (`sim/octave/`) | Live-Video Demo (`rf-demos/qpsk-live-video/`) |
|---|---|---|
| Modulation & multiplexing | 64-pt IFFT/FFT, 48 data + 4 pilot subcarriers, BPSK–64-QAM | Single-carrier differential QPSK (`SPS=4`, RRC $\alpha=0.35$) |
| Sample rate / RF bandwidth | 20 MSPS baseband (~16.6 MHz occupied) | 2.048 MSPS baseband (~691 kHz occupied, ~614 kHz IIO filter) |
| Multipath & ISI protection | Cyclic prefix ($N_{\mathrm{CP}}=16$ samples, $0.8\,\mu\mathrm{s}$) + 1-tap LTF EQ | 15-tap CMA linear equalizer (short-delay bench) |
| Channel coding / framing | $K=7$ convolutional code + interleaver + scrambler + 802.11 FCS | Uncoded differential QPSK + Version-1 per-packet & per-unit CRC-32 |
| Where DSP executes | Host simulation (`./ofdm-link sim` 12/12, `./ofdm-link refdec` 7/7) | Host GNU Radio real-time TX/RX flowgraphs |

---

## 3. Bench Preparation & Accepted Defaults

### 3.1 Board preparation

1. Both boards boot vendor firmware `v0.38` from microSD (five FAT32 files extracted from factory backup: `BOOT.bin` containing FSBL + vendor PL bitstream + U-Boot, `uImage`, `uramdisk.image.gz`, `devicetree.dtb`, `uEnv.txt`); QSPI remains untouched factory.
2. Runtime Ethernet IPs are non-persistent across power cycles; configure over each board's Digilent UART (`/dev/serial/by-path/...`, avoiding `/dev/ttyUSB*` since both boards share the same USB serial string):
   ```sh
   ip addr add 192.168.5.201/24 dev eth0   # TX board
   ip addr add 192.168.5.200/24 dev eth0   # RX board
   ```
3. Verify connectivity from the host with `./ofdm-link doctor` or `iio_info -u ip:192.168.5.201`.

### 3.2 Accepted RF & video defaults

| Parameter | Accepted Value | Notes |
|---|---|---|
| Center frequency | `2.45 GHz` | ISM bench band |
| Radio bit rate / symbol rate / sample rate | `1.024 Mbit/s` · `512 ksym/s` · `2.048 Msps` | `SPS = 4` |
| Analog filter / RRC $\alpha$ | `614.4 kHz` (`1.2 * symbol_rate`) / `0.35` | Matched TX/RX RRC |
| TX attenuation / RX gain | `10.0 dB` / `35 dB` manual | `TX1` / `RX1` antennas |
| Video resolution / target rate | `640×360` @ `8 fps` | JPEG Q ≈ 65, max `10,000 B`/frame |
| IIO TX buffer / credit pacing | `32,768` samples / `4,096 B` | Prevents GNU Radio 64 KiB buffer latency spike |
| Demo TX duration | `30 s` | Launcher default (`--duration 30`) |

---

## 4. DSP Chain & Version-1 Wire Protocol

### 4.1 TX application layer & link-budget gate

`VideoSource` (`rf-demos/qpsk-live-video/TX/video_source_block.py`) throttles capture/encoding to at least $1/f_{\mathrm{fps}}$ seconds per frame. If an encoded JPEG exceeds $B_{\max}$ (`10,000` bytes), quality is stepped down by 5 (floor ~40), then frame dimensions are scaled by $\times 0.85$; frames still exceeding $B_{\max}$ at $\le 160\times 90$ are counted as `oversize_frames` and dropped. Queue depth is 1: if a new frame arrives before the previous unit finishes transmission, the stale frame is replaced (`dropped_frames`).

At startup, TX enforces a fail-fast capacity gate:

$$
f_{\mathrm{fps}}\cdot\left\lceil\frac{B_{\max}+4}{768}\right\rceil\cdot 796\cdot 8 \;\le\; 0.85\, R_b.
$$

With $f_{\mathrm{fps}}=8$, $B_{\max}=10{,}000$, and $R_b=1.024\times 10^6\text{ bit/s}$, the left-hand side is $8\times 14\times 796\times 8 = 713{,}728\text{ bit/s} \le 870{,}400\text{ bit/s}$ (~69.7% pipe budget).

### 4.2 Version-1 byte-level framing

Each JPEG frame forms one **unit**: $\mathrm{unit} = \mathrm{CRC32_{BE}}(\mathrm{JPEG})\,\|\,\mathrm{JPEG}$, split into fixed **796-byte** packets (`WIRE_SIZE = 796`):

| Offset | Length (B) | Field | Description |
|---:|---:|---|---|
| 0 | 8 | `SYNC` | `AC DD A4 E2 F2 8C 20 FC` |
| 8 | 1 | `version` | `1` |
| 9 | 1 | `kind` | `0` = idle PRNG (`seed=1407`), `1` = video unit part |
| 10 | 2 | `size` | Valid payload length ($\le 768$) |
| 12 | 4 | `session` | Random 32-bit TX session ID |
| 16 | 4 | `sequence` | Frame counter (uint32 wrap-aware) |
| 20 | 2 | `index` | Zero-based part index |
| 22 | 2 | `count` | Total parts in this unit |
| 24 | 768 | `payload` | Zero-padded payload slice |
| 792 | 4 | `CRC32` | IEEE CRC-32 over `bytes[8:792]` (`HEADER` + padded `payload`) |

When no JPEG bytes are queued, `VideoSource` emits idle packets (`kind=0`) so the continuous QPSK receiver loops stay locked.

### 4.3 Hardware-clocked credit pacing

To keep software buffering ahead of the AD9361 DAC bounded, `VideoSource` tracks bytes consumed by `r2_sink`:

$$
\mathrm{credit} = C_0 + \frac{N_{\mathrm{read}}(\mathrm{r2\_sink})}{S_{\mathrm{byte}}} - N_{\mathrm{written}}(\mathrm{VideoSource}), \qquad S_{\mathrm{byte}} = 4\cdot\mathrm{SPS} = 16\text{ samples/byte}.
$$

With $C_0 = 4{,}096$ bytes (and `max_noutput_items = 8192` on modulator sub-blocks), end-to-end queuing delay drops from seconds to ~160 ms without starving the IIO sink.

### 4.4 TX & RX GNU Radio PHY

- **TX (`video_tx.py`):** `VideoSource` → `digital.generic_mod` (Gray differential QPSK constellation $\{(±1±j)/\sqrt{2}\}$, `differential=True`, `SPS=4`, RRC $\alpha=0.35$) → `iio.fmcomms2_sink_fc32`.
- **RX (`video_rx.py`):**
  1. `iio.fmcomms2_source_fc32` (`2.048 Msps`, `2.45 GHz`, manual gain `35 dB`)
  2. `pfb_clock_sync_ccf` (`SPS=4`, `nfilts=32`, loop BW $2\pi/100$, RRC $\alpha=0.35$)
  3. `linear_equalizer` (15-tap CMA, $\mu=0.001$, `sps=2`)
  4. `costas_loop_cc` (4th-order, `phase_bw=0.0628`)
  5. `constellation_decoder_cb` → `diff_decoder_bb(4)` → `map_bb` → `unpack_k_bits_bb(2)`
  6. `VideoReceiver` (`video_receiver_block.py`): `BitDeframer` (searches all 8 bit phases for `SYNC`, verifies packet CRC-32, slips 1 bit on bad CRC) → `UnitAssembler` (collects parts by `(session, sequence)`, expires stale partials after `0.75 s`, verifies unit CRC-32) → Qt `QImage.fromData(..., 'JPEG')` refreshed every `25 ms`.

### 4.5 Example single-frame airtime budget

A `9,000 B` JPEG becomes a `9,004 B` unit → $\lceil 9004/768\rceil = 12$ packets → $12\times 796 = 9{,}552\text{ B} = 76{,}416\text{ bits}$:

$$
T_{\mathrm{air}} = \frac{76{,}416}{1.024\times 10^6\text{ bit/s}} \approx 74.6\text{ ms} \quad (\text{vs. } 125\text{ ms frame period at } 8\text{ fps}).
$$

The ~161 ms measured latency includes JPEG encoding, credit queue wait, 74.6 ms RF transmission, RX buffering/DSP, and unit reassembly.

---

## 5. Implementation & CLI Entrypoints

Directory layout under `projects/ofdm-link/rf-demos/qpsk-live-video/`:

- `TX/video_tx.py` & `TX/video_source_block.py` — TX flowgraph, `ffmpeg` MP4 / test-pattern / UVC camera capture, JPEG sizing, Version-1 packetizer, credit pacing.
- `RX/video_rx.py` & `RX/video_receiver_block.py` — RX flowgraph (`--rx-uri`, `--bit-rate`), `BitDeframer`, `UnitAssembler`, Qt video player + RF diagnostics.
- `benchmark_video.py` & `analyze_benchmark.py` — single-host automated 30 s RF capture harness (shared `CLOCK_MONOTONIC`) and JSONL latency/fps analyzer (matches frames by `(session, sequence)` while trimming the final 0.5 s TX shutdown window).

Quick CLI usage from `projects/ofdm-link/`:

```bash
# Split-PC demo (start RX first, e.g. on macOS, then TX on Linux):
./ofdm-link video-rx --rx-uri ip:192.168.5.200
./ofdm-link video-tx --duration 30

# Automated single-host benchmark + metrics report:
./ofdm-link video-bench myrun --duration 30

# Full standalone deliverable (SD image, BOOT/kernel/rootfs, host app, docs, evidence):
./ofdm-link package full
```

---

## 6. Test Procedure & Measured Results

### 6.1 Pre-application verification gates

1. **Octave 802.11a/g PHY:** `./ofdm-link sim` → `12/12 gates passed`.
2. **Golden `openofdm` captures:** `./ofdm-link refdec` → `7/7` captures (`service_ok`, `fcs_ok`, `rate_match`).
3. **RF QPSK file transfer (M-D0-GR):** byte-identical `sample.mp4` (`78,056 B`) with matching `SHA256SUMS`.

### 6.2 Live-video parameter sweep (30 s runs, single-host `CLOCK_MONOTONIC`)

Source data: [live-video-qpsk.md](live-video-qpsk.md) and `projects/ofdm-link/results/gnuradio-live-video-2026-11-27/`. `U` counts underrun characters printed on TX stdout.

| Run | Bitrate (bps) | fps | $B_{\max}$ (B) | IIO buf | Credit (B) | Displayed frames | Bad CRC pkts | Lost units | TX drops | `U` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `base2048-buf32-credit32` | 2048000 | 10 | 19000 | 32768 | 32768 | 233 | 256 | 50 | 12 | 25 |
| `buf1282048` | 2048000 | 10 | 19000 | 131072 | 32768 | 268 | 6 | 13 | 8 | 8 |
| `buf1282048-rep2` | 2048000 | 10 | 19000 | 131072 | 32768 | 254 | 50 | 27 | 9 | 10 |
| `buf2562048` | 2048000 | 10 | 19000 | 262144 | 32768 | 86 | 99 | 198 | 186 | 30 |
| `nocredit-buf32-2048` | 2048000 | 10 | 19000 | 32768 | 0 | 270 | 22 | 11 | 6 | 12 |
| `nocredit-buf128-2048` | 2048000 | 10 | 19000 | 131072 | 0 | 197 | 110 | 48 | 5 | 16 |
| `bitrate1024-fps8` | 1024000 | 8 | 10000 | 32768 | 32768 | 216 | 1 | 0 | 0 | 3 |
| `bitrate1024-fps8-rep2` | 1024000 | 8 | 10000 | 32768 | 32768 | 209 | 2 | 2 | 1 | 5 |
| `bitrate1024-fps10-max8k` | 1024000 | 10 | 8000 | 32768 | 32768 | 241 | 39 | 19 | 4 | 7 |
| `bitrate1024-fps8-credit16` | 1024000 | 8 | 10000 | 32768 | 16384 | 206 | 2 | 5 | 4 | 6 |
| `bitrate1024-fps8-credit8` | 1024000 | 8 | 10000 | 32768 | 8192 | 206 | 4 | 5 | 3 | 5 |
| **`bitrate1024-fps8-credit4`** | **1024000** | **8** | **10000** | **32768** | **4096** | **212** | **1** | **0** | **0** | **3** |
| **`bitrate1024-fps8-credit4-rep2`** | **1024000** | **8** | **10000** | **32768** | **4096** | **207** | **5** | **4** | **3** | **6** |

Key takeaways: `2.048 Mbit/s` at 10 fps increases host CPU/scheduler underruns and CRC errors; oversized IIO buffers (`262144`) distort credit pacing and cause heavy drops; `1.024 Mbit/s`, `8 fps`, `B_max = 10000`, `credit = 4096` is the most repeatable operating point.

### 6.3 Accepted baseline results (`1.024 Mbit/s`, `8 fps`, `credit 4096`)

| Metric | Run 1 (`bitrate1024-fps8-credit4`) | Run 2 (`bitrate1024-fps8-credit4-rep2`) |
|---|---|---|
| Evaluated TX frames (excl. 0.5 s tail) | `213` (of `218` total) | `212` |
| RX matched CRC-OK frames | `213` | `208` (missing seq: `37, 38, 74, 75`) |
| **Delivery ratio** | **100%** | **98.1%** |
| **Measured RX fps** | **7.987 fps** | **7.837 fps** |
| **Latency mean / median / p95** | `161.9` / **`161.4`** / `175.0 ms` | `163.2` / **`164.5`** / `173.9 ms` |
| Latency min / max | `119.0` / `177.7 ms` | `124.3` / `225.5 ms` |
| JPEG mean / max size | `8,693` / `9,934 B` | — |
| Bad CRC pkts / lost units / TX drops | `1` / `0` / `0` | `5` / `4` / `3` |

Visual frame dumps (`tx-frame-0200.jpg` vs `rx-frame-0200.jpg` under `results/gnuradio-live-video-2026-11-27/bitrate1024-fps8-credit4-frames/`) confirm identical test-pattern geometry across the RF link.

### 6.4 Acceptance gates & M-D1b verification

| Gate | Requirement | Measured Result | Status |
|---|---|---|---|
| Vendor firmware & IIO | `v0.38` reachable on `.200` and `.201` | Verified via `iio_info` | PASS |
| Real-time RF video E2E | RX renders continuous JPEG stream | Verified on Qt player | PASS |
| Frame rate | ~8 fps | `7.987` / `7.837` fps | PASS |
| Latency | Measured encode→reassembly | `161.4` / `164.5` ms median | PASS |
| Integrity | High CRC-OK delivery | `100%` / `98.1%` | PASS |
| Visual parity | Matching TX/RX frame dumps | `tx-frame-*` == `rx-frame-*` | PASS |

M-D1b extended the baseline with `ffmpeg`-looped MP4 input (`projects/samples/sample.mp4`), split-PC operation (Linux TX `.201` → Mac RX `.200` for $\ge 30\,\mathrm{s}$), and self-contained bundle packaging via `scripts/package-qpsk-live-video-bundle.sh` ([live-video-mp4-split-pc.md](live-video-mp4-split-pc.md)).

---

## 7. Limitations, Error Sources & Next Steps

### 7.1 Technical limitations & error mechanisms

- **Host-side DSP & scheduler sensitivity:** Host GNU Radio scheduling hiccups cause IIO underruns (`U`), creating bit-stream gaps that trigger `BitDeframer` phase slips (`bad_crc++`) and occasional dropped units.
- **No FEC/ARQ or OFDM multipath resilience:** Continuous single-carrier QPSK lacks a cyclic prefix for long-delay channels and relies on Version-1 CRC drop detection rather than retransmission; queue depth 1 intentionally discards older queued frames under transient backpressure.
- **Openwifi gap:** Original openwifi `M-D1` remains blocked until an `openwifi-hw` bitstream is retargeted to `xc7z020clg400`.

### 7.2 Prioritized improvements

1. **P0 — FPGA (`clg400`):** Retarget openwifi or deploy custom OFDM PHY inside `projects/fpga-platform/`.
2. **P1 — Link robustness:** Add lightweight FEC/interleaving and adaptive fps/$B_{\max}$ backoff when `bad_crc` or `lost_units` rise.
3. **P2 — Instrumentation:** Add NTP/PTP synchronization for cross-host split-PC latency measurements and log RX EVM.
4. **P3 — RF compliance:** Measure occupied bandwidth (OBW) and ACLR before moving beyond short bench tests.

---

## 8. Related Documents

- [live-video-qpsk.md](live-video-qpsk.md) — M-D1-GR benchmark sweep and raw metrics
- [live-video-mp4-split-pc.md](live-video-mp4-split-pc.md) — M-D1b MP4 source and split-PC operator path
- [file-transfer-qpsk.md](file-transfer-qpsk.md) — M-D0-GR QPSK file transfer
- [clg400-vs-clg484-rootcause.md](../hardware-openwifi/clg400-vs-clg484-rootcause.md) & [hybrid-fit-control-experiment.md](../hardware-openwifi/hybrid-fit-control-experiment.md) — `clg400` vs `clg484` proof
- [../../rf-demos/qpsk-live-video/live-video-streaming-demo.md](../../rf-demos/qpsk-live-video/live-video-streaming-demo.md) & [../../rf-demos/qpsk-live-video/live-video-datapath.md](../../rf-demos/qpsk-live-video/live-video-datapath.md) — operator guide and byte-level datapath
- [../../rf-demos/qpsk-live-video/DEMO-KIT.md](../../rf-demos/qpsk-live-video/DEMO-KIT.md) — standalone kit overview
