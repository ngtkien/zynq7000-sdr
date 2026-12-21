# PlutoSky 7020 Standalone Spectrum Analyzer & 2R2T Vector Network Analyzer

[PlutoSky operator guide](../PLUTOSKY.md) · [FPGA FFT setup](../fpga-platform/docs/sa-fft-slot.md) · [Bench limits](../fpga-platform/docs/sa-fft-bench-report.md)

For an offline check run `make -C projects/vna-sa test` from the repository root. The loopback fixture below uses one board. The [two-board video fixture](../ofdm-link/reports/rf-demos/m1-920-dual-path.md) uses the same pad values across different boards.

Standalone RF test-instrument suite ([`pluto_vna_sa.py`](pluto_vna_sa.py)) that turns **one PlutoSky 7020** (`70 MHz - 6 GHz`, stock vendor Linux `v0.38` over Gigabit Ethernet `libiio` `:30431`) into a **Spectrum Analyzer (`sa`)**, **2-Port Vector Transmission Analyzer (`s21`)**, or **1-Port Antenna Reflection VNA (`s11` with 3-term SOL calibration & Smith Chart)** — leaving your second PlutoSky dedicated to radio links such as `projects/ofdm-link/` or `projects/fm-radio/`.

It also ships a conducted **2R2T loopback self-test** (`--loopback`) that validates both RX/TX chains against known attenuator pads, and a **multi-modulation simulated signal generator** (`--sim-mod cw|bpsk|qpsk|qam16|ofdm|fm|gmsk`) used by the offline test suite to verify SA power/bandwidth/C-N math against theory.

---

## 1. Architecture & Measurement Capabilities

```mermaid
flowchart TB
    HW["PlutoSky 7020 (AD9361 @ 2.4 MSPS over Gigabit Ethernet libiio)"]
    HW -->|"sa: RX1 (+650 kHz Low-IF<br/>or 1.8 MHz LO steps)"| SA["Spectrum Analyzer<br/>Hann FFT + Peak Marker +<br/>Max Hold / Avg + Channel Power + Waterfall"]
    HW -->|"s21: TX1 NCO (-250 kHz)<br/>RX1 Ref + RX2 Meas (Shared RX_LO)"| S21["2-Port VNA (S21)<br/>Vector Ratio V_RX2 / V_RX1 +<br/>Thru/Iso Cal + Group Delay + .s2p"]
    HW -->|"s11: TX1 -> Coupler/Bridge<br/>RX1 Forward + RX2 Reflected"| S11["1-Port Antenna VNA (S11)<br/>3-Term SOL Mobius Cal + Return Loss<br/>+ VSWR + Smith Chart Z + .s1p"]
```

| Mode | Native with Board Only? | External RF Hardware Required | DSP & Calibration Method |
|---|---|---|---|
| **Spectrum Analyzer (`sa`)** | **Yes** (OTA) | None for OTA; `>= 20-60 dB` SMA attenuators if cabled | Real-time Low-IF (`+650 kHz` offset hiding Zero-IF DC spike) when `span <= 1.8 MHz`; stepped-LO stitched sweep (`1.8 MHz` tiles) for wider spans up to `70 MHz - 6 GHz`. |
| **2-Port VNA (`s21`: Gain, Phase & Group Delay)** | **Scalar `\|S21\|`** via `--scalar-rx1`; **Vector `S21`** needs a splitter | **Attenuator (`>= 20 dB`)** + **2-way RF splitter** (`TX1` -> `RX1` ref & `DUT -> RX2`) | `RX1` and `RX2` share AD9361's `RX_LO` PLL (`TXLO = f + 250 kHz`, TX NCO `= -250 kHz`, stimulus at `+100 kHz` IF), making `V_RX2 / V_RX1` phase-coherent across frequency hops. Supports `Thru + Isolation` calibration and `.s2p` export. |
| **1-Port Antenna VNA (`s11`: Return Loss / VSWR / Smith)** | **No (needs external bridge/coupler)** | **RF directional coupler / bridge** + **Short / Open / 50 Ohm Load** SMA standards | `RX1` samples incident wave, `RX2` samples reflected wave. Solves 3-term SOL Möbius error model ($E_d, E_s, E_r$) to recover $\Gamma$, Return Loss, VSWR, $Z = R + jX\ \Omega$, and `.s1p` Touchstone output. |
| **Loopback self-test (`--loopback`, forces `s21`)** | **Yes** (conducted) | Two fixed pads: `TX1 -> 30 dB -> RX1` and `TX2 -> 20 dB -> RX2` | Drives both TX chains with the same `-250 kHz` NCO tone and plots the raw complex ratio `V_RX2 / V_RX1` (no calibration). The known pad difference makes the expected magnitude `+10.00 dB`, so any deviation flags a broken RX/TX chain, cable, or gain setting. |

### Calibration Math & Touchstone Export
- **2-Port Vector Transmission (`s21`):**
  $$S_{21,\text{cal}}(f) = \frac{M_{\text{DUT}}(f) - M_{\text{iso}}(f)}{M_{\text{thru}}(f) - M_{\text{iso}}(f)}$$
  where $M = V_{\text{RX2}} / V_{\text{RX1}}$ at the `+100 kHz` tone bin, and group delay is computed numerically from unwrapped calibrated phase $\tau_g = -\frac{1}{2\pi}\frac{d\phi}{df}$.
- **1-Port 3-Term SOL Reflection (`s11`):**
  Solves directivity ($E_d$), source match ($E_s$), and reflection tracking ($E_r$) from `short` ($\Gamma = -1$), `open` ($\Gamma = +1$), and `load` ($\Gamma = 0$) captures:
  $$\Gamma_{\text{DUT}} = \frac{M - E_d}{E_s (M - E_d) + E_r}, \quad \text{RL}_{\text{dB}} = -20\log_{10}|\Gamma_{\text{DUT}}|, \quad \text{VSWR} = \frac{1 + |\Gamma_{\text{DUT}}|}{1 - |\Gamma_{\text{DUT}}|}, \quad Z_{\text{DUT}} = 50\frac{1+\Gamma_{\text{DUT}}}{1-\Gamma_{\text{DUT}}}$$
