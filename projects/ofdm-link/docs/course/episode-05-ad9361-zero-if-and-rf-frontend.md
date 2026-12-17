[<- Previous: Episode 4 (Propagation & Multipath)](episode-04-propagation-fresnel-and-multipath.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 6 (OFDM, CP, Sync, CFO & SFO) ->](episode-06-ofdm-phy-sync-cfo-and-sfo.md)

# Episode 5: Inside the AD9361 Zero-IF Transceiver — Why I/Q Exists, LNA Noise Figure & Polar CFR

---

## 1. Why Must We Know This? (What Breaks Without It)

Now the electromagnetic wave enters the `SMA` jack of PlutoSky's Analog Devices `AD9361` RF transceiver. Four critical engineering questions determine whether your digital demodulator ever sees clean QAM constellations:

1. **Why do we carry TWO wires (`I` and `Q`) everywhere?** Why not sample one fast wire? Because a single real voltage cannot tell $+1\ \text{MHz}$ above carrier apart from $-1\ \text{MHz}$ below carrier—folding the upper half of our asymmetric `802.11a` OFDM spectrum directly onto the lower half!
2. **Where do you mount an external LNA?** Putting an external `1.2 dB NF` LNA *on your desk* after `10 m` of coax wastes `+2.2 dB` of noise figure compared to mounting that exact same LNA *up at the antenna* before the cable!
3. **Why does Zero-IF cause a center DC spike & mirror ghosts?** Mixing straight to `0 Hz` introduces LO DC leak (landing right on subcarrier $k=0$) and $I/Q$ gain/phase imbalance (leaking subcarrier $+k$ weakly onto $-k$).
4. **Why does TX OFDM clip and destroy ACPR even at `0 dBm` average power?** 52 subcarriers align occasionally to create **`10–12 dB` PAPR** crests that slam an external PA into saturation unless our FPGA shaves peaks cleanly using **Polar CORDIC CFR** (`dfe_tx_cfr_ramp.v`)!

---

## 2. Physical Intuition First (No Jargon Wall)

1. **Think of `I + jQ` as a spinning wheel (`phasor`), not just one shadow:**
   Watch a bicycle reflector from only the side (one real signal $\cos(\omega t)$): you see it move left-right, left-right—you have **zero idea whether the wheel is spinning clockwise ($-\omega$) or counterclockwise ($+\omega$)**! Watch *two* shadows `90°` apart ($I = \cos\omega t$ and $Q = \sin\omega t$), and spin direction ($+f$ vs $-f$) becomes unambiguous!
2. **Cascaded Noise Figure = Chain of whispering voices:**
   Whatever noise leaks into the **very first component** gets amplified by every stage downstream. Attenuating the signal by `3 dB` in coax *before* the first amplifier shrinks signal while leaving thermal floor unchanged (`-3 dB` SNR forever); amplifying by `20 dB` *before* the coax lifts the signal high above any cable or ADC noise later!
3. **Cartesian vs Polar Clipping:**
   Suppose an OFDM peak sample sits at $z = (0.95, 0.95)$ (`45°` angle) and must fit inside radius `1.0`. Chopping $I$ and $Q$ independently into a square box keeps phase wrong (`45°` rotates whenever one axis hits a wall first). Scaling the radial vector length (`Polar CFR`) keeps the phase **100% exact** while cutting peak amplitude!

```mermaid
flowchart LR
    ANT["RX1A / RX2A Antenna"] --> LNA_EXT["Optional Masthead LNA<br/>NF=1.2 dB, G=20 dB"]
    LNA_EXT -->|"Coax Loss L_c"| AD_LNA["AD9361 LNA + Mixer<br/>LO = fc (Zero-IF)"]
    AD_LNA --> ADC["Analog LPF -> 12b ADC<br/>Target -12..-18 dBFS RMS"]
    ADC --> DC["dfe_dc_blocker<br/>(Removes Zero-IF DC Spike)"]
    DC --> IQ["dfe_iq_comp<br/>(2x2 IRR >= +80 dB)"]
    IQ --> PHY["to OFDM Sync / FFT<br/>(Episode 6)"]
```

![Figure 5.1 — AD9361 Zero-IF Baseband Artifacts, LNA Placement, and Polar CORDIC CFR](assets/ep05_zeroif_nf_cfr_iq.svg)

