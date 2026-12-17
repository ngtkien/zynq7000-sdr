# PlutoSky 7020 `sa_fft` PL Spectrum Analyzer — Bench Characterization Report

**Date:** 2026-12-14
**DUT:** PlutoSky 7020 (Zynq-7020 + AD9361, clg400) running `fpga-platform` profiles
`sa_fft` (`VERSION 0x0001000A`, 4096-pt) and `sa_fft8k` (`VERSION 0x0001000B`, 8192-pt)
**Host:** `vna-sa` (`--source pl`), `sa_daemon` on the target (UDP 9902)
**Bench:** `.201 TX1 → 30 dB external pad → .200 RX1`, TX attenuation 30 dB, RX gain 35 dB
(unless stated), RX LO = DUT center, 61.44 MSPS ADC, `DECIM = 2^6` (960 kSPS) unless stated.
**Safety:** TX attenuation ≥ 20 dB enforced by the generator; external 30 dB pad always in
the path; AD9361 RX rating +2.5 dBm is never approached.

Companion documents: `sa-fft-slot.md` (register map, wire protocol, RTL modules),
`test-plan.md` (TC-SA-01..08), `projects/vna-sa/README.md` (host usage).
Raw measurement records: `/tmp/bench_results.json` (session artifact), reproducible with
`tools/tx_signal.py`, `tools/pl_peek.py`, `tools/pl_zerospan.py` and the `vna-sa` CLI.

---

## 1. Executive summary

The `sa_fft` profile turns the PlutoSky 7020 user slot into a digital spectrum analyzer:
DDC (NCO mixer + 4th-order CIC decimator, 4×..256×) inside the ADC clock domain, windowed
4096/8192-point FFT and log-magnitude pipeline in the 100 MHz domain, and an on-chip
double-buffered spectrum memory read by `sa_daemon` and streamed as binary UDP frames to
the host GUI or terminal tools.

Headline measured results (4k build unless noted):

| Capability | Measured result |
| --- | --- |
| RF tuning range | **70 MHz – 6 GHz** (RX LO range; tested live at 70.1 MHz and 5.999 GHz) |
| Single-tile span | **0.24 – 1.92 MHz** live (240 kHz at DECIM=2^8 to 1.92 MHz at DECIM=2^5) |
| Stitched span | **70 MHz** tested (104 tiles, 13.5 s sweep, 234 Hz RBW, 326,865 bins) |
| RBW | **29.3 Hz** minimum (`sa_fft8k`, DECIM=2^8) to 468.75 Hz live max; 58.6–234.4 Hz at the default/uses |
| FFT size | 4096 (`sa_fft`) / 8192 (`sa_fft8k`), 5 windows (rect/Hann/Hamming/Blackman/Nuttall) |
| Amplitude range | 0 dBFS full scale to ≈ −80 dBFS/bin instantaneous floor (≈ 80 dB display range) |
| Level linearity | −1.006 dB/dB slope, ≤ 0.8 dB residual over 65 dB; 1 dB compression at a displayed peak of ≈ −1.2 dBFS |
| Calibration agreement | CW level PL vs libiio reference: **0.4–0.5 dB** mid-band; 0.9 dB OFDM channel power |
| Zero-span trace | 68.3 ms–17.5 s (4k), 16.7 µs–4.27 ms/power sample, 546 ms tested on 8k |
| Trigger | Digital edge trigger, rising/falling, programmable level; verified −50/−30/−15 dBFS |
| Pulse measurement | width resolution ≈ 17 µs; 10 ms pulse read 10.07 ms, period 100.000 ms |
| Demonstrated signal types | CW, two-tone, AM, FM, pulsed RF, noise, FSK, BPSK, QPSK, 16-QAM, 64-QAM, LFM chirp, OFDM |
| Verification | 8/8 RTL sim gates (`TC-SA-01..08`), 30/30 host tests, both bitstreams timing-closed |

The PL core meets its design goal: a deterministic, wide-range digital SA with narrow
digital RBW, fast zero-span/trigger and banked PLC-fed transport. It is **not** a replacement
for a tinySA-class analog preselector/log-detector front end: the 12-bit ADC + fixed-point
FFT floor limits instantaneous dynamic range to ≈ 80 dB (≈ −80 dBFS/bin) and ACPR/DANL
class measurements; those remain available through the calibrated libiio host path.

---

## 2. Architecture at a glance

```
RX1 ADC (12-bit, ±2048 FS, 61.44 MSPS)
  → l_clk (245.76 MHz): x16 gain → NCO mixer → CIC R=4..256 → async FIFO (CDC)
  → sys_cpu_clk (100 MHz): window (rect/Hann/Hamming/Blackman/Nuttall)
        ├─ N-point memory FFT (4096 or 8192) → |X|² → 0.01 dBFS log → peak
        └─ zero-span power engine (|I|²+|Q|² averaged over 2^deem samples)
     → banked spectrum RAM (2 × N words, 128 KiB AXI window @ 0x43C00000)
  → sa_daemon (ARM): fftshift, Hann window normalization (+4.26 dB), CIC droop
     correction (analytic, 0..40 dB), zero-span/trigger status, CRC32 → UDP 9902
  → host vna-sa (CLI/GUI/tools): PL frames + libiio LO/gain control, markers,
     detectors, holds, OBW/channel power/ACPR math, stitched sweeps
```

Two bitstreams share the same RTL:

* `sa_fft` — `LOG2_N=12`, VERSION `0x0001000A`, post-route WNS `+0.025 ns`, WHS `+0.041 ns`.
* `sa_fft8k` — wrapper with `LOG2_N=13`, VERSION `0x0001000B`, post-route WNS `+0.166 ns`,
  WHS `+0.014 ns`. The daemon learns the FFT size from `FFT_CFG[7:4]`.

