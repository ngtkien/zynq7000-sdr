[<- Previous: Episode 2 (Transmission Lines)](episode-02-transmission-lines-and-matching.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 4 (Propagation & Multipath) ->](episode-04-propagation-fresnel-and-multipath.md)

# Episode 3: How Antennas Radiate, Reciprocity, Aperture & Choosing the Right Antenna

---

## 1. Why Must We Know This? (What Breaks Without It)

When scaling PlutoSky from a `3 m` desk test (`0 dBm` into `2 dBi` dipoles) out to `1 km / 5 km / 15 km`, three antenna mistakes dominate real deployments:

1. **"Lower frequency always travels farther" vs "High-frequency dishes win":** People quote both statements and contradict themselves. **Effective Capture Aperture $A_e = \frac{\lambda^2}{4\pi}G$** resolves this cleanly once and for all.
2. **Testing a `60 cm` parabolic dish indoors at `1.5 m`:** Measured gain comes out `6–10 dB` lower than the datasheet and nulls disappear—because you are inside the **Fresnel radiating near-field** ($R_{\text{FF}} = 2D^2/\lambda = 6.0\ \text{m}$!), not the far field!
3. **Confusing `2 dBi` omni antennas vs `14–24 dBi` sector/Yagi/dish antennas:** Buying an `18 dBi` high-gain omni or dish sounds "stronger", yet a narrow vertical/horizontal beam misses moving drones or requires sub-degree tower aiming.

---

## 2. Physical Intuition First (No Jargon Wall)

Take an open-ended `50 Ω` two-wire transmission line carrying a standing wave (`λ/4` from the tip, current is maximum; at the tip, current is zero). Because the two wires sit fractions of a millimeter apart carrying *opposite* currents ($+I$ and $-I$), their external $\mathbf{E}$ and $\mathbf{H}$ fields cancel out everywhere beyond a millimeter.

Now **bend those two wires outward 90°** into two `λ/4` arms (`total = λ/2`):

```text
Tight transmission line (+I, -I cancel)  ==>  Flared lambda/2 dipole (+I flows SAME direction vertically!)

───────┐ +I (up)
       │         Both arms' vertical currents now ADD in phase!
───────┘ -I (still moving UP relative to top arm!)
```

Both arms now push charge up and down **in the same direction**, so their electric field lines bulge outward, pinch off at every half-cycle, and sail into free space as closed EM wavefronts! Notice:
- A tiny wire (`l << λ`, e.g., `1 cm` at `433 MHz`) radiates almost nothing because its **radiation resistance $R_r \propto (l/\lambda)^2$** is sub-ohm—smaller than copper heat resistance $R_L$!
- **Lorentz Reciprocity:** A passive antenna works identically in reverse—just like a loudspeaker cone doubles as a microphone. Its TX angular gain $G(\theta,\phi)$ is **identical** to its RX angular capture pattern!

```mermaid
flowchart LR
    Z_IN["Feedpoint Z_A = R_r + R_L + jX_A"] -->|"Efficiency eta = R_r/(R_r+R_L)"| RAD["Radiated Pattern D(theta,phi)<br/>HPBW Az x El"]
    RAD -->|"Gain G = eta * D<br/>Realized G = (1-|Gamma|^2)*G"| EFF["Capture Aperture<br/>A_e = (lambda^2 / 4pi) * G"]
    EFF -->|"Fixed G (e.g. 2.15 dBi dipole)"| LO["Lower f Wins! (A_e ~ 1/f^2)<br/>915 MHz beats 2.495 GHz by +8.7 dB"]
    EFF -->|"Fixed Dish Size D (A_phys constant)"| HI["Higher f Wins! (G ~ D^2 * f^2)<br/>But beamwidth ~ 70*lam/D shrinks"]
```

![Figure 3.1 — Antenna Patterns, Far-Field Zones, and the Effective Aperture Frequency Tradeoff](assets/ep03_antenna_patterns_zones_aperture.svg)

