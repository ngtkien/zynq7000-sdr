`timescale 1ns/1ps
// IEEE 802.11a/g K=7 64-state soft-decision Viterbi decoder (100 MHz, 1 trellis step/clk).
// - Generator polynomials (LSB-newest register convention):
//     reg7 = {state[5:0], b}, next = reg7[5:0], g0 = ^(reg7 & 7'o155), g1 = ^(reg7 & 7'o117).
// - Soft LLR input range: signed 4-bit [-7..+7] (+ = bit 1, - = bit 0, 0 = erasure; -8 clamped to -7).
// - Compact 9-bit path metrics (PM_INF=256, max spread 6*28=168) with zero-LUT bit-8 rescaling.
// - 4-bank x 64-step x 64-bit survivor RAM in 2 RAMB36E1 BRAMs (even/odd rows, 2 steps/clk TB).
// - L-SIG mode (in_is_lsig=1): exact traceback from state 0 on in_blk_last (24 bits, ascending order).
// - DATA mode (in_is_lsig=0): 64-step sliding-window traceback (flushing final <= 128 steps from
//   argmin(pm) on in_blk_last), streaming bits in ascending time order via pure shift registers.
module ofdm_viterbi_k7 (
  input  wire               clk,
  input  wire               rst,
  input  wire               pkt_start,
  input  wire               in_valid,
  input  wire               in_blk_start,
  input  wire               in_blk_last,
  input  wire               in_is_lsig,
  input  wire signed [3:0]  in_llr0,
  input  wire signed [3:0]  in_llr1,
  output reg                out_valid,
  output reg                out_blk_start,
  output reg                out_blk_last,
  output reg                out_is_lsig,
  output reg                out_bit
);

  // -------------------------------------------------------------------------
  // 1. Branch metric computation (unsigned [0..28] per step)
  // -------------------------------------------------------------------------
  wire signed [3:0] llr0_c = (in_llr0 == -4'sd8) ? -4'sd7 : in_llr0;
  wire signed [3:0] llr1_c = (in_llr1 == -4'sd8) ? -4'sd7 : in_llr1;

  wire signed [4:0] l0_ext = {llr0_c[3], llr0_c};
  wire signed [4:0] l1_ext = {llr1_c[3], llr1_c};

  wire signed [4:0] b0_exp0_s = 5'sd7 + l0_ext; // cost if expected bit == 0
  wire signed [4:0] b0_exp1_s = 5'sd7 - l0_ext; // cost if expected bit == 1
  wire signed [4:0] b1_exp0_s = 5'sd7 + l1_ext;
  wire signed [4:0] b1_exp1_s = 5'sd7 - l1_ext;

  wire [5:0] bm00 = {1'b0, b0_exp0_s} + {1'b0, b1_exp0_s};
  wire [5:0] bm01 = {1'b0, b0_exp0_s} + {1'b0, b1_exp1_s};
  wire [5:0] bm10 = {1'b0, b0_exp1_s} + {1'b0, b1_exp0_s};
  wire [5:0] bm11 = {1'b0, b0_exp1_s} + {1'b0, b1_exp1_s};

  function [5:0] pick_bm;
    input [1:0] exp_bits;
    input [5:0] f_bm00;
    input [5:0] f_bm01;
    input [5:0] f_bm10;
    input [5:0] f_bm11;
    begin
      case (exp_bits)
        2'b00:   pick_bm = f_bm00;
        2'b01:   pick_bm = f_bm01;
        2'b10:   pick_bm = f_bm10;
        default: pick_bm = f_bm11;
      endcase
    end
  endfunction

  // -------------------------------------------------------------------------
  // 2. 64-state ACS + zero-LUT bit-8 metric rescaling (9-bit PM)
  // -------------------------------------------------------------------------
  localparam [8:0] PM_INF = 9'd256;

  reg  [8:0]  pm [0:63];
  wire [63:0] ge_256_w;
  wire        do_norm_w;

  genvar s_i;
  generate
    for (s_i = 0; s_i < 64; s_i = s_i + 1) begin : gen_norm_chk
      assign ge_256_w[s_i] = pm[s_i][8];
    end
  endgenerate
  assign do_norm_w = (&ge_256_w) && !in_blk_start;

  wire [8:0]  pm_in   [0:63];
  wire [8:0]  pm_next [0:63];
  wire [63:0] surv_w;

  generate
    for (s_i = 0; s_i < 64; s_i = s_i + 1) begin : gen_pm_in
      localparam [8:0] INIT_VAL = (s_i == 0) ? 9'd0 : PM_INF;
      assign pm_in[s_i] = in_blk_start ? INIT_VAL :
                          {pm[s_i][8] & ~do_norm_w, pm[s_i][7:0]};
    end
  endgenerate

  genvar ns_i;
  generate
    for (ns_i = 0; ns_i < 64; ns_i = ns_i + 1) begin : gen_acs
      localparam [5:0] NS_U   = ns_i;
      localparam [5:0] PREV0  = {1'b0, NS_U[5:1]};
      localparam [5:0] PREV1  = {1'b1, NS_U[5:1]};
      localparam [6:0] REG7_0 = {1'b0, NS_U};
      localparam       G0_0   = ^(REG7_0 & 7'o155);
      localparam       G1_0   = ^(REG7_0 & 7'o117);
      localparam [1:0] EXP_0  = {G0_0, G1_0};
      localparam [1:0] EXP_1  = {~G0_0, ~G1_0};

      wire [8:0] m0   = pm_in[PREV0] + {3'd0, pick_bm(EXP_0, bm00, bm01, bm10, bm11)};
      wire [8:0] m1   = pm_in[PREV1] + {3'd0, pick_bm(EXP_1, bm00, bm01, bm10, bm11)};
      wire       win1 = (m1 < m0);

      assign surv_w[ns_i]  = win1;
      assign pm_next[ns_i] = win1 ? m1 : m0;
    end
  endgenerate

  // -------------------------------------------------------------------------
  // 3. 4-bank x 64-step x 64-bit survivor BRAM (even/odd split -> 2 RAMB36E1)
  // -------------------------------------------------------------------------
  (* ram_style = "block" *) reg [63:0] surv_even [0:127];
  (* ram_style = "block" *) reg [63:0] surv_odd  [0:127];

  reg  [1:0]  wr_bank;
  reg  [5:0]  wr_row;
  reg  [1:0]  wr_bank_cnt; // 0, 1, or >=2 full banks completed in current block
  reg         blk_is_lsig_r;

  wire [1:0]  eff_wr_bank  = pkt_start ? 2'd0 : wr_bank;
  wire [5:0]  eff_wr_row   = (pkt_start || in_blk_start) ? 6'd0 : wr_row;
  wire [1:0]  eff_bank_cnt = (pkt_start || in_blk_start) ? 2'd0 : wr_bank_cnt;
  wire        eff_is_lsig  = in_blk_start ? in_is_lsig : blk_is_lsig_r;

  reg  [63:0] surv_even_q;
  reg  [63:0] surv_odd_q;

  // Forward declarations for BRAM read address mux
  reg         arg_s2_v;
  reg         arg_s2_flush;
  reg  [1:0]  arg_s2_bank;
  reg  [6:0]  arg_s2_rows;
  reg         arg_s2_has_prev;
  reg         arg_s2_is_first;
  reg         arg_s2_is_lsig;

  reg  [1:0]  tb_state;
  reg         pend_v;
  reg         pend_flush;
  reg  [1:0]  pend_bank;
  reg  [6:0]  pend_rows;
  reg         pend_has_prev;
  reg         pend_is_first;
  reg         pend_is_lsig;
  reg  [5:0]  pend_st;

  reg  [1:0]  rd_bank_issue;
  reg  [6:0]  rd_rem_issue;
  reg  [6:0]  tb_rem_steps;
  reg         tb_has_prev_trace;
  reg         out_active;
  reg  [6:0]  out_rem;

  localparam [1:0] TB_IDLE     = 2'd0;
  localparam [1:0] TB_WARMUP   = 2'd1;
  localparam [1:0] TB_TRACE    = 2'd2;
  localparam [1:0] TB_WAIT_OUT = 2'd3;

  wire tb_phase_done_w = (tb_rem_steps <= 7'd2);
  wire tb_finishing_w  = (tb_state == TB_TRACE) && tb_phase_done_w && !tb_has_prev_trace &&
                         (!out_active || (out_rem == 7'd0));
  wire tb_accept_ready_w = (tb_state == TB_IDLE) || tb_finishing_w;
  wire launch_pend_w = tb_accept_ready_w && pend_v;
  wire launch_arg_w  = tb_accept_ready_w && !pend_v && arg_s2_v;
  wire rd_issue_en_w = launch_pend_w || launch_arg_w || (rd_rem_issue != 7'd0);

  wire [1:0] rd_bank_eff_w = launch_pend_w ? pend_bank :
                             launch_arg_w  ? arg_s2_bank : rd_bank_issue;
  wire [6:0] rd_rem_eff_w  = launch_pend_w ? pend_rows :
                             launch_arg_w  ? arg_s2_rows : rd_rem_issue;

  wire [5:0] rd_row1_w     = rd_rem_eff_w[5:0] - 6'd1; // valid for 1..64 -> 63..0
  wire [4:0] rd_even_idx_w = rd_row1_w[5:1];
  wire [4:0] rd_odd_idx_w  = rd_row1_w[0] ? rd_row1_w[5:1] : (rd_row1_w[5:1] - 5'd1);

  always @(posedge clk) begin
    if (in_valid) begin
      if (!eff_wr_row[0]) begin
        surv_even[{eff_wr_bank, eff_wr_row[5:1]}] <= surv_w;
      end else begin
        surv_odd[{eff_wr_bank, eff_wr_row[5:1]}] <= surv_w;
      end
    end
    if (rd_issue_en_w) begin
      surv_even_q <= surv_even[{rd_bank_eff_w, rd_even_idx_w}];
      surv_odd_q  <= surv_odd[{rd_bank_eff_w, rd_odd_idx_w}];
    end
  end

  // -------------------------------------------------------------------------
  // 4. 2-stage 64-to-1 argmin(pm) reduction (9-bit)
  // -------------------------------------------------------------------------
  reg         arg_s1_v;
  reg         arg_s1_flush;
  reg  [1:0]  arg_s1_bank;
  reg  [6:0]  arg_s1_rows;
  reg         arg_s1_has_prev;
  reg         arg_s1_is_first;
  reg         arg_s1_is_lsig;

  reg  [8:0]  grp_min_pm [0:7];
  reg  [5:0]  grp_min_st [0:7];

  wire [8:0]  s1_pm [0:7];
  wire [5:0]  s1_st [0:7];
  genvar g_i;
  generate
    for (g_i = 0; g_i < 8; g_i = g_i + 1) begin : gen_arg_s1
      localparam integer BASE = g_i * 8;
      wire [8:0] m01 = (pm[BASE+1] < pm[BASE+0]) ? pm[BASE+1] : pm[BASE+0];
      wire [5:0] i01 = (pm[BASE+1] < pm[BASE+0]) ? (BASE+1) : (BASE+0);
      wire [8:0] m23 = (pm[BASE+3] < pm[BASE+2]) ? pm[BASE+3] : pm[BASE+2];
      wire [5:0] i23 = (pm[BASE+3] < pm[BASE+2]) ? (BASE+3) : (BASE+2);
      wire [8:0] m45 = (pm[BASE+5] < pm[BASE+4]) ? pm[BASE+5] : pm[BASE+4];
      wire [5:0] i45 = (pm[BASE+5] < pm[BASE+4]) ? (BASE+5) : (BASE+4);
      wire [8:0] m67 = (pm[BASE+7] < pm[BASE+6]) ? pm[BASE+7] : pm[BASE+6];
      wire [5:0] i67 = (pm[BASE+7] < pm[BASE+6]) ? (BASE+7) : (BASE+6);

      wire [8:0] m03 = (m23 < m01) ? m23 : m01;
      wire [5:0] i03 = (m23 < m01) ? i23 : i01;
      wire [8:0] m47 = (m67 < m45) ? m67 : m45;
      wire [5:0] i47 = (m67 < m45) ? i67 : i45;

      assign s1_pm[g_i] = (m47 < m03) ? m47 : m03;
      assign s1_st[g_i] = (m47 < m03) ? i47 : i03;
    end
  endgenerate

  wire [8:0] s2_m01 = (grp_min_pm[1] < grp_min_pm[0]) ? grp_min_pm[1] : grp_min_pm[0];
  wire [5:0] s2_i01 = (grp_min_pm[1] < grp_min_pm[0]) ? grp_min_st[1] : grp_min_st[0];
  wire [8:0] s2_m23 = (grp_min_pm[3] < grp_min_pm[2]) ? grp_min_pm[3] : grp_min_pm[2];
  wire [5:0] s2_i23 = (grp_min_pm[3] < grp_min_pm[2]) ? grp_min_st[3] : grp_min_st[2];
  wire [8:0] s2_m45 = (grp_min_pm[5] < grp_min_pm[4]) ? grp_min_pm[5] : grp_min_pm[4];
  wire [5:0] s2_i45 = (grp_min_pm[5] < grp_min_pm[4]) ? grp_min_st[5] : grp_min_st[4];
  wire [8:0] s2_m67 = (grp_min_pm[7] < grp_min_pm[6]) ? grp_min_pm[7] : grp_min_pm[6];
  wire [5:0] s2_i67 = (grp_min_pm[7] < grp_min_pm[6]) ? grp_min_st[7] : grp_min_st[6];

  wire [8:0] s2_m03 = (s2_m23 < s2_m01) ? s2_m23 : s2_m01;
  wire [5:0] s2_i03 = (s2_m23 < s2_m01) ? s2_i23 : s2_i01;
  wire [8:0] s2_m47 = (s2_m67 < s2_m45) ? s2_m67 : s2_m45;
  wire [5:0] s2_i47 = (s2_m67 < s2_m45) ? s2_i67 : s2_i45;

  wire [5:0] best_st_w      = (s2_m47 < s2_m03) ? s2_i47 : s2_i03;
  wire [5:0] arg_start_st_w = arg_s2_is_lsig ? 6'd0 : best_st_w;

  // -------------------------------------------------------------------------
  // 5. Pipelined 2-step/clk Traceback FSM + Pure Shift-Reg Output Streamer
  // -------------------------------------------------------------------------
  reg          rd_has_prev_issue;
  reg  [1:0]   rd_prev_bank_issue;
  reg          tb_row1_odd_q;

  reg  [5:0]   tb_cur_st;
  reg  [6:0]   tb_out_len;
  reg          tb_is_first;
  reg          tb_is_last;
  reg          tb_is_lsig;
  reg  [127:0] tb_buf;

  reg  [127:0] out_shift_buf;
  reg          out_cur_is_last;
  reg          out_cur_is_lsig;

  wire [63:0]  tb_surv1_w     = tb_row1_odd_q ? surv_odd_q  : surv_even_q;
  wire [63:0]  tb_surv2_w     = tb_row1_odd_q ? surv_even_q : surv_odd_q;
  wire         tb_bit1_w      = tb_cur_st[0];
  wire [5:0]   tb_st_after1_w = {tb_surv1_w[tb_cur_st], tb_cur_st[5:1]};
  wire         tb_two_steps_w = (tb_rem_steps >= 7'd2);
  wire         tb_bit2_w      = tb_st_after1_w[0];
  wire [5:0]   tb_st_after2_w = {tb_surv2_w[tb_st_after1_w], tb_st_after1_w[5:1]};
  wire [5:0]   tb_next_st_w   = tb_two_steps_w ? tb_st_after2_w : tb_st_after1_w;

  integer k;

  always @(posedge clk) begin
    if (rst) begin
      for (k = 0; k < 64; k = k + 1) begin
        pm[k] <= (k == 0) ? 9'd0 : PM_INF;
      end
      wr_bank           <= 2'd0;
      wr_row            <= 6'd0;
      wr_bank_cnt       <= 2'd0;
      blk_is_lsig_r     <= 1'b0;

      arg_s1_v          <= 1'b0;
      arg_s1_flush      <= 1'b0;
      arg_s1_bank       <= 2'd0;
      arg_s1_rows       <= 7'd0;
      arg_s1_has_prev   <= 1'b0;
      arg_s1_is_first   <= 1'b0;
      arg_s1_is_lsig    <= 1'b0;

      arg_s2_v          <= 1'b0;
      arg_s2_flush      <= 1'b0;
      arg_s2_bank       <= 2'd0;
      arg_s2_rows       <= 7'd0;
      arg_s2_has_prev   <= 1'b0;
      arg_s2_is_first   <= 1'b0;
      arg_s2_is_lsig    <= 1'b0;

      for (k = 0; k < 8; k = k + 1) begin
        grp_min_pm[k] <= 9'd0;
        grp_min_st[k] <= 6'd0;
      end

      tb_state          <= TB_IDLE;
      rd_bank_issue     <= 2'd0;
      rd_rem_issue      <= 7'd0;
      rd_has_prev_issue <= 1'b0;
      rd_prev_bank_issue<= 2'd0;
      tb_row1_odd_q     <= 1'b0;
      tb_rem_steps      <= 7'd0;
      tb_has_prev_trace <= 1'b0;
      tb_cur_st         <= 6'd0;
      tb_out_len        <= 7'd0;
      tb_is_first       <= 1'b0;
      tb_is_last        <= 1'b0;
      tb_is_lsig        <= 1'b0;
      tb_buf            <= 128'd0;

      pend_v            <= 1'b0;
      pend_flush        <= 1'b0;
      pend_bank         <= 2'd0;
      pend_rows         <= 7'd0;
      pend_has_prev     <= 1'b0;
      pend_is_first     <= 1'b0;
      pend_is_lsig      <= 1'b0;
      pend_st           <= 6'd0;

      out_active        <= 1'b0;
      out_shift_buf     <= 128'd0;
      out_rem           <= 7'd0;
      out_cur_is_last   <= 1'b0;
      out_cur_is_lsig   <= 1'b0;

      out_valid         <= 1'b0;
      out_blk_start     <= 1'b0;
      out_blk_last      <= 1'b0;
      out_is_lsig       <= 1'b0;
      out_bit           <= 1'b0;
    end else begin
      if (pkt_start) begin
        wr_bank           <= 2'd0;
        wr_row            <= 6'd0;
        wr_bank_cnt       <= 2'd0;
        blk_is_lsig_r     <= 1'b0;
        arg_s1_v          <= 1'b0;
        arg_s2_v          <= 1'b0;
        tb_state          <= TB_IDLE;
        rd_rem_issue      <= 7'd0;
        rd_has_prev_issue <= 1'b0;
        pend_v            <= 1'b0;
        out_active        <= 1'b0;
        out_valid         <= 1'b0;
        out_blk_start     <= 1'b0;
        out_blk_last      <= 1'b0;
        out_is_lsig       <= 1'b0;
        out_bit           <= 1'b0;
      end

      // ---------------------------------------------------------------------
      // ACS step update
      // ---------------------------------------------------------------------
      arg_s1_v <= 1'b0;
      if (in_valid) begin
        for (k = 0; k < 64; k = k + 1) begin
          pm[k] <= pm_next[k];
        end
        if (in_blk_start) begin
          blk_is_lsig_r <= in_is_lsig;
        end

        if (in_blk_last) begin
          wr_bank     <= eff_wr_bank + 2'd1;
          wr_row      <= 6'd0;
          wr_bank_cnt <= 2'd0;

          arg_s1_v        <= 1'b1;
          arg_s1_flush    <= 1'b1;
          arg_s1_bank     <= eff_wr_bank;
          arg_s1_rows     <= {1'b0, eff_wr_row} + 7'd1;
          arg_s1_has_prev <= (eff_bank_cnt != 2'd0);
          arg_s1_is_first <= (eff_bank_cnt <= 2'd1);
          arg_s1_is_lsig  <= eff_is_lsig;
        end else if (eff_wr_row == 6'd63) begin
          wr_bank <= eff_wr_bank + 2'd1;
          wr_row  <= 6'd0;
          if (eff_bank_cnt != 2'd2) begin
            wr_bank_cnt <= eff_bank_cnt + 2'd1;
          end

          if (eff_bank_cnt != 2'd0) begin
            arg_s1_v        <= 1'b1;
            arg_s1_flush    <= 1'b0;
            arg_s1_bank     <= eff_wr_bank;
            arg_s1_rows     <= 7'd64;
            arg_s1_has_prev <= 1'b1;
            arg_s1_is_first <= (eff_bank_cnt == 2'd1);
            arg_s1_is_lsig  <= eff_is_lsig;
          end
        end else begin
          wr_bank     <= eff_wr_bank;
          wr_row      <= eff_wr_row + 6'd1;
          wr_bank_cnt <= eff_bank_cnt;
        end
      end

      // ---------------------------------------------------------------------
      // Argmin Stage 1 -> Stage 2
      // ---------------------------------------------------------------------
      arg_s2_v <= 1'b0;
      if (!pkt_start && arg_s1_v) begin
        arg_s2_v        <= 1'b1;
        arg_s2_flush    <= arg_s1_flush;
        arg_s2_bank     <= arg_s1_bank;
        arg_s2_rows     <= arg_s1_rows;
        arg_s2_has_prev <= arg_s1_has_prev;
        arg_s2_is_first <= arg_s1_is_first;
        arg_s2_is_lsig  <= arg_s1_is_lsig;
        for (k = 0; k < 8; k = k + 1) begin
          grp_min_pm[k] <= s1_pm[k];
          grp_min_st[k] <= s1_st[k];
        end
      end

      // ---------------------------------------------------------------------
      // Output streamer advancement (MSB-first left shift)
      // ---------------------------------------------------------------------
      if (!pkt_start) begin
        if (out_active) begin
          if (out_rem == 7'd0) begin
            out_active    <= 1'b0;
            out_valid     <= 1'b0;
            out_blk_start <= 1'b0;
            out_blk_last  <= 1'b0;
          end else begin
            out_valid     <= 1'b1;
            out_blk_start <= 1'b0;
            out_blk_last  <= out_cur_is_last && (out_rem == 7'd1);
            out_is_lsig   <= out_cur_is_lsig;
            out_bit       <= out_shift_buf[127];
            out_shift_buf <= {out_shift_buf[126:0], 1'b0};
            out_rem       <= out_rem - 7'd1;
          end
        end else begin
          out_valid     <= 1'b0;
          out_blk_start <= 1'b0;
          out_blk_last  <= 1'b0;
        end
      end

      // ---------------------------------------------------------------------
      // Pipelined BRAM Read-Issue + Traceback Engine + Job Queue
      // ---------------------------------------------------------------------
      if (!pkt_start) begin
        if (rd_issue_en_w) begin
          tb_row1_odd_q <= rd_row1_w[0];
        end

        if (launch_pend_w) begin
          if (pend_rows > 7'd2) begin
            rd_bank_issue      <= pend_bank;
            rd_rem_issue       <= pend_rows - 7'd2;
            rd_has_prev_issue  <= pend_has_prev;
            rd_prev_bank_issue <= pend_bank - 2'd1;
          end else if (pend_has_prev) begin
            rd_bank_issue      <= pend_bank - 2'd1;
            rd_rem_issue       <= 7'd64;
            rd_has_prev_issue  <= 1'b0;
          end else begin
            rd_rem_issue       <= 7'd0;
            rd_has_prev_issue  <= 1'b0;
          end
        end else if (launch_arg_w) begin
          if (arg_s2_rows > 7'd2) begin
            rd_bank_issue      <= arg_s2_bank;
            rd_rem_issue       <= arg_s2_rows - 7'd2;
            rd_has_prev_issue  <= arg_s2_has_prev;
            rd_prev_bank_issue <= arg_s2_bank - 2'd1;
          end else if (arg_s2_has_prev) begin
            rd_bank_issue      <= arg_s2_bank - 2'd1;
            rd_rem_issue       <= 7'd64;
            rd_has_prev_issue  <= 1'b0;
          end else begin
            rd_rem_issue       <= 7'd0;
            rd_has_prev_issue  <= 1'b0;
          end
        end else if (rd_rem_issue != 7'd0) begin
          if (rd_rem_issue > 7'd2) begin
            rd_rem_issue <= rd_rem_issue - 7'd2;
          end else if (rd_has_prev_issue) begin
            rd_bank_issue     <= rd_prev_bank_issue;
            rd_rem_issue      <= 7'd64;
            rd_has_prev_issue <= 1'b0;
          end else begin
            rd_rem_issue <= 7'd0;
          end
        end

        case (tb_state)
          TB_IDLE: begin
            if (pend_v) begin
              pend_v            <= 1'b0;
              tb_rem_steps      <= pend_rows;
              tb_cur_st         <= pend_st;
              tb_is_first       <= pend_is_first;
              tb_is_last        <= pend_flush;
              tb_is_lsig        <= pend_is_lsig;
              if (!pend_flush) begin
                tb_out_len        <= 7'd64;
                tb_has_prev_trace <= 1'b0;
                tb_state          <= TB_WARMUP;
              end else if (pend_has_prev) begin
                tb_out_len        <= 7'd64 + pend_rows;
                tb_has_prev_trace <= 1'b1;
                tb_state          <= TB_TRACE;
              end else begin
                tb_out_len        <= pend_rows;
                tb_has_prev_trace <= 1'b0;
                tb_state          <= TB_TRACE;
              end
            end else if (arg_s2_v) begin
              tb_rem_steps      <= arg_s2_rows;
              tb_cur_st         <= arg_start_st_w;
              tb_is_first       <= arg_s2_is_first;
              tb_is_last        <= arg_s2_flush;
              tb_is_lsig        <= arg_s2_is_lsig;
              if (!arg_s2_flush) begin
                tb_out_len        <= 7'd64;
                tb_has_prev_trace <= 1'b0;
                tb_state          <= TB_WARMUP;
              end else if (arg_s2_has_prev) begin
                tb_out_len        <= 7'd64 + arg_s2_rows;
                tb_has_prev_trace <= 1'b1;
                tb_state          <= TB_TRACE;
              end else begin
                tb_out_len        <= arg_s2_rows;
                tb_has_prev_trace <= 1'b0;
                tb_state          <= TB_TRACE;
              end
            end
          end

          TB_WARMUP: begin
            tb_cur_st <= tb_next_st_w;
            if (tb_phase_done_w) begin
              tb_rem_steps <= 7'd64;
              tb_state     <= TB_TRACE;
            end else begin
              tb_rem_steps <= tb_rem_steps - 7'd2;
            end
          end

          TB_TRACE: begin
            tb_cur_st <= tb_next_st_w;
            if (tb_two_steps_w) begin
              tb_buf <= {tb_bit2_w, tb_bit1_w, tb_buf[127:2]};
            end else begin
              tb_buf <= {tb_bit1_w, tb_buf[127:1]};
            end

            if (tb_phase_done_w) begin
              if (tb_has_prev_trace) begin
                tb_has_prev_trace <= 1'b0;
                tb_rem_steps      <= 7'd64;
              end else if (!out_active || (out_rem == 7'd0)) begin
                out_active      <= 1'b1;
                out_valid       <= 1'b1;
                out_blk_start   <= tb_is_first;
                out_blk_last    <= tb_is_last && (tb_out_len == 7'd1);
                out_is_lsig     <= tb_is_lsig;
                out_bit         <= tb_two_steps_w ? tb_bit2_w : tb_bit1_w;
                out_shift_buf   <= tb_two_steps_w ? {tb_bit1_w, tb_buf[127:1]} : tb_buf;
                out_rem         <= tb_out_len - 7'd1;
                out_cur_is_last <= tb_is_last;
                out_cur_is_lsig <= tb_is_lsig;
                if (pend_v) begin
                  pend_v            <= 1'b0;
                  tb_rem_steps      <= pend_rows;
                  tb_cur_st         <= pend_st;
                  tb_is_first       <= pend_is_first;
                  tb_is_last        <= pend_flush;
                  tb_is_lsig        <= pend_is_lsig;
                  if (!pend_flush) begin
                    tb_out_len        <= 7'd64;
                    tb_has_prev_trace <= 1'b0;
                    tb_state          <= TB_WARMUP;
                  end else if (pend_has_prev) begin
                    tb_out_len        <= 7'd64 + pend_rows;
                    tb_has_prev_trace <= 1'b1;
                    tb_state          <= TB_TRACE;
                  end else begin
                    tb_out_len        <= pend_rows;
                    tb_has_prev_trace <= 1'b0;
                    tb_state          <= TB_TRACE;
                  end
                end else if (arg_s2_v) begin
                  tb_rem_steps      <= arg_s2_rows;
                  tb_cur_st         <= arg_start_st_w;
                  tb_is_first       <= arg_s2_is_first;
                  tb_is_last        <= arg_s2_flush;
                  tb_is_lsig        <= arg_s2_is_lsig;
                  if (!arg_s2_flush) begin
                    tb_out_len        <= 7'd64;
                    tb_has_prev_trace <= 1'b0;
                    tb_state          <= TB_WARMUP;
                  end else if (arg_s2_has_prev) begin
                    tb_out_len        <= 7'd64 + arg_s2_rows;
                    tb_has_prev_trace <= 1'b1;
                    tb_state          <= TB_TRACE;
                  end else begin
                    tb_out_len        <= arg_s2_rows;
                    tb_has_prev_trace <= 1'b0;
                    tb_state          <= TB_TRACE;
                  end
                end else begin
                  tb_state <= TB_IDLE;
                end
              end else begin
                tb_state <= TB_WAIT_OUT;
              end
            end else begin
              tb_rem_steps <= tb_rem_steps - 7'd2;
            end
          end

          TB_WAIT_OUT: begin
            if (!out_active || (out_rem == 7'd0)) begin
              out_active      <= 1'b1;
              out_valid       <= 1'b1;
              out_blk_start   <= tb_is_first;
              out_blk_last    <= tb_is_last && (tb_out_len == 7'd1);
              out_is_lsig     <= tb_is_lsig;
              out_bit         <= tb_buf[127];
              out_shift_buf   <= {tb_buf[126:0], 1'b0};
              out_rem         <= tb_out_len - 7'd1;
              out_cur_is_last <= tb_is_last;
              out_cur_is_lsig <= tb_is_lsig;
              tb_state        <= TB_IDLE;
            end
          end

          default: tb_state <= TB_IDLE;
        endcase

        if (arg_s2_v && (!tb_accept_ready_w || pend_v)) begin
          pend_v        <= 1'b1;
          pend_flush    <= arg_s2_flush;
          pend_bank     <= arg_s2_bank;
          pend_rows     <= arg_s2_rows;
          pend_has_prev <= arg_s2_has_prev;
          pend_is_first <= arg_s2_is_first;
          pend_is_lsig  <= arg_s2_is_lsig;
          pend_st       <= arg_start_st_w;
        end
      end
    end
  end

endmodule
