# User DSP slots — `ofdm_phy` v4.2, `ofdm_trx_siso` v5.0, and `ofdm_rx_mimo` v5.1 (`@0x43C00000`)

Reference for the OFDM user DSP slot family implemented in `projects/fpga-platform/rtl/ofdm_phy/` and `projects/fpga-platform/rtl/ofdm_mimo/`:
- **Profile branching (`0x04 VERSION = 0x00_MM_mm_TT`)**: byte `[7:0]` (`TT`) encodes the hardware profile family rather than a single linear chain:
  - `dfe_rf` (`0x000201_01`, family `0x01`) -> `ofdm_phy` v4.2 (`0x000402_02`, family `0x02`) branches into **two parallel sibling profiles**:
    - Branch A: **`ofdm_trx_siso` (`0x000500_02`, family `0x02`)** — `ofdm_phy` v4.2 + HW TX modulator + `256-QAM` (no 2R2T MIMO RX).
    - Branch B: **`ofdm_rx_mimo` (`0x000501_03`, family `0x03`)** — `ofdm_phy` v4.2 + 2R2T `1x2` MRC / `2x2` Alamouti RX + `256-QAM` (no HW TX modulator; TX uses DMA).
- **`ofdm_phy` v4.2 (`VERSION = 0x00040202`)**: single-channel (`ch0`) 250 MHz-closed IEEE 802.11a/g and Wi-Fi 6 (`802.11ax`) forward-compatible OFDM RX sync, CFO derotation, packet-gated DMA, and 100 MHz `6..54 Mbps` hardware RX decoder with Type-II SFO + CP-slip tracking (`0x88`) and 4-slot x 2 KiB `@0x800` mailbox.
- **`ofdm_trx_siso` (`VERSION = 0x00050002`)**: extends `ofdm_phy` v4.2 with on-FPGA 802.11a/g TX modulator (`ofdm_tx` IFFT @ `0x90..0x98`, sharing `0x800..0xFFC` write mailbox -> DAC ch0) and research `256-QAM` `R=3/4` `72 Mbps` RX/TX (`OFDM_CTRL[12] research_256qam_en`, reset `1`, rate code `0x5`).
- **`ofdm_rx_mimo` (`VERSION = 0x00050103`)**: extends `ofdm_phy` v4.2 with dual-channel (`ch0 + ch1` 2R2T) MIMO receiver supporting `mimo_mode` `0` (SISO `ch0`), `1` (`1x2` MRC), and `2` (`2x2` Alamouti STBC) at `6..54 Mbps` + `256-QAM` (`0xA0..0xB0` MIMO CSRs & `ch1` DFE front-end).

## Architecture

