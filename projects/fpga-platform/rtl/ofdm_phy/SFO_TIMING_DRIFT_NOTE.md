# Phase C3 Implementation & Closure: Residual SFO and Sample-Timing-Drift Tracking (`ofdm_phy` v4.2)

## 1. Problem Statement & Magnitude on AD9363 / PlutoSky

`ofdm_phy` v4.1 (`0x00040102`) in `ofdm_chan_eq.v` estimates and removes the **Common Phase Error (CPE)** per OFDM symbol using the 4 pilot subcarriers ($k \in \{-21, -7, +7, +21\}$), tracking residual Carrier Frequency Offset (CFO). However, uncalibrated AD9363 40 MHz reference oscillators on independent TX/RX PlutoSky boards introduce a **Sampling Frequency Offset (SFO)** $\delta = (f_{s,\text{rx}} - f_{s,\text{tx}}) / f_{s,\text{tx}}$ (typically $\pm 2\text{--}20\text{ ppm}$, worst-case $\pm 40\text{ ppm}$).

Over symbol index $n \ge 0$ (each symbol $T_{\text{sym}} = 80$ samples = $4\,\mu\text{s}$ at $20\text{ Msps}$):

1. **Frequency-domain linear phase tilt across subcarriers** $k \in [-26, +26]$:
   $$\Delta\phi_n(k) = -2\pi \frac{k}{64} \cdot \tau_n, \qquad \tau_n \approx 80 \cdot n \cdot \delta\ \text{samples}$$
   - For $\delta = 20\text{ ppm}$ and a 1500-byte 54 Mbps packet ($n \approx 57$ symbols, $4560$ samples), $\tau_n \approx 0.091$ samples, shifting edge subcarriers ($|k|=26$) by $\pm 13.3^\circ$ and degrading 64-QAM EVM.
   - For a long 1500-byte 6 Mbps packet ($n \approx 505$ symbols, $40{,}400$ samples) at $\delta = 20\text{ ppm}$, $\tau_n \approx 0.81$ samples ($\pm 118^\circ$ edge rotation + CP boundary drift).
2. **Time-domain symbol-boundary slip**: once $|\tau_n| > 0.5$ samples, fixed 80-sample windowing drifts across cyclic-prefix / ISI boundaries unless integer $\pm 1$-sample CP slips occur.

---

## 2. RTL Architecture: 100% `100 MHz s_axi_aclk`, Zero `250 MHz rx_clk` Impact

Correction to the v4.1 draft note: `ofdm_frame_gate.v` (`250 MHz rx_clk`, currently `WNS +0.011 ns`) **does not slice 80-sample OFDM symbols**. In `ST_DRAIN` (`ofdm_frame_gate.v:531-548`), it streams a contiguous raw sample burst (`DEC_MAX_SAMPLES`) into `u_rx_to_dec_fifo`. All 64-sample LTF and 80-sample (`16` CP + `64` FFT) symbol slicing (`rx_smp_in_sym == 0..79`) happens inside `ofdm_rx_decoder.v:761-798` on **`100 MHz s_axi_aclk`**.

Consequently, **both** fine phase-slope derotation and coarse $\pm 1$-sample CP boundary slipping stay **100% inside `100 MHz s_axi_aclk`** (`ofdm_chan_eq.v` $\leftrightarrow$ `ofdm_rx_decoder.v`), with **zero logic added to `250 MHz rx_clk`** and **zero new CDC paths** in `ofdm_phy_cdc.xdc`.

*(Guard check: verify `DEC_MAX_SAMPLES` in `ofdm_frame_gate.v` leaves $\ge 4$ samples of headroom for max-length `2044 B` 6 Mbps bursts when RX samples fast and drops samples in the CP.)*

### 2.1 Equal-Spacing Pilot Slope Estimator (`ofdm_chan_eq.v`, 100 MHz)
`ofdm_fft_sdf` outputs bins in natural order `0..63`, so the 4 pilots arrive in order `bin 7` ($+7$) $\to$ `bin 21` ($+21$) $\to$ `bin 43` ($-21$) $\to$ `bin 57` ($-7$).
1. Latch the 4 polarity-stripped, channel-matched pilot phasors $Z_{+7}, Z_{+21}, Z_{-21}, Z_{-7}$ as they pass Stage `p_v_s2`.
2. Notice the 4 IEEE 802.11a pilots $\{-21, -7, +7, +21\}$ are **equally spaced by $\Delta k = 14$ subcarriers**:
   $$S_n = Z_{n,-7} Z_{n,-21}^* + Z_{n,+7} Z_{n,-7}^* + Z_{n,+21} Z_{n,+7}^*$$
   Compute $S_n$ using **1 time-multiplexed complex multiplier** over 3 cycles right after `bin 57` arrives (well before `bin 63`).
3. Reuse a single inline 2-pass 14-step iterative vectoring FSM inside `ofdm_chan_eq.v` (zero extra `ofdm_cordic20` vectoring instances): feed $C_n = \sum_p Z_{n,p}$ in Pass 0 to compute $\hat{\phi}_{\text{cpe},n}$, then feed $S_n$ in Pass 1 to compute $\arg(S_n) = 14 \cdot \Delta\theta_n$ (wrap-free up to $|\tau_n| < 64/28 = 2.28$ samples).

