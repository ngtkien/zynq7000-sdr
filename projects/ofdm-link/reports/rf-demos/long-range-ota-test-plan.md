# Phase 1 (>1 km) Long-Range OTA Test Plan — 5 MSPS QPSK 1/2, 1×2 MRC

**Date:** 2026-12-14 · **Status:** ready for bench/field execution · **Workstream:** D3-LR\
**Scope:** first over-the-air field validation of the existing long-range OFDM link
(`ofdm_trx_siso` `0x00050002` on TX / `ofdm_rx_mimo` `0x00050103` on RX) at **≥1 km LOS**.
**Related:** [`long-range-modulation-review.md`](long-range-modulation-review.md) (modulation
review, bench thresholds, link budgets), [`long-range-video-1km.md`](long-range-video-1km.md)
(prior 1 km bench-air baseline), `projects/fpga-platform/docs/{dfe-rf-slot,ofdm-phy-slot}.md`.

---

## 1. Objective and configuration

Demonstrate sustained 720p video over a true ≥1 km line-of-sight path using the existing
hardware, with no FPGA rebuild:

| Item | Primary mode | Fallbacks (if primary fails or margin is thin) |
| --- | --- | --- |
| PHY | `ofdm_trx_siso` → `ofdm_rx_mimo` | same |
| Sample rate / rate | **5 MSPS, QPSK 1/2** (L-SIG code 12, 3.0 Mbps) | 2.5 MSPS QPSK 1/2 (1.5 Mbps, 6.4 µs CP), 2.5 MSPS BPSK 1/2 (0.75 Mbps) |
| Diversity | **1×2 MRC** (RX1 + RX2, whitening on) | SISO only as diagnostic reference |
| DFE | TX Polar CFR ON (`CTRL=0x289`, threshold `0x4800`), RX DC blocker ON (`CTRL=0x84`) | same |
| Video | 1280×720, H.265, 350 kbps, 15 fps source | H.264 500 kbps on 5 MSPS if preferred |
| Transport | OLRV MPEG-TS chunks, GF(256) K=6/M=3 erasure FEC | same |
| Antennas | **14 dBi panels** recommended (see §3–§4); 6 dBi only if link margin is acceptable | 6 dBi omni/patch |
| Center frequency | **2.45 GHz (in-band 2.400–2.4835 GHz ISM)** | 2.437 or 2.462 GHz after a site scan |

The 2.495 GHz center used in the bench campaign is **outside the 2.4 GHz ISM band**
(11.5 MHz above 2483.5 MHz). Do not use 2.495 GHz for OTA field tests.

## 2. Regulatory and safety — Vietnam (QCVN 54:2020/BTTTT; confirm site/BVLOS)

> **Jurisdiction: Vietnam (confirmed by operator).** The 2.4 GHz band 2400–2483.5 MHz is
> license-exempt subject to **QCVN 54:2020/BTTTT** (issued with Circular 35/2020/TT-BTTTT)
> and the license-exempt list in Circular 08/2021/TT-BTTTT (amended by Circular
> 01/2025/TT-BKHCN for the 6 GHz band only; **the 2.4 GHz limits are unchanged**).
> **The 2.4 GHz wideband/WLAN EIRP limit is 23 dBm (200 mW), not 32 dBm** — 32 dBm
> (1.58 W) is a typical Wi-Fi hardware maximum, not a Vietnamese license-exempt limit.
> Operation from a UAV / BVLOS may need additional permission; confirm site/airspace rules
> with the local authority (Cục Tần số vô tuyến điện / rfd.gov.vn). Nothing below is legal
> advice.

