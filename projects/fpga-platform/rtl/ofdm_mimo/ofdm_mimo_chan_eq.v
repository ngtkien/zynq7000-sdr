`timescale 1ns/1ps
// IEEE 802.11a/g Dual-Channel MIMO Channel Estimator, CPE/SFO Tracker, and Combiner (100 MHz).
// Supports three runtime-selectable profiles via mimo_mode (latched at pkt_start):
//   2'b00 = SISO ch0 (matches ofdm_chan_eq)
//   2'b01 = 1x2 SIMO MRC on standard 802.11a frames:
//             X_hat = (conj(H0)*Y0 + conj(H1)*Y1) / (|H0|^2 + |H1|^2)
//   2'b10 = 2x2 Alamouti STBC matching projects/ofdm-link/sim/octave/ofdm_mimo_2x2.m:
//             Orthogonal [L, L; L, -L] LTF channel estimation -> H00, H01, H10, H11
//             Alamouti SIGNAL pair averaging 0.5*(X0_sig + X1_sig) -> single L-SIG symbol
//             Alamouti DATA pair ML combiner:
//               X0 = (conj(H00)*Y0_0 + H01*conj(Y0_1) + conj(H10)*Y1_0 + H11*conj(Y1_1)) / G
//               X1 = (conj(H01)*Y0_0 - H00*conj(Y0_1) + conj(H11)*Y1_0 - H10*conj(Y1_1)) / G
//             with per-slot CPE+SFO derotation prior to conjugation and order-2/4 CSI weights.
module ofdm_mimo_chan_eq (
  input  wire               clk,
  input  wire               rst,
  input  wire               pkt_start,
  input  wire        [1:0]  mimo_mode,
  input  wire               sfo_track_en,
  input  wire               fft_valid,
  input  wire               fft_sym_first,
  input  wire        [1:0]  fft_sym_slip,
  input  wire        [5:0]  fft_bin_idx,
  input  wire signed [15:0] fft_i,
  input  wire signed [15:0] fft_q,
  output reg         [1:0]  sfo_slip_req,
  input  wire               sfo_slip_ack,
  output reg  signed [15:0] sfo_omega_q26,
  output reg                sfo_update_valid,
  output reg                eq_valid,
  output reg                eq_sym_start,
  output reg                eq_is_lsig,
  output reg         [5:0]  eq_sc_idx,
  output reg  signed [15:0] eq_i,
  output reg  signed [15:0] eq_q,
  output reg         [3:0]  eq_csi,
  output reg         [15:0] ch1_h_pwr_avg,
  output reg         [15:0] last_mrc_gain_q8
);

  localparam [1:0] MODE_SISO     = 2'b00;
  localparam [1:0] MODE_MRC_1X2  = 2'b01;
  localparam [1:0] MODE_ALAMOUTI = 2'b10;

  localparam [2:0] STRM_NONE       = 3'd0;
  localparam [2:0] STRM_MRC_SISO   = 3'd1;
  localparam [2:0] STRM_ALA_DEROT  = 3'd2;
  localparam [2:0] STRM_ALA_LSIG   = 3'd3;
  localparam [2:0] STRM_ALA_PASS0  = 3'd4;
  localparam [2:0] STRM_ALA_PASS1  = 3'd5;

  // -------------------------------------------------------------------------
  // 1. IEEE 802.11a Subcarrier, LTS Reference, and Fixed-Point Helpers
  // -------------------------------------------------------------------------
  function signed [1:0] lts_ref_for_bin;
    input [5:0] bin;
    begin
      case (bin)
        6'd1:  lts_ref_for_bin =  2'sd1;  6'd2:  lts_ref_for_bin = -2'sd1;
        6'd3:  lts_ref_for_bin = -2'sd1;  6'd4:  lts_ref_for_bin =  2'sd1;
        6'd5:  lts_ref_for_bin =  2'sd1;  6'd6:  lts_ref_for_bin = -2'sd1;
        6'd7:  lts_ref_for_bin =  2'sd1;  6'd8:  lts_ref_for_bin = -2'sd1;
        6'd9:  lts_ref_for_bin =  2'sd1;  6'd10: lts_ref_for_bin = -2'sd1;
        6'd11: lts_ref_for_bin = -2'sd1;  6'd12: lts_ref_for_bin = -2'sd1;
        6'd13: lts_ref_for_bin = -2'sd1;  6'd14: lts_ref_for_bin = -2'sd1;
        6'd15: lts_ref_for_bin =  2'sd1;  6'd16: lts_ref_for_bin =  2'sd1;
        6'd17: lts_ref_for_bin = -2'sd1;  6'd18: lts_ref_for_bin = -2'sd1;
        6'd19: lts_ref_for_bin =  2'sd1;  6'd20: lts_ref_for_bin = -2'sd1;
        6'd21: lts_ref_for_bin =  2'sd1;  6'd22: lts_ref_for_bin = -2'sd1;
        6'd23: lts_ref_for_bin =  2'sd1;  6'd24: lts_ref_for_bin =  2'sd1;
        6'd25: lts_ref_for_bin =  2'sd1;  6'd26: lts_ref_for_bin =  2'sd1;
        6'd38: lts_ref_for_bin =  2'sd1;  6'd39: lts_ref_for_bin =  2'sd1;
        6'd40: lts_ref_for_bin = -2'sd1;  6'd41: lts_ref_for_bin = -2'sd1;
        6'd42: lts_ref_for_bin =  2'sd1;  6'd43: lts_ref_for_bin =  2'sd1;
        6'd44: lts_ref_for_bin = -2'sd1;  6'd45: lts_ref_for_bin =  2'sd1;
        6'd46: lts_ref_for_bin = -2'sd1;  6'd47: lts_ref_for_bin =  2'sd1;
        6'd48: lts_ref_for_bin =  2'sd1;  6'd49: lts_ref_for_bin =  2'sd1;
        6'd50: lts_ref_for_bin =  2'sd1;  6'd51: lts_ref_for_bin =  2'sd1;
        6'd52: lts_ref_for_bin =  2'sd1;  6'd53: lts_ref_for_bin = -2'sd1;
        6'd54: lts_ref_for_bin = -2'sd1;  6'd55: lts_ref_for_bin =  2'sd1;
        6'd56: lts_ref_for_bin =  2'sd1;  6'd57: lts_ref_for_bin = -2'sd1;
        6'd58: lts_ref_for_bin =  2'sd1;  6'd59: lts_ref_for_bin = -2'sd1;
        6'd60: lts_ref_for_bin =  2'sd1;  6'd61: lts_ref_for_bin =  2'sd1;
        6'd62: lts_ref_for_bin =  2'sd1;  6'd63: lts_ref_for_bin =  2'sd1;
        default: lts_ref_for_bin = 2'sd0;
      endcase
    end
  endfunction

  function [5:0] data_sc_to_bin;
    input [5:0] sc_idx;
    begin
      if (sc_idx <= 6'd4)       data_sc_to_bin = sc_idx + 6'd38;
      else if (sc_idx <= 6'd17) data_sc_to_bin = sc_idx + 6'd39;
      else if (sc_idx <= 6'd23) data_sc_to_bin = sc_idx + 6'd40;
      else if (sc_idx <= 6'd29) data_sc_to_bin = sc_idx - 6'd23;
      else if (sc_idx <= 6'd42) data_sc_to_bin = sc_idx - 6'd22;
      else                      data_sc_to_bin = sc_idx - 6'd21;
    end
  endfunction

  function signed [15:0] sat16_from_17;
    input signed [16:0] v;
    begin
      if (v > 17'sd32767)       sat16_from_17 = 16'sd32767;
      else if (v < -17'sd32768) sat16_from_17 = -16'sd32768;
      else                      sat16_from_17 = v[15:0];
    end
  endfunction

  function signed [15:0] sat16_from_18;
    input signed [17:0] v;
    begin
      if (v > 18'sd32767)       sat16_from_18 = 16'sd32767;
      else if (v < -18'sd32768) sat16_from_18 = -16'sd32768;
      else                      sat16_from_18 = v[15:0];
    end
  endfunction

  function signed [15:0] sat16_from_26;
    input signed [25:0] v;
    begin
      if (v > 26'sd32767)       sat16_from_26 = 16'sd32767;
      else if (v < -26'sd32768) sat16_from_26 = -16'sd32768;
      else                      sat16_from_26 = v[15:0];
    end
  endfunction

  function [4:0] clz32;
    input [31:0] val;
    integer i;
    reg found;
    begin
      clz32 = 5'd31;
      found = 1'b0;
      for (i = 31; i >= 0; i = i - 1) begin
        if (!found && val[i]) begin
          clz32 = 31 - i;
          found = 1'b1;
        end
      end
    end
  endfunction

  function is_data_bin;
    input [5:0] b;
    begin
      is_data_bin = (((b >= 6'd1) && (b <= 6'd26)) || ((b >= 6'd38) && (b <= 6'd63))) &&
                    (b != 6'd7) && (b != 6'd21) && (b != 6'd43) && (b != 6'd57);
    end
  endfunction

  function [4:0] csi_recip4;
    input [3:0] mant;
    begin
      case (mant)
        4'd8:    csi_recip4 = 5'd16;
        4'd9:    csi_recip4 = 5'd14;
        4'd10:   csi_recip4 = 5'd13;
        4'd11:   csi_recip4 = 5'd12;
        4'd12:   csi_recip4 = 5'd11;
        4'd13:   csi_recip4 = 5'd10;
        4'd14:   csi_recip4 = 5'd9;
        default: csi_recip4 = 5'd9;
      endcase
    end
  endfunction

  function signed [19:0] atan_bam20;
    input [3:0] idx;
    begin
      case (idx)
        4'd0:  atan_bam20 = 20'sd131072; 4'd1:  atan_bam20 = 20'sd77376;
        4'd2:  atan_bam20 = 20'sd40884;  4'd3:  atan_bam20 = 20'sd20753;
        4'd4:  atan_bam20 = 20'sd10417;  4'd5:  atan_bam20 = 20'sd5213;
        4'd6:  atan_bam20 = 20'sd2607;   4'd7:  atan_bam20 = 20'sd1304;
        4'd8:  atan_bam20 = 20'sd652;    4'd9:  atan_bam20 = 20'sd326;
        4'd10: atan_bam20 = 20'sd163;    4'd11: atan_bam20 = 20'sd81;
        4'd12: atan_bam20 = 20'sd41;     4'd13: atan_bam20 = 20'sd20;
        default: atan_bam20 = 20'sd0;
      endcase
    end
  endfunction

  function [31:0] sat32_add33;
    input [32:0] v;
    begin
      sat32_add33 = v[32] ? 32'hFFFFFFFF : v[31:0];
    end
  endfunction

  // -------------------------------------------------------------------------
  // 2. Symbol/Channel Sequencing & Memories
  // -------------------------------------------------------------------------
  reg [1:0]  mimo_mode_r;
  reg        first_sym_seen;
  reg [15:0] sym_idx_r;
  reg        ch_id_r;
  reg [15:0] active_sym_r;
  reg        active_ch_r;

  wire is_dual_ch_w = (mimo_mode_r != MODE_SISO);
  wire is_alamouti_w = (mimo_mode_r == MODE_ALAMOUTI);

  reg [15:0] cur_sym_w;
  reg        cur_ch_w;
  always @(*) begin
    if (fft_valid && fft_sym_first) begin
      if (pkt_start || !first_sym_seen) begin
        cur_sym_w = 16'd0;
        cur_ch_w  = 1'b0;
      end else if (!is_dual_ch_w) begin
        cur_sym_w = sym_idx_r + 16'd1;
        cur_ch_w  = 1'b0;
      end else if (!ch_id_r) begin
        cur_sym_w = sym_idx_r;
        cur_ch_w  = 1'b1;
      end else begin
        cur_sym_w = sym_idx_r + 16'd1;
        cur_ch_w  = 1'b0;
      end
    end else begin
      cur_sym_w = active_sym_r;
      cur_ch_w  = active_ch_r;
    end
  end

  (* ram_style = "distributed" *) reg [31:0] t1_ram_0  [0:63];
  (* ram_style = "distributed" *) reg [31:0] t1_ram_1  [0:63];
  (* ram_style = "block" *)       reg [31:0] h00_ram   [0:63];
  (* ram_style = "block" *)       reg [31:0] h01_ram   [0:63];
  (* ram_style = "block" *)       reg [31:0] h10_ram   [0:63];
  (* ram_style = "block" *)       reg [31:0] h11_ram   [0:63];
  (* ram_style = "distributed" *) reg [31:0] h00_ram_p [0:63];
  (* ram_style = "distributed" *) reg [31:0] h01_ram_p [0:63];
  (* ram_style = "distributed" *) reg [31:0] h10_ram_p [0:63];
  (* ram_style = "distributed" *) reg [31:0] h11_ram_p [0:63];
  (* ram_style = "distributed" *) reg [31:0] g_tmp_ram [0:63];
  (* ram_style = "distributed" *) reg [21:0] inv_ram   [0:63];
  (* ram_style = "distributed" *) reg [9:0]  h2_ram    [0:63];
  (* ram_style = "block" *)       reg [31:0] y0_ram    [0:255];
  (* ram_style = "block" *)       reg [31:0] y1_ram    [0:255];
  (* ram_style = "block" *)       reg [31:0] yd0_a_ram [0:63];
  (* ram_style = "block" *)       reg [31:0] yd1_a_ram [0:63];
  (* ram_style = "block" *)       reg [31:0] yd0_b_ram [0:63];
  (* ram_style = "block" *)       reg [31:0] yd1_b_ram [0:63];

  wire [31:0] t1_rd0_w = t1_ram_0[fft_bin_idx];
  wire [31:0] t1_rd1_w = t1_ram_1[fft_bin_idx];
  wire [31:0] t1_rd_w  = cur_ch_w ? t1_rd1_w : t1_rd0_w;
  wire signed [15:0] t1_rd_i = t1_rd_w[31:16];
  wire signed [15:0] t1_rd_q = t1_rd_w[15:0];

  wire [31:0] hp00_word = h00_ram_p[fft_bin_idx];
  wire [31:0] hp01_word = h01_ram_p[fft_bin_idx];
  wire [31:0] hp10_word = h10_ram_p[fft_bin_idx];
  wire [31:0] hp11_word = h11_ram_p[fft_bin_idx];

  // -------------------------------------------------------------------------
  // 3. Sym 0 (T1) & Sym 1 (T2): Channel Estimation + 4-Engine Radix-4 Divider
  // -------------------------------------------------------------------------
  wire signed [16:0] t2_avg_i_w = ($signed({t1_rd_i[15], t1_rd_i}) + $signed({fft_i[15], fft_i})) >>> 1;
  wire signed [16:0] t2_avg_q_w = ($signed({t1_rd_q[15], t1_rd_q}) + $signed({fft_q[15], fft_q})) >>> 1;
  wire signed [16:0] t2_dif_i_w = ($signed({t1_rd_i[15], t1_rd_i}) - $signed({fft_i[15], fft_i})) >>> 1;
  wire signed [16:0] t2_dif_q_w = ($signed({t1_rd_q[15], t1_rd_q}) - $signed({fft_q[15], fft_q})) >>> 1;
  wire signed [1:0]  t2_lref_w  = lts_ref_for_bin(fft_bin_idx);

  reg               t2_v_s0, t2_ch_s0;
  reg [5:0]         t2_bin_s0;
  reg signed [15:0] t2_ha_i_s0, t2_ha_q_s0;
  reg signed [15:0] t2_hb_i_s0, t2_hb_q_s0;

  reg               t2_v_s1, t2_ch_s1;
  reg [5:0]         t2_bin_s1;
  reg [31:0]        t2_sqai_s1, t2_sqaq_s1, t2_sqbi_s1, t2_sqbq_s1;

  reg               t2_v_s2, t2_ch_s2;
  reg [5:0]         t2_bin_s2;
  reg [31:0]        t2_mag2_s2;

  reg               t2_v_s3;
  reg [5:0]         t2_bin_s3;
  reg               t2_zero_s3;
  reg [5:0]         t2_sh_s3;
  reg [15:0]        t2_dlo_s3;
  reg [4:0]         t2_clz_s3;
  reg [3:0]         t2_top4_s3;

  reg [37:0]        h2_sum_r;
  reg [37:0]        h0_sum_r;
  reg [37:0]        h1_sum_r;
  reg               mean_calc_done;
  reg [1:0]         mean_step;
  reg [31:0]        mean_h2_r;
  reg               mean_zero_r;
  reg [4:0]         mean_clz_r;
  reg [3:0]         mean_top4_r;
  reg [4:0]         mean_inv_r;

  // MRC gain Q8.8 divider (computes (h2_sum_r * 256) / h0_sum_r once per packet)
  reg               gain_div_active;
  reg [4:0]         gain_div_step;
  reg [45:0]        gain_div_rem;
  reg [37:0]        gain_div_den;
  reg [15:0]        gain_div_q;

  wire [37:0] mean_h2_sum_w = (h2_sum_r >> 6) + (h2_sum_r >> 8) +
                              (h2_sum_r >> 10) + (h2_sum_r >> 12);
  wire [37:0] mean_h1_sum_w = (h1_sum_r >> 6) + (h1_sum_r >> 8) +
                              (h1_sum_r >> 10) + (h1_sum_r >> 12);
  wire [31:0] mean_sh_w     = mean_h2_r << mean_clz_r;

  wire        t2_final_ch_s2 = (!is_dual_ch_w) ? !t2_ch_s2 : t2_ch_s2;
  wire [32:0] g_sum33_w      = (is_dual_ch_w && t2_ch_s2) ?
                               ({1'b0, g_tmp_ram[t2_bin_s2]} + {1'b0, t2_mag2_s2}) :
                               {1'b0, t2_mag2_s2};
  wire [31:0] g_final_w      = sat32_add33(g_sum33_w);

  wire [4:0]  clz_w  = clz32(g_final_w);
  wire [31:0] norm_w = g_final_w << clz_w;

  (* ram_style = "distributed" *) reg [26:0] div_q_mem0 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem1 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem2 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem3 [0:15];

  reg [3:0]  dq_wr_ptr [0:3];
  reg [3:0]  dq_rd_ptr [0:3];
  reg        eng_busy  [0:3];
  reg        eng_done  [0:3];
  reg [2:0]  eng_step  [0:3];
  reg [5:0]  eng_bin   [0:3];
  reg [5:0]  eng_sh    [0:3];
  reg [16:0] eng_d     [0:3];
  reg [16:0] eng_rem   [0:3];
  reg [15:0] eng_q     [0:3];

  wire [26:0] dq_rd_w0 = div_q_mem0[dq_rd_ptr[0]];
  wire [26:0] dq_rd_w1 = div_q_mem1[dq_rd_ptr[1]];
  wire [26:0] dq_rd_w2 = div_q_mem2[dq_rd_ptr[2]];
  wire [26:0] dq_rd_w3 = div_q_mem3[dq_rd_ptr[3]];

  wire [26:0] dq_wr_word = {t2_zero_s3, t2_bin_s3[5:2], t2_sh_s3, t2_dlo_s3};
  wire        dq_push_w  = t2_v_s3 && is_data_bin(t2_bin_s3);
  wire        dq_we0     = dq_push_w && (t2_bin_s3[1:0] == 2'd0);
  wire        dq_we1     = dq_push_w && (t2_bin_s3[1:0] == 2'd1);
  wire        dq_we2     = dq_push_w && (t2_bin_s3[1:0] == 2'd2);
  wire        dq_we3     = dq_push_w && (t2_bin_s3[1:0] == 2'd3);

  always @(posedge clk) begin
    if (dq_we0) div_q_mem0[dq_wr_ptr[0]] <= dq_wr_word;
    if (dq_we1) div_q_mem1[dq_wr_ptr[1]] <= dq_wr_word;
    if (dq_we2) div_q_mem2[dq_wr_ptr[2]] <= dq_wr_word;
    if (dq_we3) div_q_mem3[dq_wr_ptr[3]] <= dq_wr_word;
  end

  wire [1:0]  inv_grant_idx = eng_done[0] ? 2'd0 :
                              eng_done[1] ? 2'd1 :
                              eng_done[2] ? 2'd2 : 2'd3;
  wire        inv_wr_en     = eng_done[0] || eng_done[1] || eng_done[2] || eng_done[3];
  wire [5:0]  inv_wr_addr   = eng_bin[inv_grant_idx];
  wire [21:0] inv_wr_data   = {eng_sh[inv_grant_idx], eng_q[inv_grant_idx]};
  wire        div_busy_w    = eng_busy[0] || eng_busy[1] || eng_busy[2] || eng_busy[3] ||
                              eng_done[0] || eng_done[1] || eng_done[2] || eng_done[3] ||
                              (dq_wr_ptr[0] != dq_rd_ptr[0]) ||
                              (dq_wr_ptr[1] != dq_rd_ptr[1]) ||
                              (dq_wr_ptr[2] != dq_rd_ptr[2]) ||
                              (dq_wr_ptr[3] != dq_rd_ptr[3]);

  always @(posedge clk) begin
    if (inv_wr_en) begin
      inv_ram[inv_wr_addr] <= inv_wr_data;
    end
  end

  integer ei;
  reg [26:0] eng_pop_word;
  reg [17:0] r4_t1, r4_t2;
  reg        r4_b1, r4_b0;
  reg [16:0] r4_r1, r4_r2;
  reg [46:0] gdiv_sub_w;

  always @(posedge clk) begin
    if (rst) begin
      t2_v_s0 <= 1'b0; t2_ch_s0 <= 1'b0; t2_bin_s0 <= 6'd0;
      t2_ha_i_s0 <= 16'sd0; t2_ha_q_s0 <= 16'sd0; t2_hb_i_s0 <= 16'sd0; t2_hb_q_s0 <= 16'sd0;
      t2_v_s1 <= 1'b0; t2_ch_s1 <= 1'b0; t2_bin_s1 <= 6'd0;
      t2_sqai_s1 <= 32'd0; t2_sqaq_s1 <= 32'd0; t2_sqbi_s1 <= 32'd0; t2_sqbq_s1 <= 32'd0;
      t2_v_s2 <= 1'b0; t2_ch_s2 <= 1'b0; t2_bin_s2 <= 6'd0; t2_mag2_s2 <= 32'd0;
      t2_v_s3 <= 1'b0; t2_bin_s3 <= 6'd0; t2_zero_s3 <= 1'b0; t2_sh_s3 <= 6'd0; t2_dlo_s3 <= 16'd0;
      t2_clz_s3 <= 5'd0; t2_top4_s3 <= 4'd0;
      h2_sum_r <= 38'd0; h0_sum_r <= 38'd0; h1_sum_r <= 38'd0;
      mean_calc_done <= 1'b0; mean_step <= 2'd0;
      mean_h2_r <= 32'd0; mean_zero_r <= 1'b1; mean_clz_r <= 5'd0;
      mean_top4_r <= 4'd8; mean_inv_r <= 5'd16;
      ch1_h_pwr_avg <= 16'd0;
      last_mrc_gain_q8 <= 16'd0;
      gain_div_active <= 1'b0; gain_div_step <= 5'd0;
      gain_div_rem <= 46'd0; gain_div_den <= 38'd0; gain_div_q <= 16'd0;
      for (ei = 0; ei < 4; ei = ei + 1) begin
        dq_wr_ptr[ei] <= 4'd0; dq_rd_ptr[ei] <= 4'd0;
        eng_busy[ei]  <= 1'b0; eng_done[ei]  <= 1'b0; eng_step[ei] <= 3'd0;
        eng_bin[ei]   <= 6'd0; eng_sh[ei]    <= 6'd0; eng_d[ei]    <= 17'd0;
        eng_rem[ei]   <= 17'd0; eng_q[ei]    <= 16'd0;
      end
    end else begin
      if (fft_valid && (cur_sym_w == 16'd0)) begin
        if (!cur_ch_w) t1_ram_0[fft_bin_idx] <= {fft_i, fft_q};
        else           t1_ram_1[fft_bin_idx] <= {fft_i, fft_q};
      end

      if (pkt_start) begin
        t2_v_s0 <= 1'b0; t2_v_s1 <= 1'b0; t2_v_s2 <= 1'b0; t2_v_s3 <= 1'b0;
        h2_sum_r <= 38'd0; h0_sum_r <= 38'd0; h1_sum_r <= 38'd0;
        mean_calc_done <= 1'b0; mean_step <= 2'd0;
        mean_zero_r <= 1'b1; mean_inv_r <= 5'd16;
        gain_div_active <= 1'b0;
        for (ei = 0; ei < 4; ei = ei + 1) begin
          dq_wr_ptr[ei] <= 4'd0; dq_rd_ptr[ei] <= 4'd0;
          eng_busy[ei]  <= 1'b0; eng_done[ei]  <= 1'b0; eng_step[ei] <= 3'd0;
        end
      end else begin
        // Sym 1 Stage 0: H estimation
        t2_v_s0   <= fft_valid && (cur_sym_w == 16'd1);
        t2_ch_s0  <= cur_ch_w;
        t2_bin_s0 <= fft_bin_idx;
        if (t2_lref_w == 2'sd1) begin
          t2_ha_i_s0 <= t2_avg_i_w[15:0];
          t2_ha_q_s0 <= t2_avg_q_w[15:0];
          t2_hb_i_s0 <= is_alamouti_w ? t2_dif_i_w[15:0] : 16'sd0;
          t2_hb_q_s0 <= is_alamouti_w ? t2_dif_q_w[15:0] : 16'sd0;
        end else if (t2_lref_w == -2'sd1) begin
          t2_ha_i_s0 <= sat16_from_17(-t2_avg_i_w);
          t2_ha_q_s0 <= sat16_from_17(-t2_avg_q_w);
          t2_hb_i_s0 <= is_alamouti_w ? sat16_from_17(-t2_dif_i_w) : 16'sd0;
          t2_hb_q_s0 <= is_alamouti_w ? sat16_from_17(-t2_dif_q_w) : 16'sd0;
        end else begin
          t2_ha_i_s0 <= 16'sd0; t2_ha_q_s0 <= 16'sd0;
          t2_hb_i_s0 <= 16'sd0; t2_hb_q_s0 <= 16'sd0;
        end

        if (t2_v_s0) begin
          if (!t2_ch_s0) begin
            h00_ram[t2_bin_s0]   <= {t2_ha_i_s0, t2_ha_q_s0};
            h00_ram_p[t2_bin_s0] <= {t2_ha_i_s0, t2_ha_q_s0};
            h01_ram[t2_bin_s0]   <= {t2_hb_i_s0, t2_hb_q_s0};
            h01_ram_p[t2_bin_s0] <= {t2_hb_i_s0, t2_hb_q_s0};
          end else begin
            h10_ram[t2_bin_s0]   <= {t2_ha_i_s0, t2_ha_q_s0};
            h10_ram_p[t2_bin_s0] <= {t2_ha_i_s0, t2_ha_q_s0};
            h11_ram[t2_bin_s0]   <= {t2_hb_i_s0, t2_hb_q_s0};
            h11_ram_p[t2_bin_s0] <= {t2_hb_i_s0, t2_hb_q_s0};
          end
        end

        // Sym 1 Stage 1: |H|^2 terms
        t2_v_s1    <= t2_v_s0;
        t2_ch_s1   <= t2_ch_s0;
        t2_bin_s1  <= t2_bin_s0;
        t2_sqai_s1 <= $signed(t2_ha_i_s0) * $signed(t2_ha_i_s0);
        t2_sqaq_s1 <= $signed(t2_ha_q_s0) * $signed(t2_ha_q_s0);
        t2_sqbi_s1 <= $signed(t2_hb_i_s0) * $signed(t2_hb_i_s0);
        t2_sqbq_s1 <= $signed(t2_hb_q_s0) * $signed(t2_hb_q_s0);

        // Sym 1 Stage 2: per-channel |H|^2 sum -> g_tmp_ram or final G
        t2_v_s2    <= t2_v_s1;
        t2_ch_s2   <= t2_ch_s1;
        t2_bin_s2  <= t2_bin_s1;
        t2_mag2_s2 <= sat32_add33({1'b0, t2_sqai_s1} + {1'b0, t2_sqaq_s1} +
                                  {1'b0, t2_sqbi_s1} + {1'b0, t2_sqbq_s1});

        if (t2_v_s2 && is_dual_ch_w && !t2_ch_s2) begin
          g_tmp_ram[t2_bin_s2] <= t2_mag2_s2;
        end

        if (t2_v_s2 && is_data_bin(t2_bin_s2)) begin
          if (!t2_ch_s2) begin
            h0_sum_r <= h0_sum_r + {6'd0, t2_mag2_s2};
          end else begin
            h1_sum_r <= h1_sum_r + {6'd0, t2_mag2_s2};
          end
          if (t2_final_ch_s2) begin
            h2_sum_r <= h2_sum_r + {6'd0, g_final_w};
          end
        end

        // Sym 1 Stage 3: CLZ & normalize G when final channel for bin arrives
        t2_v_s3    <= t2_v_s2 && t2_final_ch_s2;
        t2_bin_s3  <= t2_bin_s2;
        t2_zero_s3 <= (g_final_w == 32'd0);
        t2_sh_s3   <= 6'd35 - {1'b0, clz_w};
        t2_dlo_s3  <= norm_w[30:15];
        t2_clz_s3  <= clz_w;
        t2_top4_s3 <= norm_w[31:28];

        // Mean CSI denominator & MIMO SNR telemetry
        if ((mean_step == 2'd0) && !mean_calc_done &&
            fft_valid && (cur_sym_w == 16'd2) && !cur_ch_w && (fft_bin_idx == 6'd16)) begin
          mean_h2_r <= mean_h2_sum_w[31:0];
          mean_step <= 2'd1;
          if (!is_dual_ch_w) begin
            ch1_h_pwr_avg    <= 16'd0;
            last_mrc_gain_q8 <= 16'h0100;
          end else begin
            ch1_h_pwr_avg <= (|mean_h1_sum_w[37:24]) ? 16'hFFFF : mean_h1_sum_w[23:8];
            if (h0_sum_r == 38'd0) begin
              last_mrc_gain_q8 <= 16'hFFFF;
            end else if ({8'd0, h2_sum_r} >= {h0_sum_r, 8'd0}) begin
              last_mrc_gain_q8 <= 16'hFFFF;
            end else begin
              gain_div_active <= 1'b1;
              gain_div_step   <= 5'd0;
              gain_div_rem    <= {8'd0, h2_sum_r};
              gain_div_den    <= h0_sum_r;
              gain_div_q      <= 16'd0;
            end
          end
        end else if (mean_step == 2'd1) begin
          mean_zero_r <= (mean_h2_r == 32'd0);
          mean_clz_r  <= clz32(mean_h2_r);
          mean_step   <= 2'd2;
        end else if (mean_step == 2'd2) begin
          mean_top4_r <= mean_sh_w[31:28];
          mean_step   <= 2'd3;
        end else if (mean_step == 2'd3) begin
          mean_inv_r     <= csi_recip4(mean_top4_r);
          mean_calc_done <= 1'b1;
          mean_step      <= 2'd0;
        end

        // 16-step shift-subtract divider for Q8.8 MRC/MIMO gain: (h2_sum_r << 8) / h0_sum_r
        if (gain_div_active) begin
          if (gain_div_step <= 5'd7) begin
            // Align integer bits [15:8]: compare (h2_sum >> (7-step)) vs h0_sum
            if (gain_div_step == 5'd0) begin
              // Start by testing h2_sum / h0_sum integer quotient (7..0 bits via shift)
              gain_div_rem  <= {8'd0, h2_sum_r} >> 7;
              gain_div_step <= 5'd1;
            end else begin
              gdiv_sub_w = {1'b0, gain_div_rem};
              if (gdiv_sub_w >= {9'd0, gain_div_den}) begin
                gain_div_rem <= ((gdiv_sub_w - {9'd0, gain_div_den}) << 1) |
                                (({8'd0, h2_sum_r} >> (7 - gain_div_step)) & 46'd1);
                gain_div_q   <= {gain_div_q[14:0], 1'b1};
              end else begin
                gain_div_rem <= (gain_div_rem << 1) |
                                (({8'd0, h2_sum_r} >> (7 - gain_div_step)) & 46'd1);
                gain_div_q   <= {gain_div_q[14:0], 1'b0};
              end
              gain_div_step <= gain_div_step + 5'd1;
            end
          end else if (gain_div_step <= 5'd16) begin
            gdiv_sub_w = {1'b0, gain_div_rem};
            if (gdiv_sub_w >= {9'd0, gain_div_den}) begin
              gain_div_rem <= (gdiv_sub_w - {9'd0, gain_div_den}) << 1;
              gain_div_q   <= {gain_div_q[14:0], 1'b1};
            end else begin
              gain_div_rem <= gain_div_rem << 1;
              gain_div_q   <= {gain_div_q[14:0], 1'b0};
            end
            if (gain_div_step == 5'd16) begin
              gain_div_active <= 1'b0;
              last_mrc_gain_q8 <= ({gain_div_q[14:0], (gdiv_sub_w >= {9'd0, gain_div_den})});
            end else begin
              gain_div_step <= gain_div_step + 5'd1;
            end
          end
        end

        if (t2_v_s3) begin
          h2_ram[t2_bin_s3] <= {t2_zero_s3, t2_clz_s3, t2_top4_s3};
        end
        if (dq_push_w) begin
          dq_wr_ptr[t2_bin_s3[1:0]] <= dq_wr_ptr[t2_bin_s3[1:0]] + 4'd1;
        end
        if (inv_wr_en) begin
          eng_done[inv_grant_idx] <= 1'b0;
        end

        for (ei = 0; ei < 4; ei = ei + 1) begin
          case (ei)
            0: eng_pop_word = dq_rd_w0;
            1: eng_pop_word = dq_rd_w1;
            2: eng_pop_word = dq_rd_w2;
            default: eng_pop_word = dq_rd_w3;
          endcase

          if (!eng_busy[ei] && !eng_done[ei]) begin
            if (dq_wr_ptr[ei] != dq_rd_ptr[ei]) begin
              dq_rd_ptr[ei] <= dq_rd_ptr[ei] + 4'd1;
              eng_bin[ei]   <= {eng_pop_word[25:22], ei[1:0]};
              if (eng_pop_word[26]) begin
                eng_sh[ei]   <= 6'd0;
                eng_q[ei]    <= 16'd0;
                eng_done[ei] <= 1'b1;
              end else begin
                eng_sh[ei]   <= eng_pop_word[21:16];
                eng_d[ei]    <= {1'b1, eng_pop_word[15:0]};
                eng_rem[ei]  <= 17'd65535;
                eng_q[ei]    <= 16'd0;
                eng_step[ei] <= 3'd0;
                eng_busy[ei] <= 1'b1;
              end
            end
          end else if (eng_busy[ei]) begin
            r4_t1 = {eng_rem[ei], 1'b1};
            r4_b1 = (r4_t1 >= {1'b0, eng_d[ei]});
            r4_r1 = r4_b1 ? (r4_t1 - {1'b0, eng_d[ei]}) : r4_t1[16:0];
            r4_t2 = {r4_r1, 1'b1};
            r4_b0 = (r4_t2 >= {1'b0, eng_d[ei]});
            r4_r2 = r4_b0 ? (r4_t2 - {1'b0, eng_d[ei]}) : r4_t2[16:0];

            eng_rem[ei] <= r4_r2;
            eng_q[ei]   <= {eng_q[ei][13:0], r4_b1, r4_b0};
            if (eng_step[ei] == 3'd7) begin
              eng_busy[ei] <= 1'b0;
              eng_done[ei] <= 1'b1;
            end else begin
              eng_step[ei] <= eng_step[ei] + 3'd1;
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // 4. Sym >= 2: Y0/Y1 BRAMs, Pilot Correlation (SISO/MRC/Alamouti) & CPE CORDIC
  // -------------------------------------------------------------------------
  reg [6:0]  pilot_sr;
  reg [1:0]  y_wr_bank;
  reg        pol_a_pair_r;
  reg        pol_b_pair_r;

  wire is_sym_ge2    = fft_valid && (cur_sym_w >= 16'd2);
  wire is_pilot_bin  = (fft_bin_idx == 6'd43) || (fft_bin_idx == 6'd57) ||
                       (fft_bin_idx == 6'd7)  || (fft_bin_idx == 6'd21);
  wire p_base_neg    = (fft_bin_idx == 6'd21);

  wire [6:0] pilot_sr_nxt_w = {pilot_sr[5:0], pilot_sr[6] ^ pilot_sr[3]};
  wire [6:0] pilot_sr_2_w   = {pilot_sr_nxt_w[5:0], pilot_sr_nxt_w[6] ^ pilot_sr_nxt_w[3]};

  wire pol_cur_neg_w = pilot_sr[6] ^ pilot_sr[3];
  wire pol_nxt_neg_w = pilot_sr_nxt_w[6] ^ pilot_sr_nxt_w[3];

  wire ala_is_lsig_w = is_alamouti_w && ((cur_sym_w == 16'd2) || (cur_sym_w == 16'd3));
  wire ala_slot_b_w  = is_alamouti_w && cur_sym_w[0]; // sym 3 (L-SIG_B), 5 (D1), 7 (D3)...

  wire pa_neg_eff_w = ala_is_lsig_w ? 1'b0 : (ala_slot_b_w ? pol_a_pair_r : pol_cur_neg_w);
  wire pb_neg_eff_w = ala_is_lsig_w ? 1'b0 : (ala_slot_b_w ? pol_b_pair_r : pol_nxt_neg_w);

  wire pa_sign_neg_w = pa_neg_eff_w ^ p_base_neg;
  wire pb_sign_neg_w = pb_neg_eff_w ^ p_base_neg;

  wire signed [15:0] hp_a_i = cur_ch_w ? $signed(hp10_word[31:16]) : $signed(hp00_word[31:16]);
  wire signed [15:0] hp_a_q = cur_ch_w ? $signed(hp10_word[15:0])  : $signed(hp00_word[15:0]);
  wire signed [15:0] hp_b_i = cur_ch_w ? $signed(hp11_word[31:16]) : $signed(hp01_word[31:16]);
  wire signed [15:0] hp_b_q = cur_ch_w ? $signed(hp11_word[15:0])  : $signed(hp01_word[15:0]);

  reg signed [16:0] ep_i_comb, ep_q_comb;
  always @(*) begin
    if (!is_alamouti_w) begin
      ep_i_comb = pa_sign_neg_w ? -$signed({hp_a_i[15], hp_a_i}) : $signed({hp_a_i[15], hp_a_i});
      ep_q_comb = pa_sign_neg_w ? -$signed({hp_a_q[15], hp_a_q}) : $signed({hp_a_q[15], hp_a_q});
    end else if (!ala_slot_b_w) begin
      // Slot A: Ha * P_a + Hb * P_b
      ep_i_comb = (pa_sign_neg_w ? -$signed({hp_a_i[15], hp_a_i}) : $signed({hp_a_i[15], hp_a_i})) +
                  (pb_sign_neg_w ? -$signed({hp_b_i[15], hp_b_i}) : $signed({hp_b_i[15], hp_b_i}));
      ep_q_comb = (pa_sign_neg_w ? -$signed({hp_a_q[15], hp_a_q}) : $signed({hp_a_q[15], hp_a_q})) +
                  (pb_sign_neg_w ? -$signed({hp_b_q[15], hp_b_q}) : $signed({hp_b_q[15], hp_b_q}));
    end else begin
      // Slot B: -Ha * conj(P_b) + Hb * conj(P_a)
      ep_i_comb = (pb_sign_neg_w ?  $signed({hp_a_i[15], hp_a_i}) : -$signed({hp_a_i[15], hp_a_i})) +
                  (pa_sign_neg_w ? -$signed({hp_b_i[15], hp_b_i}) :  $signed({hp_b_i[15], hp_b_i}));
      ep_q_comb = (pb_sign_neg_w ?  $signed({hp_a_q[15], hp_a_q}) : -$signed({hp_a_q[15], hp_a_q})) +
                  (pa_sign_neg_w ? -$signed({hp_b_q[15], hp_b_q}) :  $signed({hp_b_q[15], hp_b_q}));
    end
  end

  reg               p_v_s1, p_clr_s1, p_ch_s1;
  reg        [5:0]  p_bin_s1;
  reg signed [15:0] p_yi_s1, p_yq_s1;
  reg signed [16:0] p_epi_s1, p_epq_s1;

  reg               p_v_s2, p_clr_s2, p_ch_s2;
  reg        [5:0]  p_bin_s2;
  reg signed [34:0] p_zre_s2, p_zim_s2;

  reg signed [36:0] pilot_acc_re, pilot_acc_im;
  reg signed [35:0] zp_re [0:3];
  reg signed [35:0] zp_im [0:3];
  reg        [2:0]  sfo_calc_state;
  reg        [4:0]  sfo_norm_sh_r;
  reg signed [35:0] sfo_p_re, sfo_p_im;
  reg signed [35:0] sfo_acc_re, sfo_acc_im;
  reg        [1:0]  cur_sym_slip_r;

  reg        p63_v_d1, p63_v_d2, p63_v_d3, p63_v_d4;
  reg [1:0]  p63_bank_d1, p63_bank_d2, p63_bank_d3;
  reg        p63_lsig_d1, p63_lsig_d2, p63_lsig_d3;
  reg        p63_slotb_d1, p63_slotb_d2, p63_slotb_d3;
  reg [1:0]  p63_slip_d1, p63_slip_d2, p63_slip_d3;
  reg        sfo_expect_vec_r;

  wire cpe_fits_28 = ((&pilot_acc_re[36:27]) || (~|pilot_acc_re[36:27])) &&
                     ((&pilot_acc_im[36:27]) || (~|pilot_acc_im[36:27]));
  wire signed [27:0] cpe_vx_w = cpe_fits_28 ? pilot_acc_re[27:0] : pilot_acc_re[36:9];
  wire signed [27:0] cpe_vy_w = cpe_fits_28 ? pilot_acc_im[27:0] : pilot_acc_im[36:9];

  wire sfo_fits_28 = ((&sfo_acc_re[35:27]) || (~|sfo_acc_re[35:27])) &&
                     ((&sfo_acc_im[35:27]) || (~|sfo_acc_im[35:27]));
  wire signed [27:0] sfo_vx_w = sfo_fits_28 ? sfo_acc_re[27:0] : sfo_acc_re[35:8];
  wire signed [27:0] sfo_vy_w = sfo_fits_28 ? sfo_acc_im[27:0] : sfo_acc_im[35:8];

  // 2-pass 14-step iterative 20-bit BAM vectoring FSM
  reg               vec_active_r, vec_pass_r;
  reg        [3:0]  vec_step_r;
  reg               vec_zero_r;
  reg               cordic_vec_out_valid_r;
  reg signed [33:0] vec_x_r, vec_y_r;
  reg signed [19:0] vec_a_r;
  reg signed [27:0] sfo_vx_pend_r, sfo_vy_pend_r;
  reg signed [19:0] cordic_vec_angle_r;

  wire signed [33:0] cpe_vx_sc_w = {{2{cpe_vx_w[27]}}, cpe_vx_w, 4'b0000};
  wire signed [33:0] cpe_vy_sc_w = {{2{cpe_vy_w[27]}}, cpe_vy_w, 4'b0000};
  wire signed [33:0] sfo_vx_sc_w = {{2{sfo_vx_pend_r[27]}}, sfo_vx_pend_r, 4'b0000};
  wire signed [33:0] sfo_vy_sc_w = {{2{sfo_vy_pend_r[27]}}, sfo_vy_pend_r, 4'b0000};

  wire signed [33:0] vec_nx_w = vec_y_r[33] ? (vec_x_r - (vec_y_r >>> vec_step_r)) : (vec_x_r + (vec_y_r >>> vec_step_r));
  wire signed [33:0] vec_ny_w = vec_y_r[33] ? (vec_y_r + (vec_x_r >>> vec_step_r)) : (vec_y_r - (vec_x_r >>> vec_step_r));
  wire signed [19:0] vec_na_w = vec_y_r[33] ? (vec_a_r - atan_bam20(vec_step_r)) : (vec_a_r + atan_bam20(vec_step_r));

  wire               cordic_vec_out_valid = cordic_vec_out_valid_r;
  wire signed [19:0] cordic_vec_angle     = cordic_vec_angle_r;

  always @(posedge clk) begin
    if (p63_v_d3) begin
      if (!cpe_vx_w[27]) begin
        vec_x_r <= cpe_vx_sc_w; vec_y_r <= cpe_vy_sc_w; vec_a_r <= 20'sd0;
      end else if (!cpe_vy_w[27]) begin
        vec_x_r <= cpe_vy_sc_w; vec_y_r <= -cpe_vx_sc_w; vec_a_r <= 20'sd262144;
      end else begin
        vec_x_r <= -cpe_vy_sc_w; vec_y_r <= cpe_vx_sc_w; vec_a_r <= -20'sd262144;
      end
    end else if (vec_active_r) begin
      if (vec_step_r == 4'd13) begin
        cordic_vec_angle_r <= vec_zero_r ? 20'sd0 : vec_na_w;
        if (!vec_pass_r) begin
          if (!sfo_vx_pend_r[27]) begin
            vec_x_r <= sfo_vx_sc_w; vec_y_r <= sfo_vy_sc_w; vec_a_r <= 20'sd0;
          end else if (!sfo_vy_pend_r[27]) begin
            vec_x_r <= sfo_vy_sc_w; vec_y_r <= -sfo_vx_sc_w; vec_a_r <= 20'sd262144;
          end else begin
            vec_x_r <= -sfo_vy_sc_w; vec_y_r <= sfo_vx_sc_w; vec_a_r <= -20'sd262144;
          end
        end
      end else begin
        vec_x_r <= vec_nx_w; vec_y_r <= vec_ny_w; vec_a_r <= vec_na_w;
      end
    end

    if (p63_v_d4) begin
      sfo_vx_pend_r <= sfo_vx_w;
      sfo_vy_pend_r <= sfo_vy_w;
    end
  end

  always @(posedge clk) begin
    if (rst || pkt_start) begin
      vec_active_r <= 1'b0; vec_pass_r <= 1'b0; vec_step_r <= 4'd0;
      vec_zero_r <= 1'b0; cordic_vec_out_valid_r <= 1'b0;
    end else begin
      cordic_vec_out_valid_r <= 1'b0;
      if (p63_v_d3) begin
        vec_zero_r   <= (cpe_vx_w == 28'sd0) && (cpe_vy_w == 28'sd0);
        vec_active_r <= 1'b1; vec_pass_r <= 1'b0; vec_step_r <= 4'd0;
      end else if (vec_active_r) begin
        if (vec_step_r == 4'd13) begin
          cordic_vec_out_valid_r <= 1'b1;
          if (!vec_pass_r) begin
            vec_zero_r <= (sfo_vx_pend_r == 28'sd0) && (sfo_vy_pend_r == 28'sd0);
            vec_pass_r <= 1'b1; vec_step_r <= 4'd0;
          end else begin
            vec_active_r <= 1'b0; vec_pass_r <= 1'b0; vec_step_r <= 4'd0;
          end
        end else begin
          vec_step_r <= vec_step_r + 4'd1;
        end
      end
    end
  end

  reg [1:0] pend_bank_q  [0:3];
  reg       pend_lsig_q  [0:3];
  reg       pend_slotb_q [0:3];
  reg [1:0] pend_slip_q  [0:3];
  reg [1:0] pend_wr_ptr, pend_rd_ptr;
  reg [2:0] pend_cnt;

  wire [35:0] zp_abs_or_w = (zp_re[0] ^ {36{zp_re[0][35]}}) | (zp_im[0] ^ {36{zp_im[0][35]}}) |
                            (zp_re[1] ^ {36{zp_re[1][35]}}) | (zp_im[1] ^ {36{zp_im[1][35]}}) |
                            (zp_re[2] ^ {36{zp_re[2][35]}}) | (zp_im[2] ^ {36{zp_im[2][35]}}) |
                            (zp_re[3] ^ {36{zp_re[3][35]}}) | (zp_im[3] ^ {36{zp_im[3][35]}});
  wire [4:0] sfo_norm_sh_w = (|zp_abs_or_w[35:30]) ? 5'd19 :
                             (|zp_abs_or_w[29:26]) ? 5'd14 :
                             (|zp_abs_or_w[25:22]) ? 5'd10 :
                             (|zp_abs_or_w[21:18]) ? 5'd6  :
                             (|zp_abs_or_w[17:16]) ? 5'd2  : 5'd0;

  reg signed [17:0] cmul_a_re, cmul_a_im, cmul_b_re, cmul_b_im;
  wire signed [35:0] zp_mux_re_w = (sfo_calc_state == 3'd2) ? zp_re[1] :
                                   ((sfo_calc_state == 3'd3) ? zp_re[2] : zp_re[3]);
  wire signed [35:0] zp_mux_im_w = (sfo_calc_state == 3'd2) ? zp_im[1] :
                                   ((sfo_calc_state == 3'd3) ? zp_im[2] : zp_im[3]);

  always @(posedge clk) begin
    p_yi_s1  <= fft_i;
    p_yq_s1  <= fft_q;
    p_epi_s1 <= ep_i_comb;
    p_epq_s1 <= ep_q_comb;

    p_zre_s2 <= (p_yi_s1 * p_epi_s1) + (p_yq_s1 * p_epq_s1);
    p_zim_s2 <= (p_yq_s1 * p_epi_s1) - (p_yi_s1 * p_epq_s1);

    if (sfo_calc_state == 3'd2) begin
      cmul_a_re <= zp_mux_re_w >>> sfo_norm_sh_r;
      cmul_a_im <= zp_mux_im_w >>> sfo_norm_sh_r;
      cmul_b_re <= zp_re[0]    >>> sfo_norm_sh_r;
      cmul_b_im <= zp_im[0]    >>> sfo_norm_sh_r;
    end else if ((sfo_calc_state == 3'd3) || (sfo_calc_state == 3'd4)) begin
      cmul_a_re <= zp_mux_re_w >>> sfo_norm_sh_r;
      cmul_a_im <= zp_mux_im_w >>> sfo_norm_sh_r;
      cmul_b_re <= cmul_a_re;
      cmul_b_im <= cmul_a_im;
    end
    sfo_p_re <= (cmul_a_re * cmul_b_re) + (cmul_a_im * cmul_b_im);
    sfo_p_im <= (cmul_a_im * cmul_b_re) - (cmul_a_re * cmul_b_im);
  end

  wire sym_end_ch_w = is_sym_ge2 && (fft_bin_idx == 6'd63) && (!is_dual_ch_w || cur_ch_w);
  wire sym_start_ch0_w = is_sym_ge2 && fft_sym_first && (!is_dual_ch_w || !cur_ch_w);

  integer pi_idx;
  always @(posedge clk) begin
    if (rst) begin
      mimo_mode_r    <= MODE_MRC_1X2;
      first_sym_seen <= 1'b0;
      sym_idx_r      <= 16'd0;
      ch_id_r        <= 1'b0;
      active_sym_r   <= 16'd0;
      active_ch_r    <= 1'b0;
      pilot_sr       <= 7'b1111111;
      pol_a_pair_r   <= 1'b0;
      pol_b_pair_r   <= 1'b0;
      y_wr_bank      <= 2'd0;
      p_v_s1 <= 1'b0; p_clr_s1 <= 1'b0; p_ch_s1 <= 1'b0; p_bin_s1 <= 6'd0;
      p_v_s2 <= 1'b0; p_clr_s2 <= 1'b0; p_ch_s2 <= 1'b0; p_bin_s2 <= 6'd0;
      pilot_acc_re <= 37'sd0; pilot_acc_im <= 37'sd0;
      for (pi_idx = 0; pi_idx < 4; pi_idx = pi_idx + 1) begin
        zp_re[pi_idx] <= 36'sd0; zp_im[pi_idx] <= 36'sd0;
      end
      sfo_calc_state <= 3'd0; sfo_norm_sh_r <= 5'd0;
      sfo_acc_re <= 36'sd0; sfo_acc_im <= 36'sd0;
      cur_sym_slip_r <= 2'd0;
      p63_v_d1 <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0; p63_v_d4 <= 1'b0;
      p63_bank_d1 <= 2'd0; p63_bank_d2 <= 2'd0; p63_bank_d3 <= 2'd0;
      p63_lsig_d1 <= 1'b0; p63_lsig_d2 <= 1'b0; p63_lsig_d3 <= 1'b0;
      p63_slotb_d1 <= 1'b0; p63_slotb_d2 <= 1'b0; p63_slotb_d3 <= 1'b0;
      p63_slip_d1 <= 2'd0; p63_slip_d2 <= 2'd0; p63_slip_d3 <= 2'd0;
      pend_wr_ptr <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
      for (pi_idx = 0; pi_idx < 4; pi_idx = pi_idx + 1) begin
        pend_bank_q[pi_idx] <= 2'd0; pend_lsig_q[pi_idx] <= 1'b0;
        pend_slotb_q[pi_idx] <= 1'b0; pend_slip_q[pi_idx] <= 2'd0;
      end
    end else begin
      if (pkt_start) begin
        mimo_mode_r    <= mimo_mode;
        pilot_sr       <= 7'b1111111;
        pol_a_pair_r   <= 1'b0;
        pol_b_pair_r   <= 1'b0;
        y_wr_bank      <= 2'd0;
        p63_v_d1 <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0; p63_v_d4 <= 1'b0;
        p_v_s1   <= 1'b0; p_v_s2   <= 1'b0;
        sfo_calc_state <= 3'd0;
        cur_sym_slip_r <= 2'd0;
        pend_wr_ptr <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
        if (fft_valid && fft_sym_first) begin
          first_sym_seen <= 1'b1;
          sym_idx_r      <= 16'd0;
          ch_id_r        <= 1'b0;
          active_sym_r   <= 16'd0;
          active_ch_r    <= 1'b0;
        end else begin
          first_sym_seen <= 1'b0;
          sym_idx_r      <= 16'd0;
          ch_id_r        <= 1'b0;
          active_sym_r   <= 16'd0;
          active_ch_r    <= 1'b0;
        end
      end else if (fft_valid && fft_sym_first) begin
        if (!first_sym_seen) begin
          first_sym_seen <= 1'b1;
          sym_idx_r      <= 16'd0;
          ch_id_r        <= 1'b0;
          active_sym_r   <= 16'd0;
          active_ch_r    <= 1'b0;
        end else if (!is_dual_ch_w) begin
          sym_idx_r    <= sym_idx_r + 16'd1;
          active_sym_r <= sym_idx_r + 16'd1;
          active_ch_r  <= 1'b0;
          if ((sym_idx_r + 16'd1) >= 16'd2) begin
            cur_sym_slip_r <= fft_sym_slip;
          end
        end else if (!ch_id_r) begin
          ch_id_r     <= 1'b1;
          active_ch_r <= 1'b1;
        end else begin
          ch_id_r      <= 1'b0;
          active_ch_r  <= 1'b0;
          sym_idx_r    <= sym_idx_r + 16'd1;
          active_sym_r <= sym_idx_r + 16'd1;
          if ((sym_idx_r + 16'd1) >= 16'd2) begin
            cur_sym_slip_r <= fft_sym_slip;
          end
        end
      end

      p_clr_s1 <= !pkt_start && sym_start_ch0_w;
      p_v_s1   <= !pkt_start && is_sym_ge2 && is_pilot_bin;
      p_ch_s1  <= cur_ch_w;
      p_bin_s1 <= fft_bin_idx;

      p_clr_s2 <= !pkt_start && p_clr_s1;
      p_v_s2   <= !pkt_start && p_v_s1;
      p_ch_s2  <= p_ch_s1;
      p_bin_s2 <= p_bin_s1;

      if (pkt_start || p_clr_s2) begin
        if (p_v_s2 && !pkt_start) begin
          pilot_acc_re <= {{2{p_zre_s2[34]}}, p_zre_s2};
          pilot_acc_im <= {{2{p_zim_s2[34]}}, p_zim_s2};
        end else begin
          pilot_acc_re <= 37'sd0;
          pilot_acc_im <= 37'sd0;
        end
      end else if (p_v_s2) begin
        pilot_acc_re <= pilot_acc_re + {{2{p_zre_s2[34]}}, p_zre_s2};
        pilot_acc_im <= pilot_acc_im + {{2{p_zim_s2[34]}}, p_zim_s2};
      end

      if (!pkt_start) begin
        if (p_clr_s2) begin
          for (pi_idx = 0; pi_idx < 4; pi_idx = pi_idx + 1) begin
            zp_re[pi_idx] <= 36'sd0;
            zp_im[pi_idx] <= 36'sd0;
          end
        end
        if (p_v_s2) begin
          if (p_clr_s2 || !p_ch_s2) begin
            case (p_bin_s2)
              6'd43: begin zp_re[0] <= {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[0] <= {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd57: begin zp_re[1] <= {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[1] <= {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd7:  begin zp_re[2] <= {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[2] <= {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd21: begin zp_re[3] <= {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[3] <= {{1{p_zim_s2[34]}}, p_zim_s2}; end
              default: ;
            endcase
          end else begin
            case (p_bin_s2)
              6'd43: begin zp_re[0] <= zp_re[0] + {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[0] <= zp_im[0] + {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd57: begin zp_re[1] <= zp_re[1] + {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[1] <= zp_im[1] + {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd7:  begin zp_re[2] <= zp_re[2] + {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[2] <= zp_im[2] + {{1{p_zim_s2[34]}}, p_zim_s2}; end
              6'd21: begin zp_re[3] <= zp_re[3] + {{1{p_zre_s2[34]}}, p_zre_s2}; zp_im[3] <= zp_im[3] + {{1{p_zim_s2[34]}}, p_zim_s2}; end
              default: ;
            endcase
          end
        end

        case (sfo_calc_state)
          3'd0: begin
            if (p_v_s2 && (p_bin_s2 == 6'd57) && (!is_dual_ch_w || p_ch_s2)) begin
              sfo_calc_state <= 3'd1;
            end
          end
          3'd1: begin sfo_norm_sh_r <= sfo_norm_sh_w; sfo_calc_state <= 3'd2; end
          3'd2: sfo_calc_state <= 3'd3;
          3'd3: sfo_calc_state <= 3'd4;
          3'd4: begin sfo_acc_re <= sfo_p_re; sfo_acc_im <= sfo_p_im; sfo_calc_state <= 3'd5; end
          3'd5: begin sfo_acc_re <= sfo_acc_re + sfo_p_re; sfo_acc_im <= sfo_acc_im + sfo_p_im; sfo_calc_state <= 3'd6; end
          3'd6: begin sfo_acc_re <= sfo_acc_re + sfo_p_re; sfo_acc_im <= sfo_acc_im + sfo_p_im; sfo_calc_state <= 3'd0; end
          default: sfo_calc_state <= 3'd0;
        endcase

        p63_v_d1     <= sym_end_ch_w;
        p63_bank_d1  <= y_wr_bank;
        p63_lsig_d1  <= is_alamouti_w ? ala_is_lsig_w : (cur_sym_w == 16'd2);
        p63_slotb_d1 <= ala_slot_b_w;
        p63_slip_d1  <= cur_sym_slip_r;

        if (sym_end_ch_w) begin
          y_wr_bank <= y_wr_bank + 2'd1;
          if (!is_alamouti_w) begin
            pilot_sr <= pilot_sr_nxt_w;
          end else if (cur_sym_w == 16'd3) begin
            pilot_sr <= pilot_sr_nxt_w; // advance once after L-SIG pair
          end else if (cur_sym_w >= 16'd4) begin
            if (!ala_slot_b_w) begin
              pol_a_pair_r <= pol_cur_neg_w;
              pol_b_pair_r <= pol_nxt_neg_w;
            end else begin
              pilot_sr <= pilot_sr_2_w; // advance by 2 after DATA slot B
            end
          end
        end

        p63_v_d2    <= p63_v_d1;    p63_bank_d2 <= p63_bank_d1; p63_lsig_d2 <= p63_lsig_d1;
        p63_slotb_d2 <= p63_slotb_d1; p63_slip_d2 <= p63_slip_d1;

        p63_v_d3    <= p63_v_d2;    p63_bank_d3 <= p63_bank_d2; p63_lsig_d3 <= p63_lsig_d2;
        p63_slotb_d3 <= p63_slotb_d2; p63_slip_d3 <= p63_slip_d2;

        p63_v_d4    <= p63_v_d3;

        if (p63_v_d3) begin
          pend_bank_q[pend_wr_ptr]  <= p63_bank_d3;
          pend_lsig_q[pend_wr_ptr]  <= p63_lsig_d3;
          pend_slotb_q[pend_wr_ptr] <= p63_slotb_d3;
          pend_slip_q[pend_wr_ptr]  <= p63_slip_d3;
          pend_wr_ptr               <= pend_wr_ptr + 2'd1;
        end
        if (cordic_vec_out_valid && !sfo_expect_vec_r && (pend_cnt != 3'd0)) begin
          pend_rd_ptr <= pend_rd_ptr + 2'd1;
        end
        case ({p63_v_d3, (cordic_vec_out_valid && !sfo_expect_vec_r && (pend_cnt != 3'd0))})
          2'b10:   pend_cnt <= pend_cnt + 3'd1;
          2'b01:   pend_cnt <= pend_cnt - 3'd1;
          default: pend_cnt <= pend_cnt;
        endcase
      end
    end
  end

  // -------------------------------------------------------------------------
  // 5. Pipelined Type-II SFO Loop + Sequential CORDIC + 4-CMUL Combiner
  // -------------------------------------------------------------------------
  localparam signed [18:0] K_GAIN_Q17 = 19'sd79594;

  reg signed [19:0] cpe_neg_r;
  reg [1:0]         cur_eq_bank_r;
  reg               cur_eq_lsig_r;
  reg               cur_eq_slotb_r;
  reg [1:0]         cur_eq_slip_r;
  reg signed [19:0] sfo_vec_ang_r;
  reg signed [19:0] theta_pred_s0_r;
  reg               sfo_mul_v;
  reg signed [37:0] sfo_prod38_r;
  reg signed [19:0] theta_pred_r;
  reg               sfo_loop_s1;
  reg signed [19:0] sfo_err_r;
  reg               sfo_loop_s2;
  reg signed [19:0] theta_next_r;
  reg signed [22:0] omega_raw_r;
  reg               sfo_loop_s3;
  reg signed [19:0] theta_la_r;
  reg               sfo_loop_s4;
  reg signed [19:0] theta_x26_r, theta_x25_r, theta_x3_r;
  reg signed [19:0] ang0_init_r, ang1_init_r, ang2_step_r, ang3_step_r;
  reg               cs_launch_r;
  reg signed [19:0] theta_state_r;
  reg signed [21:0] omega_q26_r;
  reg signed [19:0] theta_use_r;
  reg               slip_in_flight_r;

  wire signed [37:0] sfo_prod38_rnd_w = sfo_prod38_r + 38'sd131072;
  wire signed [19:0] sfo_meas_bam20_w = sfo_prod38_rnd_w[37:18];
  wire signed [19:0] slip_off_bam20_w = (cur_eq_slip_r == 2'b01) ? -20'sd16384 :
                                        ((cur_eq_slip_r == 2'b10) ?  20'sd16384 : 20'sd0);
  wire signed [21:0] omega_step_rnd_w   = omega_q26_r + 22'sd32;
  wire signed [19:0] omega_step_bam20_w = {{4{omega_step_rnd_w[21]}}, omega_step_rnd_w[21:6]};
  wire signed [20:0] sfo_err_rnd_w      = {sfo_err_r[19], sfo_err_r} + 21'sd2;
  wire signed [19:0] theta_upd_step_w   = {{1{sfo_err_rnd_w[20]}}, sfo_err_rnd_w[20:2]};
  wire signed [21:0] omega_clamped_w    = (omega_raw_r >  23'sd24576) ?  22'sd24576 :
                                          ((omega_raw_r < -23'sd24576) ? -22'sd24576 : omega_raw_r[21:0]);
  wire signed [21:0] omega_next_rnd_w   = omega_clamped_w + 22'sd32;
  wire signed [19:0] omega_la_step_w    = {{4{omega_next_rnd_w[21]}}, omega_next_rnd_w[21:6]};

  reg               cs_active, cs_done_r;
  reg [1:0]         cs_pass;
  reg [3:0]         cs_step;
  reg signed [18:0] cs_x, cs_y;
  reg signed [19:0] cs_a;
  reg [1:0]         cs_bank_r;
  reg               cs_lsig_r, cs_slotb_r, cs_sfo_en_r;
  reg signed [15:0] cs_cos0_r, cs_sin0_r, cs_cos1_r, cs_sin1_r;
  reg signed [15:0] cs_st2_cos_r, cs_st2_sin_r, cs_st3_cos_r, cs_st3_sin_r;
  reg signed [15:0] nxt_cos_q15_r, nxt_sin_q15_r;
  reg signed [15:0] step2_cos_q15_r, step2_sin_q15_r;
  reg signed [15:0] step3_cos_q15_r, step3_sin_q15_r;
  reg signed [15:0] st_m_cos_r, st_m_sin_r;
  reg signed [15:0] cur_cos_q15_r, cur_sin_q15_r;
  reg signed [15:0] cos_q14_s1, sin_q14_s1;

  reg               stream_pending;
  reg [2:0]         stream_mode_r;
  reg [5:0]         stream_sc;
  reg [1:0]         stream_bank_r;
  reg               stream_lsig_r, stream_sfo_en_r;

  wire stream_active_w = (stream_mode_r != STRM_NONE);

  wire signed [19:0] cs_init_ang_w = cs_launch_r ? ang0_init_r :
                                     ((cs_pass == 2'd0) ? ang1_init_r :
                                      ((cs_pass == 2'd1) ? ang2_step_r : ang3_step_r));
  wire cs_gt_pi2_w  = (cs_init_ang_w[19:18] == 2'b01) && (|cs_init_ang_w[17:0]);
  wire cs_lt_npi2_w = (cs_init_ang_w[19:18] == 2'b10);

  wire signed [15:0] cs_fin_cos_w = !cs_a[19] ?
                                    sat16_from_18(((cs_x - (cs_y >>> 4'd13)) + 19'sd2) >>> 2) :
                                    sat16_from_18(((cs_x + (cs_y >>> 4'd13)) + 19'sd2) >>> 2);
  wire signed [15:0] cs_fin_sin_w = !cs_a[19] ?
                                    sat16_from_18(((cs_y + (cs_x >>> 4'd13)) + 19'sd2) >>> 2) :
                                    sat16_from_18(((cs_y - (cs_x >>> 4'd13)) + 19'sd2) >>> 2);

  (* use_dsp = "yes" *) reg signed [31:0] rot_m_cc_r, rot_m_ss_r, rot_m_cs_r, rot_m_sc_r;
  wire signed [32:0] rot_nxt_re_w   = (rot_m_cc_r - rot_m_ss_r) + 33'sd16384;
  wire signed [32:0] rot_nxt_im_w   = (rot_m_cs_r + rot_m_sc_r) + 33'sd16384;
  wire signed [17:0] rot_nxt_re18_w = rot_nxt_re_w >>> 15;
  wire signed [17:0] rot_nxt_im18_w = rot_nxt_im_w >>> 15;

  wire [5:0]  stream_bin_w  = data_sc_to_bin(stream_sc);
  wire [21:0] eq_inv_word_w = inv_ram[stream_bin_w];
  wire [9:0]  eq_h2_word_w  = h2_ram[stream_bin_w];

  // Dedicated 1W + 1R synchronous BRAM ports for y0_ram & y1_ram (2x RAMB18E1)
  (* KEEP = "TRUE" *) reg [31:0] y0_rd_word_s1;
  (* KEEP = "TRUE" *) reg [31:0] y1_rd_word_s1;
  always @(posedge clk) begin
    if (is_sym_ge2 && !cur_ch_w) y0_ram[{y_wr_bank, fft_bin_idx}] <= {fft_i, fft_q};
    if (is_sym_ge2 &&  cur_ch_w) y1_ram[{y_wr_bank, fft_bin_idx}] <= {fft_i, fft_q};
    if (stream_active_w) begin
      y0_rd_word_s1 <= y0_ram[{stream_bank_r, stream_bin_w}];
      y1_rd_word_s1 <= y1_ram[{stream_bank_r, stream_bin_w}];
    end
  end

  // Synchronous BRAM reads for channel matrices H00..H11 & Alamouti derotated slots (aligned with S1)
  reg [31:0] h00_rd_s1, h01_rd_s1, h10_rd_s1, h11_rd_s1;
  reg [31:0] ya0_rd_s1, ya1_rd_s1, yb0_rd_s1, yb1_rd_s1;
  initial begin
    h00_rd_s1 = 32'd0; h01_rd_s1 = 32'd0; h10_rd_s1 = 32'd0; h11_rd_s1 = 32'd0;
    ya0_rd_s1 = 32'd0; ya1_rd_s1 = 32'd0; yb0_rd_s1 = 32'd0; yb1_rd_s1 = 32'd0;
  end
  always @(posedge clk) begin
    if (stream_active_w) begin
      h00_rd_s1 <= h00_ram[stream_bin_w];
      h01_rd_s1 <= h01_ram[stream_bin_w];
      h10_rd_s1 <= h10_ram[stream_bin_w];
      h11_rd_s1 <= h11_ram[stream_bin_w];
      ya0_rd_s1 <= yd0_a_ram[stream_sc];
      ya1_rd_s1 <= yd1_a_ram[stream_sc];
      yb0_rd_s1 <= yd0_b_ram[stream_sc];
      yb1_rd_s1 <= yd1_b_ram[stream_sc];
    end
  end

  // Stage S1: aligned with y0/y1, H00..H11, and ya/yb BRAM outputs
  reg               eq_v_s1, eq_lsig_s1;
  reg [2:0]         eq_mode_s1;
  reg [5:0]         eq_sc_s1;
  wire signed [15:0] eq_h00i_s1 = $signed(h00_rd_s1[31:16]);
  wire signed [15:0] eq_h00q_s1 = $signed(h00_rd_s1[15:0]);
  wire signed [15:0] eq_h01i_s1 = $signed(h01_rd_s1[31:16]);
  wire signed [15:0] eq_h01q_s1 = $signed(h01_rd_s1[15:0]);
  wire signed [15:0] eq_h10i_s1 = $signed(h10_rd_s1[31:16]);
  wire signed [15:0] eq_h10q_s1 = $signed(h10_rd_s1[15:0]);
  wire signed [15:0] eq_h11i_s1 = $signed(h11_rd_s1[31:16]);
  wire signed [15:0] eq_h11q_s1 = $signed(h11_rd_s1[15:0]);
  reg [5:0]         eq_sh_s1;
  reg [15:0]        eq_mant_s1;
  reg               csi_zero_s1;
  reg [4:0]         csi_clz_s1;
  reg [3:0]         csi_m_s1;

  // Stage S2: Y0/Y1 * (cos + j*sin)
  reg               eq_v_s2, eq_lsig_s2;
  reg [2:0]         eq_mode_s2;
  reg [5:0]         eq_sc_s2;
  reg signed [15:0] eq_h00i_s2, eq_h00q_s2, eq_h01i_s2, eq_h01q_s2;
  reg signed [15:0] eq_h10i_s2, eq_h10q_s2, eq_h11i_s2, eq_h11q_s2;
  reg [5:0]         eq_sh_s2;
  reg [15:0]        eq_mant_s2;
  reg signed [31:0] rot0_re_s2, rot0_im_s2, rot1_re_s2, rot1_im_s2;
  reg signed [15:0] ya0_i_s2, ya0_q_s2, ya1_i_s2, ya1_q_s2;
  reg signed [15:0] yb0_i_s2, yb0_q_s2, yb1_i_s2, yb1_q_s2;
  reg               csi_zero_s2;
  reg [8:0]         csi_prod_s2;
  reg signed [5:0]  csi_cdiff_s2;

  // Stage S3: rounded 17-bit derotated Y + operand mux for 4 complex multipliers
  reg               eq_v_s3, eq_lsig_s3;
  reg [2:0]         eq_mode_s3;
  reg [5:0]         eq_sc_s3;
  reg [5:0]         eq_sh_s3;
  reg [15:0]        eq_mant_s3;
  reg [3:0]         csi_s3;

  // 4-term combiner inputs at S3: sum_{t=0..3} (A_t * B_t)
  reg signed [16:0] cm_ai_s3 [0:3];
  reg signed [16:0] cm_aq_s3 [0:3];
  reg signed [16:0] cm_bi_s3 [0:3];
  reg signed [16:0] cm_bq_s3 [0:3];

  // Stage S4: 4 parallel DSP-backed complex products -> 34-bit terms
  reg               eq_v_s4, eq_lsig_s4;
  reg [2:0]         eq_mode_s4;
  reg [5:0]         eq_sc_s4;
  reg [5:0]         eq_sh_s4;
  reg [15:0]        eq_mant_s4;
  reg [3:0]         csi_s4;
  (* use_dsp = "yes" *) reg signed [33:0] p_re_s4 [0:3];
  (* use_dsp = "yes" *) reg signed [33:0] p_im_s4 [0:3];

  // Stage S4b: sum 4 complex terms -> 36-bit P_re, P_im
  reg               eq_v_s4b, eq_lsig_s4b;
  reg [5:0]         eq_sc_s4b;
  reg [5:0]         eq_sh_s4b;
  reg [15:0]        eq_mant_s4b;
  reg [3:0]         csi_s4b;
  reg signed [35:0] p_sum_re_s4b, p_sum_im_s4b;

  // Stage S5: P * inv_mant (36 x 17 signed -> 53 bits)
  reg               eq_v_s5, eq_lsig_s5;
  reg [5:0]         eq_sc_s5;
  reg [5:0]         eq_sh_s5;
  reg [3:0]         csi_s5;
  reg signed [52:0] prod_re_s5, prod_im_s5;

  // Stage S6: Coarse byte shift
  reg               eq_v_s6, eq_lsig_s6;
  reg [5:0]         eq_sc_s6;
  reg [2:0]         eq_shf_s6;
  reg               eq_zero_s6;
  reg [3:0]         csi_s6;
  reg signed [25:0] c_re_s6, c_im_s6;

  wire signed [15:0] y0_s1_i = y0_rd_word_s1[31:16];
  wire signed [15:0] y0_s1_q = y0_rd_word_s1[15:0];
  wire signed [15:0] y1_s1_i = y1_rd_word_s1[31:16];
  wire signed [15:0] y1_s1_q = y1_rd_word_s1[15:0];

  wire signed [16:0] yd0_rnd_w = (rot0_re_s2 + 32'sd8192) >>> 14;
  wire signed [16:0] yq0_rnd_w = (rot0_im_s2 + 32'sd8192) >>> 14;
  wire signed [16:0] yd1_rnd_w = (rot1_re_s2 + 32'sd8192) >>> 14;
  wire signed [16:0] yq1_rnd_w = (rot1_im_s2 + 32'sd8192) >>> 14;

  // Save derotated symbols into yd0/1_{a,b}_ram at end of S2
  always @(posedge clk) begin
    if (eq_v_s2 && (eq_mode_s2 == STRM_ALA_DEROT)) begin
      yd0_a_ram[eq_sc_s2] <= {sat16_from_17(yd0_rnd_w), sat16_from_17(yq0_rnd_w)};
      yd1_a_ram[eq_sc_s2] <= {sat16_from_17(yd1_rnd_w), sat16_from_17(yq1_rnd_w)};
    end
    if (eq_v_s2 && (eq_mode_s2 == STRM_ALA_PASS0)) begin
      yd0_b_ram[eq_sc_s2] <= {sat16_from_17(yd0_rnd_w), sat16_from_17(yq0_rnd_w)};
      yd1_b_ram[eq_sc_s2] <= {sat16_from_17(yd1_rnd_w), sat16_from_17(yq1_rnd_w)};
    end
  end

  wire [2:0] sh_c_w = eq_sh_s5[5:3];
  reg signed [25:0] c_re_mux, c_im_mux;
  always @(*) begin
    case (sh_c_w)
      3'd0: begin c_re_mux = {prod_re_s5[24:0], 1'b0}; c_im_mux = {prod_im_s5[24:0], 1'b0}; end
      3'd1: begin c_re_mux = prod_re_s5[32:7];         c_im_mux = prod_im_s5[32:7]; end
      3'd2: begin c_re_mux = prod_re_s5[40:15];        c_im_mux = prod_im_s5[40:15]; end
      3'd3: begin c_re_mux = prod_re_s5[48:23];        c_im_mux = prod_im_s5[48:23]; end
      default: begin
        c_re_mux = {{5{prod_re_s5[52]}}, prod_re_s5[51:31]};
        c_im_mux = {{5{prod_im_s5[52]}}, prod_im_s5[51:31]};
      end
    endcase
  end

  wire [3:0]         shf_p1_w = {1'b0, eq_shf_s6} + 4'd1;
  wire signed [25:0] f_re_w   = (c_re_s6 + (26'sd1 <<< eq_shf_s6)) >>> shf_p1_w;
  wire signed [25:0] f_im_w   = (c_im_s6 + (26'sd1 <<< eq_shf_s6)) >>> shf_p1_w;

  reg [3:0] csi_nxt_w;
  reg [8:0] csi_scaled_w;
  always @(*) begin
    csi_scaled_w = 9'd0;
    if (!mean_calc_done || mean_zero_r) begin
      csi_nxt_w = 4'd8;
    end else if (csi_zero_s2) begin
      csi_nxt_w = 4'd0;
    end else if (csi_cdiff_s2 >= 6'sd2) begin
      csi_nxt_w = 4'd15;
    end else if (csi_cdiff_s2 <= -6'sd5) begin
      csi_nxt_w = 4'd0;
    end else begin
      case (csi_cdiff_s2)
        6'sd1:   csi_scaled_w = (csi_prod_s2 + 9'd4)   >> 3;
        6'sd0:   csi_scaled_w = (csi_prod_s2 + 9'd8)   >> 4;
        -6'sd1:  csi_scaled_w = (csi_prod_s2 + 9'd16)  >> 5;
        -6'sd2:  csi_scaled_w = (csi_prod_s2 + 9'd32)  >> 6;
        -6'sd3:  csi_scaled_w = (csi_prod_s2 + 9'd64)  >> 7;
        default: csi_scaled_w = (csi_prod_s2 + 9'd128) >> 8;
      endcase
      csi_nxt_w = (csi_scaled_w > 9'd15) ? 4'd15 : csi_scaled_w[3:0];
    end
  end

  wire signed [35:0] p_sum_re_comb = {{2{p_re_s4[0][33]}}, p_re_s4[0]} + {{2{p_re_s4[1][33]}}, p_re_s4[1]} +
                                     {{2{p_re_s4[2][33]}}, p_re_s4[2]} + {{2{p_re_s4[3][33]}}, p_re_s4[3]};
  wire signed [35:0] p_sum_im_comb = {{2{p_im_s4[0][33]}}, p_im_s4[0]} + {{2{p_im_s4[1][33]}}, p_im_s4[1]} +
                                     {{2{p_im_s4[2][33]}}, p_im_s4[2]} + {{2{p_im_s4[3][33]}}, p_im_s4[3]};

  integer ci;
  always @(posedge clk) begin
    if (rst || pkt_start) begin
      sfo_slip_req <= 2'd0; sfo_omega_q26 <= 16'sd0; sfo_update_valid <= 1'b0;
      sfo_expect_vec_r <= 1'b0; cpe_neg_r <= 20'sd0;
      cur_eq_bank_r <= 2'd0; cur_eq_lsig_r <= 1'b0; cur_eq_slotb_r <= 1'b0; cur_eq_slip_r <= 2'd0;
      sfo_vec_ang_r <= 20'sd0; theta_pred_s0_r <= 20'sd0;
      sfo_mul_v <= 1'b0; sfo_prod38_r <= 38'sd0; theta_pred_r <= 20'sd0;
      sfo_loop_s1 <= 1'b0; sfo_err_r <= 20'sd0; sfo_loop_s2 <= 1'b0;
      theta_next_r <= 20'sd0; omega_raw_r <= 23'sd0; sfo_loop_s3 <= 1'b0;
      theta_la_r <= 20'sd0; sfo_loop_s4 <= 1'b0;
      theta_x26_r <= 20'sd0; theta_x25_r <= 20'sd0; theta_x3_r <= 20'sd0;
      ang0_init_r <= 20'sd0; ang1_init_r <= 20'sd0; ang2_step_r <= 20'sd0; ang3_step_r <= 20'sd0;
      cs_launch_r <= 1'b0; theta_state_r <= 20'sd0; omega_q26_r <= 22'sd0;
      theta_use_r <= 20'sd0; slip_in_flight_r <= 1'b0;
      cs_active <= 1'b0; cs_done_r <= 1'b0; cs_pass <= 2'd0; cs_step <= 4'd0;
      cs_x <= 19'sd0; cs_y <= 19'sd0; cs_a <= 20'sd0;
      cs_bank_r <= 2'd0; cs_lsig_r <= 1'b0; cs_slotb_r <= 1'b0; cs_sfo_en_r <= 1'b0;
      cs_cos0_r <= 16'sd32767; cs_sin0_r <= 16'sd0;
      cs_cos1_r <= 16'sd32767; cs_sin1_r <= 16'sd0;
      cs_st2_cos_r <= 16'sd32767; cs_st2_sin_r <= 16'sd0;
      cs_st3_cos_r <= 16'sd32767; cs_st3_sin_r <= 16'sd0;
      nxt_cos_q15_r <= 16'sd32767; nxt_sin_q15_r <= 16'sd0;
      step2_cos_q15_r <= 16'sd32767; step2_sin_q15_r <= 16'sd0;
      step3_cos_q15_r <= 16'sd32767; step3_sin_q15_r <= 16'sd0;
      st_m_cos_r <= 16'sd32767; st_m_sin_r <= 16'sd0;
      cur_cos_q15_r <= 16'sd32767; cur_sin_q15_r <= 16'sd0;
      cos_q14_s1 <= 16'sd16384; sin_q14_s1 <= 16'sd0;
      rot_m_cc_r <= 32'sd0; rot_m_ss_r <= 32'sd0; rot_m_cs_r <= 32'sd0; rot_m_sc_r <= 32'sd0;
      stream_pending <= 1'b0; stream_mode_r <= STRM_NONE; stream_sc <= 6'd0;
      stream_bank_r <= 2'd0; stream_lsig_r <= 1'b0; stream_sfo_en_r <= 1'b0;
      eq_v_s1 <= 1'b0; eq_lsig_s1 <= 1'b0; eq_mode_s1 <= STRM_NONE; eq_sc_s1 <= 6'd0;
      eq_sh_s1 <= 6'd0; eq_mant_s1 <= 16'd0; csi_zero_s1 <= 1'b0; csi_clz_s1 <= 5'd0; csi_m_s1 <= 4'd8;
      eq_v_s2 <= 1'b0; eq_lsig_s2 <= 1'b0; eq_mode_s2 <= STRM_NONE; eq_sc_s2 <= 6'd0;
      eq_h00i_s2 <= 16'sd0; eq_h00q_s2 <= 16'sd0; eq_h01i_s2 <= 16'sd0; eq_h01q_s2 <= 16'sd0;
      eq_h10i_s2 <= 16'sd0; eq_h10q_s2 <= 16'sd0; eq_h11i_s2 <= 16'sd0; eq_h11q_s2 <= 16'sd0;
      eq_sh_s2 <= 6'd0; eq_mant_s2 <= 16'd0;
      rot0_re_s2 <= 32'sd0; rot0_im_s2 <= 32'sd0; rot1_re_s2 <= 32'sd0; rot1_im_s2 <= 32'sd0;
      ya0_i_s2 <= 16'sd0; ya0_q_s2 <= 16'sd0; ya1_i_s2 <= 16'sd0; ya1_q_s2 <= 16'sd0;
      yb0_i_s2 <= 16'sd0; yb0_q_s2 <= 16'sd0; yb1_i_s2 <= 16'sd0; yb1_q_s2 <= 16'sd0;
      csi_zero_s2 <= 1'b0; csi_prod_s2 <= 9'd0; csi_cdiff_s2 <= 6'sd0;
      eq_v_s3 <= 1'b0; eq_lsig_s3 <= 1'b0; eq_mode_s3 <= STRM_NONE; eq_sc_s3 <= 6'd0;
      eq_sh_s3 <= 6'd0; eq_mant_s3 <= 16'd0; csi_s3 <= 4'd8;
      for (ci = 0; ci < 4; ci = ci + 1) begin
        cm_ai_s3[ci] <= 17'sd0; cm_aq_s3[ci] <= 17'sd0;
        cm_bi_s3[ci] <= 17'sd0; cm_bq_s3[ci] <= 17'sd0;
        p_re_s4[ci]  <= 34'sd0; p_im_s4[ci]  <= 34'sd0;
      end
      eq_v_s4 <= 1'b0; eq_lsig_s4 <= 1'b0; eq_mode_s4 <= STRM_NONE; eq_sc_s4 <= 6'd0;
      eq_sh_s4 <= 6'd0; eq_mant_s4 <= 16'd0; csi_s4 <= 4'd8;
      eq_v_s4b <= 1'b0; eq_lsig_s4b <= 1'b0; eq_sc_s4b <= 6'd0;
      eq_sh_s4b <= 6'd0; eq_mant_s4b <= 16'd0; csi_s4b <= 4'd8;
      p_sum_re_s4b <= 36'sd0; p_sum_im_s4b <= 36'sd0;
      eq_v_s5 <= 1'b0; eq_lsig_s5 <= 1'b0; eq_sc_s5 <= 6'd0;
      eq_sh_s5 <= 6'd0; csi_s5 <= 4'd8; prod_re_s5 <= 53'sd0; prod_im_s5 <= 53'sd0;
      eq_v_s6 <= 1'b0; eq_lsig_s6 <= 1'b0; eq_sc_s6 <= 6'd0;
      eq_shf_s6 <= 3'd0; eq_zero_s6 <= 1'b1; csi_s6 <= 4'd8;
      c_re_s6 <= 26'sd0; c_im_s6 <= 26'sd0;
      eq_valid <= 1'b0; eq_sym_start <= 1'b0; eq_is_lsig <= 1'b0;
      eq_sc_idx <= 6'd0; eq_i <= 16'sd0; eq_q <= 16'sd0; eq_csi <= 4'd8;
    end else begin
      sfo_mul_v <= 1'b0; sfo_loop_s1 <= 1'b0; sfo_loop_s2 <= 1'b0;
      sfo_loop_s3 <= 1'b0; sfo_loop_s4 <= 1'b0; cs_launch_r <= 1'b0;
      cs_done_r <= 1'b0; sfo_update_valid <= 1'b0;
      if (sfo_slip_ack) sfo_slip_req <= 2'd0;

      if (cordic_vec_out_valid) begin
        if (!sfo_expect_vec_r) begin
          if (pend_cnt != 3'd0) begin
            cpe_neg_r        <= -cordic_vec_angle;
            cur_eq_bank_r    <= pend_bank_q[pend_rd_ptr];
            cur_eq_lsig_r    <= pend_lsig_q[pend_rd_ptr];
            cur_eq_slotb_r   <= pend_slotb_q[pend_rd_ptr];
            cur_eq_slip_r    <= pend_slip_q[pend_rd_ptr];
            sfo_expect_vec_r <= 1'b1;
          end
        end else begin
          sfo_expect_vec_r <= 1'b0;
          sfo_vec_ang_r    <= cordic_vec_angle;
          theta_pred_s0_r  <= theta_state_r + omega_step_bam20_w;
          sfo_mul_v        <= 1'b1;
        end
      end

      if (sfo_mul_v) begin
        sfo_prod38_r <= $signed(sfo_vec_ang_r) * $signed(18'sd18725);
        theta_pred_r <= theta_pred_s0_r + slip_off_bam20_w;
        sfo_loop_s1  <= 1'b1;
      end
      if (sfo_loop_s1) begin
        sfo_err_r   <= sfo_meas_bam20_w - theta_pred_r;
        sfo_loop_s2 <= 1'b1;
      end
      if (sfo_loop_s2) begin
        theta_next_r <= theta_pred_r + theta_upd_step_w;
        omega_raw_r  <= {omega_q26_r[21], omega_q26_r} + {{2{sfo_err_r[19]}}, sfo_err_r, 1'b0};
        sfo_loop_s3  <= 1'b1;
      end
      if (sfo_loop_s3) begin
        sfo_loop_s4 <= 1'b1;
        if (!sfo_track_en || cur_eq_lsig_r) begin
          theta_use_r <= 20'sd0; theta_x26_r <= 20'sd0; theta_x25_r <= 20'sd0; theta_x3_r <= 20'sd0;
        end else begin
          theta_state_r    <= theta_next_r;
          omega_q26_r      <= omega_clamped_w;
          theta_use_r      <= theta_next_r;
          theta_x26_r      <= (theta_next_r <<< 4) + ((theta_next_r <<< 3) + (theta_next_r <<< 1));
          theta_x25_r      <= (theta_next_r <<< 4) + ((theta_next_r <<< 3) + theta_next_r);
          theta_x3_r       <= (theta_next_r <<< 1) + theta_next_r;
          sfo_omega_q26    <= omega_clamped_w[15:0];
          sfo_update_valid <= 1'b1;
          theta_la_r       <= theta_next_r + omega_la_step_w;
        end
      end
      if (sfo_loop_s4) begin
        ang0_init_r <= cpe_neg_r + theta_x26_r;
        ang1_init_r <= cpe_neg_r + theta_x25_r;
        ang2_step_r <= -(theta_use_r <<< 1);
        ang3_step_r <= -theta_x3_r;
        cs_launch_r <= 1'b1;
        if (sfo_track_en && !cur_eq_lsig_r) begin
          if (cur_eq_slip_r != 2'd0) begin
            slip_in_flight_r <= 1'b0;
          end else if (!slip_in_flight_r) begin
            if (theta_la_r > 20'sd8192) begin
              sfo_slip_req     <= 2'b01;
              slip_in_flight_r <= 1'b1;
            end else if (theta_la_r < -20'sd8192) begin
              sfo_slip_req     <= 2'b10;
              slip_in_flight_r <= 1'b1;
            end
          end
        end
      end

      // Sequential 14-cycle CORDIC for sin/cos
      if (cs_launch_r) begin
        cs_active <= 1'b1; cs_pass <= 2'd0; cs_step <= 4'd0;
        cs_bank_r <= cur_eq_bank_r; cs_lsig_r <= cur_eq_lsig_r;
        cs_slotb_r <= cur_eq_slotb_r; cs_sfo_en_r <= sfo_track_en && !cur_eq_lsig_r;
        if (cs_gt_pi2_w)      begin cs_x <= 19'sd0; cs_y <=  K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144; end
        else if (cs_lt_npi2_w) begin cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144; end
        else                  begin cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w; end
      end else if (cs_active) begin
        if (cs_step == 4'd13) begin
          case (cs_pass)
            2'd0: begin
              cs_cos0_r <= cs_fin_cos_w; cs_sin0_r <= cs_fin_sin_w;
              if (!cs_sfo_en_r) begin cs_active <= 1'b0; cs_done_r <= 1'b1; end
              else begin
                cs_pass <= 2'd1; cs_step <= 4'd0;
                if (cs_gt_pi2_w)      begin cs_x <= 19'sd0; cs_y <=  K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144; end
                else if (cs_lt_npi2_w) begin cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144; end
                else                  begin cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w; end
              end
            end
            2'd1: begin
              cs_cos1_r <= cs_fin_cos_w; cs_sin1_r <= cs_fin_sin_w;
              cs_pass <= 2'd2; cs_step <= 4'd0;
              if (cs_gt_pi2_w)      begin cs_x <= 19'sd0; cs_y <=  K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144; end
              else if (cs_lt_npi2_w) begin cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144; end
              else                  begin cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w; end
            end
            2'd2: begin
              cs_st2_cos_r <= cs_fin_cos_w; cs_st2_sin_r <= cs_fin_sin_w;
              cs_pass <= 2'd3; cs_step <= 4'd0;
              if (cs_gt_pi2_w)      begin cs_x <= 19'sd0; cs_y <=  K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144; end
              else if (cs_lt_npi2_w) begin cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144; end
              else                  begin cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w; end
            end
            default: begin
              cs_st3_cos_r <= cs_fin_cos_w; cs_st3_sin_r <= cs_fin_sin_w;
              cs_active <= 1'b0; cs_done_r <= 1'b1;
            end
          endcase
        end else begin
          if (!cs_a[19]) begin
            cs_x <= cs_x - (cs_y >>> cs_step); cs_y <= cs_y + (cs_x >>> cs_step); cs_a <= cs_a - atan_bam20(cs_step);
          end else begin
            cs_x <= cs_x + (cs_y >>> cs_step); cs_y <= cs_y - (cs_x >>> cs_step); cs_a <= cs_a + atan_bam20(cs_step);
          end
          cs_step <= cs_step + 4'd1;
        end
      end

      if ((cs_done_r || stream_pending) && !div_busy_w && !stream_active_w) begin
        stream_pending  <= 1'b0;
        cur_cos_q15_r   <= cs_cos0_r;    cur_sin_q15_r   <= cs_sin0_r;
        nxt_cos_q15_r   <= cs_cos1_r;    nxt_sin_q15_r   <= cs_sin1_r;
        step2_cos_q15_r <= cs_st2_cos_r; step2_sin_q15_r <= cs_st2_sin_r;
        step3_cos_q15_r <= cs_st3_cos_r; step3_sin_q15_r <= cs_st3_sin_r;
        st_m_cos_r      <= cs_st2_cos_r; st_m_sin_r      <= cs_st2_sin_r;
        stream_bank_r   <= cs_bank_r;
        stream_lsig_r   <= cs_lsig_r;
        stream_sfo_en_r <= cs_sfo_en_r;
        stream_sc       <= 6'd0;
        if (!is_alamouti_w) begin
          stream_mode_r <= STRM_MRC_SISO;
        end else if (!cs_slotb_r) begin
          stream_mode_r <= STRM_ALA_DEROT;
        end else if (cs_lsig_r) begin
          stream_mode_r <= STRM_ALA_LSIG;
        end else begin
          stream_mode_r <= STRM_ALA_PASS0;
        end
      end else if (cs_done_r) begin
        stream_pending <= 1'b1;
      end

      if (stream_active_w) begin
        cos_q14_s1 <= (cur_cos_q15_r + 17'sd1) >>> 1;
        sin_q14_s1 <= (cur_sin_q15_r + 17'sd1) >>> 1;
        if (stream_sfo_en_r && (stream_mode_r != STRM_ALA_PASS1)) begin
          rot_m_cc_r <= cur_cos_q15_r * st_m_cos_r;
          rot_m_ss_r <= cur_sin_q15_r * st_m_sin_r;
          rot_m_cs_r <= cur_cos_q15_r * st_m_sin_r;
          rot_m_sc_r <= cur_sin_q15_r * st_m_cos_r;
          if (stream_sc == 6'd0) begin
            cur_cos_q15_r <= nxt_cos_q15_r; cur_sin_q15_r <= nxt_sin_q15_r;
          end else begin
            cur_cos_q15_r <= sat16_from_18(rot_nxt_re18_w);
            cur_sin_q15_r <= sat16_from_18(rot_nxt_im18_w);
          end
          if ((stream_sc == 6'd2)  || (stream_sc == 6'd3)  ||
              (stream_sc == 6'd15) || (stream_sc == 6'd16) ||
              (stream_sc == 6'd21) || (stream_sc == 6'd22) ||
              (stream_sc == 6'd27) || (stream_sc == 6'd28) ||
              (stream_sc == 6'd40) || (stream_sc == 6'd41)) begin
            st_m_cos_r <= step3_cos_q15_r; st_m_sin_r <= step3_sin_q15_r;
          end else begin
            st_m_cos_r <= step2_cos_q15_r; st_m_sin_r <= step2_sin_q15_r;
          end
        end
        if (stream_sc == 6'd47) begin
          stream_sc <= 6'd0;
          if (stream_mode_r == STRM_ALA_PASS0) begin
            stream_mode_r <= STRM_ALA_PASS1;
          end else begin
            stream_mode_r <= STRM_NONE;
          end
        end else begin
          stream_sc <= stream_sc + 6'd1;
        end
      end

      // Stage S1: BRAM/LUTRAM outputs align next cycle
      eq_v_s1     <= stream_active_w;
      eq_lsig_s1  <= stream_lsig_r;
      eq_mode_s1  <= stream_mode_r;
      eq_sc_s1    <= stream_sc;
      eq_sh_s1    <= eq_inv_word_w[21:16];
      eq_mant_s1  <= eq_inv_word_w[15:0];
      csi_zero_s1 <= eq_h2_word_w[9];
      csi_clz_s1  <= eq_h2_word_w[8:4];
      csi_m_s1    <= eq_h2_word_w[3:0];

      // Stage S2: derotate Y0/Y1 and pass ya/yb along
      eq_v_s2     <= eq_v_s1;
      eq_lsig_s2  <= eq_lsig_s1;
      eq_mode_s2  <= eq_mode_s1;
      eq_sc_s2    <= eq_sc_s1;
      eq_h00i_s2  <= eq_h00i_s1; eq_h00q_s2 <= eq_h00q_s1;
      eq_h01i_s2  <= eq_h01i_s1; eq_h01q_s2 <= eq_h01q_s1;
      eq_h10i_s2  <= eq_h10i_s1; eq_h10q_s2 <= eq_h10q_s1;
      eq_h11i_s2  <= eq_h11i_s1; eq_h11q_s2 <= eq_h11q_s1;
      eq_sh_s2    <= eq_sh_s1;
      eq_mant_s2  <= eq_mant_s1;
      rot0_re_s2  <= (y0_s1_i * cos_q14_s1) - (y0_s1_q * sin_q14_s1);
      rot0_im_s2  <= (y0_s1_i * sin_q14_s1) + (y0_s1_q * cos_q14_s1);
      rot1_re_s2  <= (y1_s1_i * cos_q14_s1) - (y1_s1_q * sin_q14_s1);
      rot1_im_s2  <= (y1_s1_i * sin_q14_s1) + (y1_s1_q * cos_q14_s1);
      ya0_i_s2    <= ya0_rd_s1[31:16]; ya0_q_s2 <= ya0_rd_s1[15:0];
      ya1_i_s2    <= ya1_rd_s1[31:16]; ya1_q_s2 <= ya1_rd_s1[15:0];
      yb0_i_s2    <= yb0_rd_s1[31:16]; yb0_q_s2 <= yb0_rd_s1[15:0];
      yb1_i_s2    <= yb1_rd_s1[31:16]; yb1_q_s2 <= yb1_rd_s1[15:0];
      csi_zero_s2 <= csi_zero_s1;
      csi_prod_s2 <= csi_m_s1 * mean_inv_r;
      csi_cdiff_s2 <= $signed({1'b0, mean_clz_r}) - $signed({1'b0, csi_clz_s1});

      // Stage S3: Operand setup for 4-term combiner (note: B terms carry conjugation into cm_bq!)
      eq_v_s3    <= eq_v_s2 && (eq_mode_s2 != STRM_ALA_DEROT);
      eq_lsig_s3 <= eq_lsig_s2;
      eq_mode_s3 <= eq_mode_s2;
      eq_sc_s3   <= eq_sc_s2;
      eq_sh_s3   <= eq_sh_s2;
      eq_mant_s3 <= eq_mant_s2;
      csi_s3     <= csi_nxt_w;

      if (eq_mode_s2 == STRM_MRC_SISO) begin
        // conj(H0)*Y0_d + conj(H1)*Y1_d
        cm_ai_s3[0] <=  $signed({eq_h00i_s2[15], eq_h00i_s2});
        cm_aq_s3[0] <= -$signed({eq_h00q_s2[15], eq_h00q_s2});
        cm_bi_s3[0] <= yd0_rnd_w;
        cm_bq_s3[0] <= yq0_rnd_w;

        cm_ai_s3[1] <= 17'sd0; cm_aq_s3[1] <= 17'sd0;
        cm_bi_s3[1] <= 17'sd0; cm_bq_s3[1] <= 17'sd0;

        cm_ai_s3[2] <= is_dual_ch_w ?  $signed({eq_h10i_s2[15], eq_h10i_s2}) : 17'sd0;
        cm_aq_s3[2] <= is_dual_ch_w ? -$signed({eq_h10q_s2[15], eq_h10q_s2}) : 17'sd0;
        cm_bi_s3[2] <= is_dual_ch_w ? yd1_rnd_w : 17'sd0;
        cm_bq_s3[2] <= is_dual_ch_w ? yq1_rnd_w : 17'sd0;

        cm_ai_s3[3] <= 17'sd0; cm_aq_s3[3] <= 17'sd0;
        cm_bi_s3[3] <= 17'sd0; cm_bq_s3[3] <= 17'sd0;
      end else if (eq_mode_s2 == STRM_ALA_LSIG) begin
        // 0.5*(X0_num + X1_num):
        //   0.5*(conj(H00+H01)*Y0_0d + (H01-H00)*conj(Y0_1d) + conj(H10+H11)*Y1_0d + (H11-H10)*conj(Y1_1d))
        cm_ai_s3[0] <= ($signed({{2{eq_h00i_s2[15]}}, eq_h00i_s2}) + $signed({{2{eq_h01i_s2[15]}}, eq_h01i_s2})) >>> 1;
        cm_aq_s3[0] <= (-($signed({{2{eq_h00q_s2[15]}}, eq_h00q_s2}) + $signed({{2{eq_h01q_s2[15]}}, eq_h01q_s2}))) >>> 1;
        cm_bi_s3[0] <= $signed({ya0_i_s2[15], ya0_i_s2});
        cm_bq_s3[0] <= $signed({ya0_q_s2[15], ya0_q_s2});

        cm_ai_s3[1] <= ($signed({{2{eq_h01i_s2[15]}}, eq_h01i_s2}) - $signed({{2{eq_h00i_s2[15]}}, eq_h00i_s2})) >>> 1;
        cm_aq_s3[1] <= ($signed({{2{eq_h01q_s2[15]}}, eq_h01q_s2}) - $signed({{2{eq_h00q_s2[15]}}, eq_h00q_s2})) >>> 1;
        cm_bi_s3[1] <=  yd0_rnd_w;
        cm_bq_s3[1] <= -yq0_rnd_w;

        cm_ai_s3[2] <= ($signed({{2{eq_h10i_s2[15]}}, eq_h10i_s2}) + $signed({{2{eq_h11i_s2[15]}}, eq_h11i_s2})) >>> 1;
        cm_aq_s3[2] <= (-($signed({{2{eq_h10q_s2[15]}}, eq_h10q_s2}) + $signed({{2{eq_h11q_s2[15]}}, eq_h11q_s2}))) >>> 1;
        cm_bi_s3[2] <= $signed({ya1_i_s2[15], ya1_i_s2});
        cm_bq_s3[2] <= $signed({ya1_q_s2[15], ya1_q_s2});

        cm_ai_s3[3] <= ($signed({{2{eq_h11i_s2[15]}}, eq_h11i_s2}) - $signed({{2{eq_h10i_s2[15]}}, eq_h10i_s2})) >>> 1;
        cm_aq_s3[3] <= ($signed({{2{eq_h11q_s2[15]}}, eq_h11q_s2}) - $signed({{2{eq_h10q_s2[15]}}, eq_h10q_s2})) >>> 1;
        cm_bi_s3[3] <=  yd1_rnd_w;
        cm_bq_s3[3] <= -yq1_rnd_w;
      end else if (eq_mode_s2 == STRM_ALA_PASS0) begin
        // X0_num = conj(H00)*Y0_0d + H01*conj(Y0_1d) + conj(H10)*Y1_0d + H11*conj(Y1_1d)
        cm_ai_s3[0] <=  $signed({eq_h00i_s2[15], eq_h00i_s2});
        cm_aq_s3[0] <= -$signed({eq_h00q_s2[15], eq_h00q_s2});
        cm_bi_s3[0] <=  $signed({ya0_i_s2[15], ya0_i_s2});
        cm_bq_s3[0] <=  $signed({ya0_q_s2[15], ya0_q_s2});

        cm_ai_s3[1] <=  $signed({eq_h01i_s2[15], eq_h01i_s2});
        cm_aq_s3[1] <=  $signed({eq_h01q_s2[15], eq_h01q_s2});
        cm_bi_s3[1] <=  yd0_rnd_w;
        cm_bq_s3[1] <= -yq0_rnd_w;

        cm_ai_s3[2] <=  $signed({eq_h10i_s2[15], eq_h10i_s2});
        cm_aq_s3[2] <= -$signed({eq_h10q_s2[15], eq_h10q_s2});
        cm_bi_s3[2] <=  $signed({ya1_i_s2[15], ya1_i_s2});
        cm_bq_s3[2] <=  $signed({ya1_q_s2[15], ya1_q_s2});

        cm_ai_s3[3] <=  $signed({eq_h11i_s2[15], eq_h11i_s2});
        cm_aq_s3[3] <=  $signed({eq_h11q_s2[15], eq_h11q_s2});
        cm_bi_s3[3] <=  yd1_rnd_w;
        cm_bq_s3[3] <= -yq1_rnd_w;
      end else begin
        // STRM_ALA_PASS1: X1_num = conj(H01)*Y0_0d - H00*conj(Y0_1d) + conj(H11)*Y1_0d - H10*conj(Y1_1d)
        cm_ai_s3[0] <=  $signed({eq_h01i_s2[15], eq_h01i_s2});
        cm_aq_s3[0] <= -$signed({eq_h01q_s2[15], eq_h01q_s2});
        cm_bi_s3[0] <=  $signed({ya0_i_s2[15], ya0_i_s2});
        cm_bq_s3[0] <=  $signed({ya0_q_s2[15], ya0_q_s2});

        cm_ai_s3[1] <= -$signed({eq_h00i_s2[15], eq_h00i_s2});
        cm_aq_s3[1] <= -$signed({eq_h00q_s2[15], eq_h00q_s2});
        cm_bi_s3[1] <=  $signed({yb0_i_s2[15], yb0_i_s2});
        cm_bq_s3[1] <= -$signed({yb0_q_s2[15], yb0_q_s2});

        cm_ai_s3[2] <=  $signed({eq_h11i_s2[15], eq_h11i_s2});
        cm_aq_s3[2] <= -$signed({eq_h11q_s2[15], eq_h11q_s2});
        cm_bi_s3[2] <=  $signed({ya1_i_s2[15], ya1_i_s2});
        cm_bq_s3[2] <=  $signed({ya1_q_s2[15], ya1_q_s2});

        cm_ai_s3[3] <= -$signed({eq_h10i_s2[15], eq_h10i_s2});
        cm_aq_s3[3] <= -$signed({eq_h10q_s2[15], eq_h10q_s2});
        cm_bi_s3[3] <=  $signed({yb1_i_s2[15], yb1_i_s2});
        cm_bq_s3[3] <= -$signed({yb1_q_s2[15], yb1_q_s2});
      end

      // Stage S4: 4 complex products
      eq_v_s4    <= eq_v_s3;
      eq_lsig_s4 <= eq_lsig_s3;
      eq_mode_s4 <= eq_mode_s3;
      eq_sc_s4   <= eq_sc_s3;
      eq_sh_s4   <= eq_sh_s3;
      eq_mant_s4 <= eq_mant_s3;
      csi_s4     <= csi_s3;
      for (ci = 0; ci < 4; ci = ci + 1) begin
        p_re_s4[ci] <= (cm_ai_s3[ci] * cm_bi_s3[ci]) - (cm_aq_s3[ci] * cm_bq_s3[ci]);
        p_im_s4[ci] <= (cm_ai_s3[ci] * cm_bq_s3[ci]) + (cm_aq_s3[ci] * cm_bi_s3[ci]);
      end

      // Stage S4b: Sum 4 terms
      eq_v_s4b     <= eq_v_s4;
      eq_lsig_s4b  <= eq_lsig_s4;
      eq_sc_s4b    <= eq_sc_s4;
      eq_sh_s4b    <= eq_sh_s4;
      eq_mant_s4b  <= eq_mant_s4;
      csi_s4b      <= csi_s4;
      p_sum_re_s4b <= p_sum_re_comb;
      p_sum_im_s4b <= p_sum_im_comb;

      // Stage S5: P * inv_mant
      eq_v_s5    <= eq_v_s4b;
      eq_lsig_s5 <= eq_lsig_s4b;
      eq_sc_s5   <= eq_sc_s4b;
      eq_sh_s5   <= eq_sh_s4b;
      csi_s5     <= csi_s4b;
      prod_re_s5 <= p_sum_re_s4b * $signed({1'b0, eq_mant_s4b});
      prod_im_s5 <= p_sum_im_s4b * $signed({1'b0, eq_mant_s4b});

      // Stage S6: Coarse byte shift
      eq_v_s6    <= eq_v_s5;
      eq_lsig_s6 <= eq_lsig_s5;
      eq_sc_s6   <= eq_sc_s5;
      eq_shf_s6  <= eq_sh_s5[2:0];
      eq_zero_s6 <= (eq_sh_s5 == 6'd0);
      csi_s6     <= csi_s5;
      c_re_s6    <= c_re_mux;
      c_im_s6    <= c_im_mux;

      // Stage S7: Fine shift + round + Q3.12 saturate
      eq_valid     <= eq_v_s6;
      eq_sym_start <= eq_v_s6 && (eq_sc_s6 == 6'd0);
      eq_is_lsig   <= eq_lsig_s6;
      eq_sc_idx    <= eq_sc_s6;
      eq_csi       <= eq_v_s6 ? csi_s6 : 4'd8;
      if (eq_v_s6 && !eq_zero_s6) begin
        eq_i <= sat16_from_26(f_re_w);
        eq_q <= sat16_from_26(f_im_w);
      end else begin
        eq_i <= 16'sd0;
        eq_q <= 16'sd0;
      end
    end
  end

endmodule
