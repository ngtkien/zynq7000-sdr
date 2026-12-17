# PlutoSky FM Radio Receiver — System Architecture, Multi-Rate Datapath, Mathematical Formulation & Simulation Reference

> **Scope:** Complete technical design reference for the **FM Radio Receiver** ([`RX/fm_rx.py`](../RX/fm_rx.py), [`fm_radio_common.py`](../fm_radio_common.py), [`fm_radio_ui.py`](../fm_radio_ui.py)), including vector block/datapath diagrams, exact mathematical derivations, thermal link budget, and verified simulation benchmarks ([`sim/simulate_fm_radio.py`](../sim/simulate_fm_radio.py)).

---

## 1. Receiver System Architecture & Hardware/Software Partitioning

The FM Radio receiver turns any **PlutoSky 7020** (`xc7z020clg400-2` + AD9361) running stock vendor Linux `v0.38` — or any **ZedBoard + AD-FMCOMMS2/3** (`xc7z020clg484-1`) — into a wideband broadcast WBFM (`±75 kHz`) and narrowband FM (`±5 kHz`) receiver, `-80 dBm` SINAD sensitivity analyzer, and two-stage band scanner over Gigabit Ethernet (`libiio` TCP `:30431`).

![PlutoSky FM Radio Receiver System Block Diagram](assets/fm_system_block_diagram.svg)

### 1.1 Partitioning Between Antenna/RFIC, Zynq PL/PS, and Host RX

| Layer | Component | Responsibility | Key Contracts & Addresses |
| --- | --- | --- | --- |
| **RFIC** | AD9361 RX1 + Front-End | Low-IF LO synthesis (`f_LO = f_c - 250 kHz`), `1.8 MHz` analog RF filter, `12`-bit ADC, `manual` (`-3..73 dB`) or `slow_attack` AGC. | `RF_SAMPLE_RATE = 2,400,000` (`>= 2.083334 MSPS` stock FIR-bypass minimum); RX max CW **`+2.5 dBm`**. |
| **Zynq PL** | Stock `v0.38` or `fpga-platform` bypass | Bit-exact 2R2T I/Q transport (`--ensure-pl-bypass` resets custom OFDM slot CSRs over SSH before IIO setup). | `axi_ad9361 @ 0x79020000`, `user_slot_0 @ 0x43C00000` (`CTRL=0x83`, `OFDM_CTRL=0x01`, `OFDM_TX_CTRL=0x00`). |
| **Zynq PS7** | Vendor `v0.38` (`iiod`) | Ethernet TCP streaming (`:30431`), SPI0 control of `ad9361-phy`, AXI DMA scatter-gather ring (`8` kernel buffers). | `axi_ad9361_adc_dma @ 0x7C400000`. |
| **Host RX** | [`RX/fm_rx.py`](../RX/fm_rx.py) (`FmRxEngine`) | `libiio` IQ capture, 20th-percentile noise floor estimation, pre-filter Digital AFC, channel FIR, polar discriminator, Click Blanker, `19/38 kHz` MPX + Auto Hi-Blend, Wave Lock & squelch, STFT Wiener NR, EQ, AGC, `1 kHz` SINAD, non-blocking audio/UDP/WAV sinks. | `2.4 MSPS` `int16 / 2048.0` -> `480 kSPS` IF -> `48 kSPS` stereo PCM (`pw-play --raw`, `paplay`, `aplay`, UDP `:9950` `raw`/`fmau`, UDP JSON `:9952`). |

### 1.2 Threading & Non-Blocking I/O Topology

```mermaid
flowchart LR
    IIO["IioReaderThread<br/>(iio_buffer_refill 48k @ 20 ms)"] -->|"rx_q (deque maxlen=16)"| DSP["FmRxEngine Worker Thread<br/>Polyphase Demod -> AudioDspChain -> AudioSinadAnalyzer"]
    DSP --> DEQUE["LocalAudioPlayer<br/>Bounded deque(maxlen=24, 60 ms pre-buffer)"]
    DEQUE --> SINK["LocalAudioSink Daemon Thread<br/>paplay --latency-msec=120 / pw-play --latency=40ms"]
    DSP --> UDP["UdpAudioSender (:9950)<br/>+ Telemetry JSON (:9952 @ 10 Hz)"]
    DSP --> WAV["Optional 48 kHz WAV<br/>+ JSONL Metrics"]
    DSP -->|"UI FFTs every 4 blocks"| UI["Qt Main Thread (100 ms Timer)<br/>Pipeline Cards + Curves + Phasor"]
```

- **Decoupled I/O, DSP & audio backpressure:** A dedicated `IioReaderThread` drains `8` kernel DMA buffers continuously into a `collections.deque(maxlen=16)` (`320 ms` slack) so host FFT/GUI jitter never stalls `iio_buffer_refill`. Downstream, `LocalAudioPlayer.write()` appends `int16le` PCM frames into a `collections.deque(maxlen=24)` (`480 ms` cap) with a `6`-block (`120 ms`) startup burst pre-buffer before feeding `paplay` (`QUANT=1920` with Pulse/PipeWire rate-matching DLL) or `pw-play --latency=40ms`.
- **Startup backend probe:** `_start_player()` tests `paplay --raw --format=s16le --rate=48000 --channels=2 --latency-msec=120`, then `pw-play --latency=40ms`, then `aplay` using a `60 ms` silent PCM probe and `60 ms` liveness check before accepting the backend cleanly without initial XRUN.

---

## 2. Multi-Rate RX Datapath, Filter Specifications & Frequency Plan

![Multi-Rate FM RX DSP Datapath and Frequency Plan](assets/fm_datapath_rates_and_filters.svg)

### 2.1 Sample-Rate & Block-Size Budget

Because the stock AD9361 Linux driver enforces `sampling_frequency >= 2.083334 MSPS` without loading custom digital FIR coefficients, `fm_radio_common.py` selects **`2,400,000` SPS**, which decimates by exact integer factors down to `48 kHz` audio:

| Domain | Sample Rate | Samples per `20 ms` Block | Decimation Ratio | Format |
| --- | ---: | ---: | ---: | --- |
| **RF Baseband (AD9361 / IIO)** | `2,400,000` Hz | `48,000` | `50x` audio | `int16` I/Q (`12`-bit ADC) -> `complex64` |
| **Intermediate Frequency (IF)** | `480,000` Hz | `9,600` | `10x` audio (`5:1` from RF) | `complex128` IF / `float64` MPX |
| **Audio Baseband** | `48,000` Hz | `960` | `1x` (`10:1` from IF) | `float32` / `int16le` stereo (`L, R`) |

### 2.2 Stage-by-Stage Receiver Filter & DSP Inventory (`fm_radio_common.py`)

| Stage | DSP Block / Class | Exact Parameters in `fm_radio_common.py` |
| --- | --- | --- |
| **S1a Noise Estimator** | `FmDemodulator._estimate_noise_power_rf` | `n_fft = 4096` Hann; guard `12 kHz < | f | <= 750 kHz` & ` | f - (f_lo_off + afc) | > 125 kHz`; 20th percentile`/ 0.2231435513142097` scaled to filter `ENBW`; EMA (`0.65 / 0.35`, instant reset on`> +6 dB` jump). |
| **S1b Low-IF & AFC** | `FmDemodulator.demodulate_block` | Complex down-mix `-(250 kHz + afc_hz)` (`afc_hz` clamped `±75 kHz` WBFM, `±6 kHz` NBFM); `firwin(75, 215 kHz, fs=2.4 MHz)` (`<= 185 kHz` flat), decimate `5:1` -> `480 kHz`. |
| **S2 IF Channel Filter** | `FmDemodulator._init_filters` | WBFM (`480 kHz`): `firwin(65, ch_cut)` (`110k` stereo / `100k` mono default, or `0.5 * if_bw_hz` clamped `35..200 kHz`). NBFM: `firwin(91, 18 kHz)` `10:1` -> `48 kHz`, then `firwin(65, nbfm_cut)` (`6.25 kHz` default). |
| **S3a Discriminator** | Polar conjugate-product + Click Blanker | `angle(z[n] * conj(z[n-1])) * fs_disc / (2*pi)`; EMA CFO `0.85/0.15`; blanker linearly interpolates spikes where ` | mpx | > 1.38` across clean neighbors. |
| **S2b Wave Lock & Squelch** | Multi-criteria detector + hang-time hysteresis | `cnr_db`, ultrasonic quieting (`68–96 kHz` WBFM, `5–8 kHz` NBFM), `env_coherence`, modulation activity; `1.5 dB` hysteresis + `6`-block (`120 ms`) hang time + `5 ms` (`240`-sample) linear ramp. |
| **S3c/d MPX & Stereo** | Elliptic LPF + `19 kHz` PLL + Auto Hi-Blend | `ellip(8, 0.08 dB, 68 dB, 15.2 kHz, fs=480 kHz)`; pilot `butter(2, 150 Hz)` (`lock > 0.025`, `-32.04 dB`); blend `clip((C/N - 18)/14, 0, 1)`. |
| **S3e Notch & De-emph** | `19 kHz` IIR notch + matched de-emphasis | `iirnotch(19 kHz, Q=25, fs=48 kHz)`; bilinear `[1] / [tau_s, 1]` (`50 us` EU, `75 us` US, `0` NBFM); NBFM `butter(5, [300, 3400] Hz, 'bandpass')`. |
| **S4a Spectral NR** | `SpectralVoiceDenoiser` | `n_fft = 480`, `hop = 240` (`50%` overlap), periodic `sqrt(Hann(481)[:-1])`, oversubtraction `1.8`, `gain_floor = 0.15` (`-16.5 dB`). |
| **S4b EQ, AGC & Limiter** | `AudioDspChain` | `voice`: `95 Hz` HP + `+4.5 dB @ 2.6 kHz (Q=1.1)` + `7.5 kHz` LP; `warm`: `55 Hz` HP + `+3 dB @ 140 Hz` + `+2 dB @ 3.5 kHz`; RMS AGC target `0.18` (`-14.9 dBFS`); `tanh` soft limiter. |
| **S4c SINAD Analyzer** | `AudioSinadAnalyzer` | Rolling `12,000`-sample (`250 ms`) Hann `rfft` over mode band (`50..15,000 Hz` WBFM / `300..3,400 Hz` NBFM). |