### 2.2 Type-II ($\alpha$-$\beta$) Phase-Slope Loop Filter (`ofdm_chan_eq.v`, 100 MHz)
Raw per-symbol $\Delta\theta_{\text{meas},n} = (\text{vec\_angle} \times 18725) \ggg 18 \approx \arg(S_n)/14$ (BAM20) is noisy on 4 pilots at low SNR.
- Track per-bin phase tilt $\hat{\theta}_n$ (BAM20) and per-symbol drift rate $\hat{\omega}_n$ (Q20.6 fractional BAM20) using a shift-only Type-II ($\alpha$-$\beta$) loop:
  - Innovation: $e_n = \Delta\theta_{\text{meas},n} - \hat{\theta}_{n|n-1}$
  - Update: $\hat{\theta}_n = \hat{\theta}_{n|n-1} + (e_n \ggg 2)$ ($\alpha = 2^{-2}$), $\quad \hat{\omega}_n = \hat{\omega}_{n-1} + (\{e_n, 6'\text{b}0\} \ggg 5)$ ($\beta = 2^{-5}$)
  - Predict: $\hat{\theta}_{n+1|n} = \hat{\theta}_n + (\hat{\omega}_n \ggg 6)$
- Gate/bypass update on L-SIG ($n = 0$, where $|\tau_0| < 0.003$ samples even at 40 ppm) and initialize $\hat{\theta}_0 = 0, \hat{\omega}_0 = 0$ on `pkt_start` (with optional coarse-CFO XO prior seed later). This reduces pilot slope noise variance by ~9 dB (preventing regression on 6 Mbps @ 10 dB SNR) while tracking constant SFO with zero steady-state ramp lag.

### 2.3 Per-Subcarrier Incremental Phasor Rotation (`ofdm_chan_eq.v`, 100 MHz)
Reuse the existing 14-cycle iterative `(cos, sin)` CORDIC engine (`cs_active`, 800 cycles/symbol available vs 28 needed):
1. Pass 1 (14 cycles): compute initial $(\cos_0, \sin_0)$ for subcarrier $k = -26$ at angle $-\hat{\phi}_{\text{cpe},n} + 26\hat{\theta}_n$.
2. Pass 2 (14 cycles, parallel or sequential): compute unit step $(\cos_1, \sin_1)$ for $-\hat{\theta}_n$ and double step $(\cos_2, \sin_2)$ for $-2\hat{\theta}_n$ (since $|\hat{\theta}_n| \ll \pi/32$, even a 2-term Taylor step or second 14-cycle CORDIC pass fits easily in `< 35` cycles).
3. While streaming `stream_sc = 0..47`, multiply $(\cos_k, \sin_k)$ incrementally by $(\cos_1, \sin_1)$ on contiguous bins and $(\cos_2, \sin_2)$ across the 4 pilot holes $\{-21, -7, +7, +21\}$ and DC (`-1 -> +1`). Feed directly into existing Stage `S2` complex rotator; **`S3..S7`, `ofdm_demap_deint`, and `ofdm_viterbi_k7` remain unchanged**.

### 2.4 Exact BAM20 Integer CP Sample Slip (`ofdm_rx_decoder.v` $\leftrightarrow$ `ofdm_chan_eq.v`, 100 MHz)
In BAM20 ($2\pi \equiv 2^{20}$), shifting the 64-point FFT window by $\pm 1$ sample shifts subcarrier $k$'s phase slope by **exact integer** $\pm 2^{20} / 64 = \pm 16{,}384$ (`20'sd16384`) per bin with zero quantization error.
- When predicted slope $|\hat{\theta}_{n+1|n}| > 20'\text{sd}8192$ ($|\hat{\tau}| > 0.5$ samples), `ofdm_chan_eq` asserts a signed `sfo_slip_cmd` (`+1` drop 1 CP sample if RX is fast, `-1` repeat 1 CP sample if RX is slow) to `ofdm_rx_decoder.v`.
- `ofdm_rx_decoder.v` adjusts `rx_smp_in_sym` terminal count (`78` or `80` instead of `79`, yielding a `15`- or `17`-sample CP cleanly inside the `16`-sample cyclic prefix) and tags the slipped symbol in a 4-deep `y_wr_bank`-aligned tag FIFO so `ofdm_chan_eq` adds $\mp 20'\text{sd}16384$ to $\hat{\theta}$ when that exact symbol streams out of `y_ram`.

### 2.5 CSR & Telemetry (`ofdm_phy_csr.v`, `VERSION = 0x00040202`)
- `OFDM_CTRL[11]` (`sfo_track_en`, reset default `1` -> `OFDM_CTRL = 0x00000901`): enable/bypass switch for Stage S5 A/B testing (`0` = v4.1 CPE-only, `1` = Phase C3 CPE+SFO+CP-slip).
- `0x88 OFDM_SFO_STATUS` (RO, `{total_sfo_slips_r[31:24], last_pkt_net_slips_r[23:16], last_pkt_omega_q26_r[15:0]}`): unsigned 8-bit cumulative CP slip counter `[31:24]`, signed 8-bit last-packet net slips `[23:16]`, and signed 16-bit Q20.6 BAM20/sym drift rate `[15:0]` (clamped to `[-24576, +24576]`; host `ppm_est = omega_q26 / 83.88608`).

---

## 3. Measured Vivado 2026.1 Closure & Resource Delta (`plutosky_7020 / ofdm_phy`, `0x00040202`)

Because `sfo_track` sits 100% in `100 MHz s_axi_aclk`, closing `250 MHz rx_clk` across the full chip (`u_coarse_cordic`/`u_fine_cordic` + TX telemetry) also moved `ofdm_cordic20` vectoring to a 2-subcycle iterative mode (`VEC_ITERATIVE=1`, 30 `clk` cycles), inline-iterated CPE vectoring, and split reset fanout + TX peak telemetry registers (`fpga_platform_design.tcl`: `ExploreWithRemap` / `Explore` / `AggressiveExplore`):

| Metric | Measured Result (`2026-12-05`) | Notes |
| :--- | :--- | :--- |
| `rx_clk` (250 MHz) / `clk_fpga_0` (100 MHz) | **WNS `+0.016 ns`** / **`+0.186 ns`**, **TNS `0.000 ns`** | `WHS +0.015 ns` / `+0.039 ns`, `THS/TPWS = 0.000 ns`, `no_clock=0`, `unconstrained=0` |
| `clk_fpga_1` (200 MHz) / Inter-clock | **`+3.700 ns`** / `+1.948 ns` (`rx->axi`), `+0.573 ns` (`axi->rx`) | All user timing constraints met (`WPWS +0.264 ns`) |
| CDC & Gray Bus Skew | **4/4 Gray met (`0.817..1.025 ns <= 4.000 ns`)**, `0` `impl_1` XDC warnings | `fpga_platform_cdc.rpt`: `No ASYNC_REG = 0` (`user_slot_cdc.xdc` + `ofdm_phy_cdc.xdc` intact) |
| Whole-chip utilization (`resource_utilization.csv`) | `39,089` LUT (`73.48%`), `53,318` FF (`50.11%`), `10` BRAM (`7.14%`), `149` DSP (`67.73%`) | `system_user_slot_0_0` synth: `26,804` LUT (`50.38%`), `31,208` FF (`29.33%`), `8` BRAM, `77` DSP |

---

## 4. Implementation & Verification Status

| Stage | Scope | Measured Result / Acceptance Gate |
| :--- | :--- | :--- |
| **Stage 1: Models & TVs (S1)** | Fractional polyphase SFO helper (`ofdm_channel_sfo.m`), Type-II $\alpha$-$\beta$ + CP-slip tracker in `ofdm_rx.m`, `ofdm_rx_sync_fxp.m`, and `ofdm_codec_c.c`; `stim_sfo_*.mem` in `gen_ofdm_phy_tv.m` (`21`-entry `tv_manifest.txt`). | **PASS** — `ofdm-link sim` `12/12`, `test_phase_c_sync_fxp` `25/25`, `test_robustness` `14/14`, `ofdm-link refdec` `7/7`, `test_tx_external_decode` `8/8`, `test_ofdm_ota` `16/16`. |
| **Stage 2: RTL & `xsim` (S3-Sim)** | SFO estimator, Type-II loop, incremental rotator, CP-slip handshake, `0x00040202` + `0x88 OFDM_SFO_STATUS` in `ofdm_chan_eq.v`, `ofdm_rx_decoder.v`, `ofdm_phy_csr.v`; `TC-OFDM-SIM-18` ($\pm 50\text{ ppm}$ 1500 B `54M`), `SIM-19` ($\pm 150\text{ ppm}$ 800 B `6M` multi-slip), `SIM-20` (`sfo_track_en=0` FAIL vs `1` PASS). | **PASS** — `run-sim-ofdm.sh` `20/20` + `21`-vector `tv_manifest.txt` + Python `refdec` `fcs_ok=True`; `run-sim.sh` `8/8`. |
| **Stage 3: Vivado 2026.1 Closure (S3-HW)** | Full `build.sh plutosky_7020 ofdm_phy`, `tc-hw-07-csr-selftest.sh`, `tc-hw-ofdm-phy.py`, `iio_burst_link.py`, v4.2 docs. | **PASS (offline)** — `WNS +0.016 ns` (`250 MHz`), `+0.186 ns` (`100 MHz`), `TNS/THS/TPWS = 0.000 ns`, `4/4` bus-skew met, `0` `impl_1` XDC warnings, `system_top.bit.bin` (`2,534,880 B`). |
| **Stage 4: 2-Board PlutoSky OTA A/B (S5/S6)** | Load `ofdm_phy` v4.2 on `.200`/`.201`, run `tc-hw-07`/`tc-hw-ofdm-phy.py` + 1500 B OTA A/B sweeps with `sfo_track_en=0` vs `1`, log `sfo_omega_q26` & `sfo_total_slips`. | **PENDING** — deferred to live hardware bring-up session on `.200`/`.201`. |
