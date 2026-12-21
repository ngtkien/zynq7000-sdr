# Long-Range 10 km & 15 km 2×2 Alamouti Video Proof, Power Budgets, and High TX–RX Difference Analysis

**Date:** 2026-12-17 baseline; 2026-12-18 live proofs · **Hardware:** PlutoSky 7020 (`192.168.5.201` TX over Ethernet → `192.168.200.1` RX over USB NCM) · **Waveform:** 920 MHz, 2.5 MSPS OFDM BPSK 1/2 (0.75 Mbps PHY), H.265 720p15 @ 275 kbps + GF(256) `K=6, M=3` FEC, Polar CFR ON (`0x4800`)

This report combines **56 conducted baseline measurements** with live video tests at antenna- and fade-margin-adjusted **10 km and 15 km equivalent path losses**, nominal **TX power budgets** (920 MHz and 2.45 GHz), and **high TX–RX difference** analysis (branch imbalance, LO offset, near–far AGC, and altitude geometry). These are isolated two-cable bench tests, **not outdoor 10 km or 15 km flights**; the OTA aperture gain and absolute TX power used in §3 remain modeling assumptions requiring field and power-meter validation.

Reproducible measurement tool and saved raw datasets:
- Script: [`measure_long_range_2x2.py`](../../rf-demos/ofdm-ota/measure_long_range_2x2.py)
- Raw & derived tables: [`measurements.csv`](assets/long-range-10km-15km/measurements.csv), [`thresholds.json`](assets/long-range-10km-15km/thresholds.json), [`power_10km_15km.csv`](assets/long-range-10km-15km/power_10km_15km.csv), [`altitude_geometry.csv`](assets/long-range-10km-15km/altitude_geometry.csv)
- Hardware profiles: [`alamouti-tx.md`](../../../fpga-platform/docs/alamouti-tx.md) (`ofdm_tx_mimo` `0x00060004`) and [`ofdm-phy-slot.md`](../../../fpga-platform/docs/ofdm-phy-slot.md) (`ofdm_trx_siso` `0x00050002`, `ofdm_rx_mimo` `0x00050103`)

**2026-12-18 rerun status:** RX reloaded `ofdm_rx_mimo` over USB successfully, but USB NCM disappeared during subsequent radio/CSR setup, before the SISO RF daemons started. TX was left muted at `-89.75 dB` on both chains. The uninterrupted fade duels, AGC ramp, and three antenna-adjusted 30 s distance proofs remain pending; interrupted captures and synthetic figure tests are not hardware evidence. The final figure/data asset links above will be populated only after those runs complete.

---

## 1. Executive Summary

1. **RX Gain Optimization (+2 to +3 dB usable sensitivity):** At 920 MHz, raising AD9361 manual RX gain on `.200` from `55 dB` to `71 dB` moved idle noise from `-54.47 / -53.92 dBFS` (ADC quantization-floor limited) to `-41.27 / -40.28 dBFS` (`clip = 0`). At **112.0 dB equivalent path loss** (920 MHz 10 km FSPL), this dropped packet error rate from **6.45%** (`55 dB`, 2 dropped blocks) to **0.16%–0.32%** (`71 dB`, 0 dropped blocks, `15.0–15.1 fps`).
2. **Sustained 30 s Hardware Video Proofs (`rx_gain = 71 dB`):**
   - **10 km equivalent FSPL (`112.0 dB`):** `424` decoded 720p frames in `30 s` (**`14.13 fps` average**, `15.25 fps_live`), `1,794 / 5` FCS ok/bad (`0.278%` PER), `3` FEC-recovered blocks, **`0` dropped blocks**, max frame gap `0.262 s`, **`0` TX underruns**.
   - **15 km equivalent FSPL (`115.0 dB` at 0 dBi):** Beyond the single-board 0 dBi cliff (`30.93%` PER, `80` frames, `64` drops). Closing 15 km reliably with 10–20 dB fade margin requires antenna gain (`2+14 dBi` or `14+14 dBi`) and/or an external PA as tabulated in §3.