```mermaid
flowchart TD
    subgraph RX["RX Ch0 Datapath (l_clk, up to 250 MHz)"]
        ADC["axi_ad9361 RX ch0 (12-bit signed I/Q @ l_clk)"]
        DFE_RX["dfe_rf RX Front End: dfe_dc_blocker -> dfe_iq_comp -> dfe_pwr_meter (7 l_clk active & RX_BYPASS=1)"]

        subgraph SYNC["Passive / Trigger Sync & CFO Chain"]
            STF["ofdm_stf_sync: Schmidl-Cox LAG=16 + Wi-Fi 6 RL-SIG LAG=80 (17 clk)"]
            CCORDIC["u_coarse_cordic (ofdm_cordic20 VEC_ITERATIVE=1): 30-clk vec -> dphi_coarse + 18-clk NCO derotate"]
            LTS["ofdm_lts_corr: 64-tap symmetric CSD LTF matched filter + twin-peak (24 clk + 7 smp)"]
            FCORDIC["u_fine_cordic (ofdm_cordic20 VEC_ITERATIVE=1): 30-clk vec -> dphi_fine, dphi_total = c + f"]
        end

        DLY18["18-clk Raw I/Q Delay Line (matches coarse CORDIC rotation)"]
        FGATE["ofdm_frame_gate: 1024-deep BRAM ring + CORDIC derot (-dphi_total) + optional 0x07A5 tag + async FIFO burst push / paced return"]
        MUX{"Output Mux (OFDM_GATE_EN)"}
        RX_FIR["rx_fir_decimator -> RX DMA"]

        ADC --> DFE_RX
        DFE_RX -->|"rx_pipe_i/q"| STF
        DFE_RX -->|"rx_pipe_i/q"| DLY18
        DFE_RX -->|"0 (reset default): bit-exact bypass / dfe_rf"| MUX
        STF -->|"stf_corr"| CCORDIC
        CCORDIC --> LTS
        LTS -->|"fine_corr"| FCORDIC
        DLY18 --> FGATE
        FCORDIC -->|"frame_trig_pulse + lookback_adj"| FGATE
        FGATE -->|"1: gated IQ / 0x07A5 tag / FFT / X_eq / 0x0FD4+PSDU"| MUX
        MUX --> RX_FIR
    end

    subgraph DEC["100 MHz Full IEEE 802.11a/g Hardware Decoder (s_axi_aclk)"]
        AFIFO_IN["u_rx_to_dec_fifo (ofdm_async_fifo 1024x36 BRAM, l_clk -> s_axi_aclk)"]
        CPSTRIP["ofdm_rx_decoder: CP Strip (T1/T2 0 CP, L-SIG/DATA 16+/-1 CP slip)"]
        FFT["ofdm_fft_sdf: 64-pt R2^2SDF FFT (1/64 scaling, pipelined reord_ram)"]
        EQ["ofdm_chan_eq: T1/T2 ZF Equalizer + 4-pilot CPE + Type-II SFO Slope/Slip (Q3.12 X_eq)"]
        DEMAP["ofdm_demap_deint: 6..54 Mbps Soft-LLR Demapper + Deinterleaver + Depuncturer"]
        VIT["ofdm_viterbi_k7: 64-state K=7 ACS + 2-RAMB36 Sliding-Window Traceback"]
        FCS["ofdm_descram_fcs: L-SIG Parser + Self-Sync Descrambler + IEEE CRC-32"]
        MBOX["4-slot x 512-word (2 KiB/slot) Packet Ring BRAM @ 0x800..0xFFC"]
        AFIFO_OUT["u_dec_to_rx_fifo (ofdm_async_fifo 1024x36 BRAM, s_axi_aclk -> l_clk)"]

        FGATE -->|"T1[0]-aligned CFO-derotated burst"| AFIFO_IN
        AFIFO_IN --> CPSTRIP --> FFT --> EQ --> DEMAP --> VIT --> FCS --> MBOX
        CPSTRIP -. "strm_mode=00+fft / 01 X_eq / 10 0x0FD4+PSDU" .-> AFIFO_OUT --> FGATE
    end

    subgraph TX["TX Ch0 Datapath (l_clk, up to 250 MHz)"]
        TX_IN["tx_fir_interpolator ch0 (16-bit signed I/Q @ l_clk)"]
        DFE_TX["dfe_tx_cfr_ramp -> dfe_pwr_meter (17 l_clk active & TX_BYPASS=1)"]
        DAC["axi_ad9361 DAC ch0 (dac_data_i0/q0)"]
        TX_IN --> DFE_TX --> DAC
    end

    subgraph CTRL["Control, Telemetry & Packet Mailbox"]
        PS7["sys_ps7 M_AXI_GP0 @ 0x43C00000 (100 MHz, 4 KiB)"]
        CSR["ofdm_phy_csr AXI4-Lite @ 100 MHz s_axi_aclk <-> l_clk CDC"]
        PS7 <-->|"AXI4-Lite (l_clk=0 safe)"| CSR
        CSR <-->|"1-cycle sync BRAM read (0x800..0xFFC) + 0x74..0x84"| MBOX
    end

    CSR -. "Closed-loop toggle CDC" .-> DFE_RX
    CSR -. "Closed-loop toggle CDC" .-> FGATE
    CSR -. "Closed-loop toggle CDC" .-> DFE_TX
```

### Reset compatibility, passive hardware decoding, and DMA streaming modes

Out of reset (`CTRL = 0x00000083`, `OFDM_CTRL = 0x00000901`), `RX_BYPASS = 1`, `TX_BYPASS = 1`,
`ofdm_mon_en = 1`, `ofdm_gate_en = 0`, `dec_en = 1`, `strm_mode = 2'b00`, and `sfo_track_en = 1`. In this state:
- The RX and TX data planes remain 100% bit-exact with `bypass` (and inherit all `dfe_rf` v2.1
  DC-blocker, 2x2 IQ compensation, Polar CFR, burst ramp, and EWMA power telemetry features).
- Meanwhile, `ofdm_stf_sync`, `u_coarse_cordic`, `ofdm_lts_corr`, and `u_fine_cordic` passively
  monitor the RX stream, populate `OFDM_STATUS`, `OFDM_STF_CNT`, `OFDM_LTS_CNT`, `OFDM_HE_CNT`,
  and `OFDM_LAST_CFO`, and `ofdm_frame_gate` pushes `T1[0]`-aligned CFO-derotated bursts into
  `u_rx_to_dec_fifo` so the 100 MHz `ofdm_rx_decoder` hardware-decodes incoming 6..54 Mbps
  frames into `OFDM_LSIG_CNT` / `OFDM_FCS_OK_CNT` / `OFDM_FCS_BAD_CNT` and the `0x800` mailbox
  without modifying RX DMA samples (`OFDM_OUT_SMP_CNT` stays `0`).
- When `OFDM_CTRL[1] (ofdm_gate_en) = 1`, `rx_out_valid_i0/q0` only asserts while `ofdm_frame_gate`
  drains a triggered window paced strictly by `in_valid` (dropping idle noise):
  - `strm_mode = 2'b00, out_fft_en = 0`: gated raw or CFO-derotated 12-bit IQ (with optional `0x07A5` 4-word tag).
  - `strm_mode = 2'b00, out_fft_en = 1`: 64-pt `ofdm_fft_sdf` frequency bins from the 100 MHz decoder (`u_dec_to_rx_fifo`).
  - `strm_mode = 2'b01`: equalized Q3.12 constellation `X_eq` (`48` data subcarriers per L-SIG/DATA symbol).
  - `strm_mode = 2'b10`: hardware-decoded packet stream (`0x0FD4` header word 0, `{4'd0, psdu_len[11:0], pkt_seq[15:0]}` word 1, and `ceil(psdu_len/4)` 32-bit LE PSDU words).

