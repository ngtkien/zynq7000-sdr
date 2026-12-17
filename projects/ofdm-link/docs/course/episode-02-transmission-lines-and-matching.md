[<- Previous: Episode 1 (EM Fields)](episode-01-em-fields-and-waves.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 3 (Antennas & Reciprocity) ->](episode-03-antennas-radiation-and-selection.md)

# Episode 2: Transmission Lines, 50 Ω Coax, VSWR & Baluns — Guiding RF Without Reflections

---

## 1. Why Must We Know This? (What Breaks Without It)

Once RF leaves the AD9361 chip, it must travel across PCB traces, SMA connectors, coax pigtails, and maybe a `5 m` mast cable before reaching the antenna. Ignore transmission-line physics and four expensive failures hit you immediately:

1. **You fry or distort an external TX PA (`VSWR` voltage spikes):** A bad antenna (`S11 = -4 dB`) reflects `40%` of your power backward. Even though `60%` still exits, the backward wave adds **in phase** with the forward wave to multiply peak RF voltage at the PA output pin.
2. **You burn half your TX power in coax heat (`RG-316 / RG-58`):** A `10 m` `RG-58` cable looks innocent at `10 MHz`, yet at `2.495 GHz` it silently eats `8.5 dB` (`86%` of your power!) as cable heat before reaching the antenna.
3. **Touching your coax changes the signal (`missing Balun`):** Without a balanced-to-unbalanced transformer at a dipole feed, RF runs down the *outside* of the coax shield, turning your desk USB/Ethernet cable into part of the antenna and injecting Zynq PS/Ethernet switching spurs straight into `RX1A`.
4. **No `0 dB` loopback warning:** PlutoSky has onboard `PGA-102+` TX power amplifiers (`+15..+20 dBm`), while AD9361 RX inputs clip/damage above `+2.5 dBm` CW—always put `>= 20–60 dB` fixed `50 Ω` attenuators on conducted benches!

---

## 2. Physical Intuition First (No Jargon Wall)

In low-frequency electronics, if two points on a `5 cm` wire differ by `1 V`, they equalize almost instantaneously. Why? Because a `60 Hz` wave is `5,000 km` long!

At `2.495 GHz`, wavelength $\lambda_0 = 120\ \text{mm}$ (`~80 mm` inside FR-4/PTFE coax). Over just **`20 mm`** of wire, voltage flips from `+V` crest to `0` (`λ_g/4`)! So a trace longer than `λ_g / 10` (`~8 mm`!) does not have one voltage—it carries **traveling waves** $V^+(z)$ moving forward and $V^-(z)$ bouncing backward, just like water waves in a trough.

```mermaid
flowchart LR
    GEN["PlutoSky TX<br/>Z_s = 50 Ohm<br/>P_avail"] -->|"Forward Wave V+(z)<br/>Z0 = 50 Ohm Coax (Loss alpha)"| JUNC["Load Junction Z_L<br/>(Antenna or Pad)"]
    JUNC -->|"Delivered Power<br/>P_L = P_fwd * (1 - |Gamma|^2)"| RAD["Radiated / Absorbed"]
    JUNC -.->|"Reflected Wave V-(z)<br/>Gamma = (Z_L - Z0)/(Z_L + Z0)"| GEN
```

Think of $Z_0 = 50\ \Omega$ as the "density" of the pipe:
- If the pipe stays `50 Ω` all the way into a `50 Ω` antenna ($\Gamma = 0$), 100% of the wave glides smoothly out (`VSWR = 1.0:1`).
- If the end is open ($Z_L = \infty, \Gamma = +1$), shorted ($Z_L = 0, \Gamma = -1$), or mismatched ($Z_L \ne 50\ \Omega$), a fraction bounces backward, interfering with the forward wave to form stationary peaks (`V_max`) and valleys (`V_min`)—**Standing Waves**!

![Figure 2.1 — Coax Standing Waves, VSWR/Mismatch Conversion, and 2.495 GHz Feeder Loss](assets/ep02_vswr_standing_waves_matching.svg)