### Reading Figure 5.1 (Panel-by-Panel Walkthrough)
- **Panel A (Asymmetric `I+jQ` Zero-IF Artifacts):** Notice how the `-26..-1` subcarriers carry stronger power than `+1..+26`—requiring complex `I+jQ` so `-f` and `+f` do not overlap. In hardware, LO self-mixing drops a large spike right at `0 Hz` (`dfe_dc_blocker`), while uncalibrated `5% / 4°` I/Q skew echoes `-14` onto `+14` (`dfe_iq_comp` pushes image rejection past `+80 dB`).
- **Panel B (Masthead LNA vs Desk LNA):** Placing `2.2 dB` coax loss *before* the LNA permanently locks in `-3.44 dB` SNR degradation; putting that exact same LNA *at the antenna masthead* flattens cumulative loss to **`-1.29 dB`**, buying **`+2.15 dB` free SNR**.
- **Panel C (Polar CFR vs Cartesian Clipping):** Cutting peaks to a square box rotates vector angles near corners (`6.6%` EVM distortion), whereas our circular `dfe_tx_cfr_ramp` Polar CORDIC scaler (`|z| <= T_clip`) keeps exact phase (`2.0%` EVM!).

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Quadrature Up/Down-Conversion (`I` and `Q`)

- **TX Upconversion:** $s_{\text{RF}}(t) = I(t)\cos(2\pi f_c t) - Q(t)\sin(2\pi f_c t) = \operatorname{Re}\!\left\{(I(t)+jQ(t))\,e^{+j 2\pi f_c t}\right\}$.
- **RX Downconversion:** Mixing $s_{\text{RF}}(t)$ with $\cos(2\pi f_c t)$ and $-\sin(2\pi f_c t)$ + low-pass filtering recovers complex baseband $I(t)+jQ(t)$ spanning $[-B/2, +B/2]$ with **zero image frequency problem** (unlike superheterodynes).

### 3.2 Thermal Noise Floor & Friis Cascaded Noise Figure

At $T_0 = 290\ \text{K}$, thermal noise density is $k_B T_0 = -174\ \text{dBm/Hz}$:
$$P_{\text{noise,dBm}} = -174 + 10\log_{10}(B_{\text{Hz}}) + \text{NF}_{\text{total}}$$
- `5 MSPS` OFDM (`B ≈ 4.2 MHz`, $\text{NF} = 3.5\ \text{dB}$): $P_n \approx -174 + 66.2 + 3.5 = \mathbf{-104.3\ \text{dBm}}$.
- `2.5 MSPS` OFDM (`B ≈ 2.1 MHz`, $\text{NF} = 3.5\ \text{dB}$): $P_n \approx -174 + 63.2 + 3.5 = \mathbf{-107.3\ \text{dBm}}$.

For cascaded stages in linear power ratios ($F_i = 10^{\text{NF}_i/10}$, $G_i = 10^{\text{Gain}_i/10}$, passive loss $L = 10^{L_{\text{dB}}/10}$ has $F=L, G=1/L$):
$$F_{\text{total}} = F_1 + \frac{F_2 - 1}{G_1} + \frac{F_3 - 1}{G_1 G_2} + \cdots$$

### 3.3 12-bit ADC Headroom, Zero-IF Artifacts & FPGA `dfe_rf` Fixes

- **12-bit ADC range:** Signed integers `[-2048, +2047]` (`SQNR ≈ 74 dB` full-scale sine). Because raw 64-FFT OFDM has `10–12 dB` PAPR, target **burst RMS at `-12..-18 dBFS`** so peaks never hit `2047` clipping.
- **Polar CORDIC CFR (`dfe_tx_cfr_ramp.v`):**
  $$z_{\text{out}} = z_{\text{in}}\cdot\min\!\left(1,\ \frac{T_{\text{clip}}}{|z_{\text{in}}|}\right)$$
  Configured with threshold `0x00004800`, shaving OFDM PAPR down to `~5.5–7.5 dB` while preserving exact constellation angle!
- **`dfe_dc_blocker.v` & `dfe_iq_comp.v`:** Track out Zero-IF LO leakage (`CTRL[2]` / `rx1_dc_en`) and apply calibrated `Q2.14` `2x2` phase/gain correction delivering **`+80 dB` Image Rejection Ratio (`IRR`)** (`calibrate-rx-iq.py`).

> [!TIP]
> **Worked Numerical Walkthrough (`12-bit ADC` vs `Polar CFR` Check):**
> Suppose `5 MSPS` raw TX OFDM has average RMS `0.25` (unit normalized) and peak crest `0.95` (`11.6 dB` PAPR).
> 1. Setting Polar CORDIC threshold `T_clip = 0.58` cuts peak-to-RMS ratio down to $20\log_{10}(0.58 / 0.25) = \mathbf{7.31\ \text{dB}}$, letting your external linear PA run `+4.3 dB` hotter average power without saturating!
> 2. At RX AD9361, aiming `rx_gain` for burst RMS `-15 dBFS` leaves **`15.0 dB` headroom** below `±2047` full scale, ensuring zero ADC flat-top clipping even during `10 dB` bursts.

