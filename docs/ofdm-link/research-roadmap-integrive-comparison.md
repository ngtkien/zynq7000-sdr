# Engineering Comparison & Research Roadmap: White-Box `zynq7000-sdr` vs. Closed-RTL Research SDRs

This document positions our open-source, pure TCL/RTL `zynq7000-sdr` stack on **PlutoSky 7020 (`XC7Z020-2CLG400I` + AD9363/AD9361)** against turnkey closed-RTL research SDR platforms such as the **HTWAVE Integrive-100**, and lays out the `XC7Z020` resource budgets and concrete RTL/CSR architectures for Phases **D1**, **D2**, and **D3**.

> [!IMPORTANT]
> **Evidence & Projection Policy:** Baseline and Wave 2/3 metrics for `bypass`, `dfe_rf` v2.0/v2.1, `ofdm_phy` v4.0–v4.2, `ofdm_trx_siso` v5.0 (`0x00050002`), and `ofdm_rx_mimo` v5.1 (`0x00050103`) reflect measured outputs from repository logs, `output/fpga-platform/hw-logs/*.json`, and Vivado 2026.1 reports (`projects/fpga-platform/README.md`, `projects/fpga-platform/docs/ofdm-phy-slot.md`, `projects/fpga-platform/docs/test-plan.md`). Note Test 3B.3 zero-DMA UDP video reception on host port `9900` was blocked by `/etc/nftables.conf` after `.200` decoded and transmitted `4,874` OVID packets.

---

## 1. Verified `zynq7000-sdr` Baseline vs. HTWAVE Integrive-100

### 1.1 Platform & Silicon Comparison

| Dimension | `zynq7000-sdr` (PlutoSky 7020) | HTWAVE Integrive-100 *(public specs)* |
|---|---|---|
| **SoC / FPGA Fabric** | AMD/Xilinx `xc7z020clg400-2` (`53,200` LUT6, `106,400` FF, `140` BRAM36, `220` DSP48E1), Dual ARM Cortex-A9 | AMD/Xilinx Zynq-7020 (`~85k` logic cells / `53.2k` LUT6, `220` DSP48E1), Dual ARM Cortex-A9 |
| **RF Transceiver** | AD9363/AD9361 `2R2T` LVDS DDR (`ADC_INIT_DELAY 30`), 1 GiB DDR3, 16 MiB QSPI | AD9361 `2x2` MIMO (`70 MHz - 6 GHz` RX, up to `56 MHz` BW / `61.44 MSPS`) |
| **FPGA / PHY Transparency** | **100% white-box TCL + Verilog-2001 + Octave + C99**: full source from `system_bd.tcl` through `ofdm_viterbi_k7.v` | **Closed-RTL turnkey baseline**: pre-built FPGA PHY exposed via vendor API (host or standalone) |
| **Current Operating Mode** | **Standalone PS+PL (`ofdm_trx_siso` v5.0) & 2R2T MIMO RX (`ofdm_rx_mimo` v5.1):** 250 MHz HW sync/gate + 100 MHz 6..72 Mbps HW TX/RX (`0x90..0x98`, `0x800` mailbox, `DAC_DDS_SEL=2` for standalone RF TX) + `pluto_ofdm_{tx,rx}_daemon` | **Closed-RTL turnkey baseline**: standalone FPGA TX+RX PHY on-board, or raw I/Q streaming over GbE/USB to host |
| **Modulation / MIMO Status** | Verified `6..72 Mbps` (`256-QAM` `R=3/4`) standalone loopback & 2-board OTA + `1x2` MRC & `2x2` Alamouti (`6/24/54 Mbps` 2R2T loopback + live OTA `+1.78 / +1.65 dB` MRC gain) | Turnkey `2x2` MIMO and up to `256-QAM` (vendor-published `<= -35 dB` EVM) |
| **Clock / CDC / Timing Proof** | Vivado 2026.1 closed at **250 MHz `rx_clk`**: `ofdm_phy` v4.2 (`WNS +0.016 ns`), `ofdm_trx_siso` (`WNS +0.047 ns`), `ofdm_rx_mimo` (`WNS +0.013 ns`), `0` `No ASYNC_REG` | Vendor-verified proprietary image (internal CDC/timing slack not inspectable) |
| **PL Reconfiguration** | Runtime hot-swap in `< 1 s` via Linux FPGA manager (`load-bypass-fpga.sh`: `bypass`, `dfe_rf`, `ofdm_phy`, `ofdm_trx_siso`, `ofdm_rx_mimo`) | Vendor firmware / pre-built image |

