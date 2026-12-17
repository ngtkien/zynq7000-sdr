# `projects/fm-radio/` Engineering Documentation & Simulation Index

Technical architecture, multi-rate datapath specifications, mathematical derivations, vector diagrams, and reproducible DSP simulation benchmarks for the PlutoSky 7020 / ZedBoard **FM Radio Receiver** (`RX/fm_rx.py`, `fm_radio_common.py`, `fm_radio_ui.py`).

## Documents

| Document | Contents |
|---|---|
| [`fm-radio-architecture-and-math.md`](fm-radio-architecture-and-math.md) | Complete RX system architecture, multi-rate datapath, filter specs, full mathematical formulation, simulation results, and complete field-by-field reference (GUI, CLI, Telemetry JSON/JSONL/`fmau`, CSRs, DSP `meta`). |
| [`fm-95.6mhz-3min-noise-analysis.md`](fm-95.6mhz-3min-noise-analysis.md) | 3-minute (`180 s`) live OTA broadcast capture report (`95.6 MHz VOH FM` on PlutoSky `.201`) with live PyQt5 GUI screenshots and RF/MPX/audio noise analysis. |
| [`fm-dfe-vs-bypass-ab-test.md`](fm-dfe-vs-bypass-ab-test.md) | Live back-to-back hardware A/B benchmark comparing `dfe_rf` v2.1 (`CTRL=0x66` DC blocker) against `bypass` (`CTRL=0x83` + 3-min baseline) on `95.6 MHz`. |
| [`../README.md`](../README.md) | RX-only demo quickstart guide and common troubleshooting. |

## Diagrams & Simulation Plots (`assets/`)

| Asset | Generator | Contents |
|---|---|---|
| [`assets/fm_system_block_diagram.svg`](assets/fm_system_block_diagram.svg) | [`generate_diagrams.py`](generate_diagrams.py) | End-to-end RX-only host-board-RF architecture (AD9361 RX1, Zynq PL bypass `@0x43C00000`, `libiio :30431`, UDP audio/telemetry, PipeWire/ALSA). |
| [`assets/fm_datapath_rates_and_filters.svg`](assets/fm_datapath_rates_and_filters.svg) | [`generate_diagrams.py`](generate_diagrams.py) | RX multi-rate DSP chain (`2.4 MSPS -> 480 kSPS -> 48 kSPS`), filter tap counts/cutoffs, AFC feedback loop, Low-IF RF spectrum plan, and WBFM MPX spectrum layout. |
| [`assets/fm_sim_curves.svg`](assets/fm_sim_curves.svg) | [`../sim/simulate_fm_radio.py`](../sim/simulate_fm_radio.py) | Measured receiver simulation curves: WBFM/NBFM sensitivity (`-130..-60 dBm`), filter/EQ responses, stereo Auto Hi-Blend separation, and two-stage band scanner CW spur rejection. |
| [`assets/fm_gui_tab1_rf_phasor.png`](assets/fm_gui_tab1_rf_phasor.png) | [`../RX/fm_rx.py`](../RX/fm_rx.py) | Live PyQt5 GUI capture (Tab 1: Low-IF RF Spectrum `±240 kHz`, I/Q Phasor Circle, Pipeline Ribbon & Telemetry Cards on `95.6 MHz`). |
| [`assets/fm_gui_tab2_mpx_audio.png`](assets/fm_gui_tab2_mpx_audio.png) | [`../RX/fm_rx.py`](../RX/fm_rx.py) | Live PyQt5 GUI capture (Tab 2: `0..65 kHz` MPX Spectrum, `0..16 kHz` Audio PSD, and `L/R` Audio Waveform on `95.6 MHz`). |
| [`assets/fm_3min_noise_analysis.png`](assets/fm_3min_noise_analysis.png) | `analyze_fm_3min.py` | 4-panel `180 s` RF/MPX/Audio noise breakdown (time-series fading + click spikes, `94.4..96.3 MHz` spurs, `f^2` MPX spectrum, and Pre/Post-DSP Audio PSD). |
| [`assets/fm_3min_audio_spectrogram.png`](assets/fm_3min_audio_spectrogram.png) | `analyze_fm_3min.py` | Side-by-side `0..22 kHz` spectrogram comparing Pre-Voice-DSP vs `--voice-enhance` output across the live `95.6 MHz` capture. |
| [`assets/fm_dfe_vs_bypass_comparison.png`](assets/fm_dfe_vs_bypass_comparison.png) | `run_dfe_ab.py` | 4-panel hardware A/B comparison (`dfe_rf` v2.1 `CTRL=0x66` DC-blocker vs `CTRL=0x83` Bypass reference & 3-min baseline). |
| [`assets/fm_gui_dfe_dc_active.png`](assets/fm_gui_dfe_dc_active.png) | [`../RX/fm_rx.py`](../RX/fm_rx.py) | Live PyQt5 GUI screenshot while `dfe_rf` v2.1 PL DC blocker (`CTRL=0x66`) is running on PlutoSky `.201`. |

## Regenerating Diagrams & Running Simulations

```bash
cd projects/fm-radio

# Regenerate RX architecture & datapath SVG diagrams
make docs-assets

# Run all 6 DSP simulation benchmarks & regenerate docs/assets/fm_sim_curves.svg
make sim-suite

# Run the 14 unit + integration tests
make test
```