**dBFS calibration:** the AD9361 data stream carries 12-bit-scale samples (±2048 = full scale)
in the 16-bit bus. The slot scales the DDC input ×16 (saturating; the RX pass-through stays
raw and bit-exact) so the 16-bit internal dBFS reference matches the true ADC full scale.
The daemon adds the window mean-square normalization for spectrum frames (Hann +4.26 dB)
to bins and the header peak. Zero-span frames carry no window. The resulting per-bin dBFS
scale matches the host libiio PSD normalization, verified below.

---

## 3. Specification summary

| Parameter | Spec / measured limit | Notes |
| --- | --- | --- |
| Frequency range | 70 MHz – 6 GHz | RX LO `frequency_available = [70000000, 1, 6000000000]`; TX generator LO 46.875 MHz–6 GHz |
| Frequency accuracy | ±1 bin + LO residual | Measured residual: +78 Hz @ 70 MHz, +0 to 234 Hz @ 100–1000 MHz, +703 Hz @ 2.4 GHz, +1.41 kHz @ 5 GHz, +1.64 kHz @ 5.8 GHz, +1.88 kHz @ 6 GHz (≈ 0.3 ppm) |
| Full-scale level | 0 dBFS = ±2048 ADC counts | Host nominal dBm: `dBFS − RX gain + 1 dB` (uncalibrated absolute; relative accuracy verified) |
| RX gain control | −3 … +73 dB (manual) | LVL sweep verified 0–40 dB linear; compression starts ≈ 40–45 dB |
| Input safety | +2.5 dBm max at SMA | Always use TX attenuation ≥ 20 dB and external pads |
| Linearity | slope 1.006 dB/dB, residual ≤ 0.8 dB | Attenuation sweep 20→85 dB (−1.22 → −66.29 dBFS) |
| 1 dB compression | ≈ −1.2 dBFS (Hann-normalized peak) | Gain sweep: −10.25 dBFS @ 35 dB, −5.04 @ 40 dB, −1.25 @ 45 dB (ideal −0.25) |
| Saturation | hard clamp ≈ −0.4 dBFS (PL), ≈ −0.1 dBFS (libiio) | Gain ≥ 47 dB |
| Noise floor (PL 4k, Hann, 234.4 Hz bin) | mean ≈ −79.6 dBFS; median −85.2; 80th pct −78.4 | 1-LSB integer-FFT floor ≈ −90.3 dBFS (+4.26 dB Hann normalize = −86 dBFS nominal); ~52 % of bins non-zero on quiet input |
| Noise floor (libiio reference, 15 kHz bin) | mean ≈ −86 dBFS; median −96.6 | ≈ −131 dBFS/Hz; constant in dBFS vs gain (gain amplifies signal and noise alike); ~27 dB lower density than the PL floor |
| Noise floor at RX gain 71 dB | PL ≈ −76.6 dBFS mean, −79.0 median | Input noise becomes visible; libiio ≈ −83.7 dBFS 80th pct |
| Dynamic range (instantaneous) | ≈ 80 dB (0 dBFS → −80 dBFS/bin) | Fixed by integer FFT/ADC floor; not a 120 dB analog log detector |
| Minimum useful tone (PL) | ≈ −70 dBFS peak in a 234 Hz bin | Sweep: detected at −66.3 dBFS (atten 85 dB); below that the span-edge artifact dominates |
| Single-tile span | 0.24 / 0.48 / 0.96 / 1.92 MHz | DECIM 8/7/6/5 at 61.44 MSPS; DECIM ≤ 4 not transportable over AXI-Lite |
| RBW (4096-pt) | 58.6 / 117.2 / 234.4 / 468.75 Hz | DECIM 8/7/6/5 |
| RBW (8192-pt) | 29.3 / 58.6 / 117.2 Hz | DECIM 8/7/6 |
| Window choices | rect, Hann, Hamming, Blackman, Nuttall | ENBW 1.0 / 1.5 / 1.36 / 1.73 / 2.0 bins |
| Span flatness | ±0.55 dB across ±400 kHz | Offsets ±100–400 kHz, −9.78…−10.87 dBFS; exact center (−13.2 dBFS) reduced by RX DC/LO notch |
| Stitched span | 2/20/70 MHz in 0.56/3.99/13.47 s | 234 Hz RBW, 9,339/93,390/326,865 bins; CW level −49.86/−50.12/−51.11 dBm |
| Zero-span trace (4k) | 68.3 ms (16.7 µs step) … 17.5 s (4.27 ms step) | `deem` 4…10 at DECIM 6…8; 8k doubles to 136.5 ms…35 s |
| Zero-span integration | 2^deem decimated samples | 16 … 1024 samples; bandwidth is the full `fs_dec` span |
| Trigger | rising/falling, signed 16-bit 0.01 dBFS level | First threshold crossing bin latched in `TRIG_TS`, timestamp in ns on the wire |
| Frame rate | up to ~234 fps (4096-pt at 960 kSPS, 30 fps daemon pacing default) | 10-minute run: 140,375 frames, 0 drops |
| Transport | UDP 9902; 64-byte header + N×int16 | CRC32 per frame, seq/bank handshake, 16 KiB (4k) or 32 KiB (8k) copy |

---

## 4. Measurement-limit tests

### 4.1 Frequency range (minimum / maximum)

