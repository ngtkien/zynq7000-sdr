[<- Previous: Episode 6 (OFDM, CP, Sync, CFO & SFO)](episode-06-ofdm-phy-sync-cfo-and-sfo.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 8 (Video FEC, Scopes & Link Budgets) ->](episode-08-video-fec-scopes-and-link-budget.md)

# Episode 7: Defeating Deep Fades — 2R2T `1x2 MRC`, Noise-Floor Whitening & `2x2 Alamouti`

---

## 1. Why Must We Know This? (What Breaks Without It)

Look at what happens on real outdoor RF tests even with `+25 dB` average SNR: a car drives past or wind sways a branch, and for `50 ms` a Rayleigh reflection cancels the direct wave by **`-30 dB` (`deep fade`)**. Your single-antenna (`SISO`) RX instantly loses sync and stalls the video stream!

Putting two receive chains on PlutoSky (`RX1A` + `RX2A` running inside `ofdm_rx_mimo` `0x00050103`) unlocks massive spatial diversity—**unless you trip over the subtle asymmetric-noise hardware trap** we uncovered on live PlutoSky board `.200`:

1. **Equal-noise `1x2 MRC` fails if one RX port is noisier!** Because `.200` `RX2A` measured `+11..+16 dB` higher idle noise floor than `RX1A`, naive fixed-point MRC that assumes $\sigma_0^2 = \sigma_1^2$ actually *degraded* SNR by injecting loud `RX2A` noise into clean `RX1A`!
2. **Coherent per-subcarrier combining beats simple antenna switching:** Unlike a dumb mechanical switch (`choose antenna A or B`), OFDM lets us weight `RX1A` and `RX2A` **independently on every single subcarrier $k$**—combining strong tones from both while muting deep notches on either antenna!

---

## 2. Physical Intuition First (No Jargon Wall)

Suppose two antennas (`RX1A` and `RX2A`) sit half a wavelength apart (`>= 60 mm` at `2.495 GHz`, or `±45°` orthogonal slants inside one MIMO housing). Because they see different path geometries, a destructive `20 dB` fade notch hitting frequency $k = +12$ on `RX1A` almost never hits $k = +12$ on `RX2A` at the exact same instant!

```mermaid
flowchart LR
    RX1["RX1A Antenna -> Y0[k], H0[k]<br/>(Noise sigma0^2)"] -->|"Weight w0 = conj(H0) / sigma0^2"| SUM["Per-Subcarrier Coherent MRC Sum<br/>Over All 52 Subcarriers k"]
    RX2["RX2A Antenna -> Y1[k], H1[k]<br/>(Noise sigma1^2)"] -->|"Weight w1 = conj(H1) / sigma1^2"| SUM
    SUM -->|"Divide by |H0|^2/sigma0^2 + |H1|^2/sigma1^2"| OUT["Recovered X_hat[k]<br/>SNR = SNR_0 + SNR_1 (+3 dB gain,<br/>or +24 dB during single-port fade!)"]
```

Why does **Noise-Floor Whitening** matter? Imagine two microphones recording a speaker: Mic 0 is clean and quiet (`sigma_0 = 1`), while Mic 1 sits next to a loud fan (`sigma_1 = 4`, `+12 dB` noise!). If you add both mics with equal weighting (`w = H*`) blindly, you dump fan hiss straight into your clean recording! Dividing each mic by its own noise variance (`1 / σ_i²`)—or trimming AD9361's digital `rx1_gain_db` until both digital noise floors match (`σ_0² ≈ σ_1²`)—makes fixed-point hardware MRC mathematically optimal!

![Figure 7.1 — Per-Subcarrier 1x2 MRC, Asymmetric Noise Whitening, and C3-vs-C4 Recovery](assets/ep07_mimo_mrc_whitening.svg)

### Reading Figure 7.1 (Panel-by-Panel Walkthrough)
- **Panel A (Frequency-Selective Notch Filling):** `RX1A` suffers a `-22 dB` multipath fade around subcarrier `k = -9` while `RX2A` drops `-20 dB` at `k = +13`. Per-subcarrier `1x2 MRC` weights whichever antenna is clean on each tone, keeping total effective gain smoothly positive across all 52 subcarriers!
- **Panel B (`.200` Asymmetric Noise Trap Solved):** In balanced LOS, MRC adds `+3.0 dB`. With `.200`'s `+12 dB` louder `RX2A` noise floor, un-whitened equal-weight MRC actually loses **`-6.3 dB` below `SISO RX1A`**, whereas noise whitening locks cleanly above SISO (`25.3 dB`) AND still delivers a **`+25 dB` rescue** whenever `RX1A` enters a deep fade!
- **Panel C (`C3` vs `C4` Scope View):** During an `RX1A` deep fade, `C3` (single-antenna SISO equalized) explodes into red scatter across the decision axes while `C4` (`1x2` whitened MRC) stays locked into 4 tight green QPSK points.