### Reading Figure 3.1 (Panel-by-Panel Walkthrough)
- **Panel A (E-Plane Polar Gain):** Focusing a donut (`8 dBi` collinear) or a narrow pencil beam (`16 dBi` directional) redistributes the *exact same TX Watts* into one direction (`+14 dB` gain over a dipole!), while rejecting side noise by `15–25 dB`.
- **Panel B (Near-Field vs Far-Field Zones):** Testing a `60 cm` `2.495 GHz` dish closer than **`6.0 m` (`Fraunhofer R_FF`)** puts the measurement inside the yellow Fresnel near-field where spherical phase lag under-reads true gain.
- **Panel C (The Frequency Paradox Solved):** Blue line (`fixed 2.15 dBi dipoles`): higher frequency shrinks effective area as $1/f^2$ (`915 MHz` beats `2.495 GHz` by **`+8.7 dB`**). Orange line (`fixed 60 cm dishes`): fixed metal diameter makes gain climb as $f^2$, so higher frequency captures *more* energy in strict LOS—*at the cost of an ultra-narrow `6°` beamwidth at `5.8 GHz`!*

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Field Zones Around an Antenna of Max Dimension $D$

| Zone | Distance Condition | Physical Behavior | Bench Rule |
|---|---|---|---|
| **Reactive Near-Field** | $r < 0.62\sqrt{D^3/\lambda}$ | $\mathbf{E}$ & $\mathbf{H}$ `90°` out of phase; capacitive/inductive energy stored locally | Never place hands, metal tripods, or PlutoSky boards here! |
| **Radiating Near-Field (Fresnel)** | $0.62\sqrt{D^3/\lambda} \le r < \frac{2D^2}{\lambda}$ | Active radiation dominates, but spherical phase curvature distorts pattern | A `60 cm` `2.495 GHz` dish has $R_{\text{FF}} = 6.0\ \text{m}$—cannot test accurately indoors at `1–2 m` |
| **Far-Field (Fraunhofer)** | $r \ge R_{\text{FF}} = \dfrac{2D^2}{\lambda}$ | Locally TEM plane wave; pattern independent of distance $r$ | Required distance for valid Friis & antenna gain checks |

### 3.2 Input Impedance, Efficiency, Directivity, Gain & EIRP

1. **Input Impedance & Efficiency:**
   $$Z_A = (R_r + R_L) + jX_A, \qquad \eta_{\text{rad}} = \frac{R_r}{R_r + R_L}$$
   - Thin exact `0.500 λ` dipole: $Z_A = 73.1 + j42.5\ \Omega$. Trimming slightly to `0.475–0.485 λ` cancels `+j42.5 Ω` so $Z_A \approx 70 + j0\ \Omega$ (`VSWR ≈ 1.4:1` on `50 Ω`).
2. **Directivity (`D`), Gain (`G`), Realized Gain & `EIRP`:**
   $$D_{\max} \approx \frac{41{,}253}{\theta_{\text{az,deg}} \cdot \theta_{\text{el,deg}}}, \qquad G = \eta_{\text{rad}}\,D, \qquad G_{\text{real}} = (1 - |\Gamma|^2)\,G$$
   - Units: **`dBi`** (relative to hypothetical isotropic sphere) vs **`dBd`** (relative to $\lambda/2$ dipole: $0\ \text{dBd} = 2.15\ \text{dBi}$).
   - **EIRP:** $\text{EIRP}_{\text{dBm}} = P_{\text{TX,dBm}} - L_{\text{feed,dB}} + G_{\text{TX,dBi}}$.

### 3.3 Reciprocity & Capture Aperture ($A_e$) — Resolving the Frequency Paradox

$$P_{\text{RX}} = W_{\text{inc}} \cdot A_e, \qquad A_e = \frac{\lambda^2}{4\pi}\,G_{\text{RX}}$$

- **Paradox Solved (`915 MHz` vs `2.495 GHz`):**
  - **Same Gain Antennas (`2.15 dBi` dipole at both ends):** $A_e \propto \lambda^2 \propto 1/f^2$, so `915 MHz` captures $(2.495 / 0.915)^2 = 7.43\times$ (**`+8.71 dB`**) larger wave area than `2.495 GHz`! Lower frequency wins easily for omnis/Yagis of equal gain.
  - **Same Physical Dish Diameter (`D = 60 cm` parabolic dish at both ends):** Dish aperture area stays fixed ($A_e = \eta_a \pi D^2/4$), so dish gain scales up as $G = \eta_a(\pi D/\lambda)^2 \propto f^2$ (`21.6 dBi` at `2.495 GHz` vs `12.9 dBi` at `915 MHz`). Plugging into Friis, a `2.495 GHz` `60 cm` dish beats `915 MHz` in clear line-of-sight—*except* beamwidth narrows to $\theta_{\text{3dB}} \approx 70\lambda/D$ (`14°` vs `38°`) and foliage/rain diffraction worsens!

