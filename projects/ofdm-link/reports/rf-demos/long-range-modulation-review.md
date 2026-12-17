# Long-Range UAV Video Link — Modulation Review, Link Budgets, and Bench Results

**Date:** 2026-12-14 · **Status:** review + bench complete · **Workstream:** D3-LR\
**Scope:** `projects/fpga-platform` (`user_slot_dfe_rf` DFE v2.1 and the OFDM/MIMO slots) and
`projects/ofdm-link` (`ofdm_trx_siso` v5.0, `ofdm_rx_mimo` v5.1, `ofdm_long_range_video.py`).\
**Goal:** review modulation candidates for long-distance (> 10 km) UAV video, with PoC
targets of **> 1 km** and **> 5 km** on the existing PlutoSky 7020 hardware.

**Related documents:**
[`long-range-video-1km.md`](long-range-video-1km.md) (1 km OTA video/MRC/deep-fade baseline),
[`long-range-ota-test-plan.md`](long-range-ota-test-plan.md) (Phase 1 >1 km OTA test plan, field checklist, run script),
[`waveform-lab-campaign.md`](waveform-lab-campaign.md) (OOK/AM/NBFM/FSK/PSK/QAM/OFDM bench),
[`dfe-rf-slot.md`](../../../fpga-platform/docs/dfe-rf-slot.md) (`dfe_rf` v2.1),
[`ofdm-phy-slot.md`](../../../fpga-platform/docs/ofdm-phy-slot.md) (OFDM/MIMO slots),
[`../rf-demos/ofdm-ota/README.md`](../../rf-demos/ofdm-ota/README.md).

---

## 1. Executive summary

The existing hardware is a **2.5–20 MSPS scannable IEEE 802.11a-derived OFDM transceiver**
with an on-FPGA DFE (Polar CFR, DC blocker, IQ compensation, power telemetry), a 1×2 MRC /
2×2 Alamouti-capable RX, and an application-layer GF(256) erasure FEC carrying H.264/H.265
video (`ofdm_trx_siso` on the UAV/TX board → `ofdm_rx_mimo` on the ground/RX board).

Measured and analytical results (details in §4–§6):

| Link target | Modulation / mode | Rate | Required path-loss budget | Practical configuration |
| --- | --- | --- | --- | --- |
| **> 1 km PoC** | OFDM 5 MSPS QPSK 1/2, 1×2 MRC | 3.0 Mbps | 96 dB SISO reliable + 2.5 dB MRC | 6 dBi antennas + 10 dB margin → ~1.0 km; already demonstrated OTA at ~100 dB path loss (186 frames, 15.12 fps, `long-range-video-1km.md`) |
| **> 5 km** | OFDM 2.5 MSPS QPSK 1/2, 1×2 MRC | 1.5 Mbps | 100 dB + 2.5 dB MRC | 14 dBi panels + 10 dB margin → ~10.3 km free-space; 6 dBi → ~1.6 km |
| **> 10 km goal** | OFDM 2.5 MSPS BPSK 1/2, 1×2 MRC | 0.75 Mbps | **103 dB** + 2.5 dB MRC | 14 dBi panels + 10 dB margin → **~14.6 km** free-space; 20 dB margin → 4.6 km |
| > 10 km, higher margin (future) | Single-carrier QPSK / GFSK / CSS | 0.05–0.2 Mbps / kbps | +15…+42 dB est. vs OFDM BPSK | Requires new RTL modem; CSS is telemetry-only (~1–5 kbps), FSK ~50–100 kbps |

**Recommendation:** stay with narrowband OFDM + DFE + MRC + FEC for the >1 km and >5 km
PoC. Switch from 5 MSPS QPSK to **2.5 MSPS BPSK 1/2 (0.75 Mbps, H.265 350 kbps fits)** for
the >5 km / >10 km stretch; it gives ≈ +7 dB link budget over 5 MSPS QPSK 1/2 (≈ +2.2×
range) and a 6.4 µs cyclic prefix (1.9 km multipath guard). Directional antennas (14 dBi
per end) and a 10 dB fade margin close >10 km in free space; a higher fade margin needs
sub-GHz hardware, an external PA/LNA, or a new low-rate modem. These ranges assume 0 dB TX
attenuation; in Vietnam QCVN 54:2020/BTTTT caps 2.4 GHz wideband EIRP at 23 dBm (200 mW)
and PSD at 10 dBm/MHz, and a continuous non-adaptive stream is limited to <10 dBm EIRP for
strict compliance (see §5.5 and the [Phase 1 test plan](long-range-ota-test-plan.md)).
With 14 dBi panels at 1 km under that <10 dBm continuous cap, the predicted fade margin is
5.3 / 9.3 / 12.3 dB for 5 MSPS QPSK / 2.5 MSPS QPSK / 2.5 MSPS BPSK.

Bench (conducted SISO, TX1 → 30 dB pad → RX1, 2.495 GHz, RX gain 55 dB, Polar CFR ON):
- 5 MSPS QPSK 1/2: 0 % FCS error at ≤ 94 dB equivalent loss; 0.12 % at 96 dB (FEC recovers); fails at 100 dB (95.7 %).
- 2.5 MSPS QPSK 1/2: 0.5 % at 100 dB (FEC recovers, 95 frames decoded); fails at 105 dB.
- 2.5 MSPS BPSK 1/2: **0 % at 100 dB; 0.74 % at 102 dB; 6.9 % at 103 dB with all 82 frames delivered thanks to FEC**; 69.5 % at 105 dB; no decode at 110 dB.
- A 10 s run at 2.5 MSPS BPSK, 100 dB equivalent loss delivered **679/679 FCS-OK PSDUs, 110 decoded 720p frames (13.6 fps live)**, 0 dropped FEC blocks.

---

## 2. UAV video-link requirements and constraints