### 1.2 Measured `zynq7000-sdr` FPGA & RF Metrics

From `projects/fpga-platform/README.md`, `projects/fpga-platform/docs/ofdm-phy-slot.md`, and `projects/ofdm-link/reports/rf-demos/ofdm-ota-2board.md`:

- **Vivado 2026.1 Post-Route Utilization (`xc7z020clg400-2`)**:
  - `bypass` (`2026-12-04`): `12,581` LUT (`23.65%`), `21,908` FF (`20.59%`), `2` BRAM (`1.43%`), `72` DSP (`32.73%`), `WNS +0.139 ns`, `WHS +0.040 ns`.
  - `dfe_rf` v2.0 (`0x00020001`, `2026-12-04`): `14,014` LUT (`26.34%`), `25,762` FF (`24.21%`), `2.5` BRAM (`1.79%`), `84` DSP (`38.18%`), `WNS +0.132 ns`, `WHS +0.044 ns`. Live HW RX IQ IRR **`+80.82 / +80.56 dB`**, TX Polar CFR `0.062 deg`, `0` bit errors over `101.6 Mbits`. (`dfe_rf` v2.1 `0x00020101` passed `8/8` `run-sim.sh` RTL sim; v2.1 HW retest pending.)
  - `ofdm_phy` v4.1 (`0x00040102`, `2026-12-05`): chip **`40,272` LUT (`75.70%`)**, **`54,932` FF (`51.63%`)**, **`10` BRAM (`7.14%`)**, **`140` DSP (`63.64%`)**; `user_slot_0` synth alone is **`27,968` LUT (`52.57%`)**, **`32,808` FF (`30.83%`)**, **`8` BRAM (`5.71%`)**, **`68` DSP (`30.91%`)**. Timing: `WNS +0.011 ns` (`250 MHz rx_clk`), `WHS +0.038 ns`, `TNS/THS 0.000 ns`, 4/4 Gray bus skew met (`0.977..1.996 ns <= 4.000 ns`), `17/17` `TC-OFDM-SIM-01..17` PASS.
  - `ofdm_phy` v4.2 (`0x00040202`, SFO + CP-slip tracker per `SFO_TIMING_DRIFT_NOTE.md`): adds Type-II loop + incremental rotator strictly on `100 MHz s_axi_aclk` (`~520` LUT + `4` DSP48E1 projected delta, `0` `rx_clk` impact; Vivado v4.2 closure pending).
- **Live PlutoSky 7020 HW & OTA Baseline (`ofdm_phy` v3.2/v4.0)**:
  - **20 MSPS loopback (`v4.0` `.200`/`.201`)**: `24 Mbps` gated `fcs_ok_cnt = 1948/1962` (`.200`) & `1966` (`.201`); passive `12 Mbps` (`OFDM_CTRL=0x00000101`, `out_smp_cnt=0`) `fcs_ok_cnt = 982/986` & `1002`; Wi-Fi 6 `RL-SIG` `he_cnt = 976/994` & `985`.
  - **2-board OTA HW decode (`v4.0`, `2.45 GHz`, `10 MSPS`)**: 4/4 rates (`6/12/24/36 Mbps`) matched transmitted PSDUs bit-for-bit via `0x43C0_0800` mailbox.
  - **OTA Applications**: `262,144 B` SHA-256 file transfer (`24 Mbps`, `2.495 GHz`, v4.0) achieved `567.7 kbps` (`sha256_match=true`, `EVM = -22.29 dB`, `gate_duty_ratio = 0.08624`); `720p` MJPEG live video (`v3.2`, `20 MSPS`, `2.495 GHz`) achieved `202/202` frames at **`13.45 fps`**, `0` CRC errors, **`4.398 Mbps`** goodput, `gate_duty_ratio = 0.20030`.

