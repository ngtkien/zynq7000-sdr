# RF & OFDM Engineering Course Hub (`S1–S8` Datapath + `Zynq-7020` Roadmap)

A **9-episode progressive course with reproducible vector illustrations and hands-on labs** connecting **Electromagnetic Waves**, **Transmission Lines**, **Antennas**, **Wireless Propagation**, **AD9361 Zero-IF RF**, **OFDM PHY Synchronization**, **2R2T MIMO (`1x2 MRC`)**, **GF(256) Video Link Budgets**, and **how every concept maps onto real `Zynq-7020 + AD9361` hardware/software development**.

Every episode follows the same structure:
1. **Why Must We Know This? (What Breaks Without It)**
2. **Physical Intuition First**
3. **Step-by-Step Math & Real PlutoSky Numbers**
4. **Where This Lives in Our Repo (Python / Octave / FPGA RTL)**
5. **Hands-On Lab Experiment** (copy-pasteable simulation you can run in seconds without hardware)
6. **Exercises with Worked Step-by-Step Solutions**

---

## 1. Course Syllabus (Read Episode by Episode)

| Episode | Topic & Core Question Answered | Key Hands-On Lab |
|---|---|---|
| **[Episode 1: EM Fields & Waves](course/episode-01-em-fields-and-waves.md)** | How RF energy detaches via Maxwell displacement current, skin depth (`1.32 um`), Poynting flux, and polarization (`PLF` & `RHCP -> LHCP` bounce reversal) | Python band table (`433M..5.8G`) & polarization tilt-loss sweep |
| **[Episode 2: Transmission Lines, VSWR & Baluns](course/episode-02-transmission-lines-and-matching.md)** | Why a `1.5 cm` wire reflects waves, why `50 Ω` won, `S11`/Return Loss/`VSWR`, coax insertion loss, and why dipoles need baluns | Simulated `S11` VNA (`pluto_vna_sa.py`) + mismatch & $\lambda/4$ lab |
| **[Episode 3: Antennas, Reciprocity & Aperture](course/episode-03-antennas-radiation-and-selection.md)** | How flared dipoles radiate, Fresnel vs Fraunhofer (`2D²/λ`), Effective Aperture (`A_e`), why `915 MHz` beats `2.495 GHz` for omnis while dishes scale inversely, & antenna selection | `915 MHz` vs `2.495 GHz` vs `5.8 GHz` dipole & `60 cm` dish lab |
| **[Episode 4: Wireless Propagation & Multipath](course/episode-04-propagation-fresnel-and-multipath.md)** | Friis FSPL, `60%` First Fresnel zone + `4/3` Earth bulge, Two-Ray `1/d⁴` cliff, Rician/Rayleigh fading, Doppler $T_c$, and Coherence BW $B_c$ | Two-Ray mast height comparison (`1.5 m` vs `6 m`) & `16 dB` multipath notch plot |
| **[Episode 5: AD9361 Zero-IF & DFE RTL](course/episode-05-ad9361-zero-if-and-rf-frontend.md)** | Why complex `I+jQ` is mandatory, Friis Cascaded Noise Figure (why LNA goes *at the antenna*), 12-bit ADC headroom, DC/IQ balance (`IRR`), & Polar CORDIC CFR | Cartesian vs Polar CFR EVM lab & I/Q mirror leakage test |
| **[Episode 6: OFDM, CP, Sync, CFO & SFO](course/episode-06-ofdm-phy-sync-cfo-and-sfo.md)** | `64-FFT` + `16-CP`, why `2.5 MSPS` gains `+9 dB` AND `1.92 km` echo tolerance, `STF` vs `LTF` twin peaks, `±7/±21` pilots, and Type-II PI `SFO` CP slip | `ofdm-link refdec` (`7/7`) + Python CP/EQ/SFO ablation lab |
| **[Episode 7: 2R2T MIMO (`1x2 MRC` & Alamouti)](course/episode-07-mimo-diversity-mrc-and-alamouti.md)** | Why deep Rayleigh fades stall SISO, per-subcarrier `1x2 MRC`, why `.200` `RX2A` `+12 dB` louder noise broke un-whitened MRC & how whitening fixes it, `2x2` Alamouti | `ofdm-mimo` unit tests + whitened vs un-whitened MRC fade lab |
| **[Episode 8: H.264/H.265, `GF(256)` & `1/5/15 km` Links](course/episode-08-video-fec-scopes-and-link-budget.md)** | Inner `K=7` Viterbi + outer Cauchy `GF(256)` `(K=6, M=3)` zero-ARQ erasure coding, GUI scope fault playbook (`C1..C4`), and `1 / 5 / 15 km` worked link budgets | Real `ofdm_phy_host.py` `GF(256)` `33.3%` packet-erasure recovery + `5 km` capstone |
| **[Episode 9: `Zynq-7020 + AD9361` Developer Guide](course/episode-09-zynq7020-ad9361-engineering-map.md)** | Exact map from Ep 1–8 physics to `ofdm-link`, `fpga-platform`, `fm-radio`, & `vna-sa` (`l_clk` vs `100M` CDC, `[15:4]` DAC trap, `DAC_DDS_SEL=2`, `4`-tier signoff) | `l_clk` timing budget, `VERSION` decoder & `[15:4]` DAC scaling lab |

