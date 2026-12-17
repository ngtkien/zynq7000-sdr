[<- Previous: Episode 5 (AD9361 Zero-IF & DFE)](episode-05-ad9361-zero-if-and-rf-frontend.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 7 (2R2T MIMO & Whitened MRC) ->](episode-07-mimo-diversity-mrc-and-alamouti.md)

# Episode 6: Demystifying OFDM — IFFT/FFT Subcarriers, Cyclic Prefix, Packet Sync, CFO & SFO

---

## 1. Why Must We Know This? (What Breaks Without It)

Now complex `I/Q` samples stream out of AD9361 into our `xc7z020` FPGA (`ofdm_phy` v4.2 / `ofdm_trx_siso` / `ofdm_rx_mimo`). Even if thermal SNR is `+30 dB`, **zero packets will decode** unless five orthogonal DSP mechanisms lock in sequence:

1. **Multipath without Cyclic Prefix (`CP`):** Echoes smear one symbol into the next (**ISI**) and twist subcarriers into messy coupled matrix equations instead of 52 clean independent channels.
2. **Wrong packet trigger (`STF` plateau vs `LTF` twin peaks):** Plain energy or `STF` autocorrelation fluctuates smoothly across a broad flat plateau—off by `3–5` samples wrecks FFT symbol boundaries (`ICI`). We need `LTF` **twin correlation peaks exactly `64` samples apart**!
3. **Crystal Carrier Frequency Offset (`CFO`):** Two PlutoSky XOs differ by up to `±20 ppm` (`±100 kHz` at `2.495 GHz`!). Left un-derotated, constellations spin rapidly like pinwheels (`2π Δf t`) and subcarriers spill energy into neighbors (**ICI**).
4. **ADC Sample Clock Drift (`SFO`):** Even after locking `fc` perfectly, `±40–100 ppm` clock drift between TX DAC and RX ADC creates a linear phase tilt across subcarriers (`θ_k ∝ k * m`) and eventually walks the 64-FFT window right off the symbol!

---

## 2. Physical Intuition First (No Jargon Wall)

1. **Why OFDM + Cyclic Prefix turns messy echoes into `1-tap` math:**
   Instead of blasting one `5 Mbps` river of pulses that smear together in multipath, OFDM splits data across **48 slow orthogonal tones** (`+ 4 pilots`), each carrying a sliver of data in parallel. Before sending each `64`-sample symbol, the TX **copies the last `16` samples to the front (`Cyclic Prefix`)**.
   Why? When an echo arrives `<= 16` samples late, it only finishes decaying inside that throwaway guard prefix—and inside the `64`-sample FFT window, the delayed echo wraps cleanly around (`circular convolution`), turning time-domain echoes into simple **1 complex multiply per subcarrier** ($Y[k] = H[k] X[k]$)!
2. **Clock Rate Scaling (`20 MSPS` -> `5 MSPS` -> `2.5 MSPS`):**
   Keep our exact same `64-FFT + 16-CP` IEEE 802.11a RTL logic, but slow AD9361's sample clock $4\times$ or $8\times$:
   - Every filter shrinks $4\times\text{–}8\times$ (**`+6.02 dB / +9.03 dB` noise reduction!**).
   - Every CP sample stretches from `50 ns` to `200 / 400 ns` (`T_CP = 0.8 us -> 3.2 us / 6.4 us`), multiplying echo tolerance from `240 m` up to **`1.92 km`**!

```mermaid
flowchart LR
    RXIQ["ADC I/Q<br/>2.5 / 5 / 20 MSPS"] --> STF["1. STF Lag-16 AutoCorr<br/>+ Coarse CORDIC CFO"]
    STF --> LTF["2. Dual LTF Matched Filter<br/>(Twin Peaks 64 apart)<br/>+ Fine CORDIC CFO"]
    LTF --> CP["3. CP Strip (16+/-1 Slip)<br/>& 64-pt Streaming FFT"]
    CP --> EQ["4. LS Channel Est H[k]<br/>+ Pilot (+/-7, +/-21) CPE<br/>+ Type-II PI SFO Loop"]
    EQ --> DEMAP["Soft-LLR QAM Demapper<br/>-> Viterbi (Ep 8)"]
```

![Figure 6.1 — OFDM Subcarrier Orthogonality, Dual-LTF Sync, and SFO Constellation Recovery](assets/ep06_ofdm_cp_sync_cfo_sfo.svg)