---

## 4. Where This Lives in Our Repo (Code & RTL Map)

- FPGA DFE RTL blocks (`dfe_rf` & reused inside `ofdm_trx_siso` / `ofdm_rx_mimo`):
  - DC offset blocker: [`../../../fpga-platform/rtl/user_slot/dfe_dc_blocker.v`](../../../fpga-platform/rtl/user_slot/dfe_dc_blocker.v)
  - 2x2 I/Q imbalance compensator: [`../../../fpga-platform/rtl/user_slot/dfe_iq_comp.v`](../../../fpga-platform/rtl/user_slot/dfe_iq_comp.v)
  - Polar CORDIC TX Crest-Factor Reduction: [`../../../fpga-platform/rtl/user_slot/dfe_tx_cfr_ramp.v`](../../../fpga-platform/rtl/user_slot/dfe_tx_cfr_ramp.v)
- Automated closed-loop PlutoSky RX I/Q calibrator: [`../../../fpga-platform/tests/hw/calibrate-rx-iq.py`](../../../fpga-platform/tests/hw/calibrate-rx-iq.py)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for the exact `0x43C00000` CSR bitfields controlling `dfe_dc_blocker`, `dfe_iq_comp`, and `dfe_tx_cfr_ramp`, plus the 12-bit RX vs `[15:4]` TX alignment trap.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

Run this Python experiment to compare **(A)** Cartesian vs Polar CFR phase distortion on 16-QAM/QPSK OFDM peaks, and **(B)** what a `5%` I/Q gain + `4°` phase imbalance does to `+f` vs `-f` subcarriers before compensation:

```bash
python3 - <<'PY'
import numpy as np

rng = np.random.default_rng(7)
# Generate random 52-subcarrier 16-QAM OFDM burst (high PAPR!)
N = 64
bins = np.zeros((200, N), dtype=np.complex128)
pts = np.array([-3,-1,1,3]) / np.sqrt(10.0)
data_idx = [k for k in range(-26, 27) if k != 0]
q = (rng.choice(pts, (200, len(data_idx))) + 1j * rng.choice(pts, (200, len(data_idx))))
bins[:, np.array(data_idx) % N] = q
tx = np.fft.ifft(bins, axis=1) * np.sqrt(N)
rms = np.sqrt(np.mean(np.abs(tx)**2))
papr_raw = 10 * np.log10(np.max(np.abs(tx)**2) / (rms**2))

# Clip at 2.2 * rms (~6.85 dB) using Cartesian box vs Polar CFR
clip = 2.2 * rms
tx_cart = np.clip(tx.real, -clip/np.sqrt(2), clip/np.sqrt(2)) + 1j * np.clip(tx.imag, -clip/np.sqrt(2), clip/np.sqrt(2))
mag = np.maximum(np.abs(tx), 1e-12)
tx_polar = tx * np.minimum(1.0, clip / mag)

def evm_pct(rx_td):
    Y = np.fft.fft(rx_td, axis=1)[:, np.array(data_idx) % N] / np.sqrt(N)
    # Remove bulk gain compression
    scale = np.vdot(q, Y) / np.vdot(q, q)
    err = Y / scale - q
    return 100.0 * np.sqrt(np.mean(np.abs(err)**2))

print(f"Raw OFDM PAPR      = {papr_raw:.2f} dB")
print(f"Cartesian Box Clip : in-band EVM = {evm_pct(tx_cart):.2f}%")
print(f"Polar CORDIC CFR   : in-band EVM = {evm_pct(tx_polar):.2f}% (phase preserved!)")

# I/Q imbalance image mirror check: g=1.05 (+5% gain error), phi=4 deg phase skew
z = np.exp(1j * 2 * np.pi * 10 * np.arange(N) / N)  # pure +k tone
g, phi = 1.05, np.deg2rad(4.0)
z_iq = z.real + 1j * (g * (z.imag * np.cos(phi) + z.real * np.sin(phi)))
S = np.fft.fft(z_iq)
irr_db = 20 * np.log10(abs(S[10]) / abs(S[N - 10]))
print(f"Uncompensated 5% / 4deg IQ skew -> Mirror Image Leakage IRR = {irr_db:.2f} dB")
PY
```

