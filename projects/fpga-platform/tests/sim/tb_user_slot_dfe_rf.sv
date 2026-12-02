`timescale 1ns/1ps
// Tier-1 verification testbench for pipelined user_slot_dfe_rf (TC-SIM-01..05).
module tb_user_slot_dfe_rf;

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

  // 100 MHz AXI clock (10 ns period)
  always #5 s_axi_aclk = ~s_axi_aclk;
  // ~245.76 MHz l_clk (4.07 ns period) with freeze gate
  always #2.035 begin
    if (l_clk_enable) l_clk = ~l_clk;
  end

  user_slot_dfe_rf dut (.*);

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

  initial begin
    logic [31:0] rdata;
    int cyc;
    logic [31:0] prng;
    logic signed [11:0] rx_i12, rx_q12;
    longint sum_out_i, sum_out_q;
    int ac_val;
    int expected_tx_clips;
    logic signed [15:0] tx_s_i, tx_s_q, exp_tx_i, exp_tx_q;
    int sim02_errs, sim03_errs, sim04_errs, sim05_errs;
    int clip_errs;

    // Reset sequence
    repeat (10) @(posedge s_axi_aclk);
    s_axi_aresetn <= 1'b1;
    l_rst         <= 1'b0;
    wait_cdc();

    // -----------------------------------------------------------------------
    // TC-SIM-05: CSR defaults, RO immunity, SCRATCH RW & WSTRB
    // -----------------------------------------------------------------------
    sim05_errs = total_errors;
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg($sformatf("TC-SIM-05 MAGIC_ID=0x%08x", rdata));
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00010001) fail_msg($sformatf("TC-SIM-05 VERSION=0x%08x", rdata));
    axi_read(12'h00C, rdata, cyc);
    if (rdata !== 32'h00000083) fail_msg($sformatf("TC-SIM-05 CTRL default=0x%08x", rdata));
    axi_write(12'h000, 32'hDEADBEEF, 4'hF, cyc);
    axi_write(12'h004, 32'hCAFEBABE, 4'hF, cyc);
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg("TC-SIM-05 RO MAGIC_ID overwritten");
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00010001) fail_msg("TC-SIM-05 RO VERSION overwritten");
    axi_write(12'h008, 32'h12345678, 4'hF, cyc);
    axi_write(12'h008, 32'hAABB0000, 4'b1100, cyc);
    axi_read(12'h008, rdata, cyc);
    if (rdata !== 32'hAABB5678) fail_msg($sformatf("TC-SIM-05 WSTRB SCRATCH=0x%08x", rdata));
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("TC-SIM-05 STATUS l_clk_alive=0 (0x%08x)", rdata));
    if (total_errors == sim05_errs) $display("PASS: TC-SIM-05 CSR register defaults, RO immunity, WSTRB");

    // -----------------------------------------------------------------------
    // TC-SIM-02: Bypass bit-exactness @ 4-cycle sample interval (2R2T LVDS)
    // RX bypass has 4 l_clk cycles pipeline latency; TX bypass has 2 l_clk cycles.
    // -----------------------------------------------------------------------
    sim02_errs = total_errors;
    prng = 32'hA55A1337;
    for (int k = 0; k < 1024; k++) begin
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

      @(posedge l_clk); // +1: rx_s1, tx_s1 latched
      rx_in_valid_i0 <= 1'b0;
      rx_in_valid_q0 <= 1'b0;
      tx_valid_i0    <= 1'b0;
      tx_valid_q0    <= 1'b0;

      @(posedge l_clk); // +2: rx_s2 latched, tx_out updated
      #0.2;
      if (tx_out_data_i0 !== prng[15:0] || tx_out_data_q0 !== {prng[7:0], prng[31:24]}) begin
        fail_msg($sformatf("TC-SIM-02 TX bypass mismatch sample %0d", k));
      end

      @(posedge l_clk); // +3: rx_s3 latched
      @(posedge l_clk); // +4: rx_out updated
      #0.2;
      if (!rx_out_valid_i0 || !rx_out_valid_q0 ||
          rx_out_data_i0 !== {{4{rx_i12[11]}}, rx_i12} ||
          rx_out_data_q0 !== {{4{rx_q12[11]}}, rx_q12}) begin
        fail_msg($sformatf("TC-SIM-02 RX bypass mismatch sample %0d", k));
      end
    end
    @(posedge l_clk);
    rx_in_enable_i0 <= 1'b0; rx_in_enable_q0 <= 1'b0;
    tx_enable_i0    <= 1'b0; tx_enable_q0    <= 1'b0;
    if (total_errors == sim02_errs) $display("PASS: TC-SIM-02 Bypass bit-exactness (1024 I/Q samples RX+TX)");

    // -----------------------------------------------------------------------
    // TC-SIM-03: Pipelined DFE RX DC blocker + TX clipper + telemetry
    // -----------------------------------------------------------------------
    sim03_errs = total_errors;
    clear_stats();
    axi_write(12'h010, 32'h00002000, 4'hF, cyc); // TX_CLIP_THRESH = 8192
    axi_write(12'h00C, 32'h0000006C, 4'hF, cyc); // CTRL = shift 6, clip en, dc en, no bypass
    wait_cdc();

    sum_out_i = 0;
    sum_out_q = 0;
    clip_errs = 0;
    expected_tx_clips = 0;

    for (int k = 0; k < 2048; k++) begin
      ac_val = ((k & 4) != 0) ? 250 : -250;
      rx_i12 = 12'sd500 + ac_val[11:0];
      rx_q12 = -12'sd300 - ac_val[11:0];

      tx_s_i = $signed(((k % 65) - 32) * 500);
      tx_s_q = $signed(((32 - (k % 65))) * 500);
      exp_tx_i = (tx_s_i > 16'sd8192) ? 16'sd8192 : ((tx_s_i < -16'sd8192) ? -16'sd8192 : tx_s_i);
      exp_tx_q = (tx_s_q > 16'sd8192) ? 16'sd8192 : ((tx_s_q < -16'sd8192) ? -16'sd8192 : tx_s_q);
      if ((tx_s_i > 16'sd8192) || (tx_s_i < -16'sd8192) || (tx_s_q > 16'sd8192) || (tx_s_q < -16'sd8192)) begin
        expected_tx_clips++;
      end

      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= {{4{rx_i12[11]}}, rx_i12};
      rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= {{4{rx_q12[11]}}, rx_q12};
      tx_valid_i0    <= 1'b1; tx_in_data_i0 <= tx_s_i;
      tx_valid_q0    <= 1'b1; tx_in_data_q0 <= tx_s_q;

      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
      tx_valid_i0    <= 1'b0; tx_valid_q0    <= 1'b0;

      @(posedge l_clk); // +2: tx_out updated, dc_est pipeline advances
      #0.2;
      if ($signed(tx_out_data_i0) !== exp_tx_i || $signed(tx_out_data_q0) !== exp_tx_q) begin
        clip_errs++;
      end

      @(posedge l_clk); // +3: rx_s3 / dc_out latched
      @(posedge l_clk); // +4: rx_out updated
      #0.2;
      if (k >= 1024) begin
        sum_out_i += $signed(rx_out_data_i0[11:0]);
        sum_out_q += $signed(rx_out_data_q0[11:0]);
      end
    end

    wait_cdc();
    if (clip_errs != 0) fail_msg($sformatf("TC-SIM-03 TX clipper mismatches=%0d", clip_errs));
    if ((sum_out_i / 1024) > 5 || (sum_out_i / 1024) < -5 ||
        (sum_out_q / 1024) > 5 || (sum_out_q / 1024) < -5) begin
      fail_msg($sformatf("TC-SIM-03 residual DC too large meanI=%0d meanQ=%0d", sum_out_i/1024, sum_out_q/1024));
    end
    axi_read(12'h030, rdata, cyc); // RX_DC_EST (theoretical shift=6 square-wave ripple ~ +/-8 LSB)
    if ($signed(rdata[15:0]) < 490 || $signed(rdata[15:0]) > 510 ||
        $signed(rdata[31:16]) < -310 || $signed(rdata[31:16]) > -290) begin
      fail_msg($sformatf("TC-SIM-03 RX_DC_EST unexpected I=%0d Q=%0d", $signed(rdata[15:0]), $signed(rdata[31:16])));
    end
    axi_read(12'h02C, rdata, cyc); // TX_CLIP_CNT
    if (rdata !== expected_tx_clips) begin
      fail_msg($sformatf("TC-SIM-03 TX_CLIP_CNT=%0d expected=%0d", rdata, expected_tx_clips));
    end
    clear_stats();
    axi_read(12'h02C, rdata, cyc);
    if (rdata !== 32'd0) fail_msg($sformatf("TC-SIM-03 STAT_CTRL clear failed TX_CLIP_CNT=%0d", rdata));
    if (total_errors == sim03_errs) $display("PASS: TC-SIM-03 DFE RX DC blocker + TX clipper + telemetry");

    // -----------------------------------------------------------------------
    // TC-SIM-04: CDC clock-loss stress (freeze l_clk = 0 completely)
    // -----------------------------------------------------------------------
    sim04_errs = total_errors;
    l_clk_enable <= 1'b0;
    repeat (10) @(posedge s_axi_aclk);
    for (int t = 0; t < 10; t++) begin
      axi_write(12'h008, 32'hBEEF0000 + t, 4'hF, cyc);
      if (cyc > 6) fail_msg($sformatf("TC-SIM-04 write stalled cyc=%0d with l_clk stopped", cyc));
      axi_read(12'h008, rdata, cyc);
      if (cyc > 6 || rdata !== (32'hBEEF0000 + t)) fail_msg("TC-SIM-04 read failed with l_clk stopped");
      axi_read(12'h000, rdata, cyc);
      if (rdata !== 32'h44464531) fail_msg("TC-SIM-04 MAGIC_ID failed with l_clk stopped");
      axi_read(12'h020, rdata, cyc);
      if (^rdata === 1'bx) fail_msg("TC-SIM-04 X-prop on RX_PEAK with l_clk stopped");
    end
    l_clk_enable <= 1'b1;
    axi_read(12'h034, rdata, cyc);
    begin
      logic [31:0] before_cnt, after_cnt;
      before_cnt = rdata;
      for (int k = 0; k < 20; k++) begin
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= 16'sd123;
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0;
      end
      wait_cdc();
      axi_read(12'h034, after_cnt, cyc);
      if (after_cnt <= before_cnt) fail_msg("TC-SIM-04 telemetry failed to resume after l_clk recovery");
    end
    if (total_errors == sim04_errs) $display("PASS: TC-SIM-04 CDC clock-loss immunity and clean recovery");

    // Restore CTRL default before exit
    axi_write(12'h00C, 32'h00000083, 4'hF, cyc);
    wait_cdc();

    if (total_errors == 0) begin
      $display("PASS: TC-SIM-01..05 ALL GATES PASSED");
      $finish;
    end else begin
      $display("FAIL: total_errors=%0d", total_errors);
      $fatal(1, "Simulation verification failed");
    end
  end

endmodule
