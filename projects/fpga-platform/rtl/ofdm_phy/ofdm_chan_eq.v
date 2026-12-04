`timescale 1ns/1ps
// IEEE 802.11a/g Channel Estimator, 4-Pilot CPE Tracker, and ZF Equalizer (100 MHz).
// Verilog-2001 only.
//
// Area-optimized architecture for Zynq-7020:
//   - Sym 0 (T1) & Sym 1 (T2): averages (T1[k]+T2[k])>>>1 * LTS_REF[k], computes
//     mag2=|H|^2 and 1/mag2 for the 48 data bins via 4 compact 8-cycle Radix-4 engines.
//   - Sym >= 2 (ofdm_sym_idx = sym-2; 0=L-SIG, 1+=DATA): buffers 64 Y bins into
//     4-bank RAMB18E1 (y_ram), accumulates 4-pilot correlation against p_base*pol
//     (x^7+x^4+1 LFSR seeded 7'b1111111 at ofdm_sym_idx==0), estimates cpe_ang_bam20
//     via ofdm_cordic20, computes (cos, sin) via a 14-cycle iterative CORDIC,
//     derotates & equalizes to signed Q3.12 (4096 = +1.0), and streams 48 data
//     subcarriers in IEEE order (eq_sc_idx 0..47).
module ofdm_chan_eq (
  input  wire               clk,
  input  wire               rst,
  input  wire               pkt_start,
  input  wire               fft_valid,
  input  wire               fft_sym_first,
  input  wire        [5:0]  fft_bin_idx,
  input  wire signed [15:0] fft_i,
  input  wire signed [15:0] fft_q,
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
  // 3. Sym 0 (T1) & Sym 1 (T2): Channel Est + 2-Engine Iterative Radix-4 Divider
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
  reg signed [16:0] p_yi_s1, p_yq_s1;
  reg signed [15:0] p_hi_s1, p_hq_s1;

  reg               p_v_s2, p_clr_s2;
  reg signed [33:0] p_zre_s2, p_zim_s2;

  reg signed [35:0] pilot_acc_re, pilot_acc_im;

  reg        p63_v_d1, p63_v_d2, p63_v_d3;
  reg [1:0]  p63_bank_d1, p63_bank_d2, p63_bank_d3;
  reg        p63_lsig_d1, p63_lsig_d2, p63_lsig_d3;

  wire acc_fits_28 = ((&pilot_acc_re[35:27]) || (~|pilot_acc_re[35:27])) &&
                     ((&pilot_acc_im[35:27]) || (~|pilot_acc_im[35:27]));
  wire signed [27:0] cordic_vec_x = acc_fits_28 ? pilot_acc_re[27:0] : pilot_acc_re[35:8];
  wire signed [27:0] cordic_vec_y = acc_fits_28 ? pilot_acc_im[27:0] : pilot_acc_im[35:8];

  wire               cordic_vec_out_valid;
  wire signed [19:0] cordic_vec_angle;

  ofdm_cordic20 u_cpe_cordic (
    .clk             (clk),
    .rst             (rst),
    .vec_in_valid    (p63_v_d3),
    .vec_x           (cordic_vec_x),
    .vec_y           (cordic_vec_y),
    .vec_out_valid   (cordic_vec_out_valid),
    .vec_angle_bam20 (cordic_vec_angle),
    .nco_load        (1'b0),
    .nco_step_bam20  (20'sd0),
    .rot_bypass      (1'b1),
    .rot_in_valid    (1'b0),
    .rot_in_i        (12'sd0),
    .rot_in_q        (12'sd0),
    .rot_out_valid   (),
    .rot_out_i       (),
    .rot_out_q       ()
  );

  reg [1:0] pend_bank_q [0:3];
  reg       pend_lsig_q [0:3];
  reg [1:0] pend_wr_ptr, pend_rd_ptr;
  reg [2:0] pend_cnt;

  always @(posedge clk) begin
    if (rst) begin
      first_sym_seen <= 1'b0;
      sym_idx_r      <= 16'd0;
      active_sym_r   <= 16'd0;
      pilot_sr       <= 7'b1111111;
      y_wr_bank      <= 2'd0;
      p_v_s1         <= 1'b0; p_clr_s1 <= 1'b0;
      p_yi_s1        <= 17'sd0; p_yq_s1 <= 17'sd0;
      p_hi_s1        <= 16'sd0; p_hq_s1 <= 16'sd0;
      p_v_s2         <= 1'b0; p_clr_s2 <= 1'b0;
      p_zre_s2       <= 34'sd0; p_zim_s2 <= 34'sd0;
      pilot_acc_re   <= 36'sd0; pilot_acc_im <= 36'sd0;
      p63_v_d1       <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0;
      p63_bank_d1    <= 2'd0; p63_bank_d2 <= 2'd0; p63_bank_d3 <= 2'd0;
      p63_lsig_d1    <= 1'b0; p63_lsig_d2 <= 1'b0; p63_lsig_d3 <= 1'b0;
      pend_wr_ptr    <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
      pend_bank_q[0] <= 2'd0; pend_bank_q[1] <= 2'd0; pend_bank_q[2] <= 2'd0; pend_bank_q[3] <= 2'd0;
      pend_lsig_q[0] <= 1'b0; pend_lsig_q[1] <= 1'b0; pend_lsig_q[2] <= 1'b0; pend_lsig_q[3] <= 1'b0;
    end else begin
      if (pkt_start) begin
        pilot_sr    <= 7'b1111111;
        y_wr_bank   <= 2'd0;
        p63_v_d1    <= 1'b0; p63_v_d2 <= 1'b0; p63_v_d3 <= 1'b0;
        p_v_s1      <= 1'b0; p_v_s2   <= 1'b0;
        pend_wr_ptr <= 2'd0; pend_rd_ptr <= 2'd0; pend_cnt <= 3'd0;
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
        end
      end

      p_clr_s1 <= !pkt_start && is_sym_ge2 && fft_sym_first;
      p_v_s1   <= !pkt_start && is_sym_ge2 && is_pilot_bin;
      if (pilot_neg) begin
        p_yi_s1 <= -$signed({fft_i[15], fft_i});
        p_yq_s1 <= -$signed({fft_q[15], fft_q});
      end else begin
        p_yi_s1 <= $signed({fft_i[15], fft_i});
        p_yq_s1 <= $signed({fft_q[15], fft_q});
      end
      p_hi_s1 <= hp_rd_i;
      p_hq_s1 <= hp_rd_q;

      p_clr_s2 <= !pkt_start && p_clr_s1;
      p_v_s2   <= !pkt_start && p_v_s1;
      p_zre_s2 <= (p_yi_s1 * p_hi_s1) + (p_yq_s1 * p_hq_s1);
      p_zim_s2 <= (p_yq_s1 * p_hi_s1) - (p_yi_s1 * p_hq_s1);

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
        p63_v_d1    <= is_sym_ge2 && (fft_bin_idx == 6'd63);
        p63_bank_d1 <= y_wr_bank;
        p63_lsig_d1 <= (cur_sym_w == 16'd2);

        if (is_sym_ge2 && (fft_bin_idx == 6'd63)) begin
          y_wr_bank <= y_wr_bank + 2'd1;
          pilot_sr  <= {pilot_sr[5:0], pilot_sr[6] ^ pilot_sr[3]};
        end

        p63_v_d2    <= p63_v_d1;
        p63_bank_d2 <= p63_bank_d1;
        p63_lsig_d2 <= p63_lsig_d1;

        p63_v_d3    <= p63_v_d2;
        p63_bank_d3 <= p63_bank_d2;
        p63_lsig_d3 <= p63_lsig_d2;

        if (p63_v_d3) begin
          pend_bank_q[pend_wr_ptr] <= p63_bank_d3;
          pend_lsig_q[pend_wr_ptr] <= p63_lsig_d3;
          pend_wr_ptr              <= pend_wr_ptr + 2'd1;
        end
        if (cordic_vec_out_valid && (pend_cnt != 3'd0)) begin
          pend_rd_ptr <= pend_rd_ptr + 2'd1;
        end
        case ({p63_v_d3, (cordic_vec_out_valid && (pend_cnt != 3'd0))})
          2'b10:   pend_cnt <= pend_cnt + 3'd1;
          2'b01:   pend_cnt <= pend_cnt - 3'd1;
          default: pend_cnt <= pend_cnt;
        endcase
      end
    end
  end

  // -------------------------------------------------------------------------
  // 5. Iterative 14-Cycle CORDIC (cos, sin) + Complex Derotate + ZF Equalize
  // -------------------------------------------------------------------------
  localparam signed [18:0] K_GAIN_Q17 = 19'sd79594;

  reg               cs_active;
  reg [3:0]         cs_step;
  reg signed [18:0] cs_x, cs_y;
  reg signed [19:0] cs_a;
  reg [1:0]         cs_bank_r;
  reg               cs_lsig_r;
  reg signed [15:0] cos_q14_r, sin_q14_r;

  reg               stream_pending;
  reg               stream_active;
  reg [5:0]         stream_sc;
  reg [1:0]         stream_bank_r;
  reg               stream_lsig_r;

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

  wire signed [19:0] cpe_neg_w   = -cordic_vec_angle;
  wire               cpe_gt_pi2  = (cpe_neg_w[19:18] == 2'b01) && (|cpe_neg_w[17:0]);
  wire               cpe_lt_npi2 = (cpe_neg_w[19:18] == 2'b10);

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
      cs_active     <= 1'b0; cs_step     <= 4'd0;
      cs_x          <= 19'sd0; cs_y      <= 19'sd0; cs_a <= 20'sd0;
      cs_bank_r     <= 2'd0; cs_lsig_r   <= 1'b0;
      cos_q14_r     <= 16'sd16384; sin_q14_r <= 16'sd0;
      stream_pending <= 1'b0;
      stream_active <= 1'b0; stream_sc   <= 6'd0;
      stream_bank_r <= 2'd0; stream_lsig_r <= 1'b0;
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
      // 14-cycle iterative CORDIC for cos(-cpe) & sin(-cpe)
      if (cordic_vec_out_valid && (pend_cnt != 3'd0)) begin
        cs_active <= 1'b1;
        cs_step   <= 4'd0;
        cs_bank_r <= pend_bank_q[pend_rd_ptr];
        cs_lsig_r <= pend_lsig_q[pend_rd_ptr];
        if (cpe_gt_pi2) begin
          cs_x <= 19'sd0;
          cs_y <= K_GAIN_Q17;
          cs_a <= cpe_neg_w - 20'sd262144;
        end else if (cpe_lt_npi2) begin
          cs_x <= 19'sd0;
          cs_y <= -K_GAIN_Q17;
          cs_a <= cpe_neg_w + 20'sd262144;
        end else begin
          cs_x <= K_GAIN_Q17;
          cs_y <= 19'sd0;
          cs_a <= cpe_neg_w;
        end
      end else if (cs_active) begin
        if (!cs_a[19]) begin
          cs_x <= cs_x - (cs_y >>> cs_step);
          cs_y <= cs_y + (cs_x >>> cs_step);
          cs_a <= cs_a - atan_bam20(cs_step);
        end else begin
          cs_x <= cs_x + (cs_y >>> cs_step);
          cs_y <= cs_y - (cs_x >>> cs_step);
          cs_a <= cs_a + atan_bam20(cs_step);
        end
        if (cs_step == 4'd13) begin
          cs_active     <= 1'b0;
          if (!div_busy_w) begin
            stream_active <= 1'b1;
            stream_sc     <= 6'd0;
          end else begin
            stream_pending <= 1'b1;
          end
          stream_bank_r <= cs_bank_r;
          stream_lsig_r <= cs_lsig_r;
          // Latch final Q1.14 cos/sin from next-cycle values
          if (!cs_a[19]) begin
            cos_q14_r <= ((cs_x - (cs_y >>> 4'd13)) + 19'sd4) >>> 3;
            sin_q14_r <= ((cs_y + (cs_x >>> 4'd13)) + 19'sd4) >>> 3;
          end else begin
            cos_q14_r <= ((cs_x + (cs_y >>> 4'd13)) + 19'sd4) >>> 3;
            sin_q14_r <= ((cs_y - (cs_x >>> 4'd13)) + 19'sd4) >>> 3;
          end
        end else begin
          cs_step <= cs_step + 4'd1;
        end
      end

      if (stream_pending && !div_busy_w) begin
        stream_pending <= 1'b0;
        stream_active  <= 1'b1;
        stream_sc      <= 6'd0;
      end

      // Stream 48 subcarriers
      if (stream_active) begin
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
      rot_re_s2  <= (y_s1_i * cos_q14_r) - (y_s1_q * sin_q14_r);
      rot_im_s2  <= (y_s1_i * sin_q14_r) + (y_s1_q * cos_q14_r);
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