---

## 3. Step-by-Step Math & Real PlutoSky Numbers

### 3.1 Equal-Noise `1x2` Maximum Ratio Combining (`MRC`)

Given $Y_i[k] = H_i[k]\,X[k] + W_i[k]$ across branches $i \in \{0, 1\}$ with equal noise variance $\sigma_0^2 = \sigma_1^2$:
$$\hat{X}_{\text{MRC}}[k] = \frac{\hat{H}_0^*[k]\,Y_0[k] + \hat{H}_1^*[k]\,Y_1[k]}{|\hat{H}_0[k]|^2 + |\hat{H}_1[k]|^2}, \qquad \text{SNR}_{\text{MRC}}[k] = \text{SNR}_0[k] + \text{SNR}_1[k]$$
- **Balanced LOS antennas ($\text{SNR}_0 = \text{SNR}_1$):** Coherent voltage sum doubles signal (`4x` power) while uncorrelated branch noise doubles (`2x` power) $\Rightarrow$ **`+3.01 dB` free array gain**!
- **One antenna completely blocked ($H_0[k] \to 0$):** Numerator weight $H_0^*$ automatically drops to `0`, seamlessly extracting $Y_1[k] / H_1[k]$ without losing a single packet!
- **Verified PlutoSky hardware result (`lr_video_fade_2p5msps_h265_mrc.json`):** Forcing a **`55 dB` attenuator fade on `RX1A`** collapsed SISO (`0` decoded frames) while `1x2 MRC` delivered **`765/765` FCS-OK packets (`+24.08 dB` MRC gain, `14.99 fps`)**!

### 3.2 Optimal ML Whitened Combining ($\sigma_0^2 \ne \sigma_1^2$)

When branch noises differ ($\sigma_0^2 \ne \sigma_1^2$), Cauchy–Schwarz proves optimal post-combining SNR requires **inverse-noise weighting**:
$$\hat{X}_{\text{ML}}[k] = \frac{\dfrac{\hat{H}_0^*}{\sigma_0^2}Y_0 + \dfrac{\hat{H}_1^*}{\sigma_1^2}Y_1}{\dfrac{|\hat{H}_0|^2}{\sigma_0^2} + \dfrac{|\hat{H}_1|^2}{\sigma_1^2}}, \qquad \text{SNR}_{\text{ML}} = \frac{|H_0|^2}{\sigma_0^2} + \frac{|H_1|^2}{\sigma_1^2}$$
In [`ofdm_long_range_video.py`](../../rf-demos/ofdm-ota/ofdm_long_range_video.py), **idle noise-floor whitening** measures idle AD9361 ADC RMS on `RX1A` and `RX2A` and trims `rx1_gain_db` so $\sigma_0^2 = \sigma_1^2$ digitally before samples hit RTL `ofdm_mimo_chan_eq.v`!

> [!TIP]
> **Worked Numerical Walkthrough (Computing AD9361 `rx1_gain_db` Trim):**
> During idle measurement on PlutoSky `.200`: `RX1A` idle noise RMS is `-64.5 dBFS` and `RX2A` idle noise RMS is `-52.5 dBFS` (`+12.0 dB` louder due to analog LNA gain bias).
> 1. Set AD9361 manual `RX1` gain = `55 dB`, `RX2` gain = `55 - 12 = 43 dB` (so digital $\sigma_0^2 \approx \sigma_1^2$).
> 2. Now hardware `ofdm_mimo_chan_eq.v` (`H0*Y0 + H1*Y1 / (|H0|^2 + |H1|^2)`) automatically computes exact Maximum-Likelihood combining without any extra RTL divider circuits!

### 3.3 `2x2` Alamouti STBC (`mimo_mode = 2`)