### Reading Figure 6.1 (Panel-by-Panel Walkthrough)
- **Panel A (Orthogonal `sinc` Subcarriers):** Subcarriers overlap heavily in frequency, yet spacing $\Delta f = F_s / 64 = 1 / T_{\text{FFT}}$ guarantees every neighbor `sinc` crosses **exact zero (`0.0`)** at every other carrier's center—giving zero Inter-Carrier Interference (`ICI`) as long as `CFO` is corrected!
- **Panel B (Why Dual-LTF Beats `STF` Plateau):** Notice how `STF` lag-16 autocorrelation stays near a flat plateau across samples `40..150`—useless for pinpoint FFT windowing. Cross-correlating the known `LTF` sequence produces **two razor-sharp peaks separated by exactly `64` samples (`T1` & `T2`)**, locking `ofdm_frame_gate` to 1-sample precision.
- **Panels C & D (`16-QAM` Ring Collapse vs Clean Recovery):** Without LTF equalization and pilot SFO phase-slope correction (Panel C), multipath twists amplitudes while SFO spins outer subcarriers into rings; enabling `ofdm_chan_eq` (`LS EQ` + `±7/±21` pilots, Panel D) snaps every `16-QAM` cluster cleanly back into place.

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Narrowband Sample-Rate Scaling Table (`ofdm_phy` v4.2 / `ofdm_rx_mimo`)

| Sample Rate $F_s$ | Sensitivity Gain (vs 20M) | Subcarrier $\Delta f = F_s/64$ | FFT Symbol $T_{\text{FFT}}$ | CP Guard $T_{\text{CP}} = 16/F_s$ | Max Echo Path $\Delta L = c\cdot T_{\text{CP}}$ | `QPSK 1/2` Net PHY |
|---|---|---|---|---|---|---|
| **`20.0 MSPS`** (`802.11a` std) | `0.00 dB` | `312.5 kHz` | `3.2 us` | `0.8 us` | `239.8 m` | `12.0 Mbps` |
| **`5.0 MSPS`** (`1 km` default) | **`+6.02 dB`** | `78.125 kHz` | `12.8 us` | **`3.2 us`** | **`959.3 m`** | **`3.0 Mbps`** |
| **`2.5 MSPS`** (`5-15 km` LR) | **`+9.03 dB`** | `39.0625 kHz` | `25.6 us` | **`6.4 us`** | **`1,918.7 m`** | **`1.5 Mbps`** |

### 3.2 How the 4 RTL Sync & Tracking Loops Lock

1. **Coarse Packet Detect & Coarse CFO (`ofdm_stf_sync.v`):** `STF` repeats `10` identical `16`-sample pulses. Delayed autocorrelation:
   $$P[n] = \sum_{m=0}^{L-1} r[n+m]\,r^*[n+m-16], \qquad \widehat{\Delta f}_{\text{coarse}} = \frac{F_s}{2\pi \cdot 16}\,\arg(P[n])$$
   Detects up to `±F_s / 32` (`±156 kHz` at `5 MSPS`, easily covering `±20 ppm` XOs!).
2. **Exact Boundary & Fine CFO (`ofdm_lts_corr.v`):** `LTF` sends `[GI2 (32), T1 (64), T2 (64)]`. Cross-correlating against the known `LTF` sequence produces two sharp impulse peaks **exactly `64` samples apart** (`ofdm_frame_gate.v`), locking FFT window timing to **1-sample accuracy** while $\arg(T_2 \cdot T_1^*)$ measures residual fine CFO across `64` samples (`4x` lower noise variance!).
3. **Least-Squares Channel Estimation & Equalization (`ofdm_chan_eq.v`):** Because transmitted `LTF` frequency tones $X_{\text{LTF}}[k] \in \{+1, -1\}$ are known:
   $$\hat{H}[k] = \frac{Y_{T1}[k] + Y_{T2}[k]}{2\,X_{\text{LTF}}[k]}, \qquad \hat{X}_m[k] = \frac{Y_m[k]}{\hat{H}[k]}$$
4. **Pilot CPE (`±7, ±21`) & Type-II PI SFO Loop (`ofdm_chan_eq.v`):** Four pilots (`k ∈ {-21, -7, +7, +21}`) let every symbol track both average phase rotation **Common Phase Error (`CPE`)** and linear subcarrier tilt **SFO phase slope $\theta_m[k] \propto k \cdot m \cdot \delta_{\text{ppm}}$**, updating a Type-II PI accumulator (`0x88 OFDM_SFO_STATUS`) that dynamically slips CP extraction by `16 ± 1` samples on long packets (`±40..±100 ppm` Stage-4 hardware signoff passed `93–100%`!).

> [!TIP]
> **Worked Numerical Walkthrough (`5.0 MSPS` vs `20 MSPS` Sync & Echo Math):**
> Switch PlutoSky from `20 MSPS` to `5 MSPS` (`F_s / 4`) at `fc = 2.495 GHz`:
> 1. Subcarrier spacing tightens from `312.5 kHz` to $\Delta f = 5\times 10^6 / 64 = \mathbf{78.125\ \text{kHz}}$.
> 2. Cyclic Prefix grows $4\times$: $T_{\text{CP}} = 16 / (5\times 10^6) = \mathbf{3.2\ \mu\text{s}}$, absorbing multipath path detours up to $c \cdot T_{\text{CP}} = \mathbf{959\ \text{m}}$ with zero ISI.
> 3. Thermal noise bandwidth shrinks $4\times$, immediately improving receiver sensitivity by $10\log_{10}(4) = \mathbf{+6.02\ \text{dB}}$.

