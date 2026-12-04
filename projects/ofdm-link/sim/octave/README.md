# Octave / MATLAB 802.11a/g OFDM reference models

Host-only PHY models: transmit, receive, image fragmentation, and regression
tests. Files are **MATLAB-compatible** (no Octave-only syntax). This is a
**simulation / validation** stack — not a live RF viewer. For over-the-air
captures and PNG spectrograms, see `../../rf-demos/waveform-lab/`.

Related reports: `../../reports/sim/` ([octave-setup.md](../../reports/sim/octave-setup.md), [ofdm-tx-model.md](../../reports/sim/ofdm-tx-model.md), [ofdm-rx-model.md](../../reports/sim/ofdm-rx-model.md), [golden-captures-initial.md](../../reports/sim/golden-captures-initial.md), [e2e-image-simulation.md](../../reports/sim/e2e-image-simulation.md)).

**Evaluation standard (metrics, PASS thresholds, what blocks FPGA/RF work):**
[`../../../../docs/ofdm-link/simulation-before-fpga-evaluation.md`](../../../../docs/ofdm-link/simulation-before-fpga-evaluation.md)
— Stage **S1** is this directory’s mandatory suite.

Hard-won rules (also in repo `AGENTS.md`):

- Cast payload bytes to `double` before bit arithmetic (Octave/MATLAB integer
  division rounds).
- Loopback alone cannot catch consistently-wrong blocks — validate against
  openofdm golden captures / `refdec`.
- Detection uses LTS-pair verification (peaks 64 samples apart), not plain STF
  autocorrelation plateaus.
- Scrambler is self-synchronizing; RX must not assume the TX seed.

---

## 1. Prerequisites

```bash
# One-time (user scope, no root) — see reports/sim/octave-setup.md
flatpak install --user -y flathub org.octave.Octave
flatpak run org.octave.Octave --no-gui --eval 'disp(version())'
```

Optional for golden-capture scripts:

```bash
# from repo root
python3 scripts/sync-repos.py thirdparty/open-sdr/openofdm
```

Captures live under:

`thirdparty/open-sdr/openofdm/testing_inputs/conducted/`

(`*.dat` = little-endian int16 interleaved I/Q, 20 MSPS baseband.)

---

## 2. How to run (batch vs interactive)

Always `cd` into this directory so `addpath('.')` and relative paths work.

### 2.1 Batch (CI / regression) — no GUI

```bash
cd projects/ofdm-link/sim/octave

# Primary regression: expect "== 12/12 gates passed =="
flatpak run org.octave.Octave --no-gui --quiet test_loopback.m
```

`--no-gui` / `--quiet` = print to the terminal only. There is **no** live
Scope/plot window. Scripts that call `print(...)` write PNG files and exit.

### 2.2 Interactive Octave (closer to MATLAB)

```bash
cd projects/ofdm-link/sim/octave
flatpak run org.octave.Octave
```

Then at the Octave prompt:

```matlab
addpath('.');
msg = uint8('hello openwifi');
[w, info] = ofdm_tx(msg, 24);   % 20 MSPS complex baseband
plot(abs(w)); title('|w(t)|'); xlabel('sample');
[psdu, rxinfo] = ofdm_rx(w);
rxinfo.ok, char(psdu)

% Load an openofdm capture and decode (adjust path after sync-repos)
iq = load_capture('../../thirdparty/open-sdr/openofdm/testing_inputs/conducted/dot11a_12mbps_qos_data_e4_90_7e_15_2a_16_e8_de_27_90_6e_42.dat');
plot(real(iq(1:5000)));
```

Use the GUI figure windows for zoom/pan. Batch demos under
`rf-demos/waveform-lab/` remain offline PNG/WAV after the run.

### 2.3 MATLAB

Same `.m` files. `cd` to this folder and run `test_loopback` (no extension) or
`run('test_loopback.m')`.

---

## 3. Recommended run order

| Step | Command | Expect |
|---|---|---|
| 1 | `… test_loopback.m` | `== 12/12 gates passed ==` |
| 2 | `… test_mapper.m` | `MAPPER ROUNDTRIP PASS` |
| 3 | `… test_viterbi.m` | exact-decode for rates 1/2, 2/3, 3/4 |
| 4 | `… test_ofdm_tx.m` | TX gates vs `../../results/ref_*_openofdm.csv` |
| 5 | `… test_multipath.m` | multipath + timing-offset trials |
| 6 | `… test_e2e_image.m` | `RESULT: PASS … byte-identical=1`, writes `rximg.png` |
| 7 | `… test_dfe_rf.m` | `== dfe_rf_model: 6/6 gates passed ==` (v2.0 bit-accurate DFE + 54 Mbps A/B) |
| 8 | `… test_golden_11a_fcs.m` | `== 7/7 openofdm golden captures passed ==` |
| 9 | `… test_golden_all_captures.m` | `== 16/16 conducted captures passed ==` |
| 10 | `… test_robustness.m` | `== test_robustness: 10/10 gates passed ==` |
| 11 | `… test_phase_c_sync_fxp.m` | `== Phase-C Fixed-Point Sync/FFT Signoff: 21/21 gates passed ==` |
| 12 | `… plot_evidence.m` | PNGs under `../../results/mc0b_*.png` |