When both TX antennas transmit simultaneously (`T1/T2` orthogonal LTF preambles `[+1,+1]` on `TX0`, `[+1,-1]` on `TX1`), consecutive symbol pairs $(s_0, s_1)$ map across space and time as:
$$\mathbf{X} = \begin{bmatrix} s_0 & -s_1^* \\ s_1 & s_0^* \end{bmatrix}$$
letting `ofdm_mimo_chan_eq.v` achieve full transmit diversity (`order 2` for `2x1` or **`order 4`** for `2x2`) with zero channel-state feedback to the TX!

---

## 4. Where This Lives in Our Repo (Code & RTL Map)

- FPGA 2R2T MIMO RTL (`ofdm_rx_mimo` `0x00050103`):
  - Per-subcarrier MRC + Alamouti equalizer: [`../../../fpga-platform/rtl/ofdm_mimo/ofdm_mimo_chan_eq.v`](../../../fpga-platform/rtl/ofdm_mimo/ofdm_mimo_chan_eq.v)
  - Dual-stream decoder & top slot: [`../../../fpga-platform/rtl/ofdm_mimo/ofdm_mimo_rx_decoder.v`](../../../fpga-platform/rtl/ofdm_mimo/ofdm_mimo_rx_decoder.v), [`../../../fpga-platform/rtl/ofdm_mimo/user_slot_ofdm_mimo.v`](../../../fpga-platform/rtl/ofdm_mimo/user_slot_ofdm_mimo.v)
- Host 2R2T model, `rx1_gain_db` noise-floor whitener & unit tests:
  - [`../../rf-demos/ofdm-mimo/ofdm_mimo_host.py`](../../rf-demos/ofdm-mimo/ofdm_mimo_host.py), [`../../rf-demos/ofdm-mimo/test_ofdm_mimo.py`](../../rf-demos/ofdm-mimo/test_ofdm_mimo.py)
  - [`../../sim/octave/ofdm_mimo_2x2.m`](../../sim/octave/ofdm_mimo_2x2.m) & [`../../sim/octave/test_research_mimo_2x2.m`](../../sim/octave/test_research_mimo_2x2.m)
- **Zynq-7020 + AD9361 hardware mapping:** See [Episode 9](episode-09-zynq7020-ad9361-engineering-map.md) for how `ofdm_rx_mimo` (`0x00050103`) instantiates two matched `dfe_rf` chains to prevent ch0/ch1 LVDS latency skew.

---

## 5. Hands-On Lab Experiment (Copy-Paste & See It Yourself)

First run the repo's offline MIMO verification suite (`1x2 MRC` deep fade + `2x2 Alamouti`):

```bash
python3 -m unittest discover -s projects/ofdm-link/rf-demos/ofdm-mimo -p 'test_*.py'
```

Now run this Python simulation reproducing the exact `.200` hardware puzzle (**`+12 dB` noisier `RX2A`**): watch **Un-Whitened MRC drop `7.8 dB` worse than SISO `RX1A`, while Noise-Whitened MRC gains `+0.3..+3.0 dB` unconditionally**:

```bash
python3 - <<'PY'
import numpy as np

rng = np.random.default_rng(42)
N = 4000
sym = (rng.choice([-1, 1], N) + 1j * rng.choice([-1, 1], N)) / np.sqrt(2.0)

def sim_snr(h0, s0_db, h1, s1_db):
    s0 = 10 ** (s0_db / 20.0)
    s1 = 10 ** (s1_db / 20.0)
    n0 = s0 * (rng.standard_normal(N) + 1j * rng.standard_normal(N)) / np.sqrt(2.0)
    n1 = s1 * (rng.standard_normal(N) + 1j * rng.standard_normal(N)) / np.sqrt(2.0)
    y0 = h0 * sym + n0
    y1 = h1 * sym + n1

    def snr(est):
        return 10 * np.log10(1.0 / np.mean(np.abs(est - sym) ** 2))

    siso0 = y0 / h0
    mrc_unwhite = (np.conj(h0) * y0 + np.conj(h1) * y1) / (abs(h0)**2 + abs(h1)**2)
    w0, w1 = np.conj(h0) / (s0**2), np.conj(h1) / (s1**2)
    mrc_white = (w0 * y0 + w1 * y1) / (abs(h0)**2 / s0**2 + abs(h1)**2 / s1**2)
    return snr(siso0), snr(mrc_unwhite), snr(mrc_white)

for label, h0, s0, h1, s1 in [
    ("Equal channels, equal noise (-20/-20 dB)", 1.0, -20.0, 1.0, -20.0),
    (".200 Bug: Equal H, RX2A +12dB louder noise!", 1.0, -25.0, 1.0, -13.0),
    ("RX1A hits -25dB deep fade, RX2A healthy", 0.056, -20.0, 1.0, -20.0),
]:
    a, b, c = sim_snr(h0, s0, h1, s1)
    print(f"{label:45s} -> SISO0={a:5.1f}dB | UnwhiteMRC={b:5.1f}dB | WhitenedMRC={c:5.1f}dB")
PY
```

