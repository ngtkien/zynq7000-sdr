[<- Previous: Episode 8 (Video FEC, Scopes & Link Budgets)](episode-08-video-fec-scopes-and-link-budget.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | `End of Course`

# Episode 9: Applying Everything to Real `Zynq-7020 + AD9361` Development (`ofdm-link`, `fpga-platform`, `fm-radio`, `vna-sa`)

---

## 1. Why Must We Know This? (Bridging Physics to Silicon)

Theory only pays off when it explains **which knob, Verilog module, AXI register, or C daemon line** you touch on our actual hardware—**PlutoSky 7020 (`xc7z020clg400-2` + `AD9361`)**.

When developing across [`ofdm-link/`](../../README.md), [`fpga-platform/`](../../../fpga-platform/README.md), [`fm-radio/`](../../../fm-radio/README.md), and [`vna-sa/`](../../../vna-sa/README.md), every bug or design decision lands inside **4 coupled physical/digital zones**. Putting an idea in the wrong clock domain, missing a `4-bit` DAC shift, or forgetting LVDS delay skew wastes days debugging phantom RF failures.

![Figure 9.1 — Complete Zynq-7020 (xc7z020clg400-2) + AD9361 Full-Stack Engineering Architecture](assets/ep09_zynq7020_ad9361_hw_sw_map.svg)

### Reading Figure 9.1 (Zone-by-Zone System Walkthrough)
- **Zone 1 (`RF & Antennas`, Episodes 1–4):** `TX1` carries PlutoSky's onboard `PGA-102+` PA (`+15..+20 dBm` at `0 dB` atten) to a `50 Ω` coax + balun/antenna. `RX1A` and `RX2A` feed two uncorrelated antennas (`>= λ/2` or `±45°` dual-slant) through an optional masthead LNA *before* long coax. Always check antennas with `pluto_vna_sa.py --mode s11` (`VSWR < 1.5:1`) and keep `>= 20–60 dB` SMA attenuators on conducted loops (`+2.5 dBm` AD9361 max RX rating).
- **Zone 2 (`AD9361 RFIC`, Episode 5):** Zero-IF quadrature mixers convert baseband `I+jQ` directly to/from RF `fc`. Crucially, `RX1` and `RX2` share **one common `RX_LO` PLL**, guaranteeing deterministic inter-channel phase for `1x2 MRC` (`ofdm_rx_mimo`) and vector `S21`/`S11` (`vna-sa`). Samples cross into Zynq PL on **6 differential LVDS DDR pairs per direction** (`l_clk`, `ADC_INIT_DELAY=30`).
- **Zone 3 (`Zynq-7020 PL Fabric`, Episodes 5–7):** Split into **two strict clock domains** constrained by `user_slot_cdc.xdc`:
  - **`l_clk` Domain (`10..250 MHz`, tracks AD9361 rate `4 * F_s` in 2R2T LVDS):** Hosts `axi_ad9361 @ 0x79020000`, `dfe_rf` (`dfe_dc_blocker`, `dfe_iq_comp`, `dfe_tx_cfr_ramp`, `dfe_pwr_meter`), and the passive/trigger sync front-end (`ofdm_stf_sync`, `ofdm_lts_corr`, `ofdm_cordic20`, `ofdm_frame_gate`).
  - **Gray `Async FIFO` (`1024x36` BRAM) -> `FCLK0 = 100 MHz` Decoder Domain:** Hosts `ofdm_fft_sdf`, `ofdm_chan_eq` / `ofdm_mimo_chan_eq` (with Type-II PI SFO slip), `ofdm_viterbi_k7`, `CRC-32`, the `4 x 2 KiB` BRAM mailbox (`0x800..0xFFC`), and `rx_dma`/`tx_dma` (`@ 0x7C400000` / `0x7C420000` via `S_AXI_HP1`/`HP2`).
- **Zone 4 (`ARM Cortex-A9 PS7 + Host LAN`, Episode 8):** Runs either **stock vendor Linux `v0.38`** (`iiod :30431` + FPGA Manager `/lib/firmware` bitstreams) or our **custom PetaLinux 2022.2 `plutosky_7020` BSP**. Either `pluto_ofdm_rx/tx_daemon` handles zero-copy mailbox packets in C99 over GbE (`:9001/:9901`), or host Python apps (`ofdm-link`, `fm-radio`, `vna-sa`) stream raw `I/Q` over `libiio :30431`.

---

## 2. Master Application Map (Where Episodes 1–8 Live in Code & Silicon)

| Development Task on `Zynq-7020 + AD9361` | Physics / DSP Concept Applied (Episode) | Exact Repo Location / Hardware Block | Mandatory Verification Gate |
|---|---|---|---|
| Pick operating band (`433M/915M/2.495G`), coax pigtails, & weatherproofing | $\lambda$, skin depth (`1.32 um`), `PLF`, `LMR-400` loss ([Ep 1](episode-01-em-fields-and-waves.md)–[2](episode-02-transmission-lines-and-matching.md)) | Bench RF hardware (`TX1`, `RX1A`, `RX2A`), `projects/vna-sa/README.md` | Check `|S11| >= 14 dB` (`VSWR <= 1.5:1`) with `vna-sa` |
| Protect AD9361 RX inputs from `PGA-102+` TX PA saturation/damage | `+15..+20 dBm` PA vs `+2.5 dBm` RX max, VSWR crest voltage ([Ep 2](episode-02-transmission-lines-and-matching.md)) | Hardware attenuators (`20–60 dB` SMA), [`pluto_vna_sa.py`](../../../vna-sa/pluto_vna_sa.py) | Keep conducted `--tx-atten >= 20 dB` + external SMA pads |
| Choose antennas & mast heights for `1 km / 5 km / 15 km` outdoor links | $A_e = \frac{\lambda^2}{4\pi}G$, `0.6 r1` Fresnel + `4/3` Earth bulge, Two-Ray $d_c$ ([Ep 3](episode-03-antennas-radiation-and-selection.md)–[4](episode-04-propagation-fresnel-and-multipath.md)) | [`../../reports/rf-demos/long-range-video-1km.md`](../../reports/rf-demos/long-range-video-1km.md) | Inspect `LTF \|H[k]\|` & mast `d_c` before field runs |
| Place external LNA at antenna *before* coax & configure manual/slow-attack AGC | Friis Cascaded NF + `12-bit` ADC `-15 dBFS` target headroom ([Ep 5](episode-05-ad9361-zero-if-and-rf-frontend.md)) | `AD9361` SPI0 (`EMIO R17/V18/P16/V17`), [`pluto-rf-ctl`](../../../fpga-platform/linux-bsp/plutosky_7020/recipes-apps/plutosky-sdr-ctl/files/pluto-rf-ctl) | Confirm `clip_pct0 == 0` in `C1` & `rx0_dbfs ~ -15 dBFS` |
| Cancel Zero-IF DC spike & conjugate `I/Q` mirror ghosts | DC offset blocker + `Q2.14` `2x2` `IRR` matrix ([Ep 5](episode-05-ad9361-zero-if-and-rf-frontend.md)) | [`dfe_dc_blocker.v`](../../../fpga-platform/rtl/user_slot/dfe_dc_blocker.v), [`dfe_iq_comp.v`](../../../fpga-platform/rtl/user_slot/dfe_iq_comp.v), [`calibrate-rx-iq.py`](../../../fpga-platform/tests/hw/calibrate-rx-iq.py) | `tc-hw-dfe-dsp.py` (`IRR >= +80 dB`) |
| Keep external PA linear on high-PAPR OFDM without distorting QAM phase | Polar CORDIC peak magnitude limiting (`0x00004800`, [Ep 5](episode-05-ad9361-zero-if-and-rf-frontend.md)) | [`dfe_tx_cfr_ramp.v`](../../../fpga-platform/rtl/user_slot/dfe_tx_cfr_ramp.v) | `TC-SIM-01..08` (`8/8`) + `Hann RF Spectrum` shoulder check |
| Select `2.5` vs `5` vs `20 MSPS` AD9361 sample clock for range vs throughput | Noise BW (`+9 dB` @ `2.5M`) & `16`-CP echo guard (`1.92 km`, [Ep 6](episode-06-ofdm-phy-sync-cfo-and-sfo.md)) | [`ofdm_long_range_video.py`](../../rf-demos/ofdm-ota/ofdm_long_range_video.py), `sampling_frequency` sysfs | Verify `l_clk = 4 * F_s` (`<= 250 MHz` timing closure) |
| Lock packet start & derotate `±20 ppm` XO CFO (`100 kHz`) on `xc7z020` | `STF` lag-16 coarse + `LTF` twin-64 exact gate + CORDIC ([Ep 6](episode-06-ofdm-phy-sync-cfo-and-sfo.md)) | [`ofdm_stf_sync.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_stf_sync.v), [`ofdm_lts_corr.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_lts_corr.v), [`ofdm_frame_gate.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_frame_gate.v) | `./ofdm-link sim` (`12/12`), `run-sim-ofdm.sh` (`20/20`) |
| Maintain lock across long bursts under `±40..±100 ppm` ADC clock drift | `±7, ±21` pilot CPE + Type-II PI SFO slope + `16±1` CP slip ([Ep 6](episode-06-ofdm-phy-sync-cfo-and-sfo.md)) | [`ofdm_chan_eq.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_chan_eq.v), CSR `0x88 OFDM_SFO_STATUS` | Stage-4 OTA SFO A/B test (`93..100%` FCS OK) |
| Build autonomous TX OFDM frames in fabric without host DMA | On-FPGA scrambler, `K=7` encoder, interleaver, `64-IFFT` ([Ep 6](episode-06-ofdm-phy-sync-cfo-and-sfo.md)) | [`ofdm_tx_modulator.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_tx_modulator.v), [`user_slot_ofdm_trx_siso.v`](../../../fpga-platform/rtl/ofdm_phy/user_slot_ofdm_trx_siso.v) | `180/180` loopback (`6..72 Mbps` incl. `256-QAM`) |
| Eliminate deep Rayleigh fades & asymmetric `.200` `RX2A` noise penalty | Coherent `1x2 MRC` + `rx1_gain_db` noise-floor whitening ([Ep 7](episode-07-mimo-diversity-mrc-and-alamouti.md)) | [`ofdm_mimo_chan_eq.v`](../../../fpga-platform/rtl/ofdm_mimo/ofdm_mimo_chan_eq.v), [`user_slot_ofdm_mimo.v`](../../../fpga-platform/rtl/ofdm_mimo/user_slot_ofdm_mimo.v) | `ofdm_rx_mimo` `55 dB` fade test (`+24 dB` MRC gain) |
| Move decoded packets & TX payloads across `l_clk <-> FCLK0 (100M)` safely | Gray-coded BRAM async FIFO + `0x800..0xFFC` 4-slot mailbox | [`ofdm_async_fifo.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_async_fifo.v), [`pluto_ofdm_rx_daemon.c`](../../rf-demos/standalone-node/pluto_ofdm_rx_daemon.c) | Vivado `WNS +0.013..+0.047 ns`, `4/4` Gray bus-skew met |
| Stream `720p H.265` over simplex RF tolerating `33%` packet drops | Inner `K=7` Viterbi + outer Cauchy `GF(256)` `(K=6, M=3)` ([Ep 8](episode-08-video-fec-scopes-and-link-budget.md)) | [`ofdm_viterbi_k7.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_viterbi_k7.v), [`ofdm_phy_host.py`](../../rf-demos/ofdm-ota/ofdm_phy_host.py) | `ofdm_ota` unit tests (`28/28`) |
| Isolate carrier away from Zero-IF DC spike in narrowband FM & VNA | `+250 kHz` / `+650 kHz` Low-IF tuning (`f_LO = f_target - off`, [Ep 5](episode-05-ad9361-zero-if-and-rf-frontend.md)) | [`fm_radio_common.py`](../../../fm-radio/fm_radio_common.py), [`pluto_vna_sa.py`](../../../vna-sa/pluto_vna_sa.py) | `make -C projects/fm-radio test` (`14/14`) & `vna-sa` (`5/5`) |

---

## 3. Four Hard-Won `Zynq-7020 + AD9361` Silicon Traps

Every developer modifying [`projects/fpga-platform/`](../../../fpga-platform/README.md) or adding new waveforms on PlutoSky **must** respect these four verified hardware truths (`docs/block-design.md`):

> [!CAUTION]
> **Trap 1 — RX `12-bit` Right-Aligned vs TX `[15:4]` Left-Aligned (`24 dB` Power Loss):**
> ADI's `axi_ad9361` delivers **RX ADC samples sign-extended in `[11:0]` (`±2047`)**, *but* sends **TX DAC samples from `[15:4]` (`±32767` scale)**! If your TX modulator outputs `±2047` unshifted into `dma_data[15:0]`, the AD9361 DAC only sees `±127` (**`-24.1 dB` quiet RF output!**). Conversely, reading `dma_data[15:4]` on RX overflows immediately.

> [!WARNING]
> **Trap 2 — `ch0` vs `ch1` Pipeline Latency Skew & Fabric TX Interpolator Lockup:**
> In `bypass`, `dfe_rf`, and `ofdm_phy`, only `ch0` (`i0/q0`) enters `user_slot_0` (`7 l_clk` RX / `17 l_clk` TX delay), whereas `ch1` wires straight through `cpack`/`tx_upack`—creating a `7`-cycle skew in `dfe_rf` (which `ofdm_phy` avoids by tying `cpack/enable_2..3 = GND`, and **`ofdm_rx_mimo` solves by instantiating matched dual DFE pipelines on both `ch0` and `ch1`**). Also **never engage ADI's fabric `tx_fir_interpolator` ÷8 on this board**—upstream `OR` valid wiring drains `tx_upack` `8x` too fast and mutes TX DMA! Use AD9361 on-chip digital FIRs instead.

> [!IMPORTANT]
> **Trap 3 — Standalone PL TX Requires `DAC_DDS_SEL = 2` (`0x79024418 / 0x79024458`):**
> In `ofdm_trx_siso` (`0x00050002`), switching TX away from `libiio` DMA (`tx_upack`) onto the FPGA mailbox modulator (`ofdm_tx_modulator`) will emit **zero RF carrier power** unless you write `DAC_DDS_SEL = 2` (DMA/PL mux select) to AD9361 DAC channels at **`0x79024418 = 2`** (`I`) and **`0x79024458 = 2`** (`Q`).

> [!NOTE]
> **Trap 4 — `xc7z020clg400-2` Hardware Identity & Volatile `/lib/firmware` PL Reloads:**
> Our bench PlutoSky units are **R1 (`xc7z020clg400-2`)**, *not* `plutosky_r2` (`clg484`)—so upstream openwifi `plutosky_r2` FIT images fail AD9361 probe (`clg400-vs-clg484-rootcause.md`). Instead, custom PL bitstreams build cleanly via [`projects/fpga-platform/scripts/build.sh`](../../../fpga-platform/scripts/build.sh) and load at runtime onto vendor `v0.38` via FPGA Manager (`/lib/firmware` lives in RAM—re-copy `.bit.bin` after every board reboot, or pack permanently into SD `BOOT.bin` via `package-boot.sh`!).

---

## 4. How All 4 Projects Share One `Zynq-7020 + AD9361` Platform

| Project | FPGA PL Profile (`0x43C00000`) | AD9361 Rate & Mode | Where DSP Runs | Role of Cortex-A9 PS7 |
|---|---|---|---|---|
| **`ofdm-link` (`ofdm-ota` / `1 km` LR)** | `ofdm_trx_siso` (`0x00050002`) on TX, `ofdm_rx_mimo` (`0x00050103`) on RX | `2.5 / 5 / 20 MSPS`, 2R2T Zero-IF | **PL fabric** (Sync, FFT, MRC, SFO, Viterbi) + Host (`GF(256)`, `H.265`) | C99 mailbox daemons (`pluto_ofdm_rx/tx_daemon`) over UDP/TCP + `iiod` passive tap |
| **`ofdm-link` (`qpsk-*` / `waveform-lab`)** | `bypass` or `dfe_rf` v2.1 (`CTRL=0x83`) | `2.048–4.096 MSPS`, 1R1T Zero-IF | Host (`GNU Radio` / Python) | Pure `iiod` `:30431` GbE DMA transport |
| **`fm-radio` (`TX` / `RX`)** | Stock `v0.38` or custom PL with `--ensure-pl-bypass` (`CTRL=0x83`) | `2.4 MSPS`, `+250 kHz` Low-IF | Host Python/SciPy (`Wave Lock`, `AFC`, `STFT NR`) | `iiod` `:30431` GbE DMA (`cf-ad9361-lpc` / `dds`) |
| **`vna-sa` (`sa`, `s21`, `s11`)** | Stock `v0.38` or `--ensure-pl-bypass` | `2.4 MSPS`, **2R2T shared `RX_LO`** + TX NCO `-250 kHz` | Host Python/NumPy (Hann FFT, `RX2/RX1`, SOL Möbius cal) | Phase-coherent dual-ADC `iiod` transport |

---

## 5. Hands-On Developer Lab (Copy-Paste & Verify Real Zynq-7020 Parameters)

Run this offline Python tool to inspect **our exact `Zynq-7020` LVDS clock domains (`l_clk` vs `100 MHz` `FCLK0`)**, decode reset `VERSION` / `CTRL` / `OFDM_CTRL` register bitfields from [`ofdm-phy-slot.md`](../../../fpga-platform/docs/ofdm-phy-slot.md), and verify `12-bit RX` vs `[15:4] TX` DAC bit scaling:

```bash
python3 - <<'PY'
# 1. Verify l_clk (2R2T LVDS DDR = 4 * Fs) vs 100 MHz FCLK0 decoder timing budget
fclk0_mhz = 100.0
print("=== 1. AD9361 l_clk vs 100 MHz Decoder Cycle Budget ===")
for fs_msps in (2.5, 5.0, 20.0):
    l_clk_mhz = 4.0 * fs_msps
    t_sym_us = 80.0 / fs_msps  # 64 FFT + 16 CP samples
    fclk0_cycles_per_sym = fclk0_mhz * t_sym_us
    assert l_clk_mhz <= 250.0, f"Exceeded 250 MHz timing closure at {fs_msps} MSPS!"
    print(f"Fs={fs_msps:4.1f} MSPS -> l_clk={l_clk_mhz:5.1f} MHz (<=250 MHz OK) | T_sym={t_sym_us:5.1f} us -> {fclk0_cycles_per_sym:6.0f} FCLK0 clocks/symbol!")

# 2. Decode VERSION (0x43C00004 = 0x00_MM_mm_TT) across fpga-platform profiles
print("\n=== 2. User Slot VERSION Register Map (0x43C00004) ===")
for name, ver in [
    ('dfe_rf v2.1',        0x00020101),
    ('ofdm_phy v4.2',      0x00040202),
    ('ofdm_trx_siso v5.0', 0x00050002),
    ('ofdm_rx_mimo v5.1',  0x00050103),
]:
    maj, minor, fam = (ver >> 16) & 0xFF, (ver >> 8) & 0xFF, ver & 0xFF
    print(f"{name:20s} -> 0x{ver:08X} | v{maj}.{minor} | family=0x{fam:02X}")

# 3. Demonstrate the 24.1 dB TX [15:4] Trap
rx_max = 2047
dac_fullscale_i16 = rx_max << 4  # 32752 (top 12 bits [15:4])
wrong_unshifted_dac_code = rx_max >> 4  # what AD9361 sees if user passes 2047 unshifted!
loss_db = 20.0 * __import__('math').log10(rx_max / wrong_unshifted_dac_code)
print(f"\n=== 3. AD9361 TX [15:4] Trap ===")
print(f"Properly shifted <<4: dac_i16={dac_fullscale_i16} -> 12b DAC sees {dac_fullscale_i16 >> 4} (Full Scale)")
print(f"Unshifted 2047 bug  : dac_i16={rx_max}  -> 12b DAC sees {wrong_unshifted_dac_code:4d} ({-loss_db:.1f} dB QUIET!)")
PY
```

---

## 6. Developer Exercises & Worked Step-by-Step Solutions

### Exercise 9.1 — Checking `100 MHz` Decoder Margin & `ofdm_async_fifo` Depth (`20` vs `5` vs `2.5 MSPS`)
Our `ofdm_rx_decoder` runs in `FCLK0 = 100 MHz` and needs roughly `~220` clock cycles per `80`-sample symbol (`CP strip + 64-FFT + EQ + Demap + Viterbi` pipelined streaming latency + margin).
1. At `F_s = 20.0 MSPS` (`T_sym = 4.0 us`), how many `100 MHz` clock cycles exist per incoming symbol, and is `400 > 220` enough? What happens at `5.0 MSPS`?
2. Why does [`ofdm_frame_gate.v`](../../../fpga-platform/rtl/ofdm_phy/ofdm_frame_gate.v) still need a **`1024`-deep BRAM buffer + `1024x36` `ofdm_async_fifo`** when writing `l_clk` (`80 MHz` at `20 MSPS`) into `FCLK0` (`100 MHz`)?

<details>
<summary>Show Step-by-Step Solution</summary>

1. At `20.0 MSPS`: `T_sym = 80 / 20e6 = 4.0 us`, so `100 MHz * 4.0 us = 400` clock cycles/symbol (`400 > 220` — safe!). At `5.0 MSPS`: `T_sym = 16.0 us -> 1,600` cycles/symbol (`7.3x` headroom!). Notice this is why `ofdm_rx_decoder` was safely split onto a relaxed `100 MHz` clock while the always-live `STF/LTF/CORDIC` front end closed timing all the way up to `250 MHz` (`l_clk`)!
2. Even though `100 MHz > 80 MHz`, `ofdm_lts_corr` triggers `frame_trig_pulse` **24+ clocks *after* the first `T1` sample already passed into the wire**! The `1024`-deep lookback BRAM ring inside `ofdm_frame_gate` rewinds cleanly back to exact `T1[0]` and bursts those buffered samples at full `l_clk` speed into `ofdm_async_fifo`, which safely synchronizes pointers across unrelated asynchronous clock edges (`user_slot_cdc.xdc` Gray-code bus skew constraint).

</details>

### Exercise 9.2 — Debugging Two Common TX Hardwarebring-Up Symptoms
You write a new standalone packet TX testbench on `.201` (`ofdm_trx_siso` `0x00050002`):
- **Symptom A:** Over `libiio` (`cf-ad9361-dds-core-lpc`), transmitting unit-RMS sine samples scaled to `[-2047, +2047]` produces RF power `24 dB` weaker than expected (`-34 dBm` instead of `-10 dBm`).
- **Symptom B:** Switching to standalone PL mailbox TX (`0x800..0xFFC` write + `0x90` trigger) produces **zero** RF output even though the PL status counter increments!
Identify both root causes immediately.

<details>
<summary>Show Step-by-Step Solution</summary>

- **Symptom A Root Cause:** `axi_ad9361` TX takes **top 12 bits `[15:4]`**, not bottom `[11:0]`! Sending `±2047` only drives bits `[11:0]`, so `[15:4]` sees `±127` (`20 * log10(127 / 2047) = -24.1 dB`!). Fix: shift TX samples left by 4 (`scale = 32767`).
- **Symptom B Root Cause:** AD9361's TX mux (`DAC_DDS_SEL`) is still set to `DMA` (or `DDS`), ignoring the user-slot PL TX bus! Fix: write **`DAC_DDS_SEL = 2`** to `0x79024418 = 2` (`TX I`) and `0x79024458 = 2` (`TX Q`), then re-trigger the PL modulator!

</details>

### Exercise 9.3 — Follow the Repo Verification Ladder for a New RTL DSP Module
Before flashing a brand-new Verilog block inside `projects/fpga-platform/rtl/` onto PlutoSky 7020 and declaring RF performance improved, list the mandatory **4-tier verification ladder** defined in `AGENTS.md` and [`simulation-before-fpga-evaluation.md`](../../../../docs/ofdm-link/simulation-before-fpga-evaluation.md).

<details>
<summary>Show Step-by-Step Solution</summary>

1. **Tier 1 — Floating & Fixed-Point Reference (`Octave` + Python `refdec`):** `./projects/ofdm-link/ofdm-link sim all && ./projects/ofdm-link/ofdm-link refdec` (`12/12` loopback gates + `7/7` openofdm captures). *Never rely only on loopback* (our `K=7` tap-reversal bug passed `12/12` loopback!).
2. **Tier 2 — Bit-Accurate Cycle RTL Simulation (`xsim`):** `projects/fpga-platform/tests/sim/run-sim.sh` (`8/8` `dfe_rf`) & `run-sim-ofdm.sh` (`20/20` `ofdm_phy`) matching generated fixed-point test vectors (`gen_ofdm_phy_tv.m`).
3. **Tier 3 — Vivado `2026.1` Timing Signoff (`xc7z020clg400-2`):** Build via `projects/fpga-platform/scripts/build.sh` and require positive `WNS > 0`, `WHS > 0`, `TNS = 0`, `no_clock = 0`, and all Gray CDC bus-skew constraints met up to `250 MHz`.
4. **Tier 4 — Live Bench Hardware Regression (`tc-hw-*`):** Load onto PlutoSky via `load-bypass-fpga.sh`, run `tc-hw-dfe-dsp.py` / `tc-hw-ofdm-phy.py` / `tc-hw-07`, and keep factory QSPI untouched (`SD` backups preserved in `results/plutosky-factory-backup/`).

</details>

---

[<- Previous: Episode 8 (Video FEC, Scopes & Link Budgets)](episode-08-video-fec-scopes-and-link-budget.md) | [Course Hub](../em-to-antenna-and-ofdm-datapath.md) | `End of Course`