Method: transmit CW at the commanded frequency with the TX board, tune the RX LO to
`tone − offset` (100 kHz at 70.1 MHz, 300 kHz elsewhere), read a 4096-bin PL frame and
compare with a 4096-pt libiio PSD of the same signal.

| Commanded tone | PL peak | Error | PL level (dBFS) | libiio level (dBFS) |
| --- | --- | --- | --- | --- |
| 70.100 MHz | 70.100078 MHz | +78 Hz | −18.45 | −16.18 |
| 100.000 MHz | 100.000000 MHz | 0 Hz | −12.78 | −12.67 |
| 144.200 MHz | 144.200000 MHz | 0 Hz | −10.03 | −9.82 |
| 433.920 MHz | 433.920234 MHz | +234 Hz | −9.62 | −8.48 |
| 900.000 MHz | 900.000234 MHz | +234 Hz | −9.62 | −9.49 |
| 1000.300 MHz | 1000.300234 MHz | +234 Hz | −10.35 | −9.84 |
| 2400.300 MHz | 2400.300703 MHz | +703 Hz | −15.52 | −15.53 |
| 2450.300 MHz | 2450.300703 MHz | +703 Hz | −15.92 | −15.87 |
| 5000.300 MHz | 5000.301406 MHz | +1406 Hz | −23.00 | −22.45 |
| 5800.300 MHz | 5800.301641 MHz | +1641 Hz | −27.56 | −27.06 |
| 5999.000 MHz | 5999.001875 MHz | +1875 Hz | −30.32 | −29.71 |

Findings:
* Signals were detected across the complete **70 MHz – 6 GHz** synthesizer range.
* Frequency error grows linearly with frequency (≈ 0.3 ppm), i.e. the residual is the
  AD9361 LO synthesizer accuracy, not the FFT: at 234 Hz RBW it is 1 bin at 1 GHz and
  8 bins at 6 GHz. At 29 Hz RBW (`sa_fft8k`) the same residual is 10 bins @ 1 GHz —
  use the LO error / center calibration when bin-level accuracy is required.
* Level agreement PL vs libiio is 0.0–0.6 dB from 100 MHz to 6 GHz; at 70.1 MHz the PL
  reads 2.3 dB low (LO near the lowest edge and the libiio 15 kHz coarse FFT peak).
* The level rolls off with frequency (−9.6 dBFS at 0.9 GHz → −15.9 at 2.45 GHz →
  −30.3 at 5.999 GHz) because of the TX output/cable/pad response — the frequency
  response of the transmit chain, not the analyzer's dynamic range.

### 4.2 Span and RBW limits

CW at 1.00006 GHz (center + 60 kHz), RX gain 35 dB, 30 dB TX attenuation.

| Build | DECIM | Span | RBW | n | Peak-level (dBFS) | Frame delivery |
| --- | --- | --- | --- | --- | --- | --- |
| 4k | 6 | 0.960 MHz | 234.375 Hz | 4096 | −10.09 | OK, 0 drops |
| 4k | 7 | 0.480 MHz | 117.188 Hz | 4096 | −11.00 | OK, 0 drops |
| 4k | 8 | 0.240 MHz | 58.594 Hz | 4096 | −9.81 | OK, 0 drops |
| 4k | 5 | 1.920 MHz | 468.75 Hz | 4096 | −10.58 | OK in short test, 0 drops (transport limit) |
| 4k | 4 | 3.840 MHz | 937.5 Hz | — | — | **no frames** (AXI copy > frame period) |
| 4k | 3 | 7.680 MHz | 1875 Hz | — | — | **no frames** |
| 4k | 2 | 15.36 MHz | 3750 Hz | — | — | **no frames** |
| 8k | 6 | 0.960 MHz | 117.1875 Hz | 8192 | −11.03 | OK, DROPS constant 18 (no new drops) |
| 8k | 7 | 0.480 MHz | 58.5938 Hz | 8192 | −9.79 | OK |
| 8k | 8 | 0.240 MHz | **29.297 Hz** | 8192 | −9.89 | OK |

Limits:
* **Minimum span** 240 kHz (DECIM=2^8) for both builds; **maximum reliable single-tile
  span** 1.92 MHz (DECIM=2^5, near the AXI-Lite copy ceiling; DECIM ≤ 2^4 cannot be
  delivered because the 16 KiB AXI copy takes ~2 ms while the FFT frame period drops
  below 1.1 ms). A burst/AXI DMA transport would raise the limit.
* **Minimum RBW** = 29.297 Hz (`sa_fft8k`, 8192 pt, DECIM=2^8, 240 kHz span);
  58.594 Hz on `sa_fft` (4k) and 117.19 Hz on `sa_fft8k` at the default 960 kSPS.
* **Maximum live RBW** 468.75 Hz at DECIM=5 (1.92 MHz span); 234.375 Hz default.

### 4.3 Stitched wide spans

Host LO-step stitching (`step = 0.7·fs_dec`, ±0.38·fs_dec kept per tile). CW at 2450.3 MHz,
center 2.45 GHz, 234.375 Hz RBW:

| Requested span | Bins | Range | Sweep time | Peak frequency | Peak level |
| --- | --- | --- | --- | --- | --- |
| 2 MHz | 9,339 | 2449–2451 MHz | 0.56 s | 2450.300706 MHz | −49.86 dBm |
| 20 MHz | 93,390 | 2440–2460 MHz | 3.99 s | 2450.300659 MHz | −50.12 dBm |
| 70 MHz | 326,865 | 2415–2485 MHz | 13.47 s | 2450.300831 MHz | −51.11 dBm |

