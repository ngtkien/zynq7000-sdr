# User DSP slot — `ofdm_phy` profile v3.2 (`@0x43C00000`)

Reference for the `ofdm_phy` v3.2 profile (`VERSION = 0x00030002`) implemented in
`projects/fpga-platform/rtl/ofdm_phy/`. It extends the PlutoSky 7020 `dfe_rf` v2.0
user DSP slot with a license-free, 250 MHz-closed IEEE 802.11a/g and Wi-Fi 6
(`802.11ax`) forward-compatible OFDM RX synchronization, CFO estimation/derotation,
packet-gated BRAM DMA capture, and parameterized Radix-2^2 SDF FFT pipeline on `l_clk`.

## Architecture

```
RX ch0: axi_ad9361/adc_{data,valid,enable}_{i0,q0} (12-bit signed @ l_clk, up to 250 MHz)
          │
          ▼  (dfe_rf RX front end: 7 l_clk cycles when active, 1 cycle in RX_BYPASS=1)
     [ dfe_dc_blocker -> dfe_iq_comp -> dfe_pwr_meter ] ──(rx_pipe_i/q)──┬──────────────────┐
                                                                         │                  │
          ┌──────────────────────────────────────────────────────────────┘                  │
          ▼                                                                                 │
     [ ofdm_stf_sync ]  (LAG_STF=16 Schmidl-Cox + LAG_RLSIG=80 Wi-Fi 6 RL-SIG; 17 clk)      │
          │                                                                                 │
          ▼ (stf_corr)                                                                      │
     [ u_coarse_cordic (ofdm_cordic20) ]  (16-clk vec -> dphi_coarse; 18-clk NCO derotate)  │
          │                                                                                 │
          ▼                                                                                 │
     [ ofdm_lts_corr ]  (64-tap symmetric CSD LTF matched filter + twin-peak; 24 clk+7 smp) │
          │                                                                                 │
          ▼ (fine_corr)                                                                     │
     [ u_fine_cordic (ofdm_cordic20) ]    (16-clk vec -> dphi_fine; dphi_total = c + f)     │
          │                                                                                 │
          ▼ (frame_trig_pulse + lookback_adj)                                               │
     [ ofdm_frame_gate ] ◄──(18-clk raw IQ delay line matching coarse CORDIC)───────────────┘
          │  • 1024-deep dual-port BRAM ring buffer (drains pre+frame strictly at in_valid)
          │  • Dedicated ofdm_cordic20 CFO derotator (-dphi_total_bam20)
          │  • Optional 4-word frame tag header (0x07A5 magic, HE flag, CFO, LTS score)
          │  • Optional 16-CP strip + ofdm_fft_sdf (parameterized R2^2SDF, 64-pt active)
          ▼
     Output mux:
       - OFDM_GATE_EN=0 (reset default): bit-exact bypass / dfe_rf path -> rx_fir_decimator
       - OFDM_GATE_EN=1: packet-gated IQ / tagged / FFT bins -> rx_fir_decimator (idle dropped)

TX ch0: tx_fir_interpolator/data_out_{0,1} (16-bit signed @ l_clk)
          │
          ▼  (identical to dfe_rf v2.0: 17 clk when active, 1 clk in TX_BYPASS=1)
     [ dfe_tx_cfr_ramp -> dfe_pwr_meter ] ──> axi_ad9361/dac_data_{i0,q0}

Control: sys_ps7 M_AXI_GP0 @ 0x43C00000 (100 MHz, 4 KiB) <── closed-loop CDC ──> l_clk (250 MHz)
```

### Reset compatibility & passive monitoring

Out of reset (`CTRL = 0x00000083`, `OFDM_CTRL = 0x00000001`), `RX_BYPASS = 1`, `TX_BYPASS = 1`,
`ofdm_mon_en = 1`, and `ofdm_gate_en = 0`. In this state:
- The RX and TX data planes remain 100% bit-exact with `bypass` (and inherit all `dfe_rf` v2.0
  DC-blocker, 2x2 IQ compensation, Polar CFR, burst ramp, and EWMA power telemetry features).
- Meanwhile, `ofdm_stf_sync`, `u_coarse_cordic`, `ofdm_lts_corr`, and `u_fine_cordic` passively
  monitor the RX stream and populate `OFDM_STATUS`, `OFDM_STF_CNT`, `OFDM_LTS_CNT`,
  `OFDM_HE_CNT`, and `OFDM_LAST_CFO` without altering DMA samples.
