`timescale 1ns/1ps
// Pipelined 17-stage TX DSP block on l_clk providing:
//   - Bit-exact TX bypass (tx_bypass=1)
//   - v1-compatible rectangular I/Q clamp (clip_en=1, cfr_mode=0)
//   - Circular phase-preserving vector magnitude CFR (clip_en=1, cfr_mode=1)
//   - Smooth Q1.14 burst envelope gate ramp (gate_en=1, burst_mute, ramp_step)
// Every arithmetic stage is bounded to <= 1 CARRY4 chain / 2 LUT levels, with
// dedicated DSP48E1 AREG/BREG -> MREG -> PREG pipelining for 250 MHz closure.
module dfe_tx_cfr_ramp (
  input  wire               clk,
  input  wire               rst,
  input  wire               tx_bypass,
  input  wire               clip_en,
  input  wire               cfr_mode,
  input  wire               gate_en,
  input  wire               burst_mute,
  input  wire        [15:0] clip_thresh, // unsigned [14:0] (0..32767)
  input  wire        [15:0] ramp_step,   // unsigned Q1.14 step per sample (1..16384)
  input  wire               valid_i,
  input  wire               valid_q,
  input  wire signed [15:0] in_i,
  input  wire signed [15:0] in_q,
  output reg                out_valid,
  output reg  signed [15:0] out_i,
  output reg  signed [15:0] out_q,
  output reg         [15:0] out_mag_i,
  output reg         [15:0] out_mag_q,
  output reg                clip_hit_out
);

  // 256-entry reciprocal ROM: round(2^29 / (32768 + k*128 + 64)) in [8200..16352]
  reg [14:0] recip_rom [0:255];
  integer rom_k;
  initial begin
    for (rom_k = 0; rom_k < 256; rom_k = rom_k + 1) begin
      recip_rom[rom_k] = (30'd536870912 + ((32768 + rom_k * 128 + 64) / 2)) / (32768 + rom_k * 128 + 64);
    end
  end

  // Local registered shadow of quasi-static configuration inputs
  reg               tx_bypass_r, clip_en_r, cfr_mode_r, gate_en_r, burst_mute_r;
  reg        [14:0] clip_thresh_r, step_clamped_r;
  reg signed [15:0] lim_pos_r, lim_neg_r;

  wire v_in = valid_i | valid_q;
  wire [14:0] step_clamped_w = (ramp_step == 16'd0) ? 15'd1 :
                               ((ramp_step > 16'd16384) ? 15'd16384 : ramp_step[14:0]);

  reg [14:0] env_q14;
  wire [15:0] env_up_w   = {1'b0, env_q14} + {1'b0, step_clamped_r};
  wire [15:0] env_dn_w   = {1'b0, env_q14} - {1'b0, step_clamped_r};
  wire [14:0] env_next_w = (!gate_en_r) ? 15'd16384 :
                           (burst_mute_r ? (env_dn_w[15] ? 15'd0 : env_dn_w[14:0]) :
                                           ((env_up_w[15] | env_up_w[14]) ? 15'd16384 : env_up_w[14:0]));

  // Valid pipeline registers (S1..S16; S17 drives out_valid)
  reg v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16;

  // S1: pure boundary input FFs
  reg signed [15:0] s1_i, s1_q;
  reg        [14:0] s1_env;

  // S2: 16-bit abs + rectangular clamp
  reg signed [15:0] s2_i, s2_q, rect_i_s2, rect_q_s2;
  reg               rect_hit_s2;
  reg        [15:0] abs_i_s2, abs_q_s2;
  reg        [14:0] s2_env;

  wire signed [16:0] s1_i_ext  = {s1_i[15], s1_i};
  wire signed [16:0] s1_q_ext  = {s1_q[15], s1_q};
  wire        [16:0] abs_i_w   = s1_i_ext[16] ? (~s1_i_ext + 17'd1) : s1_i_ext;
  wire        [16:0] abs_q_w   = s1_q_ext[16] ? (~s1_q_ext + 17'd1) : s1_q_ext;
  wire               s1_i_hi_w = (s1_i > lim_pos_r);
  wire               s1_i_lo_w = (s1_i < lim_neg_r);
  wire               s1_q_hi_w = (s1_q > lim_pos_r);
  wire               s1_q_lo_w = (s1_q < lim_neg_r);

  // S3: max/min compare + precompute (x>>3)+(x>>4) + telemetry mag clamp
  reg        [15:0] mx_s3, mn_s3;
  reg               ge_s3;
  reg        [13:0] a316_i_s3, a316_q_s3;
  wire       [13:0] a316_mx_w = ge_s3 ? a316_i_s3 : a316_q_s3;

  // S4: 2-input segment halves
  reg        [16:0] l1_a_s4, l1_b_s4, l2_a_s4, l2_b_s4, l3_a_s4, l3_b_s4;
  reg        [15:0] mx_s4;

  // S5: 2-input segment sums
  reg        [16:0] l1_s5, l2_s5, l3_s5;
  reg        [15:0] mx_s5;

  // S6: pairwise max level 1
  reg        [16:0] m12_s6, m3m_s6;

  // S7: final vector magnitude
  reg        [15:0] mag_s7;
  wire       [16:0] mag_max_w = (m12_s6 >= m3m_s6) ? m12_s6 : m3m_s6;

  // S8: CLZ + threshold compare
  function [3:0] clz16;
    input [15:0] val;
    begin
      if      (val[15]) clz16 = 4'd0;
      else if (val[14]) clz16 = 4'd1;
      else if (val[13]) clz16 = 4'd2;
      else if (val[12]) clz16 = 4'd3;
      else if (val[11]) clz16 = 4'd4;
      else if (val[10]) clz16 = 4'd5;
      else if (val[9])  clz16 = 4'd6;
      else if (val[8])  clz16 = 4'd7;
      else if (val[7])  clz16 = 4'd8;
      else if (val[6])  clz16 = 4'd9;
      else if (val[5])  clz16 = 4'd10;
      else if (val[4])  clz16 = 4'd11;
      else if (val[3])  clz16 = 4'd12;
      else if (val[2])  clz16 = 4'd13;
      else if (val[1])  clz16 = 4'd14;
      else              clz16 = 4'd15;
    end
  endfunction

  reg         [3:0] clz_s8;
  reg        [15:0] mag_s8;
  reg               exceeds_s8;

  // S9: barrel left shift -> ROM address
  reg         [7:0] rom_addr_s9;
  wire       [15:0] norm_m_w = mag_s8 << clz_s8;

  // S10: synchronous ROM lookup + dedicated DSP1 input registers (AREG/BREG)
  reg        [14:0] rom_val_s10;
  reg        [14:0] thresh_s10;
  reg signed [15:0] eff_i_s10, eff_q_s10;
  reg        [14:0] env_s10;

  // S11: DSP1 multiplier output (MREG)
  reg        [29:0] cfr_m_s11;
  reg signed [31:0] env_mi_s11, env_mq_s11;

  // S12: DSP1 post-adder output (PREG)
  reg        [29:0] cfr_p_s12;
  reg signed [31:0] env_pi_s12, env_pq_s12;

  // S13: barrel right shift + >=16384 overflow detect + sat16 envelope
  reg        [14:0] cfr_sh_lo_s13;
  reg               cfr_sh_ovf_s13;
  reg signed [15:0] env_i_s13, env_q_s13;

  // S14: 1-LUT clamp mux -> dedicated DSP2 input registers (AREG/BREG)
  reg        [14:0] cfr_gain_s14;
  reg signed [15:0] env_i_s14, env_q_s14;

  // S15: DSP2 multiplier output (MREG)
  reg signed [31:0] fin_mi_s15, fin_mq_s15;

  // S16: DSP2 post-adder output (PREG)
  reg signed [31:0] fin_pi_s16, fin_pq_s16;

  // Stage-aligned feed-forward delay lines (reset-free for SRL16E packing)
  reg signed [15:0] raw_i_p    [3:16];
  reg signed [15:0] raw_q_p    [3:16];
  reg signed [15:0] rect_i_p   [3:9];
  reg signed [15:0] rect_q_p   [3:9];
  reg               rect_hit_p [3:16];
  reg        [15:0] mag_i_p    [4:16];
  reg        [15:0] mag_q_p    [4:16];
  reg        [14:0] env_p      [3:9];
  reg         [3:0] clz_p      [9:12];
  reg               exceeds_p  [9:16];
  reg signed [15:0] eff_i_p    [11:12];
  reg signed [15:0] eff_q_p    [11:12];
  reg signed [15:0] env_i_p    [15:16];
  reg signed [15:0] env_q_p    [15:16];

  wire       [29:0] cfr_shifted_w = cfr_p_s12 >> (4'd15 - clz_p[12]);

  function signed [15:0] sat16;
    input signed [31:0] val;
    begin
      if (val > 32'sd32767) begin
        sat16 = 16'sd32767;
      end else if (val < -32'sd32768) begin
        sat16 = -16'sd32768;
      end else begin
        sat16 = val[15:0];
      end
    end
  endfunction

  // Reset-free datapath pipeline & DSP48E1 stages (valid gates prevent X propagation)
  always @(posedge clk) begin
    // S1
    if (v_in) begin
      s1_i <= in_i;
      s1_q <= in_q;
    end

    // S2
    if (v1) begin
      s2_i        <= s1_i;
      s2_q        <= s1_q;
      abs_i_s2    <= abs_i_w[15:0];
      abs_q_s2    <= abs_q_w[15:0];
      rect_i_s2   <= s1_i_hi_w ? lim_pos_r : (s1_i_lo_w ? lim_neg_r : s1_i);
      rect_q_s2   <= s1_q_hi_w ? lim_pos_r : (s1_q_lo_w ? lim_neg_r : s1_q);
      rect_hit_s2 <= s1_i_hi_w | s1_i_lo_w | s1_q_hi_w | s1_q_lo_w;
    end

    // S3
    if (v2) begin
      ge_s3         <= (abs_i_s2 >= abs_q_s2);
      mx_s3         <= (abs_i_s2 >= abs_q_s2) ? abs_i_s2 : abs_q_s2;
      mn_s3         <= (abs_i_s2 >= abs_q_s2) ? abs_q_s2 : abs_i_s2;
      a316_i_s3     <= {1'b0, abs_i_s2[15:3]} + {2'b00, abs_i_s2[15:4]};
      a316_q_s3     <= {1'b0, abs_q_s2[15:3]} + {2'b00, abs_q_s2[15:4]};
      raw_i_p[3]    <= s2_i;
      raw_q_p[3]    <= s2_q;
      rect_i_p[3]   <= rect_i_s2;
      rect_q_p[3]   <= rect_q_s2;
      rect_hit_p[3] <= rect_hit_s2;
      mag_i_p[4]    <= (abs_i_s2 > 16'd32767) ? 16'h7FFF : abs_i_s2;
      mag_q_p[4]    <= (abs_q_s2 > 16'd32767) ? 16'h7FFF : abs_q_s2;
    end

    // S4
    if (v3) begin
      l1_a_s4       <= {1'b0, mx_s3} - {8'd0, mx_s3[15:7]};
      l1_b_s4       <= {4'd0, mn_s3[15:3]};
      l2_a_s4       <= {1'b0, mx_s3} - {5'd0, mx_s3[15:4]};
      l2_b_s4       <= {3'd0, mn_s3[15:2]} + {4'd0, mn_s3[15:3]};
      l3_a_s4       <= {1'b0, mx_s3} - {3'd0, a316_mx_w};
      l3_b_s4       <= {2'd0, mn_s3[15:1]} + {4'd0, mn_s3[15:3]};
      mx_s4         <= mx_s3;
      raw_i_p[4]    <= raw_i_p[3];
      raw_q_p[4]    <= raw_q_p[3];
      rect_i_p[4]   <= rect_i_p[3];
      rect_q_p[4]   <= rect_q_p[3];
      rect_hit_p[4] <= rect_hit_p[3];
    end

    // S5
    if (v4) begin
      l1_s5         <= l1_a_s4 + l1_b_s4;
      l2_s5         <= l2_a_s4 + l2_b_s4;
      l3_s5         <= l3_a_s4 + l3_b_s4;
      mx_s5         <= mx_s4;
      raw_i_p[5]    <= raw_i_p[4];
      raw_q_p[5]    <= raw_q_p[4];
      rect_i_p[5]   <= rect_i_p[4];
      rect_q_p[5]   <= rect_q_p[4];
      rect_hit_p[5] <= rect_hit_p[4];
      mag_i_p[5]    <= mag_i_p[4];
      mag_q_p[5]    <= mag_q_p[4];
    end

    // S6
    if (v5) begin
      m12_s6        <= (l1_s5 >= l2_s5) ? l1_s5 : l2_s5;
      m3m_s6        <= (l3_s5 >= {1'b0, mx_s5}) ? l3_s5 : {1'b0, mx_s5};
      raw_i_p[6]    <= raw_i_p[5];
      raw_q_p[6]    <= raw_q_p[5];
      rect_i_p[6]   <= rect_i_p[5];
      rect_q_p[6]   <= rect_q_p[5];
      rect_hit_p[6] <= rect_hit_p[5];
      mag_i_p[6]    <= mag_i_p[5];
      mag_q_p[6]    <= mag_q_p[5];
    end

    // S7
    if (v6) begin
      mag_s7        <= mag_max_w[16] ? 16'hFFFF : mag_max_w[15:0];
      raw_i_p[7]    <= raw_i_p[6];
      raw_q_p[7]    <= raw_q_p[6];
      rect_i_p[7]   <= rect_i_p[6];
      rect_q_p[7]   <= rect_q_p[6];
      rect_hit_p[7] <= rect_hit_p[6];
      mag_i_p[7]    <= mag_i_p[6];
      mag_q_p[7]    <= mag_q_p[6];
    end

    // S8
    if (v7) begin
      clz_s8        <= clz16(mag_s7);
      mag_s8        <= mag_s7;
      exceeds_s8    <= (mag_s7 > {1'b0, clip_thresh_r}) && (mag_s7 != 16'd0);
      raw_i_p[8]    <= raw_i_p[7];
      raw_q_p[8]    <= raw_q_p[7];
      rect_i_p[8]   <= rect_i_p[7];
      rect_q_p[8]   <= rect_q_p[7];
      rect_hit_p[8] <= rect_hit_p[7];
      mag_i_p[8]    <= mag_i_p[7];
      mag_q_p[8]    <= mag_q_p[7];
    end

    // S9
    if (v8) begin
      rom_addr_s9   <= norm_m_w[14:7];
      clz_p[9]      <= clz_s8;
      exceeds_p[9]  <= exceeds_s8;
      raw_i_p[9]    <= raw_i_p[8];
      raw_q_p[9]    <= raw_q_p[8];
      rect_i_p[9]   <= rect_i_p[8];
      rect_q_p[9]   <= rect_q_p[8];
      rect_hit_p[9] <= rect_hit_p[8];
      mag_i_p[9]    <= mag_i_p[8];
      mag_q_p[9]    <= mag_q_p[8];
    end

    // S10: sync ROM read + dedicated DSP1 AREG/BREG inputs
    if (v9) begin
      rom_val_s10    <= recip_rom[rom_addr_s9];
      thresh_s10     <= clip_thresh_r;
      eff_i_s10      <= (!cfr_mode_r && clip_en_r) ? rect_i_p[9] : raw_i_p[9];
      eff_q_s10      <= (!cfr_mode_r && clip_en_r) ? rect_q_p[9] : raw_q_p[9];
      env_s10        <= env_p[9];
      clz_p[10]      <= clz_p[9];
      exceeds_p[10]  <= exceeds_p[9];
      raw_i_p[10]    <= raw_i_p[9];
      raw_q_p[10]    <= raw_q_p[9];
      rect_hit_p[10] <= rect_hit_p[9];
      mag_i_p[10]    <= mag_i_p[9];
      mag_q_p[10]    <= mag_q_p[9];
    end

    // S11: DSP1 MREG
    if (v10) begin
      cfr_m_s11      <= thresh_s10 * rom_val_s10;
      env_mi_s11     <= eff_i_s10 * $signed({1'b0, env_s10});
      env_mq_s11     <= eff_q_s10 * $signed({1'b0, env_s10});
      eff_i_p[11]    <= eff_i_s10;
      eff_q_p[11]    <= eff_q_s10;
      clz_p[11]      <= clz_p[10];
      exceeds_p[11]  <= exceeds_p[10];
      raw_i_p[11]    <= raw_i_p[10];
      raw_q_p[11]    <= raw_q_p[10];
      rect_hit_p[11] <= rect_hit_p[10];
      mag_i_p[11]    <= mag_i_p[10];
      mag_q_p[11]    <= mag_q_p[10];
    end

    // S12: DSP1 PREG
    if (v11) begin
      cfr_p_s12      <= cfr_m_s11;
      env_pi_s12     <= env_mi_s11 + 32'sd8192;
      env_pq_s12     <= env_mq_s11 + 32'sd8192;
      eff_i_p[12]    <= eff_i_p[11];
      eff_q_p[12]    <= eff_q_p[11];
      clz_p[12]      <= clz_p[11];
      exceeds_p[12]  <= exceeds_p[11];
      raw_i_p[12]    <= raw_i_p[11];
      raw_q_p[12]    <= raw_q_p[11];
      rect_hit_p[12] <= rect_hit_p[11];
      mag_i_p[12]    <= mag_i_p[11];
      mag_q_p[12]    <= mag_q_p[11];
    end

    // S13: pure barrel right-shift + >=16384 overflow detect + sat16 envelope
    if (v12) begin
      cfr_sh_lo_s13  <= cfr_shifted_w[14:0];
      cfr_sh_ovf_s13 <= |cfr_shifted_w[29:14];
      env_i_s13      <= gate_en_r ? sat16(env_pi_s12 >>> 14) : eff_i_p[12];
      env_q_s13      <= gate_en_r ? sat16(env_pq_s12 >>> 14) : eff_q_p[12];
      exceeds_p[13]  <= exceeds_p[12];
      raw_i_p[13]    <= raw_i_p[12];
      raw_q_p[13]    <= raw_q_p[12];
      rect_hit_p[13] <= rect_hit_p[12];
      mag_i_p[13]    <= mag_i_p[12];
      mag_q_p[13]    <= mag_q_p[12];
    end

    // S14: 1-LUT clamp mux -> dedicated DSP2 AREG/BREG inputs
    if (v13) begin
      cfr_gain_s14   <= (clip_en_r && cfr_mode_r && exceeds_p[13] && !cfr_sh_ovf_s13) ?
                        cfr_sh_lo_s13 : 15'd16384;
      env_i_s14      <= env_i_s13;
      env_q_s14      <= env_q_s13;
      exceeds_p[14]  <= exceeds_p[13];
      raw_i_p[14]    <= raw_i_p[13];
      raw_q_p[14]    <= raw_q_p[13];
      rect_hit_p[14] <= rect_hit_p[13];
      mag_i_p[14]    <= mag_i_p[13];
      mag_q_p[14]    <= mag_q_p[13];
    end

    // S15: DSP2 MREG
    if (v14) begin
      fin_mi_s15     <= env_i_s14 * $signed({1'b0, cfr_gain_s14});
      fin_mq_s15     <= env_q_s14 * $signed({1'b0, cfr_gain_s14});
      env_i_p[15]    <= env_i_s14;
      env_q_p[15]    <= env_q_s14;
      exceeds_p[15]  <= exceeds_p[14];
      raw_i_p[15]    <= raw_i_p[14];
      raw_q_p[15]    <= raw_q_p[14];
      rect_hit_p[15] <= rect_hit_p[14];
      mag_i_p[15]    <= mag_i_p[14];
      mag_q_p[15]    <= mag_q_p[14];
    end

    // S16: DSP2 PREG
    if (v15) begin
      fin_pi_s16     <= fin_mi_s15 + 32'sd8192;
      fin_pq_s16     <= fin_mq_s15 + 32'sd8192;
      env_i_p[16]    <= env_i_p[15];
      env_q_p[16]    <= env_q_p[15];
      exceeds_p[16]  <= exceeds_p[15];
      raw_i_p[16]    <= raw_i_p[15];
      raw_q_p[16]    <= raw_q_p[15];
      rect_hit_p[16] <= rect_hit_p[15];
      mag_i_p[16]    <= mag_i_p[15];
      mag_q_p[16]    <= mag_q_p[15];
    end
  end

  // Control, envelope state, and resettable output registers
  always @(posedge clk) begin
    if (rst) begin
      tx_bypass_r    <= 1'b1;
      clip_en_r      <= 1'b0;
      cfr_mode_r     <= 1'b0;
      gate_en_r      <= 1'b0;
      burst_mute_r   <= 1'b0;
      clip_thresh_r  <= 15'h7FF0;
      step_clamped_r <= 15'd256;
      lim_pos_r      <= 16'sh7FF0;
      lim_neg_r      <= -16'sh7FF0;

      env_q14        <= 15'd16384;
      s1_env         <= 15'd16384;
      s2_env         <= 15'd16384;
      env_p[3]       <= 15'd16384;
      env_p[4]       <= 15'd16384;
      env_p[5]       <= 15'd16384;
      env_p[6]       <= 15'd16384;
      env_p[7]       <= 15'd16384;
      env_p[8]       <= 15'd16384;
      env_p[9]       <= 15'd16384;

      v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0;
      v6 <= 1'b0; v7 <= 1'b0; v8 <= 1'b0; v9 <= 1'b0; v10 <= 1'b0;
      v11 <= 1'b0; v12 <= 1'b0; v13 <= 1'b0; v14 <= 1'b0; v15 <= 1'b0;
      v16 <= 1'b0;

      out_valid      <= 1'b0;
      out_i          <= 16'sd0;
      out_q          <= 16'sd0;
      out_mag_i      <= 16'd0;
      out_mag_q      <= 16'd0;
      clip_hit_out   <= 1'b0;
    end else begin
      tx_bypass_r    <= tx_bypass;
      clip_en_r      <= clip_en;
      cfr_mode_r     <= cfr_mode;
      gate_en_r      <= gate_en;
      burst_mute_r   <= burst_mute;
      clip_thresh_r  <= clip_thresh[14:0];
      step_clamped_r <= step_clamped_w;
      lim_pos_r      <= $signed({1'b0, clip_thresh[14:0]});
      lim_neg_r      <= -$signed({1'b0, clip_thresh[14:0]});

      v1  <= v_in;
      v2  <= v1;
      v3  <= v2;
      v4  <= v3;
      v5  <= v4;
      v6  <= v5;
      v7  <= v6;
      v8  <= v7;
      v9  <= v8;
      v10 <= v9;
      v11 <= v10;
      v12 <= v11;
      v13 <= v12;
      v14 <= v13;
      v15 <= v14;
      v16 <= v15;

      if (v_in) begin
        env_q14 <= env_next_w;
        s1_env  <= env_next_w;
      end else if (!gate_en_r) begin
        env_q14 <= 15'd16384;
      end

      if (v1) s2_env   <= s1_env;
      if (v2) env_p[3] <= s2_env;
      if (v3) env_p[4] <= env_p[3];
      if (v4) env_p[5] <= env_p[4];
      if (v5) env_p[6] <= env_p[5];
      if (v6) env_p[7] <= env_p[6];
      if (v7) env_p[8] <= env_p[7];
      if (v8) env_p[9] <= env_p[8];

      // S17: final mux & registered output
      out_valid <= v16;
      if (v16) begin
        if (tx_bypass_r) begin
          out_i        <= raw_i_p[16];
          out_q        <= raw_q_p[16];
          clip_hit_out <= 1'b0;
        end else if (!cfr_mode_r && !gate_en_r) begin
          out_i        <= env_i_p[16];
          out_q        <= env_q_p[16];
          clip_hit_out <= clip_en_r & rect_hit_p[16];
        end else begin
          out_i        <= sat16(fin_pi_s16 >>> 14);
          out_q        <= sat16(fin_pq_s16 >>> 14);
          clip_hit_out <= clip_en_r & (cfr_mode_r ? exceeds_p[16] : rect_hit_p[16]);
        end
        out_mag_i <= mag_i_p[16];
        out_mag_q <= mag_q_p[16];
      end else begin
        clip_hit_out <= 1'b0;
      end
    end
  end

endmodule
