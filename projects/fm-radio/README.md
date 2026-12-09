# PlutoSky 7020 Standalone FM Radio (`RX` / `TX` over Gigabit Ethernet)

Standalone WBFM/NBFM transceiver suite (`projects/fm-radio/`) built for **stock PlutoSky 7020 vendor Linux `v0.38`** (`xc7z020clg400` + AD9361) over Gigabit Ethernet (`libiio` `:30431`). The receiver ([`RX/fm_rx.py`](RX/fm_rx.py)) and transmitter ([`TX/fm_tx.py`](TX/fm_tx.py)) are strictly split applications sharing DSP, audio streaming, and IIO transport primitives in [`fm_radio_common.py`](fm_radio_common.py) and dark-theme PyQt5 instrumentation widgets in [`fm_radio_ui.py`](fm_radio_ui.py).

---

## 1. Project Layout & Design Constraints

| File | Role |
|---|---|
| [`RX/fm_rx.py`](RX/fm_rx.py) | Standalone FM receiver (`wbfm`/`nbfm`), multi-criteria Wave Lock, Digital AFC, band scanner/seeker, `-80 dBm` power & `1 kHz` SINAD analyzer, speaker/UDP/WAV sinks, and PyQt5 GUI / `--headless` CLI. |
| [`TX/fm_tx.py`](TX/fm_tx.py) | Standalone FM transmitter (`wbfm`/`nbfm`, mono or `19/38 kHz` stereo MPX), audio sources (`tone`, `demo`, `voice`, `file`, `udp` `:9951`), speech compressor, and `libiio` DAC DMA / `--dry-run` engine. |
| [`fm_radio_common.py`](fm_radio_common.py) | Core DSP blocks (`FmModulator`, `FmDemodulator`, `AudioSinadAnalyzer`, `AudioDspChain`, `SpectralVoiceDenoiser`, `FmBandScanner`), `MultiStationSimSource`, `SimulatedFmChannel`, `UdpAudioSender`/`UdpAudioReceiver`, `LocalAudioPlayer`, and `PlutoFmRxDevice`/`PlutoFmTxDevice`. |
| [`fm_radio_ui.py`](fm_radio_ui.py) | Wayland/X11 Qt platform auto-discovery (`auto_configure_qt_platform`), SIGINT wake-up helper (`install_qt_signal_wakeup`), `PipelineRibbon`, `StageCard`, `FastCurveCanvas`, and `IqPhasorCanvas`. |
| [`Makefile`](Makefile) | Convenience targets (`make test`, `make sim-rx`, `make sim-tx`, `make rx-rx`, `make rx-tx`). |
| [`tests/test_fm_radio.py`](tests/test_fm_radio.py) | Automated unit and integration test suite (`14` tests covering DSP, `-80 dBm` calibration, AFC, band scanning, UDP audio, `LocalAudioPlayer`, GUI smoke, and `SIGINT`). |

### PlutoSky `v0.38` Compatibility Notes
- **Baseband sample rate (`2.4 MSPS`):** Stock AD9361 drivers require `sampling_frequency >= 2.083334 MSPS` unless custom FIR coefficient tables are loaded. `2.4 MSPS` integer-decimates cleanly `5x -> 480 kSPS` (IF stage) `10x -> 48 kSPS` (audio stage).
- **Low-IF offset (`+250 kHz` default):** Hardware tunes `f_LO = f_target - 250 kHz`, placing Zero-IF DC spurs and `1/f` LO flicker noise outside the active FM channel filter.
- **Custom FPGA bypass (`--ensure-pl-bypass`):** If a board currently has a custom `fpga-platform` bitstream loaded in RAM (`0x43C00000`), passing `--ensure-pl-bypass` resets the FPGA MUX/control registers (`0x43C0000C = 0x00000083`, `0x43C00050 = 0x00000001`, `0x43C00090 = 0x00000000`) over SSH so raw ADI `libiio` DMA passes unmodified.

---

## 2. End-to-End Signal Processing Architecture

### 2.1 Receiver Datapath (`RX/fm_rx.py`)