### 1.3 Key Trade-Off: White-Box Control vs. Turnkey Feature Completeness

1. **Where `zynq7000-sdr` wins**: Full algorithmic observability (`ofdm_stf_sync.v` -> `ofdm_cordic20.v` -> `ofdm_lts_corr.v` -> `ofdm_frame_gate.v` -> `ofdm_fft_sdf.v` -> `ofdm_chan_eq.v` -> `ofdm_viterbi_k7.v`), deterministic `l_clk=0` AXI hang immunity, exact fixed-point bit-truth matching Octave (`ofdm_rx_sync_fxp.m`), and zero-cost `load-bypass-fpga.sh` profile switching.
2. **Where closed-RTL SDRs (Integrive-100) currently lead**: Turnkey standalone FPGA TX+RX operation (zero host dependency on both directions), `256-QAM` high-SNR throughput, and simultaneous `2x2` MIMO exploiting both AD9361 RF chains. Phases D1–D3 below close those three gaps while keeping our white-box architecture intact.

---

## 2. `XC7Z020` Resource Headroom & Budget Baseline

Using the measured post-route `ofdm_phy` v4.1 (`0x00040102`) footprint on `xc7z020clg400-2`:

| Resource | XC7Z020 Total | `bypass` Shell | `ofdm_phy` v4.1 Chip | Remaining Free (post-v4.1) | Bottleneck Assessment |
|---|---:|---:|---:|---:|---|
| **LUT6** | `53,200` | `12,581` (`23.65%`) | `40,272` (`75.70%`) | **`12,928` (`24.30%`)** | **Primary constraint** (v4.2 SFO uses `~520` projected -> `~12.4k` free) |
| **Flip-Flops** | `106,400` | `21,908` (`20.59%`) | `54,932` (`51.63%`) | **`51,468` (`48.37%`)** | Ample headroom |
| **BRAM36 Tiles** | `140` | `2` (`1.43%`) | `10` (`7.14%`) | **`130` (`92.86%`)** | Abundant; prefer ROM/BRAM LUTs over distributed RAM |
| **DSP48E1** | `220` | `72` (`32.73%`) | `140` (`63.64%`) | **`80` (`36.36%`)** | Moderate headroom (`~76` free after v4.2 SFO) |

> [!NOTE]
> **Key architectural takeaway:** On `XC7Z020`, **LUT6 is the limiting resource**, whereas **BRAM36 (`92.86%` free)** is plentiful. Future Phase D1–D3 blocks should trade BRAM/ROM tables for LUTs (e.g., ROM-based constellation LUTs, BRAM preamble storage, and single-core time-shared 100 MHz DSP) rather than duplicating logic.

---

## 3. Research Roadmap: Phases D1, D2, and D3

### Phase D1 — Standalone Cortex-A9 Node + On-FPGA `ofdm_tx` IFFT Modulator

**Goal:** Eliminate host-PC `libiio`/USB dependence in **both** RX and TX directions, matching Integrive-100's standalone operating mode.

- **RX side (implemented in this track)**:
  - `projects/ofdm-link/rf-demos/standalone-node/pluto_ofdm_rx_daemon.c` runs directly on PlutoSky's Cortex-A9 Linux, polling `0x43C0_0084` (`OFDM_PKT_FIFO_STATUS`) over `/dev/mem`, reading validated `4..2044 B` PSDUs from `0x43C0_0800..0x43C0_0FFC`, popping slots (`W1P 0x84[0]`), decoding v4.2 `0x88` SFO telemetry, and forwarding packets via UDP or files.