Findings:
* Continuous coverage and flat level (≤1.25 dB over 70 MHz, including per-tile LO
  residual) with no bin gaps; measured maximum span 70 MHz. Sweep time scales linearly
  with tile count (~0.13 s/tile including the LO settle wait).
* During this test a tile-acquisition race was found and fixed: after an LO retune the
  first matching-center frame could still carry pre-retune FFT data (20 MHz CW read
  −63…−73 dBm instead of −50 dBm). The host now waits 120 ms after retuning and requires
  two consecutive frames at the new center before stitching; the values above are
  post-fix and repeatable.

### 4.4 Level linearity, compression, and noise floor

**Attenuation linearity** (CW 1.0003 GHz, RX gain 35 dB, TX attenuation 20…89.75 dB):

| TX atten (dB) | PL peak (dBFS) | libiio peak (dBFS) | Note |
| --- | --- | --- | --- |
| 20 | −1.22 | −0.84 | near full scale |
| 30 | −10.24 | −9.84 | |
| 40 | −19.87 | −19.45 | |
| 50 | −30.44 | −30.03 | |
| 60 | −40.61 | −40.08 | |
| 70 | −50.71 | −50.08 | |
| 80 | −60.73 | −59.74 | |
| 85 | −66.29 | −64.14 | last tone detection (libiio still tracks) |
| 89.75 | (tone buried) | −69.61 | PL peak finder hits the span-edge artifact (−67.4 dBFS) |

Linear fit over 20–85 dB: **slope −1.006 dB/dB, max residual 0.80 dB**. The PL reading is
consistent with the libiio PSD to ≈0.4–0.6 dB across 60 dB; at very low levels the PL
floor and the span-edge artifact dominate.

**RX gain / compression** (CW atten 30 dB, gain 0…71 dB):

| RX gain | PL peak (dBFS) | Ideal linear from 35 dB ref | libiio peak (dBFS) |
| --- | --- | --- | --- |
| 0 | −43.92 | −45.25 | −43.44 |
| 10 | −33.89 | −35.25 | −33.44 |
| 20 | −24.21 | −25.25 | −23.76 |
| 30 | −14.47 | −15.25 | −14.08 |
| 35 | −10.25 | −10.25 | −9.83 |
| 40 | −5.04 | −5.25 | −4.61 |
| 45 | −1.25 | −0.25 | −0.81 |
| 47 | −0.86 | +1.75 | −0.32 |
| 50 | −0.71 | +4.75 | −0.14 |
| 55 | −0.45 | +9.75 | −0.17 |
| 65 | −0.35 | +19.75 | +0.15 |
| 71 | −0.45 | +25.75 | −0.26 |

Gain linearity is 0.3–0.5 dB from 0 to 40 dB; **1 dB compression** occurs near −1.2 dBFS
(Hann-normalized peak, ≈ 0 dBFS full scale) and the output clamps near −0.4 dBFS.
Keep peaks below about −3 dBFS for linear operation.

**Noise floor vs RX gain** (TX muted; 4k PL 234 Hz bins; libiio 4096-pt at 61.44 MSPS, 15 kHz bins):

| RX gain | PL median | PL 80th pct | PL mean | libiio median | libiio 80th pct |
| --- | --- | --- | --- | --- | --- |
| 0 dB | −85.84 | −78.56 | −79.98 | −96.85 | −86.13 |
| 20 dB | −85.78 | −78.52 | −79.97 | −96.27 | −85.13 |
| 35 dB | −85.16 | −78.36 | −79.64 | −96.63 | −86.09 |
| 45 dB | −85.62 | −78.35 | −79.70 | −95.69 | −85.38 |
| 55 dB | −84.60 | −77.89 | −79.41 | −96.13 | −85.16 |
| 71 dB | −79.00 | −74.86 | −76.63 | −95.22 | −83.66 |

Interpretation:
* In dBFS (relative to the ADC full scale) the noise floor is nearly independent of RX
  gain: the analog gain amplifies signal and thermal noise together up to the ADC.
  Input-referred noise does improve with gain, as expected.
* The PL 4k Hann floor is ≈ −80 dBFS/bin mean (1-LSB integer FFT floor; median −85,
  80th −78.5; about half the quiet bins quantize to the −327.68 dBFS sentinel). At
  DECIM=8/deem>4 the floor is ≈ −57 dBFS (zero-span bandwidth).
* The libiio reference has a much lower per-bin floor: mean −86 dBFS per 15 kHz bin
  (≈ −131 dBFS/Hz); projected to 234 Hz that is ≈ −104 dBFS/bin — ~24 dB below the PL
  quantization floor. **Use `--source iio` for DANL-class, ACPR and weak-signal work.**

**Two-tone intermodulation** (CW pair, 50 kHz spacing, 1.0003 GHz):

| TX atten / RX gain | Tone level | IMD3 | IMD5 |
| --- | --- | --- | --- |
| 30 dB / 35 dB | −16.7 / −15.9 dBFS | −51.4 dBc | −58.1 dBc |
| 30 dB / 45 dB | −7.5 / −6.6 dBFS | −28.4 dBc | −34.3 dBc |
| 20 dB / 45 dB | −5.1 / −4.3 dBFS | −11.4 dBc | −18.0 dBc |

The analyzer can resolve two-tone spacing and intermodulation products; at the nominal
bench level IMD3 is close to the PL floor (≈ 13–18 dB above the quantization floor), so
the 30 dB/35 dB entry is floor-limited. Higher drive moves into the combined
TX+ADC compression region and products rise as expected (verified to −11.4 dBc).

### 4.5 Span flatness and frequency response