> [!TIP]
> **Worked Numerical Walkthrough (`RX2A` Port Gain Check):**
> Plug a `915 MHz` vs `2.495 GHz` `2.15 dBi` ($G = 1.64$) dipole into identical `W_inc = 1 uW/m²` waves:
> 1. At `915 MHz` ($\lambda = 0.3276\ \text{m}$): $A_e = \frac{0.3276^2}{4\pi}\times 1.64 = 0.0140\ \text{m}^2 = \mathbf{140\ \text{cm}^2}$.
> 2. At `2.495 GHz` ($\lambda = 0.1202\ \text{m}$): $A_e = \frac{0.1202^2}{4\pi}\times 1.64 = 0.00188\ \text{m}^2 = \mathbf{18.9\ \text{cm}^2}$.
> 3. Ratio: $10\log_{10}(140 / 18.9) = \mathbf{+8.7\ \text{dB}}$ more received power at `915 MHz`!

### 3.4 PlutoSky Antenna Selection Matrix (`1 km / 5 km / 15 km`)

| Antenna Type | Typical Gain | Polarization | Az / El HPBW | Best PlutoSky Use Case | Critical Watchout |
|---|---|---|---|---|---|
| **$\lambda/2$ Sleeve Dipole** | `2.15 dBi` | Linear V | `360° / 78°` | Bench tests & baseline reference | Needs choke/sleeve balun |
| **Collinear Fiberglass Omni** | `6–9 dBi` | Linear V | `360° / 15°–25°` | `1 km` base/rover omni RX | Thin vertical pancake misses high angles |
| **Patch / Sector Panel** | `12–16 dBi` | V, H, or $\pm 45^\circ$ | `60°–90° / 15°–30°` | `1–5 km` base RX | Compact & high F/B (`> 20 dB`) |
| **Yagi-Uda (8–18 el)** | `12–18 dBi` | Linear (V/H) | `25°–45°` | `5–15 km` at `915 MHz` | Do not clamp metal mast parallel to elements |
| **Axial-Mode Helical** | `12–16 dBi` | **RHCP / LHCP** | `30°–45°` | Rolling UAV/drone links | Larger 3D coil below `1 GHz` |
| **Parabolic Grid / Dish** | `20–27 dBi` | V/H or Dual-Slant | `6°–15°` | **`5–15 km` fixed PTP** (`2.49 / 5.8 GHz`) | Demands rigid tower & optical aiming |
| **2-Port $\pm 45^\circ$ MIMO Sector/Dish** | `14–24 dBi` $\times 2$ | **Dual-Slant $\pm 45^\circ$** | `10°–90°` | **Ideal for `ofdm_rx_mimo`!** | Two uncorrelated `RX1A/RX2A` ports in 1 enclosure |

---

## 4. Where This Lives in Our Repo (Hardware Architecture Links)

- Hardware `1 km / 5 km / 15 km` antenna & MIMO reports: [`../../reports/rf-demos/long-range-video-1km.md`](../../reports/rf-demos/long-range-video-1km.md)
- Dual-antenna `RX1A` + `RX2A` MIMO host/RTL driver: [`../../rf-demos/ofdm-ota/ofdm_long_range_video.py`](../../rf-demos/ofdm-ota/ofdm_long_range_video.py)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for wiring dual antennas directly into AD9361 `RX1A` and `RX2A` for `ofdm_rx_mimo`.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

Run this Python calculator to compare **Fixed-Gain Dipoles vs Fixed-Diameter Dishes** (`915 MHz` vs `2.495 GHz` vs `5.8 GHz`), plus Fraunhofer far-field range and beamwidth:

```bash
python3 - <<'PY'
import math

c = 2.99792458e8
D_dish = 0.60  # 60 cm dish
eta_a = 0.60   # 60% aperture efficiency

print("=== Effective Aperture & Fraunhofer Far-Field Comparison ===")
for f_ghz in (0.915, 2.495, 5.800):
    lam = c / (f_ghz * 1e9)
    # 1. Fixed 2.15 dBi dipole
    g_dip = 10 ** (2.15 / 10)
    ae_dip_cm2 = (lam**2 / (4 * math.pi)) * g_dip * 1e4
    # 2. Fixed 60 cm dish
    g_dish = eta_a * (math.pi * D_dish / lam) ** 2
    g_dish_dbi = 10 * math.log10(g_dish)
    hpbw = 70.0 * lam / D_dish
    r_ff = 2.0 * (D_dish ** 2) / lam
    print(f"f={f_ghz:5.3f} GHz | dipole A_e={ae_dip_cm2:6.2f} cm^2 | 60cm Dish: G={g_dish_dbi:5.1f} dBi, HPBW={hpbw:4.1f} deg, R_FF={r_ff:5.2f} m")
PY
```