### 2.3 Two-Stage Band Scanner (`FmBandScanner`)

```mermaid
flowchart LR
    G1["Stage 1: Coarse 4096-pt FFT Grid<br/>1.4 MHz LO hops across 87.5..108.0 MHz<br/>20th-pct noise floor, |f| > 8 kHz (DC-free)<br/>Cell half-BW: +/-48 kHz WBFM / +/-8 kHz NBFM"] --> PICK["Greedy Peak Picker<br/>max C/N >= max(3.0, min_cnr - 4.0)"]
    PICK --> G2["Stage 2: Selective Verification<br/>Lo = f_cand - 250 kHz, 120 kHz WBFM IF<br/>3x 20 ms blocks -> C/N + Wave Lock"]
    G2 -->|"Unlocked or CW/SPUR<br/>(when include_spurs=False)"| M1["Mask ONLY single 100 kHz grid cell<br/>(Neighbors e.g. 99.9 MHz remain testable!)"]
    G2 -->|"LOCKED & Modulated<br/>(|CFO| <= 0.75 * step)"| M2["Snap CFO to 100 kHz channel grid<br/>Record station & mask +/-200 kHz WBFM (+/-25 kHz NBFM)"]
    M1 --> PICK
    M2 --> PICK
```

---

## 3. Complete Mathematical Formulation

Every equation below matches the exact implementation in [`fm_radio_common.py`](../fm_radio_common.py).

### 3.1 Incoming FM RF Signal Model & Carson Bandwidth

A broadcast WBFM ($\Delta f_{\max} = 75\text{ kHz}$) or narrowband NBFM ($\Delta f_{\max} = 5\text{ kHz}$) station centered at $f_c$ with normalized multiplex baseband $m(t) \in [-1, +1]$ arrives at the AD9361 Low-IF baseband ($f_{\text{LO}} = f_c - f_{\text{IF}}$, $f_{\text{IF}} = +250\text{ kHz}$, $f_{s,\text{RF}} = 2.4\text{ MSPS}$) with amplitude $A_c$, residual carrier frequency offset $\Delta f_{\text{CFO}}$, complex circular thermal noise $w[n]$, and Zero-IF DC offset $d_0$:

$$x_{\text{RX}}[n] = A_c \exp\!\left(j\left(\frac{2\pi (f_{\text{IF}} + \Delta f_{\text{CFO}})}{f_{s,\text{RF}}}\, n + \frac{2\pi \Delta f_{\max}}{f_{s,\text{RF}}}\sum_{k=0}^{n} m[k] + \phi_0\right)\right) + w[n] + d_0$$

By **Carson's bandwidth rule** for modulating bandwidth $W$ (`53 kHz` stereo WBFM, `15 kHz` mono WBFM, `3.4 kHz` NBFM) and deviation ratio $D = \Delta f_{\max} / W$:

$$B_{\text{Carson}} \approx 2(\Delta f_{\max} + W) = 2 W (D + 1)$$

- **Mono WBFM** ($\Delta f_{\max} = 75\text{ kHz}, W = 15\text{ kHz}$): $B_{\text{Carson}} = 180\text{ kHz}$ (matched by `200 kHz` IF channel BW).
- **Stereo WBFM** ($\Delta f_{\max} = 75\text{ kHz}, W = 53\text{ kHz}$): $B_{\text{Carson}} = 256\text{ kHz}$ (first-order sidebands contained inside `220 kHz` IF).
- **NBFM** ($\Delta f_{\max} = 5\text{ kHz}, W = 3.4\text{ kHz}$): $B_{\text{Carson}} = 16.8\text{ kHz}$; for $1\text{ kHz}$ test tone at $\Delta f = 3\text{ kHz}$, $B = 2(3 + 1) = 8\text{ kHz} < 12.5\text{ kHz}$.

### 3.2 Adjacent-Channel-Immune 20th-Percentile Noise Estimator & ENBW

In a complex FFT with Hann window $w[m]$ of length $N_{\text{FFT}} \le 4096$, the periodogram PSD in bin $k$ is:

$$P[k] = \frac{\left|\sum_{m=0}^{N_{\text{FFT}}-1} x[m]\, w[m]\, e^{-j2\pi km / N_{\text{FFT}}}\right|^2}{N_{\text{FFT}} \sum_{m=0}^{N_{\text{FFT}}-1} w[m]^2}$$

For complex circular Gaussian noise, each FFT bin power follows an exponential distribution $P[k] \sim \operatorname{Exp}(1/\mu)$ with CDF $F(y) = 1 - e^{-y/\mu}$. Evaluating the quantile $q = 0.20$ yields:

$$y_{0.20} = -\mu \ln(1 - 0.20) = \mu \cdot 0.2231435513142097 \implies \hat{\mu}_{\text{bin}} = \frac{\text{percentile}_{20}\{P[k] : k \in \mathcal{G}\}}{0.2231435513142097}$$

where the guard mask $\mathcal{G} = \{k : 12\text{ kHz} < |f_k| \le 750\text{ kHz} \;\land\; |f_k - (f_{\text{IF}} + f_{\text{AFC}})| > 125\text{ kHz}\}$ excises both the `0 Hz` Zero-IF DC spike and the active FM carrier while remaining immune to strong `±200 kHz` adjacent stations (which occupy `< 25%` of the `1.5 MHz` span). Scaling by the IF FIR **Equivalent Noise Bandwidth (ENBW)** yields the exact in-channel noise power and calibrated RF metrics:

$$\text{ENBW} = f_{s,\text{disc}} \sum_i h_{\text{ch}}[i]^2, \qquad P_{\text{noise,ch}} = \hat{\mu}_{\text{bin}}\, \frac{\text{ENBW}}{\Delta f_{\text{bin}}}, \qquad P_{\text{sig,ch}} = \max(P_{\text{tot,ch}} - P_{\text{noise,ch}},\, 10^{-20})$$

$$\text{C/N}_{\text{dB}} = 10\log_{10}\!\left(\frac{P_{\text{sig,ch}}}{P_{\text{noise,ch}}}\right), \qquad \hat{P}_{\text{RX}}(\text{dBm}) = 10\log_{10}(P_{\text{sig,ch}}) - G_{\text{RX,dB}} + C_{\text{cal,dB}}$$

### 3.3 Polar Conjugate-Product Discriminator & Pre-Filter Digital Fine AFC

Let $z_{\text{ch}}[n]$ be the filtered complex IF signal at rate $f_{s,\text{disc}}$ (`480 kHz` WBFM / `48 kHz` NBFM). The polar conjugate-product discriminator computes instantaneous frequency without `unwrap()` phase overflow:

$$f_{\text{inst}}[n] = \frac{f_{s,\text{disc}}}{2\pi}\, \arg\!\left(z_{\text{ch}}[n]\, z_{\text{ch}}^{*}[n-1]\right), \qquad m[n] = \frac{f_{\text{inst}}[n] - \overline{\Delta f}_{\text{EMA}}}{\Delta f_{\max}}$$

When `afc_enabled` is active and signal quality satisfies $\text{C/N} \ge 8\text{ dB} \land C_{\text{env}} \ge 0.55$, the pre-filter AFC loop updates the Low-IF numerically controlled oscillator frequency before the channel FIR:

$$f_{\text{AFC}}[k] = \operatorname{clip}\!\left(f_{\text{AFC}}[k-1] + 0.45\, \bar{f}_{\text{inst}}[k],\; -f_{\text{AFC,max}},\; +f_{\text{AFC,max}}\right)$$

with $f_{\text{AFC,max}} = 75\text{ kHz}$ (WBFM) or $6\text{ kHz}$ (NBFM).

### 3.4 Parabolic FM Noise Shaping & Bilinear De-Emphasis

In an FM discriminator, white RF noise with one-sided PSD $N_0$ produces output phase noise PSD proportional to $f^2$:

$$S_{\text{FM}, n}(f) = \frac{N_0\, f^2}{A_c^2\, \Delta f_{\max}^2}$$

