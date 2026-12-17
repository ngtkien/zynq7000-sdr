[<- Previous: Episode 3 (Antennas & Reciprocity)](episode-03-antennas-radiation-and-selection.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 5 (AD9361 Zero-IF & DFE) ->](episode-05-ad9361-zero-if-and-rf-frontend.md)

# Episode 4: Wireless Propagation — Friis Path Loss, Fresnel Zones, Ground Bounce & Multipath

---

## 1. Why Must We Know This? (What Breaks Without It)

An antenna link can measure `100%` healthy inside a `5 m` room and yet die completely at `800 m` outdoors—because outdoor air is NOT an empty void:

1. **"Wait, I can see the other antenna with binoculars, why did RSSI drop `-12 dB`?"** Visible light has $\lambda \approx 0.5\ \mu\text{m}$ (`Fresnel zone = 2 cm`), whereas `2.495 GHz` RF needs an invisible **`10–40 m` wide rugby-ball clearance tunnel (`60% of 1st Fresnel zone`)**! A rooftop edge or tree touching that ellipsoid steals `6–15 dB` by diffraction.
2. **Ground-bounce `1/d^4` cliff:** Move a low ground tripod past the **Two-Ray breakpoint ($d_c = 4 h_t h_r / \lambda$)** and signal stops falling as `1/d²` (`6 dB` per doubling) and crashes at **`1/d⁴` (`12 dB` per doubling)**!
3. **Frequency-selective deep notches across your spectrum:** Delayed reflections arriving a fraction of a microsecond late interfere destructively on half your band while adding constructively on the other half—crushing un-equalized single-carrier waveforms!

---

## 2. Physical Intuition First (No Jargon Wall)

Imagine shouting across a calm lake to a friend on the opposite pier:

1. **Spreading loss (`Friis FSPL`):** Your voice spreads uniformly over an expanding sphere of area $4\pi d^2$. Every time you double the distance, that sphere has $4\times$ larger surface area—meaning `-6.02 dB` weaker flux at the receiver.
2. **The rugby-ball tunnel (`Fresnel Zone`):** Radio waves travel across all paths inside an elongated ellipsoid between TX and RX. Paths inside the **1st Fresnel zone ($r_1$)** arrive within half a wavelength (`< 180°` phase shift), reinforcing the direct wave. Obstacles poking into the bottom half block constructive energy and bounce `180°` out-of-phase waves straight into the RX.
3. **Echoes (`Multipath`) vs Bandwidth:** If a mountain echo returns `0.5 us` late, a slow `100 kbps` signal (`10 us` pulse) barely notices (`5%` overlap); a fast `5 MSPS` signal (`0.2 us` sample) suffers smashed overlapping pulses (**Inter-Symbol Interference, ISI**) and narrow frequency notches every $1 / 0.5\ \mu\text{s} = 2\ \text{MHz}$!

```mermaid
flowchart LR
    TX["TX Mast Height h_t"] -->|"Direct LOS Ray (d)"| RX["RX Mast Height h_r"]
    TX -->|"1st Fresnel Boundary<br/>r1 = 8.66 * sqrt(d_km / f_GHz)"| OBS["60% Rule: Keep >= 0.6*r1 + Earth Bulge<br/>Clear of Roofs / Trees / Ground"]
    TX -.->|"Ground / Building Echo (d + delta_L)<br/>Phase Inversion ~ 180 deg"| RX
    OBS --> RX
```

![Figure 4.1 — Fresnel Zone Ellipsoid, Two-Ray Ground Reflection, and Selective Fading](assets/ep04_fresnel_tworay_multipath.svg)

### Reading Figure 4.1 (Panel-by-Panel Walkthrough)
- **Panel A (`5 km` Fresnel Clearance):** Even on `14 m` masts with flat clear optical sight, the `915 MHz` `0.6 r₁` boundary dips to just `1.9 m` above the `4/3` Earth curvature bulge—any `3 m` rooftop or tree line at midpoint clips `915 MHz` harder than `2.495 GHz` (`6.7 m` spare clearance).
- **Panel B (`Two-Ray` Ground Nulls & `1/d^4` Cliff):** At `h = 1.5 m` tripod height, destructive ground bounces create violent `15–25 dB` dropout nulls before plunging along a steep **`40 dB/decade`** slope past `d_c = 75 m`. Raising masts to `6 m` pushes `d_c` out to `1.2 km`, saving **`24 dB`** of path loss at `5 km`!
- **Panel C (Selective Notches vs Flat OFDM Subcarrier):** A single `0.8 us` building reflection carves **`-18 dB` notches** across `±2.5 MHz` (`1.25 MHz` spacing). Wideband QPSK smears badly, whereas one `78.125 kHz` `5 MSPS` OFDM subcarrier (green strip) looks nearly flat.

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Friis Transmission Equation & Free-Space Path Loss (`FSPL`)