---

## 6. Exercises & Worked Step-by-Step Solutions

### Exercise 7.1 — Deep Fade Outage Math (`SISO` vs `1x2 MRC`)
Suppose at `2.495 GHz`, each independent RX antenna (`RX1A` or `RX2A`) suffers a deep `> 15 dB` multipath fade **`4%` (`0.04`) of the time** during urban motion (`96%` reliable per port).
1. How many minutes per hour (`60 min`) is a **SISO** (`1`-antenna) link in a deep fade?
2. Assuming uncorrelated antennas (`>= λ/2` spacing or `±45°` dual slant), what is the probability both branches fade `> 15 dB` *simultaneously*, and how many seconds per hour is `1x2 MRC` affected?

<details>
<summary>Show Step-by-Step Solution</summary>

1. **SISO outage (`p = 0.04`):**
   $$60\ \text{min} \times 0.04 = \mathbf{2.4\ \text{minutes/hour}}\quad (144\ \text{seconds/hour!})$$
2. **`1x2 MRC` joint outage (`p² = 0.04²`):**
   $$p_{\text{both}} = (0.04)^2 = 0.0016\quad (99.84\%\ \text{reliable})$$
   $$3600\ \text{s/hr} \times 0.0016 = \mathbf{5.76\ \text{seconds/hour}}$$
   Diversity shrinks outage time by **`25x`**—and remember `GF(256)` erasure FEC in Episode 8 cleans up transient seconds smoothly!

</details>

### Exercise 7.2 — Proving Optimal Whitened `1x2 MRC` Gain Numerically
On `RX1A`, signal amplitude $|H_0| = 1.0$ and noise variance $\sigma_0^2 = 0.01$ (`SNR_0 = 20.0 dB`). On `RX2A`, $|H_1| = 1.0$ but ambient noise variance is $16\times$ larger ($\sigma_1^2 = 0.16$, `SNR_1 = 8.0 dB`).
1. Compute the resulting **SISO** SNR on `RX1A` alone, **Un-Whitened** (`equal-weight`) MRC SNR, and **Whitened ML** MRC SNR.
2. Why did equal-weight MRC lose almost `10 dB` vs using `RX1A` alone?

<details>
<summary>Show Step-by-Step Solution</summary>

1. - **`RX1A` alone:** $\text{SNR}_0 = 1.0^2 / 0.01 = 100$ (**`+20.00 dB`**).
   - **Un-Whitened MRC** (`(y0 + y1)/2` since `H0 = H1 = 1`): signal remains $1.0$, noise variance is $\frac{1}{4}(\sigma_0^2 + \sigma_1^2) = \frac{0.01 + 0.16}{4} = 0.0425$:
     $$\text{SNR}_{\text{unwhite}} = \frac{1.0}{0.0425} = 23.53 \implies \mathbf{+13.72\ \text{dB}}\quad (-6.28\ \text{dB WORSE than SISO!})$$
   - **Whitened ML MRC:**
     $$\text{SNR}_{\text{ML}} = \text{SNR}_0 + \text{SNR}_1 = 100 + 6.25 = 106.25 \implies \mathbf{+20.26\ \text{dB}}$$
2. Un-whitened MRC weights `RX1A` and `RX2A` `50/50`, injecting $16\times$ noisier `RX2A` variance straight into clean `RX1A`! Whitening scales `RX2A` gain down by `1/16`, turning `RX2A` from a liability into a small net boost while preserving `RX2A` as a backup whenever `RX1A` fades!

</details>

---

[<- Previous: Episode 6 (OFDM, CP, Sync, CFO & SFO)](episode-06-ofdm-phy-sync-cfo-and-sfo.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | [Next: Episode 8 (Video FEC, Scopes & Link Budgets) ->](episode-08-video-fec-scopes-and-link-budget.md)