Broadcast FM transmitters pre-emphasize audio with $H_{\text{pre}}(s) \approx 1 + s\tau$ ($\tau = 50\,\mu\text{s}$ EU or $75\,\mu\text{s}$ US, corner $3183\text{ Hz}$ or $2122\text{ Hz}$). `FmDemodulator` applies the bilinear-transformed 1-pole de-emphasis filter $H_{\text{de}}(s) = \frac{1}{1 + s\tau}$ (`_design_emphasis_sos`), reducing integrated discriminator noise power over $[0, W]$ by:

$$G_{\text{de}} = \frac{\int_0^W f^2\, df}{\int_0^W \frac{f^2}{1 + (2\pi f\tau)^2}\, df} = \frac{(2\pi W\tau)^3 / 3}{2\pi W\tau - \arctan(2\pi W\tau)} = \begin{cases} 10.17\text{ dB} & (W = 15\text{ kHz},\; \tau = 50\,\mu\text{s}) \\ 13.16\text{ dB} & (W = 15\text{ kHz},\; \tau = 75\,\mu\text{s}) \end{cases}$$

### 3.5 Stereo `19/38 kHz` MPX Coherent Demodulation & Auto Hi-Blend

A standard WBFM stereo broadcast multiplex carries sum, `19 kHz` pilot (`9%`), and `38 kHz` DSB-SC difference (`90%` composite modulation):

$$m_{\text{MPX}}[n] = 0.90\left[\underbrace{\frac{L[n] + R[n]}{2}}_{M[n]\text{ (0–15 kHz)}} + \underbrace{\frac{L[n] - R[n]}{2}}_{S[n]}\cos(2\phi_{19}[n])\right] + 0.09\cos(\phi_{19}[n])$$

`FmDemodulator` extracts the complex baseband pilot envelope $p_{\text{bb}}[n]$ via complex down-conversion and a 2nd-order `150 Hz` Butterworth LPF:

$$p_{\text{bb}}[n] = \text{LPF}_{150\text{ Hz}}\!\left\{m_{\text{MPX}}[n]\, e^{-j\phi_{19}[n]}\right\} \approx \frac{0.09}{2}\, e^{j\theta_p}$$

$$A_{\text{pilot}} = 2 \sqrt{\frac{1}{N}\sum_{n} |p_{\text{bb}}[n]|^2}, \qquad \text{pilot\_dB} = 20\log_{10}(A_{\text{pilot}}), \qquad \text{stereo\_locked} \iff A_{\text{pilot}} > 0.025\;(-32.04\text{ dB})$$

Because squaring a unit-normalized $19\text{ kHz}$ phasor doubles both its frequency and phase ($\theta_p \to 2\theta_p$), the coherent $38\text{ kHz}$ local carrier is reconstructed directly without an explicit Costas loop:

$$\hat{u}_{19}[n] = e^{j\phi_{19}[n]}\, \frac{p_{\text{bb}}[n]}{|p_{\text{bb}}[n]|}, \qquad c_{38}[n] = 2\,\operatorname{Re}\!\left\{\big(\hat{u}_{19}[n]\big)^2\right\} = 2\cos\!\big(2(\phi_{19}[n] + \theta_p)\big)$$

Since $\mathbb{E}[2\cos(2\psi)\cos(2\psi)] = 1$, low-pass filtering $m_{\text{MPX}}[n]\, c_{38}[n]$ through the 8th-order Elliptic LPF (`15.2 kHz`, `-59.91 dB @ 19 kHz`, `-70.03 dB @ 23 kHz`) recovers $0.90\, S[n]$ cleanly. **Auto Hi-Blend** suppresses the `(23..53 kHz)` high-noise $S[n]$ term smoothly in weak-signal conditions:

$$b_{\text{target}} = \operatorname{clip}\!\left(\frac{\text{C/N}_{\text{dB}} - 18.0}{14.0},\; 0,\; 1\right), \qquad b[k] = 0.70\, b[k-1] + 0.30\, b_{\text{target}}$$

$$\hat{L} = \frac{M + b\, S}{0.90}, \qquad \hat{R} = \frac{M - b\, S}{0.90}$$

### 3.6 Multi-Criteria Wave Lock, Ultrasonic Quieting & Squelch

1. **Envelope Coherence ($C_{\text{env}}$):** Constant-envelope FM maintains low amplitude variance relative to Rayleigh noise:
   $$C_{\text{env}} = \max\!\left(0,\; 1 - \min\!\left(1,\, \frac{\sigma_{|z_{\text{ch}}|}}{\mu_{|z_{\text{ch}}|}}\right)\right)$$
2. **Ultrasonic Quieting ($Q_{\text{dB}}$):** Measures noise power suppression in the out-of-band FM discriminator spectrum (`68..96 kHz` WBFM with unquieted reference $P_{\text{ref}} = 0.08$, or `5..8 kHz` NBFM with $P_{\text{ref}} = 0.10$):
   $$Q_{\text{dB}} = \max\!\left(0,\; 10\log_{10}\!\left(\frac{P_{\text{ref}}}{\max(P_{\text{ultra}},\, 10^{-12})}\right)\right)$$
3. **Composite Wave Score & Classification:**
   $$S_{\text{wave}} = 100\left(0.40\,\operatorname{sat}\!\left(\frac{\text{C/N}}{22}\right) + 0.30\,\operatorname{sat}\!\left(\frac{Q_{\text{dB}}}{18}\right) + 0.20\,\operatorname{sat}\!\left(\frac{C_{\text{env}} - 0.45}{0.45}\right) + 0.10\, s_{\text{mod}}\right)$$
   where $s_{\text{mod}} = 1.0$ if modulated (`stereo_locked` or $\text{dev}_{\text{RMS}} \ge 0.8\text{ kHz}$ WBFM / $0.25\text{ kHz}$ NBFM) else $0.4$. Detection requires $\text{C/N} \ge 6\text{ dB} \land (Q_{\text{dB}} \ge 2.5\text{ dB} \lor C_{\text{env}} \ge 0.62)$, separating **`LOCKED`** (modulated FM), **`CW/SPUR`** (unmodulated carrier with $\text{C/N} \ge 8\text{ dB}$), **`WEAK`**, and **`NO SIGNAL`**.
4. **Squelch Gate:** Opens on $\text{C/N} \ge \theta_{\text{sq}} \land (Q_{\text{dB}} \ge 2.0 \lor C_{\text{env}} \ge 0.58)$, closes with `1.5 dB` hysteresis ($\text{C/N} < \theta_{\text{sq}} - 1.5\text{ dB}$), and ramps smoothly over `5 ms` (`240` samples).

### 3.7 STFT Spectral Voice Denoiser, RBJ EQ, RMS AGC & Soft Limiter

`SpectralVoiceDenoiser` operates at $48\text{ kHz}$ with `n_fft = 480` (`10 ms`), `hop = 240` (`50%` overlap), and a periodic $\sqrt{\text{Hann}}$ analysis/synthesis window satisfying exact Constant Overlap-Add ($\sin^2 + \cos^2 = 1$). On the mid-channel power $P(m, k) = \frac{1}{4}|X_L + X_R|^2$:

$$\hat{N}(m, k) = (1 - \alpha)\, \hat{N}(m-1, k) + \alpha\, P(m, k), \qquad \alpha = \begin{cases} 0.14 & P / \hat{N} < 2.5 \\ 0.01 & \text{otherwise} \end{cases}$$

$$\gamma_{\text{post}}(m, k) = \max\!\left(\frac{P(m, k)}{1.8\, \hat{N}(m, k)} - 1,\; 0\right), \qquad \xi_{\text{DD}}(m, k) = 0.82\,\gamma_{\text{post}}(m-1, k) + 0.18\,\gamma_{\text{post}}(m, k)$$

$$G(m, k) = \operatorname{clip}\!\left(\frac{\xi_{\text{DD}}(m, k)}{1 + \xi_{\text{DD}}(m, k)},\; 0.15,\; 1.0\right), \qquad G_{\text{smooth}}(m, k) = 0.55\, G_{\text{smooth}}(m-1, k) + 0.45\, G(m, k)$$

`AudioDspChain` cascades the denoiser with 2nd-order Butterworth + RBJ peaking/low-shelf biquads (`voice` or `warm`), squelch-gated RMS AGC targeting `0.18` RMS (`-14.9 dBFS`, gain clamped to `[0.25, 6.3]`), and a true soft limiter $y = 0.95\,\tanh(x / 0.95)$ bounded strictly within $(-0.95, +0.95)$ (zero `±1.0` hard clipping).

### 3.8 Thermal Noise Link Budget, FM Processing Gain & `1 kHz` SINAD

At room temperature $T = 290\text{ K}$, $kTB_0 = -174\text{ dBm/Hz}$ (`SimulatedFmChannel` uses $\text{NF} = 4.0\text{ dB}$, `2.4 MSPS` ADC full-scale `12`-bit quantization $\text{SQNR} \approx 6.02(12) + 1.76 = 74.0\text{ dB}$):