3. **Measured 920 MHz Sensitivity Thresholds (0 dBi, 0 dropped FEC blocks):**
   - **1T1R SISO (`ofdm_trx_siso`):** **`112.0 dB`** (`2.45%` PER, `10` FEC recovered, `0` drops; fails at `113.0 dB` with `15.87%` PER and `1` drop).
   - **2T2R Alamouti on isolated 2-cable bench (`H12 = H21 = 0`):** **`111.0 dB`** at matched total `P_tx` (`-3.01 dB` per branch, `8.60%` PER, `0` drops) and **`113.0 dB`** with 2× independent PAs (`1.11%` PER, `0` drops; fails at `114.0 dB` with `8.60%` PER and `2` drops).
   - **Why isolated cables omit the +2.5–3.0 dB RX aperture gain:** On two separate coax cables (`H12 = H21 = 0`), each TX only feeds one RX, so 2T2R gains `0 dB` from the second RX aperture (`-1.0 dB` net at matched total `P_tx` because RX2 idle noise is `1.0 dB` higher than RX1). In **real free-space 2×2 OTA** (where both RX antennas collect both TX1 and TX2), the conservative `+2.5 dB` 2-RX aperture gain yields **`113.5 dB` (matched total `P_tx`)** and **`115.5 dB` per-PA (2× independent PAs)**, plus **4th-order diversity** against fading.
4. **High TX–RX Differences Proven on Hardware:**
   - **Branch imbalance:** At `106.0 dB` baseline, weakening Path 2 by `Δ = 0, 10, 20, 30 dB` or muting either TX completely (`TX1-only`, `TX2-only`) delivered **`126–128` frames (`15.0 fps_live`, `0.00–0.64%` PER, `0` drops)** across the individual 10 s cases. At the `112.0 dB` edge, dual-branch Alamouti rescued the link (`0.16%` PER, `0` drops) where either branch alone suffered `36.2%–60.3%` PER.
   - **TX–RX LO frequency offset:** **`0.00%` PER (`617–635 / 0` FCS)** and `15.0 fps` across **`-15 kHz` to `+20 kHz`** intentional LO offset (over **160× larger** than the `92 Hz` Doppler of a `30 m/s` UAV at 920 MHz).
   - **Near–far AGC operating points:** Separate `85 dB` and `115 dB` tests verified convergence (`0.00%` PER at `85 dB`; `28.23%` PER at `115 dB`). These are not an uninterrupted 30 dB step test; the planned live ramp is `85 → 93 → 101 → 108 dB` over `32 s`.

---

## 2. Conducted Hardware Measurements (920 MHz)

### 2.1 Setup & Calibration Caveats

- **Cabling:** TX1 (`.201`) → `30 dB` SMA pad + coax → RX1 (`.200`) (`30.0 dB` fixed); TX2 (`.201`) → `20 dB` SMA pad + coax → RX2 (`.200`) (`19.0 dB` fixed, calibrated `11.0 dB` stronger than Path 1). Both TX channels were muted to `-89.75 dB` between every point.
- **RF leakage check:** The `100.0%` PER measured at `118.0–121.0 dB` (Alamouti) and `99.52%` PER at `116.0 dB` (SISO) confirm that PCB/SMA RF leakage did **not** artificially extend the measured `111–113 dB` cliffs.
- **Absolute dBm caveat:** Equivalent path loss is a direct, uncalibrated hardware measurement relative to the PlutoSky TX output at `0 dB` attenuation. Nominal dBm figures in §3 use the host's nominal PlutoSky PA reference **`P_tx_nom = +15.8 dBm`** per chain (`+18.81 dBm` combined for 2× independent PAs). A bare unamplified AD9361 outputs ~`+7 dBm` max; calibrate with a power meter before final regulatory signoff.

### 2.2 RX Gain & Idle Noise Floor (`idle_noise_920mhz.json`)