Combining power flux $W = \frac{P_t G_t}{4\pi d^2}$ with Episode 3's effective capture area $A_e = \frac{\lambda^2}{4\pi} G_r$:
$$P_r = P_t\,G_t\,G_r\left(\frac{\lambda}{4\pi d}\right)^2 \implies \text{FSPL}_{\text{dB}} = 20\log_{10}(d_{\text{km}}) + 20\log_{10}(f_{\text{MHz}}) + 32.44$$

| Distance $d$ | FSPL @ `915 MHz` | FSPL @ `2.495 GHz` | FSPL @ `5.8 GHz` | Delta (`2.495G` vs `915M`) |
|---|---|---|---|---|
| **100 m** (`0.1 km`) | `71.67 dB` | `80.38 dB` | `87.71 dB` | `-8.71 dB` (`915 MHz` better) |
| **1.0 km** | `91.67 dB` | `100.38 dB` | `107.71 dB` | `-8.71 dB` |
| **5.0 km** | `105.65 dB` | `114.36 dB` | `121.69 dB` | `-8.71 dB` |
| **15.0 km** | `115.19 dB` | `123.90 dB` | `131.23 dB` | `-8.71 dB` |

### 3.2 First Fresnel Radius ($r_1$), `60%` Rule & `4/3` Earth Curvature Bulge

At distance $d_1$ from TX and $d_2 = d - d_1$ from RX, the $n$-th Fresnel radius (extra path $\Delta L = n\lambda/2$) and standard atmospheric `k = 4/3` Earth bulge ($R_{\text{eff}} \approx 8{,}500\ \text{km}$) at midpoint ($d_1 = d_2 = d/2$) are:
$$r_1 = \frac{1}{2}\sqrt{\lambda d} = 8.656\sqrt{\frac{d_{\text{km}}}{f_{\text{GHz}}}}\ [\text{m}], \qquad h_{\text{bulge,mid}} \approx \frac{d_{\text{km}}^2}{68}\ [\text{m}]$$

| Link Distance | Earth Bulge ($d/2$) | $r_1$ @ `2.495 GHz` | Min Mast ($0.6\,r_1 + \text{bulge}$) | $r_1$ @ `915 MHz` | Min Mast ($0.6\,r_1 + \text{bulge}$) |
|---|---|---|---|---|---|
| **1.0 km** | `0.015 m` | `5.48 m` | **`3.3 m`** | `9.05 m` | **`5.4 m`** |
| **5.0 km** | `0.37 m` | `12.25 m` | **`7.7 m`** | `20.2 m` | **`12.5 m`** |
| **15.0 km** | `3.31 m` | `21.22 m` | **`16.0 m`** | `35.0 m` | **`24.3 m`** |

**Field Tradeoff:** `915 MHz` wins `+8.71 dB` in FSPL, *but* its Fresnel tunnel is `1.65x` wider (`24.3 m` vs `16.0 m` mast height over flat ground at `15 km`)!

> [!TIP]
> **Worked Numerical Walkthrough (`2.5 km` Suburban `2.495 GHz` Check):**
> 1. Friis FSPL: $\text{FSPL} = 20\log_{10}(2.5) + 20\log_{10}(2495) + 32.44 = 7.96 + 67.94 + 32.44 = \mathbf{108.34\ \text{dB}}$.
> 2. Midpoint 1st Fresnel radius: $r_1 = 8.656\sqrt{2.5 / 2.495} \approx \mathbf{8.66\ \text{m}}$.
> 3. Required `60%` clearance + Earth bulge: $0.6(8.66) + 2.5^2/68 = 5.20 + 0.09 = \mathbf{5.29\ \text{m}}$. Keep roofs at least `5.3 m` below the straight line between antennas!

### 3.3 Two-Ray Breakpoint, Fading, Doppler (`T_c`) & Delay Spread (`B_c`)

