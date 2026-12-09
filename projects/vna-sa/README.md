# PlutoSky 7020 Standalone Spectrum Analyzer & 2R2T Vector Network Analyzer

Standalone RF test-instrument suite ([`pluto_vna_sa.py`](pluto_vna_sa.py)) that turns **one PlutoSky 7020** (`70 MHz - 6 GHz`, stock vendor Linux `v0.38` over Gigabit Ethernet `libiio` `:30431`) into a **Spectrum Analyzer (`sa`)**, **2-Port Vector Transmission Analyzer (`s21`)**, or **1-Port Antenna Reflection VNA (`s11` with 3-term SOL calibration & Smith Chart)** — leaving your second PlutoSky dedicated to radio links such as `projects/ofdm-link/` or `projects/fm-radio/`.

---

## 1. Architecture & Measurement Capabilities

```mermaid
flowchart TB
    HW["PlutoSky 7020 (AD9361 @ 2.4 MSPS over Gigabit Ethernet libiio)"]
    HW -->|"sa: RX1 (+650 kHz Low-IF\nor 1.8 MHz LO steps)"| SA["Spectrum Analyzer\nHann FFT + Peak Marker +\nMax Hold / Avg + Channel Power + Waterfall"]
    HW -->|"s21: TX1 NCO (-250 kHz)\nRX1 Ref + RX2 Meas (Shared RX_LO)"| S21["2-Port VNA (S21)\nVector Ratio V_RX2 / V_RX1 +\nThru/Iso Cal + Group Delay + .s2p"]
    HW -->|"s11: TX1 -> Coupler/Bridge\nRX1 Forward + RX2 Reflected"| S11["1-Port Antenna VNA (S11)\n3-Term SOL Mobius Cal + Return Loss\n+ VSWR + Smith Chart Z + .s1p"]
```

| Mode | Native with Board Only? | External RF Hardware Required | DSP & Calibration Method |
|---|---|---|---|
| **Spectrum Analyzer (`sa`)** | **Yes** (OTA) | None for OTA; `>= 20-60 dB` SMA attenuators if cabled | Real-time Low-IF (`+650 kHz` offset hiding Zero-IF DC spike) when `span <= 1.8 MHz`; stepped-LO stitched sweep (`1.8 MHz` tiles) for wider spans up to `70 MHz - 6 GHz`. |
| **2-Port VNA (`s21`: Gain, Phase & Group Delay)** | **Scalar `\|S21\|`** via `--scalar-rx1`; **Vector `S21`** needs a splitter | **Attenuator (`>= 20 dB`)** + **2-way RF splitter** (`TX1` -> `RX1` ref & `DUT -> RX2`) | `RX1` and `RX2` share AD9361's `RX_LO` PLL (`TXLO = f + 250 kHz`, TX NCO `= -250 kHz`, stimulus at `+100 kHz` IF), making `V_RX2 / V_RX1` phase-coherent across frequency hops. Supports `Thru + Isolation` calibration and `.s2p` export. |
| **1-Port Antenna VNA (`s11`: Return Loss / VSWR / Smith)** | **No (needs external bridge/coupler)** | **RF directional coupler / bridge** + **Short / Open / 50 Ohm Load** SMA standards | `RX1` samples incident wave, `RX2` samples reflected wave. Solves 3-term SOL Möbius error model ($E_d, E_s, E_r$) to recover $\Gamma$, Return Loss, VSWR, $Z = R + jX\ \Omega$, and `.s1p` Touchstone output. |

### Calibration Math & Touchstone Export
- **2-Port Vector Transmission (`s21`):**
  $$S_{21,\text{cal}}(f) = \frac{M_{\text{DUT}}(f) - M_{\text{iso}}(f)}{M_{\text{thru}}(f) - M_{\text{iso}}(f)}$$
  where $M = V_{\text{RX2}} / V_{\text{RX1}}$ at the `+100 kHz` tone bin, and group delay is computed numerically from unwrapped calibrated phase $\tau_g = -\frac{1}{2\pi}\frac{d\phi}{df}$.