### Reading Figure 2.1 (Panel-by-Panel Walkthrough)
- **Panel A (Voltage Standing Envelope):** A matched `50 Ω` antenna gives a completely flat `1.0x` voltage line along the entire cable. A severe open/short doubles peak voltage (`2.0x`, `4x` crest power stress) every `λ_g / 2`!
- **Panel B (`|S11|` to VSWR / Mismatch Loss):** `|S11| >= 14 dB` (`VSWR <= 1.5:1`) keeps Mismatch Loss negligible at `<= 0.18 dB`; below **`9.54 dB` (`VSWR = 2.0:1`)**, reflected energy climbs rapidly.
- **Panel C (Coax Heat Loss at `2.495 GHz`):** Just `2.2 m` of thin `RG-316` pigtail wastes **`3 dB` (half your TX/RX power!)** before reaching the antenna—keep `RG-316` jumpers under `15 cm` and use `LMR-400` + masthead LNA/PA on tower runs.

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Characteristic Impedance ($Z_0$) & Velocity Factor ($\text{VF}$)

Modeling every short coax slice as series $L'$ (`H/m`) and shunt $C'$ (`F/m`), lossless wave speed and characteristic impedance are:
$$Z_0 = \sqrt{\frac{L'}{C'}} \approx \frac{60}{\sqrt{\varepsilon_r}}\ln\!\left(\frac{D_{\text{shield}}}{d_{\text{core}}}\right)\ [\Omega], \qquad \text{VF} = \frac{v_p}{c} = \frac{1}{\sqrt{\varepsilon_{\text{eff}}}}, \qquad \lambda_g = \text{VF}\cdot\lambda_0$$
- **Why `50 Ω` won RF engineering:** Inside air-filled coax, minimum attenuation happens around **`77 Ω`** (TV `75 Ω`), while peak voltage/power handling peaks around **`30 Ω`**. `50 Ω` is the geometric sweet spot ($\sqrt{30 \times 77} \approx 48\ \Omega$).

### 3.2 Reflection Coefficient (`Γ` / `S11`), `VSWR`, Return Loss & Mismatch Loss

$$\Gamma = S_{11} = \frac{Z_L - Z_0}{Z_L + Z_0}, \qquad \text{VSWR} = \frac{1 + |\Gamma|}{1 - |\Gamma|}, \qquad \text{RL}_{\text{dB}} = -20\log_{10}|\Gamma|, \qquad \text{ML}_{\text{dB}} = -10\log_{10}(1 - |\Gamma|^2)$$

| Return Loss (`\|S11\|`) | $\|\Gamma\|$ | VSWR | Power Reflected | Power Delivered | Mismatch Loss | Bench Assessment (`PlutoSky`) |
|---|---|---|---|---|---|---|
| **3.0 dB** | `0.708` | `5.85 : 1` | `50.1%` | `49.9%` | `3.02 dB` | Severe mismatch — unsafe for external PA |
| **6.0 dB** | `0.501` | `3.01 : 1` | `25.1%` | `74.9%` | `1.26 dB` | Poor — significant standing-wave stress |
| **9.54 dB** | `0.333` | **`2.00 : 1`** | `11.1%` | `88.9%` | `0.51 dB` | Classic **`2:1 VSWR` antenna bandwidth** limit |
| **14.0 dB** | `0.200` | **`1.50 : 1`** | `4.0%` | `96.0%` | `0.18 dB` | Good commercial antenna / filter match |
| **20.0 dB** | `0.100` | **`1.22 : 1`** | `1.0%` | `99.0%` | `0.04 dB` | Precision VNA calibration standard / match |

### 3.3 Quarter-Wave Impedance Transformer, Baluns & Real Coax Losses

A lossless segment of length $l$ (`β = 2π / λ_g`) transforms load $Z_L$ into:
$$Z_{\text{in}}(l) = Z_0\,\frac{Z_L + j Z_0\tan(\beta l)}{Z_0 + j Z_L\tan(\beta l)}$$
- **Quarter-Wave Transformer ($\beta l = \pi/2 \Rightarrow l = \lambda_g/4$):** $Z_{\text{in}} = \dfrac{Z_T^2}{Z_L}$. Thus a quarter-wave line of $Z_T = \sqrt{Z_0 Z_L}$ matches any real resistance $Z_L$ to $50\ \Omega$!
- **Coax Loss Reality Check at `2.495 GHz`:**
  - `RG-316` thin SMA pigtail: **`~1.4 dB/m`** (`15 cm` jumper = `0.21 dB` OK; `2 m` jumper = `2.8 dB` disaster!).
  - `RG-58`: **`~0.85 dB/m`** (avoid >1 m at `2.4 GHz`).
  - `LMR-400 / CFD-400`: **`~0.22 dB/m`** (`10 m` tower run still loses `2.2 dB` -> Episode 5 shows why the LNA goes *at the masthead*!).
