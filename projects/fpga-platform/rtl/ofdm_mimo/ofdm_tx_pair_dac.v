`timescale 1ns/1ps
// Paired DAC playback for ofdm_tx_alamouti. Both resets must be asserted
// together and released synchronously in their respective domains.
// Hold the l_clk-domain gains (0..1024, unity=1024) and CFR settings
// constant until done. The producer only launches one packet at a time.
module ofdm_tx_pair_dac (
  input wire clk, rst,
  input wire push,
  input wire [48:0] pair_word,
  output wire full,
  input wire l_clk, l_rst, sample_tick,
  input wire [10:0] gain0_q10, gain1_q10,
  input wire clip_en,
  input wire [15:0] clip_thresh,
  output wire valid,
  output wire [63:0] dac_iq, // I0 Q0 I1 Q1 in DAC format, MSB first
  output wire [1:0] clip_hit,
  output reg done_toggle,
  output reg underrun
);
  // All legal packets contain at least 656 pairs. Wait for 256 before
  // releasing the first pair to cover SIGNAL and encoder startup latency.
  reg [8:0] filled;
  reg start_toggle;
  always @(posedge clk) begin
    if (rst) begin
      start_toggle <= 0;
      filled <= 0;
    end else if (push && !full) begin
      if (filled == 255) start_toggle <= ~start_toggle;
      if (pair_word[48]) filled <= 0;
      else if (!filled[8]) filled <= filled + 1'b1;
    end
  end

  (* ASYNC_REG = "TRUE" *) reg [1:0] start_sync;
  reg seen, playing;
  wire empty, rd_valid;
  wire [48:0] rd;
  wire pop = playing && sample_tick && !empty;
  ofdm_async_fifo #(.ADDR_W(10),.DATA_W(49)) fifo (
    .wr_clk(clk), .wr_rst(rst), .wr_en(push), .wr_data(pair_word), .wr_full(full),
    .rd_clk(l_clk), .rd_rst(l_rst), .rd_en(pop), .rd_data(rd),
    .rd_valid(rd_valid), .rd_empty(empty)
  );

  // Pipeline one l_clk stage between the BRAM-backed async FIFO and DSP48E1
  // multipliers to meet 250 MHz rx_clk setup timing.
  reg [47:0] rd_d1;
  reg rd_valid_d1;
  reg [18:0] last_pipe;
  reg scaled_valid;
  always @(posedge l_clk) begin
    if (l_rst) begin
      start_sync <= 0;
      seen <= 0;
      playing <= 0;
      underrun <= 0;
      rd_d1 <= 0;
      rd_valid_d1 <= 0;
      last_pipe <= 0;
      done_toggle <= 0;
      scaled_valid <= 0;
    end else begin
      start_sync <= {start_sync[0], start_toggle};
      if (start_sync[1] != seen) begin
        seen <= start_sync[1];
        playing <= 1;
      end
      if (rd_valid && rd[48]) playing <= 0;
      else if (playing && sample_tick && empty) underrun <= 1;
      rd_d1 <= rd[47:0];
      rd_valid_d1 <= rd_valid;
      scaled_valid <= rd_valid_d1;
      last_pipe <= {last_pipe[17:0], rd_valid && rd[48]};
      if (last_pipe[18]) done_toggle <= ~done_toggle;
    end
  end

  wire [1:0] branch_valid;
  assign valid = &branch_valid;
  genvar k;
  generate for (k=0;k<2;k=k+1) begin : branch
    wire [10:0] requested = k==0 ? gain0_q10 : gain1_q10;
    wire signed [11:0] gain = requested[10] ? 12'sd1024 : $signed({1'b0,requested});
    reg signed [23:0] prod_i, prod_q;
    always @(posedge l_clk) begin
      prod_i <= $signed(rd_d1[47-k*24 -: 12]) * gain;
      prod_q <= $signed(rd_d1[35-k*24 -: 12]) * gain;
    end
    // Q10 multiplier to left-aligned DAC data (four fractional bits).
    wire [15:0] out_i, out_q;
    dfe_tx_cfr_ramp cfr (
      .clk(l_clk), .rst(l_rst), .tx_bypass(!clip_en), .clip_en(clip_en),
      .cfr_mode(1'b1), .gate_en(1'b0), .burst_mute(1'b0),
      .clip_thresh(clip_thresh), .ramp_step(16'd0),
      .valid_i(scaled_valid), .valid_q(scaled_valid),
      .in_i(prod_i[21:6]), .in_q(prod_q[21:6]),
      .out_valid(branch_valid[k]), .out_i(out_i), .out_q(out_q),
      .out_mag_i(), .out_mag_q(), .clip_hit_out(clip_hit[k])
    );
    assign dac_iq[63-k*32 -: 32] = valid ? {out_i,out_q} : 32'd0;
  end endgenerate
endmodule
