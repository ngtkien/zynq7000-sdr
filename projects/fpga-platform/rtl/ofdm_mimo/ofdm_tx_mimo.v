`timescale 1ns/1ps
// Standalone TX datapath. Mailbox and packet control are in clk.
// The sample tick, gain trims, clipping controls and DAC outputs use l_clk.
// Apply simultaneous resets with synchronous release in each domain.
module ofdm_tx_mimo (
  input wire clk, rst, clear_cnt_pulse,
  input wire [3:0] bram_we,
  input wire [8:0] bram_waddr,
  input wire [31:0] bram_wdata,
  input wire tx_start_pulse,
  input wire [3:0] tx_rate_code,
  input wire [6:0] tx_scram_seed,
  input wire [11:0] tx_gain_q10, tx_psdu_len,
  output wire tx_busy,
  output wire [15:0] tx_pkt_done_cnt,
  input wire l_clk, l_rst, sample_tick,
  input wire [11:0] gap_samples,
  input wire [10:0] gain0_q10, gain1_q10,
  input wire clip_en,
  input wire [15:0] clip_thresh,
  output wire valid,
  output wire [63:0] dac_iq,
  output wire [1:0] clip_hit,
  output wire underrun
);
  wire push, full, done;
  reg done_ack;
  reg [11:0] gap_count;
  always @(posedge l_clk) begin
    if (l_rst) begin
      done_ack <= 0;
      gap_count <= 0;
    end else if (done == done_ack) begin
      gap_count <= gap_samples;
    end else if (gap_count == 0) begin
      done_ack <= done;
    end else if (sample_tick) begin
      gap_count <= gap_count - 1'b1;
    end
  end
  wire [48:0] word;
  ofdm_tx_alamouti tx (
    .clk(clk), .rst(rst), .clear_cnt_pulse(clear_cnt_pulse),
    .bram_we(bram_we), .bram_waddr(bram_waddr), .bram_wdata(bram_wdata),
    .tx_start_pulse(tx_start_pulse), .tx_rate_code(tx_rate_code),
    .tx_scram_seed(tx_scram_seed), .tx_gain_q10(tx_gain_q10),
    .tx_psdu_len(tx_psdu_len), .tx_done_tog_lclk(done_ack),
    .out_fifo_wr_en(push), .out_fifo_wr_data(word), .out_fifo_wr_full(full),
    .tx_busy(tx_busy), .tx_pkt_done_cnt(tx_pkt_done_cnt)
  );
  ofdm_tx_pair_dac dac (
    .clk(clk), .rst(rst), .push(push), .pair_word(word), .full(full),
    .l_clk(l_clk), .l_rst(l_rst), .sample_tick(sample_tick),
    .gain0_q10(gain0_q10), .gain1_q10(gain1_q10),
    .clip_en(clip_en), .clip_thresh(clip_thresh),
    .valid(valid), .dac_iq(dac_iq), .clip_hit(clip_hit),
    .done_toggle(done), .underrun(underrun)
  );
endmodule
