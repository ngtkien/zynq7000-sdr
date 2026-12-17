`timescale 1ns/1ps
// Tier-1 verification testbench for user_slot_sa_fft (TC-SA-01..04).
module tb_user_slot_sa_fft;

  reg         s_axi_aclk = 1'b0;
  reg         s_axi_aresetn = 1'b0;
  reg  [16:0] s_axi_awaddr = 17'd0;
  reg         s_axi_awvalid = 1'b0;
  wire        s_axi_awready;
  reg  [31:0] s_axi_wdata = 32'd0;
  reg  [3:0]  s_axi_wstrb = 4'd0;
  reg         s_axi_wvalid = 1'b0;
  wire        s_axi_wready;
  wire [1:0]  s_axi_bresp;
  wire        s_axi_bvalid;
  reg         s_axi_bready = 1'b0;
  reg  [16:0] s_axi_araddr = 17'd0;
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

  always #5 s_axi_aclk = ~s_axi_aclk;
  always begin
    #2.035;
    if (l_clk_enable) l_clk = ~l_clk;
  end

  user_slot_sa_fft dut (.*);

  int total_errors = 0;

  task automatic fail_msg(input string msg);
    begin
      $display("FAIL: %s @ %0t", msg, $time);
      total_errors++;
    end
  endtask

  task automatic axi_write(input [16:0] addr, input [31:0] data, input [3:0] strb = 4'hF, output int cycles);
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
      if (!s_axi_bvalid || s_axi_bresp !== 2'b00)
        fail_msg($sformatf("axi_write timeout/bad bresp addr=0x%05x", addr));
      @(posedge s_axi_aclk);
      s_axi_bready <= 1'b0;
    end
  endtask

  task automatic axi_read(input [16:0] addr, output [31:0] data, output int cycles);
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
      if (!s_axi_rvalid || s_axi_rresp !== 2'b00 || (^s_axi_rdata === 1'bx))
        fail_msg($sformatf("axi_read error/X addr=0x%05x data=0x%08x", addr, s_axi_rdata));
      @(posedge s_axi_aclk);
      s_axi_rready <= 1'b0;
    end
  endtask

  function automatic int i16(input [15:0] v);
    i16 = $signed(v);
  endfunction

  initial begin
    logic [31:0] rdata, seq, bank, trig_bin;
    logic [31:0] seq_before;
    logic        bank_before;
    int cyc, waits;
    logic [31:0] prng;
    logic signed [11:0] rx_i12, rx_q12;
    logic signed [15:0] rx_s_i, rx_s_q;
    real theta, amp, db_peak, db_far, expected_db;
    int peak_bin, word_addr, w0, w1;
    int sim_errs;

    repeat (10) @(posedge s_axi_aclk);
    s_axi_aresetn <= 1'b1;
    l_rst         <= 1'b0;
    repeat (8) @(posedge s_axi_aclk);

    // ------------------------------------------------------------------
    // TC-SA-01: CSR identity and defaults
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    axi_read(17'h00000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg($sformatf("TC-SA-01 MAGIC=0x%08x", rdata));
    axi_read(17'h00004, rdata, cyc);
    if (rdata !== 32'h0001000A) fail_msg($sformatf("TC-SA-01 VERSION=0x%08x", rdata));
    axi_read(17'h00008, rdata, cyc);
    if (rdata !== 32'h00000001) fail_msg($sformatf("TC-SA-01 CTRL=0x%08x", rdata));
    axi_read(17'h00014, rdata, cyc);
    if (rdata !== 32'd4) fail_msg($sformatf("TC-SA-01 DECIM=%0d", rdata));
    axi_read(17'h00018, rdata, cyc);
    if (rdata !== 32'h000000C1) fail_msg($sformatf("TC-SA-01 FFT_CFG=0x%08x", rdata));
    axi_read(17'h0000C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("TC-SA-01 l_clk_alive=0 STATUS=0x%08x", rdata));
    axi_write(17'h00000, 32'hDEADBEEF, 4'hF, cyc);
    axi_read(17'h00000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg("TC-SA-01 MAGIC overwritten");
    if (total_errors == sim_errs) $display("PASS: TC-SA-01 CSR identity and defaults");

    // ------------------------------------------------------------------
    // TC-SA-02: RX pass-through bit-exactness (1-cycle latency)
    // ------------------------------------------------------------------
    sim_errs = total_errors;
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
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b0;
      rx_in_valid_q0 <= 1'b0;
      #0.2;
      if (!rx_out_valid_i0 || !rx_out_valid_q0 ||
          rx_out_data_i0 !== {{4{rx_i12[11]}}, rx_i12} ||
          rx_out_data_q0 !== {{4{rx_q12[11]}}, rx_q12}) begin
        fail_msg($sformatf("TC-SA-02 pass-through mismatch sample %0d", k));
      end
    end
    if (total_errors == sim_errs) $display("PASS: TC-SA-02 RX pass-through bit-exact");

    // ------------------------------------------------------------------
    // TC-SA-03: 4096-pt FFT tone -> spectrum frame (DDC+FFT+log, R=4)
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    axi_write(17'h00014, 32'd2, 4'hF, cyc);          // DECIM = log2(4)
    axi_write(17'h00018, 32'h000000C1, 4'hF, cyc);   // 4096-pt, Hann
    axi_write(17'h00008, 32'h00000005, 4'hF, cyc);   // bypass + SA enable
    repeat (12) @(posedge s_axi_aclk);

    amp = 500.0;
    for (int n = 0; n < 16384; n++) begin
      theta = 2.0 * 3.141592653589793 * 256.0 * n / 16384.0;
      rx_s_i = $rtoi(amp * $cos(theta));
      rx_s_q = $rtoi(amp * $sin(theta));
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b1;
      rx_in_enable_i0 <= 1'b1;
      rx_in_data_i0   <= rx_s_i;
      rx_in_valid_q0  <= 1'b1;
      rx_in_enable_q0 <= 1'b1;
      rx_in_data_q0   <= rx_s_q;
    end
    @(posedge l_clk);
    rx_in_valid_i0 <= 1'b0;
    rx_in_valid_q0 <= 1'b0;
    // Wait for the first committed frame
    seq = 32'd0;
    waits = 0;
    while (seq == 32'd0 && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == 32'd0) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    if (seq == 32'd0) fail_msg("TC-SA-03 no spectrum frame committed");

    axi_read(17'h00030, rdata, cyc);
    peak_bin = rdata[15:0];
    if (peak_bin != 256) fail_msg($sformatf("TC-SA-03 peak bin=%0d expected 256", peak_bin));

    axi_read(17'h0002C, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    $display("INFO: TC-SA-03 peak bin=%0d level=%.2f dBFS", peak_bin, db_peak);
    expected_db = 20.0 * $log10(amp * 16.0 * 0.5 * 0.98 / 32768.0);
    if (db_peak > expected_db + 2.5 || db_peak < expected_db - 3.5)
      fail_msg($sformatf("TC-SA-03 peak level %.2f dBFS, expected ~%.2f", db_peak, expected_db));

    axi_read(17'h0003C, rdata, cyc);
    bank = rdata;
    if (bank > 1) fail_msg($sformatf("TC-SA-03 BANK=%0d", bank));
    word_addr = 17'h10000 + (bank ? 17'h08000 : 17'h00000) + 256*4;
    axi_read(word_addr, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    if (db_peak > expected_db + 2.5 || db_peak < expected_db - 3.5)
      fail_msg($sformatf("TC-SA-03 bin[256] readback %.2f dBFS", db_peak));

    word_addr = 17'h10000 + (bank ? 17'h08000 : 17'h00000) + 1000*4;
    axi_read(word_addr, rdata, cyc);
    db_far = i16(rdata[15:0]) / 100.0;
    $display("INFO: TC-SA-03 far bin 1000 level=%.2f dBFS", db_far);
    if (db_far > db_peak - 30.0)
      fail_msg($sformatf("TC-SA-03 insufficient dynamic range: far=%.2f peak=%.2f", db_far, db_peak));
    if (total_errors == sim_errs) $display("PASS: TC-SA-03 DDC+FFT tone frame and banked buffer");

    // ------------------------------------------------------------------
    // TC-SA-05: rectangular window, second frame, bank ping-pong flip
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    axi_read(17'h00034, seq, cyc);
    seq_before = seq;
    axi_read(17'h0003C, rdata, cyc);
    bank_before = rdata[0];
    axi_write(17'h00018, 32'h000000C0, 4'hF, cyc);   // 4096-pt, rectangular
    axi_write(17'h00008, 32'h00000005, 4'hF, cyc);
    repeat (12) @(posedge s_axi_aclk);

    for (int n = 0; n < 16384; n++) begin
      theta = 2.0 * 3.141592653589793 * 256.0 * n / 16384.0;
      rx_s_i = $rtoi(amp * $cos(theta));
      rx_s_q = $rtoi(amp * $sin(theta));
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b1;
      rx_in_enable_i0 <= 1'b1;
      rx_in_data_i0   <= rx_s_i;
      rx_in_valid_q0  <= 1'b1;
      rx_in_enable_q0 <= 1'b1;
      rx_in_data_q0   <= rx_s_q;
    end
    @(posedge l_clk);
    rx_in_valid_i0 <= 1'b0;
    rx_in_valid_q0 <= 1'b0;

    waits = 0;
    seq = seq_before;
    while (seq == seq_before && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == seq_before) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    if (seq == seq_before) fail_msg("TC-SA-05 second frame not committed");
    axi_read(17'h0002C, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    $display("INFO: TC-SA-05 rect-window peak=%.2f dBFS", db_peak);
    if (db_peak > -11.0 || db_peak < -14.5)
      fail_msg($sformatf("TC-SA-05 rect peak %.2f dBFS (expect ~-12.5)", db_peak));
    axi_read(17'h0003C, rdata, cyc);
    if (rdata[0] == bank_before)
      fail_msg($sformatf("TC-SA-05 bank did not flip (still %0d)", bank_before));
    if (total_errors == sim_errs) $display("PASS: TC-SA-05 rect window + bank ping-pong");

    // ------------------------------------------------------------------
    // TC-SA-06: PL max-hold trace (tone persists across a silent frame)
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    axi_read(17'h00034, seq, cyc);
    seq_before = seq;
    axi_write(17'h00018, 32'h000000C1, 4'hF, cyc);   // Hann, 4096
    axi_write(17'h00054, 32'h00000003, 4'hF, cyc);   // hold on + clear
    axi_write(17'h00008, 32'h00000005, 4'hF, cyc);
    repeat (12) @(posedge s_axi_aclk);

    for (int n = 0; n < 16384; n++) begin
      theta = 2.0 * 3.141592653589793 * 256.0 * n / 16384.0;
      rx_s_i = $rtoi(amp * $cos(theta));
      rx_s_q = $rtoi(amp * $sin(theta));
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= rx_s_i;
      rx_in_valid_q0 <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= rx_s_q;
    end
    @(posedge l_clk);
    waits = 0;
    seq = seq_before;
    while (seq == seq_before && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == seq_before) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    if (seq == seq_before) fail_msg("TC-SA-06 tone frame not committed");
    axi_read(17'h00030, rdata, cyc);
    if (rdata[15:0] != 256) fail_msg($sformatf("TC-SA-06 tone peak bin=%0d", rdata[15:0]));

    // Silent frame: the held trace must keep the tone
    seq_before = seq;
    for (int n = 0; n < 16384; n++) begin
      rx_s_i = 16'sd0; rx_s_q = 16'sd0;
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= rx_s_i;
      rx_in_valid_q0 <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= rx_s_q;
    end
    @(posedge l_clk);
    waits = 0;
    seq = seq_before;
    while (seq == seq_before && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == seq_before) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    if (seq == seq_before) fail_msg("TC-SA-06 silent frame not committed");
    axi_read(17'h0003C, rdata, cyc);
    bank = rdata[0];
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + 256*4, rdata, cyc);
    db_far = i16(rdata[15:0]) / 100.0;
    if (db_far > -16.5 || db_far < -20.5)
      fail_msg($sformatf("TC-SA-06 held bin 256 level %.2f dBFS", db_far));

    // Clear the hold and verify a silent frame falls to the floor
    seq_before = seq;
    axi_write(17'h00054, 32'h00000003, 4'hF, cyc);   // hold on + clear
    for (int n = 0; n < 16384; n++) begin
      rx_s_i = 16'sd0; rx_s_q = 16'sd0;
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= rx_s_i;
      rx_in_valid_q0 <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= rx_s_q;
    end
    @(posedge l_clk);
    waits = 0;
    seq = seq_before;
    while (seq == seq_before && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == seq_before) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    axi_read(17'h0003C, rdata, cyc);
    bank = rdata[0];
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + 256*4, rdata, cyc);
    db_far = i16(rdata[15:0]) / 100.0;
    if (db_far > -200.0) fail_msg($sformatf("TC-SA-06 clear failed, bin 256 %.2f dBFS", db_far));
    axi_write(17'h00054, 32'h00000000, 4'hF, cyc);   // hold off
    if (total_errors == sim_errs) $display("PASS: TC-SA-06 PL max-hold trace");

    // ------------------------------------------------------------------
    // TC-SA-07: PL zero-span power trace (DC input, DECIM=3/deem=4)
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    axi_read(17'h00034, seq, cyc);
    seq_before = seq;
    axi_write(17'h00014, 32'd3, 4'hF, cyc);          // DECIM = log2(8)
    axi_write(17'h00018, 32'h000000C1, 4'hF, cyc);
    axi_write(17'h00008, 32'h00000005, 4'hF, cyc);
    axi_write(17'h0001C, 32'hEC780001, 4'hF, cyc);   // trig: -50 dBFS, rising, on
    axi_write(17'h00058, 32'h00000401, 4'hF, cyc);   // deem=4 (16), zero-span on
    repeat (24) @(posedge s_axi_aclk);

    // Low (zero power) for 512 power samples, then DC 500 (ADC FS/4) -> rising crossing
    for (int n = 0; n < 65536; n++) begin
      rx_s_i = 16'sd0;
      rx_s_q = 16'sd0;
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= rx_s_i;
      rx_in_valid_q0 <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= rx_s_q;
    end
    for (int n = 0; n < 530000; n++) begin
      rx_s_i = 16'sd500;
      rx_s_q = 16'sd0;
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= rx_s_i;
      rx_in_valid_q0 <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= rx_s_q;
    end

    waits = 0;
    seq = seq_before;
    while (seq == seq_before && waits < 400000) begin
      axi_read(17'h00034, seq, cyc);
      if (seq == seq_before) repeat (20) @(posedge s_axi_aclk);
      waits += 20;
    end
    if (seq == seq_before) fail_msg("TC-SA-07 zero-span frame not committed");
    axi_read(17'h0000C, rdata, cyc);
    if (!rdata[3]) fail_msg("TC-SA-07 STATUS zero-span frame flag not set");
    axi_read(17'h00050, rdata, cyc);
    $display("INFO: TC-SA-07 trigger bin=%0d", rdata);
    if (rdata == 32'hFFFFFFFF || rdata == 32'd0 || rdata > 32'd4095)
      fail_msg($sformatf("TC-SA-07 trigger bin=%0d", rdata));
    trig_bin = rdata[11:0];
    axi_read(17'h0001C, rdata, cyc);
    if (rdata !== 32'hEC780001) fail_msg($sformatf("TC-SA-07 TRIG_CFG readback 0x%08x", rdata));
    axi_read(17'h0003C, rdata, cyc);
    bank = rdata[0];
    // Trigger bin must be the first sample above the -50 dBFS level
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + trig_bin*4, rdata, cyc);
    if (i16(rdata[15:0]) < -5000)
      fail_msg($sformatf("TC-SA-07 trigger bin %0d level %0d", trig_bin, i16(rdata[15:0])));
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + (trig_bin - 1)*4, rdata, cyc);
    if (i16(rdata[15:0]) >= -5000)
      fail_msg($sformatf("TC-SA-07 previous bin level %0d", i16(rdata[15:0])));
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + 1500*4, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    $display("INFO: TC-SA-07 zero-span steady bin=%.2f dBFS (expect ~-12.3)", db_peak);
    if (db_peak > -10.5 || db_peak < -14.5)
      fail_msg($sformatf("TC-SA-07 zero-span power %.2f dBFS", db_peak));
    axi_write(17'h00058, 32'h00000000, 4'hF, cyc);   // zero-span off
    axi_write(17'h00014, 32'd2, 4'hF, cyc);          // restore DECIM
    repeat (24) @(posedge s_axi_aclk);
    if (total_errors == sim_errs) $display("PASS: TC-SA-07 PL zero-span power trace");

    // ------------------------------------------------------------------
    // TC-SA-04: l_clk stopped -> AXI still responsive, watchdog reports dead
    // ------------------------------------------------------------------
    sim_errs = total_errors;
    l_clk_enable <= 1'b0;
    repeat (10) @(posedge s_axi_aclk);
    for (int t = 0; t < 6; t++) begin
      axi_write(17'h00040, 32'h12340000 + t, 4'hF, cyc);
      if (cyc > 8) fail_msg($sformatf("TC-SA-04 write stalled cyc=%0d", cyc));
      axi_read(17'h00040, rdata, cyc);
      if (cyc > 10 || rdata !== (32'h12340000 + t)) fail_msg("TC-SA-04 read failed with l_clk stopped");
    end
    // Two updates must survive a stopped clock even when the toggle would cancel.
    axi_write(17'h00008, 32'd1, 4'hF, cyc);
    axi_write(17'h00010, 32'h01234567, 4'hF, cyc);
    axi_write(17'h00014, 32'd6, 4'hF, cyc);
    repeat (70000) @(posedge s_axi_aclk);
    axi_read(17'h0000C, rdata, cyc);
    if (rdata[0] !== 1'b0) fail_msg($sformatf("TC-SA-04 l_clk_alive stuck high 0x%08x", rdata));
    l_clk_enable <= 1'b1;
    repeat (300) @(posedge s_axi_aclk);
    axi_read(17'h0000C, rdata, cyc);
    if (rdata[0] !== 1'b1) fail_msg($sformatf("TC-SA-04 l_clk_alive did not recover 0x%08x", rdata));
    if (dut.sa_en_l !== 0 || dut.ftw_l !== 32'h01234567 || dut.dec_l !== 4'd6)
      fail_msg("TC-SA-04 stale configuration after restart");
    axi_write(17'h00008, 32'd5, 4'hF, cyc);
    repeat (4) @(posedge l_clk);
    if (dut.sa_en_l !== 1) fail_msg("TC-SA-04 failed to re-enable");
    if (total_errors == sim_errs) $display("PASS: TC-SA-04 l_clk stop/restart immunity");

    if (total_errors == 0) begin
      $display("PASS: TC-SA-01..07 ALL GATES PASSED");
      $finish;
    end else begin
      $display("FAIL: total_errors=%0d", total_errors);
      $fatal(1, "Simulation verification failed");
    end
  end

endmodule