| Requirement | Target / constraint | Notes |
| --- | --- | --- |
| Video payload | 720p H.264/H.265, 200–500 kbps, 10–15 fps | PoC uses H.265 350 kbps at <5 MSPS, H.264 500 kbps at ≥5 MSPS |
| Link direction / topology | Downlink UAV → ground station | UAV carries `ofdm_trx_siso` + TX antenna; ground has `ofdm_rx_mimo` with 2 RX antennas (1×2 MRC) |
| PoC range | > 1 km and > 5 km | > 10 km is the review goal |
| Latency | sub-second glass-to-glass | Existing pipeline has ~160 ms in the 1 km test; CP + frame air time adds at 2.5 MSPS |
| SWaP | Small UAV | Antenna gain vs size, PA power/heat, board + battery weight |
| Mobility | UAV speed up to ~30 m/s | Doppler: 245 Hz @ 2.45 GHz, 580 Hz @ 5.8 GHz, 92 Hz @ 915 MHz — negligible vs 39 kHz subcarrier spacing at 2.5 MSPS |
| Multipath | Low-altitude LOS, ground/sea reflections | OFDM CP 6.4 µs @ 2.5 MSPS = 1.9 km multipath delay; CP 3.2 µs @ 5 MSPS = 960 m |
| Spectrum / regulatory | ISM/hobby or licensed BVLOS bands | EIRP limits apply (see §5.5); OFDM PHY has no LBT/CSMA |
| Security | Optional encryption | PHY has no encryption; use application-layer encryption for video |

**UAV role mapping on the existing hardware:**
- **TX / UAV:** `.201` with `ofdm_trx_siso` (`0x00050002`): on-FPGA OFDM TX (`ofdm_tx_modulator`), standalone Cortex-A9 `pluto_ofdm_tx_daemon`, `DAC_DDS_SEL=2`, and the DFE TX chain (`dfe_tx_cfr_ramp`: Polar CFR + smooth ramp) protecting the PA.
- **RX / ground station:** `.200` with `ofdm_rx_mimo` (`0x00050103`): dual `dfe_dc_blocker` + `dfe_iq_comp` + `dfe_pwr_meter` front-ends on ch0/ch1, shared OFDM sync/gate, 1×2 MRC, SFO/CP-slip tracking, hardware 6..72 Mbps decoder, and `pluto_ofdm_rx_daemon`.
- **Video transport:** `ofdm_long_range_video.py` encodes MPEG-TS H.264/H.265, fragments into 1,128 B `OLRV` chunks with GF(256) `K=6, M=3` erasure FEC, and streams UDP to the TX daemon; the RX host decodes the reassembled MPEG-TS.

---

## 3. Modulation candidates

### 3.1 Candidate comparison (measured OFDM + analytical estimates)

The three OFDM rows are bench-measured (§4). The other rows are first-order analytical
estimates using NF = 5 dB, coherent/non-coherent Eb/N0 requirements at BER ≈ 1e-5,
2–2.5 dB implementation margin, and the same +15.8 dBm nominal PA output; they are
**not** bench-measured and assume a new RTL modem where marked.

| Candidate | Occupied BW | Data rate | Est./meas. sensitivity | Est. SISO loss budget | HW status | Fit for UAV video |
| --- | --- | --- | --- | --- | --- | --- |
| **OFDM BPSK 1/2 @2.5 MSPS** | 2.03 MHz | 0.75 Mbps | **−87.2 dBm (meas.)** | **103.0 dB (meas.)** | Existing RTL | **Best existing long-range mode**; 720p H.265 350 kbps fits |
| **OFDM QPSK 1/2 @2.5 MSPS** | 2.03 MHz | 1.5 Mbps | −84.2 dBm (meas.) | 100.0 dB (meas.) | Existing RTL | Good balance for >5 km |
| **OFDM QPSK 1/2 @5 MSPS** | 4.06 MHz | 3.0 Mbps | −80.8 dBm (meas.) | 96.0 dB (meas.) | Existing RTL | Best for >1 km; 1 km OTA proven |
| OFDM QPSK/16QAM/64QAM @10–20 MSPS | 8–16 MHz | 6–72 Mbps | −82…−65 dBm (802.11a class) | 90–75 dB | Existing RTL | Short range only; not for >5 km |
| Single-carrier QPSK 200 ksym/s R=1/2 | 270 kHz | 0.20 Mbps | −108.5 dBm (est.) | 124.3 dB (est.) | New RTL (modem + equalizer) | +21 dB vs 2.5 MHz OFDM at low rate; needs multipath equalization/new RTL |
| GFSK/2-FSK 100 kbps ±50 kHz | ~200 kHz | 0.10 Mbps | −102.6 dBm (est.) | 118.4 dB (est.) | New RTL | Constant-envelope PA (+2–3 dB TX); low-rate video/telemetry |
| GFSK 50 kbps coded R=1/2 | ~100 kHz | 0.05 Mbps | −110.5 dBm (est.) | 126.3 dB (est.) | New RTL | Telemetry/low-rate video; narrowband |
| CSS/LoRa-like SF7 125 kHz | 125 kHz | 5.5 kbps | ≈ −123 dBm (published class) | 138.8 dB (est.) | New RTL (CSS modem) | Telemetry / backup link; far beyond video rate |
| CSS/LoRa-like SF9 125 kHz | 125 kHz | 0.98 kbps | ≈ −129 dBm (published class) | 144.8 dB (est.) | New RTL | Extreme-range telemetry only |
| 802.11b DSSS 1 Mbps | 22 MHz | 1.0 Mbps | ≈ −95 dBm (reference) | 110.8 dB (est.) | New RTL | +7.8 dB vs 2.5 MSPS BPSK; wideband |
| Analog NBFM composite video | ~6 MHz | analog | ≈ −89.2 dBm (est.) | 105.0 dB (est.) | Waveform-lab software only | Simple fallback (no FEC/encryption/telemetry quality) |

![Occupied bandwidth and link budget for candidate waveforms](assets/long-range-review-candidates.png)

See the [two-board sweep](video-link-sweep.md) for the follow-up measurements.

### 3.2 Why narrowband OFDM + DFE + FEC wins for the PoC

- **Existing, validated RTL** (`ofdm_trx_siso`/`ofdm_rx_mimo`, 8/8 + 7/7 RTL gates, live OTA proven).
- **Rate adaptation for free:** the same PHY gives 0.75, 1.5, 3, 6, 12…72 Mbps by changing rate code and sample rate (2.5/5/10/20 MSPS) with no FPGA rebuild.
- **Multipath robustness:** 6.4 µs CP at 2.5 MSPS (1.9 km delay spread) plus SFO/CP-slip tracking (`OFDM_CTRL=0x1901`), critical for low-altitude UAV paths.
- **Diversity:** 1×2 MRC on the ground provides +2.2…3.0 dB typical diversity gain and +24 dB recovery in a 55 dB single-branch deep fade (proven in the 1 km report).
- **PA efficiency/linearity:** the DFE Polar CFR keeps the OFDM PAPR within the PA/ADC range; H.265 keeps the video bitrate low (350 kbps).
- **Application FEC:** OLRV GF(256) `K=6, M=3` recovers chunk erasures near the sensitivity edge (e.g., 103 dB bench run delivered 100 % of frames with 21 recovered blocks).