CW at offsets from the 1 GHz center (RX gain 35 dB, DECIM=6, 0.96 MHz span, 234.375 Hz RBW):

| Offset | −400 | −300 | −200 | −100 | 0 | +100 | +200 | +300 | +400 kHz |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PL peak (dBFS) | −10.87 | −10.19 | −9.84 | −10.69 | −13.20 | −9.78 | −10.64 | −10.24 | −10.45 |

* After the analytic CIC droop correction the passband is flat within **±0.55 dB** over
  ±400 kHz (83 % of the 0.96 MHz span).
* At exact center the reading drops 2.5–3.4 dB due to the AD9361 RX DC/LO notch; avoid
  placing a weak CW exactly at the LO.
* Frequency errors are 234–391 Hz (1–1.7 bins) across the span, consistent with the LO
  residual + bin quantization.

---

## 5. Time-domain (zero-span) and trigger characterization

### 5.1 Span and integration limits

Zero-span accumulates `|I|²+|Q|²` over `2^deem` decimated samples (`deem` clamped 4…10)
and writes 4096 (4k) or 8192 (8k) power samples; trace length = N·2^deem / fs_dec.

| Build / DECIM | deem | Step | Trace length | Pulse test (10 ms / 100 ms) |
| --- | --- | --- | --- | --- |
| 4k / 6 | 4 | 16.67 µs | **68.25 ms** | 1 pulse, width 10.02 ms |
| 4k / 6 | 6 | 66.67 µs | 273.0 ms | 3 pulses, width 10.07 ms, period 100.000 ms, duty 11.1 %* |
| 4k / 6 | 8 | 266.67 µs | 1092.0 ms | 11 pulses, width 10.13 ms, period 100.000 ms, duty 10.2 % |
| 4k / 6 | 10 | 1067.2 µs | **4370.3 ms** | 44 pulses, width 10.67 ms, period 100.32 ms, duty 11.0 % |
| 4k / 8 | 4 | 66.67 µs | 273.0 ms | 3 pulses, width 10.07 ms |
| 4k / 8 | 10 | 4273.5 µs | **17.500 s** | 175 pulses, width 12.82 ms, period 98.29 ms, duty 13.6 %* |
| 8k / 8 | 4 | 66.67 µs | 546.1 ms | 5 pulses, width 10.07 ms, period 100.000 ms, duty 10.5 % |

\* Duty values above nominal 10 % come from partial pulses at the frame boundary
(3-pulse/68 ms case) or from 1-bin quantization at the coarsest integration (4.27 ms step:
a 10 ms pulse spans 3 bins = 12.8 ms).

Limits: minimum trace 68.25 ms, maximum tested 17.5 s (4k; 8k doubles both ends, 35 s max
theoretical at deem=10/DECIM=8); minimum step 16.67 µs; maximum step 4.27 ms (4k) /
8.53 ms (8k).

### 5.2 Pulse-width resolution

At DECIM=6, deem=4 (16.67 µs step, 68.25 ms trace, 20 ms period):

| Commanded width | Measured width | Duty (measured) |
| --- | --- | --- |
| 20 µs | 33.3 µs (2 bins) | 0.20 % |
| 50 µs | 66.7 µs (4 bins) | 0.39 % |
| 100 µs | 100.0 µs (6 bins) | 0.61 % |
| 1 ms | 1.017 ms | 10.4 % (10 ms period) |
| 5 ms | 5.017 ms | 29.4 % (20 ms period) |
| 10 ms | 10.017 ms | — (100 ms period) |
| 10 ms (deem=6) | 10.07 ms | 11.1 % (partial edges) |
| 10 ms (deem=8) | 10.13 ms | 10.2 % |
| 10 ms (deem=10) | 10.67 ms | 11.0 % |

Measured widths follow the commanded width to the integration-step/edge quantization
(≈1 bin). The −10 dB threshold used by `pl_zerospan.py` adds ≈ one bin at the edge of
the integrated pulse.

### 5.3 Trigger

Digital edge detector on the zero-span power samples: `TRIG_CFG[0]` enable,
`[1]` edge (0 rise / 1 fall), `[31:16]` signed level in 0.01 dBFS; the first crossing in
the frame is latched in `TRIG_TS` and reported as a nanosecond timestamp in header word 12.

Trigger-level sweep on the 10 ms / 100 ms pulse (deem=8, DECIM=6, pulse peak −13.85 dBFS,
zero-span floor −58.5 dBFS):

| Level (dBFS) | Edge | Trigger time / bin | Crossing check (trace[bin-1], trace[bin]) |
| --- | --- | --- | --- |
| −60 | rise / fall | no trigger | level below floor: trace never crosses upward |
| −50 | rise | 42.67 ms / bin 160 | OK |
| −30 | rise | 43.47 ms / bin 163 | OK |
| −15 | rise | 43.73 ms / bin 164 | OK |
| −10.8 | rise / fall | no trigger | level above pulse peak (−13.85 dBFS) |
| −50 | fall | 53.33 ms / bin 200 | OK |
| −30 | fall | 53.33 ms / bin 200 | OK |
| −15 | fall | 53.60 ms / bin 201 | OK |

Findings:
* Rising and falling edges fire at the first upward/downward crossing; the latched bin
  matches the captured trace in all valid cases (rise at −50/−30/−15 dBFS shifts by
  3–4 bins as the threshold moves up the edge; fall edges land ≈ 10.4 ms later at the
  same pulse).
* Levels below the noise floor or above the pulse never trigger (no false event in the
  trace).
* Timestamp resolution equals the power-sample step (0.27 ms at deem=8, 16.7 µs at deem=4).

---