![Figure 9.1 — Complete Zynq-7020 + AD9361 Engineering Architecture](course/assets/ep09_zynq7020_ad9361_hw_sw_map.svg)

*(Regenerate all 9 vector SVG figures cleanly anytime with `python3 projects/ofdm-link/docs/course/generate_illustrations.py`.)*

---

## 2. End-to-End Physical & Digital Datapath Reference (`S1–S8`)

A wireless video link is a continuous chain of **domain conversions**: compressed multimedia bits become discrete-time complex baseband symbols, then analog baseband voltages, then quadrature-modulated RF currents on a $50\ \Omega$ guided transmission line, then coupled time-varying $\mathbf{E}(t)$ and $\mathbf{H}(t)$ vectors propagating through free space, and finally reverse back into soft log-likelihood ratios and decoded video pixels.

```mermaid
flowchart TD
    subgraph S12["S1-S2: TX Host Transport (Python / FFmpeg)"]
        S1["S1: FFmpeg H.264 500 kbps or H.265 350 kbps (MPEG-TS 188B)"]
        S2["S2: OLRV Slicer 6 x 188B + Cauchy GF(256) Parity (K=6, M=3)"]
        S1 --> S2
    end

    subgraph S3_ARM_PL["S3: TX Board PS7 + PL (ofdm_trx_siso 0x00050002)"]
        TX_D["pluto_ofdm_tx_daemon: UDP 9001 -> CRC32 -> Mailbox 0x43C00800"]
        PHY_TX["802.11a TX PHY: Scrambler -> K=7 Conv [133,171] -> Interleaver -> QAM -> 64-IFFT + CP + STF/LTF"]
        CFR["dfe_tx_cfr_ramp: Polar CORDIC CFR (Clip Thresh 0x4800) -> 12-bit DAC I/Q"]
        TX_D --> PHY_TX --> CFR
    end

    subgraph S4_RF["S4: TX/RX RF & Guided Wave to Free-Space EM"]
        TX_RF["AD9361 TX: HB/FIR -> 12b DAC -> Analog LPF -> Quadrature Mixer (fc) -> TX Atten -> Balun (+ PA)"]
        TX_ANT["50 Ohm Coax -> TX Antenna (Surface Currents J_s -> Radiated E x H)"]
        CH["Free-Space EM Channel: FSPL, Fresnel Clearance, Multipath h(tau, t), Doppler"]
        RX_ANT["Dual RX Antennas RX1A + RX2A (+ External LNA) -> 50 Ohm Coax"]
        RX_RF["AD9361 2R2T RX: RX1A/RX2A LNA -> Quadrature LO -> Analog LPF -> 12b ADC -> Digital FIR"]
        TX_RF --> TX_ANT --> CH --> RX_ANT --> RX_RF
    end

    subgraph S56_PL["S5-S6: RX PL (ofdm_rx_mimo 0x00050103)"]
        DFE_RX["dfe_rf Front-End (ch0 + ch1): DC Blocker -> IQ Imbalance Comp -> Power Meter"]
        SYNC["Sync & CFO: ofdm_stf_sync (LAG=16) + Coarse CORDIC -> Dual LTF Matched Filter + Fine CORDIC"]
        OFDM_RX["100 MHz Decoder: CP Strip -> 64-FFT -> LS Est H0/H1 -> 1x2 MRC / Alamouti -> Pilot CPE/SFO"]
        FEC_IN["Soft-LLR Demapper -> Deinterleaver -> K=7 Soft Viterbi -> Descrambler -> CRC-32 FCS -> Mailbox 0x800"]
        DFE_RX --> SYNC --> OFDM_RX --> FEC_IN
        RX_RF -. "Passive 4-ch IIO Tap (cf-ad9361-lpc)" .-> GUI_IQ["Host GUI Scope: C1..C4, Baseband I/Q, Spectrum, |H[k]|"]
    end

    subgraph S78["S7-S8: RX ARM + Host Decode (720p PyQt5 / ANSI)"]
        RX_D["pluto_ofdm_rx_daemon: Poll 0x84/0x800 -> TCP 9901 Framed Stream"]
        ASM["S7: OlrvBlockAssembler GF(256) Gaussian Elimination Erasure Recovery"]
        DEC["S8: FFmpeg MPEG-TS Decoder -> 1280x720 RGB + Telemetry GUI"]
        RX_D --> ASM --> DEC
    end

    S2 -->|"UDP 1148B"| TX_D
    CFR -->|"DAC_DDS_SEL=2"| TX_RF
    RX_RF -->|"l_clk 12b I/Q (ch0, ch1)"| DFE_RX
    FEC_IN -->|"AXI4-Lite 0x800..0xFFC"| RX_D
```

