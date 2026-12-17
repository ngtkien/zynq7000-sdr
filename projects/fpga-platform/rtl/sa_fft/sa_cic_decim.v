`timescale 1ns/1ps
// Hogenauer CIC decimator (N=4, R=4..256, decim_log = log2(R)) for the sa_fft DDC.
// Runs in the l_clk domain. Integrators are 48-bit two's-complement wrap-around;
// the four comb sections use single decimated-rate delay registers (M=1).
// The comb chain is pipelined one 48-bit subtract per clock (the minimum R=4
// gives exactly enough spacing between strobes) plus separate shift and
// saturation stages, so every stage closes at 250 MHz.
module sa_cic_decim #(
  parameter integer R_MAX      = 256,
  parameter integer W_IN       = 16,
  parameter integer W_INT      = 48,
  parameter integer DECIM_BITS = 8
) (
  input  wire                        clk,
  input  wire                        rst,
  input  wire [DECIM_BITS-1:0]       decim_log,
  input  wire                        in_valid,
  input  wire signed [W_IN-1:0]      in_i,
  input  wire signed [W_IN-1:0]      in_q,
  output reg                         out_valid,
  output reg  signed [W_IN-1:0]      out_i,
  output reg  signed [W_IN-1:0]      out_q
);

  wire [7:0]  r_log  = (decim_log > 8'd8) ? 8'd8 : decim_log;
  wire [8:0]  r_cnt  = (9'd1 << r_log);
  wire [31:0] r_max32 = (r_cnt > R_MAX) ? R_MAX : r_cnt;
  wire [8:0]  r_max  = r_max32[8:0];

  // ------------------------------------------------------------------
  // Decimation phase counter (counts valid input samples). The terminal count
  // is registered so the quasi-static decim_log barrel shift is not in the
  // strobe/compare path.
  // ------------------------------------------------------------------
  reg [8:0] ph, r_max_m1_q;
  always @(posedge clk) begin
    if (rst) r_max_m1_q <= 9'd0;
    else     r_max_m1_q <= r_max - 9'd1;
  end
  wire      strobe = in_valid && (ph == r_max_m1_q);

  always @(posedge clk) begin
    if (rst) begin
      ph <= 9'd0;
    end else if (in_valid) begin
      if (strobe) ph <= 9'd0;
      else        ph <= ph + 9'd1;
    end
  end

  // ------------------------------------------------------------------
  // Four integrators per lane at the input rate
  // ------------------------------------------------------------------
  reg signed [W_INT-1:0] i1, i2, i3, i4;
  reg signed [W_INT-1:0] q1, q2, q3, q4;

  always @(posedge clk) begin
    if (rst) begin
      i1 <= {W_INT{1'b0}}; i2 <= {W_INT{1'b0}};
      i3 <= {W_INT{1'b0}}; i4 <= {W_INT{1'b0}};
      q1 <= {W_INT{1'b0}}; q2 <= {W_INT{1'b0}};
      q3 <= {W_INT{1'b0}}; q4 <= {W_INT{1'b0}};
    end else if (in_valid) begin
      i1 <= i1 + in_i;  i2 <= i2 + i1;
      i3 <= i3 + i2;    i4 <= i4 + i3;
      q1 <= q1 + in_q;  q2 <= q2 + q1;
      q3 <= q3 + q2;    q4 <= q4 + q3;
    end
  end

  // ------------------------------------------------------------------
  // Pipelined comb chain (one subtract per stage, 6 cycles total)
  // ------------------------------------------------------------------
  reg signed [W_INT-1:0] d1i, d2i, d3i, d4i;
  reg signed [W_INT-1:0] d1q, d2q, d3q, d4q;

  reg                    v0, v1, v2, v3, v4, v5, v6;
  reg signed [W_INT-1:0] x0i, x0q;
  reg signed [W_INT-1:0] y1i, y1q, y2i, y2q, y3i, y3q;
  reg signed [W_INT-1:0] y4i, y4q;
  reg signed [W_INT-1:0] midi, midq, shi, shq;
  reg [7:0]              shift_r;
  reg [4:0]              shhi5, shhi6;

  wire signed [W_INT-1:0] w1i = x0i - d1i;
  wire signed [W_INT-1:0] w1q = x0q - d1q;
  wire signed [W_INT-1:0] w2i = y1i - d2i;
  wire signed [W_INT-1:0] w2q = y1q - d2q;
  wire signed [W_INT-1:0] w3i = y2i - d3i;
  wire signed [W_INT-1:0] w3q = y2q - d3q;
  wire signed [W_INT-1:0] w4i = y3i - d4i;
  wire signed [W_INT-1:0] w4q = y3q - d4q;

  // Saturate an already-shifted 48-bit value to 16 bits.
  function signed [W_IN-1:0] sat_shifted;
    input signed [W_INT-1:0] v;
    reg fits;
    begin
      fits = (v[W_INT-1:15] == 0) || (v[W_INT-1:15] == {(W_INT-15){1'b1}});
      if (fits) sat_shifted = v[W_IN-1:0];
      else if (v[W_INT-1]) sat_shifted = -16'sd32768;
      else sat_shifted = 16'sd32767;
    end
  endfunction

  always @(posedge clk) begin
    if (rst) begin
      d1i <= 0; d2i <= 0; d3i <= 0; d4i <= 0;
      d1q <= 0; d2q <= 0; d3q <= 0; d4q <= 0;
      v0 <= 0; v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; v5 <= 0; v6 <= 0;
      x0i <= 0; x0q <= 0;
      y1i <= 0; y1q <= 0; y2i <= 0; y2q <= 0; y3i <= 0; y3q <= 0;
      y4i <= 0; y4q <= 0; midi <= 0; midq <= 0; shi <= 0; shq <= 0;
      shift_r <= 0; shhi5 <= 0; shhi6 <= 0;
      out_valid <= 0; out_i <= 0; out_q <= 0;
    end else begin
      out_valid <= 1'b0;

      // t0: capture the final integrator value at the decimation strobe
      v0 <= 1'b0;
      if (strobe) begin
        v0      <= 1'b1;
        x0i     <= i4;
        x0q     <= q4;
        shift_r <= {r_log, 2'b00};
      end

      // t1..t4: one comb subtraction per cycle (M=1 delay registers)
      v1 <= v0;
      if (v0) begin
        y1i <= w1i; y1q <= w1q;
        d1i <= x0i; d1q <= x0q;
      end
      v2 <= v1;
      if (v1) begin
        y2i <= w2i; y2q <= w2q;
        d2i <= y1i; d2q <= y1q;
      end
      v3 <= v2;
      if (v2) begin
        y3i <= w3i; y3q <= w3q;
        d3i <= y2i; d3q <= y2q;
      end
      v4 <= v3;
      if (v3) begin
        y4i <= w4i; y4q <= w4q;
        d4i <= y3i; d4q <= y3q;
      end

      // t5: normalize part 1 (0..7 bits)
      v5 <= v4;
      if (v4) begin
        midi  <= y4i >>> shift_r[2:0];
        midq  <= y4q >>> shift_r[2:0];
        shhi5 <= shift_r[7:3];
      end

      // t6: normalize part 2 (0, 8, 16, 24 or 32 bits)
      v6 <= v5;
      if (v5) begin
        shi   <= midi >>> {shhi5, 3'b000};
        shq   <= midq >>> {shhi5, 3'b000};
        shhi6 <= 5'd0;
      end

      // t7: saturate
      if (v6) begin
        out_i     <= sat_shifted(shi);
        out_q     <= sat_shifted(shq);
        out_valid <= 1'b1;
      end
    end
  end

endmodule