| Quantity | WBFM ($\pm 75\text{ kHz}$, `200 kHz` IF) | NBFM ($\pm 5\text{ kHz}$, `12.5 kHz` IF) |
| --- | ---: | ---: |
| Thermal noise floor $N_{\text{ch}} = -174 + 10\log_{10}B_{\text{IF}} + \text{NF}$ | **`-116.99 dBm`** | **`-129.03 dBm`** |
| Carrier $P_{\text{RX}} = -80\text{ dBm}$ ideal RF $C/N$ | **`+36.99 dB`** | **`+49.03 dB`** |
| Modulation index $\beta = \Delta f_{\text{tone}} / f_m$ (`1 kHz` test tone) | $22.5\text{ kHz} / 1\text{ kHz} = 22.5$ | $3.0\text{ kHz} / 1\text{ kHz} = 3.0$ |
| Audio bandwidth $W$ | `50..15,000 Hz` | `300..3,400 Hz` |
| Theoretical FM SNR gain over $C/N$: $3\beta^2 \frac{B_{\text{IF}}}{2W}$ (+ `10.17 dB` for `50 us` de-emph) | $\approx +41.3\text{ dB}$ (ADC/disc ceiling ~`65..78 dB`) | $\approx +16.9\text{ dB}$ |

`AudioSinadAnalyzer` evaluates a `12,000`-sample (`250 ms`) Hann-windowed `rfft` inside `[f_lo, f_hi]`, separating fundamental power $P_{\text{fund}}$ (`±25 Hz` around peak near $f_{\text{tone}}$) from noise+distortion $P_{\text{N+D}}$ and harmonics $h = 2..5$:

$$\text{SINAD}_{\text{dB}} = 10\log_{10}\!\left(\frac{P_{\text{fund}} + P_{\text{N+D}}}{P_{\text{N+D}}}\right), \qquad \text{SNR}_{\text{dB}} = 10\log_{10}\!\left(\frac{P_{\text{fund}}}{P_{\text{N+D}}}\right), \qquad \text{THD}(\%) = 100\sqrt{\frac{\sum_{h=2}^{5} P_h}{P_{\text{fund}}}}$$

### 3.9 Mathematical Proof: PL `bypass` (`host_sw`) vs. PL `dfe_rf` (`pl_dfe`) Split DSP & Optimizations

In a Zero-IF / Low-IF AD9361 quadrature front end tuned to $f_{\text{LO}} = f_c - f_{\text{IF}}$ ($f_{\text{IF}} = +250\text{ kHz}$, $f_{s,\text{RF}} = 2.4\text{ MSPS}$), LO self-mixing and ADC offset inject a complex DC bias $d_0 = d_I + j d_Q$ into the `12`-bit stream $x_{\text{ADC}}[n] = x_{\text{sig}}[n] + w[n] + d_0$. Cascading both an aggressive hardware high-pass filter and a host DC blocker is redundant; `FmDemodulator` separates the two physical modes cleanly via `pl_dc_active` (`'pl_dfe'` vs `'host_sw'`).

#### A. Path 1 — PL `dfe_rf` Active (`pl_dc_active = True`, `CTRL = 0x00000066`, `shift_k = k`)

In hardware (`projects/fpga-platform/rtl/user_slot/dfe_dc_blocker.v`), each I/Q rail runs a pipelined 26-bit accumulator and `k_clamped = clip(shift_k, 4, 14)`:

$$y_{\text{PL}}[n] = x_{\text{ADC}}[n] - \hat{d}_{\text{PL}}[n], \qquad \hat{d}_{\text{PL}}[n+1] = \hat{d}_{\text{PL}}[n] + 2^{-k} y_{\text{PL}}[n]$$

Eliminating $\hat{d}_{\text{PL}}[n]$ yields $y_{\text{PL}}[n] - y_{\text{PL}}[n-1] + 2^{-k} y_{\text{PL}}[n-1] = x_{\text{ADC}}[n] - x_{\text{ADC}}[n-1]$, whose exact $Z$-transform transfer function is:

$$H_{\text{PL}}(z) = \frac{1 - z^{-1}}{1 - (1 - 2^{-k}) z^{-1}}$$

1. **Unconditional Stability & Zero Steady-State DC Gain:** Since $k \in [4, 14] \implies 0 < 1 - 2^{-k} < 1$, the single pole $z_p = 1 - 2^{-k}$ lies strictly inside the unit circle ($|z_p| < 1$, BIBO stable), while the zero at $z = 1$ enforces $H_{\text{PL}}(e^{j0}) = 0$ (measured hardware residual DC collapses from `2.094 LSB` to `0.013 LSB`, **`-44.1 dB`**).
2. **`-3 dB` Cutoff Frequency & Low-IF Passband Transparency:** Setting $|H_{\text{PL}}(e^{j\omega_c})|^2 = \frac{1}{2}$ for $\alpha = 2^{-k} \ll 1$ gives $2\sin(\omega_c / 2) \approx \alpha$, so for $k = 6$ ($\alpha = 1/64$) at $f_{s,\text{RF}} = 2.4\text{ MSPS}$:
   $$f_{c,\text{PL}} \approx \frac{f_{s,\text{RF}}}{2\pi \cdot 2^k} = \frac{2,400,000}{2\pi \cdot 64} \approx 5,968.3\text{ Hz}$$
   Because the Low-IF FM carrier sits at $f_{\text{IF}} = 250\text{ kHz}$ ($\pm 110\text{ kHz}$ WBFM span $\in [140, 360]\text{ kHz}$), the amplitude droop at center frequency is:
   $$20\log_{10}|H_{\text{PL}}(e^{j2\pi f_{\text{IF}} / f_{s,\text{RF}}})| \approx -10\log_{10}\!\left(1 + \left(\frac{f_{c,\text{PL}}}{f_{\text{IF}}}\right)^2\right) = -0.00247\text{ dB}$$
   (**$< 0.008\text{ dB}$ droop even at the $140\text{ kHz}$ lower band edge**).
3. **Optional 2x2 RX IQ Imbalance Correction (`dfe_iq_comp.v`):** Signed `Q2.14` fixed-point matrix
   $$\begin{bmatrix} I_{\text{out}} \\ Q_{\text{out}} \end{bmatrix} = \operatorname{sat}_{12}\!\left(\left\lfloor 2^{-14} \begin{bmatrix} g_I & 0 \\ c_\phi & g_Q \end{bmatrix} \begin{bmatrix} I_{\text{in}} \\ Q_{\text{in}} \end{bmatrix} + \frac{1}{2} \right\rfloor\right)$$
   runs inline in fixed **7 `l_clk` cycles** (matched identically to `RX_BYPASS=1`), and the host disables `sw_dc_blocker` completely (`x_clean = x_raw`), lowering `demodulate_block` CPU cost from `3.174 ms` (`host_sw`) down to **`2.607 ms` (`pl_dfe`)**.

#### B. Path 2 — PL `bypass` (`pl_dc_active = False`, `CTRL = 0x00000083` or Stock Firmware)

When `dfe_rf` is bypassed (`y_{\text{PL}}[n] = x_{\text{ADC}}[n]`), `FmDemodulator` enables `sw_dc_blocker` (`dc_mode = 'host_sw'`) over consecutive $M = 48,000$-sample (`20 ms`) blocks ($f_{\text{blk}} = 50\text{ Hz}$, $\alpha_{\text{dc}} = 0.20$):

$$\bar{x}[m] = \frac{1}{M}\sum_{n=0}^{M-1} x_{\text{raw}}[mM + n], \qquad \hat{d}_0[m] = (1 - \alpha_{\text{dc}})\hat{d}_0[m-1] + \alpha_{\text{dc}}\bar{x}[m], \qquad x_{\text{clean}}[n] = x_{\text{raw}}[n] - \hat{d}_0[m]$$

1. **Zero Unbiased DC Error & Ultra-Narrow Corner:** In the block-rate $z_{\text{blk}}$-domain, $\hat{D}_0(z_{\text{blk}}) = \frac{\alpha_{\text{dc}}}{1 - (1-\alpha_{\text{dc}})z_{\text{blk}}^{-1}}\bar{X}(z_{\text{blk}})$ gives unit DC gain at $z_{\text{blk}} = 1 \implies \mathbb{E}[\hat{d}_0] = d_0$, with effective corner $f_{c,\text{host}} \approx \frac{\alpha_{\text{dc}} f_{\text{blk}}}{2\pi(1 - \alpha_{\text{dc}}/2)} \approx 1.77\text{ Hz}$.
2. **Orthogonality to the $+250\text{ kHz}$ Low-IF Signal & Negligible Variance:** Over $M = 48,000$ samples ($T_{\text{blk}} = 20\text{ ms}$), the $+250\text{ kHz}$ Low-IF center executes $M f_{\text{IF}} / f_{s,\text{RF}} = 5,000$ full RF cycles per block (and $\ge 3,500$ cycles even at worst-case $-75\text{ kHz}$ FM deviation), bounding carrier leakage into $\bar{x}[m]$ below $\frac{1}{3500\pi} \approx -80.8\text{ dB}$, while circular white noise variance of the DC estimate is suppressed by:
   $$\operatorname{Var}(\hat{d}_0) = \frac{\alpha_{\text{dc}}}{2 - \alpha_{\text{dc}}}\,\frac{\sigma_w^2}{M} = \frac{0.20}{1.80 \cdot 48,000}\,\sigma_w^2 \approx 2.31\times 10^{-6}\,\sigma_w^2 \quad (-56.4\text{ dB})$$
   Thus **`host_sw`** eliminates Zero-IF LO DC cleanly on stock hardware for `+0.57 ms/block` overhead, while **`pl_dfe`** moves LO DC + IQ tracking to `2.4 MSPS` fixed-point logic so fast thermal/gain steps track at `~6 kHz` with zero host DC cost.

