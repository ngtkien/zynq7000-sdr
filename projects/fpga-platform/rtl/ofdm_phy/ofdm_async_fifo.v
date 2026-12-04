`timescale 1ns/1ps
// Parameterized Dual-Clock Gray-Coded BRAM Asynchronous FIFO (Verilog-2001).
// Features:
//   - Simple dual-port BRAM inference (ram_style = "block")
//   - Registered 1-cycle synchronous read output (rd_valid & rd_data 1 rd_clk after rd_en)
//   - Pre-registered +1 Gray pointers eliminate adder CARRY4s from wr_en/rd_en -> full/empty
//   - Deterministic Gray pointer & ASYNC_REG synchronizer naming for user_slot_cdc.xdc
module ofdm_async_fifo #(
  parameter integer ADDR_W = 10,
  parameter integer DATA_W = 36
) (
  input  wire              wr_clk,
  input  wire              wr_rst,
  input  wire              wr_en,
  input  wire [DATA_W-1:0] wr_data,
  output wire              wr_full,

  input  wire              rd_clk,
  input  wire              rd_rst,
  input  wire              rd_en,
  output reg  [DATA_W-1:0] rd_data,
  output reg               rd_valid,
  output wire              rd_empty
);

  localparam integer DEPTH = (1 << ADDR_W);
  localparam [ADDR_W:0] ONE_PTR = {{ADDR_W{1'b0}}, 1'b1};

  (* ram_style = "block" *) reg [DATA_W-1:0] mem [0:DEPTH-1];

  // Write domain state
  reg [ADDR_W:0] wr_bin_reg;
  reg [ADDR_W:0] wr_bin_p1_reg;
  reg [ADDR_W:0] wr_gray_p1_reg;
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) reg [ADDR_W:0] wr_gray_reg;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] rd_gray_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] rd_gray_sync2_reg;
  reg wr_full_reg;

  // Read domain state
  reg [ADDR_W:0] rd_bin_reg;
  reg [ADDR_W:0] rd_bin_p1_reg;
  reg [ADDR_W:0] rd_gray_p1_reg;
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) reg [ADDR_W:0] rd_gray_reg;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] wr_gray_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] wr_gray_sync2_reg;
  reg rd_empty_reg;

  function [ADDR_W:0] bin2gray;
    input [ADDR_W:0] b;
    begin
      bin2gray = b ^ (b >> 1);
    end
  endfunction

  wire wr_fire = wr_en && !wr_full_reg && !wr_rst;
  wire [ADDR_W:0] wr_bin_p2_w    = wr_bin_p1_reg + ONE_PTR;
  wire [ADDR_W:0] wr_gray_p2_w   = bin2gray(wr_bin_p2_w);
  wire [ADDR_W:0] wr_full_tgt_w  = {~rd_gray_sync2_reg[ADDR_W:ADDR_W-1], rd_gray_sync2_reg[ADDR_W-2:0]};
  wire            wr_eq_cur_w    = (wr_gray_reg == wr_full_tgt_w);
  wire            wr_eq_p1_w     = (wr_gray_p1_reg == wr_full_tgt_w);

  wire rd_fire = rd_en && !rd_empty_reg && !rd_rst;
  wire [ADDR_W:0] rd_bin_p2_w    = rd_bin_p1_reg + ONE_PTR;
  wire [ADDR_W:0] rd_gray_p2_w   = bin2gray(rd_bin_p2_w);
  wire            rd_eq_cur_w    = (rd_gray_reg == wr_gray_sync2_reg);
  wire            rd_eq_p1_w     = (rd_gray_p1_reg == wr_gray_sync2_reg);

  assign wr_full  = wr_full_reg;
  assign rd_empty = rd_empty_reg;

  // Write clock domain
  always @(posedge wr_clk) begin
    if (wr_fire) begin
      mem[wr_bin_reg[ADDR_W-1:0]] <= wr_data;
    end
  end

  always @(posedge wr_clk) begin
    if (wr_rst) begin
      wr_bin_reg        <= {(ADDR_W+1){1'b0}};
      wr_bin_p1_reg     <= ONE_PTR;
      wr_gray_reg       <= {(ADDR_W+1){1'b0}};
      wr_gray_p1_reg    <= ONE_PTR;
      rd_gray_sync1_reg <= {(ADDR_W+1){1'b0}};
      rd_gray_sync2_reg <= {(ADDR_W+1){1'b0}};
      wr_full_reg       <= 1'b0;
    end else begin
      rd_gray_sync1_reg <= rd_gray_reg;
      rd_gray_sync2_reg <= rd_gray_sync1_reg;
      if (wr_fire) begin
        wr_bin_reg     <= wr_bin_p1_reg;
        wr_bin_p1_reg  <= wr_bin_p2_w;
        wr_gray_reg    <= wr_gray_p1_reg;
        wr_gray_p1_reg <= wr_gray_p2_w;
      end
      wr_full_reg <= wr_fire ? wr_eq_p1_w : wr_eq_cur_w;
    end
  end

  // Read clock domain (reset-free rd_data enables clean BRAM output register inference)
  always @(posedge rd_clk) begin
    if (rd_fire) begin
      rd_data <= mem[rd_bin_reg[ADDR_W-1:0]];
    end
  end

  always @(posedge rd_clk) begin
    if (rd_rst) begin
      rd_bin_reg        <= {(ADDR_W+1){1'b0}};
      rd_bin_p1_reg     <= ONE_PTR;
      rd_gray_reg       <= {(ADDR_W+1){1'b0}};
      rd_gray_p1_reg    <= ONE_PTR;
      wr_gray_sync1_reg <= {(ADDR_W+1){1'b0}};
      wr_gray_sync2_reg <= {(ADDR_W+1){1'b0}};
      rd_empty_reg      <= 1'b1;
      rd_valid          <= 1'b0;
    end else begin
      wr_gray_sync1_reg <= wr_gray_reg;
      wr_gray_sync2_reg <= wr_gray_sync1_reg;
      if (rd_fire) begin
        rd_bin_reg     <= rd_bin_p1_reg;
        rd_bin_p1_reg  <= rd_bin_p2_w;
        rd_gray_reg    <= rd_gray_p1_reg;
        rd_gray_p1_reg <= rd_gray_p2_w;
      end
      rd_empty_reg <= rd_fire ? rd_eq_p1_w : rd_eq_cur_w;
      rd_valid     <= rd_fire;
    end
  end

endmodule