**Alternatives need new silicon-level work:** GFSK/FSK, CSS/LoRa, single-carrier QPSK, and DSP require new FPGA slot RTL (modem, filters, equalizer) and cannot be loaded today. They are the right next step only if the field trial shows the 2.5 MSPS BPSK budget is insufficient or if a low-rate telemetry/command link is required (FSK/CSS).

### 3.3 Comparison with commercial Wi-Fi 6 transceivers/RF front-ends (MediaTek, Realtek, Qualcomm)

AD9361 is a general-purpose RF agile transceiver (2R2T, raw IQ, no MAC/PHY); MediaTek,
Realtek, and Qualcomm parts are mostly Wi-Fi/BT SoCs integrating MAC + baseband + RF
(+ FEM control or integrated PA/LNA/filter), and their discrete RF front-end modules
(FEMs, e.g. Skyworks/Qorvo) contain only PA/LNA/switch/filter. The comparison below is
therefore at two levels: wideband SDR transceiver vs standard Wi-Fi 6 SoC/module, and the
FEM as an RF complement rather than a substitute.

**Frequency-band lock:** commercial Wi-Fi 6 chips are **band-limited**, not locked to one
single frequency. Their RF FEM/baluns/filters/PA/LNA and PLL/channel plan/calibration/
regulatory tables restrict operation to Wi-Fi channels in 2.4 GHz (2400–2483.5 MHz),
5 GHz (5150–5850 MHz), or 6 GHz (5925–7125 MHz), with fixed 20/40/80/160 MHz channel
bandwidths. Within a band they tune to standard channel centers, but they cannot operate
at arbitrary frequencies (433/915 MHz, 2.495 GHz, continuous tuning) or at narrow custom
bandwidths. Exceptions are different Wi-Fi standards: 802.11ah (sub-GHz 863–868 /
902–928 MHz) and 802.11ad/ay (60 GHz). AD9361 is continuous: RX 70 MHz–6 GHz, TX
47 MHz–6 GHz, channel bandwidth ~200 kHz–56 MHz, raw IQ (the PlutoSky balun is 4.5–3000 MHz,
so 5.8 GHz requires changing that front-end even though the AD9361 chip covers 6 GHz).

**Representative Wi-Fi 6 sensitivity (module datasheet values, 2.4 GHz unless noted):**

| Device | Config | Receiver sensitivity | TX power |
| --- | --- | --- | --- |
| MediaTek MT7915/MT7916 (AW7915-NP1/AW7916-NPD module) | 4×4 / 2×2 Wi-Fi 6/6E | 11b −99 dBm @11 Mbps; 11g −95 @54 Mbps; HT20 MCS7 −90 (5 GHz −85); HE20 MCS11 −61; MCS0 not listed (same class ≈ −92…−95 @HE20 MCS0) | up to +23 dBm @11b, +20 dBm @HE20 MCS9 (module) |
| MediaTek MT7922 (Filogic 330) | 2×2 Wi-Fi 6E, 2.4/5/6 GHz, 160 MHz | same MT79xx receiver class (≈ −92…−95 @HE20 MCS0, module-dependent) | module ~17–20 dBm/chain |
| Realtek RTL8852BE (LC-8852BE module) | 2×2 Wi-Fi 6, 2.4/5 GHz, 80 MHz | 2.4 GHz: 11b −90 @1 Mbps, 6 Mbps −82, HT20 MCS0 −82, HE20 MCS0 −82, HE20 MCS11 −52; 5 GHz: HT20 MCS0 −85, VHT20 MCS0 −82, HE80 MCS0 −73 | +17 dBm @11b, +15 dBm @54M, +14 dBm @MCS7/MCS11 |
| Qualcomm QCA6391 / QCC744 | 2×2 / 1×1 Wi-Fi 6 | 2.4 GHz: 11b 1 Mbps −95…−99; 6 Mbps OFDM −94; HT20 MCS0 −94; HE20 MCS0 −93; HE40 MCS0 −89; HE20 MCS9 −70 | ~+17…+21 dBm |
| Qualcomm QCN9024/QCN9074 (DR9074-Triband 4×4 module) | 4×4 Wi-Fi 6E, 2.4/5/6 GHz, 160 MHz | 2.4 GHz: 11b 1 Mbps −102, 11 Mbps −95, 6 Mbps −97, VHT20/HE20 MCS0 −95, HE40 MCS0 −92, HE20 MCS11 −69; 5 GHz: VHT20 MCS0 −97, HE20 MCS0 −96, HE80 −91, HE160 −86, HE160 MCS11 −59 | up to ~20 dBm/chain (module up to 23 dBm/chain in some designs) |
| Reference: TI CC3350MOD (Wi-Fi 6 2×2) | 2×2, 2.4 GHz | 1 Mbps −96.1; 6 Mbps −91.3; HT/HE MCS0 −91; 54 Mbps −73.6; MCS7 −71…−72.2 | +17.8 dBm |

These are module-level numbers (they include each module's FEM/LNA/filter, calibration,
PER definition, and possibly multi-chain combining); they are not equivalent to a bare
AD9361 chip with no external LNA/filter. Within Wi-Fi 6 modules, sensitivity spreads by
~10–15 dB (budget Realtek module spec ≤ −82 dBm @HE20 MCS0 vs Qualcomm 4×4 module
−95 dBm).

**AD9361 RF capability vs these numbers:** AD9361 has NF ≈ 2 dB @800 MHz, ≈ 3 dB @2.4 GHz,
RX gain 0–76 dB. Noise-floor limits at NF 3 dB: **−107.0 dBm @2.5 MHz**, −104.0 @5 MHz,
−98.0 @20 MHz, −95.0 @40 MHz, −93.5 @56 MHz. Adding ~8–10 dB for BPSK/QPSK 1/2 SNR plus
implementation gives ~−97…−99 dBm @2.5 MHz and ~−88…−90 dBm @20 MHz. Therefore:
- At the **same 20 MHz channel**, AD9361's RF capability is in the same class as Wi-Fi 6
  modules; high-end Qualcomm/MediaTek modules with integrated FEM/LNA and multi-chain
  combining can measure a few dB better, while low-cost Realtek module specs can be
  worse. Commercial Wi-Fi 6 modules also use LDPC and factory RF calibration.