### Pipeline latencies, channel alignment & limits

- **Slot bypass / DFE pipeline latencies (`l_clk`)**: **7 `l_clk` cycles** on RX and **17 `l_clk` cycles** on TX — constant across both active DFE DSP and `RX_BYPASS=1` / `TX_BYPASS=1` (when `ofdm_gate_en=0`).
- **Channel alignment**: Only channel 0 (`i0/q0`) passes through `user_slot_0`. In `ofdm_phy`, `boards/plutosky_7020/system_bd.tcl` ties `cpack/enable_2..3` (ch1) to `GND` to enforce single-channel capture and prevent ch0/ch1 skew.
- **PSDU length cap**: `4..2044` bytes (`ofdm_descram_fcs.v`: `cand_len >= 12'd4 && cand_len <= 12'd2044`), matching the 2 KiB (`2048 B` = `2044 B` PSDU + `4 B` IEEE CRC-32 FCS) per-slot mailbox capacity.
- **`pre_ltf_samples` / ring-buffer limit**: `ofdm_frame_gate` uses a `1024`-sample BRAM ring (`BUF_DEPTH = 1024`) and clamps `pre_ltf_samples + lookback_adj` to `1016` samples (safe `pre_ltf_samples <= 800`); exceeding the limit latches overflow flag `OFDM_STATUS[20]` (cleared by `STAT_CTRL[0]`).
- `ofdm_stf_sync`: **17 `clk` cycles** from triggering `in_valid` sample to `stf_det_pulse` /
  `stf_corr_{re,im}` / `he_rlsig_pulse`.
- `ofdm_cordic20`: **30 `clk` cycles** iterative 2-subcycle vectoring when `VEC_ITERATIVE=1`
  (`u_coarse_cordic` / `u_fine_cordic`, saving LUTs for 250 MHz closure; unrolled `VEC_ITERATIVE=0`
  is **16 `clk` cycles**, 20-bit BAM where `2^20 = 2*pi`, `+` for `+vec_y, +vec_x`);
  **18 `clk` cycles** NCO + rotation (`rot_in_valid -> rot_out_valid`, matched across `rot_bypass=0` and `rot_bypass=1`).
- `ofdm_lts_corr`: **24 `clk` cycles + 7 `in_valid` samples** (`W_PK=8` peak argmax window)
  after `T2[63]` `in_valid`. Dynamically outputs `lts_lookback_to_t1` counted in `in_valid`
  samples back to `T1[0]`.
- `user_slot_ofdm_phy`: holds a matching `COARSE_ROT_LAT = 18` `clk` raw IQ delay line so
  `ofdm_frame_gate.wr_ptr` advances on the exact cycle `u_lts_corr.in_valid` advances, and
  tracks `lookback_adj_reg` across `u_fine_cordic` so bursts pushed into `u_rx_to_dec_fifo`
  always begin strictly at `T1[0]`, independent of `cfg_pre_samples`.

### 4-word frame tag header (`OFDM_CTRL[4] = 1`)

When `ofdm_tag_en = 1` and `ofdm_gate_en = 1`, `ofdm_frame_gate` prepends 4 complex 16-bit IQ
samples before the drained packet samples (`OFDM_OUT_SMP_CNT` increments by `4 + payload_words`):

| Word | `I[15:0]` | `Q[15:0]` |
|---|---|---|
| `0` | `16'h07A5` (magic) | `{10'd0, strm_mode[1:0], out_fft_en, cfo_comp_en, 1'b1, he_rlsig_flag}` |
| `1` | `dphi_total_bam20[15:0]` | `{{12{dphi_total_bam20[19]}}, dphi_total_bam20[19:16]}` |
| `2` | `lts_peak_score[15:0]` | `frame_seq_cnt[15:0]` |
| `3` | `cfg_frame_samples[15:0]` | `{6'd0, cfg_pre_samples[9:0]}` |

## Wi-Fi 6 (`802.11ax`) `RL-SIG` & 256-FFT parameterization

- **Wi-Fi 6 `RL-SIG` detector (`ofdm_stf_sync`, `LAG_RLSIG = 80`)**: When `OFDM_CTRL[5]`
  (`ofdm_he_detect_en`, reset `0`) is enabled, `ofdm_stf_sync` evaluates lag-80 autocorrelation
  across `[70..165]` valid samples post-LTS (spanning `L-SIG` and `RL-SIG`). Eight consecutive
  hits satisfying `16 * |C_rlsig| >= sc_thresh_num * E_rlsig` and `E_rlsig >= pwr_floor` assert
  `he_rlsig_flag` (`OFDM_STATUS[3]`) and increment `OFDM_HE_CNT`.
