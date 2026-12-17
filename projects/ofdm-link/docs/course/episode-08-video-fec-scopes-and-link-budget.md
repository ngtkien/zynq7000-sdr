[<- Previous: Episode 7 (2R2T MIMO & Whitened MRC)](episode-07-mimo-diversity-mrc-and-alamouti.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 9 (Zynq-7020 + AD9361 Developer Guide) ->](episode-09-zynq7020-ad9361-engineering-map.md)

# Episode 8: End-to-End Video Link — H.264/H.265, `Viterbi` + `GF(256)` FEC, Scope Diagnostics & `1/5/15 km` Link Budgets

---

## 1. Why Must We Know This? (What Breaks Without It)

Now we connect the physical PHY right up to **live 720p video (`S1–S8`)** over long-range simplex RF (`ofdm_long_range_video.py`):

1. **Uncompressed 720p is `332 Mbps`, while `2.5 MSPS QPSK 1/2` gives `1.5 Mbps`:** We need ultra-low-latency `zerolatency` `H.264`/`H.265` MPEG-TS framing (`350–500 kbps`) without 2-second streaming buffers.
2. **Why single-layer FEC collapses over `1 km+` wireless:** Inner `802.11a` `K=7` **Viterbi** fixes random thermal bit flips inside a surviving packet, *but* if one obstacle drops an entire `1,128 B` packet (`CRC-32` fails), Viterbi drops 100% of that frame—freezing `H.264` until the next keyframe (`IDR`)!
3. **Zero-ARQ simplex recovery:** Adding an outer **Cauchy `GF(256)` (`K=6, M=3`) erasure code** lets RX reconstruct 100% exact video even when **`33.3%` of air packets vanish completely**—with zero reverse ACK link needed!
4. **Closing the loop in the field:** Knowing how to diagnose **`C1–C4`**, **I/Q Burst Scope**, **Hann RF Spectrum**, and **`|H[k]|`** in 5 seconds tells you *which exact stage* (`gain`, `CFR`, `CFO`, `antenna`, or `fade`) needs adjustment outdoors!

---

## 2. Physical Intuition First (No Jargon Wall)

Think of sending a `6`-page instruction booklet across a windy canyon (`K = 6` data slices = `1,128 B` of MPEG-TS):
- **Inner Viterbi (`K=7` Conv Code):** Like spelling each word with double phonetic emphasis so faint wind smudges on a single letter still read cleanly (`BER < 10^-6` at `SNR > 6.5 dB`).
- **Outer `GF(256)` Cauchy MDS Erasure Code (`M = 3` parity pages):** You also mail `3` algebraic "puzzle summary pages" (`total N = 9` packets over the air). Even if wind blows **any `3` whole pages into the canyon** (`33.3%` packet loss!), Gaussian elimination over $\mathbb{F}_{2^8}$ solves the `6` equations uniquely from the surviving `6` pages—exact byte-for-byte video!

```mermaid
flowchart LR
    S1["S1: FFmpeg 720p H.265<br/>350 kbps MPEG-TS (188 B)"] --> S2["S2: OLRV Slicer (K=6 x 188B)<br/>+ Cauchy GF(256) Parity (M=3)"]
    S2 -->|"UDP -> FPGA TX (9 pkts)"| PHY["S3-S6: 802.11a K=7 Viterbi<br/>+ CRC-32 FCS over Air"]
    PHY -->|"Any >= 6 of 9 FCS-OK<br/>(Up to 33.3% loss)"| S7["S7: OlrvBlockAssembler<br/>GF(256) Matrix Inverse"]
    S7 --> S8["S8: Clean MPEG-TS Stream<br/>-> 1280x720 Live Display"]
```

![Figure 8.1 — GF(256) Zero-ARQ Recovery, GUI Scope Fault Matrix, and 1/5/15 km Link Margins](assets/ep08_gf256_scopes_link_budget.svg)

### Reading Figure 8.1 (Panel-by-Panel Walkthrough)
- **Panel A (Cauchy `GF(256)` Erasure Recovery):** Out of `K=6` data slices + `M=3` parity slices (`9` air packets), dropping **any `3` full packets (`33.3%` erasure, including two raw data packets `D0` and `D2`)** still allows `OlrvBlockAssembler` to invert the surviving rank-`6` Cauchy submatrix and output 100% byte-exact `1,128 B` video slices without asking the TX to retransmit.
- **Panel B (Scope Fault Playbook):** Glancing at `C1`/`C4` identifies hardware bottlenecks instantaneously: **square corners** = ADC saturation (`lower rx_gain`), **angular arcs** = CFO/SFO or phase noise unlock, **radial blobs** = low SNR or PA saturation.
- **Panel C (`1 / 5 / 15 km` Fade Margins):** With a `+20..+30 dBm` PA, directional antennas, and masthead LNA (`-99.8 dBm` sensitivity at `2.5 MSPS`), all three outdoor targets achieve **`+29 dB` to `+49 dB` link margin** above threshold.

