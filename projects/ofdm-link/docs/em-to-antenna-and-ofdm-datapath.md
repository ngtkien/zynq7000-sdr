# Electromagnetic Fields to Antennas & End-to-End 2R2T OFDM SDR Datapath

A complete engineering study guide connecting **Maxwell's Equations**, **Transmission Lines**, **Antenna Physics**, **Wireless Propagation**, **AD9361 Zero-IF RF Hardware**, and the **Zynq-7020 2R2T MIMO-OFDM + GF(256) Video Datapath** used in the PlutoSky `ofdm-link` system.

---

## Contents

1. [End-to-End Physical & Digital Datapath (`S1–S8`)](#1-end-to-end-physical--digital-datapath-s1s8)
2. [Electromagnetic Fields & Maxwell's Equations](#2-electromagnetic-fields--maxwells-equations)
3. [Guided Waves, Transmission Lines & 50 Ω Matching](#3-guided-waves-transmission-lines--50-%CF%89-matching)
4. [Radiation Mechanism & Fundamental Antenna Parameters](#4-radiation-mechanism--fundamental-antenna-parameters)
5. [Practical Antenna Taxonomy for SDR & Long-Range Links](#5-practical-antenna-taxonomy-for-sdr--long-range-links)
6. [Wireless Propagation, Fresnel Zones & Multipath OFDM Channel](#6-wireless-propagation-fresnel-zones--multipath-ofdm-channel)
7. [RF Front-End & AD9361 Zero-IF Mixed-Signal Datapath](#7-rf-front-end--ad9361-zero-if-mixed-signal-datapath)
8. [Baseband 2R2T MIMO-OFDM, GF(256) FEC & Live Scope Diagnostics (`C1–C4`)](#8-baseband-2r2t-mimo-ofdm-gf256-fec--live-scope-diagnostics-c1c4)
9. [Worked `1 km / 5 km / 15 km` Link Budgets & 12 Self-Review Q&A](#9-worked-1-km--5-km--15-km-link-budgets--12-self-review-qa)

---

## 1. End-to-End Physical & Digital Datapath (`S1–S8`)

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

| Stage | Subsystem | Signal Form & Math | Physical Quantity & Units | Dominant Impairment |
|---|---|---|---|---|
| **S1** | Source Codec (`FFmpeg`) | Compressed NALUs in 188 B TS packets | Logical bitstream (`350–500 kbps`) | Quantization noise, IDR burstiness |
| **S2** | `OLRV` + `GF(256)` | Erasure blocks: $\mathbf{P} = \mathbf{G}_{M\times K}\mathbf{D}$ over $\mathbb{F}_{2^8}$ | UDP datagrams (`1,148 B`, $K=6, M=3$) | UDP socket jitter / burst drops |
| **S3a** | TX PHY (`ofdm_trx_siso`) | $x[n] = \frac{1}{N}\sum_{k} X[k]e^{+j2\pi kn/N}$ + CP | Signed integer I/Q (`[-2047, +2047] << 4`) | High OFDM PAPR (`~10–12 dB`) |
| **S3b** | TX DFE (`Polar CFR`) | $z_{\text{out}} = z_{\text{in}} \cdot \min(1, T_{\text{clip}}/\|z_{\text{in}}\|)$ | Clipped digital I/Q (`~5.5–7.5 dB` PAPR) | In-band EVM distortion & OOB regrowth |
| **S4a** | AD9361 DAC + Mixer | $s_{\text{RF}}(t) = I(t)\cos(2\pi f_c t) - Q(t)\sin(2\pi f_c t)$ | Guided EM wave (`50 Ω`, voltage `mV–V`, `dBm`) | LO leakage, I/Q skew, PA AM-AM/AM-PM |
| **S4b** | Coax + Antenna | Forward/reflected $V^+(z), V^-(z)$, surface current $\mathbf{J}_s$ | $\Gamma = S_{11}$, VSWR, radiated $W/m^2$ | Insertion loss $\alpha$, impedance mismatch |
| **S4c** | Wireless Channel | $\mathbf{E}(\mathbf{r},t), \mathbf{H}(\mathbf{r},t)$, impulse $h(\tau, t)$ | $\text{V/m}, \text{A/m}$, $\mathbf{S}=\frac{1}{2}\mathbf{E}\times\mathbf{H}^*$ | FSPL ($\propto d^2 f^2$), multipath, shadowing |
| **S5** | Dual RX Front-End | Quadrature downconversion to $r_0[n], r_1[n]$ | 12-bit signed ADC (`[-2048, +2047]`, `dBFS`) | Thermal noise ($kTB$), NF, ADC clipping |
| **S6** | MIMO-OFDM RX PL | $\hat{X}[k] = \frac{\hat{H}_0^*Y_0 + \hat{H}_1^*Y_1}{\|\hat{H}_0\|^2 + \|\hat{H}_1\|^2}$ | Equalized Q3.12 constellations -> Soft LLRs | CFO ($\Delta f$), SFO ($\Delta F_s$), residual phase |
| **S7–S8** | `GF(256)` + `FFmpeg` | Rank-$K$ inversion over $\mathbb{F}_{2^8}$ -> YUV/RGB pixels | Clean TS stream -> `1280x720` frames | Unrecoverable erasures if loss $> M/(K+M)$ |

---

## 2. Electromagnetic Fields & Maxwell's Equations

All radio communication rests on the fact that a **time-varying current produces a time-varying magnetic field, which induces a curling electric field, which in turn generates a curling magnetic field**—allowing energy to detach from conductors and propagate through vacuum at speed $c$.

### 2.1 Maxwell's Equations (Differential & Time-Harmonic Forms)

Assuming sinusoidal steady state ($e^{+j\omega t}$, so $\partial/\partial t \leftrightarrow j\omega$) in linear, isotropic media ($\mathbf{D} = \varepsilon\mathbf{E}$, $\mathbf{B} = \mu\mathbf{H}$, $\mathbf{J}_c = \sigma\mathbf{E}$):

| Law | Time-Domain Differential Form | Phasor Form ($e^{+j\omega t}$) | Physical Engineering Meaning |
|---|---|---|---|
| **Faraday's Law** | $\nabla \times \mathbf{E} = -\dfrac{\partial \mathbf{B}}{\partial t}$ | $\nabla \times \mathbf{E} = -j\omega\mu\mathbf{H}$ | Time-varying magnetic flux induces rotational electric fields (transformer & loop/dipole RX induction). |
| **Ampère–Maxwell Law** | $\nabla \times \mathbf{H} = \mathbf{J}_c + \dfrac{\partial \mathbf{D}}{\partial t}$ | $\nabla \times \mathbf{H} = (\sigma + j\omega\varepsilon)\mathbf{E} + \mathbf{J}_s$ | Both real conduction current ($\sigma\mathbf{E}$) and **displacement current** ($j\omega\varepsilon\mathbf{E}$) create magnetic fields—enabling wave propagation in air/vacuum where $\sigma = 0$. |
| **Gauss's Law (Electric)** | $\nabla \cdot \mathbf{D} = \rho_v$ | $\nabla \cdot (\varepsilon\mathbf{E}) = \rho_v$ | Electric flux originates on positive charges and terminates on negative charges (stored capacitance on antenna tips/arms). |
| **Gauss's Law (Magnetic)** | $\nabla \cdot \mathbf{B} = 0$ | $\nabla \cdot (\mu\mathbf{H}) = 0$ | Magnetic monopoles do not exist; magnetic field lines always form closed loops. |

- **Loss Tangent ($\tan\delta$):** In a real dielectric substrate (PCB FR-4, coax PTFE, fiberglass radome, foliage, or wet concrete), the total current density ratio is:
  $$\frac{J_{\text{loss}}}{J_{\text{disp}}} = \tan\delta = \frac{\sigma + \omega\varepsilon''}{\omega\varepsilon'}$$
  Vacuum and dry air have $\tan\delta \approx 0$; coax PTFE has $\tan\delta \approx 0.0002$; damp walls/foliage at 2.4 GHz have large $\sigma + \omega\varepsilon''$, causing severe attenuation and scattering.

### 2.2 Wave Equation, Speed of Light & Wavelength Table

In a source-free, lossless homogeneous dielectric ($\rho_v = 0, \sigma = 0, \mathbf{J}_s = 0$), taking the curl of Faraday's law and substituting Ampère–Maxwell gives the **Vector Helmholtz Wave Equation**:
$$\nabla^2 \mathbf{E} + k^2 \mathbf{E} = 0, \qquad k = \omega\sqrt{\mu\varepsilon} = \frac{2\pi}{\lambda}$$

- **Phase Velocity:** $v_p = \frac{\omega}{k} = \frac{1}{\sqrt{\mu\varepsilon}} = \frac{c}{\sqrt{\varepsilon_r \mu_r}}$, where free-space speed $c = \frac{1}{\sqrt{\mu_0 \varepsilon_0}} \approx 2.99792 \times 10^8\ \text{m/s}$ ($\mu_0 = 4\pi\times 10^{-7}\ \text{H/m}$, $\varepsilon_0 \approx 8.854\times 10^{-12}\ \text{F/m}$).
- **Fundamental Relation:** $\lambda = \dfrac{c}{f\sqrt{\varepsilon_r}}$.

| Band / Application | Frequency $f$ | Free-Space $\lambda_0$ | Half-Wave $\lambda_0/2$ (Dipole) | Quarter-Wave $\lambda_0/4$ (Monopole) | PlutoSky / SDR Context |
|---|---|---|---|---|---|
| **433 MHz ISM** | $433.92\ \text{MHz}$ | $690.9\ \text{mm}$ | $345.5\ \text{mm}$ | $172.7\ \text{mm}$ | Long-range telemetry, foliage penetration |
| **915 MHz ISM** | $915.0\ \text{MHz}$ | $327.6\ \text{mm}$ | $163.8\ \text{mm}$ | $81.9\ \text{mm}$ | Optimal sub-1 GHz band for `5–15 km` AD9361 OFDM |
| **1.3 GHz** | $1.300\ \text{GHz}$ | $230.6\ \text{mm}$ | $115.3\ \text{mm}$ | $57.7\ \text{mm}$ | Compromise between $\lambda$ and compact Yagi/patch |
| **2.45 GHz QPSK** | $2.450\ \text{GHz}$ | $122.4\ \text{mm}$ | $61.2\ \text{mm}$ | $30.6\ \text{mm}$ | `qpsk-live-video` / `qpsk-file-transfer` default |
| **2.495 GHz OFDM** | $2.495\ \text{GHz}$ | $120.2\ \text{mm}$ | $60.1\ \text{mm}$ | $30.0\ \text{mm}$ | `ofdm-lr-video` default (`1 km` narrowband MRC) |
| **5.8 GHz ISM** | $5.800\ \text{GHz}$ | $51.7\ \text{mm}$ | $25.8\ \text{mm}$ | $12.9\ \text{mm}$ | High-gain dish (`24–30 dBi`) PTP backhaul |

### 2.3 Uniform TEM Plane Wave, Intrinsic Impedance & Skin Depth

Far from any source, any small patch of a spherical wave behaves locally as a **Transverse Electromagnetic (TEM) plane wave** propagating along unit vector $\hat{\mathbf{k}}$:
$$\mathbf{E}(z) = E_0 e^{-\gamma z}\hat{\mathbf{x}}, \qquad \mathbf{H}(z) = \frac{1}{\eta}(\hat{\mathbf{k}} \times \mathbf{E}) = \frac{E_0}{\eta} e^{-\gamma z}\hat{\mathbf{y}}$$

1. **Mutually Orthogonal Triad:** $\mathbf{E} \perp \mathbf{H} \perp \hat{\mathbf{k}}$. Neither $\mathbf{E}$ nor $\mathbf{H}$ has a longitudinal component along the propagation axis $\hat{\mathbf{k}}$ in far field.
2. **Intrinsic Wave Impedance ($\eta$):**
   $$\eta = \sqrt{\frac{j\omega\mu}{\sigma + j\omega\varepsilon}} \xrightarrow{\text{vacuum}} \eta_0 = \sqrt{\frac{\mu_0}{\varepsilon_0}} \approx 376.73\ \Omega \approx 120\pi\ \Omega$$
   Unlike a $50\ \Omega$ coaxial cable, free space presents an impedance of $377\ \Omega$. An antenna is fundamentally an **impedance-matching transducer** converting $50\ \Omega$ guided waves on coax into $377\ \Omega$ free-space plane waves.
3. **Skin Depth ($\delta_s$):** Inside good conductors ($\sigma \gg \omega\varepsilon$, e.g., copper $\sigma \approx 5.8\times 10^7\ \text{S/m}$), currents crowd exponentially near the surface within thickness:
   $$\delta_s = \sqrt{\frac{2}{\omega\mu\sigma}} = \frac{1}{\sqrt{\pi f \mu_0 \sigma}}$$
   At $f = 2.495\ \text{GHz}$, copper $\delta_s \approx 1.32\ \mu\text{m}$. This is why coax center conductors use copper-clad steel/aluminum (inner metal barely carries any RF current), and why surface corrosion/solder flux severely increases RF resistance $R_L$.

### 2.4 Complex Poynting Vector & Power Density

Instantaneous electromagnetic power flow per unit area ($\text{W/m}^2$) is $\mathcal{S}(t) = \mathbf{E}(t) \times \mathbf{H}(t)$. In phasor form, the **Complex Poynting Vector** separates radiated real power from stored reactive near-field energy:
$$\mathbf{S} = \frac{1}{2}\left(\mathbf{E} \times \mathbf{H}^*\right) \quad [\text{W/m}^2]$$
- **Real part** $\mathbf{W}_{\text{av}} = \operatorname{Re}\{\mathbf{S}\} = \frac{|\mathbf{E}_{\text{peak}}|^2}{2\eta_0}\hat{\mathbf{r}} = \frac{|\mathbf{E}_{\text{rms}}|^2}{\eta_0}\hat{\mathbf{r}}$: time-averaged **radiated power flux density**. At distance $r$ from an isotropic radiator ($G=1$) fed with power $P_t$:
  $$W_{\text{iso}} = \frac{P_t}{4\pi r^2}, \qquad E_{\text{rms}} = \frac{\sqrt{30\,P_t G}}{r}\ [\text{V/m}]$$
- **Imaginary part** $\operatorname{Im}\{\mathbf{S}\}$: oscillating stored electric and magnetic energy bound in the antenna's **reactive near field** ($W_m \ne W_e$, capacitive/inductive impedance $X_A \ne 0$).

### 2.5 Polarization & Polarization Loss Factor (PLF)

**Polarization** is the curve traced in a fixed transverse plane by the instantaneous electric field vector $\mathbf{E}(t)$ as seen looking along $+\hat{\mathbf{k}}$ (propagation direction):

- **Linear Polarization (V, H, $\pm 45^\circ$ Slant):** $E_x$ and $E_y$ are in phase ($\Delta\phi = 0^\circ$ or $180^\circ$). $\mathbf{E}(t)$ oscillates along a straight line.
- **Circular Polarization (RHCP / LHCP):** $|E_x| = |E_y|$ with $\Delta\phi = \pm 90^\circ$. Following the **IEEE Right-Hand Rule** (thumb pointing along $+\hat{\mathbf{k}}$ away from transmitter): fingers curl clockwise looking away from TX for **RHCP**.
- **Elliptical Polarization & Axial Ratio (AR):** Any mismatch in amplitude or phase between orthogonal components produces an ellipse with $\text{AR} = E_{\text{major}} / E_{\text{minor}} \ge 1$ ($0\ \text{dB}$ for ideal CP, $\infty$ for ideal LP).
- **Polarization Loss Factor (PLF):** If the incident wave has unit complex polarization vector $\hat{\boldsymbol{\rho}}_w$ and the RX antenna (as TX) has $\hat{\boldsymbol{\rho}}_a$:
  $$\text{PLF} = |\hat{\boldsymbol{\rho}}_w \cdot \hat{\boldsymbol{\rho}}_a|^2$$
  - Two linear antennas misaligned by angle $\psi$: $\text{PLF} = \cos^2\psi$ ($\psi = 90^\circ \Rightarrow$ theoretical $-\infty\ \text{dB}$, practically $15\text{–}25\ \text{dB}$ loss).
  - Linear TX to Circular RX (or vice versa): $\text{PLF} = 0.5$ (**$-3.01\ \text{dB}$ constant loss**, completely independent of roll angle $\psi$ — hugely useful on UAVs/handhelds!).
  - Ideal RHCP TX to LHCP RX: $\text{PLF} = 0$. Crucially, a **specular ground/wall reflection reverses handedness** ($\text{RHCP} \to \text{LHCP}$), so an RHCP RX antenna naturally rejects single-bounce multipath clutter by $15\text{–}25\ \text{dB}$!

---

## 3. Guided Waves, Transmission Lines & $50\ \Omega$ Matching

When line length $l \gtrsim \lambda/10$ (only **1.2 cm** at $2.495\ \text{GHz}$!), lumped-element circuit theory breaks down: voltage and current vary simultaneously in space and time along the transmission line.

### 3.1 Distributed Model & Telegrapher's Equations

A coaxial cable or microstrip trace of unit length $\Delta z$ is modeled by series resistance $R'$ ($\Omega/\text{m}$), series inductance $L'$ ($\text{H/m}$), shunt conductance $G'$ ($\text{S/m}$), and shunt capacitance $C'$ ($\text{F/m}$):
$$\frac{\partial^2 V(z)}{\partial z^2} = \gamma^2 V(z), \qquad \gamma = \sqrt{(R'+j\omega L')(G'+j\omega C')} = \alpha + j\beta$$

- **Characteristic Impedance ($Z_0$):** At RF ($\omega L' \gg R'$, $\omega C' \gg G'$), $Z_0 \approx \sqrt{\frac{L'}{C'}} \approx \frac{60}{\sqrt{\varepsilon_r}}\ln\left(\frac{D_{\text{shield}}}{d_{\text{core}}}\right)\ [\Omega]$ for coax.
- **Velocity Factor ($\text{VF}$):** $v_p = \frac{1}{\sqrt{L' C'}} = \frac{c}{\sqrt{\varepsilon_{\text{eff}}}} = \text{VF}\cdot c$. Typical PTFE/foam coax has $\text{VF} \approx 0.66\text{–}0.85$, so $\lambda_{\text{coax}} = \text{VF}\cdot\lambda_0$ (critical when cutting $\lambda/4$ stubs or baluns!).
- **Why $50\ \Omega$ is Universal in Coax/SDR:** Inside air-filled coax ($b/a$ outer-to-inner radius ratio), **minimum attenuation $\alpha$** occurs around **$77\ \Omega$** (used in TV/CATV `75 Ω`), whereas **maximum voltage breakdown / power handling** occurs around **$30\ \Omega$**. **$50\ \Omega$** sits cleanly at the geometric compromise ($\sqrt{30 \times 77} \approx 48\ \Omega$).

### 3.2 Reflection Coefficient ($\Gamma$), $S_{11}$, VSWR & Return Loss

When a $Z_0$ line terminates in an antenna or PA/LNA load $Z_L = R_L + jX_L \ne Z_0$, boundary continuity demands a **reflected wave** $V^-(z)$ traveling back toward the generator:
$$\Gamma = S_{11} = \frac{V_0^-}{V_0^+} = \frac{Z_L - Z_0}{Z_L + Z_0}, \qquad |\Gamma| \in [0, 1]$$

- **Voltage Standing Wave Ratio ($\text{VSWR}$):** Interference of forward $+z$ and backward $-z$ waves forms a standing envelope with ratio:
  $$\text{VSWR} = \frac{|V_{\max}|}{|V_{\min}|} = \frac{1 + |\Gamma|}{1 - |\Gamma|} \ge 1$$
- **Return Loss ($\text{RL}$):** $\text{RL}_{\text{dB}} = -20\log_{10}|\Gamma|$ (higher dB = better match).
- **Mismatch Loss ($\text{ML}$):** Fraction of available power actually transmitted into the load is $1 - |\Gamma|^2$, so:
  $$\text{ML}_{\text{dB}} = -10\log_{10}(1 - |\Gamma|^2)$$

| Return Loss (`|S11|`) | $|\Gamma|$ | VSWR | Reflected Power | Delivered Power | Mismatch Loss | Engineering Assessment |
|---|---|---|---|---|---|---|
| **3.0 dB** | $0.708$ | $5.85 : 1$ | $50.1\%$ | $49.9\%$ | $3.02\ \text{dB}$ | Severe mismatch — dangerous to external PA |
| **6.0 dB** | $0.501$ | $3.01 : 1$ | $25.1\%$ | $74.9\%$ | $1.26\ \text{dB}$ | Poor — narrowband usable only at low power |
| **9.54 dB** | $0.333$ | **$2.00 : 1$** | $11.1\%$ | $88.9\%$ | $0.51\ \text{dB}$ | Classic antenna **2:1 VSWR bandwidth** threshold |
| **14.0 dB** | $0.200$ | **$1.50 : 1$** | $4.0\%$ | $96.0\%$ | $0.18\ \text{dB}$ | Good commercial RF antenna specification |
| **20.0 dB** | $0.100$ | **$1.22 : 1$** | $1.0\%$ | $99.0\%$ | $0.04\ \text{dB}$ | Excellent precision lab / narrowband match |

### 3.3 Impedance Transformation, Matching & Baluns

A lossless line of electrical length $\beta l = 2\pi l / \lambda_g$ transforms any load $Z_L$ into an input impedance:
$$Z_{\text{in}}(l) = Z_0\,\frac{Z_L + j Z_0\tan(\beta l)}{Z_0 + j Z_L\tan(\beta l)}$$

1. **Quarter-Wave Transformer ($\beta l = \pi/2 \Rightarrow l = \lambda_g/4$):** $Z_{\text{in}} = Z_T^2 / Z_L$. To match real $Z_L$ to $Z_0$, use a quarter-wave section of $Z_T = \sqrt{Z_0 Z_L}$ (e.g., matching a $100\ \Omega$ folded/patch impedance to $50\ \Omega$ requires a $\sqrt{50\times 100} = 70.7\ \Omega$ $\lambda/4$ microstrip trace).
2. **Half-Wave Repeater ($\beta l = \pi \Rightarrow l = \lambda_g/2$):** $Z_{\text{in}} = Z_L$ regardless of $Z_0$! Used when a sensor probe cannot sit directly at the feedpoint.
3. **Balun (**Bal**anced-to-**Un**balanced):** Coaxial cable is *unbalanced* (signal on core, ground return inside shield). A dipole/Yagi is *balanced* ($\pm I$). Connecting coax directly to a dipole lets RF current flow down the *outside* of the coax braid, skewing the radiation pattern, detuning the match when you touch the cable, and picking up board digital switching noise! A $\lambda/4$ sleeve (bazooka) balun, $1:1$ ferrite choke, or folded-dipole/gamma match breaks this common-mode shield current.
4. **Coax Insertion Loss Reality Check:** At $2.495\ \text{GHz}$, attenuation escalates steeply:
   - Thin RG-316 SMA pigtail: $\sim 1.4\ \text{dB/m}$ (keep PlutoSky pigtails under `15 cm`!).
   - RG-58: $\sim 0.85\ \text{dB/m}$ (never use long runs at 2.4 GHz!).
   - LMR-400 / CFD-400: $\sim 0.22\ \text{dB/m}$ ($10\ \text{m}$ mast run loses $2.2\ \text{dB}$ — mount masthead PA/LNA right behind the antenna when exceeding $3\text{–}5\ \text{m}$!).

---

## 4. Radiation Mechanism & Fundamental Antenna Parameters

### 4.1 Why Accelerating & Standing-Wave Currents Radiate

Steady DC current ($\partial I/\partial t = 0$) creates only a static, bound magnetostatic field decaying as $1/r^2$—it stores energy locally and radiates **zero power**. Electromagnetic radiation occurs whenever charge accelerates ($\partial \mathbf{J}/\partial t \ne 0$): bends, discontinuities, open-circuited wire tips, or standing waves along a resonant wire.

Using the **Magnetic Vector Potential $\mathbf{A}(\mathbf{r})$** integrated with **retarded time** $t' = t - |\mathbf{r}-\mathbf{r}'|/c$:
$$\mathbf{A}(\mathbf{r}) = \frac{\mu_0}{4\pi}\iiint_V \frac{\mathbf{J}(\mathbf{r}')\,e^{-jk|\mathbf{r}-\mathbf{r}'|}}{|\mathbf{r}-\mathbf{r}'|}\,dV'$$
For an infinitesimal Hertzian dipole $I_0\,\Delta l$ along $\hat{\mathbf{z}}$, solving $\mathbf{H} = \frac{1}{\mu_0}\nabla\times\mathbf{A}$ and $\mathbf{E} = \frac{1}{j\omega\varepsilon_0}\nabla\times\mathbf{H}$ yields terms falling off as $1/r^3$ (quasi-static electrostatic dipole), $1/r^2$ (induction field), and **$1/r$ (radiation term)**:
$$E_\theta^{\text{far}} \approx j\eta_0\frac{k I_0\Delta l}{4\pi r}\sin\theta\,e^{-jkr}, \qquad H_\phi^{\text{far}} \approx \frac{E_\theta^{\text{far}}}{\eta_0}$$
Because both $E_{\text{far}}$ and $H_{\text{far}}$ scale as $1/r$, their product (Poynting flux $\mathbf{S} \propto 1/r^2$) integrated over a sphere of area $4\pi r^2$ stays **strictly constant to infinity**—energy has escaped into space! Notice also the **$R_r \propto (\Delta l/\lambda)^2$ law**: electrically tiny antennas ($\Delta l \ll \lambda$) have minuscule radiation resistance compared to ohmic wire resistance $R_L$, killing efficiency unless matched or enlarged toward $\sim \lambda/2$.

### 4.2 Field Regions Around an Antenna (Size $D$)

| Region | Boundary Condition | Physical Field Behavior | Why It Matters on the Bench |
|---|---|---|---|
| **Reactive Near-Field** | $r < 0.62\sqrt{\frac{D^3}{\lambda}}$ | $\mathbf{E}$ and $\mathbf{H}$ are $90^\circ$ out of phase; huge stored $1/r^3, 1/r^2$ energy. | Metal objects, hands, or a PlutoSky board placed here detune antenna $S_{11}$ & frequency! |
| **Radiating Near-Field (Fresnel)** | $0.62\sqrt{\frac{D^3}{\lambda}} \le r < \frac{2D^2}{\lambda}$ | Active radiation dominates, but angular pattern depends on distance $r$ (phase curvature across $D$). | Near-field array coupling; measured gain appears lower than true far-field spec. |
| **Far-Field (Fraunhofer)** | $r \ge R_{\text{FF}} = \frac{2D^2}{\lambda}$ | Locally TEM plane wave; $\mathbf{E}\perp\mathbf{H}$, pattern shape independent of $r$. | Valid regime for Friis equation & pattern measurement. |

- **Example at $2.495\ \text{GHz}$ ($\lambda = 0.120\ \text{m}$):**
  - Half-wave dipole ($D = 0.06\ \text{m}$): $R_{\text{FF}} = 2(0.06)^2/0.12 = 0.06\ \text{m}$ (**6 cm**).
  - `60 cm` parabolic dish ($D = 0.60\ \text{m}$): $R_{\text{FF}} = 2(0.60)^2/0.12 = 6.0\ \text{m}$ (**6 meters**). You cannot calibrate a 60 cm dish cleanly at 1 m indoors!

### 4.3 Core Antenna Metrics

1. **Input Impedance ($Z_A = (R_r + R_L) + jX_A$):**
   - $R_r$: *Radiation resistance* (fictitious resistor representing power truly radiated: $P_{\text{rad}} = \frac{1}{2}|I|^2 R_r$). An infinitely thin $\lambda/2$ dipole has $Z_A = 73.1 + j42.5\ \Omega$; shortening it slightly to $\sim 0.475\lambda\text{–}0.485\lambda$ cancels $+j42.5\ \Omega$ to yield resonant $Z_A \approx 70 + j0\ \Omega$ ($\text{VSWR} \approx 1.4:1$ on $50\ \Omega$).
   - $R_L$: Ohmic conductor + dielectric loss resistance turning RF energy into heat ($P_{\text{loss}}$).
   - **Radiation Efficiency:** $\eta_{\text{rad}} = \frac{R_r}{R_r + R_L} \in (0, 1]$.
2. **Radiation Intensity & Directivity ($D$):**
   $$D(\theta, \phi) = \frac{U(\theta, \phi)}{P_{\text{rad}} / (4\pi)} \approx \frac{4\pi}{\Omega_A} \approx \frac{41{,}253}{\theta_{\text{az,deg}} \cdot \theta_{\text{el,deg}}}$$
   Directivity measures purely **how tightly an antenna shapes radiation spatially** (relative to a lossless isotropic sphere). Narrowing both azimuth and elevation beamwidths by $2\times$ quadruples directivity ($+6\ \text{dB}$)!
3. **Gain ($G$) & Realized Gain ($G_{\text{real}}$):**
   - **IEEE Gain:** $G(\theta,\phi) = \eta_{\text{rad}}\,D(\theta,\phi)$ (includes $R_L$ heat loss, assumes matched port). Units: **`dBi`** (vs isotropic) or **`dBd`** (vs half-wave dipole, where $0\ \text{dBd} = 2.15\ \text{dBi}$).
   - **Realized Gain:** $G_{\text{real}} = (1 - |\Gamma|^2)\,G$ (also includes coax-to-antenna mismatch loss).
4. **EIRP (Equivalent Isotropically Radiated Power):**
   $$\text{EIRP}_{\text{dBm}} = P_{\text{TX,dBm}} - L_{\text{feed,dB}} + G_{\text{TX,dBi}}$$
5. **Pattern Metrics:** **HPBW** ($-3\ \text{dB}$ half-power beamwidth), **Front-to-Back (F/B) Ratio** (critical for rejecting co-channel interference from behind), **Sidelobe Level (SLL)**, and **Fractional Bandwidth** $\Delta f / f_0$ at $\text{VSWR} \le 2:1$.

### 4.4 Reciprocity & Effective Aperture ($A_e$) — Solving the Frequency Paradox

By the **Lorentz Reciprocity Theorem**, an antenna built from passive, linear materials exhibits **identical radiation pattern, directivity, input impedance, and efficiency whether transmitting or receiving** ($Z_{\text{TX}} = Z_{\text{RX}}$, $G_{\text{TX}}(\theta,\phi) = G_{\text{RX}}(\theta,\phi)$). Only PA nonlinearity / LNA noise figure break TX/RX symmetry!

When a plane wave with power flux $W_i$ ($\text{W/m}^2$) illuminates an RX antenna matched in load and polarization, the **Effective Capture Aperture $A_e$ ($\text{m}^2$)** satisfies the universal law:
$$P_r = W_i \cdot A_e, \qquad A_e = \frac{\lambda^2}{4\pi}\,G_{\text{RX}}$$

This directly resolves the most misunderstood RF physics question: **"Does higher or lower frequency travel farther?"**

- **Case A — Fixed Antenna Gain ($G_t, G_r$ fixed, e.g., $2.15\ \text{dBi}$ dipoles at both ends):**
  Because $A_e \propto \lambda^2$, a $915\ \text{MHz}$ dipole captures $(2.495 / 0.915)^2 = 7.43\times$ (**$+8.71\ \text{dB}$**) more power area from the passing wavefront than a $2.495\ \text{GHz}$ dipole! **Lower frequency wins by $+8.7\ \text{dB}$ (plus lower rain/foliage attenuation).**
- **Case B — Fixed Physical Dish Aperture ($A_t, A_r$ fixed, e.g., $60\ \text{cm}$ dishes at both ends):**
  Now $G \propto A_{\text{phys}}/\lambda^2$, so Friis gives $P_r/P_t = \eta_a^2 \frac{A_t A_r}{\lambda^2 d^2}$! Wait — **higher frequency actually captures *more* power for fixed dish size**, *but* beamwidth $\theta_{\text{3dB}} \approx 70\lambda/D$ becomes razor-thin ($5.8^\circ$ at $5.8\ \text{GHz}$ vs $14^\circ$ at $2.495\ \text{GHz}$), demanding rigid tower pointing, LOS clearance, and suffering worse rain/non-LOS diffraction loss.

### 4.5 Antenna Arrays vs MIMO Spatial Diversity

- **Phased / Uniform Linear Array (ULA):** $N$ elements spaced by $d \approx \lambda/2$ (`60 mm` at `2.495 GHz`) driven coherently produce an **Array Factor** $\text{AF}(\psi) = \frac{\sin(N\psi/2)}{\sin(\psi/2)}$ where $\psi = kd\cos\theta + \beta$. Coherent steering yields up to $+10\log_{10}(N)$ array gain, **without needing spatial richness**, at the cost of narrower beams and spacing $d \le \lambda/2$ to prevent grating lobes.
- **2R2T MIMO Diversity (`ofdm_rx_mimo`):** Instead of steering one beam via phase shifters, two independent antennas (`RX1A`, `RX2A`) separated by $\ge \lambda/2\text{–}2\lambda$ (or orthogonal $\pm 45^\circ$ polarizations on one dish/sector!) experience **uncorrelated Rayleigh/Rician fading channels $H_0[k], H_1[k]$**. Digital `1x2 MRC` weights every subcarrier independently in frequency domain—preserving wide coverage while eliminating deep nulls!

---

## 5. Practical Antenna Taxonomy for SDR & Long-Range Links

| Antenna Type | Typical Gain | Polarization | Typical HPBW (Az / El) | Pros for PlutoSky `ofdm-link` | Cons & Watchouts |
|---|---|---|---|---|---|
| **$\lambda/2$ Sleeve Dipole** | `2.15 dBi` | Linear (V) | $360^\circ / 78^\circ$ | Clean omni benchmark; lightweight | Must add sleeve/choke balun; low range |
| **$\lambda/4$ Monopole + Ground** | `2–5 dBi` | Linear (V) | $360^\circ / 60^\circ$ | Simple whip on ground plane/UAV fuselage | Gain & match collapse without ground radials |
| **Collinear Fiberglass Omni** | `6–9 dBi` | Linear (V) | $360^\circ / 15^\circ\text{–}25^\circ$ | Compresses vertical lobe to cover wide sector (`1 km` mobile RX) | Narrow vertical lobe misses targets far above/below horizon |
| **Microstrip Patch / Sector** | `12–16 dBi` | V, H, or $\pm 45^\circ$ | $60^\circ\text{–}90^\circ / 15^\circ\text{–}30^\circ$ | Flat PCB profile, high F/B ratio (`>20 dB`), great `1–5 km` base RX | Narrower bandwidth on thin FR-4 (`<5%`); moisture sensitive unless radomed |
| **Yagi-Uda (8–18 elements)** | `12–18 dBi` | Linear (V or H) | $25^\circ\text{–}45^\circ / 25^\circ\text{–}45^\circ$ | Highest gain/wind-load ratio at `915 MHz` / `2.4 GHz`; easy mast mount | Metal mast *parallel* to elements detunes it—mount via rear boom or cross-arm |
| **Axial-Mode Helical** | `12–16 dBi` | **RHCP / LHCP** | $30^\circ\text{–}45^\circ$ | Rejects single-bounce multipath & orientation roll (`PLF = -3 dB` to linear TX) | Bulky 3D spring at sub-1 GHz; needs $0.8\lambda$ reflector cup |
| **Parabolic Grid / Dish** | `20–27 dBi` | V/H or Dual-Slant | $6^\circ\text{–}15^\circ$ | Essential for **`5–15 km` links**; extreme F/B (`>28 dB`) & noise rejection | Strict aiming; high wind load; narrow beam unsuitable for moving targets without tracker |
| **2-Port Dual-Slant MIMO Sector/Dish** | `14–24 dBi` $\times 2$ | **$\pm 45^\circ$ Dual-Linear** | $10^\circ\text{–}90^\circ$ | **Best match for `ofdm_rx_mimo`!** Two uncorrelated ports in ONE housing (`20–30 dB` XPD isolation) | Slightly higher cost; keep cables matched in insertion loss |

---

## 6. Wireless Propagation, Fresnel Zones & Multipath OFDM Channel

### 6.1 Friis Free-Space Path Loss (FSPL)

Combining TX power density $W = \frac{P_t G_t}{4\pi d^2}$ with RX effective aperture $A_e = \frac{\lambda^2}{4\pi} G_r$ gives the **Friis Transmission Formula**:
$$P_r = P_t\,G_t\,G_r\left(\frac{\lambda}{4\pi d}\right)^2$$
Expressed in decibels with $\text{FSPL} = \left(\frac{4\pi d}{\lambda}\right)^2$:
$$\text{FSPL}_{\text{dB}} = 20\log_{10}(d_{\text{km}}) + 20\log_{10}(f_{\text{MHz}}) + 32.44$$
Every **doubling of distance** adds $+6.02\ \text{dB}$ loss; every **doubling of frequency** (for fixed antenna gain) adds $+6.02\ \text{dB}$ loss.

- At $2.495\ \text{GHz}$: `1 km` $= 100.38\ \text{dB}$, `5 km` $= 114.36\ \text{dB}$, `15 km` $= 123.90\ \text{dB}$.
- At $915\ \text{MHz}$: `1 km` $= 91.67\ \text{dB}$, `5 km` $= 105.65\ \text{dB}$, `15 km` $= 115.19\ \text{dB}$.

### 6.2 Fresnel Zones & Earth Curvature Clearance

Radio waves do not travel along an infinitely thin laser line—energy propagates across an **ellipsoidal volume** around the TX–RX line of sight. At distances $d_1, d_2$ from TX and RX ($d = d_1 + d_2$), the $n$-th Fresnel zone radius (boundary where extra path length $\Delta L = n\lambda/2$, causing destructive phase reversal at $n=1$ if blocked/reflected!) is:
$$r_n = \sqrt{\frac{n\,\lambda\,d_1 d_2}{d_1 + d_2}} \xrightarrow{\text{midpoint } d_1=d_2=d/2} r_1 = \frac{1}{2}\sqrt{\lambda d} = 8.656\sqrt{\frac{d_{\text{km}}}{f_{\text{GHz}}}}\ [\text{m}]$$

1. **The $60\%$ Rule:** At least **$60\%$ of the First Fresnel Zone ($0.6\,r_1$)** must stay clear of roofs, trees, hills, and water to keep diffraction loss $\approx 0\ \text{dB}$ (an exact grazing obstacle on LOS still costs **$-6\ \text{dB}$**!).
2. **4/3 Earth Curvature Bulge ($h_{\text{bulge}}$):** Standard atmospheric refractivity bends waves slightly downward, modeled by $k_e = 4/3$ Earth radius ($R_e' \approx 8{,}500\ \text{km}$):
   $$h_{\text{bulge,mid}}\ [\text{m}] \approx \frac{d_{\text{km}}^2}{8\,R_{\text{eff,km}}} \approx \frac{d_{\text{km}}^2}{68}$$

| Link Distance ($d$) | Earth Bulge at Midpoint | $r_1$ @ `2.495 GHz` | Min Clearance ($0.6\,r_1 + \text{bulge}$) | $r_1$ @ `915 MHz` | Min Clearance ($0.6\,r_1 + \text{bulge}$) |
|---|---|---|---|---|---|
| **1.0 km** | $0.015\ \text{m}$ | $5.48\ \text{m}$ | **$3.3\ \text{m}$** | $9.05\ \text{m}$ | **$5.4\ \text{m}$** |
| **5.0 km** | $0.37\ \text{m}$ | $12.25\ \text{m}$ | **$7.7\ \text{m}$** | $20.2\ \text{m}$ | **$12.5\ \text{m}$** |
| **15.0 km** | $3.31\ \text{m}$ | $21.22\ \text{m}$ | **$16.0\ \text{m}$** | $35.0\ \text{m}$ | **$24.3\ \text{m}$** |

Notice the crucial field tradeoff: although `915 MHz` wins $+8.7\ \text{dB}$ in FSPL, its larger $\lambda$ inflates the Fresnel zone by $\sqrt{2.495/0.915} = 1.65\times$—requiring taller masts over flat ground (`~24 m` at `15 km`) to avoid ground grazing!

### 6.3 Two-Ray Ground Reflection, Fading & Delay Spread

- **Two-Ray Breakpoint:** Direct LOS ray interferes with a ground-reflected ray (phase inversion $\approx 180^\circ$ at grazing angle). Beyond the breakpoint $d_c = \frac{4 h_t h_r}{\lambda}$, received power decays much faster as **$P_r \propto 1/d^4$** ($40\ \text{dB/decade}$!). This is why lifting both masts by $2\times$ at `5 km` often recovers $>12\ \text{dB}$ of lost signal.
- **Small-Scale Fading Distributions:**
  - **Rician ($K$-factor):** Strong dominant LOS component plus scattered NLOS waves ($K = P_{\text{LOS}}/P_{\text{scatter}}$). Clean elevated links exhibit $K \ge 6\text{–}15\ \text{dB}$.
  - **Rayleigh ($K \to 0$):** Obstructed/NLOS environment where vector addition of multipaths produces deep $20\text{–}35\ \text{dB}$ destructive notches (`fading margin`).
- **Time & Frequency Selectivity Duality:**
  - Motion velocity $v$ introduces **Doppler spread** $f_d = (v/c)f_c$ and **Coherence Time** $T_c \approx 0.423 / f_d$. (Example: drone/vehicle at $20\ \text{m/s}$ at `2.495 GHz` gives $f_d = 166\ \text{Hz}$, $T_c \approx 2.5\ \text{ms}$ — shorter than one $3.13\ \text{ms}$ packet if using huge burst sizes!).
  - Multipath echoes up to excess delay $\tau_{\max}$ (RMS spread $\tau_{\text{rms}}$) yield **Coherence Bandwidth** $B_c \approx \frac{1}{5\tau_{\text{rms}}}$. Whenever signal BW $B > B_c$, the channel is **frequency-selective** ($|H[k]|$ exhibits deep notches across subcarriers).

### 6.4 How OFDM + Cyclic Prefix Defeats Multipath

A wideband single-carrier signal (like un-equalized QPSK) suffers severe **Inter-Symbol Interference (ISI)** whenever $T_{\text{sym}} < \tau_{\max}$. IEEE 802.11a OFDM splits the band into $N = 64$ orthogonal subcarriers (52 active: **48 data + 4 pilots**, 12 null/guard/DC) and prepends the last $N_{\text{CP}} = 16$ samples as a **Cyclic Prefix (CP)**:

- As long as $\tau_{\max} \le T_{\text{CP}}$, linear channel convolution $y[n] = (h * x)[n]$ becomes **circular convolution** over the 64-FFT window—eliminating ISI completely and turning time-domain multipath into **52 independent complex scalar multiplications**:
  $$Y_m[k] = H_m[k]\,X_m[k] + W_m[k], \qquad k \in [-26, +26]\setminus\{0\}$$
- **Subcarrier Spacing ($\Delta f = F_s / 64$) & Guard Margin in PlutoSky Narrowband Modes:**

| AD9361 Sample Rate $F_s$ | Bandwidth Sensitivity Gain (vs 20 MSPS) | Subcarrier Spacing $\Delta f$ | FFT Core Duration $T_{\text{FFT}}$ | CP Guard Duration $T_{\text{CP}}$ | Max Differential Multipath Path ($\Delta L = c\cdot T_{\text{CP}}$) | Effective PHY (`QPSK 1/2`) |
|---|---|---|---|---|---|---|
| **20.0 MSPS** (802.11a std) | $0.00\ \text{dB}$ | $312.5\ \text{kHz}$ | $3.2\ \mu\text{s}$ | $0.8\ \mu\text{s}$ | $239.8\ \text{m}$ | `12.0 Mbps` |
| **5.0 MSPS** (`1 km` default) | **$+6.02\ \text{dB}$** | $78.125\ \text{kHz}$ | $12.8\ \mu\text{s}$ | **$3.2\ \mu\text{s}$** | **$959.3\ \text{m}$** | **`3.0 Mbps`** |
| **2.5 MSPS** (`5–15 km` long range) | **$+9.03\ \text{dB}$** | $39.0625\ \text{kHz}$ | $25.6\ \mu\text{s}$ | **$6.4\ \mu\text{s}$** | **$1{,}918.7\ \text{m}$** | **`1.5 Mbps`** |

Reducing AD9361 clock from $20\ \text{MHz}$ to $2.5\ \text{MHz}$ simultaneously buys **$+9.03\ \text{dB}$ noise-bandwidth sensitivity** *and* stretches multipath immunity from `240 m` to **nearly 2 km** of excess echo delay!

---

## 7. RF Front-End & AD9361 Zero-IF Mixed-Signal Datapath

### 7.1 Quadrature Up/Down-Conversion & Complex Baseband

The Analog Devices AD9361 uses a **Zero-IF (Direct Conversion)** architecture (`LO` tuned directly to $f_c$, e.g., $2.495\ \text{GHz}$, avoiding bulky SAW IF filters and image-reject problems):

- **TX Upconversion:** $s_{\text{RF}}(t) = I(t)\cos(2\pi f_c t) - Q(t)\sin(2\pi f_c t) = \operatorname{Re}\!\left\{(I(t) + j Q(t))\,e^{+j 2\pi f_c t}\right\}$.
- **RX Downconversion:** Splitting the received $s_{\text{RF}}(t)$ into $\cos(2\pi f_c t)$ and $-\sin(2\pi f_c t)$ mixers followed by analog low-pass filters recovers baseband $I(t)$ and $Q(t)$ spanning $[-B/2, +B/2]$.
- **Why Two Wires (`I` and `Q`) Are Essential:** A single real signal always has symmetric spectrum ($|X(-f)| = |X(+f)|$), folding negative baseband subcarriers ($k = -26\dots -1$) on top of positive ones ($k = +1\dots +26$). Representing the signal as complex $I + jQ$ distinguishes $+f$ from $-f$, preserving asymmetric OFDM spectra!

### 7.2 Thermal Noise, Friis Noise Figure & ADC Dynamic Range

1. **Thermal Noise Floor:** $k_B T_0 = 1.380649\times 10^{-23} \times 290\ \text{K} = -173.98\ \text{dBm/Hz} \approx -174\ \text{dBm/Hz}$.
   $$P_{\text{noise,dBm}} = -174 + 10\log_{10}(B_{\text{Hz}}) + \text{NF}_{\text{RX}}$$
   At $B \approx 4.2\ \text{MHz}$ ($5\ \text{MSPS}$ occupied OFDM) with $\text{NF} \approx 3.5\ \text{dB}$: $P_{\text{noise}} \approx -104.3\ \text{dBm}$. At $2.5\ \text{MSPS}$ ($B \approx 2.1\ \text{MHz}$), $P_{\text{noise}} \approx -107.3\ \text{dBm}$.
2. **Friis Cascaded Noise Figure Formula:** For stages $(F_1, G_1), (F_2, G_2), (F_3, G_3)$ in linear power ratios ($F = 10^{\text{NF}/10}$):
   $$F_{\text{total}} = F_1 + \frac{F_2 - 1}{G_1} + \frac{F_3 - 1}{G_1 G_2} + \cdots$$
   **Golden Field Rule:** Put a **low-noise external LNA** ($\text{NF}_1 \le 1.2\ \text{dB}$, $G_1 \approx 18\text{–}22\ \text{dB}$) **right at the RX antenna port**, *before* any long coax! If you put a `3 dB` cable *before* the LNA, $F_1 = L_{\text{cable}} = +3\ \text{dB}$ permanently adds `+3 dB` directly to system NF; if the cable is *after* a `20 dB` LNA, its effect shrinks to $\sim +0.05\ \text{dB}$!
3. **12-bit ADC Headroom vs PAPR:** The AD9361 12-bit signed ADC spans `[-2048, +2047]` ($\text{SQNR}_{\text{ideal}} = 6.02\times 12 + 1.76 \approx 74\ \text{dB}$ for a full-scale tone). Because raw OFDM exhibits peak excursions $+10\text{–}12\ \text{dB}$ above RMS (`PAPR`), target **burst RMS around `-12 dBFS` to `-18 dBFS`** (`rx0_dbfs` / `rx1_dbfs` digital meter) so signal crests never hit `2047` clipping while quantization noise stays $>35\ \text{dB}$ below signal.

### 7.3 Hardware Impairments Mapped to Zynq-7020 RTL DSP

Every non-ideality of Zero-IF analog RF hardware is explicitly corrected in [`user_slot_ofdm_phy.v`](../../fpga-platform/rtl/ofdm_phy/user_slot_ofdm_phy.v) and [`user_slot_ofdm_mimo.v`](../../fpga-platform/rtl/ofdm_mimo/user_slot_ofdm_mimo.v):

| Analog RF Impairment | Physical Cause | Effect on OFDM Constellation / Spectrum | Zynq-7020 PL Hardware Fix |
|---|---|---|---|
| **DC Offset** | LO-to-RF self-mixing & ADC bias in Zero-IF | Spike at DC ($k=0$); constellation shifts off origin | `dfe_dc_blocker` (`CTRL[2]`, CIC/IIR DC tracker + CSR `rx1_dc_en`) |
| **I/Q Gain/Phase Imbalance** | $I/Q$ splitter mismatch ($\alpha \ne 1$, $\phi \ne 90^\circ$) | Subcarrier $+k$ leaks conjugate mirror $-\!k$ (`image interference`) | `dfe_iq_comp` (`2x2` calibrated gain/phase compensator) |
| **PA Saturation & High PAPR** | Independent 52 subcarriers sum constructively | Peak compression flattens outer QAM rings & spreads ACPR | `dfe_tx_cfr_ramp` (**Polar CORDIC CFR**, clips magnitude $\|z\|$ at `0x00004800` preserving phase) |
| **Carrier Frequency Offset (CFO)** | TX vs RX crystal mismatch ($\pm 20\ \text{ppm}$ = $\pm 100\ \text{kHz}$ at $2.5\ \text{GHz}$) | Constellation spins continuously at $2\pi\Delta f\,t$ & breaks orthogonality (ICI) | `ofdm_stf_sync` + `ofdm_lts_corr` + dual `ofdm_cordic20` (coarse + fine $\Delta f$ derotation) |
| **Sampling Frequency Offset (SFO)** | TX/RX ADC sample clocks drift ($\Delta F_s$ ppm) | Linear subcarrier phase slope $\theta_k \propto k\cdot m\cdot\delta$ & symbol boundary drift | `ofdm_chan_eq` **Type-II PI SFO loop** + dynamic $16\pm 1$ sample CP slip (`0x88`) |

---

## 8. Baseband 2R2T MIMO-OFDM, GF(256) FEC & Live Scope Diagnostics (`C1–C4`)

### 8.1 Maximum Ratio Combining (`1x2 MRC`), Noise Whitening & Alamouti

With two receive chains (`RX1A` -> $Y_0[k], H_0[k]$, `RX2A` -> $Y_1[k], H_1[k]$) locked synchronously to the AD9361 LO:

1. **Equal-Noise Coherent `1x2 MRC`:** Weighting each branch by its conjugate channel estimate maximizes post-combining SNR (proved by Cauchy–Schwarz):
   $$\hat{X}_{\text{MRC}}[k] = \frac{\hat{H}_0^*[k]\,Y_0[k] + \hat{H}_1^*[k]\,Y_1[k]}{|\hat{H}_0[k]|^2 + |\hat{H}_1[k]|^2}, \qquad \text{SNR}_{\text{MRC}}[k] = \text{SNR}_0[k] + \text{SNR}_1[k]$$
   - Identical branch SNRs $\Rightarrow$ **$+3.01\ \text{dB}$ average array gain** (visible on live hardware telemetry `mrc_gain_db`).
   - Deep single-antenna fade ($H_0 \to 0$) $\Rightarrow$ $\hat{X}_{\text{MRC}}[k] \to Y_1[k]/\hat{H}_1[k]$ automatically! In PlutoSky field verification (`lr_video_fade_2p5msps_h265_mrc.json`), forcing a **55 dB fade on `RX1A`** collapsed SISO to `0` frames while `1x2 MRC` recovered `765/765` FCS-OK packets (`+24.08 dB` MRC gain, `14.99 fps`).
2. **Noise-Floor Whitening ($\sigma_0^2 \ne \sigma_1^2$):** Standard fixed-denominator MRC assumes equal noise variance $\sigma_0^2 = \sigma_1^2$. If `RX2A` has $+12\ \text{dB}$ higher ambient noise floor (discovered on PlutoSky `.200`!), optimal ML combining is:
   $$\hat{X}_{\text{ML}}[k] = \frac{\frac{\hat{H}_0^*}{\sigma_0^2}Y_0 + \frac{\hat{H}_1^*}{\sigma_1^2}Y_1}{\frac{|\hat{H}_0|^2}{\sigma_0^2} + \frac{|\hat{H}_1|^2}{\sigma_1^2}}$$
   `ofdm_long_range_video.py` implements **idle noise-floor whitening** automatically by trimming `rx1_gain_db` until digital noise variances match ($\sigma_0^2 \approx \sigma_1^2$), giving RTL fixed-point MRC exact ML optimality with zero RTL modifications!
3. **`2x2` Alamouti STBC (`mimo_mode = 2`):** When both boards support 2-TX (e.g., future dual-TX node), encoding consecutive symbol pairs $(s_0, s_1)$ across `[TX0, TX1]` as $\begin{bmatrix} s_0 & -s_1^* \\ s_1 & s_0^* \end{bmatrix}$ with orthogonal `LTF` provides transmit diversity without needing channel state feedback (CSI) at the transmitter.

### 8.2 Cross-Layer FEC Architecture: Inner Viterbi + Outer Cauchy `GF(256)`

Radio errors are bimodal—individual thermal bit flips vs entire bursty packet losses during momentary fades:
- **Inner Code (FPGA `ofdm_viterbi_k7`):** IEEE 802.11a rate-$1/2$ (or punctured $2/3, 3/4$) $K=7$ convolutional code `[133, 171]_8` decoded by 64-state **soft-LLR Viterbi** + `CRC-32` FCS. Excellent against AWGN random bit errors; fails all-or-nothing on deep packet fades.
- **Outer Code (Host `OLRV` Cauchy MDS over $\mathbb{F}_{2^8}$):** Every $K=6$ MPEG-TS source slices (`6 x 188 B = 1,128 B` data) are multiplied by an $M\times K$ Cauchy matrix in `ofdm_phy_host.gf256_encode` to emit $N = K+M = 9$ air packets ($M=3$ parity packets). Because any $K\times K$ submatrix of a Cauchy matrix is invertible over $\text{GF}(256)$, the receiver (`OlrvBlockAssembler`) recovers the entire block cleanly from **any 6 out of 9 arriving packets**—tolerating up to **$33.3\%$ packet erasure rate** with zero ARQ latency!

### 8.3 Interpreting the 7-Tab Live Inspector (`ofdm_lr_stage_ui.py`)

When tuning antennas, attenuators, or mounts in the field, use the GUI scopes in [`ofdm_lr_stage_ui.py`](../rf-demos/ofdm-ota/ofdm_lr_stage_ui.py) as real-time RF diagnostics:

| GUI Scope | What It Plots | Healthy Bench Signature | Hardware / Antenna Problem Signature |
|---|---|---|---|
| **C1 (`Raw I/Q`)** | Normalized time-domain ADC samples `RX1A` + `RX2A` | Circular cloud inside $\pm 0.8$ unit box | **Square box edges / flat walls** $\Rightarrow$ ADC clipping (`clip_pct0 > 0`, lower `rx_gain`) |
| **C2 (`Post-64-FFT`)** | Un-equalized subcarriers $Y_0[k]$ after CP removal | Concentric ring(s) smeared in phase | Missing signal / total sync drop |
| **C3 (`SISO Ch0 LTF`)** | `ch0` alone equalized by static `T1/T2` LTF | Clean constellation rotating slowly with residual SFO | Blown up / random cloud during `RX1A` block while `C4` stays tight (**MRC saving link!**) |
| **C4 (`Post-MRC + Pilot`)** | `1x2 MRC` + per-symbol CPE & SFO slope corrected | Tight clusters (`QPSK EVM < 12%`, `SNR > 18 dB`) | **Radial smudge** = low SNR/PA compression; **angular arc** = excess phase noise / uncompensated CFO |
| **Baseband I/Q Scope** | Time waveform (`128..2048` samples) triggered at STF/LTS | Clean flat idle noise floor -> crisp high-PAPR burst | Asymmetric DC shift (`dc_i0` large), rail flat-topping at $\pm 1.0$, or TX Polar clip threshold lines |
| **Hann RF Spectrum** | 512-pt windowed FFT (`-Fs/2 .. +Fs/2`) | Flat `-45..-25 dBFS` rectangular mesa (`52/64` bins) + sharp roll-off shoulders | Raised spectral shoulders (**PA spectral regrowth** -> reduce TX drive/clip thresh); big center **LO spike** (`dc_blocker` off) |
| **LTF Channel `\|H[k]\|`** | 52-subcarrier magnitude response `RX1A` vs `RX2A` (dB) | Nearly flat within $\pm 3\ \text{dB}$ (LOS) | Deep `10–20 dB` notch on only *one* chain at different $k$ = classic **uncorrelated multipath** ideal for MRC |

---

## 9. Worked `1 km / 5 km / 15 km` Link Budgets & 12 Self-Review Q&A

### 9.1 Engineering Link Budgets (`2.495 GHz` vs `915 MHz`, `2.5 MSPS` Narrowband, `QPSK 1/2` / `H.265 350 kbps`)

Assumptions: Receiver noise floor at `2.5 MSPS` ($B \approx 2.1\ \text{MHz}$, masthead LNA $\text{NF}_{\text{sys}} = 1.5\ \text{dB}$) is $P_n = -106.3\ \text{dBm}$; required post-MRC `QPSK 1/2` demodulation SNR (with `GF(256)` $K=6, M=3$) is **$\text{SNR}_{\text{req}} = 6.5\ \text{dB}$**, yielding receiver sensitivity **$S_{\text{RX}} = -99.8\ \text{dBm}$** (plus $+2.5\ \text{dB}$ expected `1x2 MRC` median gain). Feeder cable loss: `1.5 dB` TX (`Polar CFR` keeps PA linear around `4–5 dB` backoff) + `0.5 dB` RX between antenna and masthead LNA.

| Parameter | `1 km` Urban / Field (`2.495 GHz`) | `5 km` Suburban / Elevated (`915 MHz` or `2.495 GHz`) | `15 km` Fixed PTP LOS (`915 MHz` or `2.495 GHz`) |
|---|---|---|---|
| **Frequency & Sample Rate** | `2.495 GHz`, `5.0 MSPS` (`1.5 dB` wider BW) | `2.495 GHz`, `2.5 MSPS` (alt: `915 MHz`) | `915 MHz` / `2.495 GHz`, `2.5 MSPS` |
| **TX RF Power (with External PA)** | `+20 dBm` (`0.1 W`) — or `0 dBm` lab bench test | `+27 dBm` (`0.5 W` linear PA + Polar CFR) | `+30 dBm` (`1.0 W` linear PA + Polar CFR) |
| **Recommended TX Antenna** | `6 dBi` Omni or `14 dBi` Patch | `16 dBi` Yagi / Sector Panel | `24 dBi` Grid Dish (`2.49G`) or `18 dBi` Yagi (`915M`) |
| **Recommended RX Antenna (`1x2 MRC`)** | `2 x 9 dBi` Omni or `14 dBi` Dual-Slant Sector | `2-Port 16 dBi` $\pm 45^\circ$ Slant MIMO Sector | `2-Port 24 dBi` $\pm 45^\circ$ Dish (`2.49G`) / Dual `18 dBi` Yagis (`915M`) |
| **RX Sensitivity ($S_{\text{RX}}$)** | `-96.8 dBm` (`5 MSPS`) | `-99.8 dBm` (`2.5 MSPS`) | `-99.8 dBm` (`2.5 MSPS`) |
| **FSPL ($L_{\text{FSPL}}$)** | `100.4 dB` (`2.495 GHz`) | `114.4 dB` (`2.495 GHz`) / `105.7 dB` (`915 MHz`) | `115.2 dB` (`915 MHz`) / `123.9 dB` (`2.495 GHz`) |
| **Net Received Signal $P_r$** | **`-67.4 dBm`** (with `14 dBi` patch RX) | **`-57.4 dBm`** (`2.495 GHz` $16+16$ dBi) | **`-51.2 dBm`** (`915M` $18+18$) / **`-47.9 dBm`** (`2.49G` $24+24$) |
| **Link Fade Margin** | **`+29.4 dB`** (+ `+2.5 dB` MRC) | **`+42.4 dB`** (handles rain & minor trees) | **`+48.6 to +51.9 dB`** (carrier-grade stability) |
| **Required Mast Height ($0.6r_1 + \text{bulge}$)** | `>= 3.3 m` (`2.495 GHz`) | `>= 7.7 m` (`2.49G`) / `>= 12.5 m` (`915M`) | `>= 16.0 m` (`2.49G`) / `>= 24.3 m` (`915M`) |

*(Note: Bench PlutoSky hardware without external PA outputs roughly `0 to +5 dBm` max at `tx_atten = 0 dB`, hence `tx_atten = 35 dB` simulates ~`100 dB` `1 km` FSPL over `~65 dB` room air coupling; outdoor `1–15 km` runs require an external linear PA on `.201` TX and masthead LNA on `.200` RX.)*

---

### 9.2 12 Self-Review Questions & Concise Answers

1. **Q: Why does electromagnetic energy detach from an antenna into vacuum where $\sigma = 0$ and no free charges exist?**
   **A:** Through **Maxwell's displacement current** $j\omega\varepsilon_0\mathbf{E}$ in Ampère–Maxwell's law coupled with Faraday's $\nabla\times\mathbf{E} = -j\omega\mu_0\mathbf{H}$. Time-varying $\mathbf{E}$ and $\mathbf{H}$ regenerate each other continuously via $1/r$ far-field terms without needing conductive medium.

2. **Q: What physically differentiates the real and imaginary parts of $\mathbf{S} = \frac{1}{2}\mathbf{E}\times\mathbf{H}^*$?**
   **A:** $\operatorname{Re}\{\mathbf{S}\}$ is active **radiated power density** ($\text{W/m}^2$) escaping permanently to infinity; $\operatorname{Im}\{\mathbf{S}\}$ is **stored reactive energy** oscillating back and forth between electric and magnetic fields inside the near-field zone.

3. **Q: Why does a standard `4:1` mismatch (`S11 = -4.4 dB`) still pass `~64%` of TX power yet dangerously threaten an external TX PA?**
   **A:** Although Mismatch Loss is only `~1.9 dB`, the `36%` reflected wave ($|\Gamma| = 0.6$) adds in phase with forward voltage at standing-wave peaks ($\text{VSWR} = 4:1$), exposing the final PA transistor to **up to $1+|\Gamma| = 1.6\times$ peak RF voltage** and thermal breakdown while distending output load-line impedance.

4. **Q: What is a balun, and what breaks if you solder coax directly to a symmetric dipole at $2.45\ \text{GHz}$ without one?**
   **A:** A balun converts an **unbalanced** coaxial mode to a **balanced** dipole drive. Without it, unbalanced RF current leaks down the outside of the coax braid, turning the feedline into a parasitic radiator that skews the beam, fluctuates $S_{11}$ whenever handled, and injects USB/Ethernet ground noise straight into the RX input.

5. **Q: If a $915\ \text{MHz}$ dipole link beats a $2.495\ \text{GHz}$ dipole link by $+8.7\ \text{dB}$, why do satellite and terrestrial 15 km links often use $2.4\text{–}5.8\ \text{GHz}$ dishes instead?**
   **A:** Fixed-gain antennas shrink in effective aperture as $A_e \propto \lambda^2$ (favoring lower $f$). However, **fixed-diameter parabolic dishes** maintain physical capture area $A_{\text{phys}}$, so their gain scales up as $1/\lambda^2$ ($f^2$), giving higher received power at higher $f$ in clear Line-of-Sight—at the cost of much narrower beams requiring rigid mounts.

6. **Q: Why can you not accurately measure the far-field gain of a $60\ \text{cm}$ $2.495\ \text{GHz}$ dish inside a $3\ \text{m}$ room?**
   **A:** Its Fraunhofer far-field distance is $R_{\text{FF}} = 2D^2/\lambda = 2(0.6)^2/0.12 = 6.0\ \text{m}$. At $3\ \text{m}$ you are in the radiating Fresnel near-field where spherical phase curvature across the dish lowers measured gain and fills pattern nulls.

7. **Q: Why does `0.6 * r_1` matter even if you can visually see the TX tower with binoculars?**
   **A:** Visual light ($\lambda \approx 500\ \text{nm}$) has $r_1 \approx 2\ \text{cm}$, whereas $2.495\ \text{GHz}$ ($\lambda = 12\ \text{cm}$) at $5\ \text{km}$ has $r_1 = 12.25\ \text{m}$. Buildings or trees touching the lower half of that $12\ \text{m}$ ellipsoid obstruct secondary Huygens wavelets, causing $6\text{–}15\ \text{dB}$ knife-edge diffraction loss even with clear optical LOS.

8. **Q: Why is placing an external LNA at the SDR SMA port *after* $10\ \text{m}$ of LMR-400 coax a classic RF design mistake?**
   **A:** By Friis's Noise Figure formula, loss *before* the first amplifier adds dB-for-dB directly to total RX noise figure (`+2.2 dB` cable + `+1.2 dB` LNA = `3.4 dB`). Mounting the LNA at the antenna *before* the cable turns that $2.2\ \text{dB}$ cable loss into negligible $\approx 0.05\ \text{dB}$ total NF impact!

9. **Q: How does AD9361 Zero-IF avoid the superheterodyne image-frequency problem, and what two baseband artifacts replace it?**
   **A:** Mixing directly with $f_{\text{LO}} = f_c$ ($f_{\text{IF}} = 0$) maps the signal onto itself using complex $I+jQ$ quadrature symmetry, needing no image-reject filter. The tradeoff is **DC offset** (LO self-mixing landing on $k=0$) and **I/Q gain/phase imbalance** (folding subcarrier $+k$ weakly onto $-k$), corrected by `dfe_dc_blocker` and `dfe_iq_comp`.

10. **Q: Why does switching PlutoSky from $20\ \text{MSPS}$ to $2.5\ \text{MSPS}$ help long-range links in *two* independent physical ways?**
    **A:** First, shrinking the noise bandwidth $8\times$ cuts thermal noise by **$+9.03\ \text{dB}$** ($10\log_{10} 8$). Second, scaling the 16-sample Cyclic Prefix duration $8\times$ from $0.8\ \mu\text{s}$ to **$6.4\ \mu\text{s}$** increases multipath ISI tolerance from `240 m` to **`1.92 km`** of path delay difference!

11. **Q: Why does **Polar CORDIC CFR** (`dfe_tx_cfr_ramp`) beat naive hard `I/Q` Cartesian clipping?**
    **A:** Hard I/Q clipping clamps $I$ and $Q$ separately into a square box, rotating constellation phase whenever $I$ clips before $Q$ and creating strong cross-modulation spurs. Polar CORDIC CFR scales both axes uniformly by $T_{\text{clip}}/\sqrt{I^2+Q^2}$, preserving **exact vector phase** while shaving PAPR by $3\text{–}4\ \text{dB}$ so external PAs run linearly.

12. **Q: Why did un-whitened `1x2 MRC` underperform `SISO` on `.200` at weak SNR before we added `RX2A` noise-floor whitening?**
    **A:** Because `.200` `RX2A` exhibited $+11\text{–}16\ \text{dB}$ higher idle noise variance than `RX1A`. Standard RTL MRC assumes equal branch noise ($\sigma_0^2 = \sigma_1^2$) and weights purely by $H_i^*$; without whitening `rx1_gain_db`, loud `RX2A` noise dominated the sum. Equalizing digital noise variance restores exact Maximum-Likelihood SNR summing (`SNR_0 + SNR_1`).
