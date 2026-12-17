`timescale 1ns/1ps
// Tier-1 testbench for the 8192-point sa_fft slot variant (TC-SA-08).
module tb_user_slot_sa_fft8k;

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

  user_slot_sa_fft #(.VERSION(32'h0001000B), .LOG2_N(13)) dut (.*);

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
    logic [31:0] rdata, seq, seq_before;
    int cyc, waits, sim_errs, peak_bin;
    logic [15:0] bank;
    logic signed [15:0] rx_s_i, rx_s_q;
    real theta, amp, db_peak, db_far, expected_db;

    repeat (10) @(posedge s_axi_aclk);
    s_axi_aresetn <= 1'b1;
    l_rst         <= 1'b0;
    repeat (8) @(posedge s_axi_aclk);

    sim_errs = total_errors;
    axi_read(17'h00000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg($sformatf("TC-SA-08 MAGIC=0x%08x", rdata));
    axi_read(17'h00004, rdata, cyc);
    if (rdata !== 32'h0001000B) fail_msg($sformatf("TC-SA-08 VERSION=0x%08x", rdata));
    axi_read(17'h00018, rdata, cyc);
    if (rdata[7:4] !== 4'd13) fail_msg($sformatf("TC-SA-08 FFT_CFG log2N=%0d", rdata[7:4]));
    axi_write(17'h00018, 32'h000000D1, 4'hF, cyc);   // Hann
    axi_read(17'h00018, rdata, cyc);
    if (rdata !== 32'h000000D1) fail_msg($sformatf("TC-SA-08 FFT_CFG readback=0x%08x", rdata));

    axi_read(17'h00034, seq, cyc);
    seq_before = seq;
    axi_write(17'h00014, 32'd2, 4'hF, cyc);          // DECIM=2 (R=4)
    axi_write(17'h00008, 32'h00000005, 4'hF, cyc);
    repeat (12) @(posedge s_axi_aclk);

    // Tone at fs_in/64 -> bin 512 of 8192 after R=4
    amp = 500.0;
    for (int n = 0; n < 32768; n++) begin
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
    if (seq == seq_before) fail_msg("TC-SA-08 frame not committed");
    axi_read(17'h00030, rdata, cyc);
    peak_bin = rdata[15:0];
    expected_db = 20.0 * $log10(0.5 * amp * 16.0 / 32768.0);
    axi_read(17'h0002C, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    $display("INFO: TC-SA-08 8192-pt peak bin=%0d level=%.2f dBFS (expect bin 512, ~%.2f)",
             peak_bin, db_peak, expected_db);
    if (peak_bin != 512) fail_msg($sformatf("TC-SA-08 peak bin=%0d", peak_bin));
    if (db_peak > expected_db + 2.5 || db_peak < expected_db - 3.5)
      fail_msg($sformatf("TC-SA-08 peak level %.2f dBFS expected ~%.2f", db_peak, expected_db));
    axi_read(17'h0003C, rdata, cyc);
    bank = rdata[0];
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + 512*4, rdata, cyc);
    db_peak = i16(rdata[15:0]) / 100.0;
    if (db_peak > expected_db + 2.5 || db_peak < expected_db - 3.5)
      fail_msg($sformatf("TC-SA-08 bank bin[512]=%.2f dBFS", db_peak));
    axi_read(17'h10000 + (bank ? 17'h08000 : 17'h0) + 2048*4, rdata, cyc);
    db_far = i16(rdata[15:0]) / 100.0;
    if (db_far > db_peak - 30.0)
      fail_msg($sformatf("TC-SA-08 far bin=%.2f dBFS", db_far));
    if (total_errors == sim_errs)
      $display("PASS: TC-SA-08 8192-point FFT");
    else
      $display("FAIL: total_errors=%0d", total_errors);
    $finish;
  end
endmodule
