`timescale 1ns/1ps
// Tier-1 verification testbench for Phase C2 user_slot_ofdm_phy (v4.0) +
// standalone ofdm_fft_sdf (TC-OFDM-SIM-01..12).
module tb_user_slot_ofdm_phy;

  reg         s_axi_aclk = 1'b0;
  reg         s_axi_aresetn = 1'b0;
  reg  [11:0] s_axi_awaddr = 12'd0;
  reg         s_axi_awvalid = 1'b0;
  wire        s_axi_awready;
  reg  [31:0] s_axi_wdata = 32'd0;
  reg  [3:0]  s_axi_wstrb = 4'd0;
  reg         s_axi_wvalid = 1'b0;
  wire        s_axi_wready;
  wire [1:0]  s_axi_bresp;
  wire        s_axi_bvalid;
  reg         s_axi_bready = 1'b0;
  reg  [11:0] s_axi_araddr = 12'd0;
  reg         s_axi_arvalid = 1'b0;
  wire        s_axi_arready;
  wire [31:0] s_axi_rdata;
  wire [1:0]  s_axi_rresp;
  wire        s_axi_rvalid;
  reg         s_axi_rready = 1'b0;

  reg         l_clk = 1'b0;
  reg         l_clk_enable = 1'b1;
  reg         l_rst = 1'b1;

  reg         rx_in_valid_i0 = 1'b0;
  reg         rx_in_enable_i0 = 1'b0;
  reg  [15:0] rx_in_data_i0 = 16'd0;
  reg         rx_in_valid_q0 = 1'b0;
  reg         rx_in_enable_q0 = 1'b0;
  reg  [15:0] rx_in_data_q0 = 16'd0;
  wire        rx_out_valid_i0;
  wire        rx_out_enable_i0;
  wire [15:0] rx_out_data_i0;
  wire        rx_out_valid_q0;
  wire        rx_out_enable_q0;
  wire [15:0] rx_out_data_q0;

  reg         tx_valid_i0 = 1'b0;
  reg         tx_enable_i0 = 1'b0;
  reg  [15:0] tx_in_data_i0 = 16'd0;
  reg         tx_valid_q0 = 1'b0;
  reg         tx_enable_q0 = 1'b0;
  reg  [15:0] tx_in_data_q0 = 16'd0;
  wire [15:0] tx_out_data_i0;
  wire [15:0] tx_out_data_q0;

  // Standalone ofdm_fft_sdf DUT signals (TC-OFDM-SIM-07)
  reg                fft_rst = 1'b1;
  reg                fft_sym_start = 1'b0;
  reg                fft_in_valid = 1'b0;
  reg  signed [15:0] fft_in_i = 16'sd0;
  reg  signed [15:0] fft_in_q = 16'sd0;
  wire               fft_out_valid;
  wire               fft_out_sym_first;
  wire        [5:0]  fft_out_bin_idx;
  wire signed [15:0] fft_out_i;
  wire signed [15:0] fft_out_q;

  // 100 MHz AXI clock (10 ns period)
  always #5 s_axi_aclk = ~s_axi_aclk;
  // ~240 MHz l_clk (4.166 ns period -> stride 12 = 20 MSPS)
  always begin
    #2.083;
    if (l_clk_enable) l_clk = ~l_clk;
  end

  user_slot_ofdm_phy dut (
    .s_axi_aclk       (s_axi_aclk),
    .s_axi_aresetn    (s_axi_aresetn),
    .s_axi_awaddr     (s_axi_awaddr),
    .s_axi_awvalid    (s_axi_awvalid),
    .s_axi_awready    (s_axi_awready),
    .s_axi_wdata      (s_axi_wdata),
    .s_axi_wstrb      (s_axi_wstrb),
    .s_axi_wvalid     (s_axi_wvalid),
    .s_axi_wready     (s_axi_wready),
    .s_axi_bresp      (s_axi_bresp),
    .s_axi_bvalid     (s_axi_bvalid),
    .s_axi_bready     (s_axi_bready),
    .s_axi_araddr     (s_axi_araddr),
    .s_axi_arvalid    (s_axi_arvalid),
    .s_axi_arready    (s_axi_arready),
    .s_axi_rdata      (s_axi_rdata),
    .s_axi_rresp      (s_axi_rresp),
    .s_axi_rvalid     (s_axi_rvalid),
    .s_axi_rready     (s_axi_rready),
    .l_clk            (l_clk),
    .l_rst            (l_rst),
    .rx_in_valid_i0   (rx_in_valid_i0),
    .rx_in_enable_i0  (rx_in_enable_i0),
    .rx_in_data_i0    (rx_in_data_i0),
    .rx_in_valid_q0   (rx_in_valid_q0),
    .rx_in_enable_q0  (rx_in_enable_q0),
    .rx_in_data_q0    (rx_in_data_q0),
    .rx_out_valid_i0  (rx_out_valid_i0),
    .rx_out_enable_i0 (rx_out_enable_i0),
    .rx_out_data_i0   (rx_out_data_i0),
    .rx_out_valid_q0  (rx_out_valid_q0),
    .rx_out_enable_q0 (rx_out_enable_q0),
    .rx_out_data_q0   (rx_out_data_q0),
    .tx_valid_i0      (tx_valid_i0),
    .tx_enable_i0     (tx_enable_i0),
    .tx_in_data_i0    (tx_in_data_i0),
    .tx_valid_q0      (tx_valid_q0),
    .tx_enable_q0     (tx_enable_q0),
    .tx_in_data_q0    (tx_in_data_q0),
    .tx_out_data_i0   (tx_out_data_i0),
    .tx_out_data_q0   (tx_out_data_q0)
  );

  // Phase D1/D2 DUT: user_slot_ofdm_trx_siso (VERSION=0x00050002, ENABLE_HW_TX=1)
  reg  [11:0] trx_awaddr = 12'd0;
  reg         trx_awvalid = 1'b0;
  wire        trx_awready;
  reg  [31:0] trx_wdata = 32'd0;
  reg  [3:0]  trx_wstrb = 4'd0;
  reg         trx_wvalid = 1'b0;
  wire        trx_wready;
  wire [1:0]  trx_bresp;
  wire        trx_bvalid;
  reg         trx_bready = 1'b0;
  reg  [11:0] trx_araddr = 12'd0;
  reg         trx_arvalid = 1'b0;
  wire        trx_arready;
  wire [31:0] trx_rdata;
  wire [1:0]  trx_rresp;
  wire        trx_rvalid;
  reg         trx_rready = 1'b0;

  reg         trx_rx_in_valid_i0 = 1'b0;
  reg         trx_rx_in_enable_i0 = 1'b0;
  reg  [15:0] trx_rx_in_data_i0 = 16'd0;
  reg         trx_rx_in_valid_q0 = 1'b0;
  reg         trx_rx_in_enable_q0 = 1'b0;
  reg  [15:0] trx_rx_in_data_q0 = 16'd0;
  wire        trx_rx_out_valid_i0;
  wire        trx_rx_out_enable_i0;
  wire [15:0] trx_rx_out_data_i0;
  wire        trx_rx_out_valid_q0;
  wire        trx_rx_out_enable_q0;
  wire [15:0] trx_rx_out_data_q0;

  reg         trx_tx_valid_i0 = 1'b0;
  reg         trx_tx_enable_i0 = 1'b0;
  reg  [15:0] trx_tx_in_data_i0 = 16'd0;
  reg         trx_tx_valid_q0 = 1'b0;
  reg         trx_tx_enable_q0 = 1'b0;
  reg  [15:0] trx_tx_in_data_q0 = 16'd0;
  wire [15:0] trx_tx_out_data_i0;
  wire [15:0] trx_tx_out_data_q0;

  user_slot_ofdm_trx_siso dut_trx (
    .s_axi_aclk       (s_axi_aclk),
    .s_axi_aresetn    (s_axi_aresetn),
    .s_axi_awaddr     (trx_awaddr),
    .s_axi_awvalid    (trx_awvalid),
    .s_axi_awready    (trx_awready),
    .s_axi_wdata      (trx_wdata),
    .s_axi_wstrb      (trx_wstrb),
    .s_axi_wvalid     (trx_wvalid),
    .s_axi_wready     (trx_wready),
    .s_axi_bresp      (trx_bresp),
    .s_axi_bvalid     (trx_bvalid),
    .s_axi_bready     (trx_bready),
    .s_axi_araddr     (trx_araddr),
    .s_axi_arvalid    (trx_arvalid),
    .s_axi_arready    (trx_arready),
    .s_axi_rdata      (trx_rdata),
    .s_axi_rresp      (trx_rresp),
    .s_axi_rvalid     (trx_rvalid),
    .s_axi_rready     (trx_rready),
    .l_clk            (l_clk),
    .l_rst            (l_rst),
    .rx_in_valid_i0   (trx_rx_in_valid_i0),
    .rx_in_enable_i0  (trx_rx_in_enable_i0),
    .rx_in_data_i0    (trx_rx_in_data_i0),
    .rx_in_valid_q0   (trx_rx_in_valid_q0),
    .rx_in_enable_q0  (trx_rx_in_enable_q0),
    .rx_in_data_q0    (trx_rx_in_data_q0),
    .rx_out_valid_i0  (trx_rx_out_valid_i0),
    .rx_out_enable_i0 (trx_rx_out_enable_i0),
    .rx_out_data_i0   (trx_rx_out_data_i0),
    .rx_out_valid_q0  (trx_rx_out_valid_q0),
    .rx_out_enable_q0 (trx_rx_out_enable_q0),
    .rx_out_data_q0   (trx_rx_out_data_q0),
    .tx_valid_i0      (trx_tx_valid_i0),
    .tx_enable_i0     (trx_tx_enable_i0),
    .tx_in_data_i0    (trx_tx_in_data_i0),
    .tx_valid_q0      (trx_tx_valid_q0),
    .tx_enable_q0     (trx_tx_enable_q0),
    .tx_in_data_q0    (trx_tx_in_data_q0),
    .tx_out_data_i0   (trx_tx_out_data_i0),
    .tx_out_data_q0   (trx_tx_out_data_q0)
  );

  ofdm_fft_sdf #(
    .LOG2_N (6),
    .WIDTH  (16)
  ) u_fft_standalone (
    .clk           (l_clk),
    .rst           (fft_rst),
    .sym_start     (fft_sym_start),
    .in_valid      (fft_in_valid),
    .in_i          (fft_in_i),
    .in_q          (fft_in_q),
    .out_valid     (fft_out_valid),
    .out_sym_first (fft_out_sym_first),
    .out_bin_idx   (fft_out_bin_idx),
    .out_i         (fft_out_i),
    .out_q         (fft_out_q)
  );

  localparam int N_STIM1 = 2048;
  localparam int N_STIM2 = 1536;
  localparam int N_STIM3 = 1024;
  localparam int N_STIM4 = 64;
  localparam int N_STIM5 = 1792;
  localparam int N_STIM6 = 1536;
  localparam int N_STIM7 = 1024;
  localparam int N_STIM8 = 1024;
  localparam int N_STIM9 = 1024;

  localparam int N_PSDU1 = 35;
  localparam int N_PSDU2 = 10;
  localparam int N_PSDU5 = 10;
  localparam int N_PSDU6 = 12;
  localparam int N_PSDU7 = 17;
  localparam int N_PSDU8 = 20;
  localparam int N_PSDU9 = 22;

  reg [31:0] stim1_mem [0:N_STIM1-1];
  reg [31:0] stim2_mem [0:N_STIM2-1];
  reg [31:0] stim3_mem [0:N_STIM3-1];
  reg [31:0] stim4_in_mem  [0:N_STIM4-1];
  reg [31:0] stim4_ref_mem [0:N_STIM4-1];
  reg [31:0] stim5_mem [0:N_STIM5-1];
  reg [31:0] stim6_mem [0:N_STIM6-1];
  reg [31:0] stim7_mem [0:N_STIM7-1];
  reg [31:0] stim8_mem [0:N_STIM8-1];
  reg [31:0] stim9_mem [0:N_STIM9-1];

  reg [31:0] stim1_psdu_mem [0:N_PSDU1-1];
  reg [31:0] stim2_psdu_mem [0:N_PSDU2-1];
  reg [31:0] stim5_psdu_mem [0:N_PSDU5-1];
  reg [31:0] stim6_psdu_mem [0:N_PSDU6-1];
  reg [31:0] stim7_psdu_mem [0:N_PSDU7-1];
  reg [31:0] stim8_psdu_mem [0:N_PSDU8-1];
  reg [31:0] stim9_psdu_mem [0:N_PSDU9-1];

  string tv_dir = "/tmp/ofdm_phy_tv";
  int total_errors = 0;

  task automatic fail_msg(input string msg);
    begin
      $display("FAIL: %s @ %0t", msg, $time);
      total_errors++;
    end
  endtask

  task automatic axi_write(input [11:0] addr, input [31:0] data, input [3:0] strb = 4'hF, output int cycles);
    int c;
    begin
      c = 0;
      @(posedge s_axi_aclk);
      s_axi_awaddr  <= addr;
      s_axi_awvalid <= 1'b1;
      s_axi_wdata   <= data;
      s_axi_wstrb   <= strb;
      s_axi_wvalid  <= 1'b1;
      s_axi_bready  <= 1'b1;
      while (!(s_axi_awready && s_axi_wready) && c < 20) begin
        @(posedge s_axi_aclk);
        c++;
        if (s_axi_awready) s_axi_awvalid <= 1'b0;
        if (s_axi_wready)  s_axi_wvalid  <= 1'b0;
      end
      @(posedge s_axi_aclk);
      s_axi_awvalid <= 1'b0;
      s_axi_wvalid  <= 1'b0;
      while (!s_axi_bvalid && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
      end
      cycles = c;
      if (!s_axi_bvalid || s_axi_bresp !== 2'b00) begin
        fail_msg($sformatf("axi_write timeout/bad bresp addr=0x%03x", addr));
      end
      @(posedge s_axi_aclk);
      s_axi_bready <= 1'b0;
    end
  endtask

  task automatic axi_read(input [11:0] addr, output [31:0] data, output int cycles);
    int c;
    begin
      c = 0;
      @(posedge s_axi_aclk);
      s_axi_araddr  <= addr;
      s_axi_arvalid <= 1'b1;
      s_axi_rready  <= 1'b1;
      while (!s_axi_arready && c < 20) begin
        @(posedge s_axi_aclk);
        c++;
      end
      @(posedge s_axi_aclk);
      s_axi_arvalid <= 1'b0;
      while (!s_axi_rvalid && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
      end
      cycles = c;
      data = s_axi_rdata;
      if (!s_axi_rvalid || s_axi_rresp !== 2'b00 || (^s_axi_rdata === 1'bx)) begin
        fail_msg($sformatf("axi_read error/X addr=0x%03x data=0x%08x", addr, s_axi_rdata));
      end
      @(posedge s_axi_aclk);
      s_axi_rready <= 1'b0;
    end
  endtask

  task automatic wait_cdc();
    begin
      repeat (24) @(posedge s_axi_aclk);
    end
  endtask

  task automatic clear_stats();
    int cyc;
    begin
      axi_write(12'h018, 32'h1, 4'hF, cyc);
      wait_cdc();
    end
  endtask

  // Push one RX IQ sample at stride=12 l_clk cycles (simulating 20 MSPS @ 240 MHz)
  task automatic push_rx_sample(
    input logic signed [15:0] i_s16,
    input logic signed [15:0] q_s16,
    input int fd_dump,
    inout int dump_cnt,
    inout logic [15:0] first_tag_i,
    inout int valid_early_cnt,
    inout int valid_late_cnt,
    input int sample_idx,
    input int early_end_idx,
    input int late_start_idx
  );
    begin
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b1;
      rx_in_enable_i0 <= 1'b1;
      rx_in_data_i0   <= i_s16;
      rx_in_valid_q0  <= 1'b1;
      rx_in_enable_q0 <= 1'b1;
      rx_in_data_q0   <= q_s16;
      if (rx_out_valid_i0) begin
        if (fd_dump != 0) $fwrite(fd_dump, "%04x%04x\n", rx_out_data_i0, rx_out_data_q0);
        if (dump_cnt == 0) first_tag_i = rx_out_data_i0;
        dump_cnt++;
        if (sample_idx < early_end_idx) valid_early_cnt++;
        if (sample_idx >= late_start_idx) valid_late_cnt++;
      end

      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b0;
      rx_in_valid_q0 <= 1'b0;
      if (rx_out_valid_i0) begin
        if (fd_dump != 0) $fwrite(fd_dump, "%04x%04x\n", rx_out_data_i0, rx_out_data_q0);
        if (dump_cnt == 0) first_tag_i = rx_out_data_i0;
        dump_cnt++;
        if (sample_idx < early_end_idx) valid_early_cnt++;
        if (sample_idx >= late_start_idx) valid_late_cnt++;
      end

      repeat (10) begin
        @(posedge l_clk);
        if (rx_out_valid_i0) begin
          if (fd_dump != 0) $fwrite(fd_dump, "%04x%04x\n", rx_out_data_i0, rx_out_data_q0);
          if (dump_cnt == 0) first_tag_i = rx_out_data_i0;
          dump_cnt++;
          if (sample_idx < early_end_idx) valid_early_cnt++;
          if (sample_idx >= late_start_idx) valid_late_cnt++;
        end
      end
    end
  endtask

  task automatic drive_idle_tail(
    input int n_samples,
    input int fd_dump,
    inout int dump_cnt,
    inout logic [15:0] first_tag_i,
    inout int valid_late_cnt,
    input int check_late_after
  );
    int dummy_early;
    logic signed [11:0] ni, nq;
    begin
      dummy_early = 0;
      for (int k = 0; k < n_samples; k++) begin
        ni = $signed(((k * 7) % 9) - 4);
        nq = $signed(((k * 5) % 9) - 4);
        push_rx_sample(
          {{4{ni[11]}}, ni}, {{4{nq[11]}}, nq},
          fd_dump, dump_cnt, first_tag_i,
          dummy_early, valid_late_cnt,
          k, 0, check_late_after
        );
      end
    end
  endtask

  task automatic trx_axi_write(input [11:0] addr, input [31:0] data, input [3:0] strb = 4'hF, output int cycles);
    int c;
    begin
      c = 0;
      @(posedge s_axi_aclk);
      trx_awaddr  <= addr;
      trx_awvalid <= 1'b1;
      trx_wdata   <= data;
      trx_wstrb   <= strb;
      trx_wvalid  <= 1'b1;
      trx_bready  <= 1'b1;
      while (!(trx_awready && trx_wready) && c < 20) begin
        @(posedge s_axi_aclk);
        c++;
        if (trx_awready) trx_awvalid <= 1'b0;
        if (trx_wready)  trx_wvalid  <= 1'b0;
      end
      @(posedge s_axi_aclk);
      trx_awvalid <= 1'b0;
      trx_wvalid  <= 1'b0;
      while (!trx_bvalid && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
      end
      cycles = c;
      if (!trx_bvalid || trx_bresp !== 2'b00) begin
        fail_msg($sformatf("trx_axi_write timeout/bad bresp addr=0x%03x", addr));
      end
      @(posedge s_axi_aclk);
      trx_bready <= 1'b0;
    end
  endtask

  task automatic trx_axi_read(input [11:0] addr, output [31:0] data, output int cycles);
    int c;
    begin
      c = 0;
      @(posedge s_axi_aclk);
      trx_araddr  <= addr;
      trx_arvalid <= 1'b1;
      trx_rready  <= 1'b1;
      while (!trx_arready && c < 20) begin
        @(posedge s_axi_aclk);
        c++;
      end
      @(posedge s_axi_aclk);
      trx_arvalid <= 1'b0;
      while (!trx_rvalid && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
      end
      cycles = c;
      data = trx_rdata;
      if (!trx_rvalid || trx_rresp !== 2'b00 || (^trx_rdata === 1'bx)) begin
        fail_msg($sformatf("trx_axi_read error/X addr=0x%03x data=0x%08x", addr, trx_rdata));
      end
      @(posedge s_axi_aclk);
      trx_rready <= 1'b0;
    end
  endtask

  task automatic trx_clear_stats();
    int cyc;
    begin
      trx_axi_write(12'h018, 32'h1, 4'hF, cyc);
      wait_cdc();
    end
  endtask

  task automatic trx_push_rx_sample(
    input logic signed [15:0] i_s16,
    input logic signed [15:0] q_s16
  );
    begin
      @(posedge l_clk);
      trx_rx_in_valid_i0  <= 1'b1;
      trx_rx_in_enable_i0 <= 1'b1;
      trx_rx_in_data_i0   <= i_s16;
      trx_rx_in_valid_q0  <= 1'b1;
      trx_rx_in_enable_q0 <= 1'b1;
      trx_rx_in_data_q0   <= q_s16;
      @(posedge l_clk);
      trx_rx_in_valid_i0  <= 1'b0;
      trx_rx_in_valid_q0  <= 1'b0;
      repeat (10) @(posedge l_clk);
    end
  endtask

  function automatic [31:0] ieee_crc32_byte(input [31:0] crc_in, input [7:0] dbyte);
    reg [31:0] c;
    integer bi;
    begin
      c = crc_in ^ {24'd0, dbyte};
      for (bi = 0; bi < 8; bi = bi + 1) begin
        if (c[0]) c = {1'b0, c[31:1]} ^ 32'hEDB88320;
        else      c = {1'b0, c[31:1]};
      end
      ieee_crc32_byte = c;
    end
  endfunction

  task automatic run_hw_tx_and_rx_loopback(
    input  [3:0]  rate_code,
    input  int    psdu_len_bytes,
    input  [6:0]  scram_seed,
    input  [11:0] gain_q10,
    input  [11:0] inter_gap,
    input  string dump_fname,
    input  string tag_name
  );
    logic [7:0]  psdu_bytes [0:2043];
    logic [31:0] psdu_words [0:511];
    logic [31:0] crc_val;
    logic [15:0] cap_i [0:65535];
    logic [15:0] cap_q [0:65535];
    int n_words, cap_cnt, cyc, fd_tx, poll_it, timeout_smp;
    logic [31:0] rdata, tx_ctrl_val, wgot;
    logic signed [11:0] s12_i, s12_q;
    logic [15:0] done_before;
    begin
      n_words = (psdu_len_bytes + 3) / 4;
      crc_val = 32'hFFFFFFFF;
      for (int k = 0; k < psdu_len_bytes - 4; k++) begin
        psdu_bytes[k] = (8'h35 + k * 8'd19 + {rate_code, 4'd0}) & 8'hFF;
        crc_val = ieee_crc32_byte(crc_val, psdu_bytes[k]);
      end
      crc_val = ~crc_val;
      psdu_bytes[psdu_len_bytes - 4] = crc_val[7:0];
      psdu_bytes[psdu_len_bytes - 3] = crc_val[15:8];
      psdu_bytes[psdu_len_bytes - 2] = crc_val[23:16];
      psdu_bytes[psdu_len_bytes - 1] = crc_val[31:24];
      for (int w = 0; w < n_words; w++) begin
        logic [7:0] b0, b1, b2, b3;
        b0 = ((w*4 + 0) < psdu_len_bytes) ? psdu_bytes[w*4 + 0] : 8'd0;
        b1 = ((w*4 + 1) < psdu_len_bytes) ? psdu_bytes[w*4 + 1] : 8'd0;
        b2 = ((w*4 + 2) < psdu_len_bytes) ? psdu_bytes[w*4 + 2] : 8'd0;
        b3 = ((w*4 + 3) < psdu_len_bytes) ? psdu_bytes[w*4 + 3] : 8'd0;
        psdu_words[w] = {b3, b2, b1, b0};
        trx_axi_write(12'h800 + (w * 4), psdu_words[w], 4'hF, cyc);
      end

      // Clear RX stats & pop any stale RX packet
      trx_axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      trx_axi_write(12'h050, 32'h00001901, 4'hF, cyc);
      trx_clear_stats();

      trx_axi_read(12'h098, rdata, cyc);
      done_before = rdata[31:16];

      trx_axi_write(12'h094, {4'd0, inter_gap, 4'd0, psdu_len_bytes[11:0]}, 4'hF, cyc);
      tx_ctrl_val = {4'd0, gain_q10, 1'b0, scram_seed, 2'b00, rate_code, 1'b1, 1'b1}; // tx_start=1, tx_phy_en=1
      trx_axi_write(12'h090, tx_ctrl_val, 4'hF, cyc);

      // Immediately verify tx_busy == 1 (0 blind spot) and tx_start reads 0
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata[0] !== 1'b1) fail_msg($sformatf("%s expected tx_busy=1 right after tx_start (0x%08x)", tag_name, rdata));
      trx_axi_read(12'h090, rdata, cyc);
      if (rdata[1] !== 1'b0) fail_msg($sformatf("%s tx_start bit[1] must read 0 (0x%08x)", tag_name, rdata));

      cap_cnt = 0;
      timeout_smp = 0;
      fork
        begin : tx_cap_mon
          while (1) begin
            @(posedge l_clk);
            if (dut_trx.u_core.tx_cfr_valid_w && cap_cnt < 65536) begin
              s12_i = $signed(trx_tx_out_data_i0[15:4]);
              s12_q = $signed(trx_tx_out_data_q0[15:4]);
              cap_i[cap_cnt] = {{4{s12_i[11]}}, s12_i};
              cap_q[cap_cnt] = {{4{s12_q[11]}}, s12_q};
              cap_cnt++;
            end
          end
        end
      join_none

      while (timeout_smp < 64000) begin
        @(posedge l_clk);
        trx_tx_valid_i0  <= 1'b1;
        trx_tx_enable_i0 <= 1'b1;
        trx_tx_valid_q0  <= 1'b1;
        trx_tx_enable_q0 <= 1'b1;
        @(posedge l_clk);
        trx_tx_valid_i0 <= 1'b0;
        trx_tx_valid_q0 <= 1'b0;
        repeat (10) @(posedge l_clk);
        timeout_smp++;
        if ((timeout_smp % 64) == 0) begin
          trx_axi_read(12'h098, rdata, cyc);
          if (rdata[0] == 1'b0) break;
        end
      end
      if (rdata[0] !== 1'b0) begin
        $display("DBG %s: mod_active=%0b drain_pend=%0b enc_st=%0d enc_u=%0d txf_st=%0d in_flt=%0d skid=%0d fifo_empty=%0b pref_cnt=%0d gap_act=%0b gap_rem=%0d cap=%0d",
                 tag_name,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.tx_mod_active,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.tx_drain_pending,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.enc_state,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.enc_u_idx,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.txf_state,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.fft_sym_in_flight,
                 dut_trx.u_core.gen_hw_tx.u_tx_modulator.skid_count,
                 dut_trx.u_core.gen_hw_tx.tx_fifo_rd_empty_w,
                 dut_trx.u_core.gen_hw_tx.tx_pref_cnt,
                 dut_trx.u_core.gen_hw_tx.lclk_tx_gap_active_r,
                 dut_trx.u_core.gen_hw_tx.lclk_tx_gap_rem_r,
                 cap_cnt);
        fail_msg($sformatf("%s tx_busy did not clear", tag_name));
      end
      if (rdata[31:16] !== (done_before + 16'd1)) begin
        fail_msg($sformatf("%s tx_pkt_done_cnt=%0d expected %0d", tag_name, rdata[31:16], done_before + 1));
      end

      // Flush remaining 17-stage u_tx_cfr pipeline samples
      for (int t = 0; t < 24; t++) begin
        @(posedge l_clk);
        trx_tx_valid_i0 <= 1'b1; trx_tx_valid_q0 <= 1'b1;
        @(posedge l_clk);
        trx_tx_valid_i0 <= 1'b0; trx_tx_valid_q0 <= 1'b0;
        repeat (10) @(posedge l_clk);
      end
      disable tx_cap_mon;
      @(posedge l_clk);
      trx_tx_enable_i0 <= 1'b0; trx_tx_enable_q0 <= 1'b0;

      // Dump TX IQ hex to TV_DIR for external refdec / qam256_research verification
      if (dump_fname != "") begin
        fd_tx = $fopen({tv_dir, "/", dump_fname}, "w");
        if (fd_tx == 0) fail_msg($sformatf("%s failed to open %s", tag_name, dump_fname));
        else begin
          for (int k = 0; k < 64; k++) $fwrite(fd_tx, "00000000\n");
          for (int k = 0; k < cap_cnt; k++) $fwrite(fd_tx, "%04x%04x\n", cap_i[k], cap_q[k]);
          for (int k = 0; k < 64; k++) $fwrite(fd_tx, "00000000\n");
          $fclose(fd_tx);
        end
      end

      // Loop captured TX IQ through dut_trx RX chain
      for (int k = 0; k < 128; k++) trx_push_rx_sample(16'sd0, 16'sd0);
      for (int k = 0; k < cap_cnt; k++) trx_push_rx_sample(cap_i[k], cap_q[k]);
      for (poll_it = 0; poll_it < 24; poll_it++) begin
        for (int k = 0; k < 64; k++) trx_push_rx_sample(16'sd0, 16'sd0);
        trx_axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      trx_axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("%s RX FCS_OK_CNT=%0d expected 1", tag_name, rdata));
      trx_axi_read(12'h07C, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("%s RX FCS_BAD_CNT=%0d expected 0", tag_name, rdata));
      trx_axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[27:24] !== rate_code || rdata[22:20] !== 3'd1 || rdata[11:0] !== psdu_len_bytes[11:0]) begin
        fail_msg($sformatf("%s RX status=0x%08x expected fcs_ok=1 rc=0x%x avail=1 len=%0d", tag_name, rdata, rate_code, psdu_len_bytes));
      end
      for (int w = 0; w < n_words; w++) begin
        trx_axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== psdu_words[w]) begin
          fail_msg($sformatf("%s RX word[%0d]=0x%08x expected 0x%08x", tag_name, w, wgot, psdu_words[w]));
          break;
        end
      end
    end
  endtask

  initial begin
    logic [31:0] rdata;
    int cyc;
    int g_errs;
    int plusarg_ok;
    logic [31:0] prng;
    logic signed [11:0] rx_i12, rx_q12;
    int fd1, fd2;
    int dump_cnt, early_vld, late_vld;
    logic [15:0] first_tag_i;
    real cfo_hz;

    plusarg_ok = $value$plusargs("TV_DIR=%s", tv_dir);
    $readmemh({tv_dir, "/stim1_golden24.mem"}, stim1_mem);
    $readmemh({tv_dir, "/stim2_cfo80k.mem"},   stim2_mem);
    $readmemh({tv_dir, "/stim3_he_rlsig.mem"}, stim3_mem);
    $readmemh({tv_dir, "/stim4_fft_in.mem"},   stim4_in_mem);
    $readmemh({tv_dir, "/stim4_fft_ref.mem"},  stim4_ref_mem);
    $readmemh({tv_dir, "/stim5_6m.mem"},       stim5_mem);
    $readmemh({tv_dir, "/stim6_12m.mem"},      stim6_mem);
    $readmemh({tv_dir, "/stim7_36m.mem"},      stim7_mem);
    $readmemh({tv_dir, "/stim8_48m.mem"},      stim8_mem);
    $readmemh({tv_dir, "/stim9_54m.mem"},      stim9_mem);
    $readmemh({tv_dir, "/stim1_psdu.mem"},     stim1_psdu_mem);
    $readmemh({tv_dir, "/stim2_psdu.mem"},     stim2_psdu_mem);
    $readmemh({tv_dir, "/stim5_6m_psdu.mem"},  stim5_psdu_mem);
    $readmemh({tv_dir, "/stim6_12m_psdu.mem"}, stim6_psdu_mem);
    $readmemh({tv_dir, "/stim7_36m_psdu.mem"}, stim7_psdu_mem);
    $readmemh({tv_dir, "/stim8_48m_psdu.mem"}, stim8_psdu_mem);
    $readmemh({tv_dir, "/stim9_54m_psdu.mem"}, stim9_psdu_mem);

    // Reset sequence
    repeat (10) @(posedge s_axi_aclk);
    s_axi_aresetn <= 1'b1;
    l_rst         <= 1'b0;
    wait_cdc();

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-01: CSR defaults & RO immunity
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg($sformatf("SIM-01 MAGIC_ID=0x%08x", rdata));
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00040202) fail_msg($sformatf("SIM-01 VERSION=0x%08x", rdata));
    axi_read(12'h00C, rdata, cyc);
    if (rdata !== 32'h00000083) fail_msg($sformatf("SIM-01 CTRL=0x%08x", rdata));
    axi_read(12'h050, rdata, cyc);
    if (rdata !== 32'h00000901) fail_msg($sformatf("SIM-01 OFDM_CTRL=0x%08x", rdata));
    axi_read(12'h054, rdata, cyc);
    if (rdata !== 32'h0040100B) fail_msg($sformatf("SIM-01 OFDM_THRESH=0x%08x", rdata));
    axi_read(12'h058, rdata, cyc);
    if (rdata !== 32'h00A00320) fail_msg($sformatf("SIM-01 OFDM_FRAME_CFG=0x%08x", rdata));
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("SIM-01 STATUS l_clk_alive=0 (0x%08x)", rdata));

    // RO immunity across identity + OFDM RO telemetry registers
    axi_write(12'h000, 32'hDEADBEEF, 4'hF, cyc);
    axi_write(12'h004, 32'hCAFEBABE, 4'hF, cyc);
    axi_write(12'h05C, 32'hFFFFFFFF, 4'hF, cyc);
    axi_write(12'h060, 32'h12345678, 4'hF, cyc);
    axi_write(12'h074, 32'hAAAAAAAA, 4'hF, cyc);
    axi_write(12'h078, 32'hBBBBBBBB, 4'hF, cyc);
    axi_write(12'h07C, 32'hCCCCCCCC, 4'hF, cyc);
    axi_write(12'h080, 32'hDDDDDDDD, 4'hF, cyc);
    axi_write(12'h088, 32'hEEEEEEEE, 4'hF, cyc);
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg("SIM-01 MAGIC_ID RO violated");
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00040202) fail_msg("SIM-01 VERSION RO violated");
    axi_read(12'h060, rdata, cyc);
    if (rdata !== 32'h00000000) fail_msg("SIM-01 OFDM_STF_CNT RO violated");
    axi_read(12'h078, rdata, cyc);
    if (rdata !== 32'h00000000) fail_msg("SIM-01 OFDM_FCS_OK_CNT RO violated");
    axi_read(12'h088, rdata, cyc);
    if (rdata !== 32'h00000000) fail_msg("SIM-01 OFDM_SFO_STATUS RO violated");

    // WSTRB check on SCRATCH
    axi_write(12'h008, 32'h12345678, 4'hF, cyc);
    axi_write(12'h008, 32'hAABB0000, 4'b1100, cyc);
    axi_read(12'h008, rdata, cyc);
    if (rdata !== 32'hAABB5678) fail_msg($sformatf("SIM-01 SCRATCH WSTRB=0x%08x", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-01 CSR defaults & RO immunity");

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-02: Bit-exact bypass (512 I/Q samples) + CDC clock-loss immunity
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    prng = 32'hA55A1337;
    for (int k = 0; k < 512; k++) begin
      prng = {prng[30:0], prng[31] ^ prng[21] ^ prng[1] ^ prng[0]};
      rx_i12 = $signed(prng[11:0]);
      rx_q12 = $signed(prng[23:12]);
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b1;
      rx_in_enable_i0 <= 1'b1;
      rx_in_data_i0   <= {{4{rx_i12[11]}}, rx_i12};
      rx_in_valid_q0  <= 1'b1;
      rx_in_enable_q0 <= 1'b1;
      rx_in_data_q0   <= {{4{rx_q12[11]}}, rx_q12};

      tx_valid_i0   <= 1'b1;
      tx_enable_i0  <= 1'b1;
      tx_in_data_i0 <= prng[15:0];
      tx_valid_q0   <= 1'b1;
      tx_enable_q0  <= 1'b1;
      tx_in_data_q0 <= {prng[7:0], prng[31:24]};

      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b0;
      rx_in_valid_q0 <= 1'b0;
      tx_valid_i0    <= 1'b0;
      tx_valid_q0    <= 1'b0;

      repeat (6) @(posedge l_clk); // +7 cycles: RX out
      #0.2;
      if (!rx_out_valid_i0 || !rx_out_valid_q0 ||
          rx_out_data_i0 !== {{4{rx_i12[11]}}, rx_i12} ||
          rx_out_data_q0 !== {{4{rx_q12[11]}}, rx_q12}) begin
        fail_msg($sformatf("SIM-02 RX bypass mismatch sample %0d", k));
      end

      repeat (10) @(posedge l_clk); // +17 cycles: TX out
      #0.2;
      if (tx_out_data_i0 !== prng[15:0] || tx_out_data_q0 !== {prng[7:0], prng[31:24]}) begin
        fail_msg($sformatf("SIM-02 TX bypass mismatch sample %0d", k));
      end
    end
    @(posedge l_clk);
    rx_in_enable_i0 <= 1'b0; rx_in_enable_q0 <= 1'b0;
    tx_enable_i0    <= 1'b0; tx_enable_q0    <= 1'b0;

    // CDC clock-loss stress (l_clk = 0)
    l_clk_enable <= 1'b0;
    repeat (10) @(posedge s_axi_aclk);
    for (int t = 0; t < 8; t++) begin
      axi_write(12'h008, 32'hBEEF0000 + t, 4'hF, cyc);
      if (cyc > 6) fail_msg($sformatf("SIM-02 AXI write stalled cyc=%0d with l_clk=0", cyc));
      axi_read(12'h008, rdata, cyc);
      if (cyc > 6 || rdata !== (32'hBEEF0000 + t)) fail_msg("SIM-02 AXI read failed with l_clk=0");
      axi_read(12'h06C, rdata, cyc);
      if (^rdata === 1'bx) fail_msg("SIM-02 X-prop on OFDM_LAST_CFO with l_clk=0");
    end
    // Watchdog self-clearing check: hold l_clk stopped for 550 s_axi_aclk cycles -> l_clk_alive=0
    repeat (550) @(posedge s_axi_aclk);
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b0) fail_msg($sformatf("SIM-02 sticky l_clk_alive=1 with l_clk stopped (0x%08x)", rdata));
    l_clk_enable <= 1'b1;
    wait_cdc();
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("SIM-02 l_clk_alive failed to recover after l_clk resume (0x%08x)", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-02 Bit-exact bypass + CDC clock-loss immunity");

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-03: Golden 24 Mbps capture passive STF/LTS + packet-gated drop
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    // Part A: passive monitor mode (OFDM_CTRL=0x01)
    axi_write(12'h050, 32'h00000001, 4'hF, cyc);
    clear_stats();
    dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
    for (int k = 0; k < N_STIM1; k++) begin
      push_rx_sample(
        stim1_mem[k][31:16], stim1_mem[k][15:0],
        0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM1
      );
    end
    wait_cdc();
    axi_read(12'h060, rdata, cyc);
    if (rdata < 32'd1) fail_msg($sformatf("SIM-03 passive OFDM_STF_CNT=%0d", rdata));
    axi_read(12'h064, rdata, cyc);
    if (rdata < 32'd1) fail_msg($sformatf("SIM-03 passive OFDM_LTS_CNT=%0d", rdata));

    // Part B: gated DMA mode (OFDM_CTRL=0x07, pre=192, frame=1200 -> 1392 smp)
    axi_write(12'h058, 32'h00C004B0, 4'hF, cyc);
    axi_write(12'h050, 32'h00000007, 4'hF, cyc);
    clear_stats();

    fd1 = $fopen({tv_dir, "/dump_stim1_gated.hex"}, "w");
    if (fd1 == 0) fail_msg("SIM-03 failed to open dump_stim1_gated.hex");
    dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
    for (int k = 0; k < N_STIM1; k++) begin
      push_rx_sample(
        stim1_mem[k][31:16], stim1_mem[k][15:0],
        fd1, dump_cnt, first_tag_i, early_vld, late_vld, k, 200, N_STIM1
      );
    end
    drive_idle_tail(256, fd1, dump_cnt, first_tag_i, late_vld, 128);
    $fclose(fd1);
    wait_cdc();

    if (early_vld != 0) fail_msg($sformatf("SIM-03 pre-noise leaked %0d valid samples", early_vld));
    if (late_vld != 0) fail_msg($sformatf("SIM-03 trailing noise leaked %0d valid samples", late_vld));
    if (dump_cnt != 1392) fail_msg($sformatf("SIM-03 gated dump_cnt=%0d expected 1392", dump_cnt));
    axi_read(12'h070, rdata, cyc);
    if (rdata != 32'd1392) fail_msg($sformatf("SIM-03 OFDM_OUT_SMP_CNT=%0d expected 1392", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-03 Golden STF/LTS + packet-gated noise drop");

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-04 & TC-OFDM-SIM-06 (Part A): +80 kHz CFO capture & count=960
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    axi_write(12'h058, 32'h00A00320, 4'hF, cyc); // Default pre=160, frame=800
    axi_write(12'h050, 32'h00000007, 4'hF, cyc); // mon | gate | cfo_comp
    clear_stats();

    fd2 = $fopen({tv_dir, "/dump_stim2_gated.hex"}, "w");
    if (fd2 == 0) fail_msg("SIM-04 failed to open dump_stim2_gated.hex");
    dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
    for (int k = 0; k < N_STIM2; k++) begin
      push_rx_sample(
        stim2_mem[k][31:16], stim2_mem[k][15:0],
        fd2, dump_cnt, first_tag_i, early_vld, late_vld, k, 100, N_STIM2
      );
    end
    drive_idle_tail(256, fd2, dump_cnt, first_tag_i, late_vld, 128);
    $fclose(fd2);
    wait_cdc();

    axi_read(12'h06C, rdata, cyc); // OFDM_LAST_CFO
    cfo_hz = ($itor($signed(rdata)) / 1048576.0) * 20.0e6;
    $display("INFO: TC-OFDM-SIM-04 OFDM_LAST_CFO=0x%08x (%.1f Hz, expected +80000 +-2000 Hz)", rdata, cfo_hz);
    if (cfo_hz < 78000.0 || cfo_hz > 82000.0) begin
      fail_msg($sformatf("SIM-04 CFO out of range: %.1f Hz", cfo_hz));
    end
    if (dump_cnt != 960) fail_msg($sformatf("SIM-04/06 dump_cnt=%0d expected 960", dump_cnt));
    axi_read(12'h070, rdata, cyc);
    if (rdata != 32'd960) fail_msg($sformatf("SIM-06 OFDM_OUT_SMP_CNT=%0d expected 960", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-04 +80 kHz CFO tracking & gated dump written");

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-05: Wi-Fi 6 RL-SIG lag-80 frame -> he_rlsig_flag & OFDM_HE_CNT
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    axi_write(12'h050, 32'h00000027, 4'hF, cyc); // mon | gate | cfo_comp | he_detect
    clear_stats();

    dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
    for (int k = 0; k < N_STIM3; k++) begin
      push_rx_sample(
        stim3_mem[k][31:16], stim3_mem[k][15:0],
        0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM3
      );
    end
    drive_idle_tail(700, 0, dump_cnt, first_tag_i, late_vld, 700);
    wait_cdc();

    axi_read(12'h05C, rdata, cyc); // OFDM_STATUS[3] = last_he_rlsig_flag, [2] = gate_busy
    if (rdata[3] !== 1'b1) fail_msg($sformatf("SIM-05 OFDM_STATUS[3] he_rlsig_flag=0 (0x%08x)", rdata));
    if (rdata[2] !== 1'b0) fail_msg($sformatf("SIM-05 gate_busy still 1 after tail (0x%08x)", rdata));
    axi_read(12'h068, rdata, cyc); // OFDM_HE_CNT
    if (rdata < 32'd1) fail_msg($sformatf("SIM-05 OFDM_HE_CNT=%0d", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-05 Wi-Fi 6 RL-SIG detection (OFDM_HE_CNT=%0d)", rdata);

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-06 (Part B): Tag mode (OFDM_CTRL[4]=1) prepends 0x07A5
    // -----------------------------------------------------------------------
    g_errs = total_errors;
    axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
    axi_write(12'h050, 32'h00000017, 4'hF, cyc); // mon | gate | cfo_comp | tag_en
    clear_stats();

    dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
    for (int k = 0; k < N_STIM2; k++) begin
      push_rx_sample(
        stim2_mem[k][31:16], stim2_mem[k][15:0],
        0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2
      );
    end
    drive_idle_tail(256, 0, dump_cnt, first_tag_i, late_vld, 256);
    wait_cdc();

    if (first_tag_i !== 16'h07A5) fail_msg($sformatf("SIM-06 tag magic=0x%04x expected 0x07A5", first_tag_i));
    axi_read(12'h070, rdata, cyc);
    if (rdata != 32'd964) fail_msg($sformatf("SIM-06 tagged OFDM_OUT_SMP_CNT=%0d expected 964", rdata));
    if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-06 OFDM_OUT_SMP_CNT=960 & tag magic 0x07A5 (964)");

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-07: Standalone ofdm_fft_sdf 64-pt EVM < -32 dB
    // -----------------------------------------------------------------------
    begin
      int fft_out_cnt;
      real err_p, ref_p, evm_db;
      logic signed [15:0] ref_i [0:63];
      logic signed [15:0] ref_q [0:63];
      logic signed [15:0] got_i [0:63];
      logic signed [15:0] got_q [0:63];
      int first_seen;

      g_errs = total_errors;
      for (int k = 0; k < 64; k++) begin
        ref_i[k] = $signed(stim4_ref_mem[k][31:16]);
        ref_q[k] = $signed(stim4_ref_mem[k][15:0]);
        got_i[k] = 16'sd0;
        got_q[k] = 16'sd0;
      end

      repeat (6) @(posedge l_clk);
      fft_rst <= 1'b0;
      repeat (2) @(posedge l_clk);

      fft_out_cnt = 0;
      first_seen  = 0;
      for (int k = 0; k < 64; k++) begin
        @(posedge l_clk);
        fft_in_valid  <= 1'b1;
        fft_sym_start <= (k == 0);
        fft_in_i      <= $signed(stim4_in_mem[k][31:16]);
        fft_in_q      <= $signed(stim4_in_mem[k][15:0]);
      end
      @(posedge l_clk);
      fft_in_valid  <= 1'b0;
      fft_sym_start <= 1'b0;

      for (int w = 0; w < 600; w++) begin
        @(posedge l_clk);
        if (fft_out_valid) begin
          if (fft_out_cnt == 0 && !fft_out_sym_first) begin
            fail_msg("SIM-07 fft_out_sym_first not asserted on first bin");
          end
          if (fft_out_bin_idx !== fft_out_cnt[5:0]) begin
            fail_msg($sformatf("SIM-07 bin_idx=%0d expected=%0d", fft_out_bin_idx, fft_out_cnt));
          end
          if (fft_out_sym_first) first_seen++;
          got_i[fft_out_bin_idx] = fft_out_i;
          got_q[fft_out_bin_idx] = fft_out_q;
          fft_out_cnt++;
        end
      end

      if (fft_out_cnt != 64 || first_seen != 1) begin
        fail_msg($sformatf("SIM-07 fft_out_cnt=%0d first_seen=%0d", fft_out_cnt, first_seen));
      end else begin
        err_p = 0.0;
        ref_p = 0.0;
        for (int k = 0; k < 64; k++) begin
          real di, dq, ri, rq;
          ri = $itor(ref_i[k]);
          rq = $itor(ref_q[k]);
          di = $itor(got_i[k]) - ri;
          dq = $itor(got_q[k]) - rq;
          err_p += di * di + dq * dq;
          ref_p += ri * ri + rq * rq;
        end
        evm_db = 10.0 * $log10((err_p + 1e-12) / (ref_p + 1e-12));
        $display("INFO: TC-OFDM-SIM-07 ofdm_fft_sdf 64-pt EVM=%.2f dB", evm_db);
        if (evm_db >= -32.0) fail_msg($sformatf("SIM-07 FFT EVM=%.2f dB >= -32.0 dB", evm_db));
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-07 ofdm_fft_sdf 64-pt EVM < -32 dB");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-08: Inherited dfe_rf RX DC blocker + TX Polar CFR
    // -----------------------------------------------------------------------
    begin
      longint sum_out_i, sum_out_q;
      int ac_val;
      real th, mag_out, ph_in, ph_out, ph_err, max_ph_err, max_mag_err;
      logic signed [15:0] tx_s_i, tx_s_q;

      g_errs = total_errors;
      axi_write(12'h050, 32'h00000001, 4'hF, cyc); // gate_en=0 (DFE path active)
      axi_write(12'h010, 32'h00002000, 4'hF, cyc); // TX_CLIP_THRESH = 8192
      axi_write(12'h00C, 32'h0000026C, 4'hF, cyc); // RX_BYPASS=0, TX_BYPASS=0, RX_DC_EN=1, TX_CLIP_EN=1, shift=6, TX_CFR_MODE=1
      clear_stats();

      sum_out_i = 0;
      sum_out_q = 0;
      max_ph_err = 0.0;
      max_mag_err = 0.0;

      for (int k = 0; k < 2048; k++) begin
        ac_val = ((k & 4) != 0) ? 250 : -250;
        rx_i12 = 12'sd500 + ac_val[11:0];
        rx_q12 = -12'sd300 - ac_val[11:0];

        th = 2.0 * 3.141592653589793 * k / 128.0;
        tx_s_i = $rtoi(20000.0 * $cos(th));
        tx_s_q = $rtoi(20000.0 * $sin(th));

        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= {{4{rx_i12[11]}}, rx_i12};
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= {{4{rx_q12[11]}}, rx_q12};
        tx_valid_i0    <= 1'b1; tx_in_data_i0 <= tx_s_i;
        tx_valid_q0    <= 1'b1; tx_in_data_q0 <= tx_s_q;

        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        tx_valid_i0    <= 1'b0; tx_valid_q0    <= 1'b0;

        repeat (6) @(posedge l_clk); // +7: RX out
        #0.2;
        if (k >= 1024) begin
          sum_out_i += $signed(rx_out_data_i0[11:0]);
          sum_out_q += $signed(rx_out_data_q0[11:0]);
        end

        repeat (10) @(posedge l_clk); // +17: TX out
        #0.2;
        if (k >= 1024) begin
          real me;
          mag_out = $sqrt($itor($signed(tx_out_data_i0)) * $itor($signed(tx_out_data_i0)) +
                          $itor($signed(tx_out_data_q0)) * $itor($signed(tx_out_data_q0)));
          ph_in = $atan2($itor(tx_s_q), $itor(tx_s_i));
          ph_out = $atan2($itor($signed(tx_out_data_q0)), $itor($signed(tx_out_data_i0)));
          ph_err = ph_out - ph_in;
          if (ph_err > 3.14159265) ph_err -= 2.0 * 3.14159265;
          if (ph_err < -3.14159265) ph_err += 2.0 * 3.14159265;
          if (ph_err < 0.0) ph_err = -ph_err;
          ph_err = ph_err * 180.0 / 3.14159265;
          if (ph_err > max_ph_err) max_ph_err = ph_err;
          me = (mag_out - 8192.0) / 8192.0;
          if (me < 0.0) me = -me;
          if (me > max_mag_err) max_mag_err = me;
        end
      end

      wait_cdc();
      if ((sum_out_i / 1024) > 5 || (sum_out_i / 1024) < -5 ||
          (sum_out_q / 1024) > 5 || (sum_out_q / 1024) < -5) begin
        fail_msg($sformatf("SIM-08 residual DC meanI=%0d meanQ=%0d", sum_out_i/1024, sum_out_q/1024));
      end
      axi_read(12'h030, rdata, cyc);
      if ($signed(rdata[15:0]) < 490 || $signed(rdata[15:0]) > 510 ||
          $signed(rdata[31:16]) < -310 || $signed(rdata[31:16]) > -290) begin
        fail_msg($sformatf("SIM-08 RX_DC_EST unexpected I=%0d Q=%0d", $signed(rdata[15:0]), $signed(rdata[31:16])));
      end
      if (max_mag_err > 0.04) fail_msg($sformatf("SIM-08 Polar CFR mag err %.2f%% > 4%%", max_mag_err * 100.0));
      if (max_ph_err > 0.20)  fail_msg($sformatf("SIM-08 Polar CFR phase err %.3f deg > 0.2 deg", max_ph_err));
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-08 Inherited dfe_rf DC blocker + TX Polar CFR");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-09: Passive HW decode (golden 24M + +80 kHz CFO) via 0x800 mailbox
    // -----------------------------------------------------------------------
    begin
      int fcs_ok_target;
      int poll_it;
      int nwords;
      logic [31:0] wexp, wgot;

      g_errs = total_errors;
      axi_write(12'h00C, 32'h00000083, 4'hF, cyc); // Bit-exact bypass
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc); // Default pre=160, frame=800
      axi_write(12'h050, 32'h00000101, 4'hF, cyc); // Passive mode: mon_en=1, dec_en=1, gate_en=0
      clear_stats();

      // Feed golden 24 Mbps capture (138 B)
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < N_STIM1; k++) begin
        push_rx_sample(
          stim1_mem[k][31:16], stim1_mem[k][15:0],
          0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM1
        );
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h070, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-09 passive OFDM_OUT_SMP_CNT=%0d expected 0", rdata));

      // Feed +80 kHz CFO 24 Mbps frame (40 B)
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(
          stim2_mem[k][31:16], stim2_mem[k][15:0],
          0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2
        );
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd2) break;
      end

      axi_read(12'h074, rdata, cyc);
      if (rdata !== 32'd2) fail_msg($sformatf("SIM-09 OFDM_LSIG_CNT=%0d expected 2", rdata));
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd2) fail_msg($sformatf("SIM-09 OFDM_FCS_OK_CNT=%0d expected 2", rdata));
      axi_read(12'h07C, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-09 OFDM_FCS_BAD_CNT=%0d expected 0", rdata));

      // Check packet 1 (golden 24M, 138 B, rate_code=0x9) via 0x84 + 0x800..0x888
      axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'h9 || rdata[22:20] !== 3'd2 || rdata[11:0] !== 12'd138) begin
        fail_msg($sformatf("SIM-09 pkt1 status=0x%08x", rdata));
      end
      for (int w = 0; w < N_PSDU1; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        wexp = stim1_psdu_mem[w];
        if (wgot !== wexp) begin
          fail_msg($sformatf("SIM-09 pkt1 word[%0d]=0x%08x expected 0x%08x", w, wgot, wexp));
        end
      end
      axi_write(12'h084, 32'h00000001, 4'hF, cyc); // Pop packet 1

      // Check packet 2 (+80 kHz CFO 24M, 40 B, rate_code=0x9)
      axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'h9 || rdata[22:20] !== 3'd1 || rdata[11:0] !== 12'd40) begin
        fail_msg($sformatf("SIM-09 pkt2 status=0x%08x", rdata));
      end
      for (int w = 0; w < N_PSDU2; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        wexp = stim2_psdu_mem[w];
        if (wgot !== wexp) begin
          fail_msg($sformatf("SIM-09 pkt2 word[%0d]=0x%08x expected 0x%08x", w, wgot, wexp));
        end
      end
      axi_write(12'h084, 32'h00000001, 4'hF, cyc); // Pop packet 2
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd0) fail_msg($sformatf("SIM-09 pkt_avail_cnt=%0d expected 0 after pops", rdata[22:20]));
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-09 Passive HW decode golden 24M + 80kHz CFO via 0x800 mailbox");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-10: Multi-rate HW decode (6, 12, 36, 48, 54 Mbps)
    // -----------------------------------------------------------------------
    begin
      int poll_it;
      logic [31:0] wexp, wgot;
      g_errs = total_errors;
      clear_stats();

      for (int rate_idx = 0; rate_idx < 5; rate_idx++) begin
        int n_smp, exp_len, exp_words;
        logic [3:0] exp_rc;
        logic [31:0] ctrl_val;
        // Mix passive (0x101) and gated (0x107) modes across rates
        ctrl_val = (rate_idx % 2 == 0) ? 32'h00000101 : 32'h00000107;
        axi_write(12'h058, 32'h00A00320, 4'hF, cyc); // pre=160, frame=800 (total 960)
        axi_write(12'h050, ctrl_val, 4'hF, cyc);
        wait_cdc();

        case (rate_idx)
          0: begin n_smp = N_STIM5; exp_rc = 4'hB; exp_len = 37; exp_words = N_PSDU5; end
          1: begin n_smp = N_STIM6; exp_rc = 4'hA; exp_len = 45; exp_words = N_PSDU6; end
          2: begin n_smp = N_STIM7; exp_rc = 4'hD; exp_len = 65; exp_words = N_PSDU7; end
          3: begin n_smp = N_STIM8; exp_rc = 4'h8; exp_len = 77; exp_words = N_PSDU8; end
          default: begin n_smp = N_STIM9; exp_rc = 4'hC; exp_len = 86; exp_words = N_PSDU9; end
        endcase

        dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
        for (int k = 0; k < n_smp; k++) begin
          logic [31:0] smp;
          case (rate_idx)
            0: smp = stim5_mem[k];
            1: smp = stim6_mem[k];
            2: smp = stim7_mem[k];
            3: smp = stim8_mem[k];
            default: smp = stim9_mem[k];
          endcase
          push_rx_sample(smp[31:16], smp[15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, n_smp);
        end
        for (poll_it = 0; poll_it < 16; poll_it++) begin
          logic [31:0] st_rd;
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h078, rdata, cyc);
          axi_read(12'h05C, st_rd, cyc);
          if ((rdata >= (rate_idx + 1)) && !st_rd[2]) break;
        end
        axi_read(12'h078, rdata, cyc);
        if (rdata !== (rate_idx + 1)) begin
          fail_msg($sformatf("SIM-10 rate_idx=%0d FCS_OK_CNT=%0d expected %0d", rate_idx, rdata, rate_idx + 1));
        end
        axi_read(12'h07C, rdata, cyc);
        if (rdata !== 32'd0) fail_msg($sformatf("SIM-10 rate_idx=%0d FCS_BAD_CNT=%0d", rate_idx, rdata));

        axi_read(12'h084, rdata, cyc);
        if (rdata[31] !== 1'b1 || rdata[27:24] !== exp_rc || rdata[11:0] !== exp_len[11:0]) begin
          fail_msg($sformatf("SIM-10 rate_idx=%0d status=0x%08x exp_rc=0x%x exp_len=%0d", rate_idx, rdata, exp_rc, exp_len));
        end
        for (int w = 0; w < exp_words; w++) begin
          axi_read(12'h800 + (w * 4), wgot, cyc);
          case (rate_idx)
            0: wexp = stim5_psdu_mem[w];
            1: wexp = stim6_psdu_mem[w];
            2: wexp = stim7_psdu_mem[w];
            3: wexp = stim8_psdu_mem[w];
            default: wexp = stim9_psdu_mem[w];
          endcase
          if (wgot !== wexp) begin
            fail_msg($sformatf("SIM-10 rate_idx=%0d word[%0d]=0x%08x expected 0x%08x", rate_idx, w, wgot, wexp));
          end
        end
        axi_write(12'h084, 32'h00000001, 4'hF, cyc); // Pop
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-10 Multi-rate HW decode (6/12/36/48/54 Mbps) via 0x800 mailbox");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-11: Streaming modes (strm_mode=10 decoded, 01 X_eq, out_fft_en=1) + STAT_CLEAR
    // -----------------------------------------------------------------------
    begin
      logic [31:0] dma_words [0:511];
      int dma_cnt;

      g_errs = total_errors;
      // Part A: strm_mode=2'b10 (decoded 0x0FD4 + PSDU stream) on stim2 (40 B)
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000507, 4'hF, cyc); // mon | gate | cfo_comp | dec_en | strm_mode=2'b10
      clear_stats();

      dma_cnt = 0;
      for (int k = 0; k < N_STIM2; k++) begin
        @(posedge l_clk);
        rx_in_valid_i0  <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= stim2_mem[k][31:16];
        rx_in_valid_q0  <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= stim2_mem[k][15:0];
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        repeat (10) begin
          @(posedge l_clk);
          if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        end
      end
      for (int k = 0; k < 512; k++) begin
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= 16'sd0;
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= 16'sd0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        repeat (10) begin
          @(posedge l_clk);
          if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        end
      end
      wait_cdc();

      if (dma_cnt != (2 + N_PSDU2)) begin
        fail_msg($sformatf("SIM-11 strm_mode=10 dma_cnt=%0d expected %0d", dma_cnt, 2 + N_PSDU2));
      end else begin
        if (dma_words[0][31:16] !== 16'h0FD4) begin
          fail_msg($sformatf("SIM-11 strm_mode=10 magic=0x%04x expected 0x0FD4", dma_words[0][31:16]));
        end
        if (dma_words[1][27:16] !== 12'd40) begin
          fail_msg($sformatf("SIM-11 strm_mode=10 len=%0d expected 40", dma_words[1][27:16]));
        end
        for (int w = 0; w < N_PSDU2; w++) begin
          if ({dma_words[2 + w][15:0], dma_words[2 + w][31:16]} !== stim2_psdu_mem[w]) begin
            fail_msg($sformatf("SIM-11 strm_mode=10 word[%0d]=0x%08x expected 0x%08x",
                     w, {dma_words[2 + w][15:0], dma_words[2 + w][31:16]}, stim2_psdu_mem[w]));
          end
        end
      end

      // Part B: strm_mode=2'b01 (Equalized Q3.12 X_eq) -> 5 symbols * 48 = 240 words
      axi_write(12'h050, 32'h00000307, 4'hF, cyc); // strm_mode=2'b01
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (int p = 0; p < 16; p++) begin
        logic [31:0] st_rd;
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h05C, st_rd, cyc);
        if ((dump_cnt >= 240) && !st_rd[2]) break;
      end
      if (dump_cnt != 240) fail_msg($sformatf("SIM-11 strm_mode=01 X_eq cnt=%0d expected 240", dump_cnt));

      // Part C: out_fft_en=1, strm_mode=2'b00 (64-pt FFT bins) -> 7 symbols * 64 = 448 words
      axi_write(12'h050, 32'h0000010F, 4'hF, cyc); // out_fft_en=1, dec_en=1
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (int p = 0; p < 16; p++) begin
        logic [31:0] st_rd;
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h05C, st_rd, cyc);
        if ((dump_cnt >= 448) && !st_rd[2]) break;
      end
      if (dump_cnt != 448) fail_msg($sformatf("SIM-11 out_fft_en=1 bin cnt=%0d expected 448", dump_cnt));

      // STAT_CLEAR must reset counters and packet ring
      clear_stats();
      axi_read(12'h074, rdata, cyc); if (rdata !== 32'd0) fail_msg("SIM-11 STAT_CLEAR LSIG_CNT!=0");
      axi_read(12'h078, rdata, cyc); if (rdata !== 32'd0) fail_msg("SIM-11 STAT_CLEAR FCS_OK_CNT!=0");
      axi_read(12'h084, rdata, cyc); if (rdata[22:20] !== 3'd0) fail_msg("SIM-11 STAT_CLEAR pkt_avail_cnt!=0");
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-11 Streaming modes (0x0FD4+PSDU, X_eq, FFT) + STAT_CLEAR");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-12: Packet ring overflow (5 pkts) + l_clk=0 0x800 mailbox immunity
    // -----------------------------------------------------------------------
    begin
      int poll_it;
      logic [31:0] wgot;
      g_errs = total_errors;
      axi_write(12'h050, 32'h00000101, 4'hF, cyc); // Passive mode
      clear_stats();

      for (int p = 0; p < 5; p++) begin
        dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
        for (int k = 0; k < N_STIM2; k++) begin
          push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
        end
        for (poll_it = 0; poll_it < 12; poll_it++) begin
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h078, rdata, cyc);
          if (rdata >= (p + 1)) break;
        end
      end

      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd5) fail_msg($sformatf("SIM-12 FCS_OK_CNT=%0d expected 5", rdata));
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd4 || rdata[23] !== 1'b1) begin
        fail_msg($sformatf("SIM-12 ring overflow status=0x%08x expected cnt=4 ovf=1", rdata));
      end

      // Stop l_clk completely and read 0x800 mailbox & 0x74..0x84 CSRs
      l_clk_enable <= 1'b0;
      repeat (10) @(posedge s_axi_aclk);
      for (int w = 0; w < N_PSDU2; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (cyc > 8 || wgot !== stim2_psdu_mem[w]) begin
          fail_msg($sformatf("SIM-12 l_clk=0 mailbox word[%0d]=0x%08x cyc=%0d", w, wgot, cyc));
        end
      end
      axi_read(12'h078, rdata, cyc);
      if (cyc > 8 || rdata !== 32'd5) fail_msg("SIM-12 l_clk=0 FCS_OK_CNT read failed");
      l_clk_enable <= 1'b1;
      repeat (8) @(posedge l_clk);

      // Mid-packet truncation + back-to-back recovery check
      clear_stats();
      for (int k = 0; k < 560; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 560);
      end
      drive_idle_tail(128, 0, dump_cnt, first_tag_i, late_vld, 128);
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h078, rdata, cyc);
      if (rdata < 32'd1) fail_msg($sformatf("SIM-12 truncation recovery FCS_OK_CNT=%0d", rdata));

      // Mid-packet STAT_CLEAR + !dec_en disable/re-enable recovery check
      for (int k = 0; k < 600; k++) begin
        push_rx_sample(stim1_mem[k][31:16], stim1_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 600);
      end
      clear_stats();
      axi_write(12'h050, 32'h00000001, 4'hF, cyc); // dec_en=0
      wait_cdc();
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      drive_idle_tail(128, 0, dump_cnt, first_tag_i, late_vld, 128);
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-12 dec_en=0 FCS_OK_CNT=%0d expected 0", rdata));

      axi_write(12'h050, 32'h00000101, 4'hF, cyc); // re-enable dec_en=1
      wait_cdc();
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-12 dec_en re-enable FCS_OK_CNT=%0d expected 1", rdata));
      for (int w = 0; w < N_PSDU2; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim2_psdu_mem[w]) begin
          fail_msg($sformatf("SIM-12 recovery word[%0d]=0x%08x expected 0x%08x", w, wgot, stim2_psdu_mem[w]));
        end
      end

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-12 Ring overflow + l_clk=0 mailbox + trunc/clear/dec_en recovery");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-13: Mailbox pop during dropped decode + pop-vs-read race
    // -----------------------------------------------------------------------
    begin
      int poll_it;
      int strm_vld_cnt;
      logic [31:0] wgot;
      logic [31:0] race_rdata;
      int race_cyc;
      g_errs = total_errors;
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000101, 4'hF, cyc); // Passive decode
      clear_stats();

      // Fill all 4 slots: slot0=stim1(138B), slot1=stim2(40B), slot2=stim5(37B), slot3=stim6(45B)
      for (int p = 0; p < 4; p++) begin
        int n_s;
        case (p)
          0: n_s = N_STIM1;
          1: n_s = N_STIM2;
          2: n_s = N_STIM5;
          default: n_s = N_STIM6;
        endcase
        dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
        for (int k = 0; k < n_s; k++) begin
          logic [31:0] smp;
          case (p)
            0: smp = stim1_mem[k];
            1: smp = stim2_mem[k];
            2: smp = stim5_mem[k];
            default: smp = stim6_mem[k];
          endcase
          push_rx_sample(smp[31:16], smp[15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, n_s);
        end
        for (poll_it = 0; poll_it < 16; poll_it++) begin
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h078, rdata, cyc);
          if (rdata >= (p + 1)) break;
        end
      end
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd4) fail_msg($sformatf("SIM-13 setup avail=%0d expected 4", rdata[22:20]));

      // Enable strm_mode=2'b10 (gated decoded pushout) so we also verify dropped packet is NOT streamed
      axi_write(12'h050, 32'h00000507, 4'hF, cyc);
      wait_cdc();

      // Start feeding 5th packet (stim7, 65B, 36M): feed 740 samples so LTS triggers (~600) and decoder latches cur_pkt_drop_r=1
      strm_vld_cnt = 0;
      for (int k = 0; k < 740; k++) begin
        push_rx_sample(stim7_mem[k][31:16], stim7_mem[k][15:0], 0, strm_vld_cnt, first_tag_i, early_vld, late_vld, k, 0, 740);
      end
      // Wait until decoder has actually started this dropped packet (cur_pkt_drop_r==1)
      poll_it = 0;
      while (!dut.u_rx_decoder.cur_pkt_drop_r && poll_it < 200) begin
        @(posedge s_axi_aclk);
        poll_it++;
      end
      if (!dut.u_rx_decoder.cur_pkt_drop_r) begin
        fail_msg("SIM-13 dropped packet did not latch cur_pkt_drop_r=1 before mid-decode pop");
      end

      // Issue concurrent pop (0x84) + mailbox BRAM read (0x800) right during the dropped decode!
      begin
        bit b_done, r_done;
        b_done = 1'b0;
        r_done = 1'b0;
        @(posedge s_axi_aclk);
        s_axi_awaddr  <= 12'h084;
        s_axi_awvalid <= 1'b1;
        s_axi_wdata   <= 32'h00000001;
        s_axi_wstrb   <= 4'hF;
        s_axi_wvalid  <= 1'b1;
        s_axi_bready  <= 1'b1;
        s_axi_araddr  <= 12'h800;
        s_axi_arvalid <= 1'b1;
        s_axi_rready  <= 1'b1;
        race_cyc = 0;
        while ((!b_done || !r_done) && race_cyc < 30) begin
          @(posedge s_axi_aclk);
          race_cyc++;
          if (s_axi_awready && s_axi_awvalid) s_axi_awvalid <= 1'b0;
          if (s_axi_wready && s_axi_wvalid)   s_axi_wvalid  <= 1'b0;
          if (s_axi_arready && s_axi_arvalid) s_axi_arvalid <= 1'b0;
          if (s_axi_bvalid && s_axi_bready) begin
            b_done = 1'b1;
            s_axi_bready <= 1'b0;
          end
          if (s_axi_rvalid && s_axi_rready) begin
            r_done = 1'b1;
            race_rdata = s_axi_rdata;
            s_axi_rready <= 1'b0;
          end
        end
        if (!b_done || !r_done) fail_msg("SIM-13 concurrent pop+read timed out");
        if (race_rdata !== stim1_psdu_mem[0] && race_rdata !== stim2_psdu_mem[0]) begin
          fail_msg($sformatf("SIM-13 concurrent read got mixed/corrupt BRAM word=0x%08x", race_rdata));
        end
      end
      // Read immediately after pop BVALID must see post-pop slot (stim2), never stale slot0
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd3 || rdata[11:0] !== 12'd40) begin
        fail_msg($sformatf("SIM-13 post-pop status=0x%08x expected avail=3 len=40", rdata));
      end
      axi_read(12'h800, wgot, cyc);
      if (wgot !== stim2_psdu_mem[0]) begin
        fail_msg($sformatf("SIM-13 post-pop BRAM word0=0x%08x expected 0x%08x (stim2)", wgot, stim2_psdu_mem[0]));
      end

      // Finish feeding the dropped 5th packet (stim7) + tail
      for (int k = 740; k < N_STIM7; k++) begin
        push_rx_sample(stim7_mem[k][31:16], stim7_mem[k][15:0], 0, strm_vld_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM7);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, strm_vld_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd5) break;
      end

      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd5) fail_msg($sformatf("SIM-13 FCS_OK_CNT=%0d expected 5", rdata));
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd3 || rdata[23] !== 1'b1 || rdata[11:0] !== 12'd40) begin
        fail_msg($sformatf("SIM-13 dropped pkt pushed stale data! status=0x%08x expected avail=3 ovf=1 len=40", rdata));
      end
      if (strm_vld_cnt !== 0) begin
        fail_msg($sformatf("SIM-13 strm_mode=10 streamed %0d words for dropped pkt", strm_vld_cnt));
      end

      // Verify remaining 3 queued packets are intact (stim2, stim5, stim6)
      for (int w = 0; w < N_PSDU2; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim2_psdu_mem[w]) fail_msg($sformatf("SIM-13 slot1 word[%0d] mismatch", w));
      end
      axi_write(12'h084, 32'h1, 4'hF, cyc);
      for (int w = 0; w < N_PSDU5; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim5_psdu_mem[w]) fail_msg($sformatf("SIM-13 slot2 word[%0d] mismatch", w));
      end
      axi_write(12'h084, 32'h1, 4'hF, cyc);
      for (int w = 0; w < N_PSDU6; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim6_psdu_mem[w]) fail_msg($sformatf("SIM-13 slot3 word[%0d] mismatch", w));
      end
      axi_write(12'h084, 32'h1, 4'hF, cyc);

      // Verify a subsequent valid packet (stim8) pushes cleanly after the drop
      axi_write(12'h050, 32'h00000101, 4'hF, cyc);
      wait_cdc();
      for (int k = 0; k < N_STIM8; k++) begin
        push_rx_sample(stim8_mem[k][31:16], stim8_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM8);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd6) break;
      end
      axi_read(12'h084, rdata, cyc);
      if (rdata[22:20] !== 3'd1 || rdata[11:0] !== 12'd77) begin
        fail_msg($sformatf("SIM-13 post-drop stim8 status=0x%08x expected avail=1 len=77", rdata));
      end
      for (int w = 0; w < N_PSDU8; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim8_psdu_mem[w]) fail_msg($sformatf("SIM-13 post-drop stim8 word[%0d] mismatch", w));
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-13 Mailbox pop-during-dropped-decode & pop-vs-read serialization");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-14: pre_ltf clamp + l_rst FIFO/CSR recovery + SERVICE!=0 gate
    // -----------------------------------------------------------------------
    begin
      int poll_it;
      logic [31:0] wgot;
      g_errs = total_errors;

      // Part A: pre_ltf_samples=950 + lookback exceeds 1024 -> clamped + OFDM_STATUS[20]=1
      axi_write(12'h058, 32'h03B60320, 4'hF, cyc); // pre=950, frame=800
      axi_write(12'h050, 32'h00000107, 4'hF, cyc); // mon | gate | cfo_comp | dec_en
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h05C, rdata, cyc);
      if (rdata[20] !== 1'b1) fail_msg($sformatf("SIM-14 pre_ltf_ovf bit[20]=0 (0x%08x)", rdata));
      axi_read(12'h070, rdata, cyc);
      if (rdata >= 32'd1750 || rdata <= 32'd800) begin
        fail_msg($sformatf("SIM-14 clamped OFDM_OUT_SMP_CNT=%0d unexpected", rdata));
      end
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-14 clamped decode FCS_OK_CNT=%0d expected 1", rdata));
      clear_stats();
      axi_read(12'h05C, rdata, cyc);
      if (rdata[20] !== 1'b0) fail_msg("SIM-14 STAT_CTRL did not clear pre_ltf_ovf");

      // Part B: Two-domain async FIFO reset + lclk_* resync across mid-flight l_rst
      axi_write(12'h058, 32'h00B00320, 4'hF, cyc); // pre=176, frame=800 (even write count!)
      axi_write(12'h050, 32'h00000107, 4'hF, cyc);
      clear_stats();
      for (int k = 0; k < 500; k++) begin
        push_rx_sample(stim1_mem[k][31:16], stim1_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 500);
      end
      @(posedge l_clk); l_rst <= 1'b1;
      repeat (6) @(posedge l_clk);
      @(posedge l_clk); l_rst <= 1'b0;
      wait_cdc();

      dump_cnt = 0;
      for (int k = 0; k < N_STIM2; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, N_STIM2);
      end
      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h070, rdata, cyc);
      if (rdata !== 32'd976) fail_msg($sformatf("SIM-14 post-l_rst OFDM_OUT_SMP_CNT=%0d expected 976", rdata));
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-14 post-l_rst FCS_OK_CNT=%0d expected 1", rdata));
      for (int w = 0; w < N_PSDU2; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== stim2_psdu_mem[w]) fail_msg($sformatf("SIM-14 post-l_rst word[%0d] mismatch", w));
      end

      // Part C: Valid CRC-32 with non-zero SERVICE[15:0] (SERVICE=0x0100) must increment FCS_BAD_CNT, NOT FCS_OK_CNT
      begin
        // 6 Mbps BPSK R=1/2 frame: L-SIG (4B len=8) + 4 DATA symbols (SERVICE=0x0100 + "ABCD" + CRC32)
        // CRC32("ABCD") = 0xDB1720A5 (IEEE 802.3/802.11 reflected)
        logic [23:0] lsig_bits;
        logic [95:0] data_bits;
        logic [47:0] enc_bits;
        logic [7:0]  psdu8 [0:7];
        logic [31:0] crc;
        int          scram_sr;
        int          conv_sr;
        int          sym_i;
        real         re_s, im_s, pi_v;
        logic signed [11:0] xi, xq;
        int          subc_map [0:47];
        int          pilot_map [0:3];
        int          pilot_pol [0:4];
        int          sc_k;

        pi_v = 3.141592653589793;
        // Build IEEE 802.11a subcarrier FFT bin indices for 48 data & 4 pilots
        sc_k = 0;
        for (int c = -26; c <= 26; c++) begin
          if (c != 0 && c != -21 && c != -7 && c != 7 && c != 21) begin
            subc_map[sc_k] = (c > 0) ? c : (64 + c);
            sc_k++;
          end
        end
        pilot_map[0] = 64 - 21; pilot_map[1] = 64 - 7; pilot_map[2] = 7; pilot_map[3] = 21;
        pilot_pol[0] = 1; pilot_pol[1] = 1; pilot_pol[2] = 1; pilot_pol[3] = 1; pilot_pol[4] = -1;

        psdu8[0] = 8'h41; psdu8[1] = 8'h42; psdu8[2] = 8'h43; psdu8[3] = 8'h44;
        crc = 32'hFFFFFFFF;
        for (int b = 0; b < 4; b++) begin
          for (int bt = 0; bt < 8; bt++) begin
            if ((crc[0] ^ psdu8[b][bt]) == 1'b1) crc = (crc >> 1) ^ 32'hEDB88320;
            else crc = crc >> 1;
          end
        end
        crc = ~crc;
        psdu8[4] = crc[7:0]; psdu8[5] = crc[15:8]; psdu8[6] = crc[23:16]; psdu8[7] = crc[31:24];

        // L-SIG: rate=4'b1011 (R1..R4=1,1,0,1 = 6M), len=12'd8 -> parity at [17]
        lsig_bits = 24'd0;
        lsig_bits[3:0]  = 4'b1011;
        lsig_bits[16:5] = 12'd8;
        lsig_bits[17]   = ^lsig_bits[16:0];

        // DATA bits: 16 SERVICE (0x0100 -> bit 8 = 1) + 64 PSDU + 6 tail = 86 + 10 pad = 96 bits
        data_bits = 96'd0;
        data_bits[8] = 1'b1; // Corrupt SERVICE bit 8 while CRC-32 remains valid!
        for (int b = 0; b < 8; b++) begin
          for (int bt = 0; bt < 8; bt++) begin
            data_bits[16 + b*8 + bt] = psdu8[b][bt];
          end
        end

        // Scramble DATA (seed 7'b1011101, zero out tail bits [80..85] before encoding!)
        scram_sr = 7'b1011101;
        for (int i = 0; i < 96; i++) begin
          int fb;
          fb = ((scram_sr >> 6) ^ (scram_sr >> 3)) & 1;
          scram_sr = ((scram_sr << 1) | fb) & 7'h7F;
          if (i < 80 || i >= 86) data_bits[i] = data_bits[i] ^ fb[0];
          else data_bits[i] = 1'b0; // 6 tail bits forced to 0 after scrambler
        end

        axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
        axi_write(12'h050, 32'h00000101, 4'hF, cyc);
        clear_stats();

        // Feed L-STF + L-LTF from stim5_mem[128..447] (320 samples)
        for (int k = 128; k < 448; k++) begin
          push_rx_sample(stim5_mem[k][31:16], stim5_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 448);
        end

        // Modulate & feed 5 symbols (sym 0 = L-SIG, sym 1..4 = DATA)
        for (sym_i = 0; sym_i < 5; sym_i++) begin
          real freq_re [0:63];
          real freq_im [0:63];
          logic [23:0] sym_in_b;
          int p_sign;
          conv_sr = (sym_i == 0) ? 0 : conv_sr;
          if (sym_i == 0) sym_in_b = lsig_bits;
          else sym_in_b = data_bits[(sym_i-1)*24 +: 24];

          // Conv encode (R=1/2) + BPSK interleave (N_CBPS=48: j = 3*(k%16) + floor(k/16))
          for (int k = 0; k < 24; k++) begin
            int reg7, g0, g1, k0, k1, j0, j1;
            reg7 = ((conv_sr << 1) | sym_in_b[k]) & 7'h7F;
            g0 = ^((reg7 & 7'o155));
            g1 = ^((reg7 & 7'o117));
            conv_sr = reg7 & 6'h3F;
            k0 = 2*k; k1 = 2*k + 1;
            j0 = 3*(k0 % 16) + (k0 / 16);
            j1 = 3*(k1 % 16) + (k1 / 16);
            enc_bits[j0] = g0[0];
            enc_bits[j1] = g1[0];
          end

          for (int bin = 0; bin < 64; bin++) begin freq_re[bin] = 0.0; freq_im[bin] = 0.0; end
          for (int sc = 0; sc < 48; sc++) begin
            freq_re[subc_map[sc]] = enc_bits[sc] ? 1.0 : -1.0;
          end
          p_sign = pilot_pol[sym_i];
          freq_re[pilot_map[0]] = 1.0 * p_sign;
          freq_re[pilot_map[1]] = 1.0 * p_sign;
          freq_re[pilot_map[2]] = 1.0 * p_sign;
          freq_re[pilot_map[3]] = -1.0 * p_sign;

          // 80 samples (16 CP + 64 IFFT)
          for (int s = 0; s < 80; s++) begin
            int n;
            n = (s < 16) ? (48 + s) : (s - 16);
            re_s = 0.0; im_s = 0.0;
            for (int bin = 0; bin < 64; bin++) begin
              real ang;
              ang = 2.0 * pi_v * bin * n / 64.0;
              re_s += freq_re[bin] * $cos(ang) - freq_im[bin] * $sin(ang);
              im_s += freq_re[bin] * $sin(ang) + freq_im[bin] * $cos(ang);
            end
            // Scale 1/64 * ~3000 to match LTF amplitude (~1400 peak)
            xi = $rtoi((re_s / 64.0) * 3000.0);
            xq = $rtoi((im_s / 64.0) * 3000.0);
            push_rx_sample({{4{xi[11]}}, xi}, {{4{xq[11]}}, xq}, 0, dump_cnt, first_tag_i, early_vld, late_vld, s, 0, 80);
          end
        end

        for (poll_it = 0; poll_it < 16; poll_it++) begin
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h07C, rdata, cyc);
          if (rdata >= 32'd1) break;
        end
        axi_read(12'h074, rdata, cyc);
        if (rdata !== 32'd1) fail_msg($sformatf("SIM-14 bad-service LSIG_CNT=%0d expected 1", rdata));
        axi_read(12'h078, rdata, cyc);
        if (rdata !== 32'd0) fail_msg($sformatf("SIM-14 bad-service FCS_OK_CNT=%0d expected 0!", rdata));
        axi_read(12'h07C, rdata, cyc);
        if (rdata !== 32'd1) fail_msg($sformatf("SIM-14 bad-service FCS_BAD_CNT=%0d expected 1", rdata));
      end

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-14 pre_ltf clamp + l_rst FIFO/CSR recovery + SERVICE!=0 gate");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-15: Dynamic tv_manifest.txt check (all rates + openofdm captures)
    // -----------------------------------------------------------------------
    begin
      int fd_m;
      fd_m = $fopen({tv_dir, "/tv_manifest.txt"}, "r");
      if (fd_m == 0) begin
        $display("INFO: TC-OFDM-SIM-15 skipped (no tv_manifest.txt yet in %s)", tv_dir);
      end else begin
        string line_s;
        string v_name, v_iq, v_psdu;
        int    v_nsmp, v_pbytes, v_pwords, v_mbps;
        int    n_tested, poll_it;
        logic [31:0] dyn_iq   [0:32767];
        logic [31:0] dyn_psdu [0:511];
        logic [31:0] wgot;

        g_errs = total_errors;
        n_tested = 0;
        while (!$feof(fd_m)) begin
          line_s = "";
          void'($fgets(line_s, fd_m));
          if (line_s.len() > 2 && line_s.getc(0) != "#") begin
            if ($sscanf(line_s, "%s %s %s %d %d %d %d", v_name, v_iq, v_psdu, v_nsmp, v_pbytes, v_pwords, v_mbps) == 7) begin
              if (v_nsmp > 32768 || v_pwords > 512) begin
                fail_msg($sformatf("SIM-15 %s exceeds TB limits (nsmp=%0d pwords=%0d)", v_name, v_nsmp, v_pwords));
              end else begin
                logic [3:0] exp_rc;
                case (v_mbps)
                  6:  exp_rc = 4'hB;
                  9:  exp_rc = 4'hF;
                  12: exp_rc = 4'hA;
                  18: exp_rc = 4'hE;
                  24: exp_rc = 4'h9;
                  36: exp_rc = 4'hD;
                  48: exp_rc = 4'h8;
                  54: exp_rc = 4'hC;
                  default: exp_rc = 4'h0;
                endcase
                $readmemh({tv_dir, "/", v_iq}, dyn_iq, 0, v_nsmp - 1);
                $readmemh({tv_dir, "/", v_psdu}, dyn_psdu, 0, v_pwords - 1);
                axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
                axi_write(12'h050, 32'h00000901, 4'hF, cyc);
                clear_stats();
                dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
                for (int k = 0; k < v_nsmp; k++) begin
                  push_rx_sample(dyn_iq[k][31:16], dyn_iq[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, v_nsmp);
                end
                for (poll_it = 0; poll_it < 32; poll_it++) begin
                  drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
                  axi_read(12'h078, rdata, cyc);
                  if (rdata >= 32'd1) break;
                end
                axi_read(12'h078, rdata, cyc);
                if (rdata !== 32'd1) begin
                  fail_msg($sformatf("SIM-15 %s (%0d Mbps) FCS_OK_CNT=%0d expected 1", v_name, v_mbps, rdata));
                end
                axi_read(12'h07C, rdata, cyc);
                if (rdata !== 32'd0) begin
                  fail_msg($sformatf("SIM-15 %s (%0d Mbps) FCS_BAD_CNT=%0d expected 0", v_name, v_mbps, rdata));
                end
                axi_read(12'h084, rdata, cyc);
                if (rdata[31] !== 1'b1 || rdata[27:24] !== exp_rc || rdata[22:20] !== 3'd1 || rdata[11:0] !== v_pbytes[11:0]) begin
                  fail_msg($sformatf("SIM-15 %s status=0x%08x expected fcs_ok=1 rc=0x%x avail=1 len=%0d", v_name, rdata, exp_rc, v_pbytes));
                end
                for (int w = 0; w < v_pwords; w++) begin
                  axi_read(12'h800 + (w * 4), wgot, cyc);
                  if (wgot !== dyn_psdu[w]) begin
                    fail_msg($sformatf("SIM-15 %s word[%0d]=0x%08x expected 0x%08x", v_name, w, wgot, dyn_psdu[w]));
                  end
                end
                n_tested++;
              end
            end
          end
        end
        $fclose(fd_m);
        if (n_tested == 0) fail_msg("SIM-15 tv_manifest.txt parsed 0 vectors");
        if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-15 Dynamic tv_manifest.txt (%0d vectors, all rates + openofdm)", n_tested);
      end
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-16: Frequency-selective notch + CSI LLR erasure check
    // -----------------------------------------------------------------------
    begin
      logic [23:0] lsig_bits;
      logic [95:0] data_bits;
      logic [47:0] enc_bits;
      logic [7:0]  psdu8 [0:7];
      logic [31:0] crc, wgot, wexp0, wexp1;
      int          scram_sr, conv_sr, sym_i;
      real         re_s, im_s, pi_v;
      real         ch_gain [0:63];
      real         lts_seq [0:63];
      logic signed [11:0] xi, xq;
      int          subc_map [0:47];
      int          pilot_map [0:3];
      int          pilot_pol [0:4];
      int          sc_k, poll_it;
      int          notch_zero_seen, healthy_ge8_seen;

      g_errs = total_errors;
      pi_v = 3.141592653589793;
      sc_k = 0;
      for (int c = -26; c <= 26; c++) begin
        if (c != 0 && c != -21 && c != -7 && c != 7 && c != 21) begin
          subc_map[sc_k] = (c > 0) ? c : (64 + c);
          sc_k++;
        end
      end
      pilot_map[0] = 64 - 21; pilot_map[1] = 64 - 7; pilot_map[2] = 7; pilot_map[3] = 21;
      pilot_pol[0] = 1; pilot_pol[1] = 1; pilot_pol[2] = 1; pilot_pol[3] = 1; pilot_pol[4] = -1;

      for (int bin = 0; bin < 64; bin++) begin
        ch_gain[bin] = 1.0;
        lts_seq[bin] = 0.0;
      end
      // Deep -24 dB voltage notch on 4 consecutive data subcarriers (sc 10..13)
      for (int s = 10; s <= 13; s++) begin
        ch_gain[subc_map[s]] = 0.0625;
      end
      // IEEE 802.11a L-LTF bins 1..26 and 38..63
      lts_seq[1]=1;  lts_seq[2]=-1; lts_seq[3]=-1; lts_seq[4]=1;  lts_seq[5]=1;  lts_seq[6]=-1; lts_seq[7]=1;
      lts_seq[8]=-1; lts_seq[9]=1;  lts_seq[10]=-1;lts_seq[11]=-1;lts_seq[12]=-1;lts_seq[13]=-1;lts_seq[14]=-1;
      lts_seq[15]=1; lts_seq[16]=1; lts_seq[17]=-1;lts_seq[18]=-1;lts_seq[19]=1; lts_seq[20]=-1;lts_seq[21]=1;
      lts_seq[22]=-1;lts_seq[23]=1; lts_seq[24]=1; lts_seq[25]=1; lts_seq[26]=1;
      lts_seq[38]=1; lts_seq[39]=1; lts_seq[40]=-1;lts_seq[41]=-1;lts_seq[42]=1; lts_seq[43]=1; lts_seq[44]=-1;
      lts_seq[45]=1; lts_seq[46]=-1;lts_seq[47]=1; lts_seq[48]=1; lts_seq[49]=1; lts_seq[50]=1; lts_seq[51]=1;
      lts_seq[52]=1; lts_seq[53]=-1;lts_seq[54]=-1;lts_seq[55]=1; lts_seq[56]=1; lts_seq[57]=-1;lts_seq[58]=1;
      lts_seq[59]=-1;lts_seq[60]=1; lts_seq[61]=1; lts_seq[62]=1; lts_seq[63]=1;

      psdu8[0] = 8'h43; psdu8[1] = 8'h53; psdu8[2] = 8'h49; psdu8[3] = 8'h21; // "CSI!"
      crc = 32'hFFFFFFFF;
      for (int b = 0; b < 4; b++) begin
        for (int bt = 0; bt < 8; bt++) begin
          if ((crc[0] ^ psdu8[b][bt]) == 1'b1) crc = (crc >> 1) ^ 32'hEDB88320;
          else crc = crc >> 1;
        end
      end
      crc = ~crc;
      psdu8[4] = crc[7:0]; psdu8[5] = crc[15:8]; psdu8[6] = crc[23:16]; psdu8[7] = crc[31:24];
      wexp0 = {psdu8[3], psdu8[2], psdu8[1], psdu8[0]};
      wexp1 = {psdu8[7], psdu8[6], psdu8[5], psdu8[4]};

      lsig_bits = 24'd0;
      lsig_bits[3:0]  = 4'b1011;
      lsig_bits[16:5] = 12'd8;
      lsig_bits[17]   = ^lsig_bits[16:0];

      data_bits = 96'd0;
      for (int b = 0; b < 8; b++) begin
        for (int bt = 0; bt < 8; bt++) begin
          data_bits[16 + b*8 + bt] = psdu8[b][bt];
        end
      end
      scram_sr = 7'b1011101;
      for (int i = 0; i < 96; i++) begin
        int fb;
        fb = ((scram_sr >> 6) ^ (scram_sr >> 3)) & 1;
        scram_sr = ((scram_sr << 1) | fb) & 7'h7F;
        if (i < 80 || i >= 86) data_bits[i] = data_bits[i] ^ fb[0];
        else data_bits[i] = 1'b0;
      end

      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000101, 4'hF, cyc);
      clear_stats();
      notch_zero_seen = 0;
      healthy_ge8_seen = 0;

      // Monitor eq_csi_w while feeding and draining SIM-16
      fork
        begin : csi_mon
          while (1) begin
            @(posedge s_axi_aclk);
            if (dut.u_rx_decoder.eq_valid_w) begin
              if (dut.u_rx_decoder.eq_sc_idx_w >= 6'd10 && dut.u_rx_decoder.eq_sc_idx_w <= 6'd13) begin
                if (dut.u_rx_decoder.eq_csi_w !== 4'd0)
                  fail_msg($sformatf("SIM-16 notched sc=%0d eq_csi=%0d expected 0", dut.u_rx_decoder.eq_sc_idx_w, dut.u_rx_decoder.eq_csi_w));
                notch_zero_seen++;
              end else begin
                if (dut.u_rx_decoder.eq_csi_w < 4'd8)
                  fail_msg($sformatf("SIM-16 healthy sc=%0d eq_csi=%0d expected >=8", dut.u_rx_decoder.eq_sc_idx_w, dut.u_rx_decoder.eq_csi_w));
                healthy_ge8_seen++;
              end
            end
          end
        end
      join_none

      // Feed L-STF (160 samples from stim5_mem[128..287])
      for (int k = 128; k < 288; k++) begin
        push_rx_sample(stim5_mem[k][31:16], stim5_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 288);
      end
      // Feed notched L-LTF (32 GI2 + 64 T1 + 64 T2 = 160 samples)
      for (int s = 0; s < 160; s++) begin
        int n;
        n = (s < 32) ? (32 + s) : ((s - 32) % 64);
        re_s = 0.0; im_s = 0.0;
        for (int bin = 0; bin < 64; bin++) begin
          real ang;
          ang = 2.0 * pi_v * bin * n / 64.0;
          re_s += (lts_seq[bin] * ch_gain[bin]) * $cos(ang);
          im_s += (lts_seq[bin] * ch_gain[bin]) * $sin(ang);
        end
        xi = $rtoi((re_s / 64.0) * 3000.0);
        xq = $rtoi((im_s / 64.0) * 3000.0);
        push_rx_sample({{4{xi[11]}}, xi}, {{4{xq[11]}}, xq}, 0, dump_cnt, first_tag_i, early_vld, late_vld, s, 0, 160);
      end
      // Feed notched + interfered 5 symbols (L-SIG + 4 DATA)
      for (sym_i = 0; sym_i < 5; sym_i++) begin
        real freq_re [0:63];
        real freq_im [0:63];
        logic [23:0] sym_in_b;
        int p_sign;
        conv_sr = (sym_i == 0) ? 0 : conv_sr;
        sym_in_b = (sym_i == 0) ? lsig_bits : data_bits[(sym_i-1)*24 +: 24];
        for (int k = 0; k < 24; k++) begin
          int reg7, g0, g1, k0, k1, j0, j1;
          reg7 = ((conv_sr << 1) | sym_in_b[k]) & 7'h7F;
          g0 = ^((reg7 & 7'o155));
          g1 = ^((reg7 & 7'o117));
          conv_sr = reg7 & 6'h3F;
          k0 = 2*k; k1 = 2*k + 1;
          j0 = 3*(k0 % 16) + (k0 / 16);
          j1 = 3*(k1 % 16) + (k1 / 16);
          enc_bits[j0] = g0[0];
          enc_bits[j1] = g1[0];
        end
        for (int bin = 0; bin < 64; bin++) begin freq_re[bin] = 0.0; freq_im[bin] = 0.0; end
        for (int sc = 0; sc < 48; sc++) begin
          real sym_v;
          sym_v = (enc_bits[sc] ? 1.0 : -1.0) * ch_gain[subc_map[sc]];
          // Strong adversarial jammer on notched bins (flipped sign wrt bit!)
          if (sc >= 10 && sc <= 13) sym_v += (enc_bits[sc] ? -0.35 : 0.35);
          freq_re[subc_map[sc]] = sym_v;
        end
        p_sign = pilot_pol[sym_i];
        freq_re[pilot_map[0]] = 1.0 * p_sign;
        freq_re[pilot_map[1]] = 1.0 * p_sign;
        freq_re[pilot_map[2]] = 1.0 * p_sign;
        freq_re[pilot_map[3]] = -1.0 * p_sign;
        for (int s = 0; s < 80; s++) begin
          int n;
          n = (s < 16) ? (48 + s) : (s - 16);
          re_s = 0.0; im_s = 0.0;
          for (int bin = 0; bin < 64; bin++) begin
            real ang;
            ang = 2.0 * pi_v * bin * n / 64.0;
            re_s += freq_re[bin] * $cos(ang) - freq_im[bin] * $sin(ang);
            im_s += freq_re[bin] * $sin(ang) + freq_im[bin] * $cos(ang);
          end
          xi = $rtoi((re_s / 64.0) * 3000.0);
          xq = $rtoi((im_s / 64.0) * 3000.0);
          push_rx_sample({{4{xi[11]}}, xi}, {{4{xq[11]}}, xq}, 0, dump_cnt, first_tag_i, early_vld, late_vld, s, 0, 80);
        end
      end

      for (poll_it = 0; poll_it < 16; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      disable csi_mon;

      if (notch_zero_seen != 20) fail_msg($sformatf("SIM-16 notch_zero_seen=%0d expected 20 (5 syms x 4 sc)", notch_zero_seen));
      if (healthy_ge8_seen != 220) fail_msg($sformatf("SIM-16 healthy_ge8_seen=%0d expected 220 (5 syms x 44 sc)", healthy_ge8_seen));
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-16 FCS_OK_CNT=%0d expected 1", rdata));
      axi_read(12'h07C, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-16 FCS_BAD_CNT=%0d expected 0", rdata));
      axi_read(12'h800, wgot, cyc);
      if (wgot !== wexp0) fail_msg($sformatf("SIM-16 word[0]=0x%08x expected 0x%08x", wgot, wexp0));
      axi_read(12'h804, wgot, cyc);
      if (wgot !== wexp1) fail_msg($sformatf("SIM-16 word[1]=0x%08x expected 0x%08x", wgot, wexp1));

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-16 Frequency-selective notch CSI LLR erasure");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-17: Mid-burst close_only=1 abort -> RX_IDLE recovery -> strm_mode=2'b10 pushout
    // -----------------------------------------------------------------------
    begin
      logic [31:0] dma_words [0:511];
      int dma_cnt, exp_words, hdr_idx, w_idx;
      int wait_idle, close_only_seen;

      g_errs = total_errors;
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000507, 4'hF, cyc); // mon | gate | cfo_comp | dec_en | strm_mode=2'b10
      clear_stats();
      close_only_seen = 0;

      // 1) Feed partial stim2 burst until ofdm_rx_decoder enters RX_ACTIVE
      for (int k = 0; k < 800; k++) begin
        push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 800);
        if (dut.u_rx_decoder.rx_state == 3'd1) break;
      end
      if (dut.u_rx_decoder.rx_state !== 3'd1) begin
        for (wait_idle = 0; wait_idle < 200; wait_idle++) begin
          @(posedge s_axi_aclk);
          if (dut.u_rx_decoder.rx_state == 3'd1) break;
        end
      end
      if (dut.u_rx_decoder.rx_state !== 3'd1) begin
        fail_msg($sformatf("SIM-17 expected RX_ACTIVE before abort, got state=%0d", dut.u_rx_decoder.rx_state));
      end

      // 2) Abort mid-burst via gate_en=0, dec_en=0 -> frame_gate ST_WAIT_TAIL emits close_only=1 dummy is_last word
      fork
        begin : close_mon
          while (1) begin
            @(posedge s_axi_aclk);
            if (dut.u_rx_decoder.in_fifo_rd_valid && dut.u_rx_decoder.in_is_last_w && dut.u_rx_decoder.in_close_only_w) begin
              close_only_seen++;
            end
          end
        end
      join_none

      axi_write(12'h050, 32'h00000401, 4'hF, cyc); // drop gate_en & dec_en (mon_en=1, strm_mode=2'b10)
      for (wait_idle = 0; wait_idle < 512; wait_idle++) begin
        @(posedge s_axi_aclk);
        if (dut.u_rx_decoder.rx_state == 3'd0 && close_only_seen > 0) break;
      end
      disable close_mon;

      if (close_only_seen == 0) begin
        fail_msg("SIM-17 close_only=1 dummy word not observed during mid-burst abort");
      end
      if (dut.u_rx_decoder.rx_state !== 3'd0) begin
        fail_msg($sformatf("SIM-17 rx_state stuck at %0d after close_only=1 abort", dut.u_rx_decoder.rx_state));
      end
      if (dut.u_rx_decoder.strm_state !== 3'd0) begin
        fail_msg($sformatf("SIM-17 strm_state stuck at %0d after close_only=1 abort", dut.u_rx_decoder.strm_state));
      end

      // 3) Re-enable dec_en + strm_mode=2'b10 and decode full stim2 packet end-to-end
      drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
      axi_write(12'h050, 32'h00000507, 4'hF, cyc);
      clear_stats();

      dma_cnt = 0;
      for (int k = 0; k < N_STIM2; k++) begin
        @(posedge l_clk);
        rx_in_valid_i0  <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= stim2_mem[k][31:16];
        rx_in_valid_q0  <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= stim2_mem[k][15:0];
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        repeat (10) begin
          @(posedge l_clk);
          if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        end
      end
      for (int k = 0; k < 512; k++) begin
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= 16'sd0;
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= 16'sd0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        repeat (10) begin
          @(posedge l_clk);
          if (rx_out_valid_i0 && dma_cnt < 512) begin dma_words[dma_cnt] = {rx_out_data_i0, rx_out_data_q0}; dma_cnt++; end
        end
      end

      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-17 post-abort FCS_OK_CNT=%0d expected 1", rdata));
      hdr_idx = -1;
      for (int idx = 0; idx < dma_cnt; idx++) begin
        if (dma_words[idx][31:16] == 16'h0FD4) begin
          hdr_idx = idx;
          break;
        end
      end
      if (hdr_idx < 0 || (hdr_idx + 2 + N_PSDU2) > dma_cnt) begin
        fail_msg($sformatf("SIM-17 strm_mode=2'b10 0x0FD4 header missing (dma_cnt=%0d hdr_idx=%0d)", dma_cnt, hdr_idx));
      end else begin
        if (dma_words[hdr_idx+1][27:16] !== 12'd40) begin
          fail_msg($sformatf("SIM-17 strm_mode=2'b10 len=%0d expected 40", dma_words[hdr_idx+1][27:16]));
        end
        for (int w = 0; w < N_PSDU2; w++) begin
          logic [31:0] wexp_s;
          wexp_s = {stim2_psdu_mem[w][15:0], stim2_psdu_mem[w][31:16]};
          if (dma_words[hdr_idx + 2 + w] !== wexp_s) begin
            fail_msg($sformatf("SIM-17 strm_mode=2'b10 word[%0d]=0x%08x expected 0x%08x", w, dma_words[hdr_idx + 2 + w], wexp_s));
          end
        end
      end

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-17 close_only=1 abort -> RX_IDLE recovery -> strm_mode=2'b10");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-18: Phase C3 long 64-QAM 54 Mbps (1500B) +-50 ppm SFO + omega_q26
    // -----------------------------------------------------------------------
    begin
      logic [31:0] sfo_iq   [0:32767];
      logic [31:0] sfo_psdu [0:511];
      logic [31:0] wgot;
      logic signed [15:0] omega_got;
      int poll_it;

      g_errs = total_errors;
      for (int dir = 0; dir < 2; dir++) begin
        string tag_s, iq_f, ps_f;
        tag_s = (dir == 0) ? "p50_54m" : "n50_54m";
        iq_f  = (dir == 0) ? "/stim_sfo_p50_54m.mem" : "/stim_sfo_n50_54m.mem";
        ps_f  = (dir == 0) ? "/stim_sfo_p50_54m_psdu.mem" : "/stim_sfo_n50_54m_psdu.mem";
        $readmemh({tv_dir, iq_f}, sfo_iq, 0, 5199);
        $readmemh({tv_dir, ps_f}, sfo_psdu, 0, 374);

        axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
        axi_write(12'h050, 32'h00000901, 4'hF, cyc); // mon_en=1, dec_en=1, sfo_track_en=1
        clear_stats();
        dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
        for (int k = 0; k < 5200; k++) begin
          push_rx_sample(sfo_iq[k][31:16], sfo_iq[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 5200);
        end
        for (poll_it = 0; poll_it < 32; poll_it++) begin
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h078, rdata, cyc);
          if (rdata >= 32'd1) break;
        end
        axi_read(12'h078, rdata, cyc);
        if (rdata !== 32'd1) fail_msg($sformatf("SIM-18 %s FCS_OK_CNT=%0d expected 1", tag_s, rdata));
        axi_read(12'h07C, rdata, cyc);
        if (rdata !== 32'd0) fail_msg($sformatf("SIM-18 %s FCS_BAD_CNT=%0d expected 0", tag_s, rdata));
        axi_read(12'h084, rdata, cyc);
        if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'hC || rdata[22:20] !== 3'd1 || rdata[11:0] !== 12'd1500) begin
          fail_msg($sformatf("SIM-18 %s status=0x%08x expected fcs_ok=1 rc=0xC avail=1 len=1500", tag_s, rdata));
        end
        for (int w = 0; w < 375; w++) begin
          axi_read(12'h800 + (w * 4), wgot, cyc);
          if (wgot !== sfo_psdu[w]) begin
            fail_msg($sformatf("SIM-18 %s word[%0d]=0x%08x expected 0x%08x", tag_s, w, wgot, sfo_psdu[w]));
          end
        end
        axi_read(12'h088, rdata, cyc);
        omega_got = $signed(rdata[15:0]);
        if (dir == 0 && omega_got <= 16'sd2500) begin
          fail_msg($sformatf("SIM-18 +50ppm omega_q26=%0d expected > 2500", omega_got));
        end
        if (dir == 1 && omega_got >= -16'sd2500) begin
          fail_msg($sformatf("SIM-18 -50ppm omega_q26=%0d expected < -2500", omega_got));
        end
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-18 1500B 54Mbps +-50ppm SFO+CFO decode & omega_q26 telemetry");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-19: Phase C3 multi-slip 6 Mbps (800B) +-150 ppm boundary-slip stress
    // -----------------------------------------------------------------------
    begin
      logic [31:0] sfo_iq   [0:32767];
      logic [31:0] sfo_psdu [0:511];
      logic [31:0] wgot;
      logic signed [7:0] net_slips_got;
      logic [7:0] total_slips_got;
      int poll_it;

      g_errs = total_errors;
      for (int dir = 0; dir < 2; dir++) begin
        string tag_s, iq_f, ps_f;
        tag_s = (dir == 0) ? "p150_6m" : "n150_6m";
        iq_f  = (dir == 0) ? "/stim_sfo_p150_6m.mem" : "/stim_sfo_n150_6m.mem";
        ps_f  = (dir == 0) ? "/stim_sfo_p150_6m_psdu.mem" : "/stim_sfo_n150_6m_psdu.mem";
        $readmemh({tv_dir, iq_f}, sfo_iq, 0, 22399);
        $readmemh({tv_dir, ps_f}, sfo_psdu, 0, 199);

        axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
        axi_write(12'h050, 32'h00000901, 4'hF, cyc); // mon_en=1, dec_en=1, sfo_track_en=1
        clear_stats();
        dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
        for (int k = 0; k < 22400; k++) begin
          push_rx_sample(sfo_iq[k][31:16], sfo_iq[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 22400);
        end
        for (poll_it = 0; poll_it < 32; poll_it++) begin
          drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
          axi_read(12'h078, rdata, cyc);
          if (rdata >= 32'd1) break;
        end
        axi_read(12'h078, rdata, cyc);
        if (rdata !== 32'd1) fail_msg($sformatf("SIM-19 %s FCS_OK_CNT=%0d expected 1", tag_s, rdata));
        axi_read(12'h07C, rdata, cyc);
        if (rdata !== 32'd0) fail_msg($sformatf("SIM-19 %s FCS_BAD_CNT=%0d expected 0", tag_s, rdata));
        axi_read(12'h084, rdata, cyc);
        if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'hB || rdata[22:20] !== 3'd1 || rdata[11:0] !== 12'd800) begin
          fail_msg($sformatf("SIM-19 %s status=0x%08x expected fcs_ok=1 rc=0xB avail=1 len=800", tag_s, rdata));
        end
        for (int w = 0; w < 200; w++) begin
          axi_read(12'h800 + (w * 4), wgot, cyc);
          if (wgot !== sfo_psdu[w]) begin
            fail_msg($sformatf("SIM-19 %s word[%0d]=0x%08x expected 0x%08x", tag_s, w, wgot, sfo_psdu[w]));
          end
        end
        axi_read(12'h088, rdata, cyc);
        total_slips_got = rdata[31:24];
        net_slips_got   = $signed(rdata[23:16]);
        if (total_slips_got < 8'd2) begin
          fail_msg($sformatf("SIM-19 %s total_slips=%0d expected >= 2", tag_s, total_slips_got));
        end
        if (dir == 0 && net_slips_got > -8'sd2) begin
          fail_msg($sformatf("SIM-19 +150ppm net_slips=%0d expected <= -2", net_slips_got));
        end
        if (dir == 1 && net_slips_got < 8'sd2) begin
          fail_msg($sformatf("SIM-19 -150ppm net_slips=%0d expected >= +2", net_slips_got));
        end
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-19 800B 6Mbps +-150ppm multi-slip CP boundary tracking");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-20: SFO tracker A/B proof (sfo_track_en=0 FAIL -> sfo_track_en=1 PASS)
    // -----------------------------------------------------------------------
    begin
      logic [31:0] sfo_iq   [0:32767];
      logic [31:0] sfo_psdu [0:511];
      logic [31:0] wgot;
      int poll_it;

      g_errs = total_errors;
      $readmemh({tv_dir, "/stim_sfo_p50_54m.mem"},      sfo_iq,   0, 5199);
      $readmemh({tv_dir, "/stim_sfo_p50_54m_psdu.mem"}, sfo_psdu, 0, 374);

      // A: sfo_track_en = 0 -> must fail FCS
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000101, 4'hF, cyc); // mon_en=1, dec_en=1, sfo_track_en=0
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < 5200; k++) begin
        push_rx_sample(sfo_iq[k][31:16], sfo_iq[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 5200);
      end
      for (poll_it = 0; poll_it < 32; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h07C, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h074, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-20 sfo_track_en=0 LSIG_CNT=%0d expected 1", rdata));
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-20 sfo_track_en=0 FCS_OK_CNT=%0d expected 0", rdata));
      axi_read(12'h07C, rdata, cyc);
      if (rdata < 32'd1) fail_msg($sformatf("SIM-20 sfo_track_en=0 FCS_BAD_CNT=%0d expected >= 1", rdata));
      axi_read(12'h088, rdata, cyc);
      if (rdata !== 32'h00000000) fail_msg($sformatf("SIM-20 sfo_track_en=0 SFO_STATUS=0x%08x expected 0", rdata));

      // B: sfo_track_en = 1 -> must pass FCS bit-exactly
      axi_write(12'h050, 32'h00000901, 4'hF, cyc); // mon_en=1, dec_en=1, sfo_track_en=1
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < 5200; k++) begin
        push_rx_sample(sfo_iq[k][31:16], sfo_iq[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 5200);
      end
      for (poll_it = 0; poll_it < 32; poll_it++) begin
        drive_idle_tail(64, 0, dump_cnt, first_tag_i, late_vld, 64);
        axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-20 sfo_track_en=1 FCS_OK_CNT=%0d expected 1", rdata));
      axi_read(12'h07C, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-20 sfo_track_en=1 FCS_BAD_CNT=%0d expected 0", rdata));
      axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[11:0] !== 12'd1500) begin
        fail_msg($sformatf("SIM-20 sfo_track_en=1 status=0x%08x expected fcs_ok=1 len=1500", rdata));
      end
      for (int w = 0; w < 375; w++) begin
        axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== sfo_psdu[w]) begin
          fail_msg($sformatf("SIM-20 sfo_track_en=1 word[%0d]=0x%08x expected 0x%08x", w, wgot, sfo_psdu[w]));
        end
      end
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-20 sfo_track_en=0 FAIL -> sfo_track_en=1 PASS A/B gate");
    end

    // Restore defaults before exit on ofdm_phy dut
    axi_write(12'h00C, 32'h00000083, 4'hF, cyc);
    axi_write(12'h050, 32'h00000901, 4'hF, cyc);
    wait_cdc();

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-21: ofdm_trx_siso CSR defaults, W1P, tx_phy_en=0 bypass,
    //                 and asymmetric 0x800 TX/RX mailbox isolation
    // -----------------------------------------------------------------------
    begin
      logic [31:0] wgot;
      int poll_it;

      g_errs = total_errors;
      trx_axi_read(12'h000, rdata, cyc);
      if (rdata !== 32'h44464531) fail_msg($sformatf("SIM-21 MAGIC_ID=0x%08x", rdata));
      trx_axi_read(12'h004, rdata, cyc);
      if (rdata !== 32'h00050002) fail_msg($sformatf("SIM-21 VERSION=0x%08x expected 0x00050002", rdata));
      trx_axi_read(12'h050, rdata, cyc);
      if (rdata !== 32'h00001901) fail_msg($sformatf("SIM-21 OFDM_CTRL=0x%08x expected 0x00001901", rdata));
      trx_axi_read(12'h090, rdata, cyc);
      if (rdata !== 32'h04005D24) fail_msg($sformatf("SIM-21 OFDM_TX_CTRL=0x%08x expected 0x04005D24", rdata));
      trx_axi_read(12'h094, rdata, cyc);
      if (rdata !== 32'h02000040) fail_msg($sformatf("SIM-21 OFDM_TX_LEN=0x%08x expected 0x02000040", rdata));
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata !== 32'h00000000) fail_msg($sformatf("SIM-21 OFDM_TX_STATUS=0x%08x expected 0", rdata));

      // RO immunity on 0x98 and invalid length reject (< 4 and > 2044)
      trx_axi_write(12'h098, 32'hFFFFFFFF, 4'hF, cyc);
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata !== 32'h00000000) fail_msg($sformatf("SIM-21 0x98 RO violated: 0x%08x", rdata));
      trx_axi_write(12'h094, 32'h02000003, 4'hF, cyc); // len=3 (< 4)
      trx_axi_write(12'h090, 32'h04005D26, 4'hF, cyc); // tx_start=1
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata[0] !== 1'b0) fail_msg("SIM-21 launched with invalid len=3");
      trx_axi_write(12'h094, 32'h020007FD, 4'hF, cyc); // len=2045 (> 2044)
      trx_axi_write(12'h090, 32'h04005D26, 4'hF, cyc);
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata[0] !== 1'b0) fail_msg("SIM-21 launched with invalid len=2045");
      trx_axi_write(12'h094, 32'h02000040, 4'hF, cyc);
      trx_axi_write(12'h090, 32'h04005D24, 4'hF, cyc);
      wait_cdc();

      // tx_phy_en=0 DAC DMA bypass bit-exactness over 128 samples
      prng = 32'h1234ABCD;
      for (int k = 0; k < 128; k++) begin
        prng = {prng[30:0], prng[31] ^ prng[21] ^ prng[1] ^ prng[0]};
        @(posedge l_clk);
        trx_tx_valid_i0   <= 1'b1; trx_tx_enable_i0 <= 1'b1; trx_tx_in_data_i0 <= prng[15:0];
        trx_tx_valid_q0   <= 1'b1; trx_tx_enable_q0 <= 1'b1; trx_tx_in_data_q0 <= prng[31:16];
        @(posedge l_clk);
        trx_tx_valid_i0   <= 1'b0; trx_tx_valid_q0  <= 1'b0;
        repeat (16) @(posedge l_clk);
        #0.2;
        if (trx_tx_out_data_i0 !== prng[15:0] || trx_tx_out_data_q0 !== prng[31:16]) begin
          fail_msg($sformatf("SIM-21 tx_phy_en=0 bypass mismatch at sample %0d", k));
          break;
        end
      end
      @(posedge l_clk);
      trx_tx_enable_i0 <= 1'b0; trx_tx_enable_q0 <= 1'b0;

      // Asymmetric 0x800 mailbox isolation: decode stim2 into RX mailbox, write TX mailbox, verify RX unchanged
      trx_axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      trx_axi_write(12'h050, 32'h00001901, 4'hF, cyc);
      trx_clear_stats();
      for (int k = 0; k < N_STIM2; k++) begin
        trx_push_rx_sample(stim2_mem[k][31:16], stim2_mem[k][15:0]);
      end
      for (poll_it = 0; poll_it < 20; poll_it++) begin
        for (int k = 0; k < 64; k++) trx_push_rx_sample(16'sd0, 16'sd0);
        trx_axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-21 RX stim2 FCS_OK_CNT=%0d expected 1", rdata));
      trx_axi_write(12'h800, 32'hDEADBEEF, 4'hF, cyc);
      trx_axi_write(12'h804, 32'hCAFEBABE, 4'hF, cyc);
      trx_axi_read(12'h800, wgot, cyc);
      if (wgot !== stim2_psdu_mem[0]) fail_msg($sformatf("SIM-21 RX mailbox[0] corrupted: 0x%08x != 0x%08x", wgot, stim2_psdu_mem[0]));
      trx_axi_read(12'h804, wgot, cyc);
      if (wgot !== stim2_psdu_mem[1]) fail_msg($sformatf("SIM-21 RX mailbox[1] corrupted: 0x%08x != 0x%08x", wgot, stim2_psdu_mem[1]));

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-21 ofdm_trx_siso CSRs, W1P, bypass, asymmetric mailbox");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-22: On-FPGA ofdm_tx 6/24/54 Mbps -> HW RX + external refdec dumps
    // -----------------------------------------------------------------------
    begin
      g_errs = total_errors;
      trx_clear_stats();
      run_hw_tx_and_rx_loopback(4'hB, 100, 7'h00, 12'd1024, 12'd128, "dump_tx_6m.hex",  "SIM-22-6M");
      run_hw_tx_and_rx_loopback(4'h9, 200, 7'h2A, 12'd1536, 12'd96,  "dump_tx_24m.hex", "SIM-22-24M");
      run_hw_tx_and_rx_loopback(4'hC, 300, 7'h5D, 12'd1024, 12'd64,  "dump_tx_54m.hex", "SIM-22-54M");

      trx_axi_read(12'h098, rdata, cyc);
      if (rdata[31:16] !== 16'd1) fail_msg($sformatf("SIM-22 tx_pkt_done_cnt=%0d expected 1", rdata[31:16]));
      trx_clear_stats();
      trx_axi_read(12'h098, rdata, cyc);
      if (rdata[31:16] !== 16'd0) fail_msg($sformatf("SIM-22 STAT_CTRL[0] did not clear tx_pkt_done_cnt (%0d)", rdata[31:16]));
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-22 HW ofdm_tx 6/24/54 Mbps -> RX loopback & refdec dumps");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-23: Phase D2 256-QAM 72 Mbps RX + OFDM_CTRL[12] gating + SFO/CFO
    // -----------------------------------------------------------------------
    begin
      logic [31:0] iq72     [0:4095];
      logic [31:0] psdu72   [0:249];
      logic [31:0] wgot;
      logic signed [15:0] omega_got;
      int poll_it;

      g_errs = total_errors;
      $readmemh({tv_dir, "/stim_72m_1000b.mem"},      iq72,   0, 2895);
      $readmemh({tv_dir, "/stim_72m_1000b_psdu.mem"}, psdu72, 0, 249);

      // Part A: OFDM_CTRL[12] == 0 on ofdm_phy dut -> 72 Mbps (4'h5) must be rejected
      axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      axi_write(12'h050, 32'h00000901, 4'hF, cyc); // research_256qam_en=0
      clear_stats();
      dump_cnt = 0; early_vld = 0; late_vld = 0; first_tag_i = 16'd0;
      for (int k = 0; k < 2896; k++) begin
        push_rx_sample(iq72[k][31:16], iq72[k][15:0], 0, dump_cnt, first_tag_i, early_vld, late_vld, k, 0, 2896);
      end
      drive_idle_tail(256, 0, dump_cnt, first_tag_i, late_vld, 64);
      axi_read(12'h074, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-23A OFDM_CTRL[12]=0 LSIG_CNT=%0d expected 0", rdata));
      axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-23A OFDM_CTRL[12]=0 FCS_OK_CNT=%0d expected 0", rdata));

      // Part B: OFDM_CTRL[12] == 1 on dut_trx -> 72 Mbps 1000B decodes bit-exactly
      trx_axi_write(12'h058, 32'h00A00320, 4'hF, cyc);
      trx_axi_write(12'h050, 32'h00001901, 4'hF, cyc);
      trx_clear_stats();
      for (int k = 0; k < 2896; k++) trx_push_rx_sample(iq72[k][31:16], iq72[k][15:0]);
      for (poll_it = 0; poll_it < 24; poll_it++) begin
        for (int k = 0; k < 64; k++) trx_push_rx_sample(16'sd0, 16'sd0);
        trx_axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      trx_axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-23B 72M FCS_OK_CNT=%0d expected 1", rdata));
      trx_axi_read(12'h07C, rdata, cyc);
      if (rdata !== 32'd0) fail_msg($sformatf("SIM-23B 72M FCS_BAD_CNT=%0d expected 0", rdata));
      trx_axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'h5 || rdata[22:20] !== 3'd1 || rdata[11:0] !== 12'd1000) begin
        fail_msg($sformatf("SIM-23B 72M status=0x%08x expected fcs_ok=1 rc=0x5 avail=1 len=1000", rdata));
      end
      for (int w = 0; w < 250; w++) begin
        trx_axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== psdu72[w]) begin
          fail_msg($sformatf("SIM-23B 72M word[%0d]=0x%08x expected 0x%08x", w, wgot, psdu72[w]));
          break;
        end
      end

      // Part C: 72 Mbps 1000B with +50 ppm SFO + coupled CFO
      $readmemh({tv_dir, "/stim_72m_sfo_p50.mem"},      iq72,   0, 3007);
      $readmemh({tv_dir, "/stim_72m_sfo_p50_psdu.mem"}, psdu72, 0, 249);
      trx_clear_stats();
      for (int k = 0; k < 3008; k++) trx_push_rx_sample(iq72[k][31:16], iq72[k][15:0]);
      for (poll_it = 0; poll_it < 24; poll_it++) begin
        for (int k = 0; k < 64; k++) trx_push_rx_sample(16'sd0, 16'sd0);
        trx_axi_read(12'h078, rdata, cyc);
        if (rdata >= 32'd1) break;
      end
      trx_axi_read(12'h078, rdata, cyc);
      if (rdata !== 32'd1) fail_msg($sformatf("SIM-23C 72M+SFO FCS_OK_CNT=%0d expected 1", rdata));
      trx_axi_read(12'h084, rdata, cyc);
      if (rdata[31] !== 1'b1 || rdata[27:24] !== 4'h5 || rdata[11:0] !== 12'd1000) begin
        fail_msg($sformatf("SIM-23C 72M+SFO status=0x%08x expected fcs_ok=1 rc=0x5 len=1000", rdata));
      end
      for (int w = 0; w < 250; w++) begin
        trx_axi_read(12'h800 + (w * 4), wgot, cyc);
        if (wgot !== psdu72[w]) begin
          fail_msg($sformatf("SIM-23C 72M+SFO word[%0d]=0x%08x expected 0x%08x", w, wgot, psdu72[w]));
          break;
        end
      end
      trx_axi_read(12'h088, rdata, cyc);
      omega_got = $signed(rdata[15:0]);
      if (omega_got <= 16'sd2500) begin
        fail_msg($sformatf("SIM-23C 72M+SFO omega_q26=%0d expected > 2500", omega_got));
      end

      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-23 256-QAM 72 Mbps RX, OFDM_CTRL[12] gating & SFO");
    end

    // -----------------------------------------------------------------------
    // TC-OFDM-SIM-24: Full HW ofdm_tx 72 Mbps (256-QAM 1000B) -> HW RX + qam256_research dump
    // -----------------------------------------------------------------------
    begin
      g_errs = total_errors;
      trx_clear_stats();
      run_hw_tx_and_rx_loopback(4'h5, 1000, 7'h5D, 12'd1024, 12'd128, "dump_tx_72m.hex", "SIM-24-72M");
      trx_axi_write(12'h090, 32'h04005D24, 4'hF, cyc); // restore tx_phy_en=0
      wait_cdc();
      if (total_errors == g_errs) $display("PASS: TC-OFDM-SIM-24 HW ofdm_tx 72 Mbps 256-QAM -> HW RX & Octave dump");
    end

    if (total_errors == 0) begin
      $display("PASS: TC-OFDM-SIM-01..24 ALL GATES PASSED");
      $finish;
    end else begin
      $display("FAIL: total_errors=%0d", total_errors);
      $fatal(1, "Phase D1/D2 OFDM TRX simulation verification failed");
    end
  end

endmodule