| Item | Vietnam rule (QCVN 54:2020/BTTTT / Circular 08/2021) | Our hardware at nominal `P_tx = +15.8 dBm` (0 dB TX atten) |
| --- | --- | --- |
| Frequency | 2400–2483.5 MHz; **2.495 GHz is not in band** | set `--freq 2.45e9` (or 2.437/2.462 GHz) |
| Max EIRP / PSD (non-FHSS, e.g. OFDM/DSSS) | Wideband data equipment up to 200 mW: **EIRP ≤ 23 dBm**, **PSD ≤ 10 dBm/1 MHz** | 14 dBi at 0 dB atten = 29.3 dBm EIRP > 23 dBm (≥7 dB atten just for the 23 dBm cap); 6 dBi = 21.3 dBm EIRP (within 23 dBm) |
| Non-adaptive equipment (no LBT/CCA), declared RF power ≥10 dBm | Must satisfy duty-cycle/Tx-sequence/Tx-gap and **MU = (Pout/200 mW)·DC ≤ 10%**, Tx-sequence ≤10 ms, Tx-gap ≥3.5 ms. These clauses do **not** apply below 10 dBm EIRP. | Our OFDM PHY has **no LBT/CCA** and streams continuously (DC=100%); strict continuous compliance therefore requires **EIRP <10 dBm** (14 dBi → **≥20 dB TX atten**, EIRP 9.3 dBm). |
| Adaptive LBT/CCA equipment | QCVN 54 §2.3.2.6 CCA/LBT requirements; exempt from MU/Tx-sequence limits; EIRP ≤23 dBm and PSD ≤10 dBm/MHz still apply | Not implemented in current RTL. For narrowband OFDM the PSD limit is tighter than 23 dBm: ~16.2 dBm EIRP at 5 MSPS (4.15 MHz), ~13.2 dBm at 2.5 MSPS (2.08 MHz). |
| Burst/duty-cycled operation | Non-adaptive bursts: ≤10 ms on, ≥3.5 ms off, MU ≤10% | Needs TX gating changes; max continuous-equivalent EIRP ~13 dBm under MU=10% |
| Other bands (for reference, not this test) | 433.05–434.79 MHz: RFID ≤10 mW ERP, SRD/LPWAN ≤25 mW ERP. 918.4–923 MHz: RFID ≤500 mW ERP, generic SRD/LPWAN ≤25 mW ERP (**915 MHz is not in band**). 5 GHz WLAN: 5150–5350 MHz ≤200 mW EIRP & 10 mW/MHz; 5470–5725 MHz ≤1 W EIRP & 50 mW/MHz (TPC; 500 mW & 25 mW/MHz without); 5725–5850 MHz ≤1 W EIRP & 50 mW/MHz. 6 GHz 5925–6425 MHz (Circular 01/2025/TT-BKHCN): indoor/shielded ≤200 mW, outdoor ≤25 mW, **UAS/drones not allowed**. | out of scope here |
| Conducted / TX power | Verify output with a power meter/SA where possible; declared Pout is used for MU | `P_tx` is a nominal host reference (±2–3 dB) |
| Interference / LBT | OFDM PHY has no LBT/CSMA; 2.4 GHz is shared with Wi-Fi | pre-scan channel with SA; coordinate with site IT; keep test runs short and low duty |
| UAV / BVLOS / RF safety | Visual line of sight, altitude, BVLOS approvals, RF exposure | obtain permission; keep people clear; never point 14 dBi beams at close range; AD9361 RX max +2.5 dBm (≥30 dB pad + ≥20 dB TX atten for conducted tests) |