- **1-Port 3-Term SOL Reflection (`s11`):**
  Solves directivity ($E_d$), source match ($E_s$), and reflection tracking ($E_r$) from `short` ($\Gamma = -1$), `open` ($\Gamma = +1$), and `load` ($\Gamma = 0$) captures:
  $$\Gamma_{\text{DUT}} = \frac{M - E_d}{E_s (M - E_d) + E_r}, \quad \text{RL}_{\text{dB}} = -20\log_{10}|\Gamma_{\text{DUT}}|, \quad \text{VSWR} = \frac{1 + |\Gamma_{\text{DUT}}|}{1 - |\Gamma_{\text{DUT}}|}, \quad Z_{\text{DUT}} = 50\frac{1+\Gamma_{\text{DUT}}}{1-\Gamma_{\text{DUT}}}$$
- **Touchstone Export (`--touchstone-out`):** Writes Touchstone v1 `# Hz S RI R 50` (`.s1p` for `s11`, `.s2p` for `s21`).

---

## 2. Hardware Safety Notice (`PGA-102+` TX PA)

PlutoSky 7020 uses Mini-Circuits `PGA-102+` TX output amplifiers (`+15..+20 dBm` at `0 dB` TX attenuation), while AD9361 `RX1`/`RX2` inputs have a **`+2.5 dBm` max CW rating**.
- **Never** cable `TX1` directly to `RX1`/`RX2` at `0 dB` TX attenuation.
- Keep `--tx-atten >= 20 dB` and place `>= 20 dB` external SMA fixed attenuators on all conducted VNA/SA loops.
- If a custom `fpga-platform` bitstream is loaded in PL RAM, pass `--ensure-pl-bypass` to force raw ADI IIO DMA bypass (`0x43C00000` -> `CTRL=0x83`).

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

---

## 4. Complete CLI Option Reference ([`pluto_vna_sa.py`](pluto_vna_sa.py))

| Option | Default | Description |
|---|---|---|
| `--board {rx,tx}` | `rx` | Select bench board (`rx` -> `192.168.5.200`, `tx` -> `192.168.5.201`, overridable via `RX_IP`/`TX_IP`/`RX_URI`/`TX_URI`). |
| `--uri URI` | empty | Explicit `libiio` URI (e.g., `ip:192.168.201.1`). Overrides `--board`. |
| `--mode {sa,s21,s11}` | `sa` | Instrument mode: Spectrum Analyzer, 2-port $S_{21}$, or 1-port $S_{11}$. |
| `--center-freq` / `--span` | `433.92e6` / `1.0e6` | SA center frequency and span (`<= 1.8 MHz` real-time, `> 1.8 MHz` wideband stitched). |
| `--start-freq` / `--stop-freq` / `--points` | `400e6` / `480e6` / `51` | VNA sweep start/stop frequency (`Hz`) and point count. |
| `--avg` | `1` (SA/sim) or sweep avg | FFT averages per frequency point / trace averaging. |
| `--ch-bw` | `200e3` | SA channel power integration bandwidth (`Hz`). |
| `--rx-gain` / `--tx-atten` | `55.0` / `25.0` | AD9361 manual RX gain (`dB`) and TX attenuation (`>= 15 dB` safe limit). |
| `--cal-offset-db` | `1.0` | SA `0 dBFS` SMA power calibration offset (`dB`). |
| `--scalar-rx1` | off | Measure magnitude-only `\|S21\|` using `RX1` without a splitter reference. |
| `--cal-file` / `--cal-step` | empty / none | JSON calibration file path and standard capture step (`thru`, `iso`, `short`, `open`, `load`). |
| `--touchstone-out` / `--json-out` | empty | Export `.s1p`/`.s2p` Touchstone file or full sweep JSON summary. |
| `--simulate` | off | Run offline calibrated RF/DUT/antenna simulator without hardware. |
| `--ensure-pl-bypass` | off | Force custom PL FPGA slot (`0x43C00000`) into raw bypass over SSH. |
| `--headless` / `--sweeps` / `--duration` | off / `1` / `0` | Non-GUI sweep mode, sweep count (`0` continuous), and GUI auto-close timeout (`s`). |

---

## 5. Offline Simulation, GUI & Test Verification

```bash
cd projects/vna-sa
make sim-sa       # Simulated -80 dBm carrier + thermal noise SA GUI
make sim-s21      # Simulated 2-pole BPF S21 VNA GUI
make sim-s11      # Simulated resonant antenna S11 + Smith Chart VNA GUI
make test         # Run unit & integration test suite (5/5 OK)
```

`pluto_vna_sa.py` automatically discovers active Wayland/X11 sockets under `$XDG_RUNTIME_DIR` and `/tmp/.X11-unix/` when launching PyQt5 from SSH or non-desktop shells, falling back cleanly to `offscreen` when no display exists.