- When `OFDM_CTRL[1] (ofdm_gate_en) = 1`, `rx_out_valid_i0/q0` only asserts while `ofdm_frame_gate`
  drains a triggered packet window (strictly paced by `in_valid` so downstream RX DMA cannot
  overflow); idle noise between packets is dropped.

### Pipeline latencies & sample alignment

- `ofdm_stf_sync`: **17 `clk` cycles** from triggering `in_valid` sample to `stf_det_pulse` /
  `stf_corr_{re,im}` / `he_rlsig_pulse`.
- `ofdm_cordic20`: **16 `clk` cycles** vectoring (`vec_in_valid -> vec_out_valid`, 20-bit BAM
  where `2^20 = 2*pi`, `+` for `+vec_y, +vec_x`); **18 `clk` cycles** NCO + rotation
  (`rot_in_valid -> rot_out_valid`, matched across `rot_bypass=0` and `rot_bypass=1`).
- `ofdm_lts_corr`: **24 `clk` cycles + 7 `in_valid` samples** (`W_PK=8` peak argmax window)
  after `T2[63]` `in_valid`. Dynamically outputs `lts_lookback_to_t1` counted in `in_valid`
  samples back to `T1[0]`.
- `user_slot_ofdm_phy`: holds a matching `COARSE_ROT_LAT = 18` `clk` raw IQ delay line so
  `ofdm_frame_gate.wr_ptr` advances on the exact cycle `u_lts_corr.in_valid` advances, and
  tracks `lookback_adj_reg` across `u_fine_cordic` (16 `clk` vectoring + 1 `clk` `dphi_total`
  register) so `wr_ptr - trig_lookback_samples - cfg_pre_samples` lands at `T1[0] - cfg_pre_samples`
  with zero-sample offset across arbitrary `in_valid` strides.

### 4-word frame tag header (`OFDM_CTRL[4] = 1`)

When `ofdm_tag_en = 1`, `ofdm_frame_gate` prepends 4 complex 16-bit IQ samples before the
drained packet samples (`OFDM_OUT_SMP_CNT` increments by `4 + pre_ltf_samples + frame_samples`):

| Word | `I[15:0]` | `Q[15:0]` |
|---|---|---|
| `0` | `16'h07A5` (magic) | `{12'd0, out_fft_en, cfo_comp_en, 1'b1, he_rlsig_flag}` |
| `1` | `dphi_total_bam20[15:0]` | `{{12{dphi_total_bam20[19]}}, dphi_total_bam20[19:16]}` |
| `2` | `lts_peak_score[15:0]` | `frame_seq_cnt[15:0]` |
| `3` | `cfg_frame_samples[15:0]` | `{6'd0, cfg_pre_samples[9:0]}` |

## Wi-Fi 6 (`802.11ax`) `RL-SIG` & 256-FFT parameterization

- **Wi-Fi 6 `RL-SIG` detector (`ofdm_stf_sync`, `LAG_RLSIG = 80`)**: When `OFDM_CTRL[5]`
  (`ofdm_he_detect_en`, reset `0`) is enabled, `ofdm_stf_sync` arms after `lts_locked_pulse`
  and evaluates lag-80 autocorrelation across `[70..165]` valid samples post-LTS (spanning
  `L-SIG` and `RL-SIG`, which repeats `L-SIG` identically in IEEE 802.11ax HE frames). Eight
  consecutive hits satisfying `16 * |C_rlsig| >= sc_thresh_num * E_rlsig` and
  `E_rlsig >= pwr_floor` assert `he_rlsig_flag` (`OFDM_STATUS[3]`) and increment `OFDM_HE_CNT`.
- **Parameterized Radix-2^2 SDF FFT (`ofdm_fft_sdf`)**: Pure Verilog-2001 streaming FFT with
  `1/N` per-stage convergent scaling, 6-stage pipelined Q1.14 quarter-wave DSP48E1 twiddle
  multipliers (`cos_q14` table covering 256-pt), and a ping-pong bit-reversal reorder buffer
  emitting natural bin order `0..N-1` (`out_sym_first`, `out_bin_idx`). `LOG2_N=6` (64-pt)
  is active in `ofdm_frame_gate`; `LOG2_N=8` (256-pt for Wi-Fi 6 78.125 kHz spacing) is
  verified standalone in `xsim` (`-57.47 dB / -69.45 dB` EVM). `OFDM_CTRL[7:6]` (`fft_size_sel`)
  is reserved in CSR for runtime 64/256 selection.