- **Balun (`Bal`anced-to-`Un`balanced):** Coax shield carries return current on its *inner* surface, while a symmetric dipole carries equal $\pm I$ on both arms. Without a `1:1` choke/sleeve balun (`λ_g/4` shorted outer sleeve blocking shield current at `Z = ∞`), common-mode RF radiates off the cable shield!

> [!TIP]
> **Worked Numerical Walkthrough (`pluto_vna_sa.py` Bench Antenna Tuning):**
> Suppose `pluto_vna_sa.py --mode s11` reads $Z_L = 35 - j25\ \Omega$ on a trimmed antenna at `2.45 GHz`:
> 1. Compute complex reflection: $\Gamma = \frac{(35 - j25) - 50}{(35 - j25) + 50} = \frac{-15 - j25}{85 - j25} \implies |\Gamma| = \frac{\sqrt{15^2+25^2}}{\sqrt{85^2+25^2}} = \frac{29.15}{88.60} = \mathbf{0.329}$.
> 2. Read Return Loss & VSWR: $\text{RL} = -20\log_{10}(0.329) = \mathbf{9.66\ \text{dB}}$, $\text{VSWR} = \frac{1.329}{0.671} = \mathbf{1.98:1}$.
> 3. Since $X_A = -j25\ \Omega$ is capacitive, **lengthening the dipole elements slightly (`+2–3 mm`)** shifts $X_A \to 0\ \Omega$ and pulls `RL` cleanly past `15 dB`.

---

## 4. Where This Lives in Our Repo (Code & Instrument Map)

You have a full **1-Port `S11` VNA with 3-Term SOL Calibration & Smith Chart** built right into [`vna-sa/`](../../../vna-sa/README.md):
- SOL Möbius calibration solver (`E_d, E_s, E_r` -> $\Gamma, \text{RL}, \text{VSWR}, R+jX$), Touchstone `.s1p` exporter, and resonant antenna simulator: [`../../../vna-sa/pluto_vna_sa.py`](../../../vna-sa/pluto_vna_sa.py)
- Safety rule (`PGA-102+` PA vs `+2.5 dBm` RX1/RX2 ceiling): [`../../../vna-sa/README.md`](../../../vna-sa/README.md)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for PlutoSky `PGA-102+` TX PA power levels vs AD9361 `+2.5 dBm` RX limit.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

First, run our **built-in `S11` VNA simulator** in headless mode to see how calibrated `|S11|` Return Loss, `VSWR`, and impedance $Z_L = R + jX$ identify an antenna resonance (`RL >= 15 dB`, `VSWR < 1.5`) vs off-resonance reflection:

```bash
python3 projects/vna-sa/pluto_vna_sa.py --mode s11 --simulate --start-freq 2300e6 --stop-freq 2600e6 --points 31 --headless --sweeps 1
```

Next, simulate standing-wave reflection math across mismatches in Python:

```bash
python3 - <<'PY'
import cmath, math

z0 = 50.0
print("=== Mismatch Table for Various Load Impedances Z_L ===")
for label, zl in [("Ideal 50 Ohm", 50+0j), ("Dipole 73+j0", 73+0j), ("Detuned 25+j40", 25+40j), ("Bad Antenna 15-j60", 15-60j)]:
    gamma = (zl - z0) / (zl + z0)
    gmag = abs(gamma)
    vswr = (1 + gmag) / max(1 - gmag, 1e-9)
    rl_db = -20 * math.log10(max(gmag, 1e-12))
    ml_db = -10 * math.log10(max(1 - gmag**2, 1e-12))
    print(f"{label:20s} | |Gamma|={gmag:.3f} | RL={rl_db:5.2f} dB | VSWR={vswr:4.2f}:1 | ML={ml_db:4.2f} dB | Peak V_mult={1+gmag:.2f}x")

print("\n=== Quarter-Wave Transformer to Match 73 Ohm Dipole to 50 Ohm ===")
zt = math.sqrt(50.0 * 73.0)
print(f"Required Z_T = {zt:.2f} Ohm (length = lambda_g / 4)")
PY
```