- **Touchstone Export (`--touchstone-out`):** Writes Touchstone v1 `# Hz S RI R 50` (`.s1p` for `s11`, `.s2p` for `s21`). In an S21 sweep, the header identifies S11, S12 and S22 as unmeasured zero placeholders. Only use the measured S21 column in downstream calculations.

---

## 2. Hardware Safety Notice (`PGA-102+` TX PA)

PlutoSky 7020 uses Mini-Circuits `PGA-102+` TX output amplifiers (`+15..+20 dBm` at `0 dB` TX attenuation), while AD9361 `RX1`/`RX2` inputs have a **`+2.5 dBm` max CW rating**.
- **Never** cable `TX1` directly to `RX1`/`RX2` at `0 dB` TX attenuation.
- Keep `--tx-atten >= 20 dB` and place `>= 20 dB` external SMA fixed attenuators on all conducted VNA/SA loops.
- If a custom `fpga-platform` bitstream is loaded in PL RAM, pass `--ensure-pl-bypass` to force raw ADI IIO DMA bypass (`0x43C00000` -> `CTRL=0x83`).

### 2.1 Safe GUI Operation

The GUI drives the same TX/RX chains as the CLI, so the limits above apply to every mode. A safe session looks like this:

```bash
cd projects/vna-sa

# Spectrum analyzer — safe OTA, RX only (nothing transmits)
./pluto_vna_sa.py --uri ip:192.168.200.1 --mode sa \
    --center-freq 2450e6 --span 1e6 --rx-gain 35 --fps 30

# Conducted loopback self-test — requires the 30/20 dB pads
./pluto_vna_sa.py --uri ip:192.168.200.1 --mode s21 --loopback \
    --start-freq 2410e6 --stop-freq 2500e6 --points 61 \
    --rx-gain 30 --tx-atten 30

# VNA modes (s21/s11) — only with pads + splitter/coupler per §3.2/§3.3
./pluto_vna_sa.py --mode s21 --start-freq 400e6 --stop-freq 480e6 --points 81

# No hardware attached? Practice safely with the offline simulator
./pluto_vna_sa.py --simulate --mode sa --sim-mod ofdm --sim-snr 25
```

While running:

- The top-right `N sw/s M fps` readout separates measurement rate from GUI rate — `sw/s ≈ 0` means a stalled board link, not a GUI fault.
- **Sanity checks:** loopback must read a flat **`+10 dB`** (the 20 dB vs 30 dB pad difference) with group delay ≈ `0 ns`; the SA thermal floor at `--rx-gain 55` is ≈ **`-118 dBm / 200 kHz`**. A loopback ratio near `0 dB` means ADC clipping — lower `--rx-gain` (gain 50 clips with these pads).
- Ignore the first sweep point after an LO retune (PLL settling); re-sweep if it reads low.
- Switching modes in the combo box reopens the device live (verified `sa -> s21 -> s11`).
- Exit through the normal window close: the tool mutes TX to `-89.75 dB` on teardown. If you `kill -9` it, TX attenuation stays at its last value.
- Avoid these: S11 readings without a directional coupler and SOL calibration (raw leakage, meaningless); raising `--rx-gain` in conducted mode to "see more" (gain cannot add signal, only clip the ADC); running two GUI instances against the same board (they fight over libiio buffers).

---

## 3. Quickstart Workflows (Run from `projects/vna-sa/`)

### 3.1 Spectrum Analyzer (`--mode sa`)
```bash
cd projects/vna-sa

# Live real-time SA + Waterfall on board .200 (<= 1.8 MHz span)
./pluto_vna_sa.py --board rx --mode sa --center-freq 433.92e6 --span 1e6 --rx-gain 55

# Wideband stitched sweep across the 88-108 MHz FM broadcast band
./pluto_vna_sa.py --board rx --mode sa --center-freq 98e6 --span 20e6 --rx-gain 50
```

### 3.2 Phase-Coherent 2-Port $S_{21}$ Filter / Amplifier VNA (`--mode s21`)
```text
PlutoSky TX1 ──> [20 dB Pad] ──> [2-Way Splitter] ──(Arm A)──> PlutoSky RX1 (Phase Ref)
                                         │
                                      (Arm B) ──> [DUT] ──> PlutoSky RX2 (Meas)
```
```bash
./pluto_vna_sa.py --mode s21 --start-freq 400e6 --stop-freq 480e6 --points 81 --cal-step thru --cal-file cal_s21.json --headless
./pluto_vna_sa.py --mode s21 --start-freq 400e6 --stop-freq 480e6 --points 81 --cal-step iso  --cal-file cal_s21.json --headless
./pluto_vna_sa.py --mode s21 --start-freq 400e6 --stop-freq 480e6 --points 81 --cal-file cal_s21.json --touchstone-out dut.s2p
```
*(No splitter? Pass `--scalar-rx1` with `TX1 -> [Atten] -> DUT -> RX1` for magnitude-only $|S_{21}|$.)*

### 3.3 1-Port $S_{11}$ Antenna Return Loss & Smith Chart (`--mode s11`)
```text
PlutoSky TX1 ──> [10-20 dB Pad] ──> [RF Directional Coupler / Bridge]
                                        ├── Coupled Forward Port ──> PlutoSky RX1
                                        ├── Reflected Port       ──> PlutoSky RX2
                                        └── DUT Port             ──> Short / Open / 50Ω -> Antenna
```
```bash
./pluto_vna_sa.py --mode s11 --start-freq 2300e6 --stop-freq 2600e6 --points 61 --cal-step short --cal-file cal_s11.json --headless
./pluto_vna_sa.py --mode s11 --start-freq 2300e6 --stop-freq 2600e6 --points 61 --cal-step open  --cal-file cal_s11.json --headless
./pluto_vna_sa.py --mode s11 --start-freq 2300e6 --stop-freq 2600e6 --points 61 --cal-step load  --cal-file cal_s11.json --headless
./pluto_vna_sa.py --mode s11 --start-freq 2300e6 --stop-freq 2600e6 --points 61 --cal-file cal_s11.json --touchstone-out antenna.s1p
```