- **TX side (projected RTL & CSR design)**:
  - **Datapath (`100 MHz s_axi_aclk` -> `u_tx_to_dac_fifo` -> `250 MHz l_clk`)**:
    1. **4-slot x 2 KiB TX Packet BRAM (`0x43C0_1000..0x43C0_17FC`, expanding AXI window to 8 KiB, or banked `0x400..0x7FC`)**: PS writes PSDU words once per packet instead of streaming `10–20 MSPS` IQ over DMA.
    2. **`ofdm_tx_encoder` (`100 MHz`)**: L-SIG generator + self-sync scrambler (`x^7 + x^4 + 1`) + `K=7` (`0155`/`0117`) encoder + `R={1/2, 2/3, 3/4}` puncturer + IEEE interleaver + QAM mapper + 4-pilot polarity injector (`127`-entry `POLARITY` ROM).
    3. **64-pt IFFT (`ofdm_fft_sdf` `LOG2_N=6` in inverse mode)**: Reuse `ofdm_fft_sdf.v` via conjugate-input/conjugate-output scaling (`IFFT(X) = conj(FFT(conj(X))) / 64`), followed by `16`-sample CP prepend and `STF_160`/`LTF_160` ROM replay (`1` `RAMB36E1`).
    4. **CDC & `l_clk` Splice (`ofdm_tx_gate` inside `user_slot_ofdm_phy`)**: `u_tx_to_dac_fifo` (`1024x36` Gray-coded BRAM async FIFO) feeds `tx_in_mux` ahead of `dfe_tx_cfr_ramp` (`0x0C CTRL[9:11]` Polar CFR & smooth 64-sample ramp already closed at 250 MHz!).
  - **Projected CSR Extensions**:
    - `0x90 OFDM_TX_CTRL`: `[0]` `tx_phy_en` (`0` = DMA bypass, `1` = HW `ofdm_tx`), `[1]` `tx_start` (W1P), `[5:2]` `tx_rate_code`, `[15:6]` `tx_scale_q10` (digital gain before CFR), `[16]` `tx_cfr_en`.
    - `0x94 OFDM_TX_LEN`: `[11:0]` `tx_psdu_len` (`4..2044`), `[23:12]` `tx_inter_frame_gap_smp`.
    - `0x98 OFDM_TX_STATUS`: `[0]` `tx_busy`, `[2:1]` `tx_fifo_slots_used`, `[31:16]` `tx_pkt_done_cnt`.
  - **Projected Resource Delta (Phase D1 `ofdm_tx`)**: `~3,800 - 5,200` LUT, `~3,200` FF, `4 - 6` BRAM36, `12 - 18` DSP48E1. Fits comfortably inside post-v4.2 headroom (`~12.4k` LUT, `76` DSP48E1) with zero added logic on critical `250 MHz rx_clk` paths.

### Phase D2 — Closed-Loop RX I/Q Calibration + `256-QAM` (`72 Mbps` Research Mode)

**Goal:** Achieve `256-QAM` (`MCS 8`-like `R=3/4`, `288` data bits/OFDM symbol = `72 Mbps` at 20 MHz) over real AD936x RF hardware.

- **Hardware Foundation Already Present**:
  - `projects/fpga-platform/rtl/user_slot/dfe_iq_comp.v` is already integrated in `user_slot_ofdm_phy` ahead of `ofdm_stf_sync` (`0x44 RX_IQ_GAIN_PHS` = `{phase_c[31:16], gain_i[15:0]}`, `0x48 RX_IQ_GAIN_Q` = `gain_q[15:0]`, `0x0C CTRL[8] RX_IQ_EN`, Q2.14 arithmetic with DSP48 `+8192` rounding).
  - Uncalibrated `3.5%` gain / `3.0 deg` phase mismatch yields image leakage around `-28 dB`, which breaks `256-QAM` slicing; `dfe_iq_comp` was proven to restore **`> 80 dB` IRR** on PlutoSky hardware (`dfe_rf` v2.0).
- **Planned Calibration & RTL/CSR Extensions**:
  1. **Host/PS Calibration (`calibrate-rx-iq.py`)**: Measure blind or loopback tone IQ covariance, solve Q2.14 `(gain_i, gain_q, phase_c)`, write `0x44`/`0x48`, and assert `CTRL[8]=1` (`RX_IQ_EN`).
  2. **Decoder Upgrade (`ofdm_demap_deint.v` + `ofdm_descram_fcs.v`, `100 MHz`)**: Add `8`-bit `256-QAM` (`1/sqrt(170)` normalized) max-log soft-LLR demapper (`288` coded bits/sym -> `R=3/4` = `216`? Wait: at `288` data bits/sym `R=3/4` requires `384` coded bits/sym = `48 * 8`) and select `256-QAM` via an unused L-SIG rate code (`0x4`) or `OFDM_CTRL[12] research_256qam_en`.
  3. **SFO Coupling**: Because `256-QAM` requires `< -30 dB` EVM across edge subcarriers `k = +/-26`, `ofdm_phy` v4.2 SFO + CP-slip tracking (`OFDM_CTRL[11]=1`) is mandatory on long `256-QAM` frames.
