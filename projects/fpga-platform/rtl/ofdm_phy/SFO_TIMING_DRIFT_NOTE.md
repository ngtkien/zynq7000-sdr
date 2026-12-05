# Phase C3 Plan: Residual SFO and Sample-Timing-Drift Tracking (`ofdm_phy` v4.2)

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
3. Time-share the existing pipelined `u_cpe_cordic` (`ofdm_cordic20`, vectoring mode): feed $C_n = \sum_p Z_{n,p}$ on `p63_v_d3` and $S_n$ on `p63_v_d4`, receiving CPE angle $\hat{\phi}_{\text{cpe},n}$ and slope angle $\arg(S_n) = 14 \cdot \Delta\theta_n$ on consecutive cycles (0 extra vectoring CORDIC instances; wrap-free up to $|\tau_n| < 64/28 = 2.28$ samples).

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
- `OFDM_CTRL[sfo_track_en]`: enable/bypass switch for clean Stage S5 A/B testing (`0` = v4.1 CPE-only, `1` = Phase C3 CPE+SFO+CP-slip).
- `OFDM_STATUS` / telemetry registers: `sfo_slip_cnt` (signed/unsigned slip counter) and `sfo_omega_est` (signed drift estimate in Q20.6 BAM20/sym, convertible on host to ppm).

---

## 3. Resource & Timing Estimate

| Block | Clock Domain | Estimated Delta | Timing Risk |
| :--- | :--- | :--- | :--- |
| Pilot latch + $S_n$ CMUL + Type-II $\alpha$-$\beta$ | `100 MHz` (`s_axi_aclk`) | ~260 LUTs, 2 DSP48E1 | Low (`10 ns` period) |
| Dual-pass `(cos, sin)` + incremental step | `100 MHz` (`s_axi_aclk`) | ~220 LUTs, 2 DSP48E1 | Low (`10 ns` period) |
| CP slip counter + bank tag (`ofdm_rx_decoder`) | `100 MHz` (`s_axi_aclk`) | ~40 LUTs, 0 DSP | Low (`10 ns` period) |
| `ofdm_frame_gate` / `ofdm_phy_cdc.xdc` | `250 MHz` (`rx_clk`) | **0 LUTs, 0 CDC paths** | None (`rx_clk` untouched) |

---

## 4. Phased Implementation & Verification Plan

| Stage | Scope | Pass / Acceptance Gate |
| :--- | :--- | :--- |
| **Stage 1: Models & TVs (S1)** | Add fractional polyphase SFO + coupled CFO channel helper in `projects/ofdm-link/sim/octave/`; implement Type-II $\alpha$-$\beta$ + CP-slip tracker in `ofdm_rx.m`, `ofdm_rx_sync_fxp.m`, and `ofdm_codec_c.c`; add `stim_sfo_*.mem` vectors in `gen_ofdm_phy_tv.m`. | `ofdm-link sim` `12/12`, `test_robustness` PASS, `test_tx_external_decode` `8/8`, `test_ofdm_ota` `15/15`; **0 dB** regression at `6 Mbps @ 10 dB SNR`; **0% PER** on 1500 B frames (`6..54 Mbps`) at $\pm 100\text{ ppm}$ SFO. |
| **Stage 2: RTL & `xsim` (S3-Sim)** | Implement SFO estimator, loop filter, incremental rotator, CP-slip hook, and CSR controls (`0x00040202`) in `ofdm_chan_eq.v`, `ofdm_rx_decoder.v`, `ofdm_phy_csr.v`. Add `TC-OFDM-SIM-18` ($\pm 50\text{ ppm}$ 1500 B `54 Mbps`), `TC-OFDM-SIM-19` ($\pm 100\text{ ppm}$ 1500 B `6 Mbps` $\ge 4$ CP slips), `TC-OFDM-SIM-20` (`sfo_track_en=0` FAIL vs `1` PASS). | `run-sim-ofdm.sh` `20/20` PASS + `17`-vector `tv_manifest.txt` PASS; `sfo_track_en=0` reproduces v4.1 behavior identically. |
| **Stage 3: Vivado 2026.1 Closure (S3-HW)** | Run full `build.sh plutosky_7020 ofdm_phy`, update `tc-hw-ofdm-phy.py` / `tc-hw-07` / `docs/ofdm-phy-slot.md`. | `WNS > 0` on `250 MHz rx_clk` and `100 MHz clk_fpga_0`, `TNS = 0`, `0` `user_slot_0` Critical/Unsafe CDCs, `0` XDC match warnings. |
| **Stage 4: 2-Board PlutoSky OTA A/B (S5/S6)** | Load `ofdm_phy` v4.2 on `.200`/`.201`, run 1500 B burst sweeps across `6, 24, 36, 48, 54 Mbps` with `sfo_track_en=0` vs `1`, log `sfo_omega_est` & `sfo_slip_cnt`. | Measurable EVM/PER improvement on long 54/36/6 Mbps frames with `sfo_track_en=1`; zero regression on S4/S6 `ofdm-ota` video & file demos. |
