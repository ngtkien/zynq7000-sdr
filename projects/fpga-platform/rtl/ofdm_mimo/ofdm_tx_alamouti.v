`timescale 1ns/1ps
// Single-IFFT Alamouti TX. One FIFO word holds both DAC channels so the
// consumer can stall without introducing differential sample slip.
// The downstream FIFO must absorb burst gaps before starting DAC playback.
// tx_done_tog_lclk changes only after the last pair drains at the DAC.
module ofdm_tx_alamouti (
  input wire clk, rst, clear_cnt_pulse,
  input wire [3:0] bram_we,
  input wire [8:0] bram_waddr,
  input wire [31:0] bram_wdata,
  input wire tx_start_pulse,
  input wire [3:0] tx_rate_code,
  input wire [6:0] tx_scram_seed,
  input wire [11:0] tx_gain_q10, tx_psdu_len,
  input wire tx_done_tog_lclk,
  input wire out_fifo_wr_full,
  output wire out_fifo_wr_en,
  output wire [48:0] out_fifo_wr_data, // last, I0, Q0, I1, Q1 (signed 12 bits)
  output wire tx_busy,
  output wire [15:0] tx_pkt_done_cnt
);
  wire take;
  wire [24:0] sample;
  reg sending;
  ofdm_tx_modulator #(.PAIR_DATA(1)) source (
    .clk(clk), .rst(rst), .clear_cnt_pulse(clear_cnt_pulse),
    .bram_we(bram_we), .bram_waddr(bram_waddr), .bram_wdata(bram_wdata),
    .tx_start_pulse(tx_start_pulse), .tx_rate_code(tx_rate_code),
    .tx_scram_seed(tx_scram_seed), .tx_gain_q10(tx_gain_q10),
    .tx_psdu_len(tx_psdu_len), .tx_done_tog_lclk(tx_done_tog_lclk),
    .out_fifo_wr_en(take), .out_fifo_wr_data(sample), .out_fifo_wr_full(sending),
    .tx_busy(tx_busy), .tx_fifo_afull(), .tx_pkt_done_cnt(tx_pkt_done_cnt)
  );

  localparam PRE=2'd0, SIG=2'd1, DATA=2'd2;
  reg [1:0] field;
  reg [8:0] pos;
  reg last_pair;
  // Reuse both symbol memories for the periodic STF and the first LTS.
  reg [23:0] a [0:63];
  reg [23:0] b [0:63];
  wire pre = field == PRE;
  wire sig = field == SIG;
  wire second = pos >= 80;
  wire [5:0] body = pos[5:0] - (second ? 6'd32 : 6'd16);
  // IFFT(conj(X))[n] = conj(x[-n mod 64]). Recreate each CP using
  // the same circular address as the body, including the n=0 sample.
  wire [5:0] index = second ? -body : body;
  wire [5:0] lts_addr = pos[5:0] - (pos >= 256 ? 6'd16 : 6'd0);
  wire [23:0] x = a[index];
  wire [23:0] y = sig ? x : b[index];
  wire [23:0] lts = b[lts_addr];
  wire [3:0] shifted = pos[3:0] + 4'd4;
  wire end_field = pos == (pre ? 9'd335 : 9'd159);
  reg [23:0] left, right;
  always @* begin
    if (pre && pos < 160) begin
      left = a[pos[3:0]];
      right = a[shifted];
    end else if (pre) begin
      left = lts;
      right = pos < 256 ? lts : {-lts[23:12], -lts[11:0]};
    end else if (!second) begin
      left = x;
      right = y;
    end else begin
      left = {-y[23:12], y[11:0]};
      right = {x[23:12], -x[11:0]};
    end
  end

  reg valid;
  reg [48:0] pair_word;
  assign out_fifo_wr_en = valid && !out_fifo_wr_full && !rst;
  assign out_fifo_wr_data = pair_word;
  wire advance = !valid || !out_fifo_wr_full;
  always @(posedge clk) begin
    if (rst) begin
      field <= PRE;
      pos <= 0;
      sending <= 0;
      last_pair <= 0;
      valid <= 0;
    end else begin
      if (advance) begin
        valid <= sending;
        if (sending)
          pair_word <= {end_field && last_pair, left, right};
      end
      if (take) begin
        if (pre) begin
          if (pos < 16) a[pos[5:0]] <= sample[23:0];
          if (pos >= 192 && pos < 256) b[pos[5:0]] <= sample[23:0];
        end else if (pos >= 16 && pos < 80) begin
          a[body] <= sample[23:0];
        end else if (pos >= 96) begin
          b[body] <= sample[23:0];
        end
        if (pos == (pre ? 9'd319 : sig ? 9'd79 : 9'd159)) begin
          pos <= 0;
          sending <= 1;
          last_pair <= sample[24];
        end else pos <= pos + 1'b1;
      end else if (sending && advance) begin
        if (end_field) begin
          sending <= 0;
          pos <= 0;
          field <= last_pair ? PRE : pre ? SIG : DATA;
        end else pos <= pos + 1'b1;
      end
    end
  end
endmodule