- **Parameterized Radix-2^2 SDF FFT (`ofdm_fft_sdf`)**: Pure Verilog-2001 streaming FFT with
  `1/N` per-stage convergent scaling, 6-stage pipelined Q1.14 quarter-wave DSP48E1 twiddle
  multipliers, and a pipelined ping-pong bit-reversal reorder buffer (`sc_i_r/sc_q_r` -> `reord_ram`).
  `LOG2_N=6` (64-pt) is active inside the 100 MHz `ofdm_rx_decoder` (`-63.05 dB` EVM);
  `LOG2_N=8` (256-pt) is verified standalone (`-50.92 dB` EVM).

## Closed-loop CDC & AXI hang immunity

`ofdm_phy_csr` preserves the `dfe_rf` v2.1 `s_axi_aclk` <-> `l_clk` closed-loop toggle
handshake (`cfg_req_tog_reg`, `clr_req_tog_reg`, `snap_req_tog_reg`) with
`(* KEEP = "TRUE", DONT_TOUCH = "TRUE" *)` on all `lclk_*` outputs, and adds dual-clock
Gray-coded BRAM async FIFOs (`u_rx_to_dec_fifo`, `u_dec_to_rx_fifo` with pre-registered `+1`
Gray pointers) plus 2-FF completion toggle synchronizers (`dec_burst_done_tog`, `dec_strm_done_tog`).
`0x74..0x84` telemetry and `0x800..0xFFC` packet mailbox reads execute purely on `s_axi_aclk`,
so stopping `l_clk` at `0 Hz` never stalls AXI4-Lite transactions. Shared `user_slot_0` CDC
paths are constrained in [`rtl/user_slot/user_slot_cdc.xdc`](../rtl/user_slot/user_slot_cdc.xdc)
and `ofdm_phy`-specific async-FIFO / decoder CDC constraints live in
[`rtl/ofdm_phy/ofdm_phy_cdc.xdc`](../rtl/ofdm_phy/ofdm_phy_cdc.xdc) with **0** `user_slot_0`
Critical/Unsafe/Unknown CDC endpoints in `fpga_platform_cdc.rpt`.

## Register map (`0x43C00000`, 4 KiB window)