Full one-liner sequence (or run `../../ofdm-link sim all`):

```bash
cd projects/ofdm-link/sim/octave
OCT='flatpak run org.octave.Octave --no-gui --quiet'
for t in test_loopback test_robustness test_mapper test_viterbi test_ofdm_tx test_multipath test_e2e_image test_dfe_rf test_golden_11a_fcs test_golden_all_captures test_phase_c_sync_fxp plot_evidence; do
  echo "======== $t ========"
  $OCT ${t}.m || exit 1
done
```

---

## 4. Script catalog

### 4.1 Tests / demos (entry points)

| Script | Role | Needs |
|---|---|---|
| **`test_loopback.m`** | **Main regression (12 gates):** all rates 6–54 (incl. bytes ≥128, >127 pilot symbols, random scrambler seeds, leading noise + offset); CFO ±5/20/−15 kHz @24 Mbps; AWGN 10 dB ×10 @6 Mbps | none |
| `test_robustness.m` | Extended robustness: 16/64-QAM AWGN, 3-ray multipath, SFO+CFO, pure-noise/single-peak/truncated/reserved-bit rejection | none |
| `test_mapper.m` | Mapper ↔ demapper roundtrip for nbpsc 1/2/4/6 | none |
| `test_viterbi.m` | Convenc → Viterbi exact decode + 3% flip probe | none |
| `test_ofdm_tx.m` | TX self-checks / STF·LTF amplitude, STF/LTF power ratio & correlation vs openofdm CSV refs | `../../results/ref_stf16_openofdm.csv`, `ref_ltf_openofdm.csv` |
| `test_multipath.m` | 2-ray multipath + random timing pad @20 dB SNR | none |
| `test_e2e_image.m` | PNG (`testimg.png`) + >256-chunk buffer → `xfr_image_tx` → CFO+echo+AWGN → `xfr_image_rx` → `rximg.png` | `testimg.png` |
| `test_dfe_rf.m` | Phase B `dfe_rf` v2.0 integer reference gates (bypass, RX DC+IQ `IRR`, TX Polar CFR, Mute Ramp, 54 Mbps A/B, DC-blocker latency/truncation) | none |
| `test_golden_11a_fcs.m` | Decode + IEEE 802.11 FCS (`crc32_80211`) across all 7 `dot11a_*.dat` golden captures | openofdm conducted dir |
| `test_golden_all_captures.m` | Consolidated scan across all 16 `*.dat` conducted captures (`dot11a_*` FCS/MAC + `dot11n_*` legacy L-SIG) | openofdm conducted dir |
| `test_phase_c_sync_fxp.m` | Fixed-point RX sync/CORDIC/FFT signoff (8 rates, ±120 kHz CFO, multipath, 7/7 golden captures, RTL bit-exact hooks) | openofdm conducted dir |
| `plot_evidence.m` | Offline plots: `|w(t)|`, spectrum, 16-QAM constellation → `../../results/` | none |
| `../refdec/test_tx_external_decode.py` | External Python `refdec` decode across all 8 `ofdm_tx` rates + random seeds | flatpak Octave + python3/numpy |

> **Path note:** the golden scripts default to
> `../../../../thirdparty/open-sdr/openofdm/testing_inputs/conducted/`
> (override with `OPENOFDM_CONDUCTED_DIR`). Prefer Python `../refdec/validate_frames.py`
> (or `../../ofdm-link refdec`) for the maintained 7/7 golden gate.

There is **no** `test_regression.m` file; **`test_loopback.m` is the 12/12 gate**
referred to in project docs / `AGENTS.md`.

### 4.2 Core library (call from tests or interactively)