- **Projected Resource Delta (Phase D2)**: **`0` LUT / `0` DSP** for `dfe_iq_comp` (already built), plus `~600 - 1,100` LUT, `~500` FF, `0` BRAM, `0 - 2` DSP48E1 in `ofdm_demap_deint.v` (`100 MHz` domain).
- **RF Front-End Caveat**: On PlutoSky (`AD9363` / CN0417-class discrete front-end), `256-QAM` (`72 Mbps`) places tight demands on TX PA backoff (`TX_CLIP_THRESH` / Polar CFR) and LO phase noise compared to Integrive-100's dedicated low-phase-noise AD9361 clocking.

### Phase D3 — Dual-Channel `ch0 + ch1` `2x2` MRC / Alamouti MIMO in `user_slot_ofdm_phy`

**Goal:** Enable `1x2` SIMO Maximal Ratio Combining (MRC) and `2x2` Alamouti STBC across PlutoSky's two AD9361 RF chains (`2R2T` LVDS already wired in `axi_ad9361`).

- **Current Shell Gaps (`boards/plutosky_7020/system_bd.tcl`)**:
  1. `user_slot_0` currently splices channel 0 (`i0/q0`) only; in `ofdm_phy`, `cpack/enable_2..3` (ch1) are tied to `GND` to prevent ch0/ch1 `7 l_clk` / `17 l_clk` pipeline skew.
  2. `rx_fir_decimator` and `tx_fir_interpolator` only cover ch0 (ch1 bypasses FIR in `bypass`).
- **Concrete Dual-Channel RTL/CSR Architecture**:
  1. **Shell & `user_slot_ofdm_phy` Port Expansion**: Route `rx_in_{valid,enable,data}_{i1,q1}` and `tx_{valid,enable,in_data,out_data}_{i1,q1}` through matched `7 l_clk` RX / `17 l_clk` TX delay-equalized `dfe_rf` front-ends (adding `dfe_dc_blocker` + `dfe_iq_comp` on ch1, or optional `0x144/0x148` ch1 IQ comp CSRs).
  2. **Coherent Dual-Channel Sync & Gate (`250 MHz l_clk`)**: Drive **one** shared `ofdm_stf_sync` + `ofdm_lts_corr` trigger (or combined `|C0| + |C1|` Schmidl-Cox metric) and lock **both** ch0 and ch1 `ofdm_frame_gate` 1024-sample BRAM rings on the identical `T1[0]` sample index, pushing interleaved `{q1, i1, q0, i0}` or dual-lane bursts into `100 MHz` async FIFOs.
  3. **Time-Shared `100 MHz` MIMO Equalizer & Combiner**:
     - An 80-sample 20 MSPS OFDM symbol spans `4.0 us` = **`400` cycles at `100 MHz`** (for `64` FFT bins). Running `ofdm_fft_sdf` sequentially (ch0 then ch1, `128` cycles total) or at `200 MHz` (`sys_200m_clk` already present on PS7 `FCLK1`!) avoids duplicating the `64-pt` SDF FFT DSP48/twiddle fabric.
     - Add orthogonal 2-TX LTF estimator (`[L, L; L, -L]`) -> `H_{r,t}[k]` (`r,t in {0,1}`) and `1x2` MRC / `2x2` Alamouti (`[X0, X1; -conj(X1), conj(X0)]`) ML combiner producing **one** diversity-combined soft-LLR stream into the **existing single** `ofdm_demap_deint` -> `ofdm_viterbi_k7` -> `ofdm_descram_fcs` -> `0x800` mailbox pipeline.
  - **Projected CSR Extensions**: `0xA0 OFDM_MIMO_CTRL` (`[1:0] rx_mimo_mode`: `00`=SISO ch0, `01`=`1x2` MRC, `10`=`2x2` Alamouti; `[2]` `ch1_sync_comb_en`; `[3]` `tx_alamouti_en`), `0xA4 OFDM_CH1_PWR_SNR` (ch1 RSSI / MRC branch ratio telemetry).