Registers `0x00..0x4C` are identical to [`dfe-rf-slot.md`](dfe-rf-slot.md) (`STATUS[0]` `l_clk_alive` is a self-clearing heartbeat watchdog that clears if `l_clk` stalls ≥ 512 `s_axi_aclk` cycles) except `VERSION`:

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| `0x00` | `MAGIC_ID` | RO | `0x44464531` | ASCII `"DFE1"` |
| `0x04` | `VERSION` | RO | `0x00040202` | Major `0x0004`, minor `0x02`, profile `0x02` (`ofdm_phy` v4.2) |
| `0x08` | `SCRATCH` | RW | `0x00000000` | General-purpose 32-bit scratch register |
| `0x0C` | `CTRL` | RW | `0x00000083` | `dfe_rf` v2.1 control (`[0]` `RX_BYPASS`, `[1]` `TX_BYPASS`, `[2]` `RX_DC_EN`, `[3]` `TX_CLIP_EN`, `[7:4]` `RX_DC_SHIFT`, `[8]` `RX_IQ_EN`, `[9]` `TX_CFR_MODE`, `[10]` `TX_GATE_EN`, `[11]` `TX_BURST_MUTE`) |
| `0x10..0x4C` | `TX_CLIP_THRESH..TX_RAMP_STEP` | RW/RO/WO | same as `dfe_rf` | Preserved `dfe_rf` v2.1 clip thresholds, `STAT_CTRL` (`0x18` bit0 also clears decoder counters, `OFDM_STATUS[20]`, & packet ring), `STATUS`, peak/clip/DC/sample/power telemetry, IQ comp, and TX ramp step |
| `0x50` | `OFDM_CTRL` | RW | `0x00000901` | `[0]` `ofdm_mon_en`, `[1]` `ofdm_gate_en`, `[2]` `ofdm_cfo_comp_en`, `[3]` `ofdm_out_fft_en`, `[4]` `ofdm_tag_en`, `[5]` `ofdm_he_detect_en`, `[7:6]` `fft_size_sel`, `[8]` `dec_en` (reset `1`), `[10:9]` `strm_mode` (`00`=IQ/FFT, `01`=equalized Q3.12 `X_eq`, `10`=decoded `0x0FD4`+PSDU), `[11]` `sfo_track_en` (reset `1`: Type-II SFO + CP slip; `0`=v4.1 CPE-only) |
| `0x54` | `OFDM_THRESH` | RW | `0x0040100B` | `[7:0]` `sc_thresh_num` (`11`, `11/16 = 0.6875`), `[15:8]` `min_plateau` (`16`), `[31:16]` `pwr_floor` (`64`) |
| `0x58` | `OFDM_FRAME_CFG` | RW | `0x00A00320` | `[15:0]` `frame_samples` (`800`), `[25:16]` `pre_ltf_samples` (`160`, safe `<= 800`; `pre_ltf_samples + lookback_adj` clamped to `1016`) |
| `0x5C` | `OFDM_STATUS` | RO | `0x00000000` | `{11'd0, pre_ltf_ring_ovf [20], last_lts_score[15:0] [19:4], last_he_rlsig_flag [3], gate_busy [2], lts_locked [1], stf_active [0]}` |
| `0x60` | `OFDM_STF_CNT` | RO | `0x00000000` | Saturating STF detection counter (cleared via `STAT_CTRL[0]`) |
| `0x64` | `OFDM_LTS_CNT` | RO | `0x00000000` | Saturating LTS twin-peak detection counter |
| `0x68` | `OFDM_HE_CNT` | RO | `0x00000000` | Saturating Wi-Fi 6 `RL-SIG` detection counter |
| `0x6C` | `OFDM_LAST_CFO` | RO | `0x00000000` | Sign-extended 20-bit `dphi_total_bam20` (`f_cfo_hz = dphi * fs_hz / 2^20`, e.g. `+80 kHz @ 20 MSPS` -> `0x00001062`) |
| `0x70` | `OFDM_OUT_SMP_CNT` | RO | `0x00000000` | Total gated output samples emitted to RX DMA path (`0` when `ofdm_gate_en=0`) |
| `0x74` | `OFDM_LSIG_CNT` | RO | `0x00000000` | Valid L-SIG header decode counter (`s_axi_aclk`) |
| `0x78` | `OFDM_FCS_OK_CNT` | RO | `0x00000000` | Hardware-decoded packet counter incrementing only on `service_ok && fcs_ok` (`SERVICE == 0 && CRC-32 OK`) |
| `0x7C` | `OFDM_FCS_BAD_CNT` | RO | `0x00000000` | Failed CRC-32 FCS or non-zero `SERVICE` packet counter |
| `0x80` | `OFDM_LAST_SIG` | RO | `0x00000000` | `{last_fcs_ok [31], last_he_flag [30], 2'd0, last_rate_code [27:24], 12'd0, last_psdu_len [11:0]}` |
| `0x84` | `OFDM_PKT_FIFO_STATUS` | RO / W1P | `0x00000000` | Read: `{cur_fcs_ok [31], cur_he_flag [30], 2'd0, cur_rate_code [27:24], pkt_overflow [23], pkt_avail_cnt[2:0] [22:20], 8'd0, cur_psdu_len [11:0]}`. Write bit `[0]=1`: pop head packet slot (`pkt_pop_pulse`). |
| `0x88` | `OFDM_SFO_STATUS` | RO | `0x00000000` | `{total_slips[7:0] [31:24], last_net_slips[7:0] signed [23:16], last_omega_q26[15:0] signed [15:0]}` (per-symbol Q20.6 BAM20 drift rate; `ppm_est = last_omega_q26 * 1e6 / (80 * 2^20)`) |
| `0x90` | `OFDM_TX_CTRL` (`v5.0`) | RW | `0x04005D24` | `[0]` `tx_phy_en`, `[1]` `tx_start` (W1P), `[5:2]` `tx_rate_code` (`0x5`=72M), `[14:8]` `tx_scram_seed` (`0x5D`), `[27:16]` `tx_gain_q10` (`1024=1.0x`) |
| `0x94` | `OFDM_TX_LEN` (`v5.0`) | RW | `0x02000044` | `[11:0]` `tx_psdu_len` (`4..2044` incl. 4B FCS), `[27:16]` `tx_inter_gap` (`64..4095`) |
| `0x98` | `OFDM_TX_STATUS` (`v5.0`) | RO | `0x00000000` | `[0]` `tx_busy`, `[1]` `tx_fifo_afull`, `[31:16]` `tx_pkt_done_cnt` |
| `0xA0` | `OFDM_MIMO_CTRL` (`v5.1`) | RW | `0x00000001` | `[1:0]` `mimo_mode` (`0`=SISO `ch0`, `1`=`1x2` MRC, `2`=`2x2` Alamouti), `[2]` `rx1_dc_en`, `[3]` `rx1_iq_en` |
| `0xA4` | `OFDM_RX1_PWR_AVG` (`v5.1`) | RO | `0x00000000` | Ch1 post-DFE EWMA power |
| `0xA8` | `OFDM_MIMO_SNR_STATUS` (`v5.1`) | RO | `0x00000000` | `{last_mrc_gain_q8[31:16], ch1_h_pwr_avg[15:0]}` |
| `0xAC..0xB0` | `RX1_IQ_GAIN_PHS/Q` (`v5.1`) | RW | `0x00004000` | Ch1 Q2.14 RX IQ imbalance compensation (`phase_c`/`gain_i`, `gain_q`) |
| `0x800..0xFFC` | `PKT_MAILBOX[0..511]` | RO/RW | — | Reads: head RX slot 32-bit LE PSDU word; writes (`v5.0`): TX PSDU BRAM words |