Notice how `dipole A_e` shrinks dramatically (`166 cm²` at `915 MHz` down to `4.1 cm²` at `5.8 GHz`), whereas the `60 cm` dish scales up in gain (`12.9 dBi -> 28.9 dBi`) while its beamwidth collapses (`38° -> 6°`) and its required test distance `R_FF` jumps (`2.2 m -> 13.9 m`)!

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 3.1 — Computing Directivity, Gain & `EIRP` from Datasheet Beamwidths
A `2.495 GHz` sector panel advertises azimuth HPBW `= 65°`, elevation HPBW `= 16°`, radiation efficiency $\eta_{\text{rad}} = 82\%$, and `VSWR = 1.5:1`.
1. Estimate Directivity $D$ (`dBi`), IEEE Gain $G$ (`dBi`), and Realized Gain $G_{\text{real}}$ (`dBi`).
2. If PlutoSky feeds it `+18 dBm` through a `1.5 dB` coax pigtail, what is `EIRP` in `dBm` and Watts?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Approximate Directivity from HPBWs:
   $$D \approx \frac{41{,}253}{65 \times 16} = 39.67 \implies 10\log_{10}(39.67) = \mathbf{15.98\ \text{dBi}}$$
   Include `82%` efficiency ($\eta_{\text{rad}} = 0.82 \leftrightarrow -0.86\ \text{dB}$):
   $$G = 15.98 - 0.86 = \mathbf{15.12\ \text{dBi}}$$
   At `VSWR = 1.5:1`, $|\Gamma| = (1.5-1)/(1.5+1) = 0.20 \implies \text{ML} = -10\log_{10}(1-0.2^2) = 0.18\ \text{dB}$:
   $$G_{\text{real}} = 15.12 - 0.18 = \mathbf{14.94\ \text{dBi}}$$
2. `EIRP`:
   $$\text{EIRP} = +18.0 - 1.5 + 14.94 = \mathbf{+31.44\ \text{dBm}} = 10^{(31.44-30)/10} = \mathbf{1.39\ \text{W}}$$

</details>

### Exercise 3.2 — Safe Far-Field Test Distance on a Bench
You want to verify the gain of an `18 dBi` `2.495 GHz` Yagi-Uda whose boom + reflector dimensions span $D = 0.75\ \text{m}$. Can you measure true far-field gain accurately across a `4 m` room? What is the minimum valid far-field distance?

<details>
<summary>Show Step-by-Step Solution</summary>

At `2.495 GHz`, $\lambda = 0.1202\ \text{m}$. Fraunhofer far-field boundary:
$$R_{\text{FF}} = \frac{2 D^2}{\lambda} = \frac{2 \times (0.75)^2}{0.1202} = \frac{1.125}{0.1202} = \mathbf{9.36\ \text{m}}$$
No—a `4 m` indoor room places the probe inside the Fresnel radiating near-field (`4 m < 9.36 m`), under-reading peak bore-sight gain and distorting sidelobes! Move outdoors to `>= 10 m` elevated clear space.

</details>

### Exercise 3.3 — Single-Polarized Dish vs Dual-Slant MIMO Sector
You want `ofdm_rx_mimo` (`RX1A` + `RX2A` `1x2 MRC`) at a `5 km` ground RX site, and have limited tower space for only ONE enclosure. Should you mount a single `24 dBi` vertical dish feeding a passive `50/50` coax splitter into `RX1A` + `RX2A`, or a single `2-port ±45° Dual-Slant MIMO` `16 dBi` sector? Why?

<details>
<summary>Show Step-by-Step Solution</summary>

Choose the **2-Port Dual-Slant `±45°` MIMO sector** for true diversity (or two separate dishes)!
- Feeding **one single-port dish** through a `50/50` splitter cuts power `-3.5 dB` per branch *and* makes `H_0[k]` and `H_1[k]` **100% identical (correlated)**—meaning if one multipath fade knocks out the dish, *both* `RX1A` and `RX2A` die together!
- A **dual-slant `±45°` antenna** gives two electromagnetically orthogonal (`uncorrelated`) ports (`20–30 dB` isolation) inside one housing *and* automatically sees `-3 dB` equal power from any vertical/horizontal TX without single-port fade correlation.

</details>

---

[<- Previous: Episode 2 (Transmission Lines)](episode-02-transmission-lines-and-matching.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 4 (Propagation & Multipath) ->](episode-04-propagation-fresnel-and-multipath.md)