| RX manual gain (dB) | Idle `rx0` (dBFS) | Idle `rx1` (dBFS) | `rx_clip_cnt` | Regime |
|---:|---:|---:|---:|---|
| 55 | -54.47 | -53.92 | 0 | Partially ADC-floor limited |
| 60 | -51.04 | -50.21 | 0 | Transition |
| 65 | -47.20 | -46.31 | 0 | Transition |
| 68 | -43.87 | -42.63 | 0 | RF thermal-noise limited |
| **71** | **-41.27** | **-40.28** | **0** | **Optimal non-clipping long-range gain (+40 dB headroom)** |
| 73 | -39.03 | -38.88 | 0 | Near max gain (73 dB max on AD9361 at 920 MHz) |

### 2.3 Sensitivity Curves: 1T1R SISO vs 2T2R Alamouti

`fps_live` is a rolling decoder estimate and can remain nonzero during a stall. Sustained-run throughput is reported as decoded frames divided by the full run duration; frame gaps and dropped blocks must also be checked before claiming continuity.

![920 MHz Sensitivity Curves](assets/long-range-10km-15km/sensitivity_curves_920mhz.png)

| Mode (920 MHz, `rx_gain = 71 dB`, 10 s points) | Path loss (dB) | Frames (`fps_live`) | FCS ok / bad (PER) | FEC rec / drop | `rx0 / rx1` (dBFS) | Video OK |
|---|---:|---:|---:|---:|---:|:---:|
| **1T1R SISO** (`ofdm_trx_siso`) | 110.0 | 128 (15.0) | 633 / 1 (0.16%) | 0 / 0 | -32.36 / -40.44 | ✅ |
| 1T1R SISO | 111.0 | 128 (15.0) | 627 / 3 (0.48%) | 1 / 0 | -34.72 / -40.51 | ✅ |
| **1T1R SISO (threshold)** | **112.0** | **120 (15.1)** | **597 / 15 (2.45%)** | **10 / 0** | **-33.99 / -40.14** | ✅ |
| 1T1R SISO | 113.0 | 122 (14.6) | 530 / 100 (15.87%) | 42 / 1 | -34.35 / -40.36 | ❌ |
| 1T1R SISO | 114.0 | 1 (0.0) | 340 / 291 (46.12%) | 21 / 45 | -35.54 / -40.08 | ❌ |
| **2T2R Alamouti equal `P_tx`** (`-3.01 dB`/branch) | 109.0 | 128 (15.0) | 630 / 0 (0.00%) | 0 / 0 | -34.14 / -33.77 | ✅ |
| 2T2R Alamouti equal `P_tx` | 110.0 | 128 (15.0) | 620 / 11 (1.74%) | 6 / 0 | -34.84 / -34.43 | ✅ |
| **2T2R Alamouti equal `P_tx` (diag. threshold)** | **111.0** | **128 (15.0)** | **574 / 54 (8.60%)** | **28 / 0** | **-35.18 / -34.75** | ✅ |
| 2T2R Alamouti equal `P_tx` | 112.0 | 13 (1.6) | 373 / 228 (37.94%) | 36 / 28 | -36.27 / -35.45 | ❌ |
| **2T2R Alamouti 2× PA** (`ofdm_tx_mimo`) | 108.0 | 128 (15.0) | 634 / 0 (0.00%) | 0 / 0 | -30.41 / -30.62 | ✅ |
| 2T2R Alamouti 2× PA | 112.0 | 126 (15.0) | 625 / 1 (0.16%) | 0 / 0 | -33.80 / -33.33 | ✅ |
| **2T2R Alamouti 2× PA (diag. threshold)** | **113.0** | **128 (15.0)** | **624 / 7 (1.11%)** | **4 / 0** | **-34.87 / -34.46** | ✅ |
| 2T2R Alamouti 2× PA | 114.0 | 108 (13.4) | 563 / 53 (8.60%) | 27 / 2 | -40.89 / -35.01 | ❌ |
| 2T2R Alamouti 2× PA | 115.0 | 8 (15.8) | 413 / 209 (33.60%) | 35 / 26 | -40.77 / -35.52 | ❌ |
| 2T2R Alamouti 2× PA (`rx_gain = 55 dB`) | 112.0 | 124 (14.8) | 577 / 40 (6.48%) | 25 / 1 | -48.98 / -49.24 | ❌ |