---

## 3. Step-by-Step Math, Scope Diagnostics & `1/5/15 km` Link Budgets

### 3.1 Field Troubleshooting Guide (`ofdm_lr_stage_ui.py`)

| GUI Scope | What It Plots | Healthy Field Signature | Fault Signature & Immediate Action |
|---|---|---|---|
| **C1 (`Raw I/Q`)** | Normalized 12-bit ADC samples (`RX1A`, `RX2A`) | Circular cloud inside `±0.8` | **Square flat box walls** $\Rightarrow$ ADC clipping (`clip_pct0 > 0` -> reduce `rx_gain`) |
| **C2 (`Post-64-FFT`)** | Raw subcarriers before EQ | Concentric ring(s) | Empty / sparse noise $\Rightarrow$ STF/LTF sync loss (`check freq / tx_atten`) |
| **C3 (`SISO Ch0 LTF`)** | `RX1A` alone after LTF EQ | Clean constellation | **Total noisy cloud** during `RX1A` block while `C4` stays tight (**MRC saving link!**) |
| **C4 (`Post-MRC+Pilot`)** | Combined `1x2 MRC` + CPE/SFO loop | Tight dots (`EVM < 12%`, `SNR > 18 dB`) | **Radial blob** = low SNR/PA saturation; **angular arcs** = phase noise / SFO/CFO unlock |
| **Baseband I/Q** | Time burst triggered at STF/LTS | Flat quiet idle + crisp burst | Huge DC offset (`dc_blocker` off) or flat-top peak rails |
| **Hann RF Spectrum** | `512`-pt FFT (`-Fs/2..+Fs/2`) | Flat rectangular mesa (`52/64` bins) + sharp shoulders | **Raised shoulders** = PA spectral regrowth (enable/lower `Polar CFR` or `tx_atten`); center spike = LO leak |
| **LTF `\|H[k]\|`** | `52`-tone channel magnitude (dB) | Flat within `±3 dB` (clean LOS) | `10–20 dB` dip at different $k$ on `RX1A` vs `RX2A` = ideal diversity gain opportunity |

### 3.2 Worked Engineering Link Budgets (`2.5 MSPS`, `QPSK 1/2`, `H.265 350 kbps`, `GF(256)`)

Assumptions: Masthead LNA $\text{NF}_{\text{sys}} = 1.5\ \text{dB}$ at `2.5 MSPS` ($B \approx 2.1\ \text{MHz}$) gives thermal floor $P_n = \mathbf{-106.3\ \text{dBm}}$ (`-103.3 dBm` at `5 MSPS`). Post-MRC `QPSK 1/2 + GF(256)` threshold SNR $\approx \mathbf{6.5\ \text{dB}}$ $\Rightarrow$ sensitivity $S_{\text{RX}} = \mathbf{-99.8\ \text{dBm}}$ (plus `+2.5 dB` median MRC gain). Feed losses: `1.5 dB` TX + `0.5 dB` RX pre-LNA.

| Parameter | `1 km` Urban / Field (`2.495 GHz`) | `5 km` Suburban (`2.495 GHz` / `915 MHz`) | `15 km` PTP LOS (`915 MHz` / `2.495 GHz`) |
|---|---|---|---|
| **Sample Rate** | `5.0 MSPS` (`S_RX = -96.8 dBm`) | `2.5 MSPS` (`S_RX = -99.8 dBm`) | `2.5 MSPS` (`S_RX = -99.8 dBm`) |
| **TX Power (+ External PA)** | `+20 dBm` (`0.1 W`) | `+27 dBm` (`0.5 W` linear PA + CFR) | `+30 dBm` (`1.0 W` linear PA + CFR) |
| **TX Antenna** | `6 dBi` Omni or `14 dBi` Patch | `16 dBi` Yagi / Sector | `18 dBi` Yagi (`915M`) / `24 dBi` Dish (`2.49G`) |
| **RX MIMO Antenna** | `2x 9 dBi` Omni or `14 dBi` Sector | `2-Port 16 dBi` $\pm 45^\circ$ MIMO Sector | Dual `18 dBi` Yagis (`915M`) / `24 dBi` Dish (`2.49G`) |
| **FSPL ($L_{\text{FSPL}}$)** | `100.4 dB` | `114.4 dB` (`2.49G`) / `105.7 dB` (`915M`) | `115.2 dB` (`915M`) / `123.9 dB` (`2.49G`) |
| **Received $P_r$** | **`-67.4 dBm`** (`14 dBi` RX) | **`-57.4 dBm`** (`2.49G` `16+16`) | **`-51.2 dBm`** (`915M`) / **`-47.9 dBm`** (`2.49G`) |
| **Link Fade Margin** | **`+29.4 dB`** (+ MRC) | **`+42.4 dB`** (rain/tree resilient) | **`+48.6 to +51.9 dB`** (carrier grade) |
| **Min Mast (`0.6 r1 + bulge`)** | `>= 3.3 m` | `>= 7.7 m` (`2.49G`) / `>= 12.5 m` (`915M`) | `>= 16.0 m` (`2.49G`) / `>= 24.3 m` (`915M`) |