#### C. Adaptive Auto-IF Bandwidth & Cached Geometric NCO Optimization

1. **Dynamic Auto-IF Bandwidth (`if_bw='auto'`):** Under weak WBFM reception (`C/N < 12 dB`), `_update_auto_wbfm_if_bw` narrows the 65-tap IF FIR cutoff from `110 kHz` (`220 kHz` DSB) -> `85 kHz` (`< 16.5 dB`) -> `65 kHz` (`130 kHz` DSB, `< 12.0 dB` with `>= 2.5 dB` hysteresis and `15`-block dwell, preserving length-65 filter state `_zi_wbfm_ch` without transient clicks). By linearity of $P_{\text{noise,ch}} \propto \text{ENBW}$ (Eq. 3.2):
   $$\Delta\text{C/N} = 10\log_{10}\!\left(\frac{\text{ENBW}_{110\text{k}}}{\text{ENBW}_{65\text{k}}}\right) \approx +2.3\text{ dB}$$
   improving `12 dB SINAD` WBFM sensitivity from `-113.84 dBm` to **`-115.52 dBm`** (`+1.68 dB` measured in Benchmark 1).
2. **Cached Geometric NCO & True Bounded Limiter:** Using $e^{j(\phi_0 + \Delta\phi\cdot n)} = e^{j\phi_0} e^{j\Delta\phi\cdot n}$ avoids recomputing `48,000` trig evaluations per steady block (`< 1e-13` exact phase equivalence). Downstream, changing `AudioDspChain` from $0.95\tanh(0.95x)/\tanh(0.95)$ (asymptote `1.284`, which clipped at `±1.0`) to $y = 0.95\,\tanh(x / 0.95)$ preserves exact unit small-signal gain $\frac{dy}{dx}\big|_{x=0} = 1$ while bounding $|y| < 0.95 < 1.0$ unconditionally.

---

## 4. Receiver Simulation Methodology & Verified Results

To verify [`RX/fm_rx.py`](../RX/fm_rx.py) and [`fm_radio_common.py`](../fm_radio_common.py) reproducibly without RF hardware, [`sim/simulate_fm_radio.py`](../sim/simulate_fm_radio.py) synthesizes calibrated test-generator FM RF waveforms (`FmModulator` + `SimulatedFmChannel` + `MultiStationSimSource`) and evaluates the complete receiver DSP chain across six quantitative benchmarks.

![FM Radio Receiver DSP Simulation Curves](assets/fm_sim_curves.svg)

### 4.1 WBFM & NBFM Sensitivity Sweep (`-130..-60 dBm`)

Parameters: `SimulatedFmChannel(rx_gain_db=55.0, cal_offset_db=1.0, nf_db=4.0, cfo_hz=1200.0, dc_offset_dbfs=-38.0, quantize_12bit=True)`, `1 kHz` tone at `22.5 kHz` dev (`WBFM`, `50 us`) and `3.0 kHz` dev (`NBFM`, `0` emphasis).

| Input $P_{\text{RX}}$ (dBm) | WBFM Est. $P$ (dBm) | WBFM $C/N$ (dB) | WBFM SINAD (dB) | WBFM Quieting (dB) | WBFM State | NBFM Est. $P$ (dBm) | NBFM $C/N$ (dB) | NBFM SINAD (dB) | NBFM State |
| ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | --- |
| `-130.0` | `-116.88` | `-30.29` | `0.04` | `0.41` | `NO SIGNAL` | `-130.28` | `-1.13` | `0.95` | `NO SIGNAL` |
| `-125.0` | `-116.45` | `-8.39` | `0.19` | `0.77` | `NO SIGNAL` | `-125.11` | `4.03` | `6.28` | `WEAK` |
| `-120.0` | `-120.14` | `-3.09` | `1.66` | `1.34` | `NO SIGNAL` | `-120.05` | `9.11` | `16.08` | `LOCKED` |
| `-115.0` | `-115.07` | `1.94` | `8.05` | `3.58` | `NO SIGNAL` | `-115.03` | `14.09` | `21.07` | `LOCKED` |
| `-110.0` | `-110.03` | `7.01` | `25.08` | `8.39` | `LOCKED` | `-110.02` | `19.11` | `26.09` | `LOCKED` |
| `-105.0` | `-105.02` | `12.00` | `39.64` | `13.67` | `LOCKED` | `-105.01` | `24.12` | `31.05` | `LOCKED` |
| `-100.0` | `-100.01` | `17.00` | `44.72` | `18.75` | `LOCKED` | `-100.01` | `29.15` | `35.95` | `LOCKED` |
| `-90.0` | `-90.01` | `27.05` | `54.73` | `28.77` | `LOCKED` | `-90.00` | `39.15` | `45.32` | `LOCKED` |
| **`-80.0`** | **`-80.01`** | **`37.02`** | **`64.60`** | **`38.75`** | **`LOCKED`** | **`-80.00`** | **`49.14`** | **`50.77`** | **`LOCKED`** |
| `-70.0` | `-70.01` | `47.04` | `73.53` | `48.78` | `LOCKED` | `-70.00` | `59.15` | `52.18` | `LOCKED` |
| `-60.0` | `-60.01` | `57.01` | `78.43` | `58.75` | `LOCKED` | `-60.00` | `69.16` | `52.37` | `LOCKED` |

- **Extracted sensitivity thresholds:**
  - **WBFM:** `12 dB` SINAD @ **`-115.52 dBm`**, `20 dB` SINAD @ **`-113.11 dBm`** (adaptive auto-IF BW adds `+1.68 dB` sensitivity margin below `12 dB` C/N over fixed `220 kHz` IF).
  - **NBFM:** `12 dB` SINAD @ **`-122.08 dBm`**, `20 dB` SINAD @ **`-116.07 dBm`** (`6.56 dB` better `12 dB` SINAD sensitivity than adaptive WBFM due to `12.5 kHz` noise bandwidth).
  - **Noise floor calibration:** Measured `noise_floor_dbm` averages `-117.03 dBm` (WBFM) and `-129.15 dBm` (NBFM), matching theoretical `kTB + NF` within `0.12 dB`.

### 4.2 Stereo MPX Pilot Lock, Channel Separation & Auto Hi-Blend

L-only `1 kHz` stereo tone (`-105..-72 dBm`):

| Input $P_{\text{RX}}$ (dBm) | $C/N$ (dB) | Pilot (dB) | Auto Blend (%) | Auto L/R Sep (dB) | Forced Stereo Sep (dB) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| `-105.0` | `11.60` | `-21.04` | `0.0%` | `0.00` | `22.82` |
| `-99.0` | `17.57` | `-21.06` | `0.0%` | `0.00` | `26.16` |
| `-96.0` | `20.57` | `-21.06` | `18.4%` | `3.00` | `27.08` |
| `-93.0` | `23.60` | `-21.06` | `40.1%` | `6.77` | `27.64` |
| `-90.0` | `26.57` | `-21.06` | `61.4%` | `11.19` | `27.94` |
| `-87.0` | `29.61` | `-21.06` | `83.0%` | `17.63` | `28.10` |
| `-84.0` | `32.60` | `-21.06` | `99.9%` | `28.07` | `28.19` |
| `-72.0` | `44.57` | `-21.06` | `99.9%` | `28.15` | `28.27` |

### 4.3 Pre/De-Emphasis Flatness, Filter Rejection, AFC, Voice DSP & Band Scanner

| Benchmark | Measured Result | Gate |
| --- | --- | --- |
| **3. Emphasis & MPX Filters** | `50 us` end-to-end `100 Hz..10 kHz` error `<= 0.096 dB` (`-2.49 dB @ 14 kHz` from `15 kHz` LPF skirt); `75 us` `<= 0.153 dB`; 8th-order Elliptic MPX LPF **`-59.91 dB @ 19 kHz`**, **`-70.03 dB @ 23 kHz`**. | **PASS** |
| **4. Pre-Filter Digital AFC** | WBFM (`+30 kHz` CFO, `110 kHz` IF @ `-85 dBm`): AFC locks to **`30,000.0 Hz`**, SINAD improves **`46.87 -> 54.01 dB`**; NBFM (`+4 kHz` CFO, `12.5 kHz` IF @ `-95 dBm`): AFC locks to **`3,999.9 Hz`**, SINAD improves **`18.76 -> 40.47 dB`**. | **PASS** |
| **5. Voice DSP & Click Blanker** | `AudioDspChain(profile='voice', nr=True, agc=True)` @ `-97 dBm`: mean STFT NR **`8.49 dB`**, AGC **`+7.65 dB`**; impulsive phase-click stress @ `-85 dBm`: blanker catches **`102`** spikes, interpolates across clean neighbors (`|mpx| <= 1.38`), improves SINAD **`26.85 -> 32.81 dB`**. | **PASS** |
| **6. Two-Stage Band Scanner** | Locks **`91.0 MHz`** (`-71.98 dBm`, `47.45 dB C/N`, stereo), **`99.9 MHz`** (`-77.98 dBm`, `41.51 dB C/N`, stereo), **`104.5 MHz`** (`-84.00 dBm`, `35.21 dB C/N`, mono); correctly flags and rejects adjacent **`100.0 MHz`** unmodulated carrier (`CW/SPUR`, `rms_dev=0.12 kHz`). | **PASS** |