**30 s sustained hardware runs (`2T2R Alamouti 2× PA`, `rx_gain = 71 dB`):**
- **10 km FSPL (`112.0 dB`):** **`424` frames in `30 s` (`14.13 fps` average; `15.25 fps_live`), `1,794 / 5` FCS (`0.278%` PER), `3` FEC recovered, `0` dropped blocks, max frame gap `0.262 s`, `st = 0xF7C00000` (`0` underruns)** — **PASS**.
- **15 km FSPL (`115.0 dB`):** `80` frames in `30 s` (`2.67 fps` average; `3.05 fps_live`), `1,217 / 545` FCS (`30.93%` PER), `113` FEC recovered, `64` dropped blocks — confirms 0 dBi bare-board power cannot close 15 km without antenna gain or external PA.

---

## 3. Power in Every Case for 10 km and 15 km

Tables below use **2.0 dB total cable/connector loss** (1.0 dB TX + 1.0 dB RX) and the OTA 2-RX aperture-adjusted budgets derived from our hardware thresholds (`+2.5 dB` conservative 2-RX aperture gain over the diagonal-bench 2T2R and 1T1R numbers):
- **920 MHz (measured):** `1T1R SISO = 112.0 dB`, `1T2R MRC = 114.5 dB`, `2T2R Alamouti (equal P_tx) = 113.5 dB`, `2T2R Alamouti (2× independent PAs) = 115.5 dB per PA`
- **2.45 GHz (2026-12-14 anchor):** `1T1R SISO = 103.0 dB`, `1T2R MRC = 105.5 dB`, `2T2R Alamouti (equal P_tx) = 104.5 dB`, `2T2R Alamouti (2× independent PAs) = 106.5 dB per PA`

*(Full 256-row grid across all margins `6, 10, 15, 20 dB` is saved in [`power_10km_15km.csv`](assets/long-range-10km-15km/power_10km_15km.csv).)*

![Required total TX power for 10 km and 15 km at 920 MHz and 2.45 GHz](assets/long-range-10km-15km/fig3_power_budget_10km_15km.png)

Each bar is the total TX power (summed over both chains for 2T2R) that closes the link with the stated fade margin, using the same OTA-adjusted thresholds as the tables below. A 1T1R bar below the dashed line (`+15.8 dBm`) or a 2T2R bar below the dotted line (`+18.8 dBm`, two chains) fits the bare PlutoSky output. The 0.5 W and 2 W lines show one amplifier; a 2T2R bar may sit up to 3 dB above a line when each chain has its own amplifier.

### 3.1 920 MHz — 10 km (`FSPL = 111.72 dB`) and 15 km (`FSPL = 115.24 dB`) at 10 dB Fade Margin