| File | Function |
|---|---|
| `params_80211a.m` | Rates (`nbpsc`, `crate`, `ncbps`, `ndbps`, `sigbits`), subcarrier maps |
| `ofdm_tx.m` | `[waveform, info] = ofdm_tx(payload_bytes, mbps [, seed])` — 20 MSPS complex row (random scrambler seed by default, post-scramble tail zeroing) |
| `ofdm_rx.m` | `[psdu, info] = ofdm_rx(rx)` — vectorized bounded sync (no single-peak fallback), CFO, EQ, Viterbi, descramble, SNR & EVM |
| `ofdm_rx_sync_fxp.m` | RTL-aligned fixed-point RX front-end (12-bit ADC, shift-add SC, `ofdm_cordic20` `>>>`/`<<6`/`sat12`, bit-exact `ofdm_fft_sdf` + bit-exact hooks) |
| `gen_ofdm_phy_tv.m` | Generates RTL `.mem` test vectors + `tv_manifest.txt` into `../../../../output/ofdm_phy_tv` (all 8 `ofdm_tx` rates + all 7 conducted 11a captures) |
| `dfe_rf_model.m` | Bit-accurate integer model of `fpga-platform` `dfe_rf` v2.0 (DC blocker w/ 12-bit `dc_est` & pipeline stride, Q2.14 2×2 IQ comp, Polar CFR, Burst Ramp, EWMA power) |
| `ofdm_symbol_mod.m` | One OFDM symbol (CP+FFT) from 48 data subcarriers |
| `preamble80211.m` / `preamble80211_ltf_freq.m` | STF / LTF |
| `pilot_polarity127.m` | 127-entry pilot polarity sequence |
| `scrambler80211.m` / `descramble80211.m` | x⁷+x⁴+1 |
| `convenc80211.m` / `viterbi80211.m` | Convolutional code / vectorized terminated & untruncated Viterbi |
| `interleave80211.m` / `deinterleave80211.m` | 802.11 interleaver |
| `mapper80211.m` / `demapper80211.m` | BPSK…64-QAM Gray map |
| `load_capture.m` | `iq = load_capture(path)` — openofdm `.dat` → complex double |
| `xfr_image_tx.m` / `xfr_image_rx.m` | Fragment PNG into OFDM frames / reassemble |
| `crc16_ccitt.m` / `crc32_80211.m` | Frame CRC-16 (`xfr_image`) and IEEE 802.11 FCS CRC-32 |
| `tern.m` | Tiny helper for PASS/FAIL strings in TX tests |

### 4.3 Data files in this folder

| File | Role |
|---|---|
| `testimg.png` | Input for `test_e2e_image.m` |
| `rximg.png` | Output when E2E image PASS (git may track or regenerate) |

---

## 5. API cheat sheet

```matlab
addpath('.');

% Transmit PSDU at a legal rate
payload = uint8('hello openwifi');
[w, txinfo] = ofdm_tx(payload, 24);   % mbps ∈ {6,9,12,18,24,36,48,54}

% Ideal loopback
[psdu, rxinfo] = ofdm_rx(w);
assert(rxinfo.ok && isequal(uint8(psdu), payload));

% CFO impairment (Hz), fs = 20e6
n = 0:numel(w)-1;
w_cfo = w .* exp(1i*2*pi*5000/20e6 .* n);
[psdu, rxinfo] = ofdm_rx(w_cfo);

% Image transfer helpers
img = fread(fopen('testimg.png','rb'), Inf, 'uint8=>uint8').';
[wav, meta] = xfr_image_tx(img, 12, 100);   % 12 Mbps, 100-byte chunks
[rximg, frames] = xfr_image_rx(wav);
```

`ofdm_rx` `info` typically includes `ok`, `mbps`, `nbytes`, `parity_ok`,
`cfo_total_hz`, and optionally `err`.

---

## 6. Viewing waveforms (important)

| Goal | What to do |
|---|---|
| Interactive plots like MATLAB | Open Octave **GUI** (§2.2) and `plot` / `spectrogram` yourself |
| Batch evidence PNGs | Run `plot_evidence.m` → `../../results/mc0b_*.png` |
| RF air captures + spectrograms | `../../rf-demos/waveform-lab/demo_analog_fsk.py` (matplotlib PNG/WAV, **not** Octave) |
| Time-scaled OFDM over RF | `../../rf-demos/waveform-lab/demo_ofdm_rf.py` (calls Octave generate/decode) |

`test_*.m` regression scripts intentionally stay headless: they print PASS/FAIL
lines and do not open figure windows under `--no-gui`.

### Load a waveform-lab `.cf32` in Octave

```matlab
fid = fopen('../../results/waveform-lab-2026-11-27/ook_morse-capture.cf32', 'r');
raw = fread(fid, Inf, 'float32=>single');
fclose(fid);
iq = double(raw(1:2:end)) + 1i*double(raw(2:2:end));
plot(real(iq(1:min(20000,end))));
title('cf32 capture (real part)');
```

---

## 7. Relation to other trees

| Tree | Role vs this folder |
|---|---|
| `../refdec/` | Independent Python decoder; preferred automated golden 7/7 check |
| `../../rf-demos/waveform-lab/` | RF TX/RX of arbitrary IQ; Octave used only for OFDM RF demo helpers (`ofdm_rf_*.m` live next to the Python, and `addpath` this folder) |
| `fpga-platform` | Fabric PL — not required for these simulations |

---

## 8. Troubleshooting

| Symptom | Fix |
|---|---|
| `command not found: octave` | Use `flatpak run org.octave.Octave` |
| `test_ofdm_tx` fails on G1 | Ensure `../../results/ref_stf16_openofdm.csv` and `ref_ltf_openofdm.csv` exist |
| Golden scripts “file not found” | Run `python3 scripts/sync-repos.py thirdparty/open-sdr/openofdm` |
| Integer / bit bugs after editing TX | Cast: `v = double(payload_bytes(k));` before shifts |
| Plots never appear | You used `--no-gui`; use interactive Octave or `plot_evidence.m` PNG output |