---

## 5. Hardware, DSP, UI & Telemetry Field-by-Field Mapping

This section documents every hardware register, DSP state dictionary key, and output field implemented across [`fm_radio_common.py`](../fm_radio_common.py) and [`RX/fm_rx.py`](../RX/fm_rx.py), linking each field directly to the equations in Section 3.

### 5.1 Zynq-7020 PL & AD9361 IIO Attributes (`PlutoFmRxDevice`)

| Component / Attribute | Address / IIO Attr | Programmed Value | Engineering Purpose |
| --- | --- | --- | --- |
| `ad9361-phy / voltage0` | `filter_fir_en` | `False` | Uses internal half-band/decimation chain without custom RX FIR load (`>= 2.083334 MSPS` minimum). |
| `ad9361-phy / voltage0` | `sampling_frequency` | `2400000` (`2.4 MSPS`) | Integer multiple (`50x`) of `48 kHz` audio (`48,000` complex samples per `20 ms` block). |
| `ad9361-phy / voltage0` | `rf_bandwidth` | `1800000` (`1.8 MHz`) | Analog baseband filter flat across `+250 kHz` Low-IF channel and `±750 kHz` wideband noise span. |
| `ad9361-phy / voltage0` | `gain_control_mode` | `manual` / `slow_attack` | `manual` locks RF gain for `-80 dBm` power sweeps; `slow_attack` tracks fluctuating broadcast signals. |
| `ad9361-phy / voltage0` | `hardwaregain` / `rssi` | `-3..73 dB` / float dB | Polled at `0.5 Hz` (`100` blocks / `2.0 s`) inside `IioReaderThread`. Note hardware `rssi` is total broadband `1.8 MHz` power, distinct from narrow-channel `est_rf_power_dbm`. |
| `ad9361-phy / altvoltage0` | `frequency` (RX LO) | `round(freq_hz - 250_000)` | Shifts target station to `+250 kHz` IF so `0 Hz` LO DC spike sits outside the FM channel passband. |
| `cf-ad9361-lpc` | `voltage0`, `voltage1` | `8` kernel buffers x `48,000` | Captures interleaved `<i2` I/Q via zero-copy mmap view converted by `int16 * (1 / 2048.0) -> complex64` (`12`-bit signed full scale = `±2048`). |
| `user_slot_0` CSR (SSH) | `0x43C0000C`, `0x50`, `0x90` | `0x83`, `0x01`, `0x00` | Cleared when `--ensure-pl-bypass` is passed so raw ADI AD9361 data bypasses custom PL cores. |

### 5.2 `FmDemodulator.demodulate_block` Return Dictionary (`meta`)

| Key in `meta` | Type / Unit | Eq. Ref | Exact Computation & Role |
| --- | --- | --- | --- |
| `est_rf_power_dbm` | `float` (dBm) | Eq. (3.2) | $10\log_{10}(P_{\text{sig,ch}}) - G_{\text{RX}} + C_{\text{cal}}$ after subtracting $P_{\text{noise,ch}}$. |
| `noise_floor_dbm` | `float` (dBm) | Eq. (3.2) | $10\log_{10}(P_{\text{noise,ch}}) - G_{\text{RX}} + C_{\text{cal}}$ using `±750 kHz` 20th-percentile bin scaled to filter `ENBW`. |
| `ch_power_dbfs` | `float` (dBFS) | Eq. (3.2) | Total in-channel digital power $10\log_{10}(P_{\text{tot,ch}})$ before subtracting noise and calibration offset. |
| `cnr_db` | `float` (dB) | Eq. (3.2) | In-channel Carrier-to-Noise ratio $10\log_{10}(P_{\text{sig,ch}} / P_{\text{noise,ch}})$. |
| `quieting_db` | `float` (dB) | Eq. (3.6) | Ultrasonic discriminator noise suppression in `68..96 kHz` (WBFM) or `5..8 kHz` (NBFM). |
| `env_coherence` | `float` (`0..1`) | Eq. (3.6) | $\max(0, 1 - \sigma_{ | z_{\text{ch}} | } / \mu_{ | z_{\text{ch}} | })$, separating constant-envelope FM/CW from Rayleigh noise. |
| `is_modulated` | `bool` | Eq. (3.6) | `True` if `stereo_locked` or `rms_dev_khz >= 0.8` (`wbfm`) / `0.25` (`nbfm`). Distinguishes stations from CW spurs. |
| `wave_score` | `float` (`0..100`) | Eq. (3.6) | Weighted heuristic combining `C/N` (40%), quieting (30%), envelope coherence (20%), and modulation flag (10%). |
| `wave_detected` | `bool` | Eq. (3.6) | `True` when `cnr_db >= 6.0` AND (`quieting_db >= 2.5` OR `env_coherence >= 0.62`). |
| `wave_state` | `str` | Eq. (3.6) | State machine output: `"LOCKED"`, `"CW/SPUR"`, `"WEAK"`, or `"NO SIGNAL"`. |
| `cfo_hz` | `float` (Hz) | Eq. (3.3) | Total carrier offset `afc_hz + residual_cfo_hz` relative to `freq_hz`. |
| `afc_hz` | `float` (Hz) | Eq. (3.3) | Current pre-filter Low-IF NCO accumulator, bounded within `±75 kHz` (WBFM) or `±6 kHz` (NBFM). |
| `peak_dev_khz` | `float` (kHz) | Eq. (3.3) | 99.5th-percentile of ` | mpx | `scaled by $\Delta f_{\max} / 1000$ (`75.0` WBFM, `5.0` NBFM). |
| `rms_dev_khz` | `float` (kHz) | Eq. (3.3) | Block RMS of `mpx` scaled by $\Delta f_{\max} / 1000$. |
| `pilot_db` | `float` (dBc) | Eq. (3.5) | Recovered `19 kHz` pilot magnitude $20\log_{10} A_{\text{pilot}}$ (`-20.9 dBc` nominal stereo; `-90.0` in NBFM). |
| `stereo_locked` | `bool` | Eq. (3.5) | `True` when `wbfm` is enabled and `A_pilot > 0.025` (`-32.04 dBc`). |
| `stereo_blend_pct` | `float` (`0..100%`) | Eq. (3.5) | Instantaneous `L-R` stereo mixing weight $100 \cdot b[k]$ (`0%` = pure mono, `100%` = full stereo). |
| `blanked_spikes` | `int` | — | Count of discriminator output samples exceeding ` | mpx | > 1.38` and linearly interpolated across clean neighbors when Click Blanker is on. |
| `if_bw_hz` | `float` (Hz) | Eq. (3.2) | Exact Equivalent Noise Bandwidth (`ENBW`) of the active IF channel FIR filter in Hz. |
| `squelch_open` | `bool` | Eq. (3.6) | Current hysteresis squelch state (`True` gates a `5 ms` ramp to `1.0`, `False` ramps down to `0.0`). |
| `z_if480`, `z_ch`, `mpx` | `ndarray` | — | Complex `480 kSPS` pre-channel IF, filtered channel `I/Q` phasors (`z_ch`), and normalized real discriminator MPX signal (`mpx`) used by GUI spectrum/phasor plots. |

### 5.3 `AudioDspChain`, `AudioSinadAnalyzer` & `FmBandScanner` Output Fields

- **`AudioDspChain.process()` stats (`dsp_m`):**
  - `nr_db` (`float`, dB): Mean block-wide attenuation `-20*log10(mean_gain)` applied by `SpectralVoiceDenoiser` (`0.0 dB` when `--no-nr`).
  - `agc_db` (`float`, dB): Current RMS AGC gain `20*log10(agc_gain)` (`0.0 dB` when `--no-audio-agc`, clamped `-6.0..+16.0 dB`).
- **`AudioSinadAnalyzer.measure()` stats (`sinad_m`):**
  - Evaluated on **pre-Voice-DSP** demodulated stereo audio (`raw_audio_lr`) averaged `(L+R)/2` over the most recent `12,000` samples (`250 ms`), windowed with Hann and inspected within `[50, 15000] Hz` (WBFM) or `[300, 3400] Hz` (NBFM):
  - `sinad_db`, `snr_db`, `thd_pct`, `tone_hz` (Hz peak nearest `--test-tone-hz`), `audio_rms_dbfs` ($20\log_{10}\text{rms}$), `freqs_hz`, and `spec_db`.
- **`FmBandScanner.scan_band()` hit dictionary (`st`):**
  - Each verified station in the returned sorted list carries `freq_hz`, `est_rf_power_dbm`, `cnr_db`, `quieting_db`, `env_coherence`, `wave_score`, `wave_state`, `cfo_hz`, and `stereo_locked`, allowing both headless CLI printouts and GUI `Stations` dropdown entries to sort and display calibrated signal metrics without retuning a second time.

---

## 6. Worked Numerical Example on Live `95.6 MHz` VOH FM Capture