```mermaid
flowchart LR
    S1["S1: AD9361 RX1 2.4 MSPS\nLow-IF LO = fc - 250 kHz\n5x FIR -> 480 kSPS"] --> NOISE["Wideband 20th-Pct\nOrder-Stat Noise Est\n(+/-750 kHz Span)"]
    S1 --> AFC["Pre-Filter Digital Fine AFC\n(+/-75 kHz WBFM / +/-6 kHz NBFM)"]
    AFC --> S2["S2: Selectable / Adaptive\nIF Channel FIR\n(220k / 150k / 110k / 16k / 12.5k)"]
    S2 --> QUAD["S3: Polar Conjugate-Product\nFM Discriminator + Click Blanker"]
    QUAD --> QUIET["Ultrasonic Quieting\n+ Env Coherence -> Wave Lock"]
    QUAD --> MPX["8th-Order Elliptic MPX LPF\n+ 19/38 kHz Stereo + Auto Hi-Blend\n+ 50/75 us De-emphasis"]
    MPX --> SQ["Hysteresis Squelch Gate\n(5 ms Clickless Ramp)"]
    SQ --> S4["S4: STFT Spectral NR\n+ Voice/Warm/Flat EQ\n+ RMS AGC + Limiter"]
    S4 --> OUT["48 kHz Stereo Sinks:\nSpeaker (pw-play --raw) / UDP / WAV"]
```

- **Stage S1 — AD9361 Low-IF & Pre-Filter Digital Fine AFC:**
  - Pulls `48,000`-sample blocks (`20 ms`) at `2.4 MSPS` via `libiio`, mixes down `-DEFAULT_LO_OFFSET_HZ` (`-250 kHz`), and decimates `5:1` to `480 kSPS`.
  - `_estimate_noise_power_rf` inspects `±750 kHz` around the channel using the 20th-percentile power bin (`÷ 0.2231435513142097` for exponential Rayleigh statistics, excising `0 Hz` LO DC and the target carrier) so strong `±200 kHz` adjacent stations never bias channel `C/N` or `est_rf_power_dbm`.
  - When `AFC` is enabled (`--afc` default / GUI `[x] AFC`), `FmDemodulator` estimates the carrier frequency offset before the narrow IF filter (`_afc_offset_hz` clamped to `±75 kHz` WBFM or `±6 kHz` NBFM) and shifts the incoming Low-IF stream before channel filtering so mistuned stations stay centered even at `110k` IF bandwidth. Changing frequency via GUI/API calls `demod.reset_afc()`.
- **Stage S2 — Selectable/Adaptive IF Filter & Multi-Criteria Wave Lock:**
  - Selectable IF bandwidths: `auto`, `220k`, `150k`, `110k` (WBFM) and `16k`, `12.5k` (NBFM). In `auto` mode on weak signals, IF BW narrows automatically from `150 kHz` down to `110 kHz` (WBFM) or `16 kHz` to `12.5 kHz` (NBFM) as `C/N` drops.
  - **Multi-Criteria Wave Lock (`wave_state`, `wave_score`):** Combines channel `cnr_db`, ultrasonic post-discriminator noise suppression (`_measure_ultrasonic_quieting` in `20–28 kHz` WBFM / `4–7 kHz` NBFM), constant-envelope coherence (`env_coherence`), and modulation activity (`stereo_locked` or `rms_dev_khz >= 0.8 kHz` WBFM / `0.25 kHz` NBFM) to classify every capture into **`LOCKED`**, **`CW/SPUR`**, **`WEAK`**, or **`NO SIGNAL`**.
  - **Multi-Criteria Squelch:** Opens only when `cnr_db >= squelch_cnr_db` and (`quieting_db >= 2.0` or `env_coherence >= 0.58`), with `1.5 dB` close hysteresis and a `5 ms` linear gain ramp.
- **Stage S3 — FM Discriminator, Click Blanker & Stereo MPX:**
  - Computes instantaneous frequency deviation from `angle(z[n] * conj(z[n-1]))`, applies a MAD-based threshold impulse **Click Blanker** when enabled, and measures `19 kHz` pilot lock + coherent `38 kHz` `L-R` stereo separation.
  - Filters `L+R` and demodulated `L-R` through an **8th-order Elliptic SOS MPX anti-alias filter** (`0.08 dB` passband ripple, `>= 68 dB` stopband attenuation above `18.5 kHz`) plus a `19 kHz` IIR pilot notch (`Q=25`), followed by **Auto Hi-Blend** (`auto_blend`: full stereo above `32 dB` `C/N`, smoothly narrowing toward mono down to `18 dB` `C/N`) and matched `50 us` / `75 us` de-emphasis.
