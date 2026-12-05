`timescale 1ns/1ps
// IEEE 802.11a/g Channel Estimator, 4-Pilot CPE Tracker, and ZF Equalizer (100 MHz).
// Verilog-2001 only.
//
// Area-optimized architecture for Zynq-7020 (Phase C3 v4.2):
//   - Sym 0 (T1) & Sym 1 (T2): averages (T1[k]+T2[k])>>>1 * LTS_REF[k], computes
//     mag2=|H|^2 and 1/mag2 for the 48 data bins via 4 compact 8-cycle Radix-4 engines.
//   - Sym >= 2 (ofdm_sym_idx = sym-2; 0=L-SIG, 1+=DATA): buffers 64 Y bins into
//     4-bank RAMB18E1 (y_ram), accumulates 4-pilot correlation + equal-spacing
//     (dk=14) conjugate slope sum S_n, extracts CPE and slope via u_cpe_cordic,
//     runs Type-II alpha-beta SFO tracking + BAM20 CP slip requests, computes
//     initial (cos0, sin0) and step (cos1, sin1) via parallel 14-cycle CORDICs,
//     incrementally derotates & equalizes to Q3.12 (4096 = +1.0), and streams 48
//     data subcarriers in IEEE order (eq_sc_idx 0..47).
module ofdm_chan_eq (
  input  wire               clk,
  input  wire               rst,
  input  wire               pkt_start,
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
  output reg         [3:0]  eq_csi
);

  // -------------------------------------------------------------------------
  // 1. IEEE 802.11a Subcarrier & LTS Reference Tables
  // -------------------------------------------------------------------------
  function signed [1:0] lts_ref_for_bin;
    input [5:0] bin;
    begin
      case (bin)
        6'd1:  lts_ref_for_bin =  2'sd1;
        6'd2:  lts_ref_for_bin = -2'sd1;
        6'd3:  lts_ref_for_bin = -2'sd1;
        6'd4:  lts_ref_for_bin =  2'sd1;
        6'd5:  lts_ref_for_bin =  2'sd1;
        6'd6:  lts_ref_for_bin = -2'sd1;
        6'd7:  lts_ref_for_bin =  2'sd1;
        6'd8:  lts_ref_for_bin = -2'sd1;
        6'd9:  lts_ref_for_bin =  2'sd1;
        6'd10: lts_ref_for_bin = -2'sd1;
        6'd11: lts_ref_for_bin = -2'sd1;
        6'd12: lts_ref_for_bin = -2'sd1;
        6'd13: lts_ref_for_bin = -2'sd1;
        6'd14: lts_ref_for_bin = -2'sd1;
        6'd15: lts_ref_for_bin =  2'sd1;
        6'd16: lts_ref_for_bin =  2'sd1;
        6'd17: lts_ref_for_bin = -2'sd1;
        6'd18: lts_ref_for_bin = -2'sd1;
        6'd19: lts_ref_for_bin =  2'sd1;
        6'd20: lts_ref_for_bin = -2'sd1;
        6'd21: lts_ref_for_bin =  2'sd1;
        6'd22: lts_ref_for_bin = -2'sd1;
        6'd23: lts_ref_for_bin =  2'sd1;
        6'd24: lts_ref_for_bin =  2'sd1;
        6'd25: lts_ref_for_bin =  2'sd1;
        6'd26: lts_ref_for_bin =  2'sd1;
        6'd38: lts_ref_for_bin =  2'sd1;
        6'd39: lts_ref_for_bin =  2'sd1;
        6'd40: lts_ref_for_bin = -2'sd1;
        6'd41: lts_ref_for_bin = -2'sd1;
        6'd42: lts_ref_for_bin =  2'sd1;
        6'd43: lts_ref_for_bin =  2'sd1;
        6'd44: lts_ref_for_bin = -2'sd1;
        6'd45: lts_ref_for_bin =  2'sd1;
        6'd46: lts_ref_for_bin = -2'sd1;
        6'd47: lts_ref_for_bin =  2'sd1;
        6'd48: lts_ref_for_bin =  2'sd1;
        6'd49: lts_ref_for_bin =  2'sd1;
        6'd50: lts_ref_for_bin =  2'sd1;
        6'd51: lts_ref_for_bin =  2'sd1;
        6'd52: lts_ref_for_bin =  2'sd1;
        6'd53: lts_ref_for_bin = -2'sd1;
        6'd54: lts_ref_for_bin = -2'sd1;
        6'd55: lts_ref_for_bin =  2'sd1;
        6'd56: lts_ref_for_bin =  2'sd1;
        6'd57: lts_ref_for_bin = -2'sd1;
        6'd58: lts_ref_for_bin =  2'sd1;
        6'd59: lts_ref_for_bin = -2'sd1;
        6'd60: lts_ref_for_bin =  2'sd1;
        6'd61: lts_ref_for_bin =  2'sd1;
        6'd62: lts_ref_for_bin =  2'sd1;
        6'd63: lts_ref_for_bin =  2'sd1;
        default: lts_ref_for_bin = 2'sd0;
      endcase
    end
  endfunction

  function [5:0] data_sc_to_bin;
    input [5:0] sc_idx;
    begin
      if (sc_idx <= 6'd4) begin
        data_sc_to_bin = sc_idx + 6'd38;
      end else if (sc_idx <= 6'd17) begin
        data_sc_to_bin = sc_idx + 6'd39;
      end else if (sc_idx <= 6'd23) begin
        data_sc_to_bin = sc_idx + 6'd40;
      end else if (sc_idx <= 6'd29) begin
        data_sc_to_bin = sc_idx - 6'd23;
      end else if (sc_idx <= 6'd42) begin
        data_sc_to_bin = sc_idx - 6'd22;
      end else begin
        data_sc_to_bin = sc_idx - 6'd21;
      end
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
        4'd0:  atan_bam20 = 20'sd131072;
        4'd1:  atan_bam20 = 20'sd77376;
        4'd2:  atan_bam20 = 20'sd40884;
        4'd3:  atan_bam20 = 20'sd20753;
        4'd4:  atan_bam20 = 20'sd10417;
        4'd5:  atan_bam20 = 20'sd5213;
        4'd6:  atan_bam20 = 20'sd2607;
        4'd7:  atan_bam20 = 20'sd1304;
        4'd8:  atan_bam20 = 20'sd652;
        4'd9:  atan_bam20 = 20'sd326;
        4'd10: atan_bam20 = 20'sd163;
        4'd11: atan_bam20 = 20'sd81;
        4'd12: atan_bam20 = 20'sd41;
        4'd13: atan_bam20 = 20'sd20;
        default: atan_bam20 = 20'sd0;
      endcase
    end
  endfunction

  // -------------------------------------------------------------------------
  // 2. Symbol Counter & Memories
  // -------------------------------------------------------------------------
  reg        first_sym_seen;
  reg [15:0] sym_idx_r;
  reg [15:0] active_sym_r;

  wire [15:0] cur_sym_w = (fft_valid && fft_sym_first) ?
                          ((pkt_start || !first_sym_seen) ? 16'd0 : (sym_idx_r + 16'd1)) :
                          active_sym_r;

  (* ram_style = "distributed" *) reg [31:0] t1_ram     [0:63];
  (* ram_style = "distributed" *) reg [31:0] h_ram_p    [0:63]; // Pilot read copy
  (* ram_style = "distributed" *) reg [31:0] h_ram_eq   [0:63]; // Data eq read copy
  (* ram_style = "distributed" *) reg [21:0] inv_ram    [0:63]; // {inv_sh[5:0], inv_mant[15:0]}
  (* ram_style = "distributed" *) reg [9:0]  h2_ram     [0:63]; // {zero, clz[4:0], top4[3:0]}
  (* ram_style = "block" *)       reg [31:0] y_ram      [0:255]; // 1x RAMB18E1

  wire [31:0] t1_rd_word     = t1_ram[fft_bin_idx];
  wire signed [15:0] t1_rd_i = t1_rd_word[31:16];
  wire signed [15:0] t1_rd_q = t1_rd_word[15:0];

  wire [31:0] h_pilot_word   = h_ram_p[fft_bin_idx];
  wire signed [15:0] hp_rd_i = h_pilot_word[31:16];
  wire signed [15:0] hp_rd_q = h_pilot_word[15:0];

  // -------------------------------------------------------------------------
  // 3. Sym 0 (T1) & Sym 1 (T2): Channel Est + 4-Engine Iterative Radix-4 Divider
  // -------------------------------------------------------------------------
  wire signed [16:0] t2_avg_i_w = ($signed({t1_rd_i[15], t1_rd_i}) + $signed({fft_i[15], fft_i})) >>> 1;
  wire signed [16:0] t2_avg_q_w = ($signed({t1_rd_q[15], t1_rd_q}) + $signed({fft_q[15], fft_q})) >>> 1;
  wire signed [1:0]  t2_lref_w  = lts_ref_for_bin(fft_bin_idx);

  reg               t2_v_s0;
  reg [5:0]         t2_bin_s0;
  reg signed [15:0] t2_hi_s0, t2_hq_s0;

  reg               t2_v_s1;
  reg [5:0]         t2_bin_s1;
  reg [31:0]        t2_sqi_s1, t2_sqq_s1;

  reg               t2_v_s2;
  reg [5:0]         t2_bin_s2;
  reg [31:0]        t2_mag2_s2;

  reg               t2_v_s3;
  reg [5:0]         t2_bin_s3;
  reg               t2_zero_s3;
  reg [5:0]         t2_sh_s3;
  reg [15:0]        t2_dlo_s3; // norm_w[30:15]; MSB d[16] is always 1
  reg [4:0]         t2_clz_s3;
  reg [3:0]         t2_top4_s3;

  reg [37:0]        h2_sum_r;
  reg               mean_calc_done;
  reg [1:0]         mean_step;
  reg [31:0]        mean_h2_r;
  reg               mean_zero_r;
  reg [4:0]         mean_clz_r;
  reg [3:0]         mean_top4_r;
  reg [4:0]         mean_inv_r;

  wire [37:0] mean_h2_sum_w = (h2_sum_r >> 6) + (h2_sum_r >> 8) +
                              (h2_sum_r >> 10) + (h2_sum_r >> 12);
  wire [31:0] mean_sh_w     = mean_h2_r << mean_clz_r;

  wire [4:0]  clz_w  = clz32(t2_mag2_s2);
  wire [31:0] norm_w = t2_mag2_s2 << clz_w;

  // 4-bank queue (16 entries x 27 bits per engine, partitioned by bin[1:0])
  // Word: {zero[26], bin_hi[25:22], sh[21:16], d_lo[15:0]}
  (* ram_style = "distributed" *) reg [26:0] div_q_mem0 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem1 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem2 [0:15];
  (* ram_style = "distributed" *) reg [26:0] div_q_mem3 [0:15];

  reg [3:0]  dq_wr_ptr [0:3];
  reg [3:0]  dq_rd_ptr [0:3];

  reg        eng_busy   [0:3];
  reg        eng_done   [0:3];
  reg [2:0]  eng_step   [0:3];
  reg [5:0]  eng_bin    [0:3];
  reg [5:0]  eng_sh     [0:3];
  reg [16:0] eng_d      [0:3];
  reg [16:0] eng_rem    [0:3];
  reg [15:0] eng_q      [0:3];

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

  // Dedicated single write port per distributed RAM for clean LUTRAM inference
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

  always @(posedge clk) begin
    if (rst) begin
      t2_v_s0 <= 1'b0; t2_bin_s0 <= 6'd0; t2_hi_s0 <= 16'sd0; t2_hq_s0 <= 16'sd0;
      t2_v_s1 <= 1'b0; t2_bin_s1 <= 6'd0; t2_sqi_s1 <= 32'd0; t2_sqq_s1 <= 32'd0;
      t2_v_s2 <= 1'b0; t2_bin_s2 <= 6'd0; t2_mag2_s2 <= 32'd0;
      t2_v_s3 <= 1'b0; t2_bin_s3 <= 6'd0; t2_zero_s3 <= 1'b0; t2_sh_s3 <= 6'd0; t2_dlo_s3 <= 16'd0;
      t2_clz_s3 <= 5'd0; t2_top4_s3 <= 4'd0;
      h2_sum_r <= 38'd0; mean_calc_done <= 1'b0; mean_step <= 2'd0;
      mean_h2_r <= 32'd0; mean_zero_r <= 1'b1; mean_clz_r <= 5'd0;
      mean_top4_r <= 4'd8; mean_inv_r <= 5'd16;
      for (ei = 0; ei < 4; ei = ei + 1) begin
        dq_wr_ptr[ei] <= 4'd0;
        dq_rd_ptr[ei] <= 4'd0;
        eng_busy[ei]  <= 1'b0;
        eng_done[ei]  <= 1'b0;
        eng_step[ei]  <= 3'd0;
        eng_bin[ei]   <= 6'd0;
        eng_sh[ei]    <= 6'd0;
        eng_d[ei]     <= 17'd0;
        eng_rem[ei]   <= 17'd0;
        eng_q[ei]     <= 16'd0;
      end
    end else begin
      // Sym 0 write to T1 RAM (allowed even if pkt_start coincides with T1[0])
      if (fft_valid && (cur_sym_w == 16'd0)) begin
        t1_ram[fft_bin_idx] <= {fft_i, fft_q};
      end

      if (pkt_start) begin
        t2_v_s0 <= 1'b0; t2_v_s1 <= 1'b0; t2_v_s2 <= 1'b0; t2_v_s3 <= 1'b0;
        h2_sum_r <= 38'd0; mean_calc_done <= 1'b0; mean_step <= 2'd0;
        mean_zero_r <= 1'b1; mean_inv_r <= 5'd16;
        for (ei = 0; ei < 4; ei = ei + 1) begin
          dq_wr_ptr[ei] <= 4'd0;
          dq_rd_ptr[ei] <= 4'd0;
          eng_busy[ei]  <= 1'b0;
          eng_done[ei]  <= 1'b0;
          eng_step[ei]  <= 3'd0;
        end
      end else begin
      // Sym 1 Stage 0..3: H, mag2, CLZ & normalized 17-bit divisor d
      t2_v_s0   <= fft_valid && (cur_sym_w == 16'd1);
      t2_bin_s0 <= fft_bin_idx;
      if (t2_lref_w == 2'sd1) begin
        t2_hi_s0 <= t2_avg_i_w[15:0];
        t2_hq_s0 <= t2_avg_q_w[15:0];
      end else if (t2_lref_w == -2'sd1) begin
        t2_hi_s0 <= sat16_from_17(-t2_avg_i_w);
        t2_hq_s0 <= sat16_from_17(-t2_avg_q_w);
      end else begin
        t2_hi_s0 <= 16'sd0;
        t2_hq_s0 <= 16'sd0;
      end

      if (t2_v_s0) begin
        h_ram_p[t2_bin_s0]  <= {t2_hi_s0, t2_hq_s0};
        h_ram_eq[t2_bin_s0] <= {t2_hi_s0, t2_hq_s0};
      end

      t2_v_s1   <= t2_v_s0;
      t2_bin_s1 <= t2_bin_s0;
      t2_sqi_s1 <= $signed(t2_hi_s0) * $signed(t2_hi_s0);
      t2_sqq_s1 <= $signed(t2_hq_s0) * $signed(t2_hq_s0);

      t2_v_s2    <= t2_v_s1;
      t2_bin_s2  <= t2_bin_s1;
      t2_mag2_s2 <= t2_sqi_s1 + t2_sqq_s1;

      t2_v_s3    <= t2_v_s2;
      t2_bin_s3  <= t2_bin_s2;
      t2_zero_s3 <= (t2_mag2_s2 == 32'd0);
      t2_sh_s3   <= 6'd35 - {1'b0, clz_w};
      t2_dlo_s3  <= norm_w[30:15];
      t2_clz_s3  <= clz_w;
      t2_top4_s3 <= norm_w[31:28];

      if (t2_v_s2 && is_data_bin(t2_bin_s2)) begin
        h2_sum_r <= h2_sum_r + {6'd0, t2_mag2_s2};
      end

      if ((mean_step == 2'd0) && !mean_calc_done &&
          fft_valid && (cur_sym_w == 16'd2) && (fft_bin_idx == 6'd16)) begin
        mean_h2_r <= mean_h2_sum_w[31:0];
        mean_step <= 2'd1;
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

      // Enqueue data bins into bin[1:0] divider queue pointer
      if (t2_v_s3) begin
        h2_ram[t2_bin_s3] <= {t2_zero_s3, t2_clz_s3, t2_top4_s3};
      end
      if (dq_push_w) begin
        dq_wr_ptr[t2_bin_s3[1:0]] <= dq_wr_ptr[t2_bin_s3[1:0]] + 4'd1;
      end

      // Clear granted done flag
      if (inv_wr_en) begin
        eng_done[inv_grant_idx] <= 1'b0;
      end

      // 4 Iterative Radix-4 divider engines (8 cycles/bin, 2 quotient bits/cycle)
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
  // 4. Sym >= 2: Y Buffer (BRAM), Pilot LFSR, 4-Pilot Correlation & CPE CORDIC
  // -------------------------------------------------------------------------
  reg [6:0]  pilot_sr;
  reg [1:0]  y_wr_bank;

  wire is_sym_ge2 = fft_valid && (cur_sym_w >= 16'd2);
  wire is_pilot_bin = (fft_bin_idx == 6'd43) || (fft_bin_idx == 6'd57) ||
                      (fft_bin_idx == 6'd7)  || (fft_bin_idx == 6'd21);
  wire pol_is_neg   = pilot_sr[6] ^ pilot_sr[3];
  wire p_base_neg   = (fft_bin_idx == 6'd21);
  wire pilot_neg    = pol_is_neg ^ p_base_neg;

  reg               p_v_s1, p_clr_s1;
  reg        [5:0]  p_bin_s1;
  reg signed [16:0] p_yi_s1, p_yq_s1;
  reg signed [15:0] p_hi_s1, p_hq_s1;

  reg               p_v_s2, p_clr_s2;
  reg        [5:0]  p_bin_s2;
  reg signed [33:0] p_zre_s2, p_zim_s2;

  reg signed [35:0] pilot_acc_re, pilot_acc_im;

  // Latched 4 pilots in IEEE subcarrier order: 0=-21(43), 1=-7(57), 2=+7(7), 3=+21(21)
  reg signed [33:0] zp_re [0:3];
  reg signed [33:0] zp_im [0:3];
  reg        [2:0]  sfo_calc_state;
  reg        [4:0]  sfo_norm_sh_r;
  reg signed [35:0] sfo_p_re, sfo_p_im;
  reg signed [35:0] sfo_acc_re, sfo_acc_im;
  reg        [1:0]  cur_sym_slip_r;

  reg        p63_v_d1, p63_v_d2, p63_v_d3, p63_v_d4;
  reg [1:0]  p63_bank_d1, p63_bank_d2, p63_bank_d3;
  reg        p63_lsig_d1, p63_lsig_d2, p63_lsig_d3;
  reg [1:0]  p63_slip_d1, p63_slip_d2, p63_slip_d3;
  reg        sfo_expect_vec_r;

  wire cpe_fits_28 = ((&pilot_acc_re[35:27]) || (~|pilot_acc_re[35:27])) &&
                     ((&pilot_acc_im[35:27]) || (~|pilot_acc_im[35:27]));
  wire signed [27:0] cpe_vx_w = cpe_fits_28 ? pilot_acc_re[27:0] : pilot_acc_re[35:8];
  wire signed [27:0] cpe_vy_w = cpe_fits_28 ? pilot_acc_im[27:0] : pilot_acc_im[35:8];

  wire sfo_fits_28 = ((&sfo_acc_re[35:27]) || (~|sfo_acc_re[35:27])) &&
                     ((&sfo_acc_im[35:27]) || (~|sfo_acc_im[35:27]));
  wire signed [27:0] sfo_vx_w = sfo_fits_28 ? sfo_acc_re[27:0] : sfo_acc_re[35:8];
  wire signed [27:0] sfo_vy_w = sfo_fits_28 ? sfo_acc_im[27:0] : sfo_acc_im[35:8];

  // 2-pass 14-step iterative 20-bit BAM vectoring FSM (Pass 0 = CPE, Pass 1 = SFO)
  reg               vec_active_r;
  reg               vec_pass_r;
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
        vec_x_r <= cpe_vx_sc_w;
        vec_y_r <= cpe_vy_sc_w;
        vec_a_r <= 20'sd0;
      end else if (!cpe_vy_w[27]) begin
        vec_x_r <= cpe_vy_sc_w;
        vec_y_r <= -cpe_vx_sc_w;
        vec_a_r <= 20'sd262144;
      end else begin
        vec_x_r <= -cpe_vy_sc_w;
        vec_y_r <= cpe_vx_sc_w;
        vec_a_r <= -20'sd262144;
      end
    end else if (vec_active_r) begin
      if (vec_step_r == 4'd13) begin
        cordic_vec_angle_r <= vec_zero_r ? 20'sd0 : vec_na_w;
        if (!vec_pass_r) begin
          if (!sfo_vx_pend_r[27]) begin
            vec_x_r <= sfo_vx_sc_w;
            vec_y_r <= sfo_vy_sc_w;
            vec_a_r <= 20'sd0;
          end else if (!sfo_vy_pend_r[27]) begin
            vec_x_r <= sfo_vy_sc_w;
            vec_y_r <= -sfo_vx_sc_w;
            vec_a_r <= 20'sd262144;
          end else begin
            vec_x_r <= -sfo_vy_sc_w;
            vec_y_r <= sfo_vx_sc_w;
            vec_a_r <= -20'sd262144;
          end
        end
      end else begin
        vec_x_r <= vec_nx_w;
        vec_y_r <= vec_ny_w;
        vec_a_r <= vec_na_w;
      end
    end

    if (p63_v_d4) begin
      sfo_vx_pend_r <= sfo_vx_w;
      sfo_vy_pend_r <= sfo_vy_w;
    end
  end

  always @(posedge clk) begin
    if (rst || pkt_start) begin
      vec_active_r           <= 1'b0;
      vec_pass_r             <= 1'b0;
      vec_step_r             <= 4'd0;
      vec_zero_r             <= 1'b0;
      cordic_vec_out_valid_r <= 1'b0;
    end else begin
      cordic_vec_out_valid_r <= 1'b0;
      if (p63_v_d3) begin
        vec_zero_r   <= (cpe_vx_w == 28'sd0) && (cpe_vy_w == 28'sd0);
        vec_active_r <= 1'b1;
        vec_pass_r   <= 1'b0;
        vec_step_r   <= 4'd0;
      end else if (vec_active_r) begin
        if (vec_step_r == 4'd13) begin
          cordic_vec_out_valid_r <= 1'b1;
          if (!vec_pass_r) begin
            vec_zero_r <= (sfo_vx_pend_r == 28'sd0) && (sfo_vy_pend_r == 28'sd0);
            vec_pass_r <= 1'b1;
            vec_step_r <= 4'd0;
          end else begin
            vec_active_r <= 1'b0;
            vec_pass_r   <= 1'b0;
            vec_step_r   <= 4'd0;
          end
        end else begin
          vec_step_r <= vec_step_r + 4'd1;
        end
      end
    end
  end

  reg [1:0] pend_bank_q [0:3];
  reg       pend_lsig_q [0:3];
  reg [1:0] pend_slip_q [0:3];
  reg [1:0] pend_wr_ptr, pend_rd_ptr;
  reg [2:0] pend_cnt;

  wire [33:0] zp_abs_or_w = (zp_re[0] ^ {34{zp_re[0][33]}}) | (zp_im[0] ^ {34{zp_im[0][33]}}) |
                            (zp_re[1] ^ {34{zp_re[1][33]}}) | (zp_im[1] ^ {34{zp_im[1][33]}}) |
                            (zp_re[2] ^ {34{zp_re[2][33]}}) | (zp_im[2] ^ {34{zp_im[2][33]}}) |
                            (zp_re[3] ^ {34{zp_re[3][33]}}) | (zp_im[3] ^ {34{zp_im[3][33]}});
  wire [4:0] sfo_norm_sh_w = (|zp_abs_or_w[33:30]) ? 5'd18 :
                             (|zp_abs_or_w[29:26]) ? 5'd14 :
                             (|zp_abs_or_w[25:22]) ? 5'd10 :
                             (|zp_abs_or_w[21:18]) ? 5'd6  :
                             (|zp_abs_or_w[17:16]) ? 5'd2  : 5'd0;

  reg signed [17:0] cmul_a_re, cmul_a_im, cmul_b_re, cmul_b_im;

  wire signed [33:0] zp_mux_re_w = (sfo_calc_state == 3'd2) ? zp_re[1] :
                                   ((sfo_calc_state == 3'd3) ? zp_re[2] : zp_re[3]);
  wire signed [33:0] zp_mux_im_w = (sfo_calc_state == 3'd2) ? zp_im[1] :
                                   ((sfo_calc_state == 3'd3) ? zp_im[2] : zp_im[3]);

  // Reset-free datapath registers for pilot/SFO multiply stages (eliminates /R and /CE bloat)
  always @(posedge clk) begin
    if (pilot_neg) begin
      p_yi_s1 <= -$signed({fft_i[15], fft_i});
      p_yq_s1 <= -$signed({fft_q[15], fft_q});
    end else begin
      p_yi_s1 <= $signed({fft_i[15], fft_i});
      p_yq_s1 <= $signed({fft_q[15], fft_q});
    end
    p_hi_s1 <= hp_rd_i;
    p_hq_s1 <= hp_rd_q;

    p_zre_s2 <= (p_yi_s1 * p_hi_s1) + (p_yq_s1 * p_hq_s1);
    p_zim_s2 <= (p_yq_s1 * p_hi_s1) - (p_yi_s1 * p_hq_s1);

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

  integer pi_idx;
  always @(posedge clk) begin
    if (rst) begin
      first_sym_seen <= 1'b0;
      sym_idx_r      <= 16'd0;
      active_sym_r   <= 16'd0;
      pilot_sr       <= 7'b1111111;
      y_wr_bank      <= 2'd0;
      p_v_s1         <= 1'b0; p_clr_s1 <= 1'b0; p_bin_s1 <= 6'd0;
      p_v_s2         <= 1'b0; p_clr_s2 <= 1'b0; p_bin_s2 <= 6'd0;
      pilot_acc_re   <= 36'sd0; pilot_acc_im <= 36'sd0;
      for (pi_idx = 0; pi_idx < 4; pi_idx = pi_idx + 1) begin
        zp_re[pi_idx] <= 34'sd0; zp_im[pi_idx] <= 34'sd0;
      end
      sfo_calc_state <= 3'd0;
      sfo_norm_sh_r  <= 5'd0;
      sfo_acc_re     <= 36'sd0; sfo_acc_im <= 36'sd0;
      cur_sym_slip_r <= 2'd0;
      p63_v_d1       <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0; p63_v_d4 <= 1'b0;
      p63_bank_d1    <= 2'd0; p63_bank_d2 <= 2'd0; p63_bank_d3 <= 2'd0;
      p63_lsig_d1    <= 1'b0; p63_lsig_d2 <= 1'b0; p63_lsig_d3 <= 1'b0;
      p63_slip_d1    <= 2'd0; p63_slip_d2 <= 2'd0; p63_slip_d3 <= 2'd0;
      pend_wr_ptr    <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
      pend_bank_q[0] <= 2'd0; pend_bank_q[1] <= 2'd0; pend_bank_q[2] <= 2'd0; pend_bank_q[3] <= 2'd0;
      pend_lsig_q[0] <= 1'b0; pend_lsig_q[1] <= 1'b0; pend_lsig_q[2] <= 1'b0; pend_lsig_q[3] <= 1'b0;
      pend_slip_q[0] <= 2'd0; pend_slip_q[1] <= 2'd0; pend_slip_q[2] <= 2'd0; pend_slip_q[3] <= 2'd0;
    end else begin
      if (pkt_start) begin
        pilot_sr       <= 7'b1111111;
        y_wr_bank      <= 2'd0;
        p63_v_d1       <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0; p63_v_d4 <= 1'b0;
        p_v_s1         <= 1'b0; p_v_s2   <= 1'b0;
        sfo_calc_state <= 3'd0;
        cur_sym_slip_r <= 2'd0;
        pend_wr_ptr    <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
        if (fft_valid && fft_sym_first) begin
          first_sym_seen <= 1'b1;
          sym_idx_r      <= 16'd0;
          active_sym_r   <= 16'd0;
        end else begin
          first_sym_seen <= 1'b0;
          sym_idx_r      <= 16'd0;
          active_sym_r   <= 16'd0;
        end
      end else if (fft_valid && fft_sym_first) begin
        if (!first_sym_seen) begin
          first_sym_seen <= 1'b1;
          sym_idx_r      <= 16'd0;
          active_sym_r   <= 16'd0;
        end else begin
          sym_idx_r    <= sym_idx_r + 16'd1;
          active_sym_r <= sym_idx_r + 16'd1;
          if ((sym_idx_r + 16'd1) >= 16'd2) begin
            cur_sym_slip_r <= fft_sym_slip;
          end
        end
      end

      p_clr_s1 <= !pkt_start && is_sym_ge2 && fft_sym_first;
      p_v_s1   <= !pkt_start && is_sym_ge2 && is_pilot_bin;
      p_bin_s1 <= fft_bin_idx;

      p_clr_s2 <= !pkt_start && p_clr_s1;
      p_v_s2   <= !pkt_start && p_v_s1;
      p_bin_s2 <= p_bin_s1;

      if (pkt_start || p_clr_s2) begin
        if (p_v_s2 && !pkt_start) begin
          pilot_acc_re <= {{2{p_zre_s2[33]}}, p_zre_s2};
          pilot_acc_im <= {{2{p_zim_s2[33]}}, p_zim_s2};
        end else begin
          pilot_acc_re <= 36'sd0;
          pilot_acc_im <= 36'sd0;
        end
      end else if (p_v_s2) begin
        pilot_acc_re <= pilot_acc_re + {{2{p_zre_s2[33]}}, p_zre_s2};
        pilot_acc_im <= pilot_acc_im + {{2{p_zim_s2[33]}}, p_zim_s2};
      end

      if (!pkt_start) begin
        if (p_v_s2) begin
          case (p_bin_s2)
            6'd43: begin zp_re[0] <= p_zre_s2; zp_im[0] <= p_zim_s2; end
            6'd57: begin zp_re[1] <= p_zre_s2; zp_im[1] <= p_zim_s2; end
            6'd7:  begin zp_re[2] <= p_zre_s2; zp_im[2] <= p_zim_s2; end
            6'd21: begin zp_re[3] <= p_zre_s2; zp_im[3] <= p_zim_s2; end
            default: ;
          endcase
        end

        case (sfo_calc_state)
          3'd0: begin
            if (p_v_s2 && (p_bin_s2 == 6'd57)) begin
              sfo_calc_state <= 3'd1;
            end
          end
          3'd1: begin
            sfo_norm_sh_r  <= sfo_norm_sh_w;
            sfo_calc_state <= 3'd2;
          end
          3'd2: begin
            sfo_calc_state <= 3'd3;
          end
          3'd3: begin
            sfo_calc_state <= 3'd4;
          end
          3'd4: begin
            sfo_acc_re     <= sfo_p_re;
            sfo_acc_im     <= sfo_p_im;
            sfo_calc_state <= 3'd5;
          end
          3'd5: begin
            sfo_acc_re     <= sfo_acc_re + sfo_p_re;
            sfo_acc_im     <= sfo_acc_im + sfo_p_im;
            sfo_calc_state <= 3'd6;
          end
          3'd6: begin
            sfo_acc_re     <= sfo_acc_re + sfo_p_re;
            sfo_acc_im     <= sfo_acc_im + sfo_p_im;
            sfo_calc_state <= 3'd0;
          end
          default: sfo_calc_state <= 3'd0;
        endcase

        p63_v_d1    <= is_sym_ge2 && (fft_bin_idx == 6'd63);
        p63_bank_d1 <= y_wr_bank;
        p63_lsig_d1 <= (cur_sym_w == 16'd2);
        p63_slip_d1 <= cur_sym_slip_r;

        if (is_sym_ge2 && (fft_bin_idx == 6'd63)) begin
          y_wr_bank <= y_wr_bank + 2'd1;
          pilot_sr  <= {pilot_sr[5:0], pilot_sr[6] ^ pilot_sr[3]};
        end

        p63_v_d2    <= p63_v_d1;
        p63_bank_d2 <= p63_bank_d1;
        p63_lsig_d2 <= p63_lsig_d1;
        p63_slip_d2 <= p63_slip_d1;

        p63_v_d3    <= p63_v_d2;
        p63_bank_d3 <= p63_bank_d2;
        p63_lsig_d3 <= p63_lsig_d2;
        p63_slip_d3 <= p63_slip_d2;

        p63_v_d4    <= p63_v_d3;

        if (p63_v_d3) begin
          pend_bank_q[pend_wr_ptr] <= p63_bank_d3;
          pend_lsig_q[pend_wr_ptr] <= p63_lsig_d3;
          pend_slip_q[pend_wr_ptr] <= p63_slip_d3;
          pend_wr_ptr              <= pend_wr_ptr + 2'd1;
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
  // 5. Pipelined Type-II SFO Loop + Sequential 14-Cycle CORDIC + 2-Step EQ
  // -------------------------------------------------------------------------
  localparam signed [18:0] K_GAIN_Q17 = 19'sd79594;

  // Type-II (alpha=1/4, beta=1/32) SFO loop filter state (5-stage pipeline)
  reg signed [19:0] cpe_neg_r;
  reg [1:0]         cur_eq_bank_r;
  reg               cur_eq_lsig_r;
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

  wire signed [19:0] slip_off_bam20_w   = (cur_eq_slip_r == 2'b01) ? -20'sd16384 :
                                          ((cur_eq_slip_r == 2'b10) ?  20'sd16384 : 20'sd0);
  wire signed [21:0] omega_step_rnd_w   = omega_q26_r + 22'sd32;
  wire signed [19:0] omega_step_bam20_w = {{4{omega_step_rnd_w[21]}}, omega_step_rnd_w[21:6]};
  wire signed [20:0] sfo_err_rnd_w      = {sfo_err_r[19], sfo_err_r} + 21'sd2;
  wire signed [19:0] theta_upd_step_w   = {{1{sfo_err_rnd_w[20]}}, sfo_err_rnd_w[20:2]};
  wire signed [21:0] omega_clamped_w    = (omega_raw_r >  23'sd24576) ?  22'sd24576 :
                                          ((omega_raw_r < -23'sd24576) ? -22'sd24576 : omega_raw_r[21:0]);
  wire signed [21:0] omega_next_rnd_w   = omega_clamped_w + 22'sd32;
  wire signed [19:0] omega_la_step_w    = {{4{omega_next_rnd_w[21]}}, omega_next_rnd_w[21:6]};

  reg               cs_active;
  reg               cs_done_r;
  reg [1:0]         cs_pass;
  reg [3:0]         cs_step;
  reg signed [18:0] cs_x, cs_y;
  reg signed [19:0] cs_a;
  reg [1:0]         cs_bank_r;
  reg               cs_lsig_r;
  reg               cs_sfo_en_r;
  reg signed [15:0] cs_cos0_r, cs_sin0_r;
  reg signed [15:0] cs_cos1_r, cs_sin1_r;
  reg signed [15:0] cs_st2_cos_r, cs_st2_sin_r;
  reg signed [15:0] cs_st3_cos_r, cs_st3_sin_r;
  reg signed [15:0] nxt_cos_q15_r, nxt_sin_q15_r;
  reg signed [15:0] step2_cos_q15_r, step2_sin_q15_r;
  reg signed [15:0] step3_cos_q15_r, step3_sin_q15_r;
  reg signed [15:0] st_m_cos_r, st_m_sin_r;
  reg signed [15:0] cur_cos_q15_r, cur_sin_q15_r;
  reg signed [15:0] cos_q14_s1, sin_q14_s1;

  reg               stream_pending;
  reg               stream_active;
  reg [5:0]         stream_sc;
  reg [1:0]         stream_bank_r;
  reg               stream_lsig_r;
  reg               stream_sfo_en_r;

  wire signed [19:0] cs_init_ang_w = cs_launch_r ? ang0_init_r :
                                     ((cs_pass == 2'd0) ? ang1_init_r :
                                      ((cs_pass == 2'd1) ? ang2_step_r : ang3_step_r));
  wire               cs_gt_pi2_w   = (cs_init_ang_w[19:18] == 2'b01) && (|cs_init_ang_w[17:0]);
  wire               cs_lt_npi2_w  = (cs_init_ang_w[19:18] == 2'b10);

  function signed [15:0] sat16_from_18;
    input signed [17:0] v;
    begin
      if (v > 18'sd32767)       sat16_from_18 = 16'sd32767;
      else if (v < -18'sd32768) sat16_from_18 = -16'sd32768;
      else                      sat16_from_18 = v[15:0];
    end
  endfunction

  wire signed [15:0] cs_fin_cos_w = !cs_a[19] ?
                                    sat16_from_18(((cs_x - (cs_y >>> 4'd13)) + 19'sd2) >>> 2) :
                                    sat16_from_18(((cs_x + (cs_y >>> 4'd13)) + 19'sd2) >>> 2);
  wire signed [15:0] cs_fin_sin_w = !cs_a[19] ?
                                    sat16_from_18(((cs_y + (cs_x >>> 4'd13)) + 19'sd2) >>> 2) :
                                    sat16_from_18(((cs_y - (cs_x >>> 4'd13)) + 19'sd2) >>> 2);

  // Registered DSP MREGs for 2-step pipelined 1-subcarrier/cycle phasor update
  (* use_dsp = "yes" *) reg signed [31:0] rot_m_cc_r, rot_m_ss_r, rot_m_cs_r, rot_m_sc_r;
  wire signed [32:0] rot_nxt_re_w   = (rot_m_cc_r - rot_m_ss_r) + 33'sd16384;
  wire signed [32:0] rot_nxt_im_w   = (rot_m_cs_r + rot_m_sc_r) + 33'sd16384;
  wire signed [17:0] rot_nxt_re18_w = rot_nxt_re_w >>> 15;
  wire signed [17:0] rot_nxt_im18_w = rot_nxt_im_w >>> 15;

  wire [5:0]  stream_bin_w  = data_sc_to_bin(stream_sc);
  wire [31:0] eq_h_word_w   = h_ram_eq[stream_bin_w];
  wire [21:0] eq_inv_word_w = inv_ram[stream_bin_w];
  wire [9:0]  eq_h2_word_w  = h2_ram[stream_bin_w];

  // Dedicated 1W + 1R synchronous BRAM port for y_ram (1x RAMB18E1)
  (* KEEP = "TRUE" *) reg [31:0] y_rd_word_s1;
  always @(posedge clk) begin
    if (is_sym_ge2) begin
      y_ram[{y_wr_bank, fft_bin_idx}] <= {fft_i, fft_q};
    end
    if (stream_active) begin
      y_rd_word_s1 <= y_ram[{stream_bank_r, stream_bin_w}];
    end
  end

  // Stage S1: aligned with y_rd_word_s1
  reg               eq_v_s1, eq_lsig_s1;
  reg [5:0]         eq_sc_s1;
  reg signed [15:0] eq_hi_s1, eq_hq_s1;
  reg [5:0]         eq_sh_s1;
  reg [15:0]        eq_mant_s1;
  reg               csi_zero_s1;
  reg [4:0]         csi_clz_s1;
  reg [3:0]         csi_m_s1;

  // Stage S2: Y * (cos + j*sin)
  reg               eq_v_s2, eq_lsig_s2;
  reg [5:0]         eq_sc_s2;
  reg signed [15:0] eq_hi_s2, eq_hq_s2;
  reg [5:0]         eq_sh_s2;
  reg [15:0]        eq_mant_s2;
  reg signed [31:0] rot_re_s2, rot_im_s2;
  reg               csi_zero_s2;
  reg [8:0]         csi_prod_s2;
  reg signed [5:0]  csi_cdiff_s2;

  // Stage S3: rounded 17-bit Y_derot
  reg               eq_v_s3, eq_lsig_s3;
  reg [5:0]         eq_sc_s3;
  reg signed [15:0] eq_hi_s3, eq_hq_s3;
  reg [5:0]         eq_sh_s3;
  reg [15:0]        eq_mant_s3;
  reg signed [16:0] yd_i_s3, yd_q_s3;
  reg [3:0]         csi_s3;

  // Stage S4: P = Y_derot * conj(H)
  reg               eq_v_s4, eq_lsig_s4;
  reg [5:0]         eq_sc_s4;
  reg [5:0]         eq_sh_s4;
  reg [15:0]        eq_mant_s4;
  reg signed [33:0] p_re_s4, p_im_s4;
  reg [3:0]         csi_s4;

  // Stage S5: P * inv_mant (34 x 17 signed -> 51 bits)
  reg               eq_v_s5, eq_lsig_s5;
  reg [5:0]         eq_sc_s5;
  reg [5:0]         eq_sh_s5;
  reg signed [50:0] prod_re_s5, prod_im_s5;
  reg [3:0]         csi_s5;

  // Stage S6: Coarse byte shift (0, 8, 16, 24, 32) keeping 26 bits + 1 round bit
  reg               eq_v_s6, eq_lsig_s6;
  reg [5:0]         eq_sc_s6;
  reg [2:0]         eq_shf_s6;
  reg               eq_zero_s6;
  reg signed [25:0] c_re_s6, c_im_s6;
  reg [3:0]         csi_s6;

  wire signed [15:0] y_s1_i = y_rd_word_s1[31:16];
  wire signed [15:0] y_s1_q = y_rd_word_s1[15:0];

  wire [2:0] sh_c_w = eq_sh_s5[5:3];
  reg signed [25:0] c_re_mux, c_im_mux;
  always @(*) begin
    case (sh_c_w)
      3'd0: begin
        c_re_mux = {prod_re_s5[24:0], 1'b0};
        c_im_mux = {prod_im_s5[24:0], 1'b0};
      end
      3'd1: begin
        c_re_mux = prod_re_s5[32:7];
        c_im_mux = prod_im_s5[32:7];
      end
      3'd2: begin
        c_re_mux = prod_re_s5[40:15];
        c_im_mux = prod_im_s5[40:15];
      end
      3'd3: begin
        c_re_mux = prod_re_s5[48:23];
        c_im_mux = prod_im_s5[48:23];
      end
      default: begin
        c_re_mux = {{7{prod_re_s5[50]}}, prod_re_s5[50:31]};
        c_im_mux = {{7{prod_im_s5[50]}}, prod_im_s5[50:31]};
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

  always @(posedge clk) begin
    if (rst || pkt_start) begin
      sfo_slip_req     <= 2'd0;
      sfo_omega_q26    <= 16'sd0;
      sfo_update_valid <= 1'b0;
      sfo_expect_vec_r <= 1'b0;
      cpe_neg_r        <= 20'sd0;
      cur_eq_bank_r    <= 2'd0;
      cur_eq_lsig_r    <= 1'b0;
      cur_eq_slip_r    <= 2'd0;
      sfo_vec_ang_r    <= 20'sd0;
      theta_pred_s0_r  <= 20'sd0;
      sfo_mul_v        <= 1'b0;
      sfo_prod38_r     <= 38'sd0;
      theta_pred_r     <= 20'sd0;
      sfo_loop_s1      <= 1'b0;
      sfo_err_r        <= 20'sd0;
      sfo_loop_s2      <= 1'b0;
      theta_next_r     <= 20'sd0;
      omega_raw_r      <= 23'sd0;
      sfo_loop_s3      <= 1'b0;
      theta_la_r       <= 20'sd0;
      sfo_loop_s4      <= 1'b0;
      theta_x26_r      <= 20'sd0; theta_x25_r <= 20'sd0; theta_x3_r <= 20'sd0;
      ang0_init_r      <= 20'sd0; ang1_init_r <= 20'sd0; ang2_step_r <= 20'sd0; ang3_step_r <= 20'sd0;
      cs_launch_r      <= 1'b0;
      theta_state_r    <= 20'sd0;
      omega_q26_r      <= 22'sd0;
      theta_use_r      <= 20'sd0;
      slip_in_flight_r <= 1'b0;
      cs_active        <= 1'b0;
      cs_done_r        <= 1'b0;
      cs_pass          <= 2'd0;
      cs_step          <= 4'd0;
      cs_x             <= 19'sd0; cs_y <= 19'sd0; cs_a <= 20'sd0;
      cs_bank_r        <= 2'd0; cs_lsig_r <= 1'b0; cs_sfo_en_r <= 1'b0;
      cs_cos0_r        <= 16'sd32767; cs_sin0_r <= 16'sd0;
      cs_cos1_r        <= 16'sd32767; cs_sin1_r <= 16'sd0;
      cs_st2_cos_r     <= 16'sd32767; cs_st2_sin_r <= 16'sd0;
      cs_st3_cos_r     <= 16'sd32767; cs_st3_sin_r <= 16'sd0;
      nxt_cos_q15_r    <= 16'sd32767; nxt_sin_q15_r <= 16'sd0;
      step2_cos_q15_r  <= 16'sd32767; step2_sin_q15_r <= 16'sd0;
      step3_cos_q15_r  <= 16'sd32767; step3_sin_q15_r <= 16'sd0;
      st_m_cos_r       <= 16'sd32767; st_m_sin_r <= 16'sd0;
      cur_cos_q15_r    <= 16'sd32767; cur_sin_q15_r <= 16'sd0;
      cos_q14_s1       <= 16'sd16384; sin_q14_s1 <= 16'sd0;
      rot_m_cc_r       <= 32'sd0; rot_m_ss_r <= 32'sd0;
      rot_m_cs_r       <= 32'sd0; rot_m_sc_r <= 32'sd0;
      stream_pending   <= 1'b0;
      stream_active    <= 1'b0; stream_sc <= 6'd0;
      stream_bank_r    <= 2'd0; stream_lsig_r <= 1'b0; stream_sfo_en_r <= 1'b0;
      eq_v_s1 <= 1'b0; eq_lsig_s1 <= 1'b0; eq_sc_s1 <= 6'd0;
      eq_hi_s1 <= 16'sd0; eq_hq_s1 <= 16'sd0; eq_sh_s1 <= 6'd0; eq_mant_s1 <= 16'd0;
      csi_zero_s1 <= 1'b0; csi_clz_s1 <= 5'd0; csi_m_s1 <= 4'd8;
      eq_v_s2 <= 1'b0; eq_lsig_s2 <= 1'b0; eq_sc_s2 <= 6'd0;
      eq_hi_s2 <= 16'sd0; eq_hq_s2 <= 16'sd0; eq_sh_s2 <= 6'd0; eq_mant_s2 <= 16'd0;
      rot_re_s2 <= 32'sd0; rot_im_s2 <= 32'sd0;
      csi_zero_s2 <= 1'b0; csi_prod_s2 <= 9'd0; csi_cdiff_s2 <= 6'sd0;
      eq_v_s3 <= 1'b0; eq_lsig_s3 <= 1'b0; eq_sc_s3 <= 6'd0;
      eq_hi_s3 <= 16'sd0; eq_hq_s3 <= 16'sd0; eq_sh_s3 <= 6'd0; eq_mant_s3 <= 16'd0;
      yd_i_s3 <= 17'sd0; yd_q_s3 <= 17'sd0;
      csi_s3 <= 4'd8;
      eq_v_s4 <= 1'b0; eq_lsig_s4 <= 1'b0; eq_sc_s4 <= 6'd0;
      eq_sh_s4 <= 6'd0; eq_mant_s4 <= 16'd0; p_re_s4 <= 34'sd0; p_im_s4 <= 34'sd0;
      csi_s4 <= 4'd8;
      eq_v_s5 <= 1'b0; eq_lsig_s5 <= 1'b0; eq_sc_s5 <= 6'd0;
      eq_sh_s5 <= 6'd0; prod_re_s5 <= 51'sd0; prod_im_s5 <= 51'sd0;
      csi_s5 <= 4'd8;
      eq_v_s6 <= 1'b0; eq_lsig_s6 <= 1'b0; eq_sc_s6 <= 6'd0;
      eq_shf_s6 <= 3'd0; eq_zero_s6 <= 1'b1; c_re_s6 <= 26'sd0; c_im_s6 <= 26'sd0;
      csi_s6 <= 4'd8;
      eq_valid     <= 1'b0;
      eq_sym_start <= 1'b0;
      eq_is_lsig   <= 1'b0;
      eq_sc_idx    <= 6'd0;
      eq_i         <= 16'sd0;
      eq_q         <= 16'sd0;
      eq_csi       <= 4'd8;
    end else begin
      sfo_mul_v        <= 1'b0;
      sfo_loop_s1      <= 1'b0;
      sfo_loop_s2      <= 1'b0;
      sfo_loop_s3      <= 1'b0;
      sfo_loop_s4      <= 1'b0;
      cs_launch_r      <= 1'b0;
      cs_done_r        <= 1'b0;
      sfo_update_valid <= 1'b0;
      if (sfo_slip_ack) begin
        sfo_slip_req <= 2'd0;
      end

      // Back-to-back CPE + SFO vectoring outputs from u_cpe_cordic
      if (cordic_vec_out_valid) begin
        if (!sfo_expect_vec_r) begin
          if (pend_cnt != 3'd0) begin
            cpe_neg_r        <= -cordic_vec_angle;
            cur_eq_bank_r    <= pend_bank_q[pend_rd_ptr];
            cur_eq_lsig_r    <= pend_lsig_q[pend_rd_ptr];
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

      // 5-stage pipelined Type-II (alpha=1/4, beta=1/32) SFO loop filter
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
          theta_use_r <= 20'sd0;
          theta_x26_r <= 20'sd0;
          theta_x25_r <= 20'sd0;
          theta_x3_r  <= 20'sd0;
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
              sfo_slip_req     <= 2'b01; // -1 sample (15-sample CP)
              slip_in_flight_r <= 1'b1;
            end else if (theta_la_r < -20'sd8192) begin
              sfo_slip_req     <= 2'b10; // +1 sample (17-sample CP)
              slip_in_flight_r <= 1'b1;
            end
          end
        end
      end

      // Single sequential 14-cycle CORDIC: 1 pass for CPE-only / L-SIG, 4 passes for SFO DATA
      if (cs_launch_r) begin
        cs_active   <= 1'b1;
        cs_pass     <= 2'd0;
        cs_step     <= 4'd0;
        cs_bank_r   <= cur_eq_bank_r;
        cs_lsig_r   <= cur_eq_lsig_r;
        cs_sfo_en_r <= sfo_track_en && !cur_eq_lsig_r;
        if (cs_gt_pi2_w) begin
          cs_x <= 19'sd0; cs_y <= K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144;
        end else if (cs_lt_npi2_w) begin
          cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144;
        end else begin
          cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w;
        end
      end else if (cs_active) begin
        if (cs_step == 4'd13) begin
          case (cs_pass)
            2'd0: begin
              cs_cos0_r <= cs_fin_cos_w;
              cs_sin0_r <= cs_fin_sin_w;
              if (!cs_sfo_en_r) begin
                cs_active <= 1'b0;
                cs_done_r <= 1'b1;
              end else begin
                cs_pass <= 2'd1;
                cs_step <= 4'd0;
                if (cs_gt_pi2_w) begin
                  cs_x <= 19'sd0; cs_y <= K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144;
                end else if (cs_lt_npi2_w) begin
                  cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144;
                end else begin
                  cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w;
                end
              end
            end
            2'd1: begin
              cs_cos1_r <= cs_fin_cos_w;
              cs_sin1_r <= cs_fin_sin_w;
              cs_pass   <= 2'd2;
              cs_step   <= 4'd0;
              if (cs_gt_pi2_w) begin
                cs_x <= 19'sd0; cs_y <= K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144;
              end else if (cs_lt_npi2_w) begin
                cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144;
              end else begin
                cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w;
              end
            end
            2'd2: begin
              cs_st2_cos_r <= cs_fin_cos_w;
              cs_st2_sin_r <= cs_fin_sin_w;
              cs_pass      <= 2'd3;
              cs_step      <= 4'd0;
              if (cs_gt_pi2_w) begin
                cs_x <= 19'sd0; cs_y <= K_GAIN_Q17; cs_a <= cs_init_ang_w - 20'sd262144;
              end else if (cs_lt_npi2_w) begin
                cs_x <= 19'sd0; cs_y <= -K_GAIN_Q17; cs_a <= cs_init_ang_w + 20'sd262144;
              end else begin
                cs_x <= K_GAIN_Q17; cs_y <= 19'sd0; cs_a <= cs_init_ang_w;
              end
            end
            default: begin
              cs_st3_cos_r <= cs_fin_cos_w;
              cs_st3_sin_r <= cs_fin_sin_w;
              cs_active    <= 1'b0;
              cs_done_r    <= 1'b1;
            end
          endcase
        end else begin
          if (!cs_a[19]) begin
            cs_x <= cs_x - (cs_y >>> cs_step);
            cs_y <= cs_y + (cs_x >>> cs_step);
            cs_a <= cs_a - atan_bam20(cs_step);
          end else begin
            cs_x <= cs_x + (cs_y >>> cs_step);
            cs_y <= cs_y - (cs_x >>> cs_step);
            cs_a <= cs_a + atan_bam20(cs_step);
          end
          cs_step <= cs_step + 4'd1;
        end
      end

      if ((cs_done_r || stream_pending) && !div_busy_w && !stream_active) begin
        stream_pending  <= 1'b0;
        cur_cos_q15_r   <= cs_cos0_r;
        cur_sin_q15_r   <= cs_sin0_r;
        nxt_cos_q15_r   <= cs_cos1_r;
        nxt_sin_q15_r   <= cs_sin1_r;
        step2_cos_q15_r <= cs_st2_cos_r;
        step2_sin_q15_r <= cs_st2_sin_r;
        step3_cos_q15_r <= cs_st3_cos_r;
        step3_sin_q15_r <= cs_st3_sin_r;
        st_m_cos_r      <= cs_st2_cos_r;
        st_m_sin_r      <= cs_st2_sin_r;
        stream_bank_r   <= cs_bank_r;
        stream_lsig_r   <= cs_lsig_r;
        stream_sfo_en_r <= cs_sfo_en_r;
        stream_active   <= 1'b1;
        stream_sc       <= 6'd0;
      end else if (cs_done_r) begin
        stream_pending <= 1'b1;
      end

      // Stream 48 subcarriers (2-step DSP-pipelined Q1.15 recurrence: P_{n+2} = P_n * W_{dk})
      if (stream_active) begin
        cos_q14_s1 <= (cur_cos_q15_r + 17'sd1) >>> 1;
        sin_q14_s1 <= (cur_sin_q15_r + 17'sd1) >>> 1;
        if (stream_sfo_en_r) begin
          rot_m_cc_r <= cur_cos_q15_r * st_m_cos_r;
          rot_m_ss_r <= cur_sin_q15_r * st_m_sin_r;
          rot_m_cs_r <= cur_cos_q15_r * st_m_sin_r;
          rot_m_sc_r <= cur_sin_q15_r * st_m_cos_r;
          if (stream_sc == 6'd0) begin
            cur_cos_q15_r <= nxt_cos_q15_r;
            cur_sin_q15_r <= nxt_sin_q15_r;
          end else begin
            cur_cos_q15_r <= sat16_from_18(rot_nxt_re18_w);
            cur_sin_q15_r <= sat16_from_18(rot_nxt_im18_w);
          end
          if ((stream_sc == 6'd2)  || (stream_sc == 6'd3)  ||
              (stream_sc == 6'd15) || (stream_sc == 6'd16) ||
              (stream_sc == 6'd21) || (stream_sc == 6'd22) ||
              (stream_sc == 6'd27) || (stream_sc == 6'd28) ||
              (stream_sc == 6'd40) || (stream_sc == 6'd41)) begin
            st_m_cos_r <= step3_cos_q15_r;
            st_m_sin_r <= step3_sin_q15_r;
          end else begin
            st_m_cos_r <= step2_cos_q15_r;
            st_m_sin_r <= step2_sin_q15_r;
          end
        end
        if (stream_sc == 6'd47) begin
          stream_active <= 1'b0;
          stream_sc     <= 6'd0;
        end else begin
          stream_sc <= stream_sc + 6'd1;
        end
      end

      // Stage S1: metadata aligned with BRAM read
      eq_v_s1    <= stream_active;
      eq_lsig_s1 <= stream_lsig_r;
      eq_sc_s1   <= stream_sc;
      eq_hi_s1   <= eq_h_word_w[31:16];
      eq_hq_s1   <= eq_h_word_w[15:0];
      eq_sh_s1    <= eq_inv_word_w[21:16];
      eq_mant_s1  <= eq_inv_word_w[15:0];
      csi_zero_s1 <= eq_h2_word_w[9];
      csi_clz_s1  <= eq_h2_word_w[8:4];
      csi_m_s1    <= eq_h2_word_w[3:0];

      // Stage S2: Y * (cos + j*sin)
      eq_v_s2    <= eq_v_s1;
      eq_lsig_s2 <= eq_lsig_s1;
      eq_sc_s2   <= eq_sc_s1;
      eq_hi_s2   <= eq_hi_s1;
      eq_hq_s2   <= eq_hq_s1;
      eq_sh_s2   <= eq_sh_s1;
      eq_mant_s2 <= eq_mant_s1;
      rot_re_s2  <= (y_s1_i * cos_q14_s1) - (y_s1_q * sin_q14_s1);
      rot_im_s2  <= (y_s1_i * sin_q14_s1) + (y_s1_q * cos_q14_s1);
      csi_zero_s2  <= csi_zero_s1;
      csi_prod_s2  <= csi_m_s1 * mean_inv_r;
      csi_cdiff_s2 <= $signed({1'b0, mean_clz_r}) - $signed({1'b0, csi_clz_s1});

      // Stage S3: rounded 17-bit Y_derot
      eq_v_s3    <= eq_v_s2;
      eq_lsig_s3 <= eq_lsig_s2;
      eq_sc_s3   <= eq_sc_s2;
      eq_hi_s3   <= eq_hi_s2;
      eq_hq_s3   <= eq_hq_s2;
      eq_sh_s3   <= eq_sh_s2;
      eq_mant_s3 <= eq_mant_s2;
      yd_i_s3    <= (rot_re_s2 + 32'sd8192) >>> 14;
      yd_q_s3    <= (rot_im_s2 + 32'sd8192) >>> 14;
      csi_s3     <= csi_nxt_w;

      // Stage S4: Y_derot * conj(H)
      eq_v_s4    <= eq_v_s3;
      eq_lsig_s4 <= eq_lsig_s3;
      eq_sc_s4   <= eq_sc_s3;
      eq_sh_s4   <= eq_sh_s3;
      eq_mant_s4 <= eq_mant_s3;
      p_re_s4    <= (yd_i_s3 * eq_hi_s3) + (yd_q_s3 * eq_hq_s3);
      p_im_s4    <= (yd_q_s3 * eq_hi_s3) - (yd_i_s3 * eq_hq_s3);
      csi_s4     <= csi_s3;

      // Stage S5: P * inv_mant
      eq_v_s5    <= eq_v_s4;
      eq_lsig_s5 <= eq_lsig_s4;
      eq_sc_s5   <= eq_sc_s4;
      eq_sh_s5   <= eq_sh_s4;
      prod_re_s5 <= p_re_s4 * $signed({1'b0, eq_mant_s4});
      prod_im_s5 <= p_im_s4 * $signed({1'b0, eq_mant_s4});
      csi_s5     <= csi_s4;

      // Stage S6: Coarse byte shift
      eq_v_s6    <= eq_v_s5;
      eq_lsig_s6 <= eq_lsig_s5;
      eq_sc_s6   <= eq_sc_s5;
      eq_shf_s6  <= eq_sh_s5[2:0];
      eq_zero_s6 <= (eq_sh_s5 == 6'd0);
      c_re_s6    <= c_re_mux;
      c_im_s6    <= c_im_mux;
      csi_s6     <= csi_s5;

      // Stage S7 (output): Fine shift + round + Q3.12 saturate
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