Notice `IRR ≈ +28 dB` uncompensated (which turns a quiet `-k` subcarrier into noisy garbage during 64-QAM!)—explaining why `dfe_iq_comp` calibration pushes `IRR > +80 dB`.

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 5.1 — Masthead LNA vs Desk LNA (`Friis Cascaded NF`)
You have a `10 m` `LMR-400` cable (`L_c = 2.2 dB`), an external LNA (`Gain = 20 dB`, `NF = 1.2 dB`), and PlutoSky AD9361 RX (`NF = 3.5 dB`).
Compute total system Noise Figure `NF_total` (`dB`) in two wiring orders:
- **Setup A (Wrong):** `Antenna -> 10 m Coax (2.2 dB loss) -> LNA on desk (20 dB, 1.2 dB) -> AD9361 (3.5 dB)`
- **Setup B (Right):** `Antenna -> Masthead LNA (20 dB, 1.2 dB) -> 10 m Coax (2.2 dB loss) -> AD9361 (3.5 dB)`

<details>
<summary>Show Step-by-Step Solution</summary>

Convert dB to linear ratios:
- Coax (`2.2 dB` loss): $F_c = L_c = 10^{0.22} = 1.6596$, $G_c = 1/L_c = 0.6026$.
- LNA (`20 dB` gain, `1.2 dB` NF): $G_{\text{LNA}} = 100$, $F_{\text{LNA}} = 10^{0.12} = 1.3183$.
- AD9361 (`3.5 dB` NF): $F_{\text{RX}} = 10^{0.35} = 2.2387$.

**Setup A (Coax FIRST):**
$$F_A = 1.6596 + \frac{1.3183 - 1}{0.6026} + \frac{2.2387 - 1}{0.6026 \times 100} = 1.6596 + 0.5282 + 0.0206 = 2.2084$$
$$\text{NF}_A = 10\log_{10}(2.2084) = \mathbf{3.44\ \text{dB}}$$

**Setup B (Masthead LNA FIRST):**
$$F_B = 1.3183 + \frac{1.6596 - 1}{100} + \frac{2.2387 - 1}{100 \times 0.6026} = 1.3183 + 0.0066 + 0.0206 = 1.3455$$
$$\text{NF}_B = 10\log_{10}(1.3455) = \mathbf{1.29\ \text{dB}}$$
Moving that exact same LNA up to the antenna instantly recovers **`+2.15 dB` SNR** (`1.64x` power improvement)!

</details>

### Exercise 5.2 — Choosing Safe 12-bit ADC Target Level (`dBFS`)
An AD9361 RX channel operates with `5 MSPS` OFDM whose Polar-CFR-limited TX still retains `7.5 dB` PAPR after multipath peaks (`~9 dB` occasional crest factor). Full scale `±2047` corresponds to `0 dBFS`.
If you turn RX gain up too high so average burst RMS hits `-6.0 dBFS`, what happens during peak crests, and what happens to `C1 (Raw I/Q)` in the GUI?

<details>
<summary>Show Step-by-Step Solution</summary>

At `-6.0 dBFS` RMS with `9 dB` peaks:
$$\text{Peak Level} = -6.0 + 9.0 = \mathbf{+3.0\ \text{dBFS}}$$
Any crest above `0 dBFS` saturates the signed 12-bit ADC hard at `+2047 / -2048` (`clip_pct0 > 0`)!
In `C1 (Raw I/Q)`, the normally round Gaussian-like cloud flattens violently against **vertical and horizontal square box walls**, injecting broadband distortion across all 52 subcarriers (`EVM` shoots up and spectral shoulders rise). Keep RMS around **`-15 dBFS`** (`~15 dB` headroom above `-15` handles `12 dB` peaks effortlessly!).

</details>

### Exercise 5.3 — Why Does `qpsk-live-video` Work Only With Asymmetric Spectra Around DC?
Our `ofdm-link` IEEE 802.11a TX puts `26` subcarriers on `[+1..+26]` (`+2.03 MHz` at `5 MSPS`) and a *completely different* `26` subcarriers on `[-26..-1]`, leaving DC subcarrier `0` blank. What happens if you unplug or short the `Q` DAC wire inside AD9361 so only `I(t)` is transmitted?

<details>
<summary>Show Step-by-Step Solution</summary>

Sending a purely real baseband signal $I(t) = \operatorname{Re}\{z(t)\}$ produces Hermitian conjugate symmetry in frequency: $S(-f) = S^*(+f)$.
Thus subcarrier $+k$ (`e.g. +7`) and its complex conjugate mirror from $-k$ (`-7`) **collapse right on top of each other**! Every positive and negative subcarrier corrupts its mirror partner at `0 dB` (`IRR = 0 dB`), making all 48 data subcarriers 100% undecodable. Complex `I + jQ` quadrature is non-negotiable for OFDM.

</details>

---

[<- Previous: Episode 4 (Propagation & Multipath)](episode-04-propagation-fresnel-and-multipath.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 6 (OFDM, CP, Sync, CFO & SFO) ->](episode-06-ofdm-phy-sync-cfo-and-sfo.md)