- **Stage S4 — Voice Enhancement DSP, `1 kHz` SINAD & Asynchronous Audio Sinks:**
  - `SpectralVoiceDenoiser`: `512`-sample Hann STFT (`50%` overlap) with minimum-statistics noise estimation and Wiener gain floor.
  - `AudioDspChain`: 3 biquad EQ curves (`voice` high-pass + mid presence + low-pass, `warm`, `flat`), squelch-gated RMS voice AGC + soft limiter, and configurable volume (`0–250%`).
  - `AudioSinadAnalyzer`: rolling `12,000`-sample (`250 ms`) FFT computing `1 kHz` SINAD `(S+N+D)/(N+D)`, `SNR`, and `THD (%)`.
  - `LocalAudioPlayer`: spawns `pw-play --raw --format=s16 --rate=48000 --channels=2 --latency=60ms -` (with `paplay --raw --latency-msec=60` and `aplay` fallback), writes a `10 ms` silent PCM probe during startup so unsupported flags fall back immediately, and drains audio from a non-blocking bounded `deque(maxlen=12)` daemon thread (`LocalAudioSink`) so local speaker backpressure never stalls AD9361 IIO reads.

### 2.2 Two-Stage Band Scanner & Auto-Seek (`FmBandScanner`)

```mermaid
flowchart LR
    C1["Stage 1 Coarse FFT Grid\n1.4 MHz LO hops @ 2.4 MSPS\n4096-pt Hann FFT, +/-48 kHz cell BW"] --> GREEDY["Greedy Peak Picker\nHighest unvisited C/N >= thresh"]
    GREEDY --> C2["Stage 2 Selective Verification\nLo = fc - 250 kHz, 120 kHz WBFM IF\n3x 20 ms blocks -> C/N + Wave Lock"]
    C2 -->|CW/SPUR or Unlocked| MASK1["Mask single grid cell\n(Adjacent stations stay testable)"]
    C2 -->|LOCKED & Modulated| MASK2["Snap CFO to channel grid\nRecord station & mask +/-200 kHz"]
    MASK1 --> GREEDY
    MASK2 --> GREEDY
```

- Using `120 kHz` IF BW (`-53 dB` rejection at `±100 kHz`) plus single-cell rejection on unmodulated spurs ensures an unmodulated `100.0 MHz` LO/XO spur is classified as `CW/SPUR` and rejected without masking a genuine FM broadcast at `99.9 MHz`.

### 2.3 Transmitter Datapath (`TX/fm_tx.py`)

```mermaid
flowchart LR
    SRC["Audio Source:\ntone / demo / voice / file / udp (:9951)"] --> COMP["Optional TX Speech\nCompressor / Limiter (--speech-comp)"]
    COMP --> PRE["Pre-emphasis\n(50 us EU / 75 us US / 0 off)"]
    PRE --> MOD["MPX (Mono or 19/38 kHz Stereo)\n+ FM Phase Integrator @ 2.4 MSPS"]
    MOD --> IFUP["Low-IF Digital Shift (+250 kHz)\n& Cyclic/Streaming DMA"]
    IFUP --> DAC["PlutoSky AD9361 TX1\ncf-ad9361-dds-core-lpc"]
```

---

## 3. Step-by-Step Operational Guides

Run all commands below from `projects/fm-radio/`.

### 3.1 Live Broadcast FM & VOH Reception (Host Speaker + GUI)

```bash
cd projects/fm-radio

# GUI + live host speaker listening on VOH FM 95.6 MHz (or select 87.7 / 95.6 / 99.9 / 91.0 MHz from dropdown)
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 95.6e6 --rx-gain 60 --voice-enhance --local-audio

# Headless CLI direct to host speaker (--local-audio is required in --headless mode)
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 99.9e6 --rx-gain 60 --voice-enhance --local-audio --headless

# Auto-gain (slow_attack) listening across strong local stations
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 87.7e6 --gain-mode slow_attack --voice-enhance --local-audio
```