**Practical options for Phase 1:** (a) **strict license-exempt continuous** mode with EIRP
<10 dBm (the field runner's default cap) — use 14 dBi panels and expect 5.3 / 9.3 / 12.3 dB
predicted fade margin at 1 km for 5 MSPS QPSK / 2.5 MSPS QPSK / 2.5 MSPS BPSK; (b) add
**QCVN 54-compliant LBT/CCA** or **burst gating** to raise EIRP toward the PSD/MU caps;
(c) obtain a **frequency-use licence / special test permission** for higher EIRP; or
(d) move the field test to a different licensed band. Do not use 2.495 GHz or 32 dBm
without confirming a specific authorisation.

**Note on commercial Wi-Fi 6 alternatives:** MediaTek/Realtek/Qualcomm Wi-Fi 6 SoCs are
band-limited to 2.4/5/6 GHz Wi-Fi channels with fixed 20/40/80/160 MHz bandwidth, integrate
MAC/PHY/RF/FEM, and do not expose raw IQ or custom waveforms; their CSMA/LBT does satisfy
the QCVN 54 adaptive route, but they cannot run the 2.5/5 MSPS narrowband OFDM waveform
used in this plan. See `long-range-modulation-review.md` §3.3 for the frequency-band-lock,
sensitivity and application comparison. A commercial module can be a useful
control/telemetry companion link, not a drop-in replacement for this custom PHY.

## 3. Site geometry, Fresnel clearance and range planning

### 3.1 Distance and line of sight

1. Record GPS coordinates (WGS-84) of both antenna phase centers; compute great-circle
   distance and bearing. Target **1.0–1.2 km** for the first Phase 1 pass; do not use map
   distance as the logged range.
2. Confirm an unobstructed optical line of sight (telescope/laser/binoculars or elevated
   viewpoint). Check terrain/roof profiles for the first Fresnel zone and any obstacle.
3. Record antenna height above ground/structure at both ends and any terrain clearance.

### 3.2 Fresnel zone and Earth curvature

First Fresnel radius at mid-path:

`r1(m) = 17.32 · sqrt(d1_km · d2_km / (f_GHz · d_km))`

| Path | f | Mid-path r1 | 60 % clearance (0.6·r1) | Earth bulge at mid-path (k = 4/3) |
| --- | --- | --- | --- | --- |
| 1.0 km | 2.45 GHz | 5.53 m | 3.32 m | 0.015 m |
| 1.2 km | 2.45 GHz | 6.06 m | 3.64 m | 0.022 m |
| 5.0 km | 2.45 GHz | 12.37 m | 7.42 m | 0.368 m |
| 10 km | 2.45 GHz | 17.5 m | 10.5 m | 1.47 m |

For a 1 km flat/rooftop path, keep the line of sight at least **0.6·r1 + 1–2 m ≈ 5 m above
the ground/obstructions** at mid-path (higher if buildings/trees are close to either end).
For 5 km/10 km use elevated sites/hilltops and add the Earth bulge (formula:
`h_m ≈ 0.0785 · d1_km · d2_km / k`). Avoid paths grazing tree canopies, metal roofs, power
lines, or water; reflections can create deep frequency-selective fades (the 802.11a CP
absorbs 3.2 µs @5 MSPS = 960 m excess delay, but a single strong mirror can still notch a
subcarrier; MRC + FEC handle typical ground/roof reflections).

### 3.3 Frequency choice

2.495 GHz (bench) → 2.45 GHz costs only `20·log10(2.495/2.45) = 0.16 dB` FSPL and keeps
all front-end calibration essentially unchanged. Use `--freq 2.45e9`; if the site scan shows
Wi-Fi activity on the channel, try 2.437 GHz or 2.462 GHz and record it. The OFDM PHY has
no CSMA/LBT — select the quietest channel before TX.

## 4. Link budget at 1 km and planned TX/RX settings

Using the measured bench thresholds (SISO reliable video: 96 dB for 5 MSPS QPSK 1/2,
100 dB for 2.5 MSPS QPSK 1/2, 103 dB for 2.5 MSPS BPSK 1/2), 1×2 MRC = +2.5 dB, nominal
`P_tx = +15.8 dBm`, and **total cable/connector loss = 1.0 dB** (0.5 dB per end):

**A. Default — strict Vietnam license-exempt, continuous non-adaptive (EIRP < 10 dBm to
avoid the ≥10 dBm MU/Tx-sequence/Tx-gap rules):**

| Antenna per end | Mode | 1 km FSPL | TX atten | EIRP | Predicted `P_rx` | Fade margin @1 km (SISO + MRC) | 10 dB-margin range |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 14 dBi | 5 MSPS QPSK 1/2 (primary) | 100.2 dB | 20 dB | 9.3 dBm | −77.4 dBm | 5.3 dB | 0.58 km |
| 14 dBi | 2.5 MSPS QPSK 1/2 | 100.2 dB | 20 dB | 9.3 dBm | −77.4 dBm | 9.3 dB | 0.92 km |
| 14 dBi | 2.5 MSPS BPSK 1/2 | 100.2 dB | 20 dB | 9.3 dBm | −77.4 dBm | **12.3 dB** | 1.30 km |
| 6 dBi | 5 MSPS QPSK 1/2 | 100.2 dB | 12 dB | 9.3 dBm | −85.4 dBm | −2.7 dB | 0.23 km |
| 6 dBi | 2.5 MSPS QPSK 1/2 | 100.2 dB | 12 dB | 9.3 dBm | −85.4 dBm | 1.3 dB | 0.37 km |
| 6 dBi | 2.5 MSPS BPSK 1/2 | 100.2 dB | 12 dB | 9.3 dBm | −85.4 dBm | 4.3 dB | 0.52 km |

**B. If QCVN 54 adaptive LBT/CCA is implemented** (EIRP ≤23 dBm and PSD ≤10 dBm/MHz;
the PSD limit binds for narrowband OFDM):

| Antenna per end | Mode | Bandwidth | PSD EIRP cap | TX atten | EIRP | Predicted `P_rx` | Fade margin @1 km | 10 dB-margin range |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 14 dBi | 5 MSPS QPSK 1/2 (primary) | 4.15 MHz | 16.2 dBm | 14 dB | 15.3 dBm | −71.4 dBm | **11.3 dB** | 1.16 km |
| 14 dBi | 2.5 MSPS QPSK 1/2 | 2.08 MHz | 13.2 dBm | 17 dB | 12.3 dBm | −74.4 dBm | 12.3 dB | 1.30 km |
| 14 dBi | 2.5 MSPS BPSK 1/2 | 2.08 MHz | 13.2 dBm | 17 dB | 12.3 dBm | −74.4 dBm | 15.3 dB | 1.84 km |

Key planning consequence for Vietnam: **32 dBm is not allowed**; the absolute 2.4 GHz
wideband EIRP cap is **23 dBm (200 mW)**, and the current OFDM PHY (no LBT/CCA, continuous
stream) is limited to **<10 dBm EIRP** for strict continuous compliance. With 14 dBi panels
at 1 km, the primary 5 MSPS QPSK mode then has 5.3 dB predicted margin (still above the
measured bench threshold, so it may work), 2.5 MSPS QPSK has 9.3 dB and 2.5 MSPS BPSK has
12.3 dB. 6 dBi antennas do not close 1 km under this cap because RX antenna gain is 8 dB
lower. To restore the primary mode to ≥10 dB margin, add QCVN 54-compliant LBT/CCA
(adaptive, PSD-capped ~16.2 dBm EIRP → 11.3 dB margin), use burst/duty-cycled operation, or
obtain a licence/special permission. A 0 dB TX attenuation with 14 dBi would be 29.3 dBm
EIRP (above the 23 dBm cap).

The full fade-margin × antenna-gain × cable-loss grid is in
`results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv`
(generated by `long_range_link_budget.py --csv ...`). `run_long_range_field.py` reproduces
the same calculation from `--distance-m`, `--tx-antenna-dbi`, `--rx-antenna-dbi`,
`--tx-cable-loss-db`, `--rx-cable-loss-db` and the QCVN 54 flags (`--eirp-limit-dbm 23`,
`--psd-limit-dbm-per-mhz 10`, `--mu-limit-pct 10`, `--tx-duty-pct 100`, `--adaptive-lbt`)
and prints the planned settings/regulatory cap before TX starts.

### 4.1 RX gain: automatic planner and step-gain strategy

At short range the AD9361 can clip if RX gain stays at the long-range setting (the host
bench used 55 dB at 100 dB equivalent loss). The planner uses:

- ADC full-scale input referred to the RX port ≈ `+2.5 dBm − gain` (AD9361 max input
  reference; **assumption**).
- Target OFDM peak/ADC full-scale backoff `B = 12 dB` (PAPR ~10 dB + 2 dB margin):
  `G_rx ≤ +2.5 − 12 − P_rx` dB.
- Cap at **55 dB** (`--max-rx-gain`, bench-verified): above threshold, increasing gain
  raises signal and noise together and adds no SNR.
- If `P_rx + G` still exceeds full scale, increase **TX attenuation** (or add a pad);
  never reduce gain below the AD9361 minimum to fix an overload at the antenna.

Examples from the planner (0.5 dB cable loss per end, default VN continuous cap <10 dBm):

| Scenario | Predicted `P_rx` | Planned RX gain | Notes |
| --- | --- | --- | --- |
| 14 dBi, 1 km, default continuous | −77.4 dBm | 55 dB (max admissible ~67.9 dB) | 5.3 dB primary margin; 12.3 dB BPSK margin |
| 14 dBi, 1 km, `--adaptive-lbt` | −71.4 dBm | 55 dB (max admissible ~61.9 dB) | 11.3 dB primary margin (PSD-capped EIRP) |
| 6 dBi, 1 km, default continuous | −85.4 dBm | 55 dB (capped; weak signal) | primary mode does not close |
| 14 dBi, 100 m, default continuous | ~−57.4 dBm | ~47 dB | avoid clipping |
| Bench conducted, 100 dB equiv. loss | ~−84 dBm | 55 dB | verified |

**Manual step-gain procedure (recommended for Phase 1):**

1. Set `--gain-mode manual` (default). `slow_attack`/`fast_attack` AD9361 AGC modes exist
   but the RX1/RX2 idle-noise whitening assumes fixed manual gains; use AGC only as a
   fallback diagnostic.
2. Start at the planned gain. If FCS errors high at short range or `rx_clip_cnt` grows
   rapidly with `rx0_pwr_avg` clearly above the noise baseline, reduce RX gain in **6 dB
   steps** (or increase TX attenuation) until FCS is clean.
3. If FCS errors are high with weak `rx0_dbfs`/RSSI, first check alignment/polarization
   and TX attenuation; do not blindly raise gain above 55 dB.
4. Log `rx0_hw_gain`, `rx1_hw_gain`, `rx0_dbfs`, `rx1_dbfs`, `rx0_rssi`, `rx1_rssi` and
   `rx_clip_cnt` every second; keep `rx_gain_actual` in the CSV.

## 5. Antenna alignment procedure

1. **Polarization and ports:** connect TX to `TX1` and RX antennas to `RX1` and `RX2`.
   Use the same polarization at both ends (both vertical or both horizontal) and verify
   pigtails/adapters. For 1×2 MRC, space RX1/RX2 at least `λ/2 ≈ 6 cm` (1λ ≈ 12.2 cm at
   2.45 GHz) and aim both at the TX site; keep them clear of metal/masts.
2. **Azimuth and tilt:** compute bearing from GPS coordinates; set panel azimuth. Tilt =
   `atan2(Δaltitude, distance)` (≈ 0° for a 1 km path with equal antenna heights). For
   14 dBi panels with ~30° beamwidth, set the mechanical azimuth/tilt from GPS and then
   fine-peak with RSSI/FCS.
3. **Initial power-up order:** RX running first (`--role rx` or `--role both`), TX last
   with planned TX attenuation. Keep TX off while connecting/disconnecting antennas.
4. **Peak alignment:** with the link streaming, sweep one end's azimuth in **±15° steps of
   5°** and tilt in **±10° steps**, logging `rx0_rssi`/`rx1_rssi`, `mrc_gain_db`, and FCS
   PER. Fix at the peak, then repeat at the other end. Re-check both peaks once (body/
   mast detuning can shift the pattern). For 6 dBi antennas the pattern is broad — use
   maximum RSSI and confirm with FCS margin.
5. **After alignment:** confirm MRC gain >1 dB on the 1×2 link (compare SISO vs MRC if
   time allows), record final GPS/azimuth/tilt/heights, and save the best-frame PNG and
   logs (`--out-dir`).
6. **Site survey option:** use the `sa_fft` PL spectrum analyzer (after loading the SA
   profile) to scan the chosen channel before TX and verify the TX spectrum / occupied BW;
   note that loading `sa_fft` replaces the OFDM profile and both boards must be re-loaded
   with `ofdm_trx_siso`/`ofdm_rx_mimo` afterwards.

## 6. Run script, logging and clean stop

One command starts TX, RX, logging and plot generation, and stops cleanly:

```bash
# Single control host (both boards reachable; e.g. bench or Ethernet-tethered array)
# Default planner enforces QCVN 54 non-adaptive continuous cap (<10 dBm EIRP):
# with 14 dBi antennas it selects ~20 dB TX atten (EIRP ~9.3 dBm).
./projects/ofdm-link/scripts/run-long-range-field.sh \
  --site roof-1km --distance-m 1000 \
  --tx-antenna-dbi 14 --rx-antenna-dbi 14 \
  --tx-cable-loss-db 0.5 --rx-cable-loss-db 0.5 \
  --role both --duration 60 \
  --out-dir projects/ofdm-link/results/field-runs/roof-1km

# Preview only (no radio TX), and optionally use a lower-rate mode for >=10 dB margin:
./projects/ofdm-link/scripts/run-long-range-field.sh --plan-only \
  --distance-m 1000 --tx-antenna-dbi 14 --rx-antenna-dbi 14 --sample-rate 2500000 --rate 6
# Add --adaptive-lbt ONLY if QCVN 54 LBT/CCA is actually implemented (PSD-capped EIRP).

# Split control hosts (TX and RX on different laptops / networks)
./projects/ofdm-link/scripts/run-long-range-field.sh --role tx --board-ip 192.168.5.201 \
  --site roof-1km --freq 2.45e9 --sample-rate 5000000 --rate 12 --mimo-mode mrc \
  --tx-antenna-dbi 14 --rx-antenna-dbi 14 --duration 60 --out-dir .../field-runs/roof-1km-tx
./projects/ofdm-link/scripts/run-long-range-field.sh --role rx --board-ip 192.168.5.200 \
  --site roof-1km --freq 2.45e9 --sample-rate 5000000 --rate 12 --mimo-mode mrc \
  --tx-antenna-dbi 14 --rx-antenna-dbi 14 --duration 60 --out-dir .../field-runs/roof-1km-rx
```

Defaults: 2.45 GHz, 5 MSPS, rate code 12 (QPSK 1/2 → 3.0 Mbps), 1×2 MRC, H.265 720p
350 kbps, Polar CFR ON, `--no-auto-load` not set (loads `ofdm_trx_siso`/`ofdm_rx_mimo` if
needed), 120 s duration. Explicit `--tx-atten`/`--rx-gain` override the planner (use them
for bench conducted runs). Use `--plan-only` to print the EIRP/TX-atten/RX-gain/fade-margin
plan without touching the radios. `--no-auto-load` skips FPGA bitstream reload when
profiles are already loaded. The TX and combined roles check the planned power cap
and video input before hardware setup. A plan preview remains available for
diagnostics. Check that the intended images are actually loaded after rebuilding.
The profile version alone cannot distinguish a CDC fix from a previous build.

The field runner selects 275 kbps for a 0.75 Mbps PHY and 350 kbps for the
other modes. An explicit positive `--bitrate-kbps` overrides this choice.
The historical 350 kbps BPSK run is useful as a stress case.

Bench sanity example (conducted only: 30 dB pad + 70 dB TX atten = 100 dB equivalent loss,
2.5 MSPS BPSK 1/2; do **not** use 2.495 GHz for OTA):

```bash
./projects/ofdm-link/scripts/run-long-range-field.sh --role both --site bench-100db \
  --freq 2.495e9 --sample-rate 2500000 --rate 6 --codec h265 --bitrate-kbps 275 \
  --mimo-mode siso --tx-atten 70 --rx-gain 55 --no-auto-load --duration 30 \
  --out-dir projects/ofdm-link/results/field-runs/bench-100db
```

**Outputs per run** (`--out-dir` or `results/field-runs/<UTC>-<site>/`):

- `telemetry.jsonl` — one JSON object per sample (`--log-interval`, default 1 s)
- `telemetry.csv` — same fields, tabular
- `summary.json` — link plan, final metrics, verdict (`PASS`/`MARGINAL`/`FAIL`), TX/RX
  daemon counters, output paths
- `field-plot.png` — fps/goodput, FCS PER, FEC blocks, RX dBFS, MRC gain, CFO/SFO
- `last-frame.png` — last decoded 720p frame (when RX decoded ≥1 frame)

**Logged fields:** `timestamp_utc`, `t_s`, `site`, `role`, `distance_m`, `freq_hz`,
`sample_rate_hz`, `rate_code`, `effective_phy_mbps`, `mimo_mode`, `tx_atten_db`,
`rx_gain_db`, `rx0_hw_gain`, `rx1_hw_gain`, `cfo_hz`, `sfo_ppm_est`, `rx_frames_decoded`,
`fps_live`, `fps_avg`, `rx_goodput_kbps`, `fcs_ok_cnt`, `fcs_bad_cnt`, `fcs_ok_delta`,
`fcs_bad_delta`, `per_interval_pct`, `per_cum_pct`, `fec_blocks_ok`,
`fec_blocks_fec_recovered`, `fec_blocks_crc_err`, `fec_blocks_dropped`,
`fec_chunks_recovered`, `rx0_dbfs`, `rx1_dbfs`, `rx0_rssi`, `rx1_rssi`, `mrc_gain_db`,
`lts_locked`, `lts_score`, `rx0_pwr_avg`, `rx1_pwr_avg`, `rx_clip_cnt`, `tx_blocks`,
`tx_packets`, `tx_ts_kbps`, `tx_clip_cnt`, `tx_pwr_dbfs`, `tx_pkt_done_cnt`, `tx_busy`.
RSSI is the AD9361 `in_voltage{0,1}_rssi` readback; FCS-OK/err and FEC drops/decoded fps
come from the RX daemon/OLRV stack.

**Clean stop:** `Ctrl+C` (SIGINT) or `--duration` expiry sets the engine stop event; the
script calls `eng.stop()` which kills both ARM daemons, reads final daemon counters, and
writes `SAFE_CTRL_RESET`, reset `TX_CLIP_THRESH=0x7FF0`, `OFDM_CTRL=0x1901`,
`OFDM_THRESH=0x0040100B`, `OFDM_TX_CTRL=0x04005D24`, `OFDM_MIMO_CTRL=0x1` on both boards.
After every run verify TX is idle: summary `hw_tx_daemon.tx_phy_en_on_exit == false`,
`tx_busy == false`, and the final line of the console log. Do not leave a daemon or a
transmitting board running after the test.

## 7. Pass / fail criteria

The receiver allows 150 ms for reordering after the first later block arrives,
bounded by eight pending blocks. A whole absent group increments both
`blocks_missing` and `blocks_dropped`. CRC failures are counted separately.
The combined role reconciles completed TX groups at shutdown. RX alone cannot
infer unseen groups before it joins or after the last observed sequence.
An unconfirmed incomplete final group appears under `partial_tail`.

The default `--max-outage-s 2` checks gaps between forwarded PSDUs and between
decoded frames after each stream starts, including a trailing stall.
`block_latency_p95_ms` covers the most recent 4,096 matched blocks in the
combined role, from host packet dispatch preparation to ordered reassembly.
`block_latency_max_ms` covers the entire run. `tx_max_queue_ms` measures how
long the oldest buffered TS byte waits for packetization after the host reads it.
These intervals exclude camera capture, encoder buffering and display delay.
Use a synchronized visual time reference to measure glass-to-glass delay.

A failed or marginal run returns nonzero. TX-only success reports `TX_ONLY`.
Check the summary for send errors, unconfirmed daemon shutdown and CRC failures.
The remaining per-run criteria use `--min-fps`, `--max-fcs-per-pct`,
`--max-dropped-blocks`, `--min-lts-locked` (defaults: 5 fps, 10 %, 0, 1). Apply the
following gates per mode:

| Mode | Gold pass (recommended) | Minimum pass | Fail actions |
| --- | --- | --- | --- |
| **5 MSPS QPSK 1/2 (3.0 Mbps)** — primary | ≥60 s at ≥1.0 km, fps avg ≥12, FCS PER ≤1 %, 0 dropped FEC blocks, MRC gain >1 dB, `lts_locked` stable | fps avg ≥5, FCS PER ≤10 %, 0 dropped blocks, link continuously up | re-align; verify gain/EIRP; fall back to 2.5 MSPS QPSK 1/2 |
| 2.5 MSPS QPSK 1/2 (1.5 Mbps) | ≥10 fps avg, FCS PER ≤2 %, 0 dropped blocks, MRC >1 dB | ≥5 fps avg, FCS PER ≤10 %, 0 dropped blocks | fall back to 2.5 MSPS BPSK 1/2 |
| 2.5 MSPS BPSK 1/2 (0.75 Mbps) | ≥8 fps avg, FCS PER ≤5 %, 0 dropped blocks | ≥5 fps avg, FCS PER ≤10 %, 0 dropped blocks | check site/Fresnel/antenna; consider longer-range study |

Also required for a pass: no link outage >2 s without FCS-OK; `cfo_hz` tracked (record
value; expect hundreds of Hz static offset plus ≤245 Hz Doppler at 30 m/s);
`sfo_ppm_est` within ±150 ppm tracking range without runaway slips; TX/RX gain readback
matches plan; no daemon restarts/crashes; TX safe state after stop. Record the exact
site, GPS distance, antenna heights/gains/tilt, channel, weather, and all log files with
the run summary.

## 8. Bench-to-field checklist

**Before leaving the bench**

- [ ] Both boards reachable; TX = `.201` `ofdm_trx_siso` `0x00050002`, RX = `.200`
      `ofdm_rx_mimo` `0x00050103` (`--no-auto-load` if already loaded; otherwise have
      `output/fpga-platform/plutosky_7020-*/release/system_top.bit.bin` on the host).
- [ ] Conducted sanity run passes at the bench thresholds: 5 MSPS QPSK 1/2 at 96 dB,
      2.5 MSPS QPSK 1/2 at 100 dB, 2.5 MSPS BPSK 1/2 at 103 dB (30 dB pad + TX atten).
- [ ] 1 km field run rehearsed in split-role mode or on the control network; clock sync/battery
      OK; antennas, coax, adapters, GPS, compass/inclinometer packed; weatherproofing.
- [ ] Regulatory check done for Vietnam: in-band center frequency (2.45 GHz), QCVN 54
      limits (EIRP ≤23 dBm, PSD ≤10 dBm/MHz; non-adaptive continuous <10 dBm or
      LBT/CCA/burst/licence), site/BVLOS permissions; non-sensitive test video selected.

**At the field site**

- [ ] Frequency set inside 2400–2483.5 MHz (`--freq 2.45e9`); no 2.495 GHz OTA. Optional SA
      channel scan; choose quietest of 2.437/2.45/2.462 GHz.
- [ ] TX power/EIRP: plan from `--distance-m`, antenna gains and cable losses; verify
      `eirp_dbm ≤ max_eirp_allowed_dbm` printed by the runner. Default continuous
      non-adaptive cap is EIRP <10 dBm (~20 dB TX atten with 14 dBi, ~12 dB with 6 dBi); do
      not raise EIRP above 23 dBm (absolute QCVN 54 cap) or bypass PSD/MU rules. Never use
      0 dB TX attenuation with 14 dBi antennas at short distances; never point close-range
      beams at people.
- [ ] RX gain from the planner (or manual step-gain table): 14 dBi/1 km → 55 dB;
      6 dBi/1 km → 55 dB; 14 dBi/100 m → ~47 dB; bench/conducted → 55 dB at 100 dB
      equivalent loss. Keep `--gain-mode manual`; avoid 55 dB at <100 m without extra TX
      attenuation. Watch `rx_clip_cnt`/`rx0_dbfs`; adjust in 6 dB steps.
- [ ] Antenna alignment: GPS bearing, polarization matched, RX1/RX2 ≥6 cm apart, peak
      RSSI/PER sweep ±15° azimuth / ±10° tilt, recheck both ends.
- [ ] Doppler/CFO preflight: static `cfo_hz` logged and stable (hundreds of Hz to ~1 kHz
      from crystal offset), `sfo_ppm_est` within ±150 ppm, no growing `sfo_total_slips`;
      30 m/s Doppler is only 245 Hz @2.45 GHz (<1 % of 39 kHz subcarrier spacing at
      2.5 MSPS / 78 kHz at 5 MSPS).
- [ ] Security: PHY/MAC has **no encryption or authentication**; OLRV/MPEG-TS is
      plaintext. Use only non-sensitive test video or add application-layer encryption
      before the transport; anyone with an SDR can receive the link.
- [ ] Run the one-command script; watch live status, FCS PER, FEC drops, fps, MRC gain.
- [ ] Stop cleanly (Ctrl+C or duration); check `tx_busy=false`, `tx_phy_en_on_exit=false`;
      save `summary.json`, plots, `last-frame.png`; record site notes and archive logs.

**Escalation if Phase 1 primary fails:** verify alignment/polarization and gain settings;
under the default strict continuous EIRP cap, 2.5 MSPS QPSK 1/2 has ~9.3 dB predicted margin
at 1 km (just below 10 dB) and 2.5 MSPS BPSK 1/2 has ~12.3 dB; drop to those modes (5.4/7 dB
more sensitivity than 5 MSPS QPSK); inspect Fresnel/obstruction and antenna height; if still
failing, collect RSSI/FCS logs and revisit the link budget/antenna plan before Phase 2
(>5 km). To run the 5 MSPS primary at ≥10 dB margin at 1 km, add QCVN 54-compliant LBT/CCA
or a licence/burst mode rather than exceeding the EIRP/PSD/MU limits.

---

**Evidence and traceability:** bench thresholds and measurements in
`results/long-range-modulation-review-2026-12-14/` and
[`long-range-modulation-review.md`](long-range-modulation-review.md); sensitivity grid in
`results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv`;
runner source `projects/ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py` and wrapper
`projects/ofdm-link/scripts/run-long-range-field.sh`.