*(Bench reminder: bare PlutoSky outputs `0..+5 dBm` max without an external linear PA; outdoor `> 1 km` distances require external linear PA + masthead LNA + clear Fresnel height.)*

> [!TIP]
> **Worked Numerical Walkthrough (`1 km` Lab Attenuation Simulation on Desk):**
> Suppose your two PlutoSky boards sit `1 m` apart on a desk (`~40 dB` room air path loss at `2.495 GHz`, with `tx_atten = 0 dB` outputting `+0 dBm` from `2 dBi` dipoles):
> - Goal: Emulate a `1 km` outdoor path (`FSPL = 100.4 dB`, target `P_r ≈ -70..-80 dBm`) on the bench.
> - Simply raise PlutoSky `--tx-atten 35` (`P_tx ≈ -35 dBm` -> `-35 - 40 = -75 dBm` at RX!) and check `1x2 MRC` `C4` SNR `>= 18 dB` before deploying outdoors!

---

## 4. Where This Lives in Our Repo (End-to-End Code Map)

- Complete H.264/H.265 `OLRV` + Cauchy `GF(256)` transport & RX reassembler:
  - [`../../rf-demos/ofdm-ota/ofdm_phy_host.py`](../../rf-demos/ofdm-ota/ofdm_phy_host.py) (`gf256_encode`, `OlrvBlockAssembler`)
  - [`../../rf-demos/ofdm-ota/ofdm_long_range_video.py`](../../rf-demos/ofdm-ota/ofdm_long_range_video.py)
  - [`../../rf-demos/ofdm-ota/ofdm_lr_stage_ui.py`](../../rf-demos/ofdm-ota/ofdm_lr_stage_ui.py) (`C1..C4`, `7`-tab scope GUI)
- Split `1 km` bench launchers & milestone report:
  - [`../../scripts/run-ofdm-ota-lr-video-rx.sh`](../../scripts/run-ofdm-ota-lr-video-rx.sh) / [`../../scripts/run-ofdm-ota-lr-video-tx.sh`](../../scripts/run-ofdm-ota-lr-video-tx.sh)
  - [`../../reports/rf-demos/long-range-video-1km.md`](../../reports/rf-demos/long-range-video-1km.md)

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

Run our **actual production `GF(256)` encoder and `OlrvBlockAssembler`** from `ofdm_phy_host.py` on a synthetic `6`-packet MPEG-TS block (`1,128` bytes), **destroy `3` out of `9` packets (`33.3%` full packet erasures)**, and verify byte-for-byte recovery:

```bash
python3 - <<'PY'
import os, sys, numpy as np
sys.path.insert(0, 'projects/ofdm-link/rf-demos/ofdm-ota')
import ofdm_phy_host as phy

K, M, chunk_bytes = 6, 3, 188
data_chunks = np.frombuffer(os.urandom(K * chunk_bytes), dtype=np.uint8).reshape(K, chunk_bytes)
parity = phy.gf256_encode(data_chunks, M)
all_pkts = np.vstack([data_chunks, parity])

# Drop packets #0, #2 (two original data slices!) and #7 (one parity slice) -> 33.3% erasure
keep_ids = [i for i in range(K + M) if i not in (0, 2, 7)]
recovered = phy.gf256_decode(all_pkts[keep_ids], keep_ids, K, M)
assert np.array_equal(recovered, data_chunks), "Recovery mismatch!"
print(f"Sent {K+M} pkts, dropped #0, #2 (data) & #7 (parity) [33.3% loss] -> Recovered {recovered.size}/{data_chunks.size} bytes 100% EXACT!")
PY
```