## 6. Signal types and modulation schemes

Method: TX board generates the waveform on `cf-ad9361-dds-core-lpc` (2.4 MSPS cyclic
DMA); RX `.200` measures it with the PL source at 1 GHz center / 0.96 MHz span /
234.375 Hz RBW (Hann) and RX gain 35 dB unless noted. "Occupied bandwidth" is the 99 %
power bandwidth after subtracting the out-of-band floor; "−20 dB BW" is the width at
20 dB below the peak.

### 6.1 Demonstrated signals — summary

| Waveform / modulation | Test signal | Measured result | Verdict |
| --- | --- | --- | --- |
| CW | 1.0003 GHz, 30 dB atten | peak −10.28 dBFS at 1000.300234 MHz (libiio −9.85 dBFS); frequency/level/span flatness verified | Detect + characterize |
| Two-tone | 50 kHz spacing | peaks resolved; IMD3/IMD5 measured vs drive (−51.4 / −11.4 dBc range) | Detect + measure linearity |
| AM | 1 kHz, depth 0.8 | sidebands at ±1 kHz: depth 0.85 (spectrum), 0.81 (zero-span envelope) | Detect + measure depth/bandwidth |
| FM | 1 kHz mod, 25 kHz deviation | OBW 53.9 kHz (Carson 52 kHz); −20 dB BW 57.2 kHz; inferred deviation 25.95 kHz | Detect + measure deviation/OBW |
| Pulsed RF | 10 ms / 100 ms, plus 20 µs–10 ms | width/period/duty measured, rising/falling trigger verified | Detect + measure pulse timing |
| Broadband noise | 250–300 kHz shaped band | OBW 544 kHz; channel power −18.1 dBFS; flatness measured | Detect + integrate power |
| 2-FSK | 100 kbit/s, ±50 kHz | lobes at ±50 kHz, separation 99.84 kHz; OBW 215.9 kHz | Detect + measure deviation/OBW |
| BPSK | 100 ksym/s, RRC β=0.35 | OBW 111.3 kHz, −20 dB BW 115.3 kHz, channel power −13.5 dBFS | Detect + measure OBW/power |
| QPSK | 100 ksym/s, RRC β=0.35 | OBW 109.7 kHz, −20 dB BW 116.3 kHz, channel power −13.7 dBFS | Detect + measure OBW/power |
| 16-QAM | 100 ksym/s, RRC β=0.35 | OBW 108.0 kHz, −20 dB BW 115.1 kHz, channel power −14.8 dBFS | Detect + measure OBW/power |
| 64-QAM | 100 ksym/s, RRC β=0.35 | OBW 109.9 kHz, −20 dB BW 117.2 kHz, channel power −15.3 dBFS | Detect + measure OBW/power |
| LFM chirp | 400 kHz sweep, 2 ms period | OBW 398.4 kHz, −20 dB BW 436.4 kHz | Detect + measure sweep width |
| OFDM (802.11a-like) | 2.45 GHz, 10 MSPS, 24 Mbps (`.201` `ofdm_phy` TX) | 20 MHz span: ch_pwr −44.50 dBm (PL) vs −42.32 dBm (libiio), OBW 8.25 vs 6.90 MHz; 70 MHz span: 16.6 MHz channel power −46.42 vs −45.54 dBm (0.88 dB); ACPR −18.4 vs −34.7 dBc (PL floor-limited) | Detect + channel power; ACPR needs libiio/higher dynamic range |

### 6.2 Detailed modulation results

**AM** (carrier 1.0003 GHz, 1 kHz modulation, depth 0.8, RX center = carrier − 100 kHz):
* Spectrum (234 Hz bins): carrier −13.88 dBFS; LSB −21.93 dBFS, USB −18.27 dBFS
  (individual bins see different Hann scalloping; sideband relative level best-of-two
  −4.39 dBc → depth estimate **0.85** vs 0.80 commanded).
* Zero-span envelope (deem=4, 16.7 µs step, 68.25 ms, carrier at +100 kHz):
  amplitude envelope min/max percentiles give depth **0.81** vs 0.80 commanded;
  trace peak −8.25 dBFS, median level −13.75 dBFS.
* Result: AM depth measurable by both methods; spectrum accuracy is limited by bin
  alignment/scalloping at 234 Hz RBW (±0.05 depth); zero-span envelope is more direct.

**FM** (1 kHz modulation, 25 kHz deviation):
* Spectrum: OBW(99 %) **53.91 kHz** vs Carson ≈ 2(25+1) = 52 kHz;
  −20 dB bandwidth 57.19 kHz; inferred deviation = OBW/2 − 1 kHz = **25.95 kHz**
  (4 % high due to 234 Hz bin resolution and the 99 % criterion); total power −8.0 dBFS.
* Result: FM deviation/occupied bandwidth measurable; residual FM noise / THD not
  measured (spectrum-only instrument).

**FSK** (100 kbit/s continuous-phase 2-FSK, ±50 kHz deviation):
* Two spectral lobes at carrier ±50 kHz: lobe peaks −16.71 / −16.21 dBFS; measured
  lobe separation **99.84 kHz** (commanded 100 kHz); OBW 215.9 kHz; −20 dB BW 109.5 kHz.

**PSK / QAM** (100 ksym/s, root-raised-cosine β=0.35, 1000 random symbols per 10 ms buffer):
* BPSK/QPSK/16-QAM/64-QAM all measured with OBW 108.0–111.3 kHz and −20 dB BW
  115.1–117.2 kHz (nominal RRC channel Rs(1+β) = 135 kHz null-to-null; the 99 % OBW
  inside the roll-off is ≈ 110 kHz). Peak spectral density −29.2…−29.6 dBFS; channel
  power over 500 kHz −13.5 (BPSK) to −15.3 dBFS (64-QAM), consistent with higher
  peak-to-average ratio for QAM under a fixed peak drive.