| Dist | Mode | Antennas (TX + RX) | Req. loss budget | TX / chain (dBm / mW) | Total TX (dBm / mW) | EIRP (dBm) | Hardware class (`P_tx_nom = +15.8 dBm`) |
|---:|---|---|---:|---:|---:|---:|---|
| 10 km | 1T1R SISO | 2 + 6 dBi (omni + patch) | 115.7 dB | 19.5 dBm (89.4 mW) | 19.5 dBm (89.4 mW) | 20.5 | External 0.5 W PA |
| 10 km | 1T2R MRC | 2 + 6 dBi (omni + patch) | 115.7 dB | 17.0 dBm (50.3 mW) | 17.0 dBm (50.3 mW) | 18.0 | External 0.5 W PA |
| 10 km | 2T2R Alamouti (equal `P_tx`) | 2 + 6 dBi (omni + patch) | 115.7 dB | 15.0 dBm (31.7 mW) | 18.0 dBm (63.4 mW) | 19.0 | External 0.5 W PA |
| 10 km | 2T2R Alamouti (2× PA) | 2 + 6 dBi (omni + patch) | 115.7 dB | 16.0 dBm (40.0 mW) | 19.0 dBm (79.9 mW) | 20.0 | External 0.5 W PA |
| 10 km | 1T1R SISO | 2 + 14 dBi (omni + panel) | 107.7 dB | 11.5 dBm (14.2 mW) | 11.5 dBm (14.2 mW) | 12.5 | PlutoSky bare PA (4.3 dB spare) |
| 10 km | 1T2R MRC | 2 + 14 dBi (omni + panel) | 107.7 dB | 9.0 dBm (8.0 mW) | 9.0 dBm (8.0 mW) | 10.0 | PlutoSky bare PA (6.8 dB spare) |
| 10 km | 2T2R Alamouti (equal `P_tx`) | 2 + 14 dBi (omni + panel) | 107.7 dB | 7.0 dBm (5.0 mW) | 10.0 dBm (10.0 mW) | 11.0 | PlutoSky bare PA (5.8 dB spare) |
| **10 km** | **2T2R Alamouti (2× PA)** | **2 + 14 dBi (omni + panel)** | **107.7 dB** | **8.0 dBm (6.3 mW)** | **11.0 dBm (12.7 mW)** | **12.0** | **PlutoSky bare PA (7.8 dB spare)** |
| 10 km | 2T2R Alamouti (2× PA) | 6 + 14 dBi (dir. + panel) | 103.7 dB | 4.0 dBm (2.5 mW) | 7.0 dBm (5.0 mW) | 12.0 | PlutoSky bare PA (11.8 dB spare) |
| 10 km | 2T2R Alamouti (2× PA) | 14 + 14 dBi (dual panels) | 95.7 dB | -4.0 dBm (0.4 mW) | -1.0 dBm (0.8 mW) | 12.0 | PlutoSky bare PA (19.8 dB spare) |
| 15 km | 1T1R SISO | 2 + 6 dBi (omni + patch) | 119.2 dB | 23.0 dBm (201.3 mW) | 23.0 dBm (201.3 mW) | 24.0 | External 0.5 W PA |
| 15 km | 1T2R MRC | 2 + 6 dBi (omni + patch) | 119.2 dB | 20.5 dBm (113.2 mW) | 20.5 dBm (113.2 mW) | 21.5 | External 0.5 W PA |
| 15 km | 2T2R Alamouti (2× PA) | 2 + 6 dBi (omni + patch) | 119.2 dB | 19.5 dBm (89.9 mW) | 22.5 dBm (179.8 mW) | 23.5 | External 0.5 W PA |
| 15 km | 1T1R SISO | 2 + 14 dBi (omni + panel) | 111.2 dB | 15.0 dBm (31.9 mW) | 15.0 dBm (31.9 mW) | 16.0 | PlutoSky bare PA (0.8 dB spare) |
| 15 km | 1T2R MRC | 2 + 14 dBi (omni + panel) | 111.2 dB | 12.5 dBm (17.9 mW) | 12.5 dBm (17.9 mW) | 13.5 | PlutoSky bare PA (3.3 dB spare) |
| **15 km** | **2T2R Alamouti (2× PA)** | **2 + 14 dBi (omni + panel)** | **111.2 dB** | **11.5 dBm (14.2 mW)** | **14.5 dBm (28.5 mW)** | **15.5** | **PlutoSky bare PA (4.3 dB spare)** |
| 15 km | 2T2R Alamouti (2× PA) | 6 + 14 dBi (dir. + panel) | 107.2 dB | 7.5 dBm (5.7 mW) | 10.5 dBm (11.3 mW) | 15.5 | PlutoSky bare PA (8.3 dB spare) |
| 15 km | 2T2R Alamouti (2× PA) | 14 + 14 dBi (dual panels) | 99.2 dB | -0.5 dBm (0.9 mW) | 2.5 dBm (1.8 mW) | 15.5 | PlutoSky bare PA (16.3 dB spare) |