- At **2.5 MHz**, no commercial Wi-Fi 6 chip can operate (minimum 20 MHz); AD9361 has a
  **~9 dB noise-bandwidth advantage** (5 MSPS → 4.15 MHz gives ~6 dB), but our measured
  nominal thresholds (−80.8 / −84.2 / −87.2 dBm for 5 MSPS QPSK / 2.5 MSPS QPSK /
  2.5 MSPS BPSK) are still ~10–13 dB above the theoretical NF-3 dB estimate at 2.5 MHz.
  That gap means either the nominal `P_tx = +15.8 dBm` reference is overestimated or the
  PlutoSky system still has implementation/front-end loss (no external LNA/filter,
  AGC/IQ/CFO/phase-noise/PHY loss). The equivalent-loss thresholds (96/100/103 dB) are
  direct measurements and remain valid; a calibrated conducted sensitivity test with a
  power meter/SA or known source is needed to separate the two causes.

**Strengths/weaknesses for this application:** AD9361 wins on continuous frequency
tuning (433/915 MHz and arbitrary centers), 200 kHz–56 MHz bandwidth, FDD/TDD, raw IQ,
custom PHY/MAC/DFE/CFR/MRC/LBT experiments, and deterministic timing; it loses on
integration, cost, power, size, certification and integrated TX power. Wi-Fi 6 SoCs win
on cost/power/size, integrated FEM, MAC/PHY/LDPC/OFDMA/MIMO, 160 MHz throughput and
built-in LBT/CSMA (adaptive under QCVN 54); they cannot do narrowband 2.5 MHz, sub-GHz,
FDD or raw IQ/custom waveforms. Hybrid use is possible: keep AD9361 for the custom
long-range link and consider a commercial Wi-Fi 6 module for standard control/telemetry
or backup, and/or a commercial 2.4 GHz FEM around the AD9361 front-end.

---

## 4. Bench measurements (2026-12-14)

### 4.1 Setup

- `.201` `ofdm_trx_siso` (`0x00050002`) → **30 dB SMA pad** → `.200` `ofdm_rx_mimo` (`0x00050103`), RX1 only (SISO).
- Center 2.495 GHz, RX gain 55 dB (manual), TX attenuation swept; `--no-polar-cfr` only in the A/B run; otherwise **Polar CFR ON** (`CTRL=0x289`, `TX_CLIP_THRESH=0x4800`), **OFDM_CTRL=0x1901** (SFO tracking on), SISO mode (`OFDM_MIMO_CTRL=0x04`, RX DFE DC blocker enabled `CTRL=0x84`).
- 720p H.265 video at 350 kbps (`--codec h265 --bitrate-kbps 350`), GF(256) FEC K=6/M=3, 8 s runs.
- **"Equivalent path loss"** = 30 dB pad + TX attenuation (the same 0 dBi convention as the 1 km report, where air loss 65 dB + TX attenuation was used). No antenna gain is included.
- Host tool: `projects/ofdm-link/rf-demos/ofdm-ota/ofdm_long_range_video.py --role both --headless --no-auto-load --mimo-mode siso ...` (standalone Cortex-A9 daemons deployed automatically).

### 4.2 FCS error rate vs equivalent path loss

| Equivalent loss | 5 MSPS QPSK 1/2 (3.0 Mbps) | 2.5 MSPS QPSK 1/2 (1.5 Mbps) | 2.5 MSPS BPSK 1/2 (0.75 Mbps) |
| --- | --- | --- | --- |
| 70 dB | 0.00 % (96 frames) | — | — |
| 80 dB | 0.00 % (93 frames) | 0.00 % (95 frames) | — |
| 90 dB | 0.00 % (96 frames) | 0.00 % (91 frames) | 0.00 % (82 frames) |
| 94 dB | 0.00 % (96 frames) | — | — |
| 96 dB | 0.12 % (97 frames, 1 FEC rec) | — | — |
| 98 dB | 16.01 % (61 frames, 50 FEC rec) | — | — |
| 100 dB | **95.67 % (0 frames)** | 0.50 % (95 frames, 3 FEC rec) | **0.00 % (84 frames)** |
| 102 dB | — | 39.54 % (0 frames, 30 FEC rec) | **0.74 % (82 frames, 3 FEC rec)** |
| 103 dB | — | 84.94 % (0 frames) | **6.89 % (82 frames, 21 FEC rec, 0 dropped)** |
| 105 dB | — | 100 % (0 frames) | 69.50 % (0 frames, 1 FEC rec) |
| 110 dB | — | — | 100 % (0 frames) |

(Values in parentheses are decoded 720p frames and GF(256) blocks recovered by FEC in a
nominal 8 s run; frame counts vary with the startup period.)

![Measured OFDM packet error rates and estimated range by antenna gain](assets/long-range-review-sensitivity.png)

### 4.3 Measured sensitivity and IEEE reference comparison

| Mode | Effective rate | Measured reliable threshold | Nominal sensitivity | IEEE 802.11a reference scaled to BW | Measured − scaled reference |
| --- | --- | --- | --- | --- | --- |
| 5 MSPS QPSK 1/2 | 3.0 Mbps | 96 dB | −80.8 dBm | −85.0 dBm | +4.2 dB (implementation loss) |
| 2.5 MSPS QPSK 1/2 | 1.5 Mbps | 100 dB | −84.2 dBm | −88.0 dBm | +3.8 dB (implementation loss) |
| 2.5 MSPS BPSK 1/2 | 0.75 Mbps | **103 dB** | **−87.2 dBm** | −91.0 dBm | +3.8 dB (implementation loss) |

Reference = 802.11a 20 MSPS sensitivities (6 Mbps −82 dBm, 12 Mbps −79 dBm) scaled by the
sample-rate bandwidth factor (−9.03 dB at 2.5 MSPS, −6.02 dB at 5 MSPS). Nominal sensitivity
uses the host's nominal PA reference (+15.8 dBm at 0 dB TX attenuation); the **differences
between modes are direct bench measurements**.

**Re-check of the "+4 dB vs BW-scaled 802.11a sensitivity" claim (BPSK at 2.5 MSPS):**

1. Reference scaling: the IEEE 802.11a 6 Mbps (BPSK 1/2) minimum sensitivity is **−82 dBm at
   20 MSPS** (10 % PER). Narrowing the occupied bandwidth to 2.5 MSPS reduces the noise
   bandwidth by `20/2.5 = 8`, giving `10·log10(8) = 9.03 dB`:
   `−82 + 9.03 = −91.03 dBm`.