Note for standalone PL TX (`ofdm_trx_siso` without `libiio` TX DMA): boot defaults leave `axi_ad9361` DAC ch0 `REG_CHAN_CNTRL_7` (`DAC_DDS_SEL`) at `0` (DDS); write `devmem 0x79024418 32 2; devmem 0x79024458 32 2` so `axi_ad9361` routes `user_slot_0/tx_out_data_{i0,q0}` to the DAC.

## Measured verification results

- **Simulation (`TC-OFDM-SIM-01..20`, `projects/fpga-platform/tests/sim/run-sim-ofdm.sh`, v4.2 `2026-12-05`)**: **20/20 PASS** (including Type-II SFO + `omega_q26` on 1500 B `54 Mbps` `+-50 ppm` `TC-OFDM-SIM-18`, 800 B `6 Mbps` `+-150 ppm` multi-slip `>=2` slips `TC-OFDM-SIM-19`, `sfo_track_en=0` FAIL vs `sfo_track_en=1` PASS `TC-OFDM-SIM-20`, all-rate + openofdm + SFO `tv_manifest.txt` 21-vector consumer `TC-OFDM-SIM-15`, CSI LLR deep-notch test `TC-OFDM-SIM-16`, `close_only=1` abort recovery `TC-OFDM-SIM-17`, pop-during-dropped-decode `TC-OFDM-SIM-13`, `SERVICE!=0` valid-CRC rejection `TC-OFDM-SIM-14`, `OFDM_LAST_CFO = 0x00001062` / `79994.2 Hz`, Python `refdec/validate_frames.py` `fcs_ok=True` on gated dumps, `strm_mode=10`/`01`/`out_fft_en=1`, and `ofdm_fft_sdf` 64-pt EVM `-63.58 dB`). Regressions: `run-sim.sh` **8/8 PASS**, `ofdm-link sim` **12/12 PASS**.
- **Vivado 2026.1 implementation (`plutosky_7020 / ofdm_phy`, `VERSION=0x00040202`, `2026-12-05`)**:
  - Timing (`timing_impl.log`, directives `ExploreWithRemap` / `Explore` / `AggressiveExplore` route+post-route): `no_clock=0`, `unconstrained_internal_endpoints=0`, **WNS = `+0.016 ns`**, **TNS = `0.000 ns`** (`0/137624`), **WHS = `+0.015 ns`**, **THS = `0.000 ns`** (`0/136902`), **WPWS = `+0.264 ns`**, **TPWS = `0.000 ns`** (`0/57337`) (`rx_clk` 250 MHz: WNS `+0.016 ns`, WHS `+0.015 ns`, WPWS `+0.728 ns`; `clk_fpga_0` 100 MHz: WNS `+0.186 ns`, WHS `+0.039 ns`, WPWS `+3.870 ns`; `clk_fpga_1` 200 MHz: WNS `+3.700 ns`; inter-clock `rx_clk->clk_fpga_0`: `+1.948 ns`, `clk_fpga_0->rx_clk`: `+0.573 ns`).
  - Bus skew (`fpga_platform_bus_skew.rpt`, req `<= 4.000 ns`): `u_rx_to_dec_fifo` `wr_gray` `1.025 ns` / `rd_gray` `0.851 ns`; `u_dec_to_rx_fifo` `wr_gray` `0.817 ns` / `rd_gray` `0.948 ns` (4/4 met, slacks `2.975..3.183 ns`).
  - CDC (`fpga_platform_cdc.rpt`, `vivado-build.log`): `No ASYNC_REG = 0` across all `2,788` chip-wide endpoints (whole-design summary shows `643/645` `rx_clk->clk_fpga_0` Safe [0 Unsafe, 2 Unknown] and `2074/2140` `clk_fpga_0->rx_clk` Safe [12 Unsafe, 54 Unknown] from ADI base DMAs/IPs); `impl_1` loaded `user_slot_cdc.xdc` + `ofdm_phy_cdc.xdc` with `0` XDC match warnings and `0` new `user_slot_0` CDC crossings in v4.2.
  - Utilization: chip post-route (`resource_utilization.csv`) **`39,089` LUT (`73.48%`)**, **`53,318` FF (`50.11%`)**, **`10` BRAM tiles (`7.14%`)**, **`149` DSP48E1 (`67.73%`)**, `1,120` control sets; `system_user_slot_0_0` synth **`26,804` LUT (`50.38%`)**, **`31,208` FF (`29.33%`)**, **`8` BRAM tiles (`7 RAMB36E1 + 2 RAMB18E1`, `5.71%`)**, **`77` DSP48E1 (`35.00%`)**, `569` control sets. `release/system_top.bit.bin`: `2,534,880` bytes.