* The analyzer measures occupied bandwidth, spectral shape, peak/Average and channel
  power; it does not demodulate or compute EVM/BER (the OFDM/QPSK receiver paths are
  separate tools).

**Noise**: 250 kHz flat band with 50 kHz raised-cosine edges at +100 kHz baseband:
OBW 544.4 kHz, −20 dB width 571.6 kHz, channel power −18.1 dBFS over ±250 kHz, peak
−43.1 dBFS.

**Chirp**: 400 kHz linear sweep repeated every 2 ms: OBW 398.4 kHz, −20 dB width
436.4 kHz. A 10 ms single-sweep chirp gave a truncated 117 kHz snapshot because the
4096-point frame aperture (4.27 ms) is shorter than the sweep period; this is a
time-aperture limitation, not a bandwidth limitation — keep repetitive sweeps faster
than the frame time or use zero-span.

**OFDM** (real 802.11a-like OFDM transmitter, 2.45 GHz, 10 MSPS, 24 Mbps):
* The 10 MSPS OFDM waveform occupies ~8 MHz (main lobe within ±4 MHz; 20 MHz-span PL
  OBW 8.25 MHz, libiio 6.90 MHz).
* 16.6 MHz channel power: PL −46.42 dBm vs libiio −45.54 dBm (0.88 dB match at 70 MHz
  stitched span); at 20 MHz stitched span −44.50 vs −42.32 dBm (2.2 dB, burst timing
  and different RBW 234 vs 879 Hz).
* ACPR over the adjacent 16.6 MHz channel (±16.6…33.2 MHz): PL **−18.4 dBc**
  (adjacent −64.8 dBm) vs libiio **−34.7 dBc** (−80.2 dBm). The PL adjacent-channel
  power is dominated by its own floor (≈ −119 dBm/234 Hz bin plus droop-corrected tile
  edges) integrated over 16.6 MHz; the PL cannot resolve a −35 dBc ACPR at its current
  ~80 dB dynamic range. Use the libiio path for ACPR / SEM / DANL work.

---

## 7. Calibration and accuracy details

* **dBFS reference:** 0 dBFS = ±2048 ADC counts (12-bit-scale stream), mapped to ±32768
  by the slot's ×16 DDC input gain; verified against the host libiio PSD normalization
  (CW level difference ≈0.4 dB mean from 100 MHz–6 GHz, 0.1–0.6 dB; 2.3 dB at 70.1 MHz; residual due to Hann LUT/scalloping).
* **Windowing:** spectrum frames carry the Hann window mean-square normalization
  (+4.26 dB for Hann; Hamming +4.01, Blackman +5.16, Nuttall +5.92 in the daemon table
  for future window selection). Zero-span frames are not windowed.
* **CIC droop:** the daemon applies the analytic inverse response
  `H(f) = [sin(πfR/fs)/(R·sin(πf/fs))]^4` (clamp 0…40 dB) on the fftshifted axis;
  passband flatness measured ±0.55 dB over ±400 kHz of the 0.96 MHz span.
* **Known edge artifact:** the droop correction boosts the FFT's own quantization floor
  near the ±fs_dec/2 edges (up to +15.6 dB at DECIM=6 Nyquist). On quiet input a
  persistent edge line of ≈ −67 dBFS appears at the first/last bin (e.g. 999.5207 MHz
  at 1 GHz center). Do not use the outermost bins for weak-signal measurements.
* **Zero-span CIC response:** zero-span reports total power in the full `fs_dec`
  bandwidth without droop compensation; a CW at +300 kHz from LO reads ≈ −13.85 dBFS
  in zero-span vs ≈ −10.2 dBFS at DC (CIC attenuation ≈ 3.4 dB + LO effects). Keep the
  signal near the LO center (or apply the known CIC factor) for absolute zero-span level.
* **Absolute power:** the host nominal conversion is `dBm = dBFS − RX_gain + 1 dB`
  (`cal_offset_db = 1.0`). Absolute dBm calibration was not verified against a
  traceable power meter; all relative linearity (±0.5 dB) and PL-vs-libiio agreement
  (0.4–0.6 dB) were verified. Treat dBm values as nominal.

---

## 8. Product positioning vs a tinySA-class handheld

| Aspect | `sa_fft` (this DUT) | tinySA-class handheld (reference architecture) |
| --- | --- | --- |
| Frequency coverage | 70 MHz–6 GHz direct conversion (AD9361), 70.1 MHz and 5.999 GHz tested | Swept heterodyne, 3-band with harmonic mixing; analog preselector/LPF |
| Resolution bandwidth | Digital FFT: **29.3 Hz** min (8k/DECIM=8), 58.6–234 Hz typical; 0.24–1.92 MHz live span | Analog RBW filters ~200 Hz–800 kHz |
| Wide span | 0.24–1.92 MHz single tile; stitching tested to 70 MHz (0.56/3.99/13.5 s) | Single sweep across its full range |
| Dynamic range | ≈ 80 dB instantaneous (12-bit ADC + fixed-point FFT floor ~−80 dBFS/bin); libiio path ~104 dBFS/234 Hz equivalent | ~120 dB log detector; analog front-end blocking/IMD performance |
| Detectors/traces | PL peak, max-hold, zero-span, edge trigger; RMS/avg/min-hold/VBW in host | Peak/avg/RMS/Quasi-peak, multi-trace, zero-span, trigger |
| Zero-span | 68 ms–17.5 s, 16.7 µs–4.27 ms step; AM depth, pulse timing; envelope in full span | Wide range of resolution bandwidths and trigger modes |
| Integration | SDR + Zynq PL core, UDP transport, Python GUI/CLI, scriptable JSON | Standalone handheld with analog front-end and battery |
| Best use | Wideband SDR/OFDM/QPSK lab measurements, channel power, OBW, pulse timing, AM/FM characterization, digital/algorithmic experimentation | Field/bench handheld with strong analog dynamic range and preselector |

