# Episode 1: Electromagnetic Fields & Waves — How RF Energy Escapes a Wire

`Start of Course` | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 2 (Transmission Lines & VSWR) ->](episode-02-transmission-lines-and-matching.md)

---

## 1. Why Must We Know This? (What Breaks Without It)

Before touching FFT bins, QAM constellations, or Vivado Verilog, every PlutoSky `ofdm-link` engineer runs into three very real physical failures:

1. **Wrong antenna size or wrong band expectation:** You cannot see wireless energy with your eyes. If you grab a random Wi-Fi rubber duck (`2.45 GHz`, `30 mm` quarter-wave) and try to run a `433 MHz` or `915 MHz` link, `90+%` of your RF power never leaves the wire.
2. **Mystery fade when someone tilts a handheld / drone antenna:** Two vertically polarized antennas (`0°` offset) deliver full signal; rotate one horizontal (`90°`) in clear line-of-sight and your RSSI drops by `15–25 dB`, instantly collapsing 64-QAM or breaking the video link.
3. **Why corroded SMA connectors and solder flux kill 2.495 GHz links:** At DC, a `0.1 mm` layer of surface oxidation barely matters; at `2.495 GHz`, copper **skin depth is `1.32 um` (`0.0013 mm`)**, so all RF current flows exclusively through that outer microscopic skin.

Understanding how $\mathbf{E}$ and $\mathbf{H}$ detach from metal, how much power crosses empty air, and how polarization aligns solves all three from first principles.

---

## 2. Physical Intuition First (No Jargon Wall)

Hold a wire connected to a DC battery: electrons drift steadily at constant speed ($\partial I/\partial t = 0$). A steady compass needle near the wire deflects—there is a static magnetic field—but **no energy escapes** into the room. Turn the battery off and the field collapses right back into the wire.

Now shake those electrons back and forth `2.495 billion times per second` (`2.495 GHz`):

```mermaid
flowchart LR
    AC["Time-Varying Current J_s(t)<br/>2.495 GHz AC on Antenna"] -->|"Ampere-Maxwell Law:<br/>dE/dt creates curling H"| H["Magnetic Field H(t)"]
    H -->|"Faraday's Law:<br/>-dB/dt creates curling E"| E["Electric Field E(t)"]
    E -->|"Displacement Current j*w*eps*E<br/>in Air/Vacuum (sigma = 0)"| H2["Next Magnetic Loop H(t)"]
    H2 -->|"Self-sustaining TEM Wave<br/>Propagates at c (~3e8 m/s)"| SPACE["Far-Field Energy Escapes<br/>Impedance eta0 = 377 Ohm"]
```

Why doesn't the field need copper wire in the air? Because Maxwell added **displacement current** ($\partial \mathbf{D}/\partial t = j\omega\varepsilon \mathbf{E}$) to Ampère's Law: even in pure vacuum ($\sigma = 0$, zero electrons), a changing electric field creates a curling magnetic field, which by Faraday's Law creates a new changing electric field right ahead of it. They leapfrog outward at speed $c$.

Two key physical pictures to keep in your head:
1. **Free space looks like a `377 Ω` resistor (`η₀`):** Just as a cable has a voltage-to-current ratio (`50 Ω`), an electromagnetic wave in air has a fixed ratio between electric field `E` (`V/m`) and magnetic field `H` (`A/m`): $E/H \approx 377\ \Omega$. An antenna's job is to smoothly convert `50 Ω` guided cable power into `377 Ω` free-space waves.
2. **Polarization is the shaking axis of `E`:** If a TX dipole shakes electrons vertically (`E` goes up/down), an RX dipole sitting horizontally (`E` perpendicular) sees zero net voltage push along its wire—even 1 meter away with full line-of-sight!

![Figure 1.1 — TEM Wave Orthogonality, Copper Skin Depth, and Polarization Loss](assets/ep01_em_wave_skin_polarization.svg)

### Reading Figure 1.1 (Panel-by-Panel Walkthrough)
- **Panel A (TEM Wave Orthogonality):** Notice how the vertical electric field $E_x$ (blue) and horizontal magnetic field $H_y$ (orange) crest at the exact same $z$ coordinates while remaining `90°` perpendicular to each other and to propagation $+\hat{\mathbf{k}}$. One full wave period equals $\lambda_0 = 120.2\ \text{mm}$ at `2.495 GHz`.
- **Panel B (Copper Skin Depth):** Current collapses exponentially into copper ($e^{-x/\delta_s}$). At `2.495 GHz`, **`63.2%` of total RF current crowds inside the top `1.32 um`**—so cheap adapters with `< 1 um` gold flash over lossy nickel push RF current straight into resistive nickel (yellow band).
- **Panel C (Polarization Loss Factor):** Linear-to-linear links collapse sharply past `45°` tilt (`-6.0 dB` at `60°`, `-21.2 dB` null at `85°`), whereas receiving a rolling linear TX with a circular (`RHCP`) ground antenna holds a flat **`-3.01 dB`** at every bank angle.

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Maxwell's Equations in Phasor Form ($e^{+j\omega t}$, Linear Isotropic Media)