### 3.4 Conducted 2R2T Loopback Self-Test (`--loopback`)
```text
PlutoSky TX1 ──> [30 dB Pad] ──> PlutoSky RX1   (reference)
PlutoSky TX2 ──> [20 dB Pad] ──> PlutoSky RX2   (measurement)
```
```bash
# Expect a flat +10.00 dB magnitude trace (20 dB pad vs 30 dB pad), phase coherent, ~0 ns group delay.
./pluto_vna_sa.py --uri ip:192.168.200.1 --mode s21 --loopback \
    --start-freq 2410e6 --stop-freq 2500e6 --points 61 --rx-gain 30 --tx-atten 30
```
Keep `--rx-gain` low enough (≈ `30 dB` with these pads) that neither ADC clips; clipping collapses the ratio toward `0 dB`. The first sweep point after an LO retune can read low while the PLL settles — ignore it or re-sweep.

### 3.5 Modulated Signal Simulation (`--sim-mod`)
```bash
# View any supported modulation in the SA GUI without hardware:
./pluto_vna_sa.py --simulate --mode sa --sim-mod ofdm --sim-snr 25 --center-freq 2450e6 --span 4e6 --ch-bw 1.5e6
./pluto_vna_sa.py --simulate --mode sa --sim-mod qpsk --sim-snr 25 --center-freq 2450e6 --span 2e6 --ch-bw 400e3
```
`--sim-snr` sets the in-channel SNR (noise is white over the sample rate, scaled into `--ch-bw`); without it the simulator uses the 290 K thermal floor with NF = 4 dB.

### 3.6 Burst / Intermittent-Signal Measurement (`--burst-monitor`)

Intermittent links (e.g. the OFDM video link: ~40 bursts/s, ~13% duty, ~16.6 MHz wide) average down to the noise floor in a normal sweep. The SA keeps an amber **max-hold** trace across sweeps and can additionally measure the burst envelope at the center LO:

```bash
# Live SA on the OFDM link (match --sa-rx to the SMA you cabled)
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa \
    --center-freq 2495e6 --span 20e6 --ch-bw 16.5e6 \
    --rx-gain 5 --burst-monitor --fps 30

# Headless capture with JSON export
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa \
    --center-freq 2495e6 --span 20e6 --ch-bw 16.5e6 --rx-gain 5 \
    --burst-monitor --headless --sweeps 5 --json-out ofdm_sa.json
```

- `--burst-monitor` captures ~110 ms of IQ at the center LO (64 x 4096 samples), computes a ~0.21 ms RMS envelope, and reports duty, burst rate, and peak/floor. It is rate-limited to one update per 250 ms.
- With `--burst-monitor`, stitched sweeps also dither their start phase by 0–25 ms. Without that, a sweep whose duration is a multiple of the burst period samples every tile at the same phase and some tiles can consistently miss bursts, leaving large gaps in the max-hold trace.
- A 20 MHz span is a tight fit for this 16.6 MHz channel; the only intrinsic gap is the ±2 kHz DC notch of the center tile.
- **Max-hold is the trace to read** for bursty signals: `OBW` and channel power shown in the status line/JSON come from the accumulated max-hold spectrum (`obw_hold_hz`, `ch_pwr_hold_dbm`), so they reflect the on-burst spectrum rather than the burst-averaged sweep.
- Per-sweep `ChPwr`/`C/N` remain average-based; for a low-duty link they read near the noise floor by design.
- `--sa-rx {1,2}` selects RX1 or RX2 (default RX1). On some PlutoSky firmware revisions the app's channel 0 lands on the second SMA pair; if the signal is only on RX2, pass `--sa-rx 2` instead of re-cabling.

Offline demo: `make sim-burst` (bursty OFDM at 13.5% duty / 40 Hz) — the status line reads `Burst ~13% @ ~40/s | OBW ~0.99MHz`.

---

## 4. Complete CLI Option Reference ([`pluto_vna_sa.py`](pluto_vna_sa.py))