2. Measured nominal sensitivity: `P_tx − L_reliable = +15.8 dBm − 103.0 dB = −87.2 dBm`.
3. Difference: `−87.2 − (−91.03) = +3.83 dB`. The receiver therefore needs **3.8 dB more
   signal power than the BW-scaled 802.11a reference** — a ~3.8 dB implementation *loss*,
   not a +4 dB sensitivity advantage. The claim "+4 dB vs BW-scaled 802.11a sensitivity"
   does **not** hold as an advantage; the defensible statement is that the measured
   implementation is within ~4 dB of the BW-scaled reference (4.2 dB at 5 MSPS QPSK 1/2,
   3.8 dB at 2.5 MSPS QPSK 1/2, 3.8 dB at 2.5 MSPS BPSK 1/2).
4. Caveats: `P_tx = +15.8 dBm` is the host's nominal PA reference (not a calibrated
   power-meter reading; a ±2–3 dB error shifts absolute sensitivity). The IEEE reference
   is specified at 10 % PER while our threshold is the reliable video-FEC point
   (2.5 MSPS BPSK at 103 dB: 6.9 % FCS error, 82 frames decoded, 21 FEC blocks recovered,
   0 dropped). The BW scaling assumes thermal-noise-limited sensitivity for the same
   modulation/coding and ignores front-end bandwidth differences, so ~4 dB is an
   implementation-loss estimate rather than a calibrated receiver measurement.
   §3.3 adds the commercial Wi-Fi 6 comparison (module sensitivities −91…−95 dBm at
   20 MHz HE20 MCS0 in high-end modules): after bandwidth normalization that is roughly
   −100…−104 dBm at 2.5 MHz, while the AD9361 NF-3 dB noise floor is −107 dBm at 2.5 MHz.
   Our nominal −87.2 dBm at 2.5 MSPS BPSK is therefore ~10–13 dB above the AD9361
   NF-limited estimate (or implies `P_tx` is overestimated); the relative thresholds are
   measured, but a calibrated conducted sensitivity test is still needed for absolute dBm.

### 4.4 End-to-end evidence at 100 dB equivalent loss (2.5 MSPS BPSK 1/2)

10 s run, TX attenuation 70 dB + 30 dB pad, RX gain 55 dB, H.265 350 kbps:
- RX daemon: `packets_ok = 679`, `packets_dropped_fcs = 0`, `fcs_ok_cnt = 679`;
- Video: `rx_frames_decoded = 110` (13.6 fps live), `FEC blocks_ok = 75`, recovered = 0, dropped = 0;
- Decoded frame PNG: `projects/ofdm-link/results/long-range-modulation-review-2026-12-14/lr_bpsk_100db.png`;
- Telemetry: `tx_clip_cnt = 37,544` (Polar CFR active, `CTRL=0x289`), `sfo_ppm_est = +50.9 ppm` (SFO tracking active), `cfo_hz = 770 Hz`, `mimo_mode` SISO.

### 4.5 DFE Polar CFR A/B (2.5 MSPS BPSK 1/2, 100 dB equivalent loss)

| DFE config | TX CTRL | TX clip count | FCS ok/bad | Frames | FEC blocks |
| --- | --- | --- | --- | --- | --- |
| Polar CFR ON (default) | `0x00000289` | 29,313 | 538 / 0 | 84 | 60 ok / 0 rec |
| CFR OFF (DFE bypass) | `0x00000083` | 0 | 531 / 0 | 82 | 59 ok / 0 rec |

In this clean conducted bench both configurations decode error-free at 100 dB equivalent
loss; the DFE Polar CFR engaged **29,313** times at the `0x4800` clip threshold while CFR
OFF bypasses the clipper entirely (0 clips). The TX peak telemetry register reads near full
scale (32,752) in both cases (pre-CFR measurement), so the clip/saturation counter is the
indicator of DFE CFR activity. The CFR's purpose is to hold the OFDM peak envelope at the
configured threshold and protect an external PA (the 1 km OTA run logged 39,330 clips
protecting the TX chain). The DFE is active in every long-range bench run above
(`CTRL=0x289` TX, `CTRL=0x84` RX DC blocker).

---

## 5. Link-budget model and range results

### 5.1 Model

```
P_rx = P_tx + G_tx + G_rx + G_mrc − FSPL(d) − L_extra
FSPL(dB) = 32.44 + 20·log10(f_MHz) + 20·log10(d_km)
Range: d_km = 10^((L_reliable + G_mrc + G_tx + G_rx − margin − 32.44 − 20·log10(f_MHz)) / 20)
```
- `P_tx = +15.8 dBm` nominal (PGA-102+ at 0 dB TX attenuation; external PA +30 dBm adds +14.2 dB → ×5.2 range).
- `G_mrc = +2.5 dB` for 1×2 MRC (measured +2.2 dB OTA at 1 km, +2.87/+3.0 dB loopback; +24 dB recovery in a 55 dB deep branch fade).
- `L_reliable` = measured SISO reliable thresholds: 96 dB (5 MSPS QPSK), 100 dB (2.5 MSPS QPSK), 103 dB (2.5 MSPS BPSK).
- Antenna gain per end: 0 / 6 / 14 dBi. Fade margin: 0 / 10 / 20 dB.

### 5.2 Free-space range at 2.45 GHz (km, with 1×2 MRC)

| Mode | Antenna per end | 0 dB margin | 10 dB margin | 20 dB margin |
| --- | --- | --- | --- | --- |
| 5 MSPS QPSK 1/2 (3.0 Mbps) | 0 dBi | 0.82 | 0.26 | 0.08 |
| | 6 dBi | 3.26 | 1.03 | 0.33 |
| | 14 dBi | 20.6 | 6.51 | 2.06 |
| 2.5 MSPS QPSK 1/2 (1.5 Mbps) | 0 dBi | 1.30 | 0.41 | 0.13 |
| | 6 dBi | 5.17 | 1.64 | 0.52 |
| | 14 dBi | 32.7 | **10.3** | 3.26 |
| 2.5 MSPS BPSK 1/2 (0.75 Mbps) | 0 dBi | 1.84 | 0.58 | 0.18 |
| | 6 dBi | 7.31 | 2.31 | 0.73 |
| | 14 dBi | 46.1 | **14.6** | 4.61 |