---

## 6. Capstone Design Exercises & Worked Step-by-Step Solutions

### Exercise 8.1 — Designing a Complete `5.0 km` Outdoor Link (`2.495 GHz` vs `915 MHz`)
You need to deploy a reliable **`5.0 km` outdoor HD H.265 (`350 kbps`)** video link using two PlutoSky boards at **`2.5 MSPS` (`QPSK 1/2`, `S_RX = -99.8 dBm`)** with `16 dBi` TX antenna, dual `16 dBi` RX MIMO antennas, `1.5 dB` TX feed loss, `0.5 dB` RX pre-LNA loss, and a **`+25 dBm` linear external TX PA** (using Polar CFR). Compare `2.495 GHz` vs `915 MHz`:
1. Compute received power $P_r$, Fade Margin ($P_r - S_{\text{RX}}$), and required midpoint mast clearance (`0.6 r_1 + bulge`) at both bands.
2. Which band wins if your site only has `9 m` rooftop masts above flat ground, and why?

<details>
<summary>Show Step-by-Step Solution</summary>

1. **Common terms:**
   `P_tx + G_tx + G_rx - L_feed = +25 + 16 + 16 - (1.5 + 0.5) = +55.0 dB` (above `-0 dBm` -> `+55.0 dBm` net gain-adjusted EIRP+RX).
   - **At `2.495 GHz` (`FSPL = 114.36 dB`):**
     $$P_r = +55.0 - 114.36 = \mathbf{-59.36\ \text{dBm}}$$
     $$\text{Fade Margin} = -59.36 - (-99.8) = \mathbf{+40.44\ \text{dB}}$$
     Midpoint clearance (`bulge = 0.37 m`, $r_1 = 12.25\ \text{m}$):
     $$h_{\min} = 0.6(12.25) + 0.37 = \mathbf{7.72\ \text{m}}$$
   - **At `915 MHz` (`FSPL = 105.65 dB`):**
     $$P_r = +55.0 - 105.65 = \mathbf{-50.65\ \text{dBm}}$$
     $$\text{Fade Margin} = -50.65 - (-99.8) = \mathbf{+49.15\ \text{dB}}$$
     Midpoint clearance ($r_1 = 20.2\ \text{m}$):
     $$h_{\min} = 0.6(20.2) + 0.37 = \mathbf{12.49\ \text{m}}$$
2. **With only `9 m` masts over flat terrain:**
   **`2.495 GHz` wins practically on `9 m` masts** because `9 m > 7.72 m` gives clean Fresnel clearance (`+40.4 dB` margin!), whereas at `915 MHz` (`9 m < 12.49 m`) the Fresnel belly scrapes the ground, costing `~6–10 dB` diffraction loss (plus Two-Ray breakpoint effects) and eating back most of `915 MHz`'s theoretical FSPL lead!

</details>

### Exercise 8.2 — Field Scope Diagnosis Drill
You power up `.201` TX and `.200` RX at `500 m` outdoors and inspect `ofdm_lr_stage_ui.py`:
- **`C1 (Raw I/Q)`** shows a flat-sided square wall at `±1.0` (`clip_pct0 = 4.2%`).
- **`Hann RF Spectrum`** shows high spectral shoulders jumping up `+12 dB` on either side of the mesa.
- **`C4 (Post-MRC)`** is smeared radially across quadrants.
List the **exact two parameters** you adjust first (one on RX, one on TX), and why!

<details>
<summary>Show Step-by-Step Solution</summary>

1. **On RX (fix `C1` square clipping immediately):** Drop **`rx_gain`** (e.g., from `65 dB` down toward `45–50 dB`) until `C1` becomes a smooth round cloud inside `±0.8` (`clip_pct0 = 0.0%`, RMS `-12..-18 dBFS`).
2. **On TX (fix spectrum regrowth & radial saturation):** Increase **`tx_atten`** (`3–6 dB` backoff) or tighten Polar CORDIC **`CFR` threshold** (`dfe_tx_cfr_ramp`), eliminating external PA compression shoulders and tightening `C4` QAM points cleanly!

</details>

---

[<- Previous: Episode 7 (2R2T MIMO & Whitened MRC)](episode-07-mimo-diversity-mrc-and-alamouti.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 9 (Zynq-7020 + AD9361 Developer Guide) ->](episode-09-zynq7020-ad9361-engineering-map.md)