## Closed-loop CDC & AXI hang immunity

`ofdm_phy_csr` preserves the `dfe_rf` v2.0 `s_axi_aclk` <-> `l_clk` closed-loop toggle
handshake (`cfg_req_tog_reg`, `clr_req_tog_reg`, `snap_req_tog_reg`) with
`(* KEEP = "TRUE", DONT_TOUCH = "TRUE" *)` on all `lclk_*` outputs and local shadow
registers inside `user_slot_ofdm_phy` / `ofdm_frame_gate`. Stopping `l_clk` at `0 Hz` never
stalls AXI4-Lite transactions. All `user_slot_0` CDC paths are constrained in
[`rtl/user_slot/user_slot_cdc.xdc`](../rtl/user_slot/user_slot_cdc.xdc) with **0**
`user_slot_0` Unsafe/Unknown CDC endpoints in `fpga_platform_cdc.rpt`.

## Register map (`0x43C00000`, 4 KiB window)

Registers `0x00..0x4C` are identical to [`dfe-rf-slot.md`](dfe-rf-slot.md) except `VERSION`:

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| `0x00` | `MAGIC_ID` | RO | `0x44464531` | ASCII `"DFE1"` |
| `0x04` | `VERSION` | RO | `0x00030002` | Major `0x0003`, profile `0x0002` (`ofdm_phy` v3.2) |
| `0x08` | `SCRATCH` | RW | `0x00000000` | General-purpose 32-bit scratch register |
| `0x0C` | `CTRL` | RW | `0x00000083` | `dfe_rf` v2.0 control (`[0]` `RX_BYPASS`, `[1]` `TX_BYPASS`, `[2]` `RX_DC_EN`, `[3]` `TX_CLIP_EN`, `[7:4]` `RX_DC_SHIFT`, `[8]` `RX_IQ_EN`, `[9]` `TX_CFR_MODE`, `[10]` `TX_GATE_EN`, `[11]` `TX_BURST_MUTE`) |
| `0x10..0x4C` | `TX_CLIP_THRESH..TX_RAMP_STEP` | RW/RO/WO | same as `dfe_rf` | Preserved `dfe_rf` v2.0 clip thresholds, `STAT_CTRL`, `STATUS`, peak/clip/DC/sample/power telemetry, IQ comp, and TX ramp step |
| `0x50` | `OFDM_CTRL` | RW | `0x00000001` | `[0]` `ofdm_mon_en`, `[1]` `ofdm_gate_en` (drop idle noise on RX DMA), `[2]` `ofdm_cfo_comp_en`, `[3]` `ofdm_out_fft_en` (strip 16-sample CP + 64-pt FFT), `[4]` `ofdm_tag_en` (prepend 4-word `0x07A5` tag), `[5]` `ofdm_he_detect_en` (Wi-Fi 6 `RL-SIG` lag-80 detector), `[7:6]` `fft_size_sel` |
| `0x54` | `OFDM_THRESH` | RW | `0x0040100B` | `[7:0]` `sc_thresh_num` (`11`, `11/16 = 0.6875`), `[15:8]` `min_plateau` (`16`), `[31:16]` `pwr_floor` (`64`) |
| `0x58` | `OFDM_FRAME_CFG` | RW | `0x00A00320` | `[15:0]` `frame_samples` (`800`), `[25:16]` `pre_ltf_samples` (`160`) |
| `0x5C` | `OFDM_STATUS` | RO | `0x00000000` | `{12'd0, last_lts_score[15:0], last_he_rlsig_flag, gate_busy, lts_locked, stf_active}` |
| `0x60` | `OFDM_STF_CNT` | RO | `0x00000000` | Saturating STF detection counter (cleared via `STAT_CTRL[0]`) |
| `0x64` | `OFDM_LTS_CNT` | RO | `0x00000000` | Saturating LTS twin-peak detection counter |
| `0x68` | `OFDM_HE_CNT` | RO | `0x00000000` | Saturating Wi-Fi 6 `RL-SIG` detection counter |
| `0x6C` | `OFDM_LAST_CFO` | RO | `0x00000000` | Sign-extended 20-bit `dphi_total_bam20` (`f_cfo_hz = dphi * fs_hz / 2^20`, e.g. `+80 kHz @ 20 MSPS` -> `0x00001062`) |
| `0x70` | `OFDM_OUT_SMP_CNT` | RO | `0x00000000` | Total gated output samples emitted to RX path |