| Option | Default | Description |
|---|---|---|
| `--board {rx,tx}` | `rx` | Select bench board (`rx` -> `192.168.5.200`, `tx` -> `192.168.5.201`, overridable via `RX_IP`/`TX_IP`/`RX_URI`/`TX_URI`). |
| `--uri URI` | empty | Explicit `libiio` URI (e.g., `ip:192.168.201.1`). Overrides `--board`. |
| `--mode {sa,s21,s11}` | `sa` | Instrument mode: Spectrum Analyzer, 2-port $S_{21}$, or 1-port $S_{11}$. |
| `--center-freq` / `--span` | `100.0e6` / `1.0e6` | SA center frequency and span (`<= 1.8 MHz` real-time, `> 1.8 MHz` wideband stitched). |
| `--start-freq` / `--stop-freq` / `--points` | `center +/- 25 MHz` / `51` | VNA sweep start/stop frequency (`Hz`) and point count (default derived from `--center-freq` when omitted). |
| `--avg` | `2` | FFT averages per VNA frequency point (SA real-time uses max-hold / EMA instead). |
| `--ch-bw` | `200e3` | SA channel power integration bandwidth (`Hz`). |
| `--fft-size {1024,2048,4096,8192}` | `4096` | SA FFT size; RBW = 2.4 MHz/N x 1.5. |
| `--zero-span` | off | SA power-vs-time capture at the center frequency. |
| `--trig-level DB` / `--trig-edge {rise,fall}` | auto / `rise` | Zero-span trigger level and edge. |
| `--max-decay DB/S` | `0` | Max-hold decay per second (0 = off). |
| `--unit {dBm,dBmV,dBuV,Vrms}` | `dBm` | SA display unit (readouts/charts; engine math stays dBm). |
| `--detector {rms,peak,sample,avg}` | `rms` | SA detector. `peak` takes the max per bin over the frames in each tile; `avg` averages their power. |
| `--detector-frames N` | `3` | Frames per tile for the peak/average detectors (slower but catches intermittent bursts). |
| `--avg-count {0,4,16}` | `0` | Trace average count (0 = default EMA; 4/16 = slower running average). |
| `--smooth-bins {1,3,5,9}` | `1` | VBW-style moving average over the trace (1 = off). |
| `--sa-rx {1,2}` | `1` | SA receive channel (RX1/RX2). VNA modes ignore it. |
| `--burst-monitor` | off | SA burst stats at the center LO (duty %, rate, peak/floor); adds ~110 ms per update. |
| `--rx-gain` / `--tx-atten` | `35.0` / `30.0` | AD9361 manual RX gain (`dB`, clamped to the board's `hardwaregain_available`) and TX attenuation (`>= 15 dB` safe limit). |
| `--cal-offset-db` | `1.0` | SA `0 dBFS` SMA power calibration offset (`dB`). |
| `--scalar-rx1` | off | Measure magnitude-only `\|S21\|` using `RX1` without a splitter reference. |
| `--source {iio,pl}` | `iio` | Spectrum source: host FFT on libiio blocks, or on-chip `sa_fft` frames from `sa_daemon`. |
| `--pl-host` / `--pl-port` | `192.168.5.200` / `9902` | `sa_daemon` address for `--source pl`. |
| `--pl-fs-in` / `--pl-decim` | `61.44e6` / `6` | AD9361 RX sample rate and PL DDC decimation (log2 R) for `--source pl`. |
| `--pl-hold` / `--pl-cal FILE` | off / empty | PL max-hold trace; frequency-dependent PL calibration JSON (`freqs_hz`, `offset_db`). |
| `--cal-file` / `--cal-step` | empty / none | JSON calibration file path and standard capture step (`thru`, `iso`, `short`, `open`, `load`). |
| `--touchstone-out` / `--json-out` | empty | Export `.s1p`/`.s2p` Touchstone file or full sweep JSON summary. |
| `--simulate` | off | Run offline calibrated RF/DUT/antenna simulator without hardware. |
| `--sim-mod {cw,bpsk,qpsk,qam16,ofdm,fm,gmsk}` | `cw` | Simulated SA signal modulation (`--simulate` only). PSK/QAM use 200 ksym/s RRC-0.35; OFDM uses 52 subcarriers at 18.75 kHz spacing (128-FFT, CP 32); FM uses 75 kHz deviation with a 1 kHz tone; GMSK uses BT=0.3. |
| `--sim-snr DB` | thermal | Simulated in-channel SNR in dB (noise referenced to `--ch-bw`). Omit for the 290 K / NF 4 dB thermal floor. |
| `--sim-duty PCT` / `--sim-rate HZ` | `100` / `40` | Simulated burst duty (100 = continuous) and burst repetition rate (`--simulate` only). |
| `--loopback` | off | 2R2T conducted self-test: drive `TX1->RX1` and `TX2->RX2`, force `s21`, plot raw `RX2/RX1` ratio without calibration. |
| `--fps HZ` | `30` | GUI refresh rate in Hz (clamped 5..60). The top-right readout shows achieved `sw/s` (measurement rate) and `fps` (GUI rate). |
| `--no-settings` | off | Do not read/write GUI `QSettings` (also honored via `VNA_SA_NO_SETTINGS=1`). |
| `--ensure-pl-bypass` | off | Force custom PL FPGA slot (`0x43C00000`) into raw bypass over SSH. |
| `--headless` / `--sweeps` / `--duration` | off / `1` / `0` | Non-GUI sweep mode, sweep count (`0` continuous), and GUI auto-close timeout (`s`). |

---

## 5. Offline Simulation, GUI & Test Verification

```bash
cd projects/vna-sa
make sim-sa       # Simulated -80 dBm carrier + thermal noise SA GUI
make sim-s21      # Simulated 2-pole BPF S21 VNA GUI
make sim-s11      # Simulated resonant antenna S11 + Smith Chart VNA GUI
make sim-burst    # Bursty-OFDM SA demo (13.5% duty @ 40 Hz, max-hold + burst monitor)
make test         # Run unit & integration test suite (30 tests: engine, sim, markers, measure, workspace, PL frames)
```

`pluto_vna_sa.py` automatically discovers active Wayland/X11 sockets under `$XDG_RUNTIME_DIR` and `/tmp/.X11-unix/` when launching PyQt5 from SSH or non-desktop shells, falling back cleanly to `offscreen` when no display exists.

### 5.1 Multi-Modulation SA Validation (`test_sa_channel_power_and_obw_across_modulations`)

Each modulation is injected at a known `-80 dBm` total power and `25 dB` in-channel SNR; the test asserts channel power within `±1.2 dB`, C/N within `±2 dB`, and noise-subtracted 99% occupied bandwidth (OBW) inside physical bounds. Measured results (200 ksym/s where applicable):

| Modulation | Channel power (dBm) | C/N (dB) | OBW99 (kHz) | Theory cross-check |
|---|---|---|---|---|
| `cw` | -80.04 | 24.66 | 1.8 | RBW-limited tone (RBW ≈ 879 Hz) |
| `bpsk` | -80.00 | 24.65 | 232.0 | RRC-0.35 @ 200 ksym/s |
| `qpsk` | -79.99 | 24.72 | 232.6 | same occupied BW as BPSK |
| `qam16` | -79.78 | 24.92 | 230.9 | same occupied BW as QPSK |
| `ofdm` | -80.55 | 23.71 | 890.6 | 52 x 18.75 kHz = 975 kHz null-to-null |
| `fm` | -80.01 | 24.70 | 153.5 | Carson: 2(75+1) = 152 kHz |
| `gmsk` | -80.01 | 24.59 | 176.4 | BT=0.3 @ 200 ksym/s |

OFDM C/N reads ~1 dB below the injected 25 dB because `--ch-bw 1.5 MHz` integrates noise over a wider band than the ~0.99 MHz signal — expected, not an error.

### 5.2 Measurement Methodology Notes

- **Noise floor / C-N:** bin powers of Gaussian noise are exponential. A plain `median/ln(2)` mean estimate is only unbiased while noise dominates the span; wide modulations (OFDM) bias it high. The engine instead uses a censored-exponential fixed point: iterate `mean(bins < 3*estimate) / ((1-4e^-3)/(1-e^-3))`, seeded from the 10th percentile. Converges to the true noise mean at any signal occupancy.
- **Channel power:** Parseval-normalized Hann FFT bin powers summed over `--ch-bw`, minus the estimated in-channel noise; reported in dBm via `dBFS - RX_gain + cal_offset`.
- **OBW99 (tests):** noise PSD estimated from bins *outside* the channel window, subtracted, then the 0.5%..99.5% cumulative-power span inside the window. Integrating over the whole sweep span would be dominated by out-of-band noise.
- **Burst metrics (`--burst-monitor`):** ~0.21 ms RMS envelope at the center LO; threshold = median + max(8 dB, 40% of the p95-median spread); duty from the thresholded envelope, rate from the median inter-edge interval of a debounced (2-up / 3-down) state; peak/floor at p95/p20.
- **Max-hold OBW / channel power:** noise floor = 10th percentile of the max-hold trace; OBW99 integrates the noise-subtracted max-hold spectrum weighted by `np.gradient(f)` (stitched grids are irregular); channel power sums the noise-subtracted bins inside `--ch-bw`. Both are omitted when no signal exceeds 3x the floor.
- **RX gain ceiling:** read from `hardwaregain_available` (71 dB on ADALM-PLUTO, 73 dB on PlutoSky) instead of a hardcoded clamp.

### 5.3 Burst / Max-Hold Validation (`test_sa_burst_monitor_duty_rate_simulated`, `test_sa_bursty_maxhold_obw_and_channel_power`)

Simulated OFDM at 13.5% duty / 40 Hz bursts, 25 dB in-channel SNR, `--span 4 MHz`, `--ch-bw 1.5 MHz`:

| Metric | Measured | Expected |
|---|---|---|
| Burst duty | 13.1% | 13.5% |
| Burst rate | 40.1 Hz | 40 Hz |
| Burst peak - floor | ~22 dB | 25 dB SNR |
| Max-hold OBW99 | 0.99 MHz | 52 x 18.75 kHz = 975 kHz |
| Max-hold channel power | -80.5 dBm | -80 dBm |

## 6. GUI Workspace, Markers & Performance (`--fps`)

### 6.1 Layout

The GUI is a two-column workspace (NanoVNA-Saver-inspired): a resizable `QSplitter` with a scrollable control panel on the left and a chart grid on the right.

- **Instrument panel:** mode (`sa`/`s21`/`s11`), Center/Span (SA) or Start/Stop (VNA), RX gain, TX attenuation, Single sweep. Fields are linked and re-labelled when the mode changes.
- **Chart grid:** each mode has its own cell layout (SA: spectrum + waterfall; S21: log-mag/phase/group-delay; S11: return loss/VSWR + Smith). Each cell has a header selector; choose any chart of the current mode (or empty). Selections are persisted per mode.
- **Markers:** two markers with an active selector and a delta option; live readout of frequency and mode-specific values.
- **Reference sweep:** capture the current sweep as a dimmed overlay, clear per mode.
- **Readout:** peak/channel power/C-N/burst/OBW (SA), best RL/VSWR/Z (S11), peak/min (S21), plus `N sw/s M fps`.
- **Actions:** Calibration…, Display…, Save PNG…, Export JSON…, Export Touchstone…, Load Cal….

### 6.2 Markers and reference traces

- **Click or drag** anywhere on a curve or the Smith chart to move the active marker; the other charts redraw their marker overlays without re-sweeping.
- Readouts are interpolated at the marker frequency and stay fixed while sweeps continue:
  - SA: frequency, max-hold level, live level
  - S21: `|S21|`, phase, group delay
  - S11: return loss, VSWR, `|Γ|`, `Z = R + jX`
- **Delta** shows Δf and the primary-level delta between the two markers (max-hold for SA, `|S21|` for S21, RL for S11).
- **Set current** captures the current sweep as a reference (SA live trace, S21 mag/phase/GD, S11 RL/VSWR/Γ) and draws it dimmed behind live data; **Clear** drops it for the current mode. References are kept per mode.
- The Smith chart draws constant-resistance/reactance circles plus SWR 2 and 5 circles. **Live S11 is only meaningful with a directional coupler/bridge and SOL calibration**; otherwise the status line shows `S11 RAW - needs coupler + SOL` and the trace is the raw ratio of two leakage paths. `make sim-s11` demos a calibrated resonant antenna (435 MHz, RL -33.8 dB, VSWR 1.04).

### 6.3 Display, calibration, files, shortcuts

- **Display…** (`Ctrl+D`): line width, marker size/labels, SA live/average/max-hold trace visibility.
- **Calibration…** (`Ctrl+K`): mode-appropriate steps (thru/iso for S21, short/open/load for S11), per-step captured timestamps, cal-file path with Save/Load, active-calibration status. Captures run on a worker thread; instrument controls are disabled while a step is in progress.
- **Mode help:** the `?` next to the mode selector (or `Ctrl+H`) opens a help dialog with wiring diagrams and calibration steps for SA/S21/S11. Switching into an uncalibrated S21/S11 shows a dismissible banner once per mode (with “Don’t show again” persisted); it hides automatically once the required calibration is captured. The status line then shows a compact `RAW`/`SOL` tag instead of repeating the full warning.
- **Files:** Save PNG grabs the chart area; Export JSON writes the current snapshot; Export Touchstone writes `.s1p`/`.s2p`; Load Cal imports a calibration JSON.
- **Shortcuts:** `Ctrl+1/2/3` switch SA/S21/S11, `Ctrl+R` set reference, `Ctrl+S` save PNG, `Ctrl+H` mode help.
- **Persistence:** window geometry, splitter, chart selections, and display options are stored in `QSettings('PlutoSky','vna-sa')` (`~/.config/PlutoSky/vna-sa.conf`). Pass `--no-settings` or set `VNA_SA_NO_SETTINGS=1` to keep the session ephemeral.

### 6.4 Performance

The GUI is a PyQt5 raster pipeline decoupled from the measurement worker:

- **Worker thread** runs sweeps back-to-back; results are published by atomic rebind of `_latest`, and `snapshot()` is lock-free, so the GUI never waits on a multi-point VNA sweep. A separate `_io_lock` serializes all libiio device access (worker sweeps vs. calibration captures).
- **GUI timer** (`--fps`, default 30 Hz, max 60) repaints only when a new sweep lands; the waterfall scrolls at data rate (throttled to ~30 rows/s), not at GUI tick rate.
- **Render caches:** curve axes/grid and Smith-chart circles are cached pixmaps (rebuilt only on resize, line-width or quantized y-range change); the waterfall is a pixel-sized RGB buffer with an incremental 256-entry colormap LUT; dense polylines are drawn without antialiasing; marker moves repaint only the affected chart.
- **Hardware path:** the RX LO is rewritten only when it actually changes (with a stale-DMA-buffer discard after a real retune), removing a network attribute write + 3 ms sleep from every steady-state SA sweep.

Measured on the bench (1908x1034 window, Wayland): SA **~160-175 sweeps/s with GUI at 31 fps** (397 sweeps/s headless); S21/S11 GUI **31 fps** with sweep rate set by the hop count (61 points ≈ 1 sweep/s, 19 ms/point); simulate SA **58 fps at `--fps 60`**. The workspace adds only a QSplitter and per-cell headers; the measurement/render pipeline is unchanged.

The readout shows `N sw/s M fps` (measurement rate vs. GUI rate) next to the per-mode status line. In SA mode the status line also appends `Burst X% @ Y/s | OBW Z MHz` once burst/max-hold metrics are available.

## 7. Known Limitations

- First sweep point after an LO retune can read low (PLL settling); discard it or re-sweep.
- Stitched wideband sweeps excise ±2 kHz around each tile LO (DC spike); those bins are gaps, not interpolated.
- Real-time SA uses the +650 kHz low-IF DC dodge only for spans ≤ 1.2 MHz; between 1.2 and 1.8 MHz the DC spike sits in-band.
- `--avg` applies to VNA point averaging; SA real-time traces use max-hold / EMA instead.
- S11 magnitude/phase are meaningless without a directional coupler and SOL calibration (raw ratio of two leakage paths).
- `--burst-monitor` adds one LO retune + ~110 ms capture per update (rate-limited to 250 ms) plus up to 25 ms of sweep-phase dither on stitched spans; leave it off for maximum sweep rate.
- Burst duty/rate are envelope statistics at the center LO (~0.21 ms windows), not per-packet analysis; they assume the burst energy is inside the captured 1.8 MHz slice.
- Max-hold OBW/channel power require a detectable signal; both are omitted when no bin exceeds 3x the estimated floor.
- Markers need at least one completed sweep; with no trace data a marker readout shows `--` and clicks are ignored. Smith-chart markers snap to the nearest measured sample.
- Chart-cell selections and marker/reference state are per mode and persisted in `~/.config/PlutoSky/vna-sa.conf`; use `--no-settings` for a clean, non-persistent workspace.

## 8. Hardware Validation Record (2026-12-14, ADALM-PLUTO @ 192.168.200.1)

Rig: `TX1 -> 30 dB pad -> RX1`, `TX2 -> 20 dB pad -> RX2` (conducted, no antennas).

- Independent dual-tone probe: `RX2/RX1 = +10.26 dB` vs +10.00 dB expected; phase coherent.
- `--loopback` sweep 2410-2500 MHz: `+10.2 .. +10.7 dB` flat; group delay ≈ 0 ns. At RX gain 50 both ADCs clip and the ratio collapses to +0.35 dB — use ≈ 30 dB with these pads.
- SA thermal floor at RX gain 55: `-117.9 dBm / 200 kHz` vs `-117 dBm` theory (290 K + NF 4 dB); censored and median estimators agree on pure noise.
- GUI verified visually in all three modes plus simulate OFDM/QPSK spectra; mode switching (`sa -> s21 -> s11`) reopens the device live without crashes.

### 8.1 On-chip spectrum source (`--source pl`, `sa_fft`)

`fpga-platform` profile `sa_fft` (VERSION `0x0001000A`) adds a DDC + 4096-point
FFT core inside the PlutoSky user slot and streams dBFS frames over UDP from
`sa_daemon`. The host consumes them with the same markers, detectors, holds,
measurements, units, limits and CSV export as the libiio path:

```bash
# on the RX board (after loading the sa_fft bitstream)
# (or from the host: BOARD_IP=192.168.5.200 ../fpga-platform/scripts/deploy-sa-daemon.sh)
scp -O ../fpga-platform/target/sa_daemon root@192.168.5.200:/tmp/
ssh root@192.168.5.200 'chmod +x /tmp/sa_daemon; \
  nohup /tmp/sa_daemon -r 61440000 -d 6 -f 30 >/tmp/sa_daemon.log 2>&1 &'

# on the host: quick terminal trace (no GUI)
make pl-peek PL_HOST=192.168.5.200 PL_CENTER=1e9
./tools/pl_peek.py --host 192.168.5.200 --center 1e9 --hold   # PL max-hold trace
./tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 8   # PL zero-span power trace (1.09 s span)
./tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 8 --trig-level-db -50  # with PL rising trigger

# or the full GUI
make sa-pl PL_HOST=192.168.5.200 PL_CENTER=1e9
# equivalent raw command:
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa --source pl \
    --center-freq 2450e6 --pl-fs-in 61440000 --pl-decim 6
```

With `-r 61.44e6 -d 6` the PL runs at 960 kSPS, giving a 0.96 MHz span and
234.375 Hz RBW per 4096-point frame (the `sa_fft8k` profile doubles the FFT to
8192 points for 117.19 Hz RBW at the same span); the AD9361 LO follows `--center-freq` and the
daemon applies the analytic CIC droop correction and Hann window power
normalization (the PL DDC scales the 12-bit ADC stream x16), so PL bin levels
match the libiio PSD path. Register/frame details and
the RTL verification gates live in
[`fpga-platform/docs/sa-fft-slot.md`](../fpga-platform/docs/sa-fft-slot.md).
Full bench characterization (limits, signal types, modulation results, calibration):
[`sa-fft-bench-report.md`](../fpga-platform/docs/sa-fft-bench-report.md).
The frame span is `fs_dec` (the full complex span the PL analyzes). Requesting
a wider span (for example `--span 4e6`) makes the host step the AD9361 LO
across overlapping tiles and stitch the PL frames; narrowing the span below
`fs_dec` shows the full frame. Use `--pl-decim 7` for 117 Hz RBW (480 kHz
span). The PL zero-span power trace (`tools/pl_zerospan.py`, `SAFFZS`) reads
pulse width/period/duty over a 4096-sample time trace and supports the PL
edge trigger (`SAFFTRIG`, `--trig-level-db`); the GUI trigger capture and the
VNA modes remain on the libiio path in this phase.
The analog preselector/RBW/log-detector chain of a tinySA is still external
hardware; the PL provides the deterministic processing core.

### 8.2 Worked example: generate a waveform on the TX board, measure it with the PL SA

This walk-through was captured live with the current bench and bitstreams:
`.201` (TX board, `bypass` profile) drives `TX1` through a **30 dB SMA pad**
into `.200` (`RX1`, `sa_fft` `0x0001000A` + `sa_daemon`, 4096-point Hann FFT,
`DECIM=2^6` -> 0.96 MHz span / 234.375 Hz RBW, RX gain 35 dB, RX LO 1.000 GHz,
TX attenuation 30 dB). Every trace below is a real PL frame captured from
`sa_daemon` (UDP 9902) and rendered from the raw frame data; no simulation is
involved.

![Bench setup](docs/images/pl_sa_bench_setup.png)

*Bench setup: `tx_signal.py` on `.201 TX1` -> 30 dB pad -> `.200` `sa_fft`
user slot (x16 ADC gain, DDC/CIC, 4096-pt FFT + zero-span, banked RAM) ->
`sa_daemon` UDP 9902 -> host `vna-sa`.*

![Gallery](docs/images/pl_sa_gallery.png)

*Gallery — four TX-generated waveforms measured on the same PL SA: CW,
two-tone with IMD3, FM with 99 % occupied bandwidth, and a 10 ms / 100 ms
pulse train with zero-span and edge trigger.*

#### Generate and measure

Terminal 1 — waveform on the TX board (`projects/vna-sa`):

```bash
# CW 1.0003 GHz
./tools/tx_signal.py --freq 1.0003e9 --mode cw --atten 30
# Two-tone, 50 kHz spacing
./tools/tx_signal.py --freq 1.0003e9 --mode two-tone --spacing 50e3 --atten 30
# AM 1 kHz, depth 0.8
./tools/tx_signal.py --freq 1.0003e9 --mode am --mod-freq 1e3 --mod-depth 0.8 --atten 30
# FM 1 kHz modulation, 25 kHz deviation
./tools/tx_signal.py --freq 1.0003e9 --mode fm --mod-freq 1e3 --deviation 25e3 --atten 30
# Pulsed RF 10 ms on / 100 ms period at 1.0 GHz
./tools/tx_signal.py --freq 1e9 --mode pulse --pulse-period 0.1 --pulse-width 0.01 --atten 30
```

Terminal 2 — measurement on the PL spectrum analyzer (`.200` runs `sa_daemon`):

```bash
# Quick terminal trace / zero-span / trigger
./tools/pl_peek.py --host 192.168.5.200 --center 1e9 --frames 5
./tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 4   # AM envelope (68 ms trace)
./tools/pl_zerospan.py --host 192.168.5.200 --center 1e9 --deem 8 \
    --trig-level-db -50 --trig-edge rise                            # pulse trace + rising trigger

# Same PL stream through the full GUI
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa --source pl \
    --center-freq 1e9 --rx-gain 35

# Or a headless JSON capture for scripting / custom analysis
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa --source pl --center-freq 1e9 \
    --span 960000 --rx-gain 35 --headless --sweeps 1 --json-out /tmp/pl_frame.json
```

#### Measured results (current conditions)

| Waveform (TX command) | Key measured values |
| --- | --- |
| CW — `--freq 1.0003e9 --mode cw` | Peak `1000.300234 MHz` at `-10.22 dBFS`; median Hann-bin floor `-85.0 dBFS`; RBW `234.375 Hz`, span `0.96 MHz` |
| Two-tone — `--mode two-tone --spacing 50e3` | Tones `1000.2754 / 1000.3253 MHz` at `-16.82 / -15.93 dBFS`; spacing `49.92 kHz`; IMD3 `-71.7 / -70.8 dBFS` (`-55.8 / -54.9 dBc`) |
| AM — `--mode am --mod-freq 1e3 --mod-depth 0.8` | Carrier `1000.3002 MHz` at `-15.32 dBFS`; sidebands at ±1 kHz (`-22.88 / -24.22 dBFS`, bin-scalloping limited); zero-span envelope depth **0.80** (commanded 0.80) |
| FM — `--mode fm --mod-freq 1e3 --deviation 25e3` | 99 % occupied bandwidth `54.1 kHz` (Carson 52 kHz); inferred deviation `26.1 kHz` (25 kHz commanded); −20 dB width `57.2 kHz` |
| Pulse — `--freq 1e9 --mode pulse --pulse-period 0.1 --pulse-width 0.01` | 11 pulses in 1.092 s; width `10.40 ms`, period `100.00 ms`, duty `10.5%`; peak `-9.31 dBFS`, floor `-56.20 dBFS`; PL rising trigger at −50 dBFS -> `46.93 ms` |

#### Figures

**CW 1.0003 GHz — spectrum, peak marker and noise floor**

![CW spectrum](docs/images/pl_sa_cw.png)

**Two-tone 50 kHz — tone resolution, spacing and IMD3**

![Two-tone spectrum](docs/images/pl_sa_two_tone.png)

**AM 1 kHz depth 0.80 — spectral sidebands and zero-span envelope**

![AM spectrum and zero-span envelope](docs/images/pl_sa_am.png)

**FM 1 kHz modulation, 25 kHz deviation — 99 % occupied bandwidth and deviation estimate**

![FM spectrum](docs/images/pl_sa_fm.png)

**Pulse train 10 ms / 100 ms — zero-span trace, width/period/duty and edge trigger**

![Pulse zero-span and trigger](docs/images/pl_sa_pulse.png)

*Notes: PL spectrum frames are calibrated in true ADC dBFS (the DDC scales the
12-bit ADC stream x16 and the daemon adds the Hann +4.26 dB window
normalization), matching the libiio PSD path to ≈0.5 dB. The CW, two-tone, AM
and FM figures use 1.0003 GHz RF; the pulse uses 1.0 GHz. Zero-span measures
total power in the full `fs_dec` bandwidth and has no CIC droop correction, so
keep carriers near LO center for absolute zero-span level. Figures are
regenerated from the raw PL frames with the bench conditions noted in each
footer.*

## 9. tinySA-style SA tools & TX signal generator

The SA workspace now includes a tinySA-inspired measurement set:

- **Marker search/ops** (SA Measure): Peak, Max→/Min←, →Center, Noise marker (dBm/Hz).
- **Measurements**: Spurs (top peaks with dBc/Δf), Harmonics H2–H5 (retunes the SA), ACPR, -3 dB width, OBW at −20 dB, SNR; a live **Signal reading** panel with guidance hints.
- **Detector**: RMS, **Peak** (max per bin over 1–8 frames per tile), Sample, or Average — peak detection catches short bursts within a sweep.
- **Trace / RBW**: min-hold, freeze, max-hold decay (3/6/12 dB/s), clear, trace average count (off/4/16), VBW smoothing (3/5/9 bins), FFT size 1024–8192 (RBW 3.5 kHz–439 Hz), pause/single.
- **Trace math**: tracking marker (follows the peak), A−R (live minus reference) and Normalize (peak at 0 dB) display modes.
- **Zero span + trigger**: `--zero-span` or the Zero span checkbox, auto/manual level, rise/fall edge, Single capture; time chart with pulse width/period/duty.
- **Units / limit / bands**: dBm/dBmV/dBµV display, editable limit line with PASS/FAIL, FM/ISM/ham band overlays.
- **Presets/CSV**: Save/Load setup JSON and Export CSV (`freq_MHz, psd_dbm, max_hold_dbm, avg_dbm, min_hold_dbm`).
- Shortcuts: `Ctrl+1/2/3` modes, `Ctrl+R` reference, `Ctrl+S` PNG, `Ctrl+H` mode help, `Ctrl+G` TX generator.

**TX signal generator** (`tools/tx_signal.py`, `make tx-gen`): CW / two-tone / AM / FM / pulse on `.201` TX1, baseband carrier at +100 kHz, cyclic DMA, 30 dB atten default (≥20 enforced), cleanup mutes TX. Requires the `bypass` bitstream on `.201`:

```bash
projects/fpga-platform/scripts/load-fpga.sh --ip 192.168.5.201 --profile bypass
make tx-gen    # 1 GHz CW, 30 dB atten
# or: tools/tx_signal.py --freq 1e9 --mode pulse --atten 30
```

Safety: keep ≥20 dB TX atten and external SMA pads (RX max +2.5 dBm).

Hardware validation (1 GHz CW, 30 dB atten + 30 dB pad): SA 1 MHz, gain 25 → peak 1000.000 MHz, −44.4 dBm, C/N 56.8 dB, RBW 879 Hz.

PL-source hardware validation (2026-12-14, `.201 TX1 -> 30 dB -> .200 RX1`):
1.0003 GHz CW reads `1000.299988 MHz` in the PL frame (host libiio FFT:
`1000.300039 MHz`, 51 Hz agreement); two-tone 50 kHz spacing reads
`50.08 kHz` between peaks with `-44.4/-44.2 dBFS` and IMD `-70.6/-71.0 dBFS`. Use **Spurs**, **Harmonics**, **-3 dB**, **OBW**, **Noise** on the tone; pulse/AM with **Zero span** to read width/period/duty.

## 10. Specifications (PlutoSky)

| Parameter | Value | Status |
|---|---|---|
| RF range | 70 MHz – 6 GHz | typical (AD9361) |
| ADC/DAC | 12-bit, 2.4 MSPS processing | measured |
| SA real-time span | ≤1.8 MHz (low-IF ≤1.2 MHz); stitched above | measured |
| PL spectrum source | 0.96 MHz complex span, 234.375 Hz RBW, 4096 bins (`sa_fft`, 61.44/64) | live on .200 |
| RBW | 879 Hz at FFT 4096; 3.5 kHz–439 Hz with 1024–8192 | measured/calculated |
| DANL | −117.9 dBm/200 kHz @55 dB ≈ −170.9 dBm/Hz | measured |
| Amplitude accuracy | ±2 dB absolute (uncalibrated), ±0.5 dB relative | typical |
| Frequency accuracy | board XO; 0.39 ppm measured inter-board @1 GHz | measured |
| SSB phase noise / TOI / 1 dB compression | not characterized | — |
| Max RX input | +2.5 dBm CW; recommend ≤ −10 dBm | datasheet |
| Max TX | PGA-102+ +15…+20 dBm @0 dB atten; ≥20 dB atten + pads | datasheet |
| SA sweep rate | 397 sw/s headless, 160–175 GUI (1 MHz real-time); 5.3 sw/s @20–25 MHz stitched | measured |
| VNA | S21/S11, 51 points default, 19 ms/point, SOL/Thru-Iso, Touchstone v1 | measured |
| VNA relative accuracy | 0.26 dB on +10 dB loopback | measured |
| Compliance | datasheet-style typical values; no formal calibration/EMI quasi-peak; “not characterized” where unmeasured | — |
