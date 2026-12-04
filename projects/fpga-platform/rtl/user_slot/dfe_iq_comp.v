`timescale 1ns/1ps
// Pipelined 2x2 Q2.14 RX IQ imbalance compensator on l_clk (3-cycle latency).
// Computes:
//   I_out = sat12(round((I_in * gain_i) >> 14))
//   Q_out = sat12(round((I_in * phase_c + Q_in * gain_q) >> 14))
// When en == 0, passes the full 16-bit bypass inputs at identical 3-cycle latency.
module dfe_iq_comp (
  input  wire               clk,
  input  wire               rst,
  input  wire               en,
  input  wire               valid_in,
  input  wire               enable_i_in,
  input  wire               enable_q_in,
  input  wire        [15:0] in_full_i,
  input  wire        [15:0] in_full_q,
  input  wire signed [15:0] gain_i,   // Q2.14 (+16384 = 1.0)
  input  wire signed [15:0] gain_q,   // Q2.14 (+16384 = 1.0)
  input  wire signed [15:0] phase_c,  // Q2.14 (0 = orthogonal)
  output reg                valid_out,
  output reg                enable_i_out,
  output reg                enable_q_out,
  output reg         [15:0] out_full_i,
  output reg         [15:0] out_full_q
);

  // Local config shadow FFs absorb DSP48 BREG packing cleanly inside dfe_iq_comp
  reg signed [15:0] gain_i_r, gain_q_r, phase_c_r;

  // Stage 1: signed 12x16 multiplies with DSP48 internal C-port rounding (+8192)
  reg               v1, en_s1, ei_s1, eq_s1;
  reg        [15:0] byp_i_s1, byp_q_s1;
  reg signed [28:0] sum_i_s1, prod_pi_rnd_s1, prod_qq_s1;

  // Stage 2: 29-bit sums (2-input fabric add for Q)
  reg               v2, en_s2, ei_s2, eq_s2;
  reg        [15:0] byp_i_s2, byp_q_s2;
  reg signed [28:0] sum_i_s2, sum_q_s2;

  wire signed [11:0] in_i12 = in_full_i[11:0];
  wire signed [11:0] in_q12 = in_full_q[11:0];

  wire signed [14:0] shift_i_w = sum_i_s2[28:14];
  wire signed [14:0] shift_q_w = sum_q_s2[28:14];

  function [11:0] sat12;
    input signed [14:0] val;
    begin
      if (!val[14] && (val[13:11] != 3'b000)) begin
        sat12 = 12'sd2047;
      end else if (val[14] && (val[13:11] != 3'b111)) begin
        sat12 = -12'sd2048;
      end else begin
        sat12 = val[11:0];
      end
    end
  endfunction

  wire [11:0] sat_i_w = sat12(shift_i_w);
  wire [11:0] sat_q_w = sat12(shift_q_w);

  // Reset-free DSP48/sum datapath and shadow config FFs enable full DSP48E1 AREG/BREG packing
  always @(posedge clk) begin
    gain_i_r  <= gain_i;
    gain_q_r  <= gain_q;
    phase_c_r <= phase_c;

    if (valid_in) begin
      sum_i_s1       <= in_i12 * gain_i_r + 29'sd8192;
      prod_pi_rnd_s1 <= in_i12 * phase_c_r + 29'sd8192;
      prod_qq_s1     <= in_q12 * gain_q_r;
    end
    if (v1) begin
      sum_i_s2 <= sum_i_s1;
      sum_q_s2 <= prod_pi_rnd_s1 + prod_qq_s1;
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      v1           <= 1'b0;
      en_s1        <= 1'b0;
      ei_s1        <= 1'b0;
      eq_s1        <= 1'b0;
      byp_i_s1     <= 16'd0;
      byp_q_s1     <= 16'd0;

      v2           <= 1'b0;
      en_s2        <= 1'b0;
      ei_s2        <= 1'b0;
      eq_s2        <= 1'b0;
      byp_i_s2     <= 16'd0;
      byp_q_s2     <= 16'd0;

      valid_out    <= 1'b0;
      enable_i_out <= 1'b0;
      enable_q_out <= 1'b0;
      out_full_i   <= 16'd0;
      out_full_q   <= 16'd0;
    end else begin
      // Stage 1
      v1       <= valid_in;
      en_s1    <= en;
      ei_s1    <= enable_i_in;
      eq_s1    <= enable_q_in;
      byp_i_s1 <= in_full_i;
      byp_q_s1 <= in_full_q;

      // Stage 2
      v2       <= v1;
      en_s2    <= en_s1;
      ei_s2    <= ei_s1;
      eq_s2    <= eq_s1;
      byp_i_s2 <= byp_i_s1;
      byp_q_s2 <= byp_q_s1;

      // Stage 3
      valid_out    <= v2;
      enable_i_out <= ei_s2;
      enable_q_out <= eq_s2;
      if (v2) begin
        out_full_i <= en_s2 ? {{4{sat_i_w[11]}}, sat_i_w} : byp_i_s2;
        out_full_q <= en_s2 ? {{4{sat_q_w[11]}}, sat_q_w} : byp_q_s2;
      end
    end
  end

endmodule