*(Optional 1-board hardware lab: follow `projects/vna-sa/README.md` Section 3.3 with an external directional coupler + Short/Open/Load standards to sweep your own `2.45 GHz` antenna and inspect its real Smith Chart curve.)*

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 2.1 — Reading `VSWR`, Return Loss & Peak PA Stress
On your VNA you measure `S11 = -7.0 dB` (`Return Loss = 7.0 dB`) at `2.495 GHz` on a homemade dipole.
1. Compute $|\Gamma|$, `VSWR`, percentage of reflected power, and Mismatch Loss (`dB`).
2. Suppose you feed this antenna from a `+30 dBm` (`1 W`) PA (`V_fwd_peak = sqrt(2 * P * Z0)`). What is the **worst-case peak RF voltage** (`(1 + |Γ|) * V_fwd_peak`) hitting the PA transistor drain at a standing-wave crest?

<details>
<summary>Show Step-by-Step Solution</summary>

1. From $\text{RL}_{\text{dB}} = -20\log_{10}|\Gamma| = 7.0\ \text{dB}$:
   $$|\Gamma| = 10^{-7/20} = \mathbf{0.4467}$$
   $$\text{VSWR} = \frac{1 + 0.4467}{1 - 0.4467} = \mathbf{2.61 : 1}$$
   Reflected power fraction: $|\Gamma|^2 = (0.4467)^2 = \mathbf{19.95\%}$ (`~20%` comes back!).  
   Mismatch Loss:
   $$\text{ML} = -10\log_{10}(1 - 0.1995) = \mathbf{0.97\ \text{dB}}$$
2. Forward peak voltage for `1 W` on `50 Ω`: $V_{\text{fwd,pk}} = \sqrt{2 \times 1\ \text{W} \times 50\ \Omega} = 10.0\ \text{V}$.  
   Worst-case peak voltage at standing-wave crest:
   $$V_{\max} = (1 + |\Gamma|) \times 10.0\ \text{V} = 1.4467 \times 10.0 = \mathbf{14.47\ \text{V}}$$
   (Over twice the peak power stress compared to a `50 Ω` load—that is why external PAs overheat or blow under poor VSWR!)

</details>

### Exercise 2.2 — Matching a `100 Ω` Patch Feed with a Microstrip `λ_g / 4` Line
A microstrip patch antenna input measures $Z_L = 100 + j0\ \Omega$ at `2.495 GHz` on a Rogers `RO4003C` PCB (`ε_eff ≈ 2.9`).
1. What characteristic impedance $Z_T$ should a quarter-wave matching trace have to transform `100 Ω -> 50 Ω`?
2. How long (in millimeters) must that `Z_T` trace be?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Quarter-wave transformer impedance:
   $$Z_T = \sqrt{Z_0 Z_L} = \sqrt{50 \times 100} = \mathbf{70.71\ \Omega}$$
2. Free-space wavelength at `2.495 GHz`: $\lambda_0 = 2.99792\times 10^8 / 2.495\times 10^9 = 120.16\ \text{mm}$.  
   Guided wavelength on Rogers (`ε_eff = 2.9`, $\text{VF} = 1/\sqrt{2.9} = 0.5872$):
   $$\lambda_g = 0.5872 \times 120.16\ \text{mm} = 70.56\ \text{mm}$$
   Quarter-wave trace length:
   $$l = \frac{\lambda_g}{4} = \mathbf{17.64\ \text{mm}}$$

</details>

### Exercise 2.3 — Choosing Coax for a `6 m` Rooftop Mast
You mount a `2.495 GHz` RX antenna on a `6 m` mast above your PlutoSky desk. Compare total feeder cable insertion loss (`α * 6 m`) between `RG-58` (`0.85 dB/m`) and `LMR-400` (`0.22 dB/m`) *without* a masthead LNA. How much extra SNR (`dB`) does switching to `LMR-400` save immediately?

<details>
<summary>Show Step-by-Step Solution</summary>

- `6 m` of `RG-58`: $6 \times 0.85\ \text{dB/m} = \mathbf{5.10\ \text{dB}}$ lost before AD9361!
- `6 m` of `LMR-400`: $6 \times 0.22\ \text{dB/m} = \mathbf{1.32\ \text{dB}}$ lost.
- Switching cable saves **$5.10 - 1.32 = \mathbf{+3.78\ \text{dB}}$ direct RX SNR** (more than doubling received signal power without touching TX power or antennas!). Even better, putting an external LNA *at the masthead* drops the `1.32 dB` cable's NF penalty close to `0 dB` (Episode 5).

</details>

---

[<- Previous: Episode 1 (EM Fields)](episode-01-em-fields-and-waves.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 3 (Antennas & Reciprocity) ->](episode-03-antennas-radiation-and-selection.md)