---

## 4. Where This Lives in Our Repo (Octave + Python + FPGA RTL)

- FPGA `ofdm_phy` RTL modules:
  - Coarse sync & CORDIC: [`../../../fpga-platform/rtl/ofdm_phy/ofdm_stf_sync.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_stf_sync.v), [`../../../fpga-platform/rtl/ofdm_phy/ofdm_cordic20.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_cordic20.v)
  - Exact LTF boundary gate & 64-FFT: [`../../../fpga-platform/rtl/ofdm_phy/ofdm_lts_corr.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_lts_corr.v), [`../../../fpga-platform/rtl/ofdm_phy/ofdm_frame_gate.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_frame_gate.v), [`../../../fpga-platform/rtl/ofdm_phy/ofdm_fft_sdf.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_fft_sdf.v)
  - Channel EQ + Type-II PI SFO loop: [`../../../fpga-platform/rtl/ofdm_phy/ofdm_chan_eq.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_chan_eq.v)
- Golden Octave & independent Python validation chains: [`../../sim/octave/README.md`](../../sim/octave/README.md), [`../../sim/refdec/validate_frames.py`](../../sim/refdec/validate_frames.py)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for why `ofdm_async_fifo` bridges the `l_clk` sync front-end (`10..250 MHz`) into the `FCLK0 = 100 MHz` decoder clock domain.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

First run the golden Python reference decoder across all 7 real openofdm captures (`6..48 Mbps`):

```bash
./projects/ofdm-link/ofdm-link refdec
```

Now run this zero-hardware Python lab to watch **16-QAM OFDM fail without CP or CFO/SFO tracking, then snap cleanly back into tight constellation dots when CP + 1-tap LS EQ + SFO derotation are turned on**:

```bash
python3 - <<'PY'
import numpy as np

rng = np.random.default_rng(11)
N, N_cp, n_syms = 64, 16, 40
active = np.array([k for k in range(-26, 27) if k != 0])
bins_idx = active % N
pts = np.array([-3, -1, 1, 3]) / np.sqrt(10.0)
X_ltf = rng.choice([-1.0, 1.0], size=len(active))
X_data = rng.choice(pts, (n_syms, len(active))) + 1j * rng.choice(pts, (n_syms, len(active)))

def build_stream(cp_len):
    syms = [X_ltf] + list(X_data)
    out = []
    for s in syms:
        fd = np.zeros(N, dtype=np.complex128)
        fd[bins_idx] = s
        td = np.fft.ifft(fd) * np.sqrt(N)
        out.append(np.concatenate([td[N - cp_len:], td]))
    return np.concatenate(out)

# Multipath echo at +8 samples (<=16 CP) + 12 deg/symbol linear SFO slope across subcarriers
h = np.array([1.0, 0, 0, 0, 0, 0, 0, 0, 0.55 * np.exp(-0.7j)])

def run_rx(cp_len, use_eq=True, use_sfo=True):
    tx = build_stream(cp_len)
    rx = np.convolve(tx, h)[:len(tx)]
    step = N + cp_len
    Y_ltf = np.fft.fft(rx[cp_len:step])[bins_idx] / np.sqrt(N)
    H_hat = Y_ltf / X_ltf
    errs = []
    for m in range(1, n_syms + 1):
        sym_td = rx[m * step + cp_len : (m + 1) * step]
        # Inject realistic sample clock slip phase slope theta_k = k * m * slope
        Y = np.fft.fft(sym_td)[bins_idx] / np.sqrt(N)
        Y *= np.exp(1j * 0.0028 * active * m)
        if use_eq:
            Y = Y / H_hat
        if use_sfo:
            # Pilot-estimated linear phase slope compensation
            p_mask = np.isin(active, [-21, -7, 7, 21])
            ph_err = np.unwrap(np.angle(Y[p_mask] / X_data[m - 1, p_mask]))
            slope = np.polyfit(active[p_mask], ph_err, 1)[0]
            Y *= np.exp(-1j * slope * active)
        errs.append(Y - X_data[m - 1])
    return 100.0 * np.sqrt(np.mean(np.abs(np.concatenate(errs)) ** 2))

print(f"No EQ, No SFO (Multipath breaks QAM) : EVM = {run_rx(16, use_eq=False, use_sfo=False):6.2f}%")
print(f"Insufficient CP=4 (ISI smears)       : EVM = {run_rx(4,  use_eq=True,  use_sfo=True):6.2f}%")
print(f"Full CP=16 + LS EQ, NO SFO tracker   : EVM = {run_rx(16, use_eq=True,  use_sfo=False):6.2f}%")
print(f"Full CP=16 + LS EQ + Pilot SFO Loop  : EVM = {run_rx(16, use_eq=True,  use_sfo=True):6.2f}%  <-- Clean Lock!")
PY
```

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 6.1 — Designing Guard Margin for Mountain Reflections
Your `5 MSPS` (`1 km`) link operates near concrete buildings causing multipath reflections arriving **`2.8 us`** after the direct wave (`840 m` detour).
1. Does our `5 MSPS` `16`-sample Cyclic Prefix absorb that echo cleanly?
2. What if a mountain bounce `1.5 km` behind RX returns **`5.0 us`** late? Which PlutoSky sample rate solves it?