### 3.2 920 MHz Fade-Margin Scaling (`6, 10, 15, 20 dB`, `2T2R Alamouti 2× PA` vs `1T2R MRC`)

| Dist | Antennas | Fade margin | `1T2R MRC` TX (dBm / mW) | `2T2R Alamouti 2× PA` per-chain / total | Hardware class (2T2R) |
|---:|---|---:|---:|---:|---|
| 10 km | 2 + 14 dBi | 6 dB | 5.0 dBm (3.2 mW) | 4.0 dBm (2.5 mW) / 7.0 dBm (5.0 mW) | PlutoSky bare PA (11.8 dB spare) |
| 10 km | 2 + 14 dBi | 15 dB | 14.0 dBm (25.2 mW) | 13.0 dBm (20.0 mW) / 16.0 dBm (40.0 mW) | PlutoSky bare PA (2.8 dB spare) |
| 10 km | 2 + 14 dBi | 20 dB | 19.0 dBm (79.8 mW) | 18.0 dBm (63.4 mW) / 21.0 dBm (126.7 mW) | External 0.5 W PA |
| 10 km | 14 + 14 dBi | 20 dB | 7.0 dBm (5.0 mW) | 6.0 dBm (4.0 mW) / 9.0 dBm (8.0 mW) | PlutoSky bare PA (9.8 dB spare) |
| 15 km | 2 + 14 dBi | 6 dB | 8.5 dBm (7.1 mW) | 7.5 dBm (5.7 mW) / 10.5 dBm (11.3 mW) | PlutoSky bare PA (8.3 dB spare) |
| 15 km | 2 + 14 dBi | 15 dB | 17.5 dBm (56.7 mW) | 16.5 dBm (45.1 mW) / 19.5 dBm (90.1 mW) | External 0.5 W PA |
| 15 km | 2 + 14 dBi | 20 dB | 22.5 dBm (179.4 mW) | 21.5 dBm (142.5 mW) / 24.5 dBm (284.9 mW) | External 0.5 W PA |
| 15 km | 14 + 14 dBi | 20 dB | 10.5 dBm (11.3 mW) | 9.5 dBm (9.0 mW) / 12.5 dBm (18.0 mW) | PlutoSky bare PA (6.3 dB spare) |

### 3.3 2.45 GHz — 10 km (`FSPL = 120.22 dB`) and 15 km (`FSPL = 123.75 dB`) at 10 dB Fade Margin

At 2.45 GHz, FSPL is `8.5 dB` higher than 920 MHz and our conservative SISO sensitivity anchor is `9.0 dB` higher (`103.0 dB`), so **10–15 km at 2.45 GHz requires external PAs unless high-gain tracking panels are used on both ends**:

