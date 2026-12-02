`timescale 1ns/1ps
// Pipelined first-order shift-only integer high-pass DC blocker on l_clk.
// Runs comfortably at 250 MHz (4.0 ns period) by splitting 13-bit subtraction,
// MSB-only 2's-complement saturation, 26-bit accumulator add, and barrel shift
// across separate flip-flop stages.
module dfe_dc_blocker #(
  parameter integer WIDTH = 12,
  parameter integer ACC_WIDTH = 26
) (
  input  wire                     clk,
  input  wire                     rst,
  input  wire                     en,
  input  wire                     valid_in,
  input  wire [3:0]               shift_k,
  input  wire signed [WIDTH-1:0]  in_data,
  output reg  signed [WIDTH-1:0]  out_data,
  output reg  signed [WIDTH-1:0]  dc_est
);

  localparam signed [WIDTH-1:0] SAT_MAX_W = (1 <<< (WIDTH - 1)) - 1;  // +2047
  localparam signed [WIDTH-1:0] SAT_MIN_W = -(1 <<< (WIDTH - 1));     // -2048

  reg  signed [WIDTH:0]       diff_raw_d1;
  reg                         sub_vld_d1;
  reg  signed [ACC_WIDTH-1:0] acc_reg;
  reg  signed [WIDTH-1:0]     diff_d2;
  reg                         acc_upd_d2;
  reg                         acc_upd_d3;

  wire [3:0]                  k_clamped;
  wire signed [ACC_WIDTH-1:0] dc_est_shifted;
  wire signed [WIDTH:0]       diff_w;
  reg  signed [WIDTH-1:0]     diff_sat;

  assign k_clamped      = (shift_k < 4'd4) ? 4'd4 : ((shift_k > 4'd14) ? 4'd14 : shift_k);
  assign diff_w         = $signed({in_data[WIDTH-1], in_data}) - $signed({dc_est[WIDTH-1], dc_est});
  assign dc_est_shifted = acc_reg >>> k_clamped;

  // Pure 2's-complement overflow saturation (zero CARRY4 comparators):
  // diff_raw_d1 fits in signed WIDTH bits iff diff_raw_d1[WIDTH] == diff_raw_d1[WIDTH-1].
  always @(*) begin
    if (diff_raw_d1[WIDTH] == 1'b0 && diff_raw_d1[WIDTH-1] == 1'b1) begin
      diff_sat = SAT_MAX_W;
    end else if (diff_raw_d1[WIDTH] == 1'b1 && diff_raw_d1[WIDTH-1] == 1'b0) begin
      diff_sat = SAT_MIN_W;
    end else begin
      diff_sat = diff_raw_d1[WIDTH-1:0];
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      diff_raw_d1 <= {(WIDTH+1){1'b0}};
      sub_vld_d1  <= 1'b0;
      acc_reg     <= {ACC_WIDTH{1'b0}};
      diff_d2     <= {WIDTH{1'b0}};
      acc_upd_d2  <= 1'b0;
      acc_upd_d3  <= 1'b0;
      out_data    <= {WIDTH{1'b0}};
      dc_est      <= {WIDTH{1'b0}};
    end else if (!en) begin
      diff_raw_d1 <= {(WIDTH+1){1'b0}};
      sub_vld_d1  <= 1'b0;
      acc_reg     <= {ACC_WIDTH{1'b0}};
      diff_d2     <= {WIDTH{1'b0}};
      acc_upd_d2  <= 1'b0;
      acc_upd_d3  <= 1'b0;
      dc_est      <= {WIDTH{1'b0}};
      if (valid_in) begin
        out_data <= in_data;
      end
    end else begin
      // Stage 1a: pure 13-bit subtraction
      if (valid_in) begin
        diff_raw_d1 <= diff_w;
        sub_vld_d1  <= 1'b1;
      end else begin
        sub_vld_d1  <= 1'b0;
      end

      // Stage 1b: MSB-only saturation into out_data and accumulator feed
      if (sub_vld_d1) begin
        out_data   <= diff_sat;
        diff_d2    <= diff_sat;
        acc_upd_d2 <= 1'b1;
      end else begin
        acc_upd_d2 <= 1'b0;
      end

      // Stage 2: 26-bit accumulator add (isolated carry chain)
      if (acc_upd_d2) begin
        acc_reg    <= acc_reg + {{(ACC_WIDTH-WIDTH){diff_d2[WIDTH-1]}}, diff_d2};
        acc_upd_d3 <= 1'b1;
      end else begin
        acc_upd_d3 <= 1'b0;
      end

      // Stage 3: variable barrel shift into registered dc_est (zero carry logic)
      if (acc_upd_d3) begin
        dc_est <= dc_est_shifted[WIDTH-1:0];
      end
    end
  end

endmodule