| Law | Time-Domain Form | Phasor Form ($\partial/\partial t \leftrightarrow j\omega$) | What It Means for Our Radio |
|---|---|---|---|
| **Faraday** | $\nabla \times \mathbf{E} = -\dfrac{\partial \mathbf{B}}{\partial t}$ | $\nabla \times \mathbf{E} = -j\omega\mu\mathbf{H}$ | Changing magnetic wave induces RX voltage across terminals |
| **Ampère–Maxwell** | $\nabla \times \mathbf{H} = \mathbf{J}_c + \dfrac{\partial \mathbf{D}}{\partial t}$ | $\nabla \times \mathbf{H} = (\sigma + j\omega\varepsilon)\mathbf{E} + \mathbf{J}_s$ | TX current $\mathbf{J}_s$ + air **displacement current** $j\omega\varepsilon\mathbf{E}$ launch the wave |
| **Gauss (E)** | $\nabla \cdot \mathbf{D} = \rho_v$ | $\nabla \cdot (\varepsilon\mathbf{E}) = \rho_v$ | Electric charge piled at antenna tips creates capacitive end-fields |
| **Gauss (B)** | $\nabla \cdot \mathbf{B} = 0$ | $\nabla \cdot (\mu\mathbf{H}) = 0$ | Magnetic flux lines always form closed loops |