### 3.2 Band Scan & Auto-Seek

```bash
# Scan the full FM broadcast band (87.5-108.0 MHz) on live hardware and list locked FM stations
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --scan --rx-gain 60 --headless

# Offline multi-station band scan test (verifies 91.0 / 99.9 / 104.5 MHz lock and 100.0 MHz CW spur rejection)
./RX/fm_rx.py --simulate-band --scan --headless

# Launch GUI and run an automatic startup scan
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --scan --rx-gain 60 --voice-enhance --local-audio
```

### 3.3 Ethernet LAN Audio Streaming (`RX <-> UDP <-> TX`)

**RX -> LAN `ffplay` (FFmpeg 7+/8+/9+ syntax):**
```bash
# Terminal 1 (RX board streams 48 kHz 16-bit stereo PCM to host UDP port 9950):
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 95.6e6 --rx-gain 60 --voice-enhance --udp-audio-dest 127.0.0.1:9950 --headless

# Terminal 2 (any LAN host plays the UDP audio stream):
ffplay -nodisp -fflags nobuffer -flags low_delay -f s16le -sample_rate 48000 -ch_layout stereo udp://127.0.0.1:9950
```

**LAN `ffmpeg` audio -> TX PlutoSky -> RF -> RX PlutoSky:**
```bash
# Terminal 1 (RX on .200):
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 100.0e6 --rx-gain 55 --voice-enhance --local-audio

# Terminal 2 (TX on .201 listening for UDP PCM on port 9951):
./TX/fm_tx.py --tx-uri ip:192.168.5.201 --freq 100.0e6 --tx-atten 20 --source udp --udp-audio-listen 0.0.0.0:9951 --speech-comp

# Terminal 3 (feed any local audio/music file over Ethernet UDP into TX):
ffmpeg -re -i music.mp3 -vn -acodec pcm_s16le -ar 48000 -ac 2 -f s16le udp://127.0.0.1:9951
```

### 3.4 Offline Simulators & Test Suite (No Hardware Required)

```bash
make sim-rx        # -80 dBm thermal-noise calibrated RX GUI
make sim-tx        # Offline TX waveform/MPX inspector GUI (--dry-run)
make test          # Run all 14 unit + integration tests in tests/test_fm_radio.py
```

---

## 4. GUI Controls & Stage Telemetry (`RX/fm_rx.py`)

### Top Control Bars
- **Row 1 (RF, Seek, Presets & Session):**
  - `Freq` (`70.000–6000.000 MHz`), `◀ Seek`, `Seek ▶`, `Scan Band`, `Stations` preset/scan combo (`VOH FM 87.7`, `VOV Traffic 91.0`, `VOH FM 95.6`, `VOH FM 99.9` pre-populated; switches dynamically to scan results when `Scan Band` runs)
  - `Mode` (`wbfm`/`nbfm`), `AGC` (`manual`/`slow_attack`), `RX Gain` (`-3..73 dB`), `Squelch` (`-100..40 dB C/N`), `Cal` (`-40..40 dB`), `Mute`, `Quit (Ctrl+Q)` (also exits cleanly on `Ctrl+C`).
- **Row 2 (DSP & Voice Enhancement Bar):**
  - `IF BW` (`auto`, `220k`, `150k`, `110k`, `16k`, `12.5k`), `Stereo` (`auto_blend`, `stereo`, `mono`), `Voice EQ` (`voice`, `warm`, `flat`), `Spectral NR`, `Click Blanker`, `Audio AGC`, `19k Notch`, `AFC`, `Vol` (`0..250%`).

### Pipeline Ribbon & Stage Cards
- **Pipeline Ribbon (`S1`..`S4`):** Click any stage pill to switch plot tabs.
- **`card_rf` (S1/S2):** `Est. RF Power`, `Noise / IF BW`, `RF C/N / RSSI`, `Wave Lock` (`LOCKED` / `WEAK` / `CW/SPUR` / `NO SIGNAL` with `score%` and ultrasonic quieting `Q`), `RX Gain / AFC` (hardware gain, residual CFO, and AFC pull-in offset), plus RF power bar.
- **`card_fm` (S3):** `Mode / De-emph`, `Peak / RMS Dev`, `19 kHz Pilot`, `Stereo Blend`, `Blanker / Squelch` (`spk | OPEN/MUTE`).
- **`card_aud` (S4):** `1 kHz SINAD` (`dB` + `SNR`), `Voice EQ / NR` (`NR -dB`), `Audio AGC / THD`, `12/20 dB Gate`, `Speaker / UDP` (`pw-play (ON)` / `MUTED` / `off` + UDP target & packet count), plus SINAD bar.