**Sensitivity table — fade margin (6/10/15/20 dB) × antenna gain (0/8/14 dBi) × total
cable/connector loss (0–3 dB):** free-space range (km) at 2.45 GHz for 2.5 MSPS BPSK 1/2
with 1×2 MRC (+2.5 dB). Each cell lists `loss 0 / 1 / 2 / 3 dB`, where loss is the **total
TX+RX cable/connector loss**. The full grid for all three measured modes is in
`results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv`.

| Fade margin | 0 dBi (loss 0/1/2/3 dB) | 8 dBi (loss 0/1/2/3 dB) | 14 dBi (loss 0/1/2/3 dB) |
| --- | --- | --- | --- |
| 6 dB | 0.92 / 0.82 / 0.73 / 0.65 | 5.81 / 5.17 / 4.61 / 4.11 | 23.11 / 20.60 / 18.36 / 16.36 |
| 10 dB | 0.58 / 0.52 / 0.46 / 0.41 | 3.66 / 3.26 / 2.91 / 2.59 | 14.58 / 13.00 / 11.58 / 10.32 |
| 15 dB | 0.33 / 0.29 / 0.26 / 0.23 | 2.06 / 1.84 / 1.64 / 1.46 | 8.20 / 7.31 / 6.51 / 5.81 |
| 20 dB | 0.18 / 0.16 / 0.15 / 0.13 | 1.16 / 1.03 / 0.92 / 0.82 | 4.61 / 4.11 / 3.66 / 3.26 |

At 14 dBi per end and 10 dB fade margin, cable loss 0/1/2/3 dB gives 6.51/5.81/5.17/4.61 km
for 5 MSPS QPSK 1/2 and 10.32/9.20/8.20/7.31 km for 2.5 MSPS QPSK 1/2 (BPSK row above:
14.58/13.00/11.58/10.32 km).

The §5.2 rows above assume 0 dB TX attenuation (no regulatory cap). In Vietnam,
QCVN 54:2020/BTTTT limits 2.4 GHz non-FHSS wideband data to **EIRP ≤23 dBm (200 mW)** and
**PSD ≤10 dBm/MHz**; non-adaptive equipment with declared RF power ≥10 dBm must also meet
**MU = (Pout/200 mW)·DC ≤10%**, Tx-sequence ≤10 ms and Tx-gap ≥3.5 ms. A continuous
non-adaptive stream is therefore limited to **EIRP <10 dBm** (32 dBm is not a Vietnamese
license-exempt limit). The EIRP/PSD/MU-compliant 1 km settings are in
[`long-range-ota-test-plan.md`](long-range-ota-test-plan.md).

### 5.3 Frequency scaling (2.5 MSPS BPSK 1/2, 1×2 MRC, 10 dB fade margin)

| Antenna per end | 433 MHz | 915 MHz | 2.45 GHz | 5.8 GHz |
| --- | --- | --- | --- | --- |
| 0 dBi | 3.28 km | 1.55 km | 0.58 km | 0.25 km |
| 6 dBi | 13.1 km | 6.19 km | 2.31 km | 0.98 km |
| 14 dBi | 82.5 km | 39.1 km | 14.6 km | 6.16 km |

**Hardware verification of the sub-GHz scaling claims (2026-12-14):**

| Claim | Range multiplier check | RF front-end check | Verdict |
| --- | --- | --- | --- |
| 915 MHz ≈ 2.7× | `20·log10(2450/915) = 8.56 dB` → `10^(8.56/20) = 2.68×` (39.1 / 14.6 = 2.68) | Schematics (`refs/plutosky-hw/PlutoSky-7020_Schematic_PA.pdf`, sheet 15): TX1/TX2 and RX1/RX2 each use a **TC1-1-13M+** 1:1 balun (4.5–3000 MHz, 0.5 dB typ mid-band; datasheet max ≤2 dB 1–2 GHz, ≤3 dB 2–3 GHz); TX1/TX2 add a **PGA-102+** wideband amplifier (50–6000 MHz, ~15.9 dB typ); RX ports have no LNA or band filter; the RF paths use 330 nH chokes + 18 pF coupling/matching caps, not a band-specific filter. The AD936x synthesizer range is 70 MHz–6 GHz and was verified on this hardware by the SA CW tests at 70.1 MHz and 5.999 GHz. | **Partly verified** — multiplier math and front-end band coverage verified from schematic/datasheet; 915 MHz conducted TX power/sensitivity were not measured; 915 MHz antennas were not verified/are not interchangeable with 2.4 GHz ones; in Vietnam the license-exempt band is 918.4–923 MHz (RFID ≤500 mW ERP; generic SRD/LPWAN ≤25 mW ERP) — 915 MHz is not in band |
| 433 MHz ≈ 5.7× | `20·log10(2450/433) = 15.05 dB` → `10^(15.05/20) = 5.66×` (82.5 / 14.6 = 5.65) | Same wideband front-end: both baluns (4.5–3000 MHz) and the PGA-102+ (50–6000 MHz) cover 433 MHz; no band filters. At 433 MHz the 18 pF capacitor reactance is ≈20 Ω (vs ≈3.6 Ω at 2.45 GHz) and the balun/PA low-band gain differs, so transmit/receive loss must be characterized. | **Partly verified** — multiplier math and band coverage verified; 433 MHz conducted TX power/sensitivity, balun/cap loss and PA gain need measurement; 433 MHz antennas not verified; Vietnam 433.05–434.79 MHz limits: RFID ≤10 mW ERP, remote/telemetry/LPWAN ≤25 mW ERP |

No 2.45 GHz antenna can be reused at 433/915 MHz; half-wave lengths are ≈35 cm
(433 MHz), ≈16 cm (915 MHz) and ≈6 cm (2.45 GHz). The range numbers above are unchanged:
they are free-space geometric projections that assume identical antenna gain and receiver
sensitivity, not measured sub-GHz link results.

### 5.4 FSPL reference (dB)

| Frequency | 1 km | 5 km | 10 km | 20 km |
| --- | --- | --- | --- | --- |
| 433 MHz | 85.2 | 99.2 | 105.2 | 111.2 |
| 915 MHz | 91.7 | 105.7 | 111.7 | 117.7 |
| 2.45 GHz | 100.2 | 114.2 | 120.2 | 126.2 |
| 5.8 GHz | 107.7 | 121.7 | 127.7 | 133.7 |

### 5.5 UAV propagation and regulatory notes