- **Two-Ray Breakpoint:** $d_c = \dfrac{4\,h_t\,h_r}{\lambda}$. When $d > d_c$, direct and ground-reflected rays approach `180°` cancellation, flipping decay from $1/d^2$ (`20 dB/dec`) to **$P_r \approx P_t G_t G_r \dfrac{h_t^2 h_r^2}{d^4}$ (`40 dB/dec`)**! Raising both masts $2\times$ adds $+12\ \text{dB}$!
- **Rician (`K`-factor) vs Rayleigh Fading:** Elevated LOS (`K = P_LOS / P_scatter >= 6–15 dB`) vs obstructed NLOS (`K -> 0`, deep `20–35 dB` destructive nulls).
- **Doppler & Coherence Time:** $f_d = (v/c) f_c$, $T_c \approx 0.423 / f_d$. (A vehicle at `20 m/s` at `2.495 GHz` gives $f_d = 166\ \text{Hz}$, $T_c = 2.5\ \text{ms}$!)
- **Delay Spread & Coherence Bandwidth:** Excess echo delay $\tau_{\text{rms}}$ sets $B_c \approx \frac{1}{5\tau_{\text{rms}}}$. When signal bandwidth $B > B_c$, $|H(f)|$ has deep notches (`frequency-selective fading`).

---

## 4. Where This Lives in Our Repo (Code & Docs Map)

- Antenna mast & link calculation benchmarks: [`../../reports/rf-demos/long-range-video-1km.md`](../../reports/rf-demos/long-range-video-1km.md)
- End-to-end Octave multipath + AWGN + CFO simulation (`sim/octave/`): [`../../sim/octave/README.md`](../../sim/octave/README.md)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for how `2.5 MSPS` / `5 MSPS` sample-rate choices translate into LVDS `l_clk` and FPGA Cyclic Prefix budgets.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

Run this Python simulation to watch **(A)** Two-Ray `1/d⁴` roll-off when antennas sit at `1.5 m` vs `6 m`, and **(B)** a `2`-echo multipath channel carving deep `20 dB` notches directly across a `5 MHz` OFDM passband:

```bash
python3 - <<'PY'
import math, numpy as np

lam = 2.99792458e8 / 2.495e9
print("=== 1. Two-Ray Received Power Drop: Mast Height 1.5 m vs 6.0 m ===")
for h in (1.5, 6.0):
    dc = 4 * h * h / lam
    losses = []
    for d in (200.0, 1000.0, 5000.0):
        # Exact coherent sum of direct (r1) and grazing ground-reflected (-1, r2) rays
        r1 = d
        r2 = math.hypot(d, 2 * h)
        g_two = abs((1.0 / r1) - np.exp(-1j * 2 * math.pi * (r2 - r1) / lam) / r2) ** 2
        path_db = -10 * math.log10((lam / (4 * math.pi)) ** 2 * g_two)
        losses.append(f"{d:4.0f}m: {path_db:5.1f} dB")
    print(f"Mast h={h:3.1f}m (d_c={dc:6.1f}m) -> " + " | ".join(losses))

print("\n=== 2. Frequency-Selective Multipath Channel |H(f)| across +/-2.5 MHz ===")
# Echo 2 arrives 0.8 us later with 0.85 amplitude -> notch spacing = 1 / 0.8us = 1.25 MHz!
freqs = np.linspace(-2.5e6, 2.5e6, 21)
tau = 0.8e-6
H = 1.0 + 0.85 * np.exp(-1j * 2 * np.pi * freqs * tau)
for f, hval in zip(freqs, H):
    mag_db = 20 * math.log10(max(abs(hval), 1e-6))
    bar = "#" * max(1, int((mag_db + 20) / 1.2))
    print(f"{f/1e6:+5.2f} MHz | {mag_db:+6.2f} dB | {bar}")
PY
```

Notice the `~16 dB` notch repeating every `1.25 MHz` (`1 / 0.8 us`) right inside our `5 MHz` OFDM band! Episode 6 & Episode 7 will show exactly how Cyclic Prefix + `1x2 MRC` defeat those notches.

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 4.1 — Comparing Mast Heights at `1.5 km` (`2.495 GHz`)
Suppose you run a `1.5 km` (`2.495 GHz`, `λ = 0.1202 m`) link across flat paved ground on tripods (`h_t = h_r = 1.2 m`) vs rooftop masts (`h_t = h_r = 5.0 m`).
1. Compute the Two-Ray breakpoint $d_c = \frac{4 h_t h_r}{\lambda}$ for both setups.
2. Why does the `1.2 m` tripod setup suffer badly beyond `500 m`, whereas `5.0 m` preserves clean Fresnel + near-Friis decay?

