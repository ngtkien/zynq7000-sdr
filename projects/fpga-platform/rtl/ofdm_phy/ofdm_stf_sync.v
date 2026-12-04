`timescale 1ns/1ps
// Pipelined 250 MHz IEEE 802.11a/g/ax STF Schmidl-Cox & RL-SIG detector.
// - STF detector: lag LAG_STF (16) sliding-window autocorrelation (16 samples)
//   and 32-sample half-window power average E_avg, shift-add magnitude |C|,
//   dual-condition trigger sustained for >= min_plateau valid samples.
// - Wi-Fi 6 RL-SIG detector: lag LAG_RLSIG (80) 64-sample autocorrelation across
//   L-SIG/RL-SIG after lts_locked_pulse.
// - Pipeline latency: 17 clk cycles from triggering in_valid to stf_det_pulse /
//   stf_corr_re / stf_corr_im / he_rlsig_pulse.
module ofdm_stf_sync #(
  parameter integer LAG_STF   = 16,
  parameter integer LAG_RLSIG = 80
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               stat_clear,
  input  wire               en,
  input  wire               he_detect_en,
  input  wire        [7:0]  sc_thresh_num,
  input  wire        [7:0]  min_plateau,
  input  wire        [15:0] pwr_floor,
  input  wire               in_valid,
  input  wire signed [11:0] in_i,
  input  wire signed [11:0] in_q,
  input  wire               lts_locked_pulse,
  output wire               stf_active,
  output wire               stf_det_pulse,
  output wire signed [27:0] stf_corr_re,
  output wire signed [27:0] stf_corr_im,
  output wire               he_rlsig_pulse,
  output wire               he_rlsig_flag,
  output wire        [31:0] stf_det_cnt,
  output wire        [31:0] he_det_cnt
);

  localparam integer WIN_STF   = 16;
  localparam integer WIN_EAVG  = 2 * LAG_STF;
  localparam integer WIN_RLSIG = 64;

  function signed [27:0] sat28;
    input signed [28:0] val;
    begin
      if (!val[28] && val[27]) begin
        sat28 = 28'sd134217727;
      end else if (val[28] && !val[27]) begin
        sat28 = -28'sd134217728;
      end else begin
        sat28 = val[27:0];
      end
    end
  endfunction

  // Local registered control & input boundary FFs for 250 MHz timing closure
  reg               en_r;
  reg               he_detect_en_r;
  reg               stat_clear_r;
  reg               ctrl_rst_r;
  reg               lts_locked_r;
  reg               v_cap;
  reg signed [11:0] in_i_cap, in_q_cap;

  always @(posedge clk) begin
    if (rst) begin
      en_r           <= 1'b0;
      he_detect_en_r <= 1'b0;
      stat_clear_r   <= 1'b0;
      ctrl_rst_r     <= 1'b1;
      lts_locked_r   <= 1'b0;
      v_cap          <= 1'b0;
    end else begin
      en_r           <= en;
      he_detect_en_r <= he_detect_en;
      stat_clear_r   <= stat_clear;
      ctrl_rst_r     <= !en;
      lts_locked_r   <= en && lts_locked_pulse;
      v_cap          <= en_r && in_valid;
    end
  end

  always @(posedge clk) begin
    if (in_valid) begin
      in_i_cap <= in_i;
      in_q_cap <= in_q;
    end
  end

  // -------------------------------------------------------------------------
  // Stage 0: Lag delay buffers (distributed RAM fed from registered in_i/q_cap)
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg signed [11:0] stf_del_i [0:LAG_STF-1];
  (* ram_style = "distributed" *) reg signed [11:0] stf_del_q [0:LAG_STF-1];
  (* ram_style = "distributed" *) reg signed [11:0] rl_del_i  [0:LAG_RLSIG-1];
  (* ram_style = "distributed" *) reg signed [11:0] rl_del_q  [0:LAG_RLSIG-1];

  reg [4:0]  stf_del_ptr;
  reg [6:0]  rl_del_ptr;
  reg        stf_del_full;
  reg        rl_del_full;

  reg               v_s0;
  reg signed [11:0] in_i_s0, in_q_s0;
  reg signed [11:0] del16_i_s0, del16_q_s0;
  reg signed [11:0] del80_i_s0, del80_q_s0;
  reg               stf_del_full_s0, rl_del_full_s0;

  reg        rlsig_armed;
  reg [7:0]  post_lts_cnt;
  reg        rl_win_s0;

  wire rl_win_in = rlsig_armed && (post_lts_cnt >= 8'd70) && (post_lts_cnt <= 8'd165);

  always @(posedge clk) begin
    if (v_cap) begin
      in_i_s0    <= in_i_cap;
      in_q_s0    <= in_q_cap;
      del16_i_s0 <= stf_del_i[stf_del_ptr];
      del16_q_s0 <= stf_del_q[stf_del_ptr];
      del80_i_s0 <= rl_del_i[rl_del_ptr];
      del80_q_s0 <= rl_del_q[rl_del_ptr];

      stf_del_i[stf_del_ptr] <= in_i_cap;
      stf_del_q[stf_del_ptr] <= in_q_cap;
      rl_del_i[rl_del_ptr]   <= in_i_cap;
      rl_del_q[rl_del_ptr]   <= in_q_cap;
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      stf_del_ptr     <= 5'd0;
      rl_del_ptr      <= 7'd0;
      stf_del_full    <= 1'b0;
      rl_del_full     <= 1'b0;
      v_s0            <= 1'b0;
      stf_del_full_s0 <= 1'b0;
      rl_del_full_s0  <= 1'b0;
      rlsig_armed     <= 1'b0;
      post_lts_cnt    <= 8'd0;
      rl_win_s0       <= 1'b0;
    end else begin
      v_s0 <= v_cap;

      if (lts_locked_r) begin
        rlsig_armed  <= 1'b1;
        post_lts_cnt <= v_cap ? 8'd1 : 8'd0;
      end else if (v_cap && rlsig_armed) begin
        if (post_lts_cnt >= 8'd170) begin
          rlsig_armed <= 1'b0;
        end else begin
          post_lts_cnt <= post_lts_cnt + 8'd1;
        end
      end

      if (v_cap) begin
        stf_del_full_s0 <= stf_del_full;
        rl_del_full_s0  <= rl_del_full;
        rl_win_s0       <= lts_locked_r ? 1'b0 : rl_win_in;

        if (stf_del_ptr == LAG_STF - 1) begin
          stf_del_ptr  <= 5'd0;
          stf_del_full <= 1'b1;
        end else begin
          stf_del_ptr <= stf_del_ptr + 5'd1;
        end

        if (rl_del_ptr == LAG_RLSIG - 1) begin
          rl_del_ptr  <= 7'd0;
          rl_del_full <= 1'b1;
        end else begin
          rl_del_ptr <= rl_del_ptr + 7'd1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage 1: DSP48E1 products (reset-free data path for MREG packing)
  // -------------------------------------------------------------------------
  reg               v_s1, stf_del_full_s1, rl_del_full_s1, rl_win_s1;
  reg signed [23:0] sq_i_s1, sq_q_s1;
  reg signed [23:0] p16_ii_s1, p16_qq_s1, p16_qi_s1, p16_iq_s1;
  reg signed [23:0] p80_ii_s1, p80_qq_s1, p80_qi_s1, p80_iq_s1;

  always @(posedge clk) begin
    if (v_s0) begin
      sq_i_s1   <= in_i_s0 * in_i_s0;
      sq_q_s1   <= in_q_s0 * in_q_s0;
      p16_ii_s1 <= in_i_s0 * del16_i_s0;
      p16_qq_s1 <= in_q_s0 * del16_q_s0;
      p16_qi_s1 <= in_q_s0 * del16_i_s0;
      p16_iq_s1 <= in_i_s0 * del16_q_s0;
      p80_ii_s1 <= in_i_s0 * del80_i_s0;
      p80_qq_s1 <= in_q_s0 * del80_q_s0;
      p80_qi_s1 <= in_q_s0 * del80_i_s0;
      p80_iq_s1 <= in_i_s0 * del80_q_s0;
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s1            <= 1'b0;
      stf_del_full_s1 <= 1'b0;
      rl_del_full_s1  <= 1'b0;
      rl_win_s1       <= 1'b0;
    end else begin
      v_s1            <= v_s0;
      stf_del_full_s1 <= stf_del_full_s0;
      rl_del_full_s1  <= rl_del_full_s0;
      rl_win_s1       <= rl_win_s0;
    end
  end

  // -------------------------------------------------------------------------
  // Stage 2: Complex conjugate product combine + instantaneous power
  // -------------------------------------------------------------------------
  reg               v_s2, rl_win_s2;
  reg        [24:0] pwr_s2;
  reg signed [24:0] pr16_re_s2, pr16_im_s2;
  reg signed [24:0] pr80_re_s2, pr80_im_s2;

  always @(posedge clk) begin
    if (v_s1) begin
      pwr_s2     <= {1'b0, sq_i_s1[23:0]} + {1'b0, sq_q_s1[23:0]};
      pr16_re_s2 <= stf_del_full_s1 ? ({{1{p16_ii_s1[23]}}, p16_ii_s1} + {{1{p16_qq_s1[23]}}, p16_qq_s1}) : 25'sd0;
      pr16_im_s2 <= stf_del_full_s1 ? ({{1{p16_qi_s1[23]}}, p16_qi_s1} - {{1{p16_iq_s1[23]}}, p16_iq_s1}) : 25'sd0;
      pr80_re_s2 <= rl_del_full_s1  ? ({{1{p80_ii_s1[23]}}, p80_ii_s1} + {{1{p80_qq_s1[23]}}, p80_qq_s1}) : 25'sd0;
      pr80_im_s2 <= rl_del_full_s1  ? ({{1{p80_qi_s1[23]}}, p80_qi_s1} - {{1{p80_iq_s1[23]}}, p80_iq_s1}) : 25'sd0;
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s2      <= 1'b0;
      rl_win_s2 <= 1'b0;
    end else begin
      v_s2      <= v_s1;
      rl_win_s2 <= rl_win_s1;
    end
  end

  // -------------------------------------------------------------------------
  // Stage 3: Sliding window circular delay memories (distributed RAM)
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg signed [24:0] win16_re_mem  [0:WIN_STF-1];
  (* ram_style = "distributed" *) reg signed [24:0] win16_im_mem  [0:WIN_STF-1];
  (* ram_style = "distributed" *) reg        [24:0] win32_pwr_mem [0:WIN_EAVG-1];
  (* ram_style = "distributed" *) reg signed [24:0] win64_re_mem  [0:WIN_RLSIG-1];
  (* ram_style = "distributed" *) reg signed [24:0] win64_im_mem  [0:WIN_RLSIG-1];
  (* ram_style = "distributed" *) reg        [24:0] win64_pwr_mem [0:WIN_RLSIG-1];

  reg [3:0]  win16_ptr;
  reg [4:0]  win32_ptr;
  reg [5:0]  win64_ptr;
  reg        win16_full, win32_full, win64_full;
  reg [5:0]  stf_warmup_cnt;
  reg [7:0]  rl_warmup_cnt;

  reg               v_s3, stf_rdy_s3, rl_rdy_s3, rl_win_s3;
  reg signed [24:0] new16_re_s3, new16_im_s3, old16_re_s3, old16_im_s3;
  reg        [24:0] new32_pwr_s3, old32_pwr_s3;
  reg signed [24:0] new64_re_s3, new64_im_s3, old64_re_s3, old64_im_s3;
  reg        [24:0] new64_pwr_s3, old64_pwr_s3;

  always @(posedge clk) begin
    if (v_s2) begin
      new16_re_s3  <= pr16_re_s2;
      new16_im_s3  <= pr16_im_s2;
      old16_re_s3  <= win16_full ? win16_re_mem[win16_ptr] : 25'sd0;
      old16_im_s3  <= win16_full ? win16_im_mem[win16_ptr] : 25'sd0;

      new32_pwr_s3 <= pwr_s2;
      old32_pwr_s3 <= win32_full ? win32_pwr_mem[win32_ptr] : 25'd0;

      new64_re_s3  <= pr80_re_s2;
      new64_im_s3  <= pr80_im_s2;
      old64_re_s3  <= win64_full ? win64_re_mem[win64_ptr] : 25'sd0;
      old64_im_s3  <= win64_full ? win64_im_mem[win64_ptr] : 25'sd0;

      new64_pwr_s3 <= pwr_s2;
      old64_pwr_s3 <= win64_full ? win64_pwr_mem[win64_ptr] : 25'd0;

      win16_re_mem[win16_ptr]  <= pr16_re_s2;
      win16_im_mem[win16_ptr]  <= pr16_im_s2;
      win32_pwr_mem[win32_ptr] <= pwr_s2;
      win64_re_mem[win64_ptr]  <= pr80_re_s2;
      win64_im_mem[win64_ptr]  <= pr80_im_s2;
      win64_pwr_mem[win64_ptr] <= pwr_s2;
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      win16_ptr      <= 4'd0;
      win32_ptr      <= 5'd0;
      win64_ptr      <= 6'd0;
      win16_full     <= 1'b0;
      win32_full     <= 1'b0;
      win64_full     <= 1'b0;
      stf_warmup_cnt <= 6'd0;
      rl_warmup_cnt  <= 8'd0;
      v_s3           <= 1'b0;
      stf_rdy_s3     <= 1'b0;
      rl_rdy_s3      <= 1'b0;
      rl_win_s3      <= 1'b0;
    end else begin
      v_s3      <= v_s2;
      rl_win_s3 <= rl_win_s2;
      if (v_s2) begin
        if (win16_ptr == WIN_STF - 1) begin
          win16_ptr  <= 4'd0;
          win16_full <= 1'b1;
        end else begin
          win16_ptr <= win16_ptr + 4'd1;
        end

        if (win32_ptr == WIN_EAVG - 1) begin
          win32_ptr  <= 5'd0;
          win32_full <= 1'b1;
        end else begin
          win32_ptr <= win32_ptr + 5'd1;
        end

        if (win64_ptr == WIN_RLSIG - 1) begin
          win64_ptr  <= 6'd0;
          win64_full <= 1'b1;
        end else begin
          win64_ptr <= win64_ptr + 6'd1;
        end

        stf_rdy_s3 <= (stf_warmup_cnt >= (LAG_STF + WIN_STF - 1));
        if (stf_warmup_cnt < (LAG_STF + WIN_STF)) begin
          stf_warmup_cnt <= stf_warmup_cnt + 6'd1;
        end

        rl_rdy_s3 <= (rl_warmup_cnt >= (LAG_RLSIG + WIN_RLSIG - 1));
        if (rl_warmup_cnt < (LAG_RLSIG + WIN_RLSIG)) begin
          rl_warmup_cnt <= rl_warmup_cnt + 8'd1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage 4: Window diff (new - old)
  // Stage 5: Running sum update (sum + diff)
  // -------------------------------------------------------------------------
  reg               v_s4, stf_rdy_s4, rl_rdy_s4, rl_win_s4;
  reg signed [25:0] dif16_re_s4, dif16_im_s4, dif32_pwr_s4;
  reg signed [25:0] dif64_re_s4, dif64_im_s4, dif64_pwr_s4;

  reg               v_s5, stf_rdy_s5, rl_rdy_s5, rl_win_s5;
  reg signed [28:0] sum16_re_s5, sum16_im_s5;
  reg        [29:0] sum32_pwr_s5;
  reg signed [30:0] sum64_re_s5, sum64_im_s5;
  reg        [30:0] sum64_pwr_s5;

  always @(posedge clk) begin
    if (v_s3) begin
      dif16_re_s4  <= {new16_re_s3[24], new16_re_s3} - {old16_re_s3[24], old16_re_s3};
      dif16_im_s4  <= {new16_im_s3[24], new16_im_s3} - {old16_im_s3[24], old16_im_s3};
      dif32_pwr_s4 <= $signed({1'b0, new32_pwr_s3}) - $signed({1'b0, old32_pwr_s3});
      dif64_re_s4  <= {new64_re_s3[24], new64_re_s3} - {old64_re_s3[24], old64_re_s3};
      dif64_im_s4  <= {new64_im_s3[24], new64_im_s3} - {old64_im_s3[24], old64_im_s3};
      dif64_pwr_s4 <= $signed({1'b0, new64_pwr_s3}) - $signed({1'b0, old64_pwr_s3});
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s4         <= 1'b0;
      stf_rdy_s4   <= 1'b0;
      rl_rdy_s4    <= 1'b0;
      rl_win_s4    <= 1'b0;

      v_s5         <= 1'b0;
      stf_rdy_s5   <= 1'b0;
      rl_rdy_s5    <= 1'b0;
      rl_win_s5    <= 1'b0;
      sum16_re_s5  <= 29'sd0;
      sum16_im_s5  <= 29'sd0;
      sum32_pwr_s5 <= 30'd0;
      sum64_re_s5  <= 31'sd0;
      sum64_im_s5  <= 31'sd0;
      sum64_pwr_s5 <= 31'd0;
    end else begin
      v_s4       <= v_s3;
      stf_rdy_s4 <= stf_rdy_s3;
      rl_rdy_s4  <= rl_rdy_s3;
      rl_win_s4  <= rl_win_s3;

      v_s5       <= v_s4;
      stf_rdy_s5 <= stf_rdy_s4;
      rl_rdy_s5  <= rl_rdy_s4;
      rl_win_s5  <= rl_win_s4;
      if (v_s4) begin
        sum16_re_s5  <= sum16_re_s5  + {{3{dif16_re_s4[25]}}, dif16_re_s4};
        sum16_im_s5  <= sum16_im_s5  + {{3{dif16_im_s4[25]}}, dif16_im_s4};
        sum32_pwr_s5 <= $unsigned($signed({1'b0, sum32_pwr_s5}) + {{5{dif32_pwr_s4[25]}}, dif32_pwr_s4});
        sum64_re_s5  <= sum64_re_s5  + {{5{dif64_re_s4[25]}}, dif64_re_s4};
        sum64_im_s5  <= sum64_im_s5  + {{5{dif64_im_s4[25]}}, dif64_im_s4};
        sum64_pwr_s5 <= $unsigned($signed({1'b0, sum64_pwr_s5}) + {{6{dif64_pwr_s4[25]}}, dif64_pwr_s4});
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stages 6..12: Shift-add vector magnitudes (7 cycles) + aligned E_avg / sum
  // -------------------------------------------------------------------------
  wire        v_s12;
  wire [25:0] c16_mag_s12;
  wire [25:0] c80_mag_s12;

  ofdm_stf_vec_mag u_mag_stf (
    .clk     (clk),
    .rst     (ctrl_rst_r),
    .v_in    (v_s5),
    .in_i    (sum16_re_s5[28:4]),
    .in_q    (sum16_im_s5[28:4]),
    .v_out   (v_s12),
    .mag_out (c16_mag_s12)
  );

  ofdm_stf_vec_mag u_mag_rlsig (
    .clk     (clk),
    .rst     (ctrl_rst_r),
    .v_in    (v_s5),
    .in_i    (sum64_re_s5[30:6]),
    .in_q    (sum64_im_s5[30:6]),
    .v_out   (),
    .mag_out (c80_mag_s12)
  );

  // RL-SIG lag-80 half-window power average: E_rlsig = (E64[n] + E64[n-80]) / 2
  (* ram_style = "distributed" *) reg [24:0] e64_del_mem [0:LAG_RLSIG-1];
  reg [6:0]  e64_del_ptr;
  reg        e64_del_full;
  reg [24:0] e64_cur_s6, e64_old_s6;
  reg [24:0] e80_avg_s7;

  reg               stf_rdy_pipe  [0:6];
  reg               rl_rdy_pipe   [0:6];
  reg               rl_win_pipe   [0:6];
  reg        [23:0] e16_pipe      [0:6];
  reg signed [27:0] sum16_re_pipe [0:6];
  reg signed [27:0] sum16_im_pipe [0:6];
  reg        [24:0] e80_pipe      [0:4];

  integer pi;
  always @(posedge clk) begin
    e16_pipe[0]      <= sum32_pwr_s5[28:5];
    sum16_re_pipe[0] <= sat28(sum16_re_s5);
    sum16_im_pipe[0] <= sat28(sum16_im_s5);

    if (v_s5) begin
      e64_cur_s6 <= sum64_pwr_s5[30:6];
      e64_old_s6 <= e64_del_full ? e64_del_mem[e64_del_ptr] : 25'd0;
      e64_del_mem[e64_del_ptr] <= sum64_pwr_s5[30:6];
    end

    e80_avg_s7 <= ({1'b0, e64_cur_s6} + {1'b0, e64_old_s6}) >> 1;

    for (pi = 0; pi < 6; pi = pi + 1) begin
      e16_pipe[pi + 1]      <= e16_pipe[pi];
      sum16_re_pipe[pi + 1] <= sum16_re_pipe[pi];
      sum16_im_pipe[pi + 1] <= sum16_im_pipe[pi];
    end

    e80_pipe[0] <= e80_avg_s7;
    for (pi = 0; pi < 4; pi = pi + 1) begin
      e80_pipe[pi + 1] <= e80_pipe[pi];
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      e64_del_ptr  <= 7'd0;
      e64_del_full <= 1'b0;
      for (pi = 0; pi < 7; pi = pi + 1) begin
        stf_rdy_pipe[pi] <= 1'b0;
        rl_rdy_pipe[pi]  <= 1'b0;
        rl_win_pipe[pi]  <= 1'b0;
      end
    end else begin
      stf_rdy_pipe[0] <= stf_rdy_s5;
      rl_rdy_pipe[0]  <= rl_rdy_s5;
      rl_win_pipe[0]  <= rl_win_s5;

      if (v_s5) begin
        if (e64_del_ptr == LAG_RLSIG - 1) begin
          e64_del_ptr  <= 7'd0;
          e64_del_full <= 1'b1;
        end else begin
          e64_del_ptr <= e64_del_ptr + 7'd1;
        end
      end

      for (pi = 0; pi < 6; pi = pi + 1) begin
        stf_rdy_pipe[pi + 1] <= stf_rdy_pipe[pi];
        rl_rdy_pipe[pi + 1]  <= rl_rdy_pipe[pi];
        rl_win_pipe[pi + 1]  <= rl_win_pipe[pi];
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage 13: DSP48E1 threshold multiply + floor compare
  // Stage 14: Dual-condition threshold compare
  // Stage 15: Plateau state machines + registered-pulse counters
  // -------------------------------------------------------------------------
  reg [7:0]  sc_thresh_num_r;
  reg [7:0]  min_plateau_r;
  reg [7:0]  min_plat_m1_r;
  reg [15:0] pwr_floor_r;

  (* use_dsp = "yes" *) reg [31:0] thresh16_s13;
  (* use_dsp = "yes" *) reg [31:0] thresh80_s13;

  reg        v_s13, stf_rdy_s13, rl_rdy_s13, rl_win_s13;
  reg        e16_ok_s13, e80_ok_s13;
  reg [31:0] c16_x16_s13;
  reg [31:0] c80_x16_s13;
  reg signed [27:0] sum16_re_s13, sum16_im_s13;

  reg        v_s14, stf_cond_s14, rl_cond_s14, rl_win_s14;
  reg signed [27:0] sum16_re_s14, sum16_im_s14;

  reg        stf_active_r;
  reg        stf_det_pulse_r;
  reg signed [27:0] stf_corr_re_r, stf_corr_im_r;
  reg [7:0]  stf_plat_cnt;
  reg [3:0]  stf_drop_cnt;
  reg [31:0] stf_det_cnt_r;
  reg        stf_cnt_sat_r;

  reg        he_rlsig_pulse_r;
  reg        he_rlsig_flag_r;
  reg        he_fired_r;
  reg [3:0]  rl_plat_cnt;
  reg [31:0] he_det_cnt_r;
  reg        he_cnt_sat_r;

  always @(posedge clk) begin
    sc_thresh_num_r <= sc_thresh_num;
    min_plateau_r   <= min_plateau;
    min_plat_m1_r   <= (min_plateau_r <= 8'd1) ? 8'd0 : (min_plateau_r - 8'd1);
    pwr_floor_r     <= pwr_floor;
    if (v_s12) begin
      thresh16_s13 <= sc_thresh_num_r * e16_pipe[6];
      thresh80_s13 <= sc_thresh_num_r * e80_pipe[4][23:0];
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      v_s13            <= 1'b0;
      stf_rdy_s13      <= 1'b0;
      rl_rdy_s13       <= 1'b0;
      rl_win_s13       <= 1'b0;
      e16_ok_s13       <= 1'b0;
      e80_ok_s13       <= 1'b0;
      c16_x16_s13      <= 32'd0;
      c80_x16_s13      <= 32'd0;
      sum16_re_s13     <= 28'sd0;
      sum16_im_s13     <= 28'sd0;
      v_s14            <= 1'b0;
      stf_cond_s14     <= 1'b0;
      rl_cond_s14      <= 1'b0;
      rl_win_s14       <= 1'b0;
      sum16_re_s14     <= 28'sd0;
      sum16_im_s14     <= 28'sd0;
      stf_active_r     <= 1'b0;
      stf_det_pulse_r  <= 1'b0;
      stf_corr_re_r    <= 28'sd0;
      stf_corr_im_r    <= 28'sd0;
      stf_plat_cnt     <= 8'd0;
      stf_drop_cnt     <= 4'd0;
      stf_det_cnt_r    <= 32'd0;
      stf_cnt_sat_r    <= 1'b0;
      he_rlsig_pulse_r <= 1'b0;
      he_rlsig_flag_r  <= 1'b0;
      he_fired_r       <= 1'b0;
      rl_plat_cnt      <= 4'd0;
      he_det_cnt_r     <= 32'd0;
      he_cnt_sat_r     <= 1'b0;
    end else begin
      stf_det_pulse_r  <= 1'b0;
      he_rlsig_pulse_r <= 1'b0;

      // Increment counters 1 cycle after registered pulse (1 LUT3 CE)
      if (stat_clear_r) begin
        stf_det_cnt_r   <= 32'd0;
        stf_cnt_sat_r   <= 1'b0;
        he_det_cnt_r    <= 32'd0;
        he_cnt_sat_r    <= 1'b0;
        he_rlsig_flag_r <= 1'b0;
      end else begin
        if (stf_det_pulse_r && !stf_cnt_sat_r) begin
          stf_det_cnt_r <= stf_det_cnt_r + 32'd1;
          stf_cnt_sat_r <= (stf_det_cnt_r == 32'hFFFF_FFFE);
        end
        if (he_rlsig_pulse_r && !he_cnt_sat_r) begin
          he_det_cnt_r <= he_det_cnt_r + 32'd1;
          he_cnt_sat_r <= (he_det_cnt_r == 32'hFFFF_FFFE);
        end
      end

      if (ctrl_rst_r) begin
        v_s13        <= 1'b0;
        v_s14        <= 1'b0;
        stf_active_r <= 1'b0;
        stf_plat_cnt <= 8'd0;
        stf_drop_cnt <= 4'd0;
        rl_plat_cnt  <= 4'd0;
        he_fired_r   <= 1'b0;
      end else begin
        // Stage 13
        v_s13        <= v_s12;
        stf_rdy_s13  <= stf_rdy_pipe[6];
        rl_rdy_s13   <= rl_rdy_pipe[6];
        rl_win_s13   <= rl_win_pipe[6];
        e16_ok_s13   <= (e16_pipe[6] >= {8'd0, pwr_floor_r});
        e80_ok_s13   <= (e80_pipe[4] >= {9'd0, pwr_floor_r});
        c16_x16_s13  <= {2'b00, c16_mag_s12, 4'b0000};
        c80_x16_s13  <= {2'b00, c80_mag_s12, 4'b0000};
        sum16_re_s13 <= sum16_re_pipe[6];
        sum16_im_s13 <= sum16_im_pipe[6];

        // Stage 14
        v_s14        <= v_s13;
        stf_cond_s14 <= stf_rdy_s13 && e16_ok_s13 && (c16_x16_s13 >= thresh16_s13);
        rl_cond_s14  <= rl_rdy_s13  && e80_ok_s13 && (c80_x16_s13 >= thresh80_s13);
        rl_win_s14   <= rl_win_s13;
        sum16_re_s14 <= sum16_re_s13;
        sum16_im_s14 <= sum16_im_s13;

        if (lts_locked_r) begin
          he_fired_r  <= 1'b0;
          rl_plat_cnt <= 4'd0;
          if (!stat_clear_r) begin
            he_rlsig_flag_r <= 1'b0;
          end
        end

        // Stage 15: Trigger state machines
        if (v_s14) begin
          if (!stf_active_r) begin
            if (stf_cond_s14) begin
              if (stf_plat_cnt >= min_plat_m1_r) begin
                stf_active_r    <= 1'b1;
                stf_det_pulse_r <= 1'b1;
                stf_corr_re_r   <= sum16_re_s14;
                stf_corr_im_r   <= sum16_im_s14;
                stf_drop_cnt    <= 4'd0;
                he_rlsig_flag_r <= 1'b0;
              end else begin
                stf_plat_cnt <= stf_plat_cnt + 8'd1;
              end
            end else begin
              stf_plat_cnt <= 8'd0;
            end
          end else begin
            if (stf_cond_s14) begin
              stf_drop_cnt <= 4'd0;
            end else if (stf_drop_cnt >= 4'd7) begin
              stf_active_r <= 1'b0;
              stf_plat_cnt <= 8'd0;
              stf_drop_cnt <= 4'd0;
            end else begin
              stf_drop_cnt <= stf_drop_cnt + 4'd1;
            end
          end

          if (he_detect_en_r && rl_win_s14 && !he_fired_r) begin
            if (rl_cond_s14) begin
              if (rl_plat_cnt >= 4'd7) begin
                he_rlsig_pulse_r <= 1'b1;
                he_rlsig_flag_r  <= 1'b1;
                he_fired_r       <= 1'b1;
              end else begin
                rl_plat_cnt <= rl_plat_cnt + 4'd1;
              end
            end else begin
              rl_plat_cnt <= 4'd0;
            end
          end else if (!rl_win_s14) begin
            rl_plat_cnt <= 4'd0;
          end
        end
      end
    end
  end

  assign stf_active     = stf_active_r;
  assign stf_det_pulse  = stf_det_pulse_r;
  assign stf_corr_re    = stf_corr_re_r;
  assign stf_corr_im    = stf_corr_im_r;
  assign he_rlsig_pulse = he_rlsig_pulse_r;
  assign he_rlsig_flag  = he_rlsig_flag_r;
  assign stf_det_cnt    = stf_det_cnt_r;
  assign he_det_cnt     = he_det_cnt_r;

endmodule

// 7-stage pipelined shift-add vector magnitude matching vec_mag_shiftadd() in
// ofdm_rx_sync_fxp.m (each stage <= 2 LUT/CARRY4 levels for 250 MHz closure).
module ofdm_stf_vec_mag (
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