- **Fresnel zone:** at mid-path, r = 17.32·√(d1·d2/(f_GHz·d)); 10 km @ 2.45 GHz → r ≈ 17.5 m
  (60 % clearance ≈ 10.5 m); 5 km → ≈ 12.4 m (7.4 m clearance). Maintain LOS and ground
  clearance above terrain/vegetation; sea/ground reflections can be mitigated by antenna
  height and MRC.
- **Doppler:** 245 Hz at 2.45 GHz for 30 m/s (≈ 0.6 % of the 39 kHz subcarrier spacing at
  2.5 MSPS); CFO tracking and SFO tracking are already in the OFDM PHY.
- **Regulatory (Vietnam, verified 2026-12-14):** **QCVN 54:2020/BTTTT** (issued with
  Circular 35/2020/TT-BTTTT; license-exempt list Circular 08/2021/TT-BTTTT, with the
  2.4 GHz limits unchanged by Circular 01/2025/TT-BKHCN):
  - **2400–2483.5 MHz wideband data (OFDM/DSSS): EIRP ≤ 23 dBm (200 mW) and PSD
    ≤ 10 dBm/MHz.** **32 dBm (1.58 W) is not a Vietnamese license-exempt limit** —
    some vendor pages list 32 dBm as a hardware maximum, not the legal EIRP cap.
    **2.495 GHz is outside the band** (11.5 MHz above 2483.5 MHz); use 2.45 GHz for OTA.
  - **Non-adaptive equipment** (no LBT/CCA) with declared RF power ≥ 10 dBm must satisfy
    duty-cycle/Tx-sequence/Tx-gap and **MU = (Pout/200 mW)·DC ≤ 10 %**, Tx-sequence
    ≤ 10 ms, Tx-gap ≥ 3.5 ms; these clauses do not apply below 10 dBm EIRP. The current
    OFDM PHY has no LBT/CCA and streams continuously (DC = 100 %), so strict license-exempt
    EIRP is **< 10 dBm** (14 dBi → ≥ 20 dB TX attenuation, EIRP ≈ 9.3 dBm). With 14 dBi
    panels at 1 km this gives 5.3 / 9.3 / 12.3 dB predicted fade margin for 5 MSPS QPSK /
    2.5 MSPS QPSK / 2.5 MSPS BPSK.
  - **Adaptive LBT/CCA equipment** follows QCVN 54 §2.3.2.6 (exempt from MU/Tx-sequence)
    and remains subject to EIRP ≤ 23 dBm and PSD ≤ 10 dBm/MHz. For narrowband OFDM the PSD
    limit binds: ≈ 16.2 dBm EIRP at 5 MSPS (4.15 MHz) and ≈ 13.2 dBm at 2.5 MSPS
    (2.08 MHz), giving 11.3 dB 1 km margin for 5 MSPS QPSK with 14 dBi panels. Burst/duty
    gating (≤ 10 ms on, ≥ 3.5 ms off, MU ≤ 10 %) or a licence/special permission are the
    other ways to raise EIRP.
  - Other VN bands: 433.05–434.79 MHz (RFID ≤ 10 mW ERP, SRD/LPWAN ≤ 25 mW ERP);
    918.4–923 MHz (RFID ≤ 500 mW ERP, SRD/LPWAN ≤ 25 mW ERP; 915 MHz not in band);
    5 GHz WLAN 5150–5350 MHz ≤ 200 mW EIRP & 10 mW/MHz, 5470–5725 MHz ≤ 1 W EIRP &
    50 mW/MHz (TPC; 500 mW/25 mW/MHz without), 5725–5850 MHz ≤ 1 W EIRP & 50 mW/MHz;
    6 GHz 5925–6425 MHz ≤ 200 mW indoor / ≤ 25 mW outdoor, UAS/drones not allowed.
  - A +30 dBm external PA needs a matching EIRP reduction/licence; BVLOS/site permissions
    still apply.
- **Interference:** 2.4 GHz ISM is shared with Wi-Fi; the OFDM PHY has no LBT/CSMA, so
  channel selection and duty-cycle/frequency planning are needed. The SA (`sa_fft`) can
  survey the site before the flight.
- **Security:** no link-layer encryption; encrypt video at the application layer if needed.

---

## 6. DFE (`user_dfe` / `user_slot_dfe_rf`) status and role

The DFE user slot `projects/fpga-platform/rtl/user_slot/user_slot_dfe_rf.v` (`dfe_rf`
`0x00020101`) is complete and was re-verified for this review:

| Check | Result |
| --- | --- |
| Tier-1 RTL sim (`tests/sim/run-sim.sh`) | **8/8 PASS** (`TC-SIM-01..08`): bit-exact bypass; RX DC blocker; TX clipper; CDC clock-loss immunity (also at 4 MHz slow `l_clk`); TX burst ramp; **RX IQ comp IRR 16.7 → 78.6 dB (+61.9 dB)**; **Polar CFR max phase error 0.003°** (vs 11.3° rectangular clip), max magnitude error 2.51 %, power telemetry |
| Hardware verification (2026-12-05, kept from `dfe-rf-slot.md`) | `TC-HW-01/02/04/05a/07` PASS; `tc-hw-dfe-dsp.py` PASS on `.200`/`.201` (DC mean 0.0, Polar CFR 0.062°, RX IQ IRR +80.5 dB, 101.6 Mbit bypass 0 errors) |
| Integration in long-range profiles | `ofdm_trx_siso` (`0x00050002`): RX DC/IQ/power + TX Polar CFR/ramp/power ch0 (same file set); `ofdm_rx_mimo` (`0x00050103`): DFE on **both** ch0 and ch1 (`0x44/0x48/0xAC/0xB0` IQ CSRs, `0x0C`, `0x3C/0xA4/0x40` telemetry) |
| Live use in this bench | TX `CTRL=0x289` (Polar CFR, `TX_CLIP_THRESH=0x4800`), RX `CTRL=0x84` (RX DC blocker); CFR A/B (§4.5); TX clip counts 18k–31k per run; SFO/CFO tracking active (`0x88` SFO telemetry) |

**DFE gaps for the UAV long-range goal (future):**
- Link-adaptive **TX power / rate control** driven by the existing RX telemetry (`rx0_pwr_avg`, `rx1_pwr_avg`, `lts_score`, FCS PER) — currently static configuration.
- **DPD** (memory-polynomial) if an external PA is added; Polar CFR already protects the PA envelope (clip counter 29,313 vs 0 with CFR off in the §4.5 A/B; pre-CFR TX peak telemetry reads near full scale in both cases).
- **Narrower channel filter / decimation** and optional 1.25 MSPS mode (+3 dB potential) — requires PHY/RF sample-rate validation.
- Optional new modem slot (FSK/GFSK or CSS) for telemetry/backup at >10 km if the OFDM rate/robustness trade-off is insufficient.