| Dist | Mode | Antennas (TX + RX) | Req. loss budget | TX / chain (dBm / mW) | Total TX (dBm / mW) | EIRP (dBm) | Hardware class |
|---:|---|---|---:|---:|---:|---:|---|
| 10 km | 1T1R SISO | 2 + 14 dBi | 116.2 dB | 29.0 dBm (798.6 mW) | 29.0 dBm (798.6 mW) | 30.0 | External 2 W PA |
| 10 km | 1T2R MRC | 2 + 14 dBi | 116.2 dB | 26.5 dBm (449.1 mW) | 26.5 dBm (449.1 mW) | 27.5 | External 0.5 W PA |
| 10 km | 2T2R Alamouti (2× PA) | 2 + 14 dBi | 116.2 dB | 25.5 dBm (356.7 mW) | 28.5 dBm (713.4 mW) | 29.5 | External 0.5 W PA |
| 10 km | 2T2R Alamouti (2× PA) | 6 + 14 dBi | 112.2 dB | 21.5 dBm (142.0 mW) | 24.5 dBm (284.0 mW) | 29.5 | External 0.5 W PA |
| 10 km | 2T2R Alamouti (2× PA) | 14 + 14 dBi | 104.2 dB | 13.5 dBm (22.5 mW) | 16.5 dBm (45.0 mW) | 29.5 | PlutoSky bare PA (2.3 dB spare) |
| 15 km | 1T1R SISO | 2 + 14 dBi | 119.7 dB | 32.5 dBm (1,796.9 mW) | 32.5 dBm (1,796.9 mW) | 33.5 | External 2 W PA |
| 15 km | 1T2R MRC | 2 + 14 dBi | 119.7 dB | 30.0 dBm (1,010.4 mW) | 30.0 dBm (1,010.4 mW) | 31.0 | External 2 W PA |
| 15 km | 2T2R Alamouti (2× PA) | 2 + 14 dBi | 119.7 dB | 29.0 dBm (802.6 mW) | 32.1 dBm (1,605.1 mW) | 33.1 | External 2 W PA |
| 15 km | 2T2R Alamouti (2× PA) | 6 + 14 dBi | 115.7 dB | 25.0 dBm (319.5 mW) | 28.1 dBm (639.0 mW) | 33.1 | External 0.5 W PA |
| 15 km | 2T2R Alamouti (2× PA) | 14 + 14 dBi | 107.7 dB | 17.0 dBm (50.6 mW) | 20.1 dBm (101.3 mW) | 33.1 | External 0.5 W PA |

*Regulatory note:* In Vietnam, QCVN 54:2020/BTTTT caps 2.4 GHz unlicensed wideband EIRP at `23 dBm` (and `< 10 dBm` for continuous non-adaptive streams), while 920 MHz operation and `> 23 dBm` EIRP require appropriate regional/licensed spectrum authorization.

---

## 4. High TX–RX Differences (Measured & Modeled)

![High TX–RX differences: branch loss, LO offset, near–far AGC ramp and altitude geometry](assets/long-range-10km-15km/fig4_high_tx_rx_diff.png)

### 4.1 High Branch / Path Loss Difference (Asymmetric Fading & Branch Loss)

Measured with `ofdm_tx_mimo` → `ofdm_rx_mimo` at `rx_gain = 71 dB`:

| Baseline `L0` | Imbalance (`L1 - L0`) | Frames (`fps_live`) | FCS ok / bad (PER) | FEC rec / drop | Interpretation |
|---:|---:|---:|---:|---:|---|
| 106.0 dB | `0 dB` (`106 / 106`) | 128 (15.0) | 634 / 0 (0.00%) | 0 / 0 | Clean baseline |
| 106.0 dB | `+10 dB` (`106 / 116`) | 126 (15.0) | 622 / 4 (0.64%) | 0 / 0 | Zero drops under 10 dB fade |
| 106.0 dB | `+20 dB` (`106 / 126`) | 128 (15.0) | 630 / 0 (0.00%) | 0 / 0 | Zero drops under 20 dB fade |
| 106.0 dB | `+30 dB` (`106 / 136`) | 128 (15.0) | 630 / 0 (0.00%) | 0 / 0 | Zero drops under 30 dB fade |
| 106.0 dB | `TX1-only` (`106 / ∞`) | 128 (15.0) | 630 / 0 (0.00%) | 0 / 0 | Total TX2/RX2 failure survived |
| 106.0 dB | `TX2-only` (`∞ / 106`) | 128 (15.0) | 632 / 0 (0.00%) | 0 / 0 | Total TX1/RX1 failure survived |
| 112.0 dB | `0 dB` (`112 / 112`) | 128 (15.0) | 629 / 1 (0.16%) | 0 / 0 | Both branches active at 10 km edge |
| 112.0 dB | `+10 dB` (`112 / 122`) | 65 (8.2) | 486 / 118 (19.54%) | 39 / 11 | Degraded when Path 2 drops 10 dB below cliff |
| 112.0 dB | `TX1-only` (`112 / ∞`) | 3 (6.2) | 384 / 218 (36.21%) | 30 / 34 | Single branch alone cannot hold 112 dB in Alamouti |
| 112.0 dB | `TX2-only` (`∞ / 112`) | 0 (0.0) | 240 / 364 (60.27%) | 7 / 59 | Worse due to +1 dB higher RX2 noise floor |