- **Live PlutoSky 7020 hardware (`192.168.5.200` & `192.168.5.201`, v4.2 `0x00040202`, `2026-12-05`)**:
  - **`.200` PASS**: `TC-HW-01` `5/5`, `TC-HW-02` `4/4` (`9.02.b`), `TC-HW-07` `8/8` (`VER=0x00040202`, `OFDM_CTRL=0x00000901`), `TC-HW-04` `0` bit errors / `101,606,784` bits; `tc-hw-ofdm-phy.py` @ `20 MSPS` (`idle` `out_smp_cnt=0`, `24 Mbps` gated `fcs_ok_cnt=1954`, `fcs_bad_cnt=0`, `psdu_match=true`, `pop_ok=true`, `gate_duty_ratio=0.0262`; passive `12 Mbps` `out_smp_cnt=0`, `fcs_ok_cnt=985`, `psdu_match=true`; Wi-Fi 6 `RL-SIG` `he_cnt=991`).
  - **`.201` PASS**: `TC-HW-01` `5/5`, `TC-HW-02` `4/4` (`9.02.b`), `TC-HW-07` `8/8`, `TC-HW-04` `0` bit errors / `101,606,784` bits; `tc-hw-ofdm-phy.py` @ `20 MSPS` (`24 Mbps` `fcs_ok_cnt=1968`, `fcs_bad_cnt=0`, `psdu_match=true`, `pop_ok=true`, `gate_duty_ratio=0.0261`; passive `12 Mbps` `out_smp_cnt=0`, `fcs_ok_cnt=991`, `psdu_match=true`; Wi-Fi 6 `he_cnt=991`; note an initial `.201` `tc-hw-ofdm-phy.py` run had `hw_decoder` `1968/1968` OK with host `decoded_ok=false` from an untagged DMA split and passed cleanly on immediate rerun).
  - **Closed-loop RX I/Q calibration (`calibrate-rx-iq.py`)**: digital loopback `236.79->237.50 dB` (`.200`) and `232.57->235.84 dB` (`.201`); live 2-board analog RF mixer CW (`2.495 GHz`, `4 MSPS`, `.201 -> .200`) IRR `53.88->57.97 dB` (`+4.10 dB`, AD9363 QEC on) and `72.35->75.63 dB` (`+3.28 dB`, QEC tracking off).
  - **Stage 4 2-board OTA SFO A/B (`OFDM_CTRL[11]` `0` vs `1`, `.201 TX -> .200 RX`, `2.495 GHz`, `output/fpga-platform/hw-logs/ota_v42_ab_results.json`)**:
    - Natural crystal offset (`10 MSPS` `6/12/24/36 Mbps 1500B`, `6M 2000B`, `20 MSPS` `24/54M 1500B`): `0x88` tracks `-0.55..-11.83 ppm`; `20 MSPS 54 Mbps 1500B` improved HW `10/15 -> 12/15` (`host 9/15 -> 13/15`, `EVM -26.24 dB`), and `10 MSPS 6M 2000B` improved host `8/10 -> 10/10`.
    - Worst-case `+40 ppm @ 36 Mbps 1500B` (`10 MSPS`): HW FCS OK **`0/15 -> 14/15`** (`sfo_ppm_est=+41.94`). `-40 ppm @ 54 Mbps 1500B` (`10 MSPS`): **`0/15 -> 15/15`** (`-38.48 ppm`, `EVM -28.30 dB`). `+40 ppm @ 54 Mbps 1500B` (`20 MSPS`): **`0/15 -> 12/15`** (`+41.41 ppm`).
    - Multi-slip `+100 ppm @ 6 Mbps 1200B`: **`0/12 -> 12/12`** (`sfo_total_slips=36`, `last_net_slips=-3`, `+104.83 ppm`). `-100 ppm @ 12 Mbps 1200B`: **`0/12 -> 12/12`** (`sfo_total_slips=26`, `last_net_slips=+2`, `-110.94 ppm`).
  - **End-to-end 256 KiB OTA file transfer & standalone Cortex-A9 daemon (`2.495 GHz`, `10 MSPS`)**: `262,144 B` at `24 Mbps` transferred in `2.323 s` (**`902.7 kbps`**, `sha256_match=true`, HW `lsig_cnt=353`, `fcs_ok_cnt=352`, `fcs_bad_cnt=1`, `sfo_ppm_est=-3.08`). Static ARM `pluto_ofdm_rx_daemon` on `.200` (zero host RX IIO DMA) decoded **`10/10`** live OTA packets across `6, 12, 24, 36, 54 Mbps` (`4,800 B`, `10/10` byte-exact PSDUs). (Prior `v4.0 0x00040002` baseline on `2026-12-04` also passed 4/4 OTA rates and `567.7 kbps`.)