---

## 7. PoC roadmap and acceptance gates

| Phase | Target | Configuration | Bench evidence | Field gate |
| --- | --- | --- | --- | --- |
| **1 (>1 km)** | >1 km 720p video | `ofdm_trx_siso` 5 MSPS QPSK 1/2 + Polar CFR → `ofdm_rx_mimo` 1×2 MRC + OLRV FEC, 6–14 dBi | SISO 96 dB reliable (bench); 1 km OTA 186 frames, 15.12 fps (`long-range-video-1km.md`) | ≥1 km LOS, ≥120 frames, MRC >1 dB, 0 dropped blocks — see [`long-range-ota-test-plan.md`](long-range-ota-test-plan.md) |
| **2 (>5 km)** | >5 km 720p video | 2.5 MSPS QPSK 1/2 (1.5 Mbps) or BPSK 1/2 (0.75 Mbps), 1×2 MRC, 14 dBi panels | SISO 100 dB (QPSK) / 103 dB (BPSK) reliable; 100 dB BPSK run **110 frames / 13.6 fps, 0 FCS errors** | ≥5 km LOS, ≥10 dB fade margin in link budget, video ≥5 fps, 0 dropped FEC blocks |
| **3 (>10 km)** | >10 km 720p video | 2.5 MSPS BPSK 1/2 + 1×2 MRC + 14 dBi tracking panels; optional +30 dBm PA or sub-GHz front-end | Link budget 14.6 km @10 dB margin; 39 km @915 MHz (est.) | ≥10 km LOS, link-budget margin ≥10 dB, video ≥5 fps; evaluate sub-GHz / low-rate modem if margin <10 dB |

**Operational steps:** (1) validate 2.5 MSPS BPSK/QPSK with 1×2 MRC on the bench/OTA at
known path loss; (2) add RSSI/PER-driven rate switching (5 MSPS QPSK near the base, 2.5 MSPS
BPSK at range); (3) plan antennas/tracking and LOS/Fresnel clearance; (4) field-test in
stages (1 km, 5 km, 10 km) with GPS range logging.

---

## 8. Evidence and reproducibility

**Result artifacts (2026-12-14):**
- `projects/ofdm-link/results/long-range-modulation-review-2026-12-14/` — sweep summaries
  (`lr_sweep_results.json`, `lr_sweep2_results.json`), detailed per-run JSONs (`/tmp/lr_results/*.json`),
  CFR A/B JSON (`lr_no_cfr.json`), and decoded frame PNG (`lr_bpsk_100db.png`).
- `projects/ofdm-link/results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv` —
  full fade-margin × antenna-gain × cable-loss range grid for all measured modes.
- `projects/ofdm-link/reports/rf-demos/assets/long-range-review-sensitivity.png` — measured
  PER curves and range-vs-antenna-gain chart.
- `projects/ofdm-link/reports/rf-demos/assets/long-range-review-candidates.png` — candidate
  bandwidth vs link-budget map.
- Phase 1 field test plan and run scripts: [`long-range-ota-test-plan.md`](long-range-ota-test-plan.md),
  `projects/ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py`,
  `projects/ofdm-link/scripts/run-long-range-field.sh`.

**Follow-up validation (2026-12-14):**
- **10-minute soak** at the 100 dB BPSK point (2.5 MSPS BPSK 1/2, SISO, 30 dB pad + 70 dB
  TX atten, RX gain 55, H.265 350 kbps): **PASS** — `8,820` decoded frames (14.55 fps avg,
  live range 13.5–15.6 fps), `41,727 / 41,728` FCS-OK (1 FCS error, 0.0 % PER), `4,636`
  FEC blocks OK / `1` recovered / `0` dropped; no drift or CDC clock-loss events (CFO
  −210…+1,860 Hz, SFO estimate within ±200 ppm, `lts_locked` throughout). Evidence:
  `results/long-range-modulation-review-2026-12-14/soak-bpsk-100db-10min/`.
- **Field runner live check:** `run-long-range-field.sh` was validated end-to-end at the
  same 100 dB point (15 s and 8 s runs); it logged telemetry, generated `summary.json` +
  `field-plot.png` + `last-frame.png`, and stopped with both daemons gone, `CTRL=0x83`,
  `tx_phy_en_on_exit=false`, `tx_busy=false`.
- **Not performed:** the conducted 1×2 MRC vs SISO A/B at 103 dB needs a splitter/feed to
  RX2 (the bench links TX1 → pad → RX1 only; existing OTA MRC gain is +2.20 dB in
  `long-range-video-1km.md`). Sub-GHz 433/915 MHz measurements were also not run; their
  status is schematic/datasheet verification only (see §5.3).

**Long-range bench command (example, 2.5 MSPS BPSK at 100 dB equivalent loss):**
```bash
python3 projects/ofdm-link/rf-demos/ofdm-ota/ofdm_long_range_video.py \
  --role both --headless --no-auto-load --codec h265 --bitrate-kbps 350 \
  --sample-rate 2500000 --rate 6 --freq 2.495e9 \
  --tx-atten 70 --rx-gain 55 --mimo-mode siso --duration 10 \
  --out-json /tmp/lr.json --out-png /tmp/lr.png
```
(Pre-load `ofdm_trx_siso` on `.201` and `ofdm_rx_mimo` on `.200`; the script deploys the
ARM daemons and configures the AD9361/CSRs.)

**Link-budget calculator and charts:**
```bash
python3 projects/ofdm-link/rf-demos/ofdm-ota/long_range_link_budget.py \
  --plot projects/ofdm-link/reports/rf-demos/assets \
  --csv projects/ofdm-link/results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv
```

**DFE verification:**
```bash
projects/fpga-platform/tests/sim/run-sim.sh   # TC-SIM-01..08 8/8 PASS
```

**Caveats:** the bench is conducted SISO (RX1 only; RX2 not connected); the 1×2 MRC gain
(+2.2–3.0 dB) and deep-fade behaviour come from the 2026-12-05 OTA 1 km campaign and
loopback tests. Absolute dBm values use the host's nominal calibration; the mode-to-mode
comparisons and equivalent-path-loss thresholds are measured. Field propagation
(terrain/vegetation/curvature/weather) is not modelled beyond FSPL and Fresnel clearance.