---

## 5. Complete CLI Reference

### 5.1 [`RX/fm_rx.py`](RX/fm_rx.py) Options

| Option | Default | Description |
|---|---|---|
| `--rx-uri RX_URI` | from `RX_URI`/`RX_IP` | Explicit `libiio` URI (e.g., `ip:192.168.5.200`). |
| `--rx-ip RX_IP` | `192.168.5.200` | RX board IP when `--rx-uri` is omitted. |
| `--freq FREQ` | `100.0e6` | RF center frequency in Hz. |
| `--mode {wbfm,nbfm}` | `wbfm` | Broadcast WBFM (`±75 kHz`) or narrowband FM (`±5 kHz`). |
| `--rx-gain RX_GAIN` | `55.0` | AD9361 manual RX gain in dB. |
| `--gain-mode {manual,slow_attack}` | `manual` | AD9361 hardware gain control mode. |
| `--lo-offset LO_OFFSET` | `250000.0` | Low-IF hardware offset in Hz (`f_LO = f_target - lo_offset`). |
| `--deemph DEEMPH` | mode default (`50e-6`/`0`) | De-emphasis time constant in seconds (`50e-6` EU, `75e-6` US, `0` off). |
| `--stereo` / `--mono` | stereo enabled | Enable or force-disable `19/38 kHz` stereo MPX decoding. |
| `--stereo-mode {auto_blend,stereo,mono}` | `auto_blend` | Weak-signal hi-blend, full stereo, or forced mono. |
| `--if-bw IF_BW` | `auto` | IF channel filter (`auto`, `220k`, `150k`, `110k`, `16k`, `12.5k`). |
| `--voice-enhance` | off (auto-on in GUI) | Enables Voice EQ, Spectral NR, Click Blanker, and Audio AGC in CLI/headless mode. |
| `--audio-profile {flat,voice,warm}` | auto (`voice` in GUI) | Post-demod biquad equalizer profile. |
| `--nr` / `--no-nr` | auto | Enable or disable STFT spectral voice noise reduction. |
| `--blanker` / `--no-blanker` | auto | Enable or disable FM threshold click blanker. |
| `--audio-agc` / `--no-audio-agc` | auto | Enable or disable RMS voice AGC + limiter. |
| `--pilot-notch` / `--no-pilot-notch` | `--pilot-notch` | Enable or disable `19 kHz` IIR pilot notch filter. |
| `--afc` / `--no-afc` | `--afc` | Enable or disable pre-filter digital fine AFC loop. |
| `--scan` | off | Run two-stage band scan (prints table & exits in `--headless`, triggers scan in GUI). |
| `--scan-start` / `--scan-stop` / `--scan-step` | `87.5e6` / `108.0e6` / `100e3` | Band scanner range and channel step grid in Hz. |
| `--scan-min-cnr` / `--include-spurs` | `8.0` / off | Minimum `C/N` threshold (`dB`) and option to include unmodulated CW carriers. |
| `--simulate-band` | off | Multi-station offline FM band simulator (`91.0`, `99.9`, `100.0` CW spur, `104.5 MHz`). |
| `--volume` | `1.0` | Linear audio output gain (`0.0..2.5`). |
| `--squelch-db` | `6.0` | Channel `C/N` squelch threshold in dB (`-100` disables squelch). |
| `--cal-offset-db` | `1.0` | Calibration offset relating `0 dBFS` to input dBm at `0 dB` gain. |
| `--test-tone-hz` | `1000.0` | Reference audio tone frequency for SINAD/THD analyzer. |
| `--udp-audio-dest` / `--udp-format` | empty / `raw` | Send `48 kHz` stereo PCM to `HOST:PORT` as `raw` (`s16le`) or `fmau`. |
| `--udp-telemetry-dest` | empty | Stream `10 Hz` JSON diagnostics/spectra to `HOST:PORT` for external UIs. |
| `--local-audio` / `--no-local-audio` | GUI: on, Headless: off | Enable or disable local PipeWire/Pulse/ALSA speaker playback. |
| `--wav-out` / `--metrics-json` | empty | Record `48 kHz` stereo WAV audio or JSONL block telemetry. |
| `--simulate-dbm` / `--sim-source` / `--sim-stereo` | none / `tone` / off | Calibrated thermal-noise single-channel simulator at `INPUT_DBM`. |
| `--ensure-pl-bypass` / `--headless` / `--duration` | off / off / `0` | Bypass custom PL via SSH; run without Qt GUI; auto-exit after `N` seconds. |