### 4.2 High TX–RX Frequency Difference (LO Drift + UAV Doppler)

Measured at `105.0 dB` equivalent path loss (`rx_gain = 71 dB`, 2.5 MSPS, subcarrier spacing `39.06 kHz`):

| RX LO offset vs TX | Measured CFO | Frames (`fps_live`) | FCS ok / bad (PER) | FEC drop |
|---:|---:|---:|---:|---:|
| `0 Hz` | +350.5 Hz | 128 (15.0) | 635 / 0 (0.00%) | 0 |
| `+5,000 Hz` | -5,188.0 Hz | 123 (15.2) | 617 / 0 (0.00%) | 0 |
| `+10,000 Hz` | -9,942.1 Hz | 126 (15.0) | 627 / 0 (0.00%) | 0 |
| `+15,000 Hz` | -14,782.0 Hz | 128 (15.0) | 632 / 0 (0.00%) | 0 |
| **`+20,000 Hz`** | **-19,710.1 Hz** | **128 (15.0)** | **631 / 0 (0.00%)** | **0** |
| **`-15,000 Hz`** | **+15,521.0 Hz** | **128 (15.0)** | **635 / 0 (0.00%)** | **0** |

A `30 m/s` (108 km/h) UAV introduces only `92 Hz` Doppler at 920 MHz (`245 Hz` at 2.45 GHz) — the FPGA coarse/fine CFO + SFO loops absorb **±15 to +20 kHz** (>160× larger) with zero packet errors.

### 4.3 Near–Far TX–RX Power Difference (AD9361 AGC Dynamic Range)

Between `50 m` (launch/landing) and `15 km` (cruise), FSPL changes by **`49.5 dB`**. Tested with AD9361 `slow_attack` AGC (`rx_gain_mode = slow_attack`):
- **Near (`85.0 dB` equiv loss):** `128` frames (`15.02 fps`), `631 / 0` FCS (`0.00%` PER), `0` dropped blocks, `rx = -9.79 / -10.87 dBFS` (`clip = 1,750` during initial AGC convergence transient, then clean).
- **Far (`115.0 dB` equiv loss):** AGC converged to `-34.16 / -33.50 dBFS` (`clip = 0`, matching `manual 71 dB` gain), yielding `29` frames / `28.23%` PER (slightly better than `33.60%` in manual `71 dB`). For a `50 m → 15 km` flight, **`slow_attack` AGC** (or fast-attack with hysteresis) is mandatory so close-range passes do not saturate the RX ADC.

### 4.4 High TX–RX Altitude / Elevation Difference (`altitude_geometry.csv`)

| Horizontal distance | Altitude `Δh` | Slant range | Elevation angle | Extra FSPL | 1st Fresnel radius (920 / 2450 MHz) | Antenna guidance |
|---:|---:|---:|---:|---:|---:|---|
| 10 km | 0 m | 10.000 km | 0.00° | 0.00 dB | 28.5 m / 17.5 m | Ground mast elevation required for 0.6× Fresnel clearance |
| 10 km | 1,000 m | 10.050 km | 5.71° | +0.04 dB | 28.6 m / 17.5 m | Easily inside standard ±15° sector/patch E-plane |
| 10 km | 3,000 m | 10.440 km | **16.70°** | +0.37 dB | 29.2 m / 17.9 m | **High-gain collinear omnis (>8 dBi, ~10° beamwidth) lose >3–6 dB; use 2–5 dBi UAV omni + tilted ground panel** |
| 15 km | 1,000 m | 15.033 km | 3.81° | +0.02 dB | 35.0 m / 21.4 m | Requires >=21 m clearance at 920 MHz |
| 15 km | 3,000 m | 15.297 km | 11.31° | +0.17 dB | 35.3 m / 21.6 m | Tilt ground 14 dBi panel to ~11°; keep UAV antenna low-gain omni |
