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
  reg         l_clk_slow = 1'b0;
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
  // ~245.76 MHz fast l_clk (4.07 ns period) or 4 MHz slow l_clk (250 ns period)
  always begin
    if (l_clk_slow) #125;
    else #2.035;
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
    if (rdata !== 32'h00020101) fail_msg($sformatf("TC-SIM-05 VERSION=0x%08x", rdata));
    axi_read(12'h00C, rdata, cyc);
    if (rdata !== 32'h00000083) fail_msg($sformatf("TC-SIM-05 CTRL default=0x%08x", rdata));
    axi_write(12'h000, 32'hDEADBEEF, 4'hF, cyc);
    axi_write(12'h004, 32'hCAFEBABE, 4'hF, cyc);
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg("TC-SIM-05 RO MAGIC_ID overwritten");
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00020101) fail_msg("TC-SIM-05 RO VERSION overwritten");
    axi_write(12'h008, 32'h12345678, 4'hF, cyc);
    axi_write(12'h008, 32'hAABB0000, 4'b1100, cyc);
    axi_read(12'h008, rdata, cyc);
    if (rdata !== 32'hAABB5678) fail_msg($sformatf("TC-SIM-05 WSTRB SCRATCH=0x%08x", rdata));
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("TC-SIM-05 STATUS l_clk_alive=0 (0x%08x)", rdata));
    if (total_errors == sim05_errs) $display("PASS: TC-SIM-05 CSR register defaults, RO immunity, WSTRB");

    // -----------------------------------------------------------------------
    // TC-SIM-02: Bypass bit-exactness @ sample interval
    // RX bypass has 7 l_clk cycles pipeline latency; TX bypass has 17 l_clk cycles.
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

      @(posedge l_clk); // +1
      rx_in_valid_i0 <= 1'b0;
      rx_in_valid_q0 <= 1'b0;
      tx_valid_i0    <= 1'b0;
      tx_valid_q0    <= 1'b0;

      repeat (6) @(posedge l_clk); // +7: rx_out updated
      #0.2;
      if (!rx_out_valid_i0 || !rx_out_valid_q0 ||
          rx_out_data_i0 !== {{4{rx_i12[11]}}, rx_i12} ||
          rx_out_data_q0 !== {{4{rx_q12[11]}}, rx_q12}) begin
        fail_msg($sformatf("TC-SIM-02 RX bypass mismatch sample %0d", k));
      end

      repeat (10) @(posedge l_clk); // +17: tx_out updated
      #0.2;
      if (tx_out_data_i0 !== prng[15:0] || tx_out_data_q0 !== {prng[7:0], prng[31:24]}) begin
        fail_msg($sformatf("TC-SIM-02 TX bypass mismatch sample %0d got=(%04x,%04x)", k, tx_out_data_i0, tx_out_data_q0));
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

      repeat (6) @(posedge l_clk); // +7: rx_out updated
      #0.2;
      if (k >= 1024) begin
        sum_out_i += $signed(rx_out_data_i0[11:0]);
        sum_out_q += $signed(rx_out_data_q0[11:0]);
      end

      repeat (10) @(posedge l_clk); // +17: tx_out updated
      #0.2;
      if ($signed(tx_out_data_i0) !== exp_tx_i || $signed(tx_out_data_q0) !== exp_tx_q) begin
        clip_errs++;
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
    // Watchdog self-clearing check: hold l_clk stopped for 550 s_axi_aclk cycles -> l_clk_alive=0
    repeat (550) @(posedge s_axi_aclk);
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b0) fail_msg($sformatf("TC-SIM-04 sticky l_clk_alive=1 with l_clk stopped (0x%08x)", rdata));
    l_clk_enable <= 1'b1;
    wait_cdc();
    axi_read(12'h01C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("TC-SIM-04 l_clk_alive failed to recover after l_clk resume (0x%08x)", rdata));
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
    // l_rst resync check: even number of writes so cfg_req_tog_reg returns to 0, then pulse l_rst
    axi_write(12'h010, 32'h00001800, 4'hF, cyc);
    wait_cdc();
    axi_write(12'h00C, 32'h00000089, 4'hF, cyc); // TX_BYPASS=0, TX_CLIP_EN=1, RX_BYPASS=1
    wait_cdc();
    @(posedge l_clk); l_rst <= 1'b1;
    repeat (4) @(posedge l_clk);
    @(posedge l_clk); l_rst <= 1'b0;
    wait_cdc();
    @(posedge l_clk);
    tx_valid_i0 <= 1'b1; tx_in_data_i0 <= 16'sd20000;
    tx_valid_q0 <= 1'b1; tx_in_data_q0 <= -16'sd20000;
    @(posedge l_clk);
    tx_valid_i0 <= 1'b0; tx_valid_q0 <= 1'b0;
    repeat (16) @(posedge l_clk);
    #0.2;
    if ($signed(tx_out_data_i0) !== 16'sd6144 || $signed(tx_out_data_q0) !== -16'sd6144) begin
      fail_msg($sformatf("TC-SIM-04 l_rst broke lclk_* config sync out=(%0d,%0d)",
                         $signed(tx_out_data_i0), $signed(tx_out_data_q0)));
    end
    if (total_errors == sim04_errs) $display("PASS: TC-SIM-04 CDC clock-loss immunity and clean recovery");

    // -----------------------------------------------------------------------
    // TC-SIM-04b: Slow l_clk (4 MHz) vs 100 MHz AXI closed-loop CDC stress
    // Rapid back-to-back writes must coalesce and deliver cleanly without drops.
    // -----------------------------------------------------------------------
    begin
      int sim04b_errs;
      sim04b_errs = total_errors;
      l_clk_slow <= 1'b1;
      repeat (4) @(posedge l_clk);

      // Issue 8 back-to-back AXI writes while l_clk is 25x slower than s_axi_aclk
      axi_write(12'h010, 32'h00001234, 4'hF, cyc);
      axi_write(12'h010, 32'h00002468, 4'hF, cyc);
      axi_write(12'h010, 32'h0000369C, 4'hF, cyc);
      axi_write(12'h044, 32'h01004200, 4'hF, cyc);
      axi_write(12'h048, 32'h00003E00, 4'hF, cyc);
      axi_write(12'h04C, 32'h00000200, 4'hF, cyc);
      axi_write(12'h00C, 32'h00000089, 4'hF, cyc); // TX clipper ON @ 0x369C
      axi_write(12'h018, 32'h00000001, 4'hF, cyc); // STAT_CTRL clear

      // Wait up to 40 slow l_clk edges for closed-loop handshake to drain
      repeat (20) @(posedge l_clk);
      axi_read(12'h01C, rdata, cyc);
      if (rdata[6] !== 1'b0) fail_msg($sformatf("TC-SIM-04b cfg_busy stayed high STATUS=0x%08x", rdata));

      // Drive > 0x369C TX sample on slow clock and verify clamp occurred at 0x369C
      @(posedge l_clk);
      tx_valid_i0 <= 1'b1; tx_in_data_i0 <= 16'sd25000;
      tx_valid_q0 <= 1'b1; tx_in_data_q0 <= -16'sd25000;
      @(posedge l_clk);
      tx_valid_i0 <= 1'b0; tx_valid_q0 <= 1'b0;
      repeat (16) @(posedge l_clk); // +17: tx_out updated
      #1.0;
      if ($signed(tx_out_data_i0) !== 16'sd13980 || $signed(tx_out_data_q0) !== -16'sd13980) begin
        fail_msg($sformatf("TC-SIM-04b slow-lclk lost TX_CLIP_THRESH/CTRL out=(%0d,%0d)",
                           $signed(tx_out_data_i0), $signed(tx_out_data_q0)));
      end

      l_clk_slow <= 1'b0;
      repeat (10) @(posedge l_clk);
      if (total_errors == sim04b_errs) $display("PASS: TC-SIM-04b Slow-lclk (4 MHz) closed-loop AXI CDC");
    end

    // -----------------------------------------------------------------------
    // TC-SIM-06: TX Burst Envelope Ramp (TX_GATE_EN=1, TX_RAMP_STEP=512)
    // -----------------------------------------------------------------------
    begin
      int sim06_errs;
      int prev_abs, cur_abs;
      sim06_errs = total_errors;
      axi_write(12'h04C, 32'h00000200, 4'hF, cyc); // step = 512 (32 samples ramp)
      axi_write(12'h00C, 32'h00000C81, 4'hF, cyc); // TX_BYPASS=0, TX_GATE_EN=1, TX_BURST_MUTE=1, RX_BYPASS=1
      wait_cdc();

      prev_abs = 32767;
      for (int k = 0; k < 48; k++) begin
        @(posedge l_clk);
        tx_valid_i0 <= 1'b1; tx_in_data_i0 <= 16'sd16000;
        tx_valid_q0 <= 1'b1; tx_in_data_q0 <= 16'sd0;
        @(posedge l_clk);
        tx_valid_i0 <= 1'b0; tx_valid_q0 <= 1'b0;
        repeat (16) @(posedge l_clk); // +17: tx_out updated
        #0.2;
        cur_abs = $signed(tx_out_data_i0);
        if (cur_abs > prev_abs || cur_abs < 0) begin
          fail_msg($sformatf("TC-SIM-06 non-monotonic ramp down k=%0d prev=%0d cur=%0d", k, prev_abs, cur_abs));
        end
        if (k >= 35 && (tx_out_data_i0 !== 16'sd0 || tx_out_data_q0 !== 16'sd0)) begin
          fail_msg($sformatf("TC-SIM-06 mute leakage k=%0d out=(%0d,%0d)", k, $signed(tx_out_data_i0), $signed(tx_out_data_q0)));
        end
        prev_abs = cur_abs;
      end

      // Unmute and confirm monotonic ramp back up to 16000
      axi_write(12'h00C, 32'h00000481, 4'hF, cyc); // TX_BURST_MUTE=0
      wait_cdc();
      prev_abs = 0;
      for (int k = 0; k < 48; k++) begin
        @(posedge l_clk);
        tx_valid_i0 <= 1'b1; tx_in_data_i0 <= 16'sd16000;
        tx_valid_q0 <= 1'b1; tx_in_data_q0 <= 16'sd0;
        @(posedge l_clk);
        tx_valid_i0 <= 1'b0; tx_valid_q0 <= 1'b0;
        repeat (16) @(posedge l_clk); // +17: tx_out updated
        #0.2;
        cur_abs = $signed(tx_out_data_i0);
        if (cur_abs < prev_abs) begin
          fail_msg($sformatf("TC-SIM-06 non-monotonic ramp up k=%0d prev=%0d cur=%0d", k, prev_abs, cur_abs));
        end
        if (k >= 35 && cur_abs !== 16000) begin
          fail_msg($sformatf("TC-SIM-06 unmute did not return to 16000 (k=%0d got=%0d)", k, cur_abs));
        end
        prev_abs = cur_abs;
      end
      if (total_errors == sim06_errs) $display("PASS: TC-SIM-06 TX Burst Envelope Ramp (zero mute leakage + monotonic)");
    end

    // -----------------------------------------------------------------------
    // TC-SIM-07: RX 2x2 IQ Imbalance Compensator (DFT image suppression)
    // Inject signal with gain_i=1.15, gain_q=0.88, phi=7 deg; apply inverse Q2.14.
    // -----------------------------------------------------------------------
    begin
      int sim07_errs;
      real theta, rx_i_f, rx_q_f;
      real pos_re, pos_im, neg_re, neg_im, p_sig, p_img_off, p_img_on, irr_off_db, irr_on_db;
      int inv_gi, inv_gq, inv_pc;
      sim07_errs = total_errors;

      // Mode A: RX_IQ_EN=0 (bypass IQ comp)
      axi_write(12'h00C, 32'h00000083, 4'hF, cyc);
      wait_cdc();
      pos_re = 0.0; pos_im = 0.0; neg_re = 0.0; neg_im = 0.0;
      for (int k = 0; k < 256; k++) begin
        theta = 2.0 * 3.141592653589793 * 13.0 * k / 256.0;
        // Imbalanced RX tone: I = 800*1.15*cos(w), Q = 800*0.88*sin(w + 7 deg)
        rx_i_f = 800.0 * 1.15 * $cos(theta);
        rx_q_f = 800.0 * 0.88 * $sin(theta + 0.122173);
        rx_i12 = $rtoi(rx_i_f);
        rx_q12 = $rtoi(rx_q_f);
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= {{4{rx_i12[11]}}, rx_i12};
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= {{4{rx_q12[11]}}, rx_q12};
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        repeat (6) @(posedge l_clk);
        #0.2;
        if (k >= 0) begin
          real oi, oq, c, s_v;
          oi = $itor($signed(rx_out_data_i0[11:0]));
          oq = $itor($signed(rx_out_data_q0[11:0]));
          c = $cos(theta); s_v = $sin(theta);
          pos_re += oi * c + oq * s_v;
          pos_im += oq * c - oi * s_v;
          neg_re += oi * c - oq * s_v;
          neg_im += oq * c + oi * s_v;
        end
      end
      p_sig = pos_re * pos_re + pos_im * pos_im;
      p_img_off = neg_re * neg_re + neg_im * neg_im;
      irr_off_db = 10.0 * $log10(p_sig / (p_img_off + 1e-12));

      // Mode B: RX_IQ_EN=1 with analytical inverse Q2.14 matrix
      // I_in = g_i * cos(w), Q_in = g_q * (sin(w)*cos(p) + cos(w)*sin(p))
      // Out_i = I_in / g_i -> gain_i = round(16384 / 1.15) = 14247 (0x37A7)
      // Out_q = (Q_in / (g_q*cos(p))) - (I_in * tan(p) / g_i)
      //   gain_q = round(16384 / (0.88 * cos(7 deg))) = 18758 (0x4946)
      //   phase_c = round(-16384 * tan(7 deg) / 1.15) = -1749 (0xF92B)
      inv_gi = 14247;
      inv_gq = 18758;
      inv_pc = -1749;
      axi_write(12'h044, {inv_pc[15:0], inv_gi[15:0]}, 4'hF, cyc);
      axi_write(12'h048, {16'd0, inv_gq[15:0]}, 4'hF, cyc);
      axi_write(12'h00C, 32'h00000182, 4'hF, cyc); // RX_BYPASS=0, RX_IQ_EN=1, TX_BYPASS=1
      wait_cdc();

      pos_re = 0.0; pos_im = 0.0; neg_re = 0.0; neg_im = 0.0;
      for (int k = 0; k < 256; k++) begin
        theta = 2.0 * 3.141592653589793 * 13.0 * k / 256.0;
        rx_i_f = 800.0 * 1.15 * $cos(theta);
        rx_q_f = 800.0 * 0.88 * $sin(theta + 0.122173);
        rx_i12 = $rtoi(rx_i_f);
        rx_q12 = $rtoi(rx_q_f);
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= {{4{rx_i12[11]}}, rx_i12};
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= {{4{rx_q12[11]}}, rx_q12};
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        repeat (6) @(posedge l_clk);
        #0.2;
        begin
          real oi, oq, c, s_v;
          oi = $itor($signed(rx_out_data_i0[11:0]));
          oq = $itor($signed(rx_out_data_q0[11:0]));
          c = $cos(theta); s_v = $sin(theta);
          pos_re += oi * c + oq * s_v;
          pos_im += oq * c - oi * s_v;
          neg_re += oi * c - oq * s_v;
          neg_im += oq * c + oi * s_v;
        end
      end
      p_sig = pos_re * pos_re + pos_im * pos_im;
      p_img_on = neg_re * neg_re + neg_im * neg_im;
      irr_on_db = 10.0 * $log10(p_sig / (p_img_on + 1e-12));
      $display("INFO: TC-SIM-07 IRR OFF=%.1f dB -> ON=%.1f dB (gain=+%.1f dB)",
               irr_off_db, irr_on_db, irr_on_db - irr_off_db);
      if ((irr_on_db - irr_off_db) < 25.0) begin
        fail_msg($sformatf("TC-SIM-07 insufficient IQ image rejection delta=%.1f dB", irr_on_db - irr_off_db));
      end
      if (total_errors == sim07_errs) $display("PASS: TC-SIM-07 RX 2x2 IQ Imbalance Compensator");
    end

    // -----------------------------------------------------------------------
    // TC-SIM-08: TX Polar Vector CFR + RX_PWR_AVG / TX_PWR_AVG Telemetry
    // Drive 20000-mag rotating phasor with thresh=8192 (0x2000) & RX 600+j800
    // -----------------------------------------------------------------------
    begin
      int sim08_errs;
      real th, mag_out, ph_in, ph_out, ph_err, max_ph_err, max_mag_err;
      real exp_rx_pwr, exp_tx_pwr, rel_rx, rel_tx;
      sim08_errs = total_errors;
      clear_stats();
      axi_write(12'h010, 32'h00002000, 4'hF, cyc); // TX_CLIP_THRESH = 8192
      axi_write(12'h00C, 32'h00000289, 4'hF, cyc); // TX_BYPASS=0, TX_CLIP_EN=1, TX_CFR_MODE=1, RX_BYPASS=1
      wait_cdc();

      max_ph_err = 0.0;
      max_mag_err = 0.0;
      for (int k = 0; k < 1024; k++) begin
        th = 2.0 * 3.141592653589793 * k / 128.0;
        tx_s_i = $rtoi(20000.0 * $cos(th));
        tx_s_q = $rtoi(20000.0 * $sin(th));
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b1; rx_in_data_i0 <= 16'sd600;
        rx_in_valid_q0 <= 1'b1; rx_in_data_q0 <= 16'sd800;
        tx_valid_i0    <= 1'b1; tx_in_data_i0 <= tx_s_i;
        tx_valid_q0    <= 1'b1; tx_in_data_q0 <= tx_s_q;
        @(posedge l_clk);
        rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
        tx_valid_i0    <= 1'b0; tx_valid_q0    <= 1'b0;
        repeat (16) @(posedge l_clk); // +17: tx_out updated (RX+PWR also settled)
        #0.2;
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
        begin
          real me;
          me = (mag_out - 8192.0) / 8192.0;
          if (me < 0.0) me = -me;
          if (me > max_mag_err) max_mag_err = me;
        end
      end

      wait_cdc();
      exp_rx_pwr = 600.0 * 600.0 + 800.0 * 800.0; // 1,000,000
      exp_tx_pwr = (8192.0 / 16.0) * (8192.0 / 16.0); // 512^2 = 262,144
      axi_read(12'h03C, rdata, cyc); // RX_PWR_AVG
      rel_rx = ($itor(rdata) - exp_rx_pwr) / exp_rx_pwr;
      if (rel_rx < 0.0) rel_rx = -rel_rx;
      if (rel_rx > 0.03) fail_msg($sformatf("TC-SIM-08 RX_PWR_AVG=%0d expected=%0d", rdata, $rtoi(exp_rx_pwr)));

      axi_read(12'h040, rdata, cyc); // TX_PWR_AVG
      rel_tx = ($itor(rdata) - exp_tx_pwr) / exp_tx_pwr;
      if (rel_tx < 0.0) rel_tx = -rel_tx;
      if (rel_tx > 0.05) fail_msg($sformatf("TC-SIM-08 TX_PWR_AVG=%0d expected~%0d", rdata, $rtoi(exp_tx_pwr)));

      $display("INFO: TC-SIM-08 Polar CFR max_mag_err=%.2f%% max_ph_err=%.3f deg RX_PWR=%0d TX_PWR=%0d",
               max_mag_err * 100.0, max_ph_err, $rtoi(exp_rx_pwr * (1.0 - rel_rx)), rdata);
      if (max_mag_err > 0.04) fail_msg($sformatf("TC-SIM-08 Polar CFR mag err %.2f%% > 4%%", max_mag_err * 100.0));
      if (max_ph_err > 0.20)  fail_msg($sformatf("TC-SIM-08 Polar CFR phase err %.3f deg > 0.2 deg", max_ph_err));
      if (total_errors == sim08_errs) $display("PASS: TC-SIM-08 TX Polar Vector CFR & Power Telemetry");
    end

    // Restore CTRL default before exit
    axi_write(12'h00C, 32'h00000083, 4'hF, cyc);
    wait_cdc();

    if (total_errors == 0) begin
      $display("PASS: TC-SIM-01..08 ALL GATES PASSED");
      $finish;
    end else begin
      $display("FAIL: total_errors=%0d", total_errors);
      $fatal(1, "Simulation verification failed");
    end
  end

endmodule
