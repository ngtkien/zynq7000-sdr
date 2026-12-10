# Live-Video RF Stage Capture & Analysis (PlutoSky 7020 QPSK Link)

**Date:** 2026-12-03 · **Milestone:** M-D1b · **Related:** [live-video-qpsk-e2e-report.md](live-video-qpsk-e2e-report.md)

This report documents a real over-the-air capture taken across every GNU Radio TX/RX DSP and framing stage on the bench hardware:

- **TX board:** PlutoSky 7020 (`ip:192.168.5.200`), AD9361 TX attenuation **10.0 dB**, source `projects/samples/sample.mp4` (`ffmpeg` loop, `640x360 @ 8 fps`, JPEG target max `10,000 B`)
- **RX board:** PlutoSky 7020 (`ip:192.168.5.201`), AD9361 RX manual gain **10.0 dB**, carrier **2.4500 GHz**, GNU Radio `RxFlowgraph`
- **Air link:** Differential QPSK + RRC ($\alpha = 0.35$, `SPS = 4`), **1.024 Mbit/s** (`512 ksym/s`, **2.048 MSPS**)
- **Raw capture archive (gitignored local data):** `projects/ofdm-link/results/live-video-stages-2026-12-03/summary.json`

---

## 1. Stage D (TX Baseband) vs. Stage F1 (Real AD9361 RX I/Q & Spectrum)

![Stage D TX vs Stage F1 RX Time & Spectrum](assets/live-video-stages/01_stage_d_tx_vs_f1_rx_time_spectrum.png)

### What the captured samples show

- **Top — Stage D (Ideal TX Baseband IQ):** Generated directly from the captured over-the-air 796-byte wire packet using `digital.generic_mod` (differential QPSK, `SPS = 4`, RRC $\alpha = 0.35$). Notice how RRC pulse shaping smooths rectangular symbol transitions and slightly overshoots `±1.0` between symbol boundaries.
- **Middle — Stage F1 (Real RX AD9361 I/Q, 256 samples = 64 symbols = 125 µs):**
  - Captured out of `12,517,376` total raw complex64 samples (`2.048 MSPS`).
  - Measured amplitude: **RMS = `0.0568` (`-24.9 dBFS`)**, **Peak = `(169, 165)` LSB** (out of 12-bit signed `±2047`), **Clip = `0.00%`**, **PAPR = `3.36 dB`**, **DC offset = `(3.2e-6, -1.0e-5)`**.
  - Why is `Peak = 169 LSB` (~`0.0825 FS`) good? Leaving ~22 dB of headroom prevents ADC saturation and nonlinear distortion while preserving clean linearity for the matched filter and CMA equalizer.
- **Bottom — Stage F1 (Welch Power Spectral Density around 2.45 GHz):**
  - The raised-cosine passband sits cleanly centered at DC with theoretical RRC occupied bandwidth $R_s(1 + \alpha) = 512\text{ ksym/s} \times 1.35 = \mathbf{691.2\text{ kHz}}$ (`±345.6 kHz` dashed lines).
  - Measured **in-band average `-49.4 dB`**, **out-of-band noise floor `-92.2 dB`**, giving **~`42.8 dB` carrier-to-noise ratio (CNR)** above the RX floor with negligible LO leakage spike.

---

## 2. Stages F1 → F4: RX PHY Constellation Progression

![RX PHY Constellation Progression](assets/live-video-stages/02_stage_f1_to_f4_constellations.png)

Each subplot uses real samples tapped at the corresponding block boundary inside `RxFlowgraph`:

| Stage | GNU Radio Block | Rate / SPS | Key Measured Metric | Physical Interpretation of Captured Samples |
|---|---|---|---|---|
| **F1** | `iio.fmcomms2_source_fc32` | `2.048 MSPS` (`SPS=4`) | `RMS = 0.057`, radial spread `27.5%` | Filled blue disc: `3/4` of samples sit on RRC transitions *between* symbol instants, plus uncompensated timing offset, channel ISI, and CFO. |
| **F2** | `digital.pfb_clock_sync_ccf` | `1.024 MSPS` (`SPS=2`) | `RMS = 0.055`, radial spread `18.2%` | Matched RRC filtering eliminates intentional TX pulse ISI and aligns timing, pulling points toward a purple circle while half-symbol samples (`SPS=2`) and residual multipath still broaden the ring. |
| **F3** | `digital.linear_equalizer` (`CMA`, 15 taps) | `512 ksym/s` (`SPS=1`) | `Mean |z| = 1.982`, radial spread **`3.3%`** | Decimates `SPS 2 -> 1` and trains a 15-tap FIR filter using `adaptive_algorithm_cma(..., modulus=4)`, so target amplitude converges to $\sqrt{4} = 2.0$. Radial spread drops **5.5×** (`18.2% -> 3.3%`). Because CMA minimizes $(\lvert y\rvert^2 - R_2)^2$, it is phase-blind and outputs a tight **still-rotating** amber ring. |
| **F4** | `digital.costas_loop_cc` (`order=4`, `bw=0.0628`) | `512 ksym/s` (`SPS=1`) | **EVM = `4.36%`**, **Est. SNR = `27.2 dB`**, **RMS Phase Err = `1.86°`** | 2nd-order PLL tracks and removes inter-board crystal CFO and static phase rotation, collapsing the amber ring into 4 crisp clusters aligned with ideal QPSK `(±0.707, ±0.707)`. |