<details>
<summary>Show Step-by-Step Solution</summary>

1. At `F_s = 5.0 MSPS`, 1 sample $= 0.2\ \mu\text{s}$, so:
   $$T_{\text{CP,5M}} = \frac{16}{5.0\times 10^6} = \mathbf{3.2\ \mu\text{s}}$$
   Since `2.8 us <= 3.2 us`, `5 MSPS` absorbs the `840 m` building echo with **zero ISI**!
2. A `5.0 us` mountain echo exceeds `3.2 us` (`ISI` corrupts `5 MSPS`). Switching AD9361 clock to **`2.5 MSPS`** doubles CP duration to:
   $$T_{\text{CP,2.5M}} = \frac{16}{2.5\times 10^6} = \mathbf{6.4\ \mu\text{s}} \quad (> 5.0\ \mu\text{s}!)$$
   restoring zero-ISI 1-tap equalization *plus* `+3.0 dB` thermal sensitivity gain!

</details>

### Exercise 6.2 — `20 ppm` Crystal CFO vs Subcarrier Spacing (`5 MSPS`)
At `fc = 2.495 GHz`, TX and RX PlutoSky crystals differ by `+18 ppm` (`+44.91 kHz`).
1. Is `STF` lag-16 autocorrelation (`±F_s / 32`) able to measure `+44.91 kHz` unambiguously at `F_s = 5.0 MSPS` without wrapping phase past $\pm\pi$?
2. Without `ofdm_chan_eq` CFO correction, how many **degrees of constellation spin** accumulate over ONE `16 us` symbol?

<details>
<summary>Show Step-by-Step Solution</summary>

1. Maximum unambiguous CFO capture range of `STF` lag-16 (`N_lag = 16`):
   $$|\Delta f_{\max}| = \frac{F_s}{2 \cdot 16} = \frac{5.0\times 10^6}{32} = \mathbf{156.25\ \text{kHz}}$$
   Since `44.91 kHz << 156.25 kHz`, `STF + CORDIC` captures the full offset cleanly with `3.5x` margin!
2. Phase spin per `16 us` (`80` sample) OFDM symbol:
   $$\Delta\phi = 360^\circ \times 44{,}910\ \text{Hz} \times 16\times 10^{-6}\ \text{s} = \mathbf{258.7^\circ\ \text{per symbol!}}$$
   Every consecutive QAM symbol spins almost `3/4` of a full turn—completely scrambling demodulation within 1 symbol without CORDIC derotation!

</details>

### Exercise 6.3 — Sample Clock Slip (`SFO`) Across a Long Burst
Suppose TX and RX sample clocks differ by `80 ppm` (`ΔF_s / F_s = 8e-5`) at `5 MSPS`. After `150` OFDM symbols (`150 * 80 = 12,000` samples = `2.4 ms`), how many **samples** has the RX sampling grid drifted relative to TX? Why would a fixed static CP window fail?

<details>
<summary>Show Step-by-Step Solution</summary>

Sample drift after `12,000` samples:
$$\Delta n = 12{,}000 \times 8\times 10^{-5} = \mathbf{0.96\ \text{samples}}$$
Nearly **1 full sample** of drift in just `2.4 ms`! On long frames (`1,500 B` at low rates = `500+` symbols = `4+` samples drift!), `Y[k]` develops huge `360° * k/64 * 4 = ±180°` outer-subcarrier phase tilt and eventually slides out of the CP into the *next* symbol unless `ofdm_chan_eq`'s **Type-II PI SFO loop + `16 ± 1` dynamic CP slip** keeps resetting the timing pointer!

</details>

---

[<- Previous: Episode 5 (AD9361 Zero-IF & DFE)](episode-05-ad9361-zero-if-and-rf-frontend.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 7 (2R2T MIMO & Whitened MRC) ->](episode-07-mimo-diversity-mrc-and-alamouti.md)