- **`ofdm_trx_siso` v5.0 (`0x00050002`, `2026-12-05`):**
  - **Sim + Vivado 2026.1:** `run-sim-ofdm.sh` **`24/24` PASS** (`TC-OFDM-SIM-01..24`, `validate_frames.py` `5/5`, Octave `qam256_research.m`); Vivado **WNS `+0.047 ns`**, **WHS `+0.040 ns`**, TNS/THS `0.000 ns`, `41,522` LUT (`78.05%`), `55,739` FF (`52.39%`), `13.5` BRAM (`9.64%`), `163` DSP (`74.09%`), `system_top.bit.bin` `2,547,660` bytes.
  - **Live HW `.200`/`.201`:** `TC-HW-07` `8/8` & `tc-hw-ofdm-phy.py` PASS both boards; 20 MSPS digital loopback on `.200` (`DAC_DDS_SEL=2`: `0x79024418=2, 0x79024458=2`) **`180/180`** byte-exact (`20/20` at each of `6, 9, 12, 18, 24, 36, 48, 54, 72 Mbps`); 100% standalone `.201 -> .200` RF OTA (`2.495 GHz`, zero host DMA): `10 MSPS` (`10/35 dB`) `6..54 Mbps` **`50/50`**, `72 Mbps` **`47/50`**; `20 MSPS` (`14/30 dB`) `54 Mbps` **`50/50`**, `72 Mbps` **`48/50`** (`OfdmBurstRx` `mean_evm_pct = 6.052%` / `-24.36 dB`); `256 KiB` `OFTA` SHA-256 exact **`4,716.3 kbps`** (`20M 54M`, `0.445 s`) & **`3,075.5 kbps`** (`20M 72M`, `0.682 s`); Test 3B.3 `20M 54M` video UDP forwarding sent **`4,874`** OVID pkts (`5,646,012 B`, `udp_errors=0`) from `.200`, blocked on host `enp1s0:9900` by `/etc/nftables.conf` (`rx_frames_ok=0`).
- **`ofdm_rx_mimo` v5.1 (`0x00050103`, `2026-12-05`):**
  - **Sim + Vivado 2026.1:** `run-sim-mimo.sh` **`7/7` PASS** (`TC-MIMO-01..07`); Vivado **WNS `+0.013 ns`**, **WHS `+0.041 ns`**, TNS/THS `0.000 ns`, `39,403` LUT (`74.07%`), `49,778` FF (`46.78%`), `18` BRAM (`12.86%`), `183` DSP (`83.18%`), `system_top.bit.bin` `2,542,536` bytes.
  - **Live HW `.200`:** `TC-HW-07` `8/8` PASS; 20 MSPS 2R2T loopback **11/11** cases (`110/110` byte-exact across `SISO`, `1x2 MRC` `+2.87 / +3.0 dB`, `ch1`-only deep-fade recovery `0/10 -> 10/10`, `2x2 Alamouti` `6/24/54 Mbps`); 2-board live RF OTA (`.201` `ofdm_trx_siso` -> `.200` `ofdm_rx_mimo`, `2.495 GHz`, `20 MSPS`, `14/30 dB`): `24 & 54 Mbps` **`50/50`**, `0` bad FCS, with **`+1.78 dB`** (`24M`) and **`+1.65 dB`** (`54M`) live MRC diversity gain (`0xA8`).

## Build, simulation, and CLI / GUI usage

```bash
# 1. Phase C3 RTL simulation (20/20) + Octave test vectors + Python 802.11 FCS decode
projects/fpga-platform/tests/sim/run-sim-ofdm.sh

# 2. Full Vivado 2026.1 synthesis + implementation + .bit.bin packaging (auto-throttled)
projects/fpga-platform/scripts/build.sh plutosky_7020 ofdm_phy && \
  projects/fpga-platform/scripts/package-boot.sh \
    output/fpga-platform/plutosky_7020-ofdm_phy \
    output/fpga-platform/plutosky_7020-ofdm_phy/release

# 3. Runtime-load onto live PlutoSky 7020 boards via FPGA manager
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh \
  output/fpga-platform/plutosky_7020-ofdm_phy/release/system_top.bit.bin
BOARD_IP=192.168.5.201 projects/fpga-platform/scripts/load-bypass-fpga.sh \
  output/fpga-platform/plutosky_7020-ofdm_phy/release/system_top.bit.bin

# 4. Run live 20 MSPS internal-loopback OFDM PHY v4.2 + 0x800 mailbox + 0x88 SFO verification
python3 projects/fpga-platform/tests/hw/tc-hw-ofdm-phy.py --board-ip 192.168.5.200

# 5. Live telemetry & control in stage_monitor.py
#    Open the "FPGA & RF HW" tab in projects/ofdm-link/rf-demos/qpsk-live-video/stage_monitor.py
#
# Quick devmem examples:
#   Reset-default passive monitor + 100 MHz HW decode + SFO tracking (bypass DMA path unchanged):
#     devmem 0x43C00050 32 0x00000901
#   Enable packet-gated DMA + CFO derotation + 4-word tag + HW decode + SFO tracking:
#     devmem 0x43C00050 32 0x00000917
#   Stream decoded 0x0FD4 + PSDU words over RX DMA:
#     devmem 0x43C00050 32 0x00000D07
#   Read head packet status, SFO status, & first 32-bit LE PSDU word from 0x800 mailbox, then pop:
#     devmem 0x43C00084 && devmem 0x43C00088 && devmem 0x43C00800 && devmem 0x43C00084 32 0x1
```