Using real Snapshot `idx = 15` (`t = 75.57 s`, matching [Tab 1 GUI capture](assets/fm_gui_tab1_rf_phasor.png)) and Snapshot `idx = 29` (`t = 145.83 s`, matching [Tab 2 GUI capture](assets/fm_gui_tab2_mpx_audio.png)) from the 3-minute live capture ([`fm-95.6mhz-3min-noise-analysis.md`](fm-95.6mhz-3min-noise-analysis.md)) on **PlutoSky `ip:192.168.5.201`** (`rx_gain = 60.0 dB`, `cal_offset = 1.0 dB`):

### 6.1 Carson Bandwidth (Eq. 3.1)
For broadcast stereo WBFM ($\Delta f_{\max} = 75\text{ kHz}$, $W = 53\text{ kHz}$ MPX top):
$$B_{\text{Carson}} = 2(\Delta f_{\max} + W) = 2(75 + 53) = 256\text{ kHz}, \qquad \text{mono audio }(W = 15\text{ kHz}) \implies B_{\text{Carson}} = 180\text{ kHz}$$
With actual IF filter `ENBW = 213,692.38 Hz` (`213.7 kHz`), `95.6 MHz` passes both mono and first-order stereo sidebands cleanly without `±200 kHz` adjacent spillover.

### 6.2 Low-IF 20th-Percentile Noise, `C/N`, and Calibrated RF Power (Eq. 3.2)
On Snapshot `15` (`N_FFT = 4096` Hann over `f_s = 2.4 MSPS`, bin width $\Delta f_{\text{bin}} = 2{,}400{,}000 / 4096 = 585.938\text{ Hz}$, guard mask $\mathcal{G}$ has $2{,}093$ valid bins outside `|f| <= 12 kHz` and `|f - (250k + 61.7)| <= 125 kHz`):
1. Measured 20th-percentile bin power inside $\mathcal{G}$: $y_{0.20} = 3.0611 \times 10^{-6}$ (`-55.14 dBFS/bin`).
2. Exponential scale-to-mean correction:
   $$\hat{\mu}_{\text{bin}} = \frac{3.0611 \times 10^{-6}}{0.22314355} = 1.3718 \times 10^{-5}$$
3. Integrate across channel FIR `ENBW = 213,692.38 Hz`:
   $$P_{\text{noise,ch}} = 1.3718 \times 10^{-5} \times \frac{213{,}692.38}{585.938} = 5.0030 \times 10^{-3} \;(-23.01\text{ dBFS})$$
4. With measured filtered channel power $P_{\text{tot,ch}} = 1.4803 \times 10^{-1}$ (`-8.30 dBFS`):
   $$P_{\text{sig,ch}} = 0.14803 - 0.005003 = 0.14303\;(-8.45\text{ dBFS})$$
5. Instantaneous block `C/N` and calibrated RF power ($G_{\text{RX}} = 60.0\text{ dB}, C_{\text{cal}} = +1.0\text{ dB}$):
   $$\text{C/N}_{\text{block}} = 10\log_{10}\!\left(\frac{0.14303}{0.005003}\right) = \mathbf{14.56\text{ dB}}$$
   $$\hat{P}_{\text{RX}} = 10\log_{10}(0.14303) - 60.0 + 1.0 = -8.45 - 59.0 = \mathbf{-67.45\text{ dBm}}$$
*(After `0.65/0.35` EMA noise-floor smoothing from adjacent blocks, the live telemetry row at `t = 75.57 s` reports `noise_floor = -83.51 dBm`, `est_rf_power = -67.40 dBm`, and `C/N = 16.12 dB`.)*

### 6.3 Polar Discriminator & De-Emphasis Gain (Eq. 3.3 – 3.4)
- At IF sample $n = 1000$ (`480 kSPS`) of Snapshot `15`: $z_{\text{ch}}[999] = -0.03791 - j0.14911$, $z_{\text{ch}}[1000] = 0.05298 - j0.15319$:
  $$z_{\text{ch}}[n]\, z_{\text{ch}}^*[n-1] = 0.020834 + j0.013707, \qquad \arg = \operatorname{atan2}(0.013707, 0.020834) = +0.58190\text{ rad}$$
  $$f_{\text{inst}}[n] = \frac{480{,}000}{2\pi}(+0.58190) = \mathbf{+44{,}454.0\text{ Hz}}$$
- Subtracting carrier CFO (`+2,182 Hz` total, with `afc_hz = +61.7 Hz` pre-filter NCO offset) and dividing by $\Delta f_{\max} = 75\text{ kHz}$ gives normalized MPX sample $m[n] \approx +0.564$.
- For `50 us` de-emphasis over $W = 15\text{ kHz}$, $x = 2\pi W\tau = 4.7124$, giving parabolic noise reduction:
  $$G_{\text{de}} = \frac{4.7124^3 / 3}{4.7124 - \arctan(4.7124)} = \frac{34.881}{3.3507} = 10.410 \;\;(\mathbf{10.17\text{ dB}})$$

### 6.4 `19 kHz` Stereo Pilot Lock & Auto Hi-Blend (Eq. 3.5)
- On Snapshot `15` (`t = 75.57 s`), coherent `150 Hz`-filtered baseband pilot magnitude averages $A_{\text{pilot}} = 0.09197$:
  $$\text{pilot\_dB} = 20\log_{10}(0.09197) = \mathbf{-20.73\text{ dBc}} > -32.04\text{ dBc} \implies \text{stereo\_locked} = \text{True}$$
- On both Snapshot `15` (`C/N = 16.12 dB`) and Snapshot `29` (`C/N = 12.64 dB`, $A_{\text{pilot}} = 0.08450 \Rightarrow \mathbf{-21.46\text{ dBc}}$):
  $$b_{\text{target}} = \operatorname{clip}\!\left(\frac{16.12 - 18.0}{14.0},\; 0,\; 1\right) = \mathbf{0.000\;(0\%)}$$
  Thus `Auto Hi-Blend` automatically outputs $\hat{L} = \hat{R} = M / 0.90$ (`mono`), preventing `23..53 kHz` `L-R` noise amplification while the `19 kHz` pilot lock indicator stays green.

### 6.5 Multi-Criteria Wave Lock & Squelch (Eq. 3.6)
On Snapshot `15` (`t = 75.57 s`):
1. **Envelope Coherence:** $\mu_{|z_{\text{ch}}|} = 0.36053$, $\sigma_{|z_{\text{ch}}|} = 0.13435 \implies C_{\text{env}} = 1 - \frac{0.13435}{0.36053} = \mathbf{0.6274}$ (telemetry row with inter-block state: `0.6321`).
2. **Ultrasonic Quieting (`2048`-pt Hann `rfft` over `68..96 kHz`):** Measured $P_{\text{ultra}} = 0.010664$ vs unquieted $P_{\text{ref}} = 0.08$:
   $$Q_{\text{dB}} = 10\log_{10}\!\left(\frac{0.08}{0.010664}\right) = \mathbf{8.75\text{ dB}}$$
3. **Wave Score (`C/N = 16.12`, `Q = 8.75`, `C_env = 0.6321`, `rms_dev = 41.59 kHz >= 0.8` -> $s_{\text{mod}} = 1$):**
   $$S_{\text{wave}} = 100\left(0.40\cdot\frac{16.12}{22} + 0.30\cdot\frac{8.75}{18} + 0.20\cdot\frac{0.6321 - 0.45}{0.45} + 0.10\cdot 1.0\right) = 100(0.2931 + 0.1458 + 0.0809 + 0.10) = \mathbf{61.98\%}$$
   Since `C/N >= 6 dB`, `Q >= 2.5 dB` (`C_env >= 0.62`), and `is_modulated = True`, `wave_state` classifies cleanly as **`LOCKED`** and `squelch_open = True`.

### 6.6 `10 ms` STFT Spectral Voice Denoiser (Eq. 3.7)
Running `SpectralVoiceDenoiser` (`n_fft = 480`, `hop = 240`, `gamma_floor = 0.15`) on the captured `95.6 MHz` `48 kHz` audio stream through block `1500` (`t = 30 s`, where instantaneous voice energy pauses between phrases):
- At `1.5 kHz` (bin $k = 15$): tracked background noise floor $\hat{N}(m, 15) = 5.1959$ with momentary pause gain $G_{\text{smooth}}(m, 15) = \mathbf{0.1572}$ (`-16.07 dB` near floor `-16.5 dB`), rising smoothly to $G \approx 0.999$ (`-0.01 dB`) during strong voiced formants (`P/N ~ 1865`), yielding an average broadband attenuation across that block of **`5.37 dB`** (and **`7.04 dB` mean** across the full 3-minute capture).

### 5.4 Complete GUI Control, Ribbon, Card & Plot Field Reference (`RX/fm_rx.py`)

#### Top Control Bar — Row 1 (RF Tuning, Scanner & Hardware Session)

