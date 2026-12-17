# PlutoSky 7020 FM Radio Receiver Demo (`RX`)

Quickstart guide to run the standalone RX-only broadcast WBFM / narrowband NBFM receiver ([`RX/fm_rx.py`](RX/fm_rx.py)) on **PlutoSky 7020** (`v0.38`) or **ZedBoard + AD-FMCOMMS2/3** over Gigabit Ethernet (`libiio :30431`), or offline using the built-in calibrated simulator.

> **Full Technical & Field Reference:** For system diagrams, multi-rate filter specs, DSP equations, simulation plots, and complete field-by-field explanations (all GUI buttons, telemetry cards, plots, CLI flags, UDP JSON/JSONL/`fmau` schemas, and hardware CSRs), see [`docs/fm-radio-architecture-and-math.md`](docs/fm-radio-architecture-and-math.md) and [`docs/README.md`](docs/README.md).

![PlutoSky FM Radio Receiver System Block Diagram](docs/assets/fm_system_block_diagram.svg)

---

## 1. Prerequisites

Run all commands from `projects/fm-radio/`:

```bash
cd projects/fm-radio
```

- **Live hardware:** PlutoSky 7020 or ZedBoard connected over Ethernet (`DEFAULT_RX_IP = 192.168.5.200`, `iiod` on TCP port `30431`), with an FM antenna (or `>= 30 dB` attenuated bench signal) connected to **`RX1`**.
  > **Safety:** Never drive AD9361 `RX1` above **`+2.5 dBm` CW**.
- **Custom FPGA bitstreams (`--pl-dc-blocker` / `--ensure-pl-bypass`):**
  - If `dfe_rf` v2.1 (`0x44464531` @ `0x43C00000`) is loaded, pass **`--pl-dc-blocker`** to automatically enable hardware RX DC blocking (`CTRL=0x00000066`) at startup and automatically restore bit-exact bypass (`CTRL=0x00000083`) on exit in **one command**.
  - If an `ofdm_phy` bitstream is active in RAM, pass `--ensure-pl-bypass` to reset `user_slot_0` (`0x43C0000C = 0x00000083`) or reboot the board.

---

## 2. Running the RX Demo

### A. Live Broadcast FM with PyQt5 GUI + Host Speaker

![FM receiver tuned to 95.6 MHz with the RF spectrum and I/Q phasor](docs/assets/fm_gui_tab1_rf_phasor.png)

```bash
# Tune to broadcast WBFM 95.6 MHz with voice enhancement and local speaker output
./RX/fm_rx.py --rx-uri ip:192.168.5.201 --freq 95.6e6 --rx-gain 50 --voice-enhance --local-audio

# Single-command hardware dfe_rf RX DC blocker (auto enables CTRL=0x66 and restores CTRL=0x83 on exit):
./RX/fm_rx.py --rx-uri ip:192.168.5.201 --freq 95.6e6 --rx-gain 50 --voice-enhance --local-audio --pl-dc-blocker

# Auto-gain (slow_attack) mode across varying broadcast signal strengths
./RX/fm_rx.py --rx-uri ip:192.168.5.201 --freq 87.7e6 --gain-mode slow_attack --voice-enhance --local-audio
```

- Quick shortcuts in the GUI: pick `VOH FM 87.7`, `VOV Traffic 91.0`, `VOH FM 95.6`, or `VOH FM 99.9` from the `Stations` menu, click **`Scan Band`** to sweep `87.5–108.0 MHz`, or use **`◀ Seek` / `Seek ▶`**.

### B. Headless CLI with Host Speaker

```bash
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 99.9e6 --rx-gain 50 --voice-enhance --local-audio --headless
```

*(Note: `--local-audio` must be specified explicitly in `--headless` mode.)*

### C. FM Band Scan (`87.5–108.0 MHz`)

```bash
# Scan live hardware and print locked stations (rejecting unmodulated CW spurs)
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --scan --rx-gain 50 --headless

# Auto-scan immediately inside the GUI
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --scan --rx-gain 50 --voice-enhance --local-audio
```

### D. Stream Demodulated Stereo Audio over LAN UDP (`ffplay`)

```bash
# Terminal 1: RX receiver streams 48 kHz 16-bit stereo PCM over UDP :9950
./RX/fm_rx.py --rx-uri ip:192.168.5.200 --freq 95.6e6 --rx-gain 50 --voice-enhance --udp-audio-dest 127.0.0.1:9950 --headless

# Terminal 2: Play on any LAN host (FFmpeg 7+/8+/9+)
ffplay -nodisp -fflags nobuffer -flags low_delay -f s16le -sample_rate 48000 -ch_layout stereo udp://127.0.0.1:9950
```

### E. Offline Demo & Verification (No RF Hardware Needed)

```bash
make sim-rx        # Launch RX GUI on calibrated -80 dBm thermal-noise channel
make sim-band      # Launch RX GUI on offline multi-station band (91.0 / 99.9 / 104.5 MHz) & auto-scan
./RX/fm_rx.py --simulate-band --scan --headless   # CLI scan verification (rejects 100.0 MHz CW spur)
make test          # Run automated test suite (14 tests)
```

---

## 3. Common Quick Fixes

| Symptom | Fix |
|---|---|
| `Wave Lock` is `LOCKED` (`sq=OPEN`), but no sound | Check `Mute` is off; in `--headless` mode pass `--local-audio`; verify `Speaker / UDP` shows `pw-play (ON)`. |
| `ffplay` rejects `-ac 2` | Use modern FFmpeg flag `-ch_layout stereo` instead of `-ac 2`. |
| Adjacent `±200 kHz` station bleeds through | Change `IF BW` in GUI (or `--if-bw`) from `auto` to `150k` or `110k`. |
| Zero/corrupted I/Q after `fpga-platform` demos | Add `--ensure-pl-bypass` or reboot PlutoSky to restore stock `v0.38` PL. |
