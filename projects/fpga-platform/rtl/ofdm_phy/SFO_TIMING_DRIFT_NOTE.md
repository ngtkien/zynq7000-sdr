# Design Note: Residual SFO and Sample-Timing-Drift Tracking (`ofdm_phy`)

## 1. Problem Statement & Magnitude on AD9363 / PlutoSky

The current `ofdm_rx_decoder` (`ofdm_chan_eq.v`) estimates and removes the **Common Phase Error (CPE)** per OFDM symbol using the 4 pilot subcarriers (`k in {-21, -7, +7, +21}`), which tracks residual Carrier Frequency Offset (CFO). However, AD9363 baseband clock mismatch between TX and RX introduces a **Sampling Frequency Offset (SFO)** $\delta = (f_{s,\text{rx}} - f_{s,\text{tx}}) / f_{s,\text{tx}}$ (typically $\pm 2\text{--}20\text{ ppm}$ for uncalibrated crystals).

Over symbol index $n \ge 0$ (each symbol $T_{\text{sym}} = 80$ samples = $4\,\mu\text{s}$ at $20\text{ Msps}$):
1. **Frequency-domain linear phase tilt across subcarriers** $k \in [-26, +26]$:
   $$\Delta\phi_n(k) = -2\pi \frac{k}{64} \cdot \tau_n, \qquad \tau_n \approx 80 \cdot n \cdot \delta\ \text{samples}$$
   For $\delta = 20\text{ ppm}$ and a long 1500-byte 54 Mbps packet ($n \approx 57$ symbols, $4560$ samples), $\tau_n \approx 0.091$ samples, shifting outer subcarriers ($|k|=26$) by $\approx \pm 13.3^\circ$ (acceptable for BPSK/QPSK, already eating EVM margin on 64-QAM). At $\delta = 40\text{ ppm}$ or 4000-byte frames ($n \approx 150$), $\tau_n \approx 0.48$ samples ($\pm 70^\circ$ rotation at edge subcarriers + severe ICI), causing outer constellation wrap without SFO tracking.
2. **Time-domain symbol-boundary slip**: when $|\tau_n| > 0.5$ samples, integer FFT window placement in `ofdm_frame_gate` (`SYMS` state) gradually drifts into ISI/CP boundaries unless integer sample-slip insertion/deletion occurs.

## 2. Recommended Architecture (Zero Impact to 250 MHz `rx_clk` Critical Path)

Keep `rx_clk` (`250 MHz`) **completely untouched**: `ofdm_frame_gate` only reads 80-sample symbols into `ofdm_rx_decoder` over `u_rx_to_dec_fifo` on `s_axi_aclk` (`100 MHz`). Implement SFO estimation and correction inside `s_axi_aclk` (`100 MHz`), split cleanly across two stages:

### Stage A: Closed-Form Pilot Phase-Slope Estimator in `ofdm_chan_eq.v` (100 MHz)
Currently `ofdm_chan_eq.v` computes $Z_p = Y_p \cdot H_p^* \cdot p_n$ for each pilot $p \in \{-21, -7, +7, +21\}$ and sums them before calling `u_cpe_cordic` (`ofdm_cordic20`). Instead of summing first:
1. Latch the 4 individual pilot products $Z_{-21}, Z_{-7}, Z_{+7}, Z_{+21}$ (or compute their conjugate differential products across symmetric pairs):
   $$P_{\text{slope}} = \left(Z_{+7} \cdot Z_{-7}^*\right) \cdot w_7 + \left(Z_{+21} \cdot Z_{-21}^*\right) \cdot w_{21}$$
   Using phase-conjugate product differences avoids per-pilot `atan2` calls! Notice:
   - $\arg(Z_{+21} Z_{-21}^*) = 42 \cdot \Delta\theta$ and $\arg(Z_{+7} Z_{-7}^*) = 14 \cdot \Delta\theta$ (exact 3:1 spacing, integer shift+add weights $w_7=1, w_{21}=3$, normalizing $3\cdot 42 + 1\cdot 14 = 140$ or simply single weighted `Z_{+21} Z_{-21}^*` / dual conjugate product).
   - Even simpler and numerically immune to wrap up to $\pm 1.5$ samples: combine nearest neighbors in conjugate form across consecutive symbols ($P_{\text{step},n} = \sum_{k \in \text{pilots}} \text{sgn}(k)\,(Z_{n,k} Z_{n,k}^*)$ is wrong; specifically $\sum_{m} Z_{n,k_{m+1}} Z_{n,k_m}^*$ has uniform spacing $\Delta k = 14$ between $(-21,-7)$, $(-7,+7)$ [zero gap across DC? No, $-7 \to +7$ is also $14$ bins!], and $(+7,+21)$ is ALSO $14$ bins!).
   - **Key insight**: The 4 IEEE 802.11a pilots $\{-21, -7, +7, +21\}$ are **equally spaced by $\Delta k = 14$ subcarriers**! Therefore:
     $$S_n = Z_{n,-7} Z_{n,-21}^* + Z_{n,+7} Z_{n,-7}^* + Z_{n,+21} Z_{n,+7}^*$$
     computes an unweighted 3-term conjugate sum whose angle $\arg(S_n) = 14 \cdot \Delta\theta_n$ directly estimates the per-subcarrier phase step (wrap-free up to $|\tau_n| < 64 / 28 = 2.28$ samples!) using just **three 17x17 complex multiplies** (time-multiplexed on the existing DSP path right after pilot 57 arrives) and **one extra `ofdm_cordic20` vectoring pass** while `cs_active` runs!