## Measured verification results (2026-12-04)

- **Simulation (`TC-OFDM-SIM-01..08`, `projects/fpga-platform/tests/sim/run-sim-ofdm.sh`)**: `8/8 PASS` (`OFDM_LAST_CFO = 0x00001062` / `79994.2 Hz` for `+80 kHz` CFO; Python `refdec/validate_frames.py` decoded both golden 24 Mbps `len=138` and `+80 kHz` CFO `len=40` gated dumps with `service_ok=True, fcs_ok=True`; `OFDM_HE_CNT = 1`; `OFDM_OUT_SMP_CNT = 960` / `964` tagged `0x07A5`; `ofdm_fft_sdf` 64-pt EVM `-63.58 dB`). Regressions: `run-sim.sh` `8/8 PASS`, `ofdm-link sim` `12/12 PASS`.
- **Vivado 2026.1 implementation (`plutosky_7020 / ofdm_phy`, `250 MHz rx_clk`)**: `no_clock=0`, `unconstrained_internal_endpoints=0`, `Designutils 20-1307 = 0`, **WNS = `+0.014 ns`**, **TNS = `0.000 ns`**, **WHS = `+0.040 ns`**, **THS = `0.000 ns`** (`rx_clk`: WNS `+0.014 ns`, WHS `+0.040 ns`, WPWS `+0.728 ns`). Utilization: `31,527` LUT (`59.26%` post-route; `31,478` / `59.17%` placed), `50,322` FF (`47.30%`), `3.5` RAMB36 (`2.50%`), `121` DSP48E1 (`55.00%`).
- **Live PlutoSky 7020 hardware (`192.168.5.200`)**: `load-bypass-fpga.sh` (`9.02.b`, 0 kernel oops), `TC-HW-01` `5/5`, `TC-HW-02` `4/4`, `TC-HW-04` `101,606,784` bits `0` errors, `devmem` CSR `MAGIC_ID=0x44464531` / `VERSION=0x00030002`, `tc-hw-ofdm-phy.py` **PASS** (`20 MSPS` digital loopback: `idle_gate_check` `out_smp_cnt=0` over `46.08M` samples; `dot11a_24mbps` `stf_cnt=820`, `lts_cnt=1053`, `gate_duty_ratio=0.0261`, `service_ok=True`, `fcs_ok=True`, `payload_match=True`; `wifi6_he_rlsig` `he_cnt=991`, `ofdm_status=0x00038AEA`).

## Build, simulation, and CLI / GUI usage

```bash
# 1. Phase C1 RTL simulation + Octave test vectors + Python 802.11 FCS decode
projects/fpga-platform/tests/sim/run-sim-ofdm.sh

# 2. Full Vivado 2026.1 synthesis + implementation + .bit.bin packaging
projects/fpga-platform/scripts/build.sh plutosky_7020 ofdm_phy && \
  projects/fpga-platform/scripts/package-boot.sh \
    output/fpga-platform/plutosky_7020-ofdm_phy \
    output/fpga-platform/plutosky_7020-ofdm_phy/release

# 3. Runtime-load onto a live PlutoSky 7020 board via FPGA manager
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh \
  output/fpga-platform/plutosky_7020-ofdm_phy/release/system_top.bit.bin

# 4. Run live 20 MSPS internal-loopback OFDM PHY + Wi-Fi 6 RL-SIG verification
python3 projects/fpga-platform/tests/hw/tc-hw-ofdm-phy.py --board-ip 192.168.5.200

# 5. Live telemetry & control in stage_monitor.py
#    Open the "FPGA & RF HW" tab in projects/ofdm-link/rf-demos/live-video/stage_monitor.py
#    (auto-detects VERSION 0x0003* and displays OFDM CSR telemetry + gate/CFO/HE toggles).
#
# Quick devmem examples:
#   Enable passive monitor + Wi-Fi 6 RL-SIG detection (bypass DMA path unchanged):
#     devmem 0x43C00050 32 0x00000021
#   Enable packet-gated DMA + CFO derotation + 4-word tag + RL-SIG detection:
#     devmem 0x43C00050 32 0x00000037
#   Restore reset-default passive monitor / bypass DMA:
#     devmem 0x43C00050 32 0x00000001
```