Measured normalized F4 cluster centroids across `4,096` captured symbols:
- `Q1 (+I,+Q)`: `(0.7036, +0.7093)` (`n = 1,027`)
- `Q2 (-I,+Q)`: `(-0.7068, +0.7072)` (`n = 990`)
- `Q3 (-I,-Q)`: `(-0.7085, -0.7092)` (`n = 1,037`)
- `Q4 (+I,-Q)`: `(0.7006, -0.7064)` (`n = 1,042`)

---

## 3. Stages F5 & G1: Differential Symbols & Real Captured Wire Packet

![Stage F5 Symbols & Stage G1 Wire Packet](assets/live-video-stages/03_stage_f5_g1_symbols_packet.png)

- **Stage F5 (`constellation_decoder_cb` → `diff_decoder_bb(4)` → `map_bb`):**
  - Across `8,192` captured post-differential symbols, the 2-bit symbols are near-uniform: `00 = 25.6% (2,094)`, `01 = 24.7% (2,020)`, `10 = 25.7% (2,103)`, `11 = 24.1% (1,975)`. Uniform distribution prevents long static runs that could starve clock/carrier recovery loops and keeps the spectrum flat.
- **Stage G1 (`BitDeframer`, 796-byte Version-1 packet):**
  - Overall capture statistics: **`745` valid packets** (`487` video + `258` idle), **`40` bad CRC packets**, **`94.90%` CRC pass rate**, **`161.2 pkt/s`** (`sync_locked = True`, `bit_phase = 0`).
  - Example real video packet decoded directly from the captured G1 bitstream at bit offset `30,256` (`phase = 0`):
    - `SYNC` (8 B): `acdda4e2f28c20fc`
    - `Header` (`!BBHIIHH`, 16 B): `version = 1`, `kind = 1` (VIDEO), `size = 768 B`, `session = 0xdbf8b421`, `sequence = frame #63`, `index/count = part 0 of 13` (1-based `1 / 13`)
    - `Payload head` (16 B shown): `45a3970fffd8ffe000104a4649460001` — the first 4 bytes (`45 a3 97 0f`) are the frame-level `CRC32(jpeg)`, immediately followed by `ff d8 ff e0 00 10 "JFIF\x00\x01"` (the real JPEG header of frame #63!)
    - `CRC32` (4 B): `0x55e35522` (**PASS**)

---

## 4. Stages G2 & G3: Reassembled JPEG Video Frame

![Stage G2 & G3 Video Frame](assets/live-video-stages/04_stage_g2_g3_video_frame.png)

- **Stage G2 (`UnitAssembler`) & Stage G3 (Qt JPEG Player):**
  - Frame `#34` received over the air (sequence `#63`, `13` parts) reassembled cleanly into **`544×306` JPEG (`9,514 bytes`)** with **0 bad units** and **0 duplicates**.
  - Streaming throughput at capture snapshot: **`34` received frames** (`28` displayed, `15` lost frames during early startup/acquisition/some bad-CRC packets at `rx_gain = 10 dB`, `69.4%` cumulative delivery), steady-state **`8.00 fps`**.
  - *(Note: increasing RX gain toward the bench default `35 dB` and letting steady-state run longer typically drives CRC pass rate and delivery toward `98–100%`; `rx_gain = 10 dB` already achieves `27.2 dB` post-Costas SNR).*

---

## Related

- [live-video-qpsk-e2e-report.md](live-video-qpsk-e2e-report.md) — End-to-end architecture, parameter sweep, and bench acceptance metrics
- [../../rf-demos/qpsk-live-video/live-video-datapath.md](../../rf-demos/qpsk-live-video/live-video-datapath.md) — Stage-by-stage QPSK video datapath reference