### Stage B: Per-Subcarrier Derotation in `ofdm_chan_eq.v` + Integer Slip Hook
1. **Fine Phase Compensation ($\tau_n \in [-1.5, +1.5]$ samples)**:
   - Let $\Delta\theta_n = \arg(S_n) / 14$ (multiply `cordic_vec_angle` by constant $1/14 \approx 4681 / 65536$ in BAM20).
   - Instead of initializing `cs_a = -cpe_neg_w` identically for all 48 subcarriers in `S1`, compute per-subcarrier derotation angle $\theta_n(k) = -\text{cpe}_n - k \cdot \Delta\theta_n$ where $k \in [-26, +26]$ is a small signed LUT indexed by `stream_sc`, and pass through the existing pipelined `ofdm_cordic20` rotation mode (`rot_bypass = 0`, 1 cycle/subcarrier!). This reuses the **entire existing `S1..S7` equalizer** without modifying `ofdm_demap_deint` or `ofdm_viterbi_k7` at all!
   - Alternatively, keep the 14-cycle iterative `(cos, sin)` generator and accumulate `(cos_k, sin_k)` across `stream_sc = 0..47` via incremental rotation `(cos + j*sin) * (1 - j*dtheta)` (error $< 0.2^\circ$ over 26 steps, zero extra CORDIC instances).
2. **Coarse Integer Sample Slip ($|\tau_n| \ge 0.5$ samples)**:
   - Monitor accumulated $\hat{\tau}_n = -\Delta\theta_n \cdot 64 / (2\pi)$. If $\hat{\tau}_n > +0.5$ (RX sampling fast) or $< -0.5$ (RX sampling slow), feed a signed 1-bit `sfo_slip_req[1:0]` pulse back to `ofdm_frame_gate` (on `s_axi_aclk`, synchronized via 2FF pulse/toggle into `rx_clk`) to drop or duplicate 1 sample in the 16-sample cyclic prefix boundary (`ST_SYMS` counter preload `78` vs `80` instead of `79`), adjusting $\Delta\theta_n$ simultaneously by $\mp 2\pi / 64$ so phase continuity is preserved.

## 3. Resource & Timing Budget

| Block | Clock Domain | Estimated Delta | Timing Impact |
| :--- | :--- | :--- | :--- |
| Conjugate pilot-step sum $S_n$ | `100 MHz` (`s_axi_aclk`) | ~180 LUTs, 2 DSP48E1 (time-shared) | Safe (~6 ns logic budget in `10 ns` period) |
| Second `ofdm_cordic20` vectoring pass (`dt=21` cyc) | `100 MHz` (`s_axi_aclk`) | 0 extra if `u_cpe_cordic` runs back-to-back | Latency +21 cycles (well inside 64+80 clks/sym) |
| Per-SC angle rotation (`cos_k, sin_k`) | `100 MHz` (`s_axi_aclk`) | 1 `ofdm_cordic20` rot pipeline (~320 LUTs) | 100 MHz only; **0 LUTs added on `250 MHz` `rx_clk`** |
| CP slip toggle (`rx_decoder` -> `ofdm_frame_gate`) | `100 -> 250 MHz` | 4 FFs + `ST_SYMS` preload mux | Adds 1 LUT level on slow `sym_smp_cnt == 0` path |

## 4. Verification Plan Before Enabling
1. Extend `tb_user_slot_ofdm_phy.sv` with synthetic $\pm 40\text{ ppm}$ SFO and 1500-byte 64-QAM (`54 Mbps`) frames to confirm BER remains zero across 57+ symbols.
2. Check Vivado CDC report for the 1-bit toggle CDC (`s_axi_aclk -> rx_clk`) with an explicit `set_false_path` / `set_max_delay` entry in `ofdm_phy_cdc.xdc`.