### 5.2 [`TX/fm_tx.py`](TX/fm_tx.py) Options

| Option | Default | Description |
|---|---|---|
| `--tx-uri` / `--tx-ip` | from `TX_URI` / `192.168.5.201` | Target TX board IIO URI or IP. |
| `--freq` / `--mode {wbfm,nbfm}` | `100.0e6` / `wbfm` | RF center frequency (`Hz`) and FM mode. |
| `--tx-atten` | `20.0` | AD9361 TX hardware attenuation (`0..89.75 dB`). |
| `--lo-offset` | `250000.0` | Low-IF digital shift (`f_LO = f_target - lo_offset`). |
| `--source {tone,demo,voice,file,udp}` | `demo` | Audio source (`tone`, synthesized chord+speech demo, speech-band demo, `.wav`/PCM file, or UDP PCM). |
| `--speech-comp` | off | TX `250 Hz–4.2 kHz` bandpass + soft dynamics compressor/limiter. |
| `--file` / `--udp-audio-listen` | empty / `0.0.0.0:9951` | Input path for `--source file` or UDP bind address for `--source udp`. |
| `--tone-hz` / `--tone-dev` | `1000.0` / mode default | Reference tone frequency (`Hz`) and peak deviation (`22.5 kHz` WBFM / `3.0 kHz` NBFM). |
| `--deemph`, `--preemph` | mode default (`50e-6`/`0`) | Pre-emphasis time constant in seconds. |
| `--stereo` / `--mono` | stereo on (`wbfm`) | Enable `19/38 kHz` stereo MPX or force mono. |
| `--dry-run` / `--ensure-pl-bypass` / `--headless` / `--duration` | off | Run without PlutoSky hardware; reset custom PL; CLI mode; stop after `N` seconds. |

---

## 6. Measuring FM Sensitivity at `-80 dBm` & `1 kHz` SINAD

### 6.1 Thermal Noise Link Budget ($T = 290\text{ K}$, $kTB = -174\text{ dBm/Hz}$, $\text{NF} \approx 4\text{ dB}$)

| Mode | Pre-Detection BW ($B$) | Thermal Noise ($-174 + 10\log_{10}B + \text{NF}$) | Carrier $P_{\text{RX}}$ | Ideal RF $C/N$ at $-80\text{ dBm}$ | Expected $1\text{ kHz}$ SINAD |
|---|---:|---:|---:|---:|---:|
| **WBFM** ($\pm 75\text{ kHz}$, $1\text{ kHz}$ @ $22.5\text{ kHz}$) | $200\text{ kHz}$ | $\approx -117\text{ dBm}$ | **$-80\text{ dBm}$** | **$+37\text{ dB}$** | **$38 - 50\text{ dB}$** |
| **NBFM** ($\pm 5\text{ kHz}$, $1\text{ kHz}$ @ $3.0\text{ kHz}$) | $12.5\text{ kHz}$ | $\approx -129\text{ dBm}$ | **$-80\text{ dBm}$** | **$+49\text{ dB}$** | **$35 - 45\text{ dB}$** |

### 6.2 Conducted Coax Test Bench & Safety Rules

```text
PlutoSky TX (.201) TX1 ──> [ 50..60 dB Fixed SMA Attenuators ] ──> PlutoSky RX (.200) RX1
```