| Field | Range / Values | Default | Role & Internal Effect |
| --- | --- | --- | --- |
| `Freq:` | `70.000..6000.000 MHz` (`0.1` step) | `100.000 MHz` | Tunes AD9361 LO to `f_c - 250 kHz` (Low-IF) and resets `_afc_offset_hz` (`demod.reset_afc()`). |
| `◀ Seek` / `Seek ▶` | Button | Idle-enabled | Scans down/up across `[--scan-start, --scan-stop]`, skipping `CW/SPUR` unless `--include-spurs` is set, and jumps to next `LOCKED` station. |
| `Scan Band` | Button | Idle-enabled | Runs background `FmBandScanner.scan_band()` sweep and populates `Stations` combo box. |
| `Stations` | Dropdown | Local presets | Pre-populated (`87.7 / 91.0 / 95.6 / 99.9 MHz`); replaced dynamically by scan hits (`Freq \| C/N dB \| Q dB [STATE]`). |
| `Mode:` | `wbfm`, `nbfm` | `wbfm` | Switches deviation (`±75` vs `±5 kHz`), disc rate (`480` vs `48 kSPS`), de-emphasis (`50 us` vs `0`), and SINAD band (`50..15k` vs `300..3.4k`). |
| `AGC:` | `manual`, `slow_attack` | `manual` | Sets `ad9361-phy/voltage0/gain_control_mode`. Use `manual` for `-80 dBm` calibration; `slow_attack` for varying OTA stations. |
| `RX Gain:` | `-3.0..73.0 dB` (`1.0` step) | `50.0 dB` | Sets `hardwaregain` in `manual` mode; displays readback in `slow_attack`. |
| `Squelch:` | `-100.0..40.0 dB C/N` | `6.0 dB C/N` | Audio gate threshold (requires `cnr_db >= threshold` and quiet/coherent signal, `1.5 dB` hysteresis). Set `-100` to force open. |
| `Cal:` | `-40.0..40.0 dB cal` | `1.0 dB` | Calibration constant $C_{\text{cal}}$ aligning AD9361 `0 dBFS` with RX SMA input dBm ($\hat{P}_{\text{RX}} = P_{\text{sig,dBFS}} - G_{\text{RX}} + C_{\text{cal}}$). |
| `Mute` | Checkbox | Unchecked | Mutes local speaker and flushes `LocalAudioPlayer` deque; does not alter SINAD, UDP stream, or WAV recording. |
| `Quit (Ctrl+Q)` | Button | Active | Cancels blocking `iio_buffer_refill` waits, joins RX worker, closes sockets/WAV, and exits cleanly. |

#### Top Control Bar — Row 2 (Voice Enhancement & DSP Switches)

| Field | Range / Values | Default | Role & Internal Effect |
| --- | --- | --- | --- |
| `IF BW:` | `auto`, `220k`, `150k`, `110k`, `16k`, `12.5k` | `auto` | IF FIR bandwidth before discriminator (`auto` narrows on weak `C/N`: `220/200k -> 150k -> 110k` WBFM, `16k -> 12.5k` NBFM). |
| `Stereo:` | `auto_blend`, `stereo`, `mono` | `auto_blend` | Controls `38 kHz L-R` demodulation weight (`auto_blend` scales linearly `0..100%` over `18..32 dB` `C/N`). |
| `Voice EQ:` | `voice`, `warm`, `flat` | `voice` (GUI) | Selects cascaded RBJ/Butterworth EQ curve; use `flat` for uncolored tone SINAD tests. |
| `Spectral NR` | Checkbox | On (`voice`) | Toggles `480`-pt periodic `sqrt(Hann)` STFT decision-directed Wiener denoiser (`gain_floor = 0.15`). |
| `Click Blanker` | Checkbox | On (`voice`) | Linearly interpolates impulsive threshold spikes (` | mpx | > 1.38`) across clean neighbor samples. |
| `Audio AGC` | Checkbox | On (`voice`) | Squelch-gated RMS volume leveling (`0.18` target, `-12..+16 dB`) followed by `0.95 tanh(x/0.95)` soft limiter. |
| `19k Notch` | Checkbox | On | Enables `19 kHz (Q=25)` stereo pilot notch on `L/R` outputs. |
| `AFC` | Checkbox | On | Toggles pre-filter Low-IF fine AFC tracking (`±75 kHz` WBFM / `±6 kHz` NBFM max). |
| `Vol:` | `0..250%` | `100%` | Linear post-DSP volume multiplier before `int16le` sink output. |

#### Pipeline Ribbon, Stage Cards & Plot Tabs

- **Pipeline Ribbon (`S1`..`S4`):** Click `S1`/`S2` to switch to Tab 0 (`RF Spectrum & I/Q Phasor`), or `S3`/`S4` for Tab 1 (`MPX Stereo & 1 kHz SINAD Scope`). Colors encode real-time status (`green` = locked/open/passing `12 dB`, `amber` = weak/spur/squelch-muted, `red` = no signal / `<12 dB` SINAD).
- **Card 1 (`card_rf`):** `Est. RF Power`, `Noise / IF BW`, `RF C/N / RSSI` (`RSSI` shows broadband AD9361 HW reading vs `Sim`), `Wave Lock` (`STATE (score% | Q dB)`), `RX Gain / AFC`, and `-120..-40 dBm` RF power meter bar.
- **Card 2 (`card_fm`):** `Mode / De-emph`, `Peak / RMS Dev`, `19 kHz Pilot`, `Stereo Blend`, `Blanker / Squelch`.
- **Card 3 (`card_aud`):** `1 kHz SINAD` (`pre-Voice-DSP` so EQ/NR never falsifies RF SINAD), `Voice EQ / NR`, `Audio AGC / THD`, `12/20 dB Gate`, `Speaker / UDP`, and `0..50 dB` SINAD meter bar.
- **Plots:** `Low-IF Spectrum (±240 kHz)` (`0 kHz Target FC`, `±100 kHz` channel marks), `Channel I/Q Phasor Circle` (constant-envelope FM forms a tight ring), `MPX Spectrum (0..65 kHz)` (`15k L+R`, `19k Pilot`, `38k L-R`), `Audio Spectrum (0..16 kHz)` (`1 kHz` SINAD fundamental), and `Demodulated L/R Waveform` (`360` samples = `7.5 ms`).

### 5.5 CLI Flags, Telemetry JSON/JSONL & `fmau` Framing Reference

- **CLI Default Rule (`_resolve_dsp_defaults`):** Interactive GUI enables `voice` EQ, `nr`, `blanker`, and `audio-agc` automatically except in `--simulate-dbm --sim-source tone`. Headless mode leaves Voice DSP `flat`/off unless `--voice-enhance` or individual flags are supplied.
- **CLI Option Groups:**
  - *Connection/Lifecycle:* `--rx-uri`, `--rx-ip`, `--ensure-pl-bypass`, `--pl-dc-blocker`, `--pl-dc-shift`, `--headless`, `--duration`.
  - *RF/Demod:* `--freq`, `--mode {wbfm,nbfm}`, `--rx-gain`, `--gain-mode {manual,slow_attack}`, `--lo-offset`, `--deemph`, `--if-bw`, `--squelch-db`, `--afc`/`--no-afc`.
  - *MPX/Audio DSP:* `--stereo`/`--mono`, `--stereo-mode {auto_blend,stereo,mono}`, `--pilot-notch`/`--no-pilot-notch`, `--voice-enhance`, `--audio-profile {flat,voice,warm}`, `--nr`/`--no-nr`, `--blanker`/`--no-blanker`, `--audio-agc`/`--no-audio-agc`, `--volume`.
  - *Scanner/Calibration/Sinks/Sim:* `--scan`, `--scan-start`, `--scan-stop`, `--scan-step`, `--scan-min-cnr`, `--include-spurs`, `--cal-offset-db`, `--test-tone-hz`, `--local-audio`/`--no-local-audio`, `--udp-audio-dest`, `--udp-format {raw,fmau}`, `--udp-telemetry-dest`, `--wav-out`, `--metrics-json`, `--simulate-dbm`, `--sim-source {tone,demo,voice}`, `--sim-stereo`, `--simulate-band`.
- **UDP JSON Telemetry (`--udp-telemetry-dest`, `10 Hz` = every `5` blocks):** Keys `ts`, `blocks`, `freq_hz`, `mode`, `rf_pwr_dbm`, `noise_dbm`, `cnr_db`, `sinad_db`, `snr_db`, `thd_pct`, `cfo_hz`, `afc_hz`, `quieting_db`, `env_coherence`, `wave_score`, `wave_state`, `peak_dev_khz`, `pilot_db`, `stereo`, `squelch`, `rssi_db`, `hw_gain_db`, plus downsampled PSD arrays `rf_psd` (`[::16]`), `mpx_psd` (`[::8]`), `aud_psd` (`[::8]`).
- **`--metrics-json` JSONL (`5 Hz` = every `10` blocks):** Full unrounded snapshot scalars (`est_rf_power_dbm`, `noise_floor_dbm`, `wave_score`, `wave_state`, `stereo_locked`, `squelch_open`, `udp_packets`, etc.) without PSD arrays.
- **`fmau` Audio Framing (`--udp-format fmau`):** `20`-byte little-endian header `struct.Struct('<4sIIQ')` (`magic=b'FMAU'`, `seq: uint32`, `rate: uint32` = `48000`, `pts_us: uint64`) preceding `240` stereo `int16le` PCM frames (`960` bytes = `5 ms`).
