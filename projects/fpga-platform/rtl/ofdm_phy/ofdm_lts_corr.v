`timescale 1ns/1ps
// Pipelined 250 MHz 64-tap IEEE 802.11 LTF matched filter and twin-peak detector.
// - Exploits conjugate symmetry of LTF symbol T1 (ltf8_i[k] == ltf8_i[64-k],
//   ltf8_q[k] == -ltf8_q[64-k]) with 2-stage CSD constant multipliers (zero DSPs
//   for the 64-tap complex FIR) and a 6-level binary adder tree.
// - Normalized peak check: (xc_mag * 64)^2 * 5 > e64 * ltf8_pow (ltf8_pow=453746),
//   twin-peak verification 64 valid samples apart plus fine_corr coherence guard
//   (8 * |T2*conj(T1)| >= 5 * e64) to reject GI2/STF pre-peaks, and an 8-sample
//   argmax window selecting the true peak score.
// - Pipeline latency: 24 clk cycles + 7 in_valid samples after T2[63] in_valid.
// - Outputs exact lts_lookback_to_t1 in in_valid samples (wr_ptr - lts_lookback_to_t1
//   points directly to T1[0] regardless of in_valid duty cycle).
module ofdm_lts_corr (
  input  wire               clk,
  input  wire               rst,
  input  wire               stat_clear,
  input  wire               en,
  input  wire               in_valid,
  input  wire signed [11:0] in_i,
  input  wire signed [11:0] in_q,
  output wire               lts_det_pulse,
  output wire        [15:0] lts_peak_score,
  output wire signed [27:0] fine_corr_re,
  output wire signed [27:0] fine_corr_im,
  output wire        [9:0]  lts_lookback_to_t1,
  output wire        [31:0] lts_det_cnt
);

  function signed [7:0] get_ltf8_i;
    input integer k;
    begin
      case (k)
        0:  get_ltf8_i = 8'sd117;  1:  get_ltf8_i = -8'sd4;   2:  get_ltf8_i = 8'sd30;   3:  get_ltf8_i = 8'sd72;
        4:  get_ltf8_i = 8'sd16;   5:  get_ltf8_i = 8'sd45;   6:  get_ltf8_i = -8'sd86;  7:  get_ltf8_i = -8'sd29;
        8:  get_ltf8_i = 8'sd73;   9:  get_ltf8_i = 8'sd40;   10: get_ltf8_i = 8'sd1;    11: get_ltf8_i = -8'sd102;
        12: get_ltf8_i = 8'sd18;   13: get_ltf8_i = 8'sd44;   14: get_ltf8_i = -8'sd17;  15: get_ltf8_i = 8'sd89;
        16: get_ltf8_i = 8'sd47;   17: get_ltf8_i = 8'sd28;   18: get_ltf8_i = -8'sd43;  19: get_ltf8_i = -8'sd98;
        20: get_ltf8_i = 8'sd61;   21: get_ltf8_i = 8'sd52;   22: get_ltf8_i = -8'sd45;  23: get_ltf8_i = -8'sd42;
        24: get_ltf8_i = -8'sd26;  25: get_ltf8_i = -8'sd91;  26: get_ltf8_i = -8'sd95;  27: get_ltf8_i = 8'sd56;
        28: get_ltf8_i = -8'sd2;   29: get_ltf8_i = -8'sd69;  30: get_ltf8_i = 8'sd69;   31: get_ltf8_i = 8'sd9;
        default: get_ltf8_i = 8'sd0;
      endcase
    end
  endfunction

  function signed [7:0] get_ltf8_q;
    input integer k;
    begin
      case (k)
        0:  get_ltf8_q = 8'sd0;    1:  get_ltf8_q = -8'sd90;  2:  get_ltf8_q = -8'sd83;  3:  get_ltf8_q = 8'sd62;
        4:  get_ltf8_q = 8'sd21;   5:  get_ltf8_q = -8'sd66;  6:  get_ltf8_q = -8'sd41;  7:  get_ltf8_q = -8'sd79;
        8:  get_ltf8_q = -8'sd19;  9:  get_ltf8_q = 8'sd3;    10: get_ltf8_q = -8'sd86;  11: get_ltf8_q = -8'sd35;
        12: get_ltf8_q = -8'sd44;  13: get_ltf8_q = -8'sd11;  14: get_ltf8_q = 8'sd120;  15: get_ltf8_q = -8'sd3;
        16: get_ltf8_q = -8'sd47;  17: get_ltf8_q = 8'sd73;   18: get_ltf8_q = 8'sd29;   19: get_ltf8_q = 8'sd49;
        20: get_ltf8_q = 8'sd69;   21: get_ltf8_q = 8'sd11;   22: get_ltf8_q = 8'sd61;   23: get_ltf8_q = -8'sd16;
        24: get_ltf8_q = -8'sd113; 25: get_ltf8_q = -8'sd12;  26: get_ltf8_q = -8'sd15;  27: get_ltf8_q = -8'sd55;
        28: get_ltf8_q = 8'sd40;   29: get_ltf8_q = 8'sd86;   30: get_ltf8_q = 8'sd79;   31: get_ltf8_q = 8'sd73;
        default: get_ltf8_q = 8'sd0;
      endcase
    end
  endfunction

  function [19:0] encode_csd4;
    input signed [7:0] c;
    reg        base_neg;
    reg [8:0]  v;
    reg [2:0]  sh;
    reg [1:0]  tidx;
    reg [4:0]  slot [0:3];
    integer    step;
    begin
      base_neg = c[7];
      v = base_neg ? $unsigned(-{{1{c[7]}}, c}) : $unsigned({1'b0, c});
      slot[0] = 5'd0;
      slot[1] = 5'd0;
      slot[2] = 5'd0;
      slot[3] = 5'd0;
      tidx = 2'd0;
      sh = 3'd0;
      for (step = 0; step < 9; step = step + 1) begin
        if (v != 9'd0) begin
          if (v[0]) begin
            if (v[1:0] == 2'b11) begin
              slot[tidx] = {1'b1, ~base_neg, sh};
              v = v + 9'd1;
            end else begin
              slot[tidx] = {1'b1, base_neg, sh};
              v = v - 9'd1;
            end
            tidx = tidx + 2'd1;
          end
          v = v >> 1;
          sh = sh + 3'd1;
        end
      end
      encode_csd4 = {slot[3], slot[2], slot[1], slot[0]};
    end
  endfunction

  function signed [20:0] csd_term_val;
    input signed [12:0] x;
    input [4:0]         term;
    reg signed [20:0]   x_ext;
    reg signed [20:0]   shifted;
    begin
      if (!term[4]) begin
        csd_term_val = 21'sd0;
      end else begin
        x_ext   = {{8{x[12]}}, x};
        shifted = x_ext <<< term[2:0];
        csd_term_val = term[3] ? -shifted : shifted;
      end
    end
  endfunction

  function signed [27:0] sat28_div4;
    input signed [29:0] val;
    reg signed [27:0]   shr;
    begin
      shr = val[29:2];
      if (!val[29] && (val[28:2] > 27'd134217727)) begin
        sat28_div4 = 28'sd134217727;
      end else begin
        sat28_div4 = shr;
      end
    end
  endfunction

  // Local registered enable & reset controls to keep high-fanout nets off CEs
  reg en_r;
  reg stat_clear_r;
  reg ctrl_rst_r;

  always @(posedge clk) begin
    if (rst) begin
      en_r         <= 1'b0;
      stat_clear_r <= 1'b0;
      ctrl_rst_r   <= 1'b1;
    end else begin
      en_r         <= en;
      stat_clear_r <= stat_clear;
      ctrl_rst_r   <= !en;
    end
  end

  wire v_in = en_r & in_valid;

  // -------------------------------------------------------------------------
  // Stage 0: 64-sample shift register, sample ID tracker, and x[n-64] tap
  // -------------------------------------------------------------------------
  reg signed [11:0] sr_i [0:63];
  reg signed [11:0] sr_q [0:63];

  reg [9:0]  in_smp_cnt;
  reg [7:0]  warmup_cnt;
  reg        sr64_full;
  reg        rdy_128;

  reg               v_s0;
  reg               sr64_s0;
  reg               rdy_s0;
  reg [9:0]         t1_id_s0;
  reg signed [11:0] cur_i_s0, cur_q_s0;
  reg signed [11:0] del64_i_s0, del64_q_s0;

  integer si;
  // Reset-free shift-register & datapath capture (masked by rdy_128)
  always @(posedge clk) begin
    if (v_in) begin
      cur_i_s0   <= in_i;
      cur_q_s0   <= in_q;
      del64_i_s0 <= sr_i[0];
      del64_q_s0 <= sr_q[0];

      sr_i[63] <= in_i;
      sr_q[63] <= in_q;
      for (si = 0; si < 63; si = si + 1) begin
        sr_i[si] <= sr_i[si + 1];
        sr_q[si] <= sr_q[si + 1];
      end
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      in_smp_cnt <= 10'd0;
      warmup_cnt <= 8'd0;
      sr64_full  <= 1'b0;
      rdy_128    <= 1'b0;
      v_s0       <= 1'b0;
      sr64_s0    <= 1'b0;
      rdy_s0     <= 1'b0;
      t1_id_s0   <= 10'd0;
    end else begin
      v_s0 <= v_in;
      if (v_in) begin
        t1_id_s0   <= in_smp_cnt - 10'd127;
        sr64_s0    <= sr64_full;
        rdy_s0     <= rdy_128;
        in_smp_cnt <= in_smp_cnt + 10'd1;
        if (warmup_cnt >= 8'd63) begin
          sr64_full <= 1'b1;
        end
        if (warmup_cnt >= 8'd127) begin
          rdy_128 <= 1'b1;
        end else begin
          warmup_cnt <= warmup_cnt + 8'd1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage 1: Symmetry pre-add/sub (32 pairs) + DSP48 power/fine products
  // -------------------------------------------------------------------------
  reg signed [12:0] sym_sum_i [0:31];
  reg signed [12:0] sym_dif_i [1:31];
  reg signed [12:0] sym_sum_q [0:31];
  reg signed [12:0] sym_dif_q [1:31];

  (* use_dsp = "yes" *) reg signed [23:0] sq_i_s1, sq_q_s1;
  (* use_dsp = "yes" *) reg signed [23:0] fp_ii_s1, fp_qq_s1, fp_qi_s1, fp_iq_s1;

  reg v_s1;
  reg sr64_s1;

  integer ki;
  always @(posedge clk) begin
    if (v_s0) begin
      sq_i_s1  <= cur_i_s0 * cur_i_s0;
      sq_q_s1  <= cur_q_s0 * cur_q_s0;
      fp_ii_s1 <= cur_i_s0 * del64_i_s0;
      fp_qq_s1 <= cur_q_s0 * del64_q_s0;
      fp_qi_s1 <= cur_q_s0 * del64_i_s0;
      fp_iq_s1 <= cur_i_s0 * del64_q_s0;

      sym_sum_i[0] <= {sr_i[0][11], sr_i[0]} - {sr_i[32][11], sr_i[32]};
      sym_sum_q[0] <= {sr_q[0][11], sr_q[0]} - {sr_q[32][11], sr_q[32]};
      for (ki = 1; ki < 32; ki = ki + 1) begin
        sym_sum_i[ki] <= {sr_i[ki][11], sr_i[ki]} + {sr_i[64 - ki][11], sr_i[64 - ki]};
        sym_dif_i[ki] <= {sr_i[ki][11], sr_i[ki]} - {sr_i[64 - ki][11], sr_i[64 - ki]};
        sym_sum_q[ki] <= {sr_q[ki][11], sr_q[ki]} + {sr_q[64 - ki][11], sr_q[64 - ki]};
        sym_dif_q[ki] <= {sr_q[ki][11], sr_q[ki]} - {sr_q[64 - ki][11], sr_q[64 - ki]};
      end
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s1    <= 1'b0;
      sr64_s1 <= 1'b0;
    end else begin
      v_s1    <= v_s0;
      sr64_s1 <= sr64_s0;
    end
  end

  // -------------------------------------------------------------------------
  // Stages 2..3: Pipelined 2-stage CSD constant multipliers (zero DSPs)
  // -------------------------------------------------------------------------
  reg v_s2, v_s3;
  reg signed [21:0] tree0_re [0:63];
  reg signed [21:0] tree0_im [0:63];

  genvar gk;
  generate
    for (gk = 0; gk < 32; gk = gk + 1) begin : g_csd_i
      localparam [19:0] CSD_I = encode_csd4(get_ltf8_i(gk));
      reg signed [20:0] pa_re_i, pb_re_i;
      reg signed [20:0] pa_im_i, pb_im_i;

      always @(posedge clk) begin
        if (v_s1) begin
          pa_re_i <= csd_term_val(sym_sum_i[gk], CSD_I[4:0])   + csd_term_val(sym_sum_i[gk], CSD_I[9:5]);
          pb_re_i <= csd_term_val(sym_sum_i[gk], CSD_I[14:10]) + csd_term_val(sym_sum_i[gk], CSD_I[19:15]);
          pa_im_i <= csd_term_val(sym_sum_q[gk], CSD_I[4:0])   + csd_term_val(sym_sum_q[gk], CSD_I[9:5]);
          pb_im_i <= csd_term_val(sym_sum_q[gk], CSD_I[14:10]) + csd_term_val(sym_sum_q[gk], CSD_I[19:15]);
        end
        if (v_s2) begin
          tree0_re[gk] <= {pa_re_i[20], pa_re_i} + {pb_re_i[20], pb_re_i};
          tree0_im[gk] <= {pa_im_i[20], pa_im_i} + {pb_im_i[20], pb_im_i};
        end
      end
    end

    for (gk = 1; gk < 32; gk = gk + 1) begin : g_csd_q
      localparam [19:0] CSD_Q_POS = encode_csd4(get_ltf8_q(gk));
      localparam [19:0] CSD_Q_NEG = encode_csd4(-get_ltf8_q(gk));
      reg signed [20:0] pa_re_q, pb_re_q;
      reg signed [20:0] pa_im_q, pb_im_q;

      always @(posedge clk) begin
        if (v_s1) begin
          pa_re_q <= csd_term_val(sym_dif_q[gk], CSD_Q_POS[4:0])   + csd_term_val(sym_dif_q[gk], CSD_Q_POS[9:5]);
          pb_re_q <= csd_term_val(sym_dif_q[gk], CSD_Q_POS[14:10]) + csd_term_val(sym_dif_q[gk], CSD_Q_POS[19:15]);
          pa_im_q <= csd_term_val(sym_dif_i[gk], CSD_Q_NEG[4:0])   + csd_term_val(sym_dif_i[gk], CSD_Q_NEG[9:5]);
          pb_im_q <= csd_term_val(sym_dif_i[gk], CSD_Q_NEG[14:10]) + csd_term_val(sym_dif_i[gk], CSD_Q_NEG[19:15]);
        end
        if (v_s2) begin
          tree0_re[31 + gk] <= {pa_re_q[20], pa_re_q} + {pb_re_q[20], pb_re_q};
          tree0_im[31 + gk] <= {pa_im_q[20], pa_im_q} + {pb_im_q[20], pb_im_q};
        end
      end
    end
  endgenerate

  always @(posedge clk) begin
    tree0_re[63] <= 22'sd0;
    tree0_im[63] <= 22'sd0;
    if (ctrl_rst_r) begin
      v_s2 <= 1'b0;
      v_s3 <= 1'b0;
    end else begin
      v_s2 <= v_s1;
      v_s3 <= v_s2;
    end
  end

  // -------------------------------------------------------------------------
  // Stages 4..9: 6-level pipelined binary adder tree (64 -> 1)
  // -------------------------------------------------------------------------
  reg signed [22:0] tree1_re [0:31];
  reg signed [22:0] tree1_im [0:31];
  reg signed [23:0] tree2_re [0:15];
  reg signed [23:0] tree2_im [0:15];
  reg signed [24:0] tree3_re [0:7];
  reg signed [24:0] tree3_im [0:7];
  reg signed [25:0] tree4_re [0:3];
  reg signed [25:0] tree4_im [0:3];
  reg signed [26:0] tree5_re [0:1];
  reg signed [26:0] tree5_im [0:1];
  reg signed [27:0] xc_re_raw_s9, xc_im_raw_s9;

  reg v_s4, v_s5, v_s6, v_s7, v_s8, v_s9;

  integer ti;
  always @(posedge clk) begin
    if (v_s3) begin
      for (ti = 0; ti < 32; ti = ti + 1) begin
        tree1_re[ti] <= {tree0_re[2*ti][21], tree0_re[2*ti]} + {tree0_re[2*ti+1][21], tree0_re[2*ti+1]};
        tree1_im[ti] <= {tree0_im[2*ti][21], tree0_im[2*ti]} + {tree0_im[2*ti+1][21], tree0_im[2*ti+1]};
      end
    end
    if (v_s4) begin
      for (ti = 0; ti < 16; ti = ti + 1) begin
        tree2_re[ti] <= {tree1_re[2*ti][22], tree1_re[2*ti]} + {tree1_re[2*ti+1][22], tree1_re[2*ti+1]};
        tree2_im[ti] <= {tree1_im[2*ti][22], tree1_im[2*ti]} + {tree1_im[2*ti+1][22], tree1_im[2*ti+1]};
      end
    end
    if (v_s5) begin
      for (ti = 0; ti < 8; ti = ti + 1) begin
        tree3_re[ti] <= {tree2_re[2*ti][23], tree2_re[2*ti]} + {tree2_re[2*ti+1][23], tree2_re[2*ti+1]};
        tree3_im[ti] <= {tree2_im[2*ti][23], tree2_im[2*ti]} + {tree2_im[2*ti+1][23], tree2_im[2*ti+1]};
      end
    end
    if (v_s6) begin
      for (ti = 0; ti < 4; ti = ti + 1) begin
        tree4_re[ti] <= {tree3_re[2*ti][24], tree3_re[2*ti]} + {tree3_re[2*ti+1][24], tree3_re[2*ti+1]};
        tree4_im[ti] <= {tree3_im[2*ti][24], tree3_im[2*ti]} + {tree3_im[2*ti+1][24], tree3_im[2*ti+1]};
      end
    end
    if (v_s7) begin
      for (ti = 0; ti < 2; ti = ti + 1) begin
        tree5_re[ti] <= {tree4_re[2*ti][25], tree4_re[2*ti]} + {tree4_re[2*ti+1][25], tree4_re[2*ti+1]};
        tree5_im[ti] <= {tree4_im[2*ti][25], tree4_im[2*ti]} + {tree4_im[2*ti+1][25], tree4_im[2*ti+1]};
      end
    end
    if (v_s8) begin
      xc_re_raw_s9 <= {tree5_re[0][26], tree5_re[0]} + {tree5_re[1][26], tree5_re[1]};
      xc_im_raw_s9 <= {tree5_im[0][26], tree5_im[0]} + {tree5_im[1][26], tree5_im[1]};
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s4 <= 1'b0; v_s5 <= 1'b0; v_s6 <= 1'b0;
      v_s7 <= 1'b0; v_s8 <= 1'b0; v_s9 <= 1'b0;
    end else begin
      v_s4 <= v_s3; v_s5 <= v_s4; v_s6 <= v_s5;
      v_s7 <= v_s6; v_s8 <= v_s7; v_s9 <= v_s8;
    end
  end

  // -------------------------------------------------------------------------
  // Parallel Stages 2..9: 64-sample running E64 & fine_corr (T2 * conj(T1))
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg        [24:0] e64_mem  [0:63];
  (* ram_style = "distributed" *) reg signed [24:0] fre_mem  [0:63];
  (* ram_style = "distributed" *) reg signed [24:0] fim_mem  [0:63];

  reg [5:0]  win_ptr;
  reg        win_full;
  reg [24:0] pwr_s2, new_pwr_s3, old_pwr_s3;
  reg signed [24:0] fp_re_s2, fp_im_s2;
  reg signed [24:0] new_fre_s3, old_fre_s3, new_fim_s3, old_fim_s3;
  reg signed [25:0] dif_pwr_s4, dif_fre_s4, dif_fim_s4;
  reg [29:0]        e64_s5;
  reg signed [29:0] fine_re_s5, fine_im_s5;

  reg [29:0]        e64_dly    [0:10];
  reg signed [29:0] fine_re_dly[0:14];
  reg signed [29:0] fine_im_dly[0:14];

  integer di;
  always @(posedge clk) begin
    if (v_s1) begin
      pwr_s2   <= {1'b0, sq_i_s1[23:0]} + {1'b0, sq_q_s1[23:0]};
      fp_re_s2 <= sr64_s1 ? ({{1{fp_ii_s1[23]}}, fp_ii_s1} + {{1{fp_qq_s1[23]}}, fp_qq_s1}) : 25'sd0;
      fp_im_s2 <= sr64_s1 ? ({{1{fp_qi_s1[23]}}, fp_qi_s1} - {{1{fp_iq_s1[23]}}, fp_iq_s1}) : 25'sd0;
    end

    if (v_s2) begin
      new_pwr_s3 <= pwr_s2;
      old_pwr_s3 <= win_full ? e64_mem[win_ptr] : 25'd0;
      new_fre_s3 <= fp_re_s2;
      old_fre_s3 <= win_full ? fre_mem[win_ptr] : 25'sd0;
      new_fim_s3 <= fp_im_s2;
      old_fim_s3 <= win_full ? fim_mem[win_ptr] : 25'sd0;

      e64_mem[win_ptr] <= pwr_s2;
      fre_mem[win_ptr] <= fp_re_s2;
      fim_mem[win_ptr] <= fp_im_s2;
    end

    if (v_s3) begin
      dif_pwr_s4 <= $signed({1'b0, new_pwr_s3}) - $signed({1'b0, old_pwr_s3});
      dif_fre_s4 <= {new_fre_s3[24], new_fre_s3} - {old_fre_s3[24], old_fre_s3};
      dif_fim_s4 <= {new_fim_s3[24], new_fim_s3} - {old_fim_s3[24], old_fim_s3};
    end

    e64_dly[0]     <= e64_s5;
    fine_re_dly[0] <= fine_re_s5;
    fine_im_dly[0] <= fine_im_s5;
    for (di = 0; di < 10; di = di + 1) e64_dly[di + 1] <= e64_dly[di];
    for (di = 0; di < 14; di = di + 1) begin
      fine_re_dly[di + 1] <= fine_re_dly[di];
      fine_im_dly[di + 1] <= fine_im_dly[di];
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      win_ptr    <= 6'd0;
      win_full   <= 1'b0;
      e64_s5     <= 30'd0;
      fine_re_s5 <= 30'sd0;
      fine_im_s5 <= 30'sd0;
    end else begin
      if (v_s2) begin
        if (win_ptr == 6'd63) begin
          win_ptr  <= 6'd0;
          win_full <= 1'b1;
        end else begin
          win_ptr <= win_ptr + 6'd1;
        end
      end

      if (v_s4) begin
        e64_s5     <= $unsigned($signed({1'b0, e64_s5}) + {{5{dif_pwr_s4[25]}}, dif_pwr_s4});
        fine_re_s5 <= fine_re_s5 + {{4{dif_fre_s4[25]}}, dif_fre_s4};
        fine_im_s5 <= fine_im_s5 + {{4{dif_fim_s4[25]}}, dif_fim_s4};
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stages 10..16: Shift-add vector magnitudes (7 cycles)
  // -------------------------------------------------------------------------
  wire        v_s16;
  wire [25:0] xc_mag_s16;
  wire [25:0] fine_mag_s16;

  ofdm_lts_vec_mag u_mag_xc (
    .clk     (clk),
    .rst     (ctrl_rst_r),
    .v_in    (v_s9),
    .in_i    ({{5{xc_re_raw_s9[25]}}, xc_re_raw_s9[25:6]}),
    .in_q    ({{5{xc_im_raw_s9[25]}}, xc_im_raw_s9[25:6]}),
    .v_out   (v_s16),
    .mag_out (xc_mag_s16)
  );

  ofdm_lts_vec_mag u_mag_fine (
    .clk     (clk),
    .rst     (ctrl_rst_r),
    .v_in    (v_s9),
    .in_i    ({fine_re_dly[3][29], fine_re_dly[3][29:6]}),
    .in_q    ({fine_im_dly[3][29], fine_im_dly[3][29:6]}),
    .v_out   (),
    .mag_out (fine_mag_s16)
  );

  // -------------------------------------------------------------------------
  // Stages 17..20: DSP48E1 normalized threshold + coherence check
  // -------------------------------------------------------------------------
  reg        v_s17, v_s18, v_s19, v_s20;
  reg [16:0] xc_mag_half_s17;
  reg [21:0] e64_s_s17;
  reg [27:0] fine_x8_s17, e64_x5_s17;
  reg        e64_nz_s17;

  (* use_dsp = "yes" *) reg [33:0] xc_sq_s18;
  (* use_dsp = "yes" *) reg [40:0] rhs_s18;
  reg        fine_ok_s18, e64_nz_s18;

  reg [40:0] lhs_s19, rhs_s19;
  reg        fine_ok_s19, e64_nz_s19;

  reg        valid_pk_s20, fine_ok_s20;

  reg [17:0] xc_mag_dly  [0:3];
  reg [9:0]  t1_id_pipe  [0:19];
  reg        rdy_pipe    [0:19];

  wire [29:0] e64_s16 = e64_dly[10];
  wire [17:0] xc_mag_clamped = (|xc_mag_s16[25:18]) ? 18'h3FFFF : xc_mag_s16[17:0];

  always @(posedge clk) begin
    if (v_s17) begin
      xc_sq_s18 <= xc_mag_half_s17 * xc_mag_half_s17;
      rhs_s18   <= e64_s_s17 * 18'd113437;
    end
  end

  integer pi;
  always @(posedge clk) begin
    t1_id_pipe[0] <= t1_id_s0;
    for (pi = 0; pi < 19; pi = pi + 1) begin
      t1_id_pipe[pi + 1] <= t1_id_pipe[pi];
    end

    if (v_s16) begin
      xc_mag_half_s17 <= xc_mag_clamped[17:1];
      e64_s_s17       <= e64_s16[29:8];
      fine_x8_s17     <= {fine_mag_s16[24:0], 3'b000};
      e64_x5_s17      <= {2'b00, e64_s16[29:6], 2'b00} + {4'b0000, e64_s16[29:6]};
      e64_nz_s17      <= (e64_s16 > 30'd256);
      xc_mag_dly[0]   <= xc_mag_clamped;
    end

    xc_mag_dly[1] <= xc_mag_dly[0];
    xc_mag_dly[2] <= xc_mag_dly[1];
    xc_mag_dly[3] <= xc_mag_dly[2];

    lhs_s19 <= {1'b0, xc_sq_s18, 6'b000000} + {3'b000, xc_sq_s18, 4'b0000};
    rhs_s19 <= rhs_s18;
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s17        <= 1'b0;
      v_s18        <= 1'b0;
      v_s19        <= 1'b0;
      v_s20        <= 1'b0;
      fine_ok_s18  <= 1'b0;
      e64_nz_s18   <= 1'b0;
      fine_ok_s19  <= 1'b0;
      e64_nz_s19   <= 1'b0;
      valid_pk_s20 <= 1'b0;
      fine_ok_s20  <= 1'b0;
      for (pi = 0; pi < 20; pi = pi + 1) begin
        rdy_pipe[pi] <= 1'b0;
      end
    end else begin
      rdy_pipe[0] <= rdy_s0;
      for (pi = 0; pi < 19; pi = pi + 1) begin
        rdy_pipe[pi + 1] <= rdy_pipe[pi];
      end

      v_s17        <= v_s16;
      v_s18        <= v_s17;
      fine_ok_s18  <= (fine_x8_s17 >= e64_x5_s17);
      e64_nz_s18   <= e64_nz_s17;

      v_s19        <= v_s18;
      fine_ok_s19  <= fine_ok_s18;
      e64_nz_s19   <= e64_nz_s18;

      v_s20        <= v_s19;
      valid_pk_s20 <= e64_nz_s19 && (lhs_s19 > rhs_s19);
      fine_ok_s20  <= fine_ok_s19;
    end
  end

  // -------------------------------------------------------------------------
  // Stage 21: 64-sample twin-peak buffer & pair scoring
  // Stage 22..23: 8-sample argmax window + dedicated ST_EMIT cycle (250 MHz)
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [18:0] pk_mem [0:63];
  reg [5:0]  pk_ptr;
  reg        pk_full;

  reg               v_s21;
  reg               pair_ok_s21;
  reg        [18:0] pair_sum_s21;
  reg signed [27:0] fine_re_s21, fine_im_s21;
  reg        [9:0]  t1_id_s21;

  localparam [1:0] ST_IDLE  = 2'd0;
  localparam [1:0] ST_TRACK = 2'd1;
  localparam [1:0] ST_EMIT  = 2'd2;
  localparam [1:0] ST_COOL  = 2'd3;

  reg [1:0]         det_state;
  reg [2:0]         win_cnt;
  reg [7:0]         cool_cnt;
  reg [18:0]        best_score_r;
  reg signed [27:0] best_fre_r, best_fim_r;
  reg [9:0]         best_t1_id_r;
  (* DONT_TOUCH = "TRUE" *) reg take_meta_a_r;
  (* DONT_TOUCH = "TRUE" *) reg take_meta_b_r;
  reg signed [27:0] fine_re_s22, fine_im_s22;
  reg [9:0]         t1_id_s22;

  wire take_best_w = (det_state == ST_IDLE) ? (v_s21 && pair_ok_s21) :
                     ((det_state == ST_TRACK) && v_s21 && pair_ok_s21 && (pair_sum_s21 > best_score_r));

  reg               lts_det_pulse_r;
  reg [15:0]        lts_peak_score_r;
  reg signed [27:0] fine_corr_re_r, fine_corr_im_r;
  reg [9:0]         lts_lookback_r;
  reg [31:0]        lts_det_cnt_r;
  reg               lts_cnt_sat_r;

  wire [18:0] pk_old_w = pk_mem[pk_ptr];
  wire        old_vpk  = pk_full && pk_old_w[18];
  wire [17:0] old_mag  = pk_old_w[17:0];
  wire [9:0]  in_smp_cnt_next = in_smp_cnt + (v_in ? 10'd1 : 10'd0);

  always @(posedge clk) begin
    if (v_s20) begin
      pair_sum_s21 <= {1'b0, xc_mag_dly[3]} + {1'b0, old_mag};
      fine_re_s21  <= sat28_div4(fine_re_dly[14]);
      fine_im_s21  <= sat28_div4(fine_im_dly[14]);
      t1_id_s21    <= t1_id_pipe[19];
      pk_mem[pk_ptr] <= {valid_pk_s20, xc_mag_dly[3]};
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      pk_ptr           <= 6'd0;
      pk_full          <= 1'b0;
      v_s21            <= 1'b0;
      pair_ok_s21      <= 1'b0;
      det_state        <= ST_IDLE;
      win_cnt          <= 3'd0;
      cool_cnt         <= 8'd0;
      best_score_r     <= 19'd0;
      best_fre_r       <= 28'sd0;
      best_fim_r       <= 28'sd0;
      best_t1_id_r     <= 10'd0;
      take_meta_a_r    <= 1'b0;
      take_meta_b_r    <= 1'b0;
      fine_re_s22      <= 28'sd0;
      fine_im_s22      <= 28'sd0;
      t1_id_s22        <= 10'd0;
      lts_det_pulse_r  <= 1'b0;
      lts_peak_score_r <= 16'd0;
      fine_corr_re_r   <= 28'sd0;
      fine_corr_im_r   <= 28'sd0;
      lts_lookback_r   <= 10'd0;
      lts_det_cnt_r    <= 32'd0;
      lts_cnt_sat_r    <= 1'b0;
    end else begin
      lts_det_pulse_r <= 1'b0;

      if (stat_clear_r) begin
        lts_det_cnt_r <= 32'd0;
        lts_cnt_sat_r <= 1'b0;
      end else if (lts_det_pulse_r && !lts_cnt_sat_r) begin
        lts_det_cnt_r <= lts_det_cnt_r + 32'd1;
        lts_cnt_sat_r <= (lts_det_cnt_r == 32'hFFFF_FFFE);
      end

      if (ctrl_rst_r) begin
        pk_ptr       <= 6'd0;
        pk_full      <= 1'b0;
        v_s21        <= 1'b0;
        pair_ok_s21  <= 1'b0;
        det_state    <= ST_IDLE;
        win_cnt      <= 3'd0;
        cool_cnt      <= 8'd0;
        best_score_r  <= 19'd0;
        take_meta_a_r <= 1'b0;
        take_meta_b_r <= 1'b0;
      end else begin
        v_s21 <= v_s20;
        if (v_s20) begin
          pair_ok_s21 <= rdy_pipe[19] && fine_ok_s20 && valid_pk_s20 && old_vpk;
          if (pk_ptr == 6'd63) begin
            pk_ptr  <= 6'd0;
            pk_full <= 1'b1;
          end else begin
            pk_ptr <= pk_ptr + 6'd1;
          end
        end

        take_meta_a_r <= take_best_w;
        take_meta_b_r <= take_best_w;
        fine_re_s22   <= fine_re_s21;
        fine_im_s22   <= fine_im_s21;
        t1_id_s22     <= t1_id_s21;
        if (take_meta_a_r) begin
          best_fre_r   <= fine_re_s22;
          best_t1_id_r <= t1_id_s22;
        end
        if (take_meta_b_r) begin
          best_fim_r   <= fine_im_s22;
        end

        case (det_state)
          ST_IDLE: begin
            if (v_s21 && pair_ok_s21) begin
              det_state    <= ST_TRACK;
              win_cnt      <= 3'd1;
              best_score_r <= pair_sum_s21;
            end
          end

          ST_TRACK: begin
            if (v_s21) begin
              if (pair_ok_s21 && (pair_sum_s21 > best_score_r)) begin
                best_score_r <= pair_sum_s21;
              end
              if (win_cnt == 3'd7) begin
                det_state <= ST_EMIT;
              end else begin
                win_cnt <= win_cnt + 3'd1;
              end
            end
          end

          ST_EMIT: begin
            lts_det_pulse_r  <= 1'b1;
            lts_peak_score_r <= best_score_r[18:3];
            fine_corr_re_r   <= take_meta_a_r ? fine_re_s22 : best_fre_r;
            fine_corr_im_r   <= take_meta_b_r ? fine_im_s22 : best_fim_r;
            lts_lookback_r   <= in_smp_cnt_next - (take_meta_a_r ? t1_id_s22 : best_t1_id_r);
            cool_cnt         <= 8'd0;
            det_state        <= ST_COOL;
          end

          ST_COOL: begin
            if (v_s21) begin
              if (cool_cnt >= 8'd127) begin
                det_state <= ST_IDLE;
              end else begin
                cool_cnt <= cool_cnt + 8'd1;
              end
            end
          end

          default: begin
            det_state <= ST_IDLE;
          end
        endcase
      end
    end
  end

  assign lts_det_pulse      = lts_det_pulse_r;
  assign lts_peak_score     = lts_peak_score_r;
  assign fine_corr_re       = fine_corr_re_r;
  assign fine_corr_im       = fine_corr_im_r;
  assign lts_lookback_to_t1 = lts_lookback_r;
  assign lts_det_cnt        = lts_det_cnt_r;

endmodule

// 7-stage pipelined shift-add vector magnitude (25-bit signed -> 26-bit mag).
module ofdm_lts_vec_mag (
  input  wire               clk,
  input  wire               rst,
  input  wire               v_in,
  input  wire signed [24:0] in_i,
  input  wire signed [24:0] in_q,
  output reg                v_out,
  output reg         [25:0] mag_out
);

  reg        v1, v2, v3, v4, v5, v6;
  reg [24:0] ai_1, aq_1;
  reg [24:0] mx_2, mn_2;
  reg [25:0] l1a_3, l1b_3, l2a_3, l2b_3, l3m_3, l3p_3, mx_3;
  reg [25:0] l1_4, l2_4, l3x_4, l3p_4, mx_4;
  reg [25:0] max01_5, l2_5, l3_5;
  reg [25:0] max01_6, max23_6;

  wire signed [25:0] i_ext = {in_i[24], in_i};
  wire signed [25:0] q_ext = {in_q[24], in_q};
  wire [25:0] abs_i_w = i_ext[25] ? $unsigned(-i_ext) : $unsigned(i_ext);
  wire [25:0] abs_q_w = q_ext[25] ? $unsigned(-q_ext) : $unsigned(q_ext);

  always @(posedge clk) begin
    if (v_in) begin
      ai_1 <= abs_i_w[24:0];
      aq_1 <= abs_q_w[24:0];
    end
    if (v1) begin
      mx_2 <= (ai_1 >= aq_1) ? ai_1 : aq_1;
      mn_2 <= (ai_1 >= aq_1) ? aq_1 : ai_1;
    end
    if (v2) begin
      l1a_3 <= {1'b0, mx_2} + {4'd0, mn_2[24:3]};
      l1b_3 <= {8'd0, mx_2[24:7]};
      l2a_3 <= {1'b0, mx_2} - {5'd0, mx_2[24:4]};
      l2b_3 <= {3'd0, mn_2[24:2]} + {4'd0, mn_2[24:3]};
      l3m_3 <= {4'd0, mx_2[24:3]} + {5'd0, mx_2[24:4]};
      l3p_3 <= {2'd0, mn_2[24:1]} + {4'd0, mn_2[24:3]};
      mx_3  <= {1'b0, mx_2};
    end
    if (v3) begin
      l1_4  <= l1a_3 - l1b_3;
      l2_4  <= l2a_3 + l2b_3;
      l3x_4 <= mx_3  - l3m_3;
      l3p_4 <= l3p_3;
      mx_4  <= mx_3;
    end
    if (v4) begin
      max01_5 <= (mx_4 >= l1_4) ? mx_4 : l1_4;
      l2_5    <= l2_4;
      l3_5    <= l3x_4 + l3p_4;
    end
    if (v5) begin
      max01_6 <= max01_5;
      max23_6 <= (l2_5 >= l3_5) ? l2_5 : l3_5;
    end
    if (v6) begin
      mag_out <= (max01_6 >= max23_6) ? max01_6 : max23_6;
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      v1    <= 1'b0;
      v2    <= 1'b0;
      v3    <= 1'b0;
      v4    <= 1'b0;
      v5    <= 1'b0;
      v6    <= 1'b0;
      v_out <= 1'b0;
    end else begin
      v1    <= v_in;
      v2    <= v1;
      v3    <= v2;
      v4    <= v3;
      v5    <= v4;
      v6    <= v5;
      v_out <= v6;
    end
  end

endmodule