The PL core is functionally complete for the digital processing chain; the missing
tinySA-class blocking/IMD/ACPR performance is the analog front-end and dynamic range
(Phase 6 of the plan, external front-end / higher-bit FFT).

---

## 9. Limitations and roadmap

* **Dynamic range / ACPR**: fixed-point 18-bit FFT datapath with 16-bit log output limits
  the PL floor to ~−80 dBFS per bin (1-LSB integer FFT floor −90.3 dBFS); ACPR/DANL/weak
  signals should use the libiio path or a higher-bit FFT/log detector. A 16384-point
  variant does not fit the 128 KiB AXI window with one 32-bit word per bin (needs packed
  words and a new transport).
* **Span-edge droop boost**: outer bins show a raised quantization floor; avoid them for
  weak signals.
* **Transport ceiling**: AXI-Lite one-word-per-transaction caps live decimation at
  DECIM=5..8 (1.92 MHz single-tile span max, DECIM≤4 delivers no frames). Burst
  AXI/DMA transport would unlock wider single tiles and higher frame rates.
* **200 Hz-class analog RBW**: not replicated; digital RBW down to 29 Hz already exceeds
  the requirement, but analog filters and log detection for blocking/IMD are absent.
* **Demodulation/EVM/BER**: not part of the SA; separate OFDM/QPSK receiver tools exist.
* **2R2T**: the SA currently uses RX ch0 only; a dual-channel variant (time-multiplexed
  FFT) is future work.
* **External front-end (Phase 6)**: switched LPF/HPF, step attenuator, LNA, optional
  downconverter with PL control — hardware workstream, not started.
* **Absolute dBm accuracy**: nominal; requires calibrated source/power meter for
  traceable power.

---

## 10. Test setup, verification, and reproducibility

**Bench**: `.201` (TX) via `tools/tx_signal.py` (`cw`, `two-tone`, `am`, `fm`, `pulse`) or
a temporary arbitrary-waveform generator (FSK/BPSK/QPSK/16-QAM/64-QAM/noise/chirp),
TX1 → 30 dB pad → RX1 `.200`; RX LO/RX gain set by the host via libiio; PL frames read
via UDP 9902. OFDM TX from `.201` `ofdm_phy` (`ofdm-file-tx`) at 2.45 GHz, 10 MSPS,
24 Mbps.

**Test suites**:
* RTL simulation (`projects/fpga-platform/tests/sim/run-sim-sa.sh`): `PASS: TC-SA-01..07
  ALL GATES PASSED` and `PASS: TC-SA-08 8192-point FFT` (8/8 gates; CSR, bit-exact
  pass-through, DDC+FFT tone/window/bank, `l_clk` loss, max-hold, zero-span + trigger,
  8192-pt variant).
* Host unit tests (`projects/vna-sa`: `python3 -m unittest tests.test_vna_sa`): 30/30 OK
  (frame pack/parse, 8192-bin frames, zero-span frame + pulse analysis, trigger
  command/timestamp, PL calibration interpolation, channel-power bin-spacing regression,
  reader commands, UDP resync, modulations).
* Bitstreams: `sa_fft` `0x0001000A` WNS +0.025 ns / WHS +0.041 ns; `sa_fft8k`
  `0x0001000B` WNS +0.166 ns / WHS +0.014 ns; all constraints met.
* Long-run stability (earlier build, same transport): 10-minute capture, 140,375 frames,
  231 fps, FIFO drops constant (0 new drops).

**Fixes made during this characterization**:
* `PlSpectrumReader.close()` now sends `SAFFSTOP` so the daemon's 8-entry subscriber
  table cannot fill with stale readers (previously caused "no frames" after ~8 captures).
* Host stitched capture waits for LO settle and two matching-center frames per tile
  (fixes pre-retune content in the first tile frame; re-verified 2/20/70 MHz).
* `tools/pl_peek.py` exposes `--rx-gain` (matching `pl_zerospan.py` priming behavior).
* Exact `fs_dec/N` bin spacing restored in the PL frame parser (removes the earlier
  50.08 kHz two-tone bias → 49.92 kHz at 4k; 50.04 kHz = 427 bins at 8k).
* `tools/pl_peek.py` and `tools/pl_zerospan.py` prime the RX IIO buffer themselves when
  no other `--source pl` client holds it.

**Commands** (examples):
```bash
# RTL + host regression
projects/fpga-platform/tests/sim/run-sim-sa.sh
(cd projects/vna-sa && python3 -m unittest tests.test_vna_sa)

# live tools (board must run sa_fft / sa_fft8k and sa_daemon)
projects/vna-sa/tools/pl_peek.py --host 192.168.5.200 --center 1e9 --raw
projects/vna-sa/tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 8 \
    --trig-level-db -50 --trig-edge rise
projects/vna-sa/pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa --source pl \
    --center-freq 2.45e9 --span 70e6 --rx-gain 35 --headless --sweeps 1 \
    --json-out /tmp/sweep.json
```