### Signal Domain Map Across Every Stage

| Stage | Subsystem | Episode | Signal Form & Math | Dominant Impairment |
|---|---|---|---|---|
| **S1** | Source Codec (`FFmpeg`) | [Ep 8](course/episode-08-video-fec-scopes-and-link-budget.md) | Compressed NALUs in `188 B` TS packets (`350–500 kbps`) | Quantization noise, IDR bursts |
| **S2** | `OLRV` + `GF(256)` | [Ep 8](course/episode-08-video-fec-scopes-and-link-budget.md) | Erasure parity $\mathbf{P} = \mathbf{G}_{M\times K}\mathbf{D}$ over $\mathbb{F}_{2^8}$ ($K=6, M=3$) | Bursty packet erasures |
| **S3a** | TX PHY (`ofdm_trx_siso`) | [Ep 6](course/episode-06-ofdm-phy-sync-cfo-and-sfo.md) | $x[n] = \frac{1}{N}\sum X[k]e^{+j2\pi kn/N}$ + `16` CP + STF/LTF | High OFDM PAPR (`10–12 dB`) |
| **S3b** | TX DFE (`Polar CFR`) | [Ep 5](course/episode-05-ad9361-zero-if-and-rf-frontend.md) | $z_{\text{out}} = z_{\text{in}}\cdot\min(1, T_{\text{clip}}/\|z_{\text{in}}\|)$ (`~5.5–7.5 dB` PAPR) | Clipping EVM & ACPR shoulders |
| **S4a** | AD9361 DAC + Mixer | [Ep 5](course/episode-05-ad9361-zero-if-and-rf-frontend.md) | $s_{\text{RF}}(t) = I(t)\cos\omega_c t - Q(t)\sin\omega_c t$ | LO leak, I/Q skew, PA compression |
| **S4b** | Coax + Antenna | [Ep 2](course/episode-02-transmission-lines-and-matching.md)–[3](course/episode-03-antennas-radiation-and-selection.md) | Traveling waves $V^+(z), V^-(z)$, $\Gamma = S_{11}$, radiated flux | Mismatch `ML`, cable $\alpha$, PLF |
| **S4c** | Free-Space EM Channel | [Ep 1](course/episode-01-em-fields-and-waves.md), [Ep 4](course/episode-04-propagation-fresnel-and-multipath.md) | $\mathbf{E}(\mathbf{r},t), \mathbf{H}(\mathbf{r},t)$, channel $h(\tau, t)$ | FSPL, Fresnel grazing, multipath |
| **S5** | Dual RX Front-End | [Ep 5](course/episode-05-ad9361-zero-if-and-rf-frontend.md) | Downconversion + 12-bit signed ADC (`[-2048, +2047]`) | Thermal $kTB$, NF, ADC clipping |
| **S6** | MIMO-OFDM RX PL | [Ep 6](course/episode-06-ofdm-phy-sync-cfo-and-sfo.md)–[7](course/episode-07-mimo-diversity-mrc-and-alamouti.md) | Sync + CFO/SFO + $\hat{X}[k]$ `1x2 MRC` + `K=7` Viterbi | Residual CFO/SFO, branch noise imbalance |
| **S7–S8** | `GF(256)` + `FFmpeg` | [Ep 8](course/episode-08-video-fec-scopes-and-link-budget.md) | Rank-$K$ inversion over $\mathbb{F}_{2^8}$ -> `1280x720` live frames | Unrecoverable loss if $> M/(K+M)$ |