In lossy dielectrics (FR-4 PCB, coax PTFE, wet concrete, foliage), total current splits into conduction/heat loss vs wave displacement via the **Loss Tangent**:
$$\tan\delta = \frac{\sigma + \omega\varepsilon''}{\omega\varepsilon'}$$
Dry air has $\tan\delta \approx 0$; coax PTFE has $\tan\delta \approx 0.0002$; wet trees at `2.45 GHz` have large $\tan\delta$, turning RF energy directly into heat.

### 3.2 Wavelength, Intrinsic Impedance & Copper Skin Depth

In a medium with permittivity $\varepsilon_r$ and speed $c = 2.99792 \times 10^8\ \text{m/s}$:
$$\lambda = \frac{c}{f\sqrt{\varepsilon_r}}, \qquad \eta_0 = \sqrt{\frac{\mu_0}{\varepsilon_0}} \approx 376.73\ \Omega, \qquad \delta_s = \sqrt{\frac{1}{\pi f \mu_0 \sigma_{\text{Cu}}}}$$

| Band / Demo in `ofdm-link` | Frequency $f$ | Free-Space $\lambda_0$ | Half-Wave ($\lambda_0/2$) | Quarter-Wave ($\lambda_0/4$) | Copper Skin Depth $\delta_s$ |
|---|---|---|---|---|---|
| **433 MHz ISM** | `433.92 MHz` | `690.9 mm` | `345.5 mm` | `172.7 mm` | `3.18 um` |
| **915 MHz ISM** | `915.0 MHz` | `327.6 mm` | `163.8 mm` | `81.9 mm` | `2.19 um` |
| **2.45 GHz QPSK (`qpsk-live-video`)** | `2.450 GHz` | `122.4 mm` | `61.2 mm` | `30.6 mm` | `1.34 um` |
| **2.495 GHz OFDM (`ofdm-lr-video`)** | `2.495 GHz` | `120.2 mm` | `60.1 mm` | `30.0 mm` | `1.32 um` |
| **5.8 GHz Backhaul** | `5.800 GHz` | `51.7 mm` | `25.8 mm` | `12.9 mm` | `0.87 um` |

### 3.3 Poynting Vector (Real vs Reactive Energy) & Polarization Loss Factor (`PLF`)

The **Complex Poynting Vector** separates escaping real power from stored reactive near-field energy:
$$\mathbf{S} = \frac{1}{2}\left(\mathbf{E} \times \mathbf{H}^*\right) \quad [\text{W/m}^2]$$
- $\operatorname{Re}\{\mathbf{S}\} = \frac{|\mathbf{E}_{\text{rms}}|^2}{\eta_0}\hat{\mathbf{r}}$ is active **power flux** traveling to infinity. At distance $r$ from a TX with EIRP $P_t G_t$, $W = \frac{P_t G_t}{4\pi r^2}$ and $E_{\text{rms}} = \frac{\sqrt{30\,P_t G_t}}{r}\ [\text{V/m}]$.
- $\operatorname{Im}\{\mathbf{S}\}$ is oscillating energy bound right next to the antenna (why touching an antenna shifts its resonance).

If the incoming wave has unit polarization $\hat{\boldsymbol{\rho}}_w$ and RX antenna has $\hat{\boldsymbol{\rho}}_a$, captured power multiplies by the **Polarization Loss Factor**:
$$\text{PLF} = |\hat{\boldsymbol{\rho}}_w \cdot \hat{\boldsymbol{\rho}}_a|^2$$
- **Linear-to-Linear tilted by $\psi$:** $\text{PLF} = \cos^2\psi$ (`0° -> 0 dB`, `45° -> -3.01 dB`, `90° -> cross-pol null ~ -20 dB`).
- **Linear-to-Circular (`RHCP` or `LHCP`):** $\text{PLF} = 0.5$ (**`-3.01 dB` fixed**, independent of roll angle $\psi$).
- **Circular Multipath Rejection:** Every specular wall/ground reflection flips handedness (`RHCP -> LHCP`), so a matching `RHCP` RX antenna naturally rejects single-bounce echoes!

> [!TIP]
> **Worked Numerical Walkthrough (`2.495 GHz` PCB Microstrip vs Antenna):**
> 1. Convert frequency to free-space wavelength: $\lambda_0 = \frac{2.99792\times 10^8}{2.495\times 10^9} = 0.12016\ \text{m} = 120.2\ \text{mm}$.
> 2. Quarter-wave monopole height on a rover roof: $L_{\lambda/4} = 120.2 / 4 \approx \mathbf{30.0\ \text{mm}}$.
> 3. Skin depth on bare copper PCB trace: $\delta_s = \frac{1}{\sqrt{\pi \cdot 2.495\times 10^9 \cdot 4\pi\times 10^{-7} \cdot 5.8\times 10^7}} = \mathbf{1.32\ \mu\text{m}}$ (so standard `1 oz = 35 um` PCB copper is `26x` thicker than $\delta_s$—surface cleanliness matters far more than copper thickness!).

---

## 4. Where This Lives in Our Repo (Code & Config Map)

- Frequency defaults (`2.45 GHz` QPSK, `2.495 GHz` OFDM, `70 MHz - 6 GHz` AD9361 span):
  - [`../../rf-demos/qpsk-live-video/TX/video_tx.py`](../../rf-demos/qpsk-live-video/TX/video_tx.py) & [`../../rf-demos/qpsk-live-video/RX/video_rx.py`](../../rf-demos/qpsk-live-video/RX/video_rx.py)
  - [`../../rf-demos/ofdm-ota/ofdm_long_range_video.py`](../../rf-demos/ofdm-ota/ofdm_long_range_video.py)
- Standalone `2.45 GHz / 433 MHz` spectrum inspection (`--mode sa`): [`../../../vna-sa/pluto_vna_sa.py`](../../../vna-sa/pluto_vna_sa.py)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for how TX/RX RF carrier tuning (`SPI0` `lo_freq`) connects directly to the board front-end.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

Run this offline Python lab to verify wavelength, copper skin depth, free-space field strength $E_{\text{rms}}$ at `1 km`, and polarization tilt loss from `0°` to `90°`:

```bash
python3 - <<'PY'
import math

c = 2.99792458e8
mu0 = 4e-7 * math.pi
sigma_cu = 5.8e7

print("=== 1. PlutoSky Band Physics ===")
for f_mhz in (433.92, 915.0, 2450.0, 2495.0, 5800.0):
    f = f_mhz * 1e6
    lam = c / f
    delta_um = math.sqrt(1.0 / (math.pi * f * mu0 * sigma_cu)) * 1e6
    print(f"{f_mhz:7.2f} MHz | lambda = {lam*1000:6.1f} mm | dipole(0.48*lam) = {0.48*lam*1000:5.1f} mm | skin_depth = {delta_um:.2f} um")

print("\n=== 2. Linear Polarization Tilt Loss ===")
for deg in (0, 15, 30, 45, 60, 75, 85):
    plf = math.cos(math.radians(deg)) ** 2
    print(f"Tilt {deg:2d} deg -> PLF = {plf:6.3f} ({10*math.log10(plf):+6.2f} dB)")

print("\n=== 3. E_rms at 1 km for 100 mW + 14 dBi (EIRP = 2.51 W) ===")
eirp_w = 0.1 * (10 ** (14 / 10))
r = 1000.0
e_rms = math.sqrt(30.0 * eirp_w) / r
print(f"E_rms = {e_rms*1000:.2f} mV/m | W_av = {eirp_w/(4*math.pi*r*r)*1e6:.4f} uW/m^2")
PY
```

**Optional Live Hardware Check (`1` PlutoSky board):** Run Spectrum Analyzer mode (`pluto_vna_sa.py --mode sa --center-freq 2450e6 --span 2e6`) while transmitting a `2.45 GHz` beacon on board `.201`, then rotate one rubber-duck dipole slowly from vertical (`0°`) to horizontal (`90°`) and watch peak `dBm` drop by `15–22 dB`.

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 1.1 — Sizing a Balanced Half-Wave Dipole & Coax Pigtail
You want to hand-build a resonant dipole at **`915.0 MHz`** fed by PTFE coax (`ε_r = 2.1`, velocity factor $\text{VF} = 1/\sqrt{\varepsilon_r} \approx 0.69$).
1. Using the practical shortening factor `0.48 * λ₀` (to cancel `+j42.5 Ω` self-reactance), what is the **total physical length** of the two dipole arms combined?
2. You need a quarter-wave sleeve choke (Episode 2 balun) along the PTFE-insulated inner section. How long is $\lambda_g/4$ inside `ε_r = 2.1` dielectric?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Free-space wavelength at `915.0 MHz`:
   $$\lambda_0 = \frac{2.99792 \times 10^8}{915.0 \times 10^6} = 0.32764\ \text{m} = 327.6\ \text{mm}$$
   Resonant half-wave dipole total length:
   $$L_{\text{dipole}} \approx 0.48\,\lambda_0 = 0.48 \times 327.64\ \text{mm} = \mathbf{157.3\ \text{mm}}\quad (\approx 78.6\ \text{mm per arm})$$
2. Guided wavelength inside PTFE ($\text{VF} = 1/\sqrt{2.1} = 0.690$):
   $$\lambda_g = \text{VF} \cdot \lambda_0 = 0.690 \times 327.64\ \text{mm} = 226.1\ \text{mm}$$
   Quarter-wave sleeve length:
   $$\frac{\lambda_g}{4} = \frac{226.1}{4} = \mathbf{56.5\ \text{mm}}$$

</details>

### Exercise 1.2 — UAV Bank Angle Polarization Tradeoff (`Linear` vs `Circular`)
A fixed-wing drone flies with a `2.495 GHz` TX antenna that can bank up to **`60°`** relative to the ground station. Compare link fade caused by polarization rotation when the ground station uses:
1. A vertically polarized **linear patch** (`PLF = cos²(60°)`) vs.
2. An **RHCP helical** antenna receiving the drone's linear TX (`PLF = 0.5`).
What happens if the drone rolls all the way to **`85°`**?

<details>
<summary>Show Step-by-Step Solution</summary>

1. **Linear-to-Linear at `60°` bank:**
   $$\text{PLF}_{\text{lin}} = \cos^2(60^\circ) = 0.5^2 = 0.25 \implies 10\log_{10}(0.25) = \mathbf{-6.02\ \text{dB loss}}$$
2. **Linear-to-Circular (RHCP ground RX):**
   $$\text{PLF}_{\text{CP}} = 0.5 \implies 10\log_{10}(0.5) = \mathbf{-3.01\ \text{dB constant loss}}$$
3. **At extreme `85°` bank:**
   - Linear-to-Linear collapses to $\cos^2(85^\circ) = 0.00760$ (**`-21.2 dB` link dropout!**).
   - Linear-to-Circular remains locked at **`-3.01 dB`** regardless of roll angle—saving `+18.2 dB` of margin during steep turns!

</details>

### Exercise 1.3 — Skin Depth & Plating Thickness at `2.495 GHz`
An inexpensive SMA adapter has `1 um` (`1e-6 m`) of gold flash over resistive nickel (`σ_Ni ≈ 1.45e7 S/m`, roughly $4\times$ worse than copper and slightly magnetic, reducing $\delta_s$ further). Given pure copper $\delta_s = 1.32\ \mu\text{m}$ at `2.495 GHz`, why does RF current attenuate faster than DC in `1 um` thin-plated adapters?

<details>
<summary>Show Step-by-Step Solution</summary>

RF current density decays into metal as $J(x) = J_0 e^{-x/\delta_s}$.
- One skin depth ($\delta_s$) contains only $1 - e^{-1} = 63.2\%$ of the current; `~95%` requires $3\delta_s \approx 4\ \mu\text{m}$.
- If outer plating is only `1 um` (`< 1 δ_s`), **`~37–47%` of the GHz current penetrates into the high-resistivity/lossy nickel barrier beneath**, creating extra $I^2 R$ insertion loss (`0.1–0.4 dB` per cheap adapter) that never shows up on a DC multimeter!

</details>

---

`Start of Course` | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 2 (Transmission Lines & VSWR) ->](episode-02-transmission-lines-and-matching.md)