> [!CAUTION]
> **Protect AD9361 RX inputs:** PlutoSky 7020 integrates `PGA-102+` TX power amplifiers (`+15..+20 dBm` at `0 dB` TX attenuation), whereas AD9361 RX inputs tolerate at most **`+2.5 dBm` CW**. Never connect `TX1` directly to `RX1` without external SMA attenuators (`>= 30 dB` minimum, `50–60 dB` recommended for `-80 dBm` sensitivity tests). Do not test `-80 dBm` OTA on an open bench because direct board/LO radiation bypasses internal `--tx-atten`.

1. **Transmit `1 kHz` SINAD reference (`30%` WBFM or `60%` NBFM deviation):**
   ```bash
   ./TX/fm_tx.py --tx-uri ip:192.168.5.201 --freq 433.92e6 --mode wbfm --source tone --tone-hz 1000 --tone-dev 22500 --mono --tx-atten 22
   ```
2. **Start RX in fixed `manual` gain with flat audio & open squelch:**
   ```bash
   ./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 433.92e6 --mode wbfm --gain-mode manual --rx-gain 55 --squelch-db -100 --cal-offset-db 1.0 --audio-profile flat --no-nr --no-audio-agc
   ```
3. **Calibrate to `-80.0 dBm`:** Adjust `--cal-offset-db` against an external calibrated RF power meter/SA (or align with measured channel `C/N = 37.0 dB` over thermal noise at `-80 dBm`), then sweep `--tx-atten` downward/upward to locate the **`12 dB`** and **`20 dB` SINAD** sensitivity thresholds.

---

## 7. Phase-2 Native Zig UI Integration & Wire Formats

Running `RX/fm_rx.py --headless --udp-telemetry-dest 127.0.0.1:9952 --udp-audio-dest 127.0.0.1:9950` decouples the RF/DSP backend from any frontend:

- **Telemetry JSON (`10 Hz` UDP datagrams):**
  Keys: `ts`, `blocks`, `freq_hz`, `mode`, `rf_pwr_dbm`, `noise_dbm`, `cnr_db`, `sinad_db`, `snr_db`, `thd_pct`, `cfo_hz`, `afc_hz`, `quieting_db`, `env_coherence`, `wave_score`, `wave_state`, `peak_dev_khz`, `pilot_db`, `stereo`, `squelch`, `rssi_db`, `hw_gain_db`, `rf_psd`, `mpx_psd`, `aud_psd`.
- **`fmau` Framed Audio Header (`--udp-format fmau`):**
  Little-endian `20`-byte prefix (`struct.Struct('<4sIIQ')`: `magic=b'FMAU'`, `seq: uint32`, `rate: uint32`, `pts_us: uint64`) followed by `240` stereo `int16le` frames (`960` bytes).
- **Phase-2 Options:** Either native **Zig + `libiio` + `fftw3f` + `SDL3` + `ImGui`/`ImPlot`** (zero Python) or a **Zig `SDL3`/`ImPlot` GPU UI** consuming the UDP telemetry & audio streams while reusing Python DSP. Host packages already checked on CachyOS: `libiio 0.26`, `fftw3f 3.3.11`, `sdl3 3.4.20`, `vulkan 1.4.363`, `wayland-client 1.26.0`, `libpipewire-0.3`.

---

## 8. Troubleshooting

| Symptom | Cause & Fix |
|---|---|
| Wave Lock says `LOCKED`, `C/N > 10 dB`, `sq=OPEN`, but no speaker sound | Older `pw-play` invocation without `--raw`, or running `--headless` without `--local-audio`. Verify `Speaker / UDP` card / `spk=pw-play (ON)` in status output and pass `--local-audio` when using `--headless`. |
| `ffplay` fails with `Failed to set value '2' for option 'ac'` | Modern FFmpeg (`7+/8+/9+`) deprecated `-ac 2` for raw demuxers. Use `-sample_rate 48000 -ch_layout stereo`. |
| Qt window fails to open over SSH / non-desktop shell | `fm_radio_ui.auto_configure_qt_platform()` scans `$XDG_RUNTIME_DIR` / `/tmp/.X11-unix/` for active Wayland/X11 sockets automatically, or falls back to `offscreen` if none exist. |
| Board streams zero/corrupted I/Q after running `fpga-platform` demos | Custom `ofdm_phy` PL is still active in RAM. Pass `--ensure-pl-bypass` or reboot PlutoSky to restore stock `v0.38` PL. |