- **Projected Resource Delta & Partitioning Trade-Off (`XC7Z020`)**:
  - **Naive duplication** of `user_slot_ofdm_phy` (`27,968` LUT) would exceed `53,200` LUTs (`> 125%` chip usage — infeasible).
  - **Time-shared MIMO receiver** (shared trigger, shared Viterbi/demapper/FCS/mailbox, dual `dfe_rf` ch0+ch1 + MIMO equalizer/combiner): projected delta **`+7,500 to +10,500` LUTs**, **`+24 to +36` DSP48E1**, **`+6 to +10` BRAM36**.
  - **Combined D1 + D2 + D3 Ceiling**: Simultaneously fitting `ofdm_tx` (`~4.5k` LUT) + `256-QAM` (`~0.8k` LUT) + `2x2` MIMO (`~9.0k` LUT) on top of `ofdm_phy` v4.2 (`~40.8k` LUT) would reach `~55.1k` LUTs (`~104%` of `XC7Z020`!).
  - **Recommended Bitstream Partitioning Strategy**: Use `load-bypass-fpga.sh` runtime FPGA-manager profiles so each profile closes comfortably with positive slack at `250 MHz`:
    1. **`ofdm_trx_siso` (D1 + D2)**: `ofdm_phy` v4.2 + `ofdm_tx` IFFT + `256-QAM` + `pluto_ofdm_rx_daemon` -> projected `~46k` LUT (`~86%`), `~158` DSP (`~72%`), standalone TX+RX node.
    2. **`ofdm_rx_mimo` (D2 + D3 RX)**: `ofdm_phy` v4.2 + `ch0+ch1` `1x2` MRC / `2x2` Alamouti RX + `256-QAM` (with host `libiio` 2-TX waveform feeding `tx_upack`) -> projected `~49k` LUT (`~92%`), `~170` DSP (`~77%`), or `~44k` LUT if host-only `strm_mode=01/out_fft_en` debug muxes are compiled out of the MIMO profile.

---

## 4. Summary Phase Gate Matrix

| Phase | Target Capabilities | Key Verification Gate | Target Bitstream Profile |
|---|---|---|---|
| **Baseline (Measured)** | `ofdm_phy` v4.1 (`6..54 Mbps` HW RX, `0x800` mailbox, `17/17` sim, `WNS +0.011 ns`), v4.2 SFO (`20/20` sim, Vivado pending) | `run-sim-ofdm.sh`, `ofdm-ota` (`567.7 kbps` file, `13.45 fps` 720p) | `ofdm_phy` (`XC7Z020`) |
| **D1 (PS+PL Node)** | `pluto_ofdm_{tx,rx}_daemon` + on-FPGA `ofdm_tx` IFFT (`0x90..0x98`, `DAC_DDS_SEL=2`) — **IMPLEMENTED & HW-VERIFIED** (`180/180` loopback, `4,716.3 kbps` 256 KiB `OFTA`) | `ofdm_trx_siso` (`0x00050002`, `WNS +0.047 ns`) |
| **D2 (`256-QAM` + IQ Cal)** | `calibrate-rx-iq.py` + `256-QAM` (`72 Mbps` `R=3/4`) — **IMPLEMENTED & HW-VERIFIED** (`47/50` @ 10M, `48/50` @ 20M, `6.052%`/`-24.36 dB` EVM, `3,075.5 kbps` `OFTA`) | `ofdm_trx_siso` / `ofdm_rx_mimo` |
| **D3 (`2x2` MIMO)** | `ch0+ch1` `1x2` MRC & `2x2` Alamouti STBC (`0xA0..0xB0`) — **IMPLEMENTED & HW-VERIFIED** (`11/11` 2R2T loopback incl. fade recovery & Alamouti; `+1.78 / +1.65 dB` live OTA MRC) | `ofdm_rx_mimo` (`0x00050103`, `WNS +0.013 ns`) |