<details>
<summary>Show Step-by-Step Solution</summary>

1. At `h_t = h_r = 1.2 m`:
   $$d_c = \frac{4 \times 1.2 \times 1.2}{0.1202} = \mathbf{47.9\ \text{m}}$$
   At `h_t = h_r = 5.0 m`:
   $$d_c = \frac{4 \times 5.0 \times 5.0}{0.1202} = \mathbf{831.9\ \text{m}}$$
   Wait also check `60%` Fresnel clearance at midpoint (`1.5 km`): $0.6 r_1 = 0.6 \times 8.656\sqrt{1.5 / 2.495} = \mathbf{4.03\ \text{m}}$.
2. With `1.2 m` tripods, you enter the brutal `1/d⁴` region after just `48 m` **and** slice through `70%` of the 1st Fresnel zone (`1.2 m < 4.03 m`), adding `> 12–20 dB` extra path + diffraction loss at `1.5 km`. Raising masts to `5.0 m` clears `0.6 r_1` (`5.0 m > 4.03 m`) and keeps most of the link in `1/d²`!

</details>

### Exercise 4.2 — Will a `3.2 us` Multipath Echo Cause Notches Inside a `2.495 GHz` `5 MSPS` OFDM Channel?
An urban building reflects an echo traveling `960 m` farther than the direct path ($\Delta \tau = 960 / c = 3.2\ \mu\text{s}$).
1. Compute the approximate **Coherence Bandwidth** $B_c \approx \frac{1}{5\tau_{\text{rms}}}$ (taking $\tau_{\text{rms}} \approx 1.2\ \mu\text{s}$).
2. Compare $B_c$ to our `5 MSPS` OFDM signal bandwidth (`4.2 MHz`) and our narrowband `802.11a` subcarrier spacing (`78.125 kHz`). Why does an *entire* channel fail under single-carrier QPSK while individual OFDM *subcarriers* stay flat?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Coherence bandwidth:
   $$B_c \approx \frac{1}{5 \times 1.2\ \mu\text{s}} = \mathbf{166.7\ \text{kHz}}$$
2. Because `4.2 MHz >> 166.7 kHz`, the whole wideband signal sees deep frequency-selective notches (`~10–25` notches across `4.2 MHz`), severely distorting single-carrier pulses (`qpsk-live-video`).  
   However, each `5 MSPS` **OFDM subcarrier** is only **`78.125 kHz` wide** (`< 166.7 kHz`), so every individual subcarrier sees a clean, flat complex gain $H[k]$ easily corrected by a single multiplication (plus `K=7` Viterbi borrows clean neighboring subcarriers across notched ones!).

</details>

### Exercise 4.3 — Doppler Limit on High-Speed Motion (`2.495 GHz`)
Your RX sits in a car moving toward the TX at `108 km/h` (`30 m/s`) on a `2.495 GHz` link.
1. Calculate maximum Doppler shift $f_d$ and channel Coherence Time $T_c \approx 0.423 / f_d$.
2. Compare $T_c$ against one `ofdm-lr-video` `5 MSPS` packet (`~1,200 B` @ `3 Mbps` $\approx 3.2\ \text{ms}$): should you keep packets shorter or longer if driving even faster?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Maximum Doppler shift:
   $$f_d = \frac{v}{c}\,f_c = \frac{30}{2.99792\times 10^8}\times 2.495\times 10^9 = \mathbf{249.7\ \text{Hz}}$$
   Coherence time:
   $$T_c \approx \frac{0.423}{249.7\ \text{Hz}} = \mathbf{1.69\ \text{ms}}$$
2. Notice `3.2 ms > 1.69 ms`! If channel phase changes more than `15–20°` over `3.2 ms` without pilot tracking, static LTF channel estimates go stale mid-packet! That is why **Episode 6** tracks `±7, ±21` **pilots on every single 16 us OFDM symbol**—and why `188 B` MPEG-TS slices (`< 1 ms` air time when packed tightly) stay robust under motion.

</details>

---

[<- Previous: Episode 3 (Antennas & Reciprocity)](episode-03-antennas-radiation-and-selection.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 5 (AD9361 Zero-IF & DFE) ->](episode-05-ad9361-zero-if-and-rf-frontend.md)
