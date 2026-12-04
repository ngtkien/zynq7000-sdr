`timescale 1ns/1ps
// Tier-1 verification testbench for Phase C1 user_slot_ofdm_phy + standalone
// ofdm_fft_sdf (TC-OFDM-SIM-01..08).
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

  reg [31:0] stim1_mem [0:N_STIM1-1];
  reg [31:0] stim2_mem [0:N_STIM2-1];
  reg [31:0] stim3_mem [0:N_STIM3-1];
  reg [31:0] stim4_in_mem  [0:N_STIM4-1];
  reg [31:0] stim4_ref_mem [0:N_STIM4-1];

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
    if (rdata !== 32'h00030002) fail_msg($sformatf("SIM-01 VERSION=0x%08x", rdata));
    axi_read(12'h00C, rdata, cyc);
    if (rdata !== 32'h00000083) fail_msg($sformatf("SIM-01 CTRL=0x%08x", rdata));
    axi_read(12'h050, rdata, cyc);
    if (rdata !== 32'h00000001) fail_msg($sformatf("SIM-01 OFDM_CTRL=0x%08x", rdata));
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
    axi_read(12'h000, rdata, cyc);
    if (rdata !== 32'h44464531) fail_msg("SIM-01 MAGIC_ID RO violated");
    axi_read(12'h004, rdata, cyc);
    if (rdata !== 32'h00030002) fail_msg("SIM-01 VERSION RO violated");
    axi_read(12'h060, rdata, cyc);
    if (rdata !== 32'h00000000) fail_msg("SIM-01 OFDM_STF_CNT RO violated");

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
    l_clk_enable <= 1'b1;
    repeat (8) @(posedge l_clk);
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

    // Restore defaults before exit
    axi_write(12'h00C, 32'h00000083, 4'hF, cyc);
    axi_write(12'h050, 32'h00000001, 4'hF, cyc);
    wait_cdc();

    if (total_errors == 0) begin
      $display("PASS: TC-OFDM-SIM-01..08 ALL GATES PASSED");
      $finish;
    end else begin
      $display("FAIL: total_errors=%0d", total_errors);
      $fatal(1, "Phase C1 OFDM PHY simulation verification failed");
    end
  end

endmodule
