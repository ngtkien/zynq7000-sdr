`timescale 1ns/1ps
// Pipelined 4-stage power estimator on l_clk (256-sample exponential moving average).
// Reports average instantaneous power E[I^2 + Q^2] in signed 12-bit LSB^2 units
// (~2^23 max, fits cleanly in unsigned 32-bit CSR telemetry registers).
// Input and DSP product stages intentionally omit reset to enable full DSP48E1
// AREG/BREG/MREG packing at 250 MHz.
module dfe_pwr_meter (
  input  wire               clk,
  input  wire               rst,
  input  wire               clear_pulse,
  input  wire               valid_in,
  input  wire signed [11:0] in_i,
  input  wire signed [11:0] in_q,
  output reg         [31:0] pwr_avg
);

  reg               clr_s0;
  reg               v0, v1, v2;
  reg signed [11:0] in_i_s0, in_q_s0;
  reg        [23:0] sq_i_s1, sq_q_s1;
  reg        [24:0] inst_pwr_s2;
  reg        [32:0] acc_reg;

  // Signed 12x12 -> 24-bit positive squares from dedicated input FFs
  wire signed [23:0] mul_i_w = in_i_s0 * in_i_s0;
  wire signed [23:0] mul_q_w = in_q_s0 * in_q_s0;

  // Feed-forward DSP stages omit reset for clean AREG/BREG/MREG packing
  always @(posedge clk) begin
    if (valid_in) begin
      in_i_s0 <= in_i;
      in_q_s0 <= in_q;
    end
    if (v0) begin
      sq_i_s1 <= mul_i_w[23:0];
      sq_q_s1 <= mul_q_w[23:0];
    end
    if (v1) begin
      inst_pwr_s2 <= {1'b0, sq_i_s1} + {1'b0, sq_q_s1};
    end
  end

  // Control valids and slice-FF EWMA accumulator
  always @(posedge clk) begin
    if (rst) begin
      clr_s0  <= 1'b0;
      v0      <= 1'b0;
      v1      <= 1'b0;
      v2      <= 1'b0;
      acc_reg <= 33'd0;
      pwr_avg <= 32'd0;
    end else begin
      clr_s0 <= clear_pulse;
      v0     <= clear_pulse ? 1'b0 : valid_in;
      v1     <= clr_s0      ? 1'b0 : v0;
      v2     <= clr_s0      ? 1'b0 : v1;

      if (clr_s0) begin
        acc_reg <= 33'd0;
        pwr_avg <= 32'd0;
      end else if (v2) begin
        acc_reg <= acc_reg + {8'd0, inst_pwr_s2} - {8'd0, acc_reg[32:8]};
        pwr_avg <= {7'd0, acc_reg[32:8]};
      end
    end
  end

endmodule
