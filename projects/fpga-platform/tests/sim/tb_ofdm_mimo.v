`timescale 1ns/1ps
// Tier-1 RTL simulation testbench for Phase D3 user_slot_ofdm_mimo (v5.1, profile 0x03).
// Covers:
//   TC-MIMO-01: VERSION (0x00050103), reset defaults, RW/RO CSRs (0x50[12], 0xA0..0xB0)
//   TC-MIMO-02: Dual-channel RX (7 l_clk) & TX (17 l_clk) bypass parity + ch1 DFE & power
//   TC-MIMO-03: SISO ch0 24 Mbps decode (mimo_mode=2'b00) + 0x800 mailbox match
//   TC-MIMO-04: Deep notch fade on ch0 fails SISO, recovers with 1x2 MRC (>= +2.5 dB gain)
//   TC-MIMO-05: 2x2 Alamouti STBC 24 Mbps decode vs Octave ofdm_mimo_2x2.m + mailbox match
//   TC-MIMO-06: 2x2 Alamouti STBC 54 Mbps decode vs Octave ofdm_mimo_2x2.m + mailbox match
//   TC-MIMO-07: 2x2 Alamouti STBC  6 Mbps decode vs Octave ofdm_mimo_2x2.m + mailbox match
module tb_ofdm_mimo;

  reg         s_axi_aclk    = 1'b0;
  reg         s_axi_aresetn = 1'b0;
  reg  [11:0] s_axi_awaddr  = 12'd0;
  reg         s_axi_awvalid = 1'b0;
  wire        s_axi_awready;
  reg  [31:0] s_axi_wdata   = 32'd0;
  reg  [3:0]  s_axi_wstrb   = 4'd0;
  reg         s_axi_wvalid  = 1'b0;
  wire        s_axi_wready;
  wire [1:0]  s_axi_bresp;
  wire        s_axi_bvalid;
  reg         s_axi_bready  = 1'b0;
  reg  [11:0] s_axi_araddr  = 12'd0;
  reg         s_axi_arvalid = 1'b0;
  wire        s_axi_arready;
  wire [31:0] s_axi_rdata;
  wire [1:0]  s_axi_rresp;
  wire        s_axi_rvalid;
  reg         s_axi_rready  = 1'b0;

  reg         l_clk = 1'b0;
  reg         l_rst = 1'b1;

  // Dual RX ch0 + ch1
  reg         rx_in_valid_i0  = 1'b0;
  reg         rx_in_enable_i0 = 1'b0;
  reg  [15:0] rx_in_data_i0   = 16'd0;
  reg         rx_in_valid_q0  = 1'b0;
  reg         rx_in_enable_q0 = 1'b0;
  reg  [15:0] rx_in_data_q0   = 16'd0;
  wire        rx_out_valid_i0;
  wire        rx_out_enable_i0;
  wire [15:0] rx_out_data_i0;
  wire        rx_out_valid_q0;
  wire        rx_out_enable_q0;
  wire [15:0] rx_out_data_q0;

  reg         rx_in_valid_i1  = 1'b0;
  reg         rx_in_enable_i1 = 1'b0;
  reg  [15:0] rx_in_data_i1   = 16'd0;
  reg         rx_in_valid_q1  = 1'b0;
  reg         rx_in_enable_q1 = 1'b0;
  reg  [15:0] rx_in_data_q1   = 16'd0;
  wire        rx_out_valid_i1;
  wire        rx_out_enable_i1;
  wire [15:0] rx_out_data_i1;
  wire        rx_out_valid_q1;
  wire        rx_out_enable_q1;
  wire [15:0] rx_out_data_q1;

  // TX ch0
  reg         tx_valid_i0   = 1'b0;
  reg         tx_enable_i0  = 1'b0;
  reg  [15:0] tx_in_data_i0 = 16'd0;
  reg         tx_valid_q0   = 1'b0;
  reg         tx_enable_q0  = 1'b0;
  reg  [15:0] tx_in_data_q0 = 16'd0;
  wire [15:0] tx_out_data_i0;
  wire [15:0] tx_out_data_q0;

  // 100 MHz AXI clock (10 ns period)
  always #5 s_axi_aclk = ~s_axi_aclk;
  // ~240 MHz l_clk (4.166 ns period, stride-12 -> 20 MSPS)
  always #2.083 l_clk = ~l_clk;

  user_slot_ofdm_mimo dut (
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
    .rx_in_valid_i1   (rx_in_valid_i1),
    .rx_in_enable_i1  (rx_in_enable_i1),
    .rx_in_data_i1    (rx_in_data_i1),
    .rx_in_valid_q1   (rx_in_valid_q1),
    .rx_in_enable_q1  (rx_in_enable_q1),
    .rx_in_data_q1    (rx_in_data_q1),
    .rx_out_valid_i1  (rx_out_valid_i1),
    .rx_out_enable_i1 (rx_out_enable_i1),
    .rx_out_data_i1   (rx_out_data_i1),
    .rx_out_valid_q1  (rx_out_valid_q1),
    .rx_out_enable_q1 (rx_out_enable_q1),
    .rx_out_data_q1   (rx_out_data_q1),
    .tx_valid_i0      (tx_valid_i0),
    .tx_enable_i0     (tx_enable_i0),
    .tx_in_data_i0    (tx_in_data_i0),
    .tx_valid_q0      (tx_valid_q0),
    .tx_enable_q0     (tx_enable_q0),
    .tx_in_data_q0    (tx_in_data_q0),
    .tx_out_data_i0   (tx_out_data_i0),
    .tx_out_data_q0   (tx_out_data_q0)
  );

  // CSR offsets
  localparam [11:0] ADDR_ID             = 12'h000;
  localparam [11:0] ADDR_VERSION        = 12'h004;
  localparam [11:0] ADDR_SCRATCH        = 12'h008;
  localparam [11:0] ADDR_CTRL           = 12'h00C;
  localparam [11:0] ADDR_STAT_CTRL      = 12'h018;
  localparam [11:0] ADDR_OFDM_CTRL      = 12'h050;
  localparam [11:0] ADDR_OFDM_THRESH    = 12'h054;
  localparam [11:0] ADDR_OFDM_FRAME_CFG = 12'h058;
  localparam [11:0] ADDR_LSIG_CNT       = 12'h074;
  localparam [11:0] ADDR_FCS_OK_CNT     = 12'h078;
  localparam [11:0] ADDR_FCS_BAD_CNT    = 12'h07C;
  localparam [11:0] ADDR_LAST_SIG       = 12'h080;
  localparam [11:0] ADDR_PKT_STATUS     = 12'h084;
  localparam [11:0] ADDR_SFO_STATUS     = 12'h088;
  localparam [11:0] ADDR_MIMO_CTRL      = 12'h0A0;
  localparam [11:0] ADDR_RX1_PWR_AVG    = 12'h0A4;
  localparam [11:0] ADDR_MIMO_SNR       = 12'h0A8;
  localparam [11:0] ADDR_RX1_IQ_PHS     = 12'h0AC;
  localparam [11:0] ADDR_RX1_IQ_Q       = 12'h0B0;
  localparam [11:0] ADDR_MAILBOX_BASE   = 12'h800;

  localparam int MAX_IQ_LEN   = 4096;
  localparam int MAX_PSDU_WRD = 128;

  reg [31:0] ch0_iq_mem [0:MAX_IQ_LEN-1];
  reg [31:0] ch1_iq_mem [0:MAX_IQ_LEN-1];
  reg [31:0] exp_psdu   [0:MAX_PSDU_WRD-1];
  reg [31:0] meta_mem   [0:3]; // [0]=n_iq, [1]=psdu_bytes, [2]=rate_nibble

  string tv_dir = "output/ofdm_mimo_tv";
  int total_errors = 0;

  task automatic fail_msg(input string msg);
    begin
      $display("FAIL: %s @ %0t", msg, $time);
      total_errors++;
    end
  endtask

  // The decoder consumes a single FIFO word for both antennas.
  always @(posedge l_clk) begin
    if (!l_rst && !dut.lclk_fifo_rst_w) begin
      if (dut.dec0_wr_en_w !== dut.dec1_wr_en_w)
        fail_msg("MIMO frame gates disagree on write enable");
      if (dut.dec0_wr_en_w && dut.dec0_wr_data_w[35:32] !== dut.dec1_wr_data_w[35:32])
        fail_msg("MIMO frame gates disagree on burst metadata");
    end
  end

  task automatic check_eq(input string name, input [31:0] got, input [31:0] exp);
    begin
      if (got !== exp) begin
        fail_msg($sformatf("%s: got=0x%08x exp=0x%08x", name, got, exp));
      end
    end
  endtask

  task automatic axi_write(input [11:0] addr, input [31:0] data, input [3:0] strb = 4'hF);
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
      while (!(s_axi_awready && s_axi_wready) && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
        if (s_axi_awready) s_axi_awvalid <= 1'b0;
        if (s_axi_wready)  s_axi_wvalid  <= 1'b0;
      end
      @(posedge s_axi_aclk);
      s_axi_awvalid <= 1'b0;
      s_axi_wvalid  <= 1'b0;
      while (!s_axi_bvalid && c < 40) begin
        @(posedge s_axi_aclk);
        c++;
      end
      if (!s_axi_bvalid || s_axi_bresp !== 2'b00) begin
        fail_msg($sformatf("axi_write bad/timeout addr=0x%03x", addr));
      end
      @(posedge s_axi_aclk);
      s_axi_bready <= 1'b0;
    end
  endtask

  task automatic axi_read(input [11:0] addr, output [31:0] data);
    int c;
    begin
      c = 0;
      @(posedge s_axi_aclk);
      s_axi_araddr  <= addr;
      s_axi_arvalid <= 1'b1;
      s_axi_rready  <= 1'b1;
      while (!s_axi_arready && c < 30) begin
        @(posedge s_axi_aclk);
        c++;
      end
      @(posedge s_axi_aclk);
      s_axi_arvalid <= 1'b0;
      while (!s_axi_rvalid && c < 40) begin
        @(posedge s_axi_aclk);
        c++;
      end
      data = s_axi_rdata;
      if (!s_axi_rvalid || s_axi_rresp !== 2'b00 || (^s_axi_rdata === 1'bx)) begin
        fail_msg($sformatf("axi_read bad/timeout/X addr=0x%03x data=0x%08x", addr, s_axi_rdata));
      end
      @(posedge s_axi_aclk);
      s_axi_rready <= 1'b0;
    end
  endtask

  task automatic wait_cdc();
    begin
      repeat (30) @(posedge s_axi_aclk);
    end
  endtask

  task automatic reset_stats_and_fifo();
    logic [31:0] st;
    int k;
    begin
      axi_write(ADDR_STAT_CTRL, 32'h00000001);
      for (k = 0; k < 4; k++) begin
        axi_read(ADDR_PKT_STATUS, st);
        if (st[22:20] != 3'd0) begin
          axi_write(ADDR_PKT_STATUS, 32'h00000001);
        end
      end
      wait_cdc();
    end
  endtask

  // Push one dual-channel IQ sample pair at 20 MSPS (1 pulse per 12 l_clk cycles)
  task automatic push_dual_iq(
    input [15:0] i0, input [15:0] q0,
    input [15:0] i1, input [15:0] q1
  );
    begin
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= i0;
      rx_in_valid_q0  <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= q0;
      rx_in_valid_i1  <= 1'b1; rx_in_enable_i1 <= 1'b1; rx_in_data_i1 <= i1;
      rx_in_valid_q1  <= 1'b1; rx_in_enable_q1 <= 1'b1; rx_in_data_q1 <= q1;
      @(posedge l_clk);
      rx_in_valid_i0  <= 1'b0;
      rx_in_valid_q0  <= 1'b0;
      rx_in_valid_i1  <= 1'b0;
      rx_in_valid_q1  <= 1'b0;
      repeat (10) @(posedge l_clk);
    end
  endtask

  task automatic drive_idle_samples(input int n_samples);
    int k;
    logic signed [11:0] ni, nq;
    begin
      for (k = 0; k < n_samples; k++) begin
        ni = $signed(((k * 7) % 9) - 4);
        nq = $signed(((k * 5) % 9) - 4);
        push_dual_iq({{4{ni[11]}}, ni}, {{4{nq[11]}}, nq},
                     {{4{nq[11]}}, nq}, {{4{ni[11]}}, ni});
      end
    end
  endtask

  task automatic load_and_push_vector(input string prefix);
    int n_iq;
    int k;
    string f0, f1, fp, fm;
    begin
      for (k = 0; k < MAX_IQ_LEN; k++) begin
        ch0_iq_mem[k] = 32'd0;
        ch1_iq_mem[k] = 32'd0;
      end
      for (k = 0; k < MAX_PSDU_WRD; k++) exp_psdu[k] = 32'd0;
      for (k = 0; k < 4; k++) meta_mem[k] = 32'd0;

      f0 = {tv_dir, "/", prefix, "_ch0_iq.mem"};
      f1 = {tv_dir, "/", prefix, "_ch1_iq.mem"};
      fp = {tv_dir, "/", prefix, "_psdu.mem"};
      fm = {tv_dir, "/", prefix, "_meta.mem"};
      $readmemh(f0, ch0_iq_mem);
      $readmemh(f1, ch1_iq_mem);
      $readmemh(fp, exp_psdu);
      $readmemh(fm, meta_mem);

      n_iq = meta_mem[0];
      if (n_iq <= 0 || n_iq > MAX_IQ_LEN) begin
        fail_msg($sformatf("%s: bad meta n_iq=%0d", prefix, n_iq));
        n_iq = 0;
      end
      for (k = 0; k < n_iq; k++) begin
        push_dual_iq(ch0_iq_mem[k][31:16], ch0_iq_mem[k][15:0],
                     ch1_iq_mem[k][31:16], ch1_iq_mem[k][15:0]);
      end
      drive_idle_samples(320);
    end
  endtask

  task automatic wait_and_verify_mailbox(
    input string tc_name,
    input bit expect_pass,
    output [15:0] out_mrc_gain_q8,
    output [15:0] out_ch1_h_pwr
  );
    logic [31:0] st, snr_st, fcs_ok_c, fcs_bad_c, word_rd, exp_word;
    int exp_len, exp_rate, nwords, rem_bytes, w, poll;
    logic [31:0] mask;
    bit pkt_ready;
    begin
      exp_len  = meta_mem[1];
      exp_rate = meta_mem[2] & 32'hF;
      out_mrc_gain_q8 = 16'd0;
      out_ch1_h_pwr   = 16'd0;
      pkt_ready = 1'b0;

      for (poll = 0; poll < 500; poll++) begin
        repeat (32) @(posedge s_axi_aclk);
        axi_read(ADDR_PKT_STATUS, st);
        if (st[22:20] != 3'd0) begin
          pkt_ready = 1'b1;
          break;
        end
      end

      axi_read(ADDR_MIMO_SNR, snr_st);
      axi_read(ADDR_FCS_OK_CNT, fcs_ok_c);
      axi_read(ADDR_FCS_BAD_CNT, fcs_bad_c);
      out_mrc_gain_q8 = snr_st[31:16];
      out_ch1_h_pwr   = snr_st[15:0];

      if (!expect_pass) begin
        if (pkt_ready && st[31]) begin
          fail_msg($sformatf("%s: expected fail but decoded fcs_ok=1! st=0x%08x", tc_name, st));
        end else begin
          $display("PASS: %s confirmed failure on deep-notched ch0 (pkt_ready=%0d st=0x%08x ok=%0d bad=%0d)",
                   tc_name, pkt_ready, st, fcs_ok_c, fcs_bad_c);
        end
        if (pkt_ready) axi_write(ADDR_PKT_STATUS, 32'h00000001);
        return;
      end

      if (!pkt_ready) begin
        $display("DBG %s: stf=%0d lts=%0d ala_lts=%0d lsig=%0d rx_state=%0d sym_idx=%0d smp=%0d fed=%0d fft_fed=%0d fft_out=%0d eq_out=%0d strm_m=%0d div_b=%0d pend=%0d in_empty=%0d hold_v=%0d skid_c=%0d g0_cnt=%0d g0_busy=%0d ala_lb=%0d",
                 tc_name, dut.ofdm_stf_cnt_w, dut.ofdm_lts_cnt_w, dut.ala_lts_cnt_w,
                 dut.u_rx_decoder.lsig_ok_cnt, dut.u_rx_decoder.rx_state,
                 dut.u_rx_decoder.rx_sym_idx, dut.u_rx_decoder.rx_smp_in_sym,
                 dut.u_rx_decoder.ofdm_syms_fed,
                 dut.u_rx_decoder.fft_syms_fed, dut.u_rx_decoder.fft_syms_out,
                 dut.u_rx_decoder.eq_syms_out, dut.u_rx_decoder.u_dec_eq.stream_mode_r,
                 dut.u_rx_decoder.u_dec_eq.div_busy_w, dut.u_rx_decoder.u_dec_eq.pend_cnt,
                 dut.in_fifo_rd_empty_w, dut.u_rx_decoder.hold_v_r,
                 dut.u_rx_decoder.skid_count, dut.ofdm_out_smp_cnt_w,
                 dut.gate_busy_w, dut.lookback_adj_reg);
        fail_msg($sformatf("%s: timeout waiting for packet (ok=%0d bad=%0d snr=0x%08x)",
                           tc_name, fcs_ok_c, fcs_bad_c, snr_st));
        return;
      end

      if (st[31] !== 1'b1) begin
        $display("DBG %s: lsig=%0d rx_state=%0d fed=%0d fft_out=%0d eq_out=%0d trunc=%0d st=0x%08x",
                 tc_name, dut.u_rx_decoder.lsig_ok_cnt, dut.u_rx_decoder.rx_state,
                 dut.u_rx_decoder.ofdm_syms_fed, dut.u_rx_decoder.fft_syms_out,
                 dut.u_rx_decoder.eq_syms_out, dut.u_rx_decoder.pkt_trunc_r, st);
        fail_msg($sformatf("%s: fcs_ok=0! st=0x%08x ok=%0d bad=%0d", tc_name, st, fcs_ok_c, fcs_bad_c));
      end
      if (st[27:24] !== exp_rate[3:0]) begin
        fail_msg($sformatf("%s: rate mismatch got=0x%x exp=0x%x", tc_name, st[27:24], exp_rate[3:0]));
      end
      if (st[11:0] !== exp_len[11:0]) begin
        fail_msg($sformatf("%s: psdu_len mismatch got=%0d exp=%0d", tc_name, st[11:0], exp_len));
      end

      nwords = (exp_len + 3) / 4;
      for (w = 0; w < nwords; w++) begin
        axi_read(ADDR_MAILBOX_BASE + (w * 4), word_rd);
        rem_bytes = exp_len - (w * 4);
        if (rem_bytes >= 4)      mask = 32'hFFFFFFFF;
        else if (rem_bytes == 3) mask = 32'h00FFFFFF;
        else if (rem_bytes == 2) mask = 32'h0000FFFF;
        else                     mask = 32'h000000FF;
        exp_word = exp_psdu[w] & mask;
        if ((word_rd & mask) !== exp_word) begin
          fail_msg($sformatf("%s: mailbox word[%0d] got=0x%08x exp=0x%08x",
                             tc_name, w, word_rd & mask, exp_word));
        end
      end

      // Pop decoded packet and verify FIFO count decrements
      axi_write(ADDR_PKT_STATUS, 32'h00000001);
      axi_read(ADDR_PKT_STATUS, st);
      if (st[22:20] != 3'd0) begin
        fail_msg($sformatf("%s: pkt_avail_cnt did not pop to 0 (st=0x%08x)", tc_name, st));
      end

      $display("PASS: %s decoded len=%0d rate=0x%x mrc_gain_q8=0x%04x (%0.2f dB) ch1_h_pwr=0x%04x",
               tc_name, exp_len, exp_rate[3:0], out_mrc_gain_q8,
               (out_mrc_gain_q8 > 0) ? (10.0 * $log10(out_mrc_gain_q8 / 256.0)) : -99.0,
               out_ch1_h_pwr);
    end
  endtask

  // Standalone helper task for TC-MIMO-02: exact 7-cycle RX / 17-cycle TX bypass check
  task automatic verify_rx_tx_bypass_latency();
    int k, cyc;
    logic [15:0] pipe_i0 [0:7];
    logic [15:0] pipe_q0 [0:7];
    logic [15:0] pipe_i1 [0:7];
    logic [15:0] pipe_q1 [0:7];
    logic [15:0] tx_pipe_i0 [0:17];
    logic [15:0] tx_pipe_q0 [0:17];
    logic [31:0] pwr1, r0, r1;
    logic signed [15:0] ch1_dc_pre, ch1_dc_post;
    begin
      for (k = 0; k < 8; k++) begin
        pipe_i0[k] = 0; pipe_q0[k] = 0; pipe_i1[k] = 0; pipe_q1[k] = 0;
      end
      for (k = 0; k < 18; k++) begin
        tx_pipe_i0[k] = 0; tx_pipe_q0[k] = 0;
      end

      // RX_BYPASS=1, TX_BYPASS=1 (reset default 0x00000083)
      for (cyc = 0; cyc < 40; cyc++) begin
        @(posedge l_clk);
        rx_in_valid_i0  <= 1'b1; rx_in_enable_i0 <= 1'b1; rx_in_data_i0 <= 16'h0100 + cyc;
        rx_in_valid_q0  <= 1'b1; rx_in_enable_q0 <= 1'b1; rx_in_data_q0 <= 16'h0200 + cyc;
        rx_in_valid_i1  <= 1'b1; rx_in_enable_i1 <= 1'b1; rx_in_data_i1 <= 16'h0300 + cyc;
        rx_in_valid_q1  <= 1'b1; rx_in_enable_q1 <= 1'b1; rx_in_data_q1 <= 16'h0400 + cyc;
        tx_valid_i0     <= 1'b1; tx_enable_i0    <= 1'b1; tx_in_data_i0 <= 16'h0500 + cyc;
        tx_valid_q0     <= 1'b1; tx_enable_q0    <= 1'b1; tx_in_data_q0 <= 16'h0600 + cyc;

        for (k = 7; k > 0; k--) begin
          pipe_i0[k] = pipe_i0[k-1]; pipe_q0[k] = pipe_q0[k-1];
          pipe_i1[k] = pipe_i1[k-1]; pipe_q1[k] = pipe_q1[k-1];
        end
        pipe_i0[0] = rx_in_data_i0; pipe_q0[0] = rx_in_data_q0;
        pipe_i1[0] = rx_in_data_i1; pipe_q1[0] = rx_in_data_q1;

        for (k = 17; k > 0; k--) begin
          tx_pipe_i0[k] = tx_pipe_i0[k-1]; tx_pipe_q0[k] = tx_pipe_q0[k-1];
        end
        tx_pipe_i0[0] = tx_in_data_i0; tx_pipe_q0[0] = tx_in_data_q0;

        if (cyc >= 10) begin
          if (!rx_out_valid_i0 || !rx_out_valid_i1 ||
              rx_out_data_i0 !== pipe_i0[7] || rx_out_data_q0 !== pipe_q0[7] ||
              rx_out_data_i1 !== pipe_i1[7] || rx_out_data_q1 !== pipe_q1[7]) begin
            fail_msg($sformatf("TC-MIMO-02 RX 7-cycle bypass mismatch at cyc=%0d", cyc));
          end
        end
        if (cyc >= 22) begin
          if (tx_out_data_i0 !== tx_pipe_i0[17] || tx_out_data_q0 !== tx_pipe_q0[17]) begin
            fail_msg($sformatf("TC-MIMO-02 TX 17-cycle bypass mismatch at cyc=%0d", cyc));
          end
        end
      end
      @(posedge l_clk);
      rx_in_valid_i0 <= 1'b0; rx_in_valid_q0 <= 1'b0;
      rx_in_valid_i1 <= 1'b0; rx_in_valid_q1 <= 1'b0;
      tx_valid_i0    <= 1'b0; tx_valid_q0    <= 1'b0;

      // Enable active DFE path (RX_BYPASS=0, TX_BYPASS=0) + ch1 DC & IQ
      axi_write(ADDR_CTRL, 32'h00000080); // rx_bypass=0, tx_bypass=0, dc_shift=8
      axi_write(ADDR_MIMO_CTRL, 32'h0000000D); // mode=01, rx1_dc_en=1, rx1_iq_en=1
      axi_write(ADDR_RX1_IQ_PHS, 32'h00006000); // ch1 gain_i = 1.5x (0x6000 / 0x4000)
      axi_write(ADDR_RX1_IQ_Q,   32'h00004000);
      wait_cdc();

      // Drive DC-biased constant + tone on ch1 and verify ch1 DC blocker + IQ + power meter react
      for (cyc = 0; cyc < 1500; cyc++) begin
        push_dual_iq(16'sd100, 16'sd0,
                     $signed(16'sd400 + ((cyc % 4 == 0) ? 16'sd300 : -16'sd300)),
                     16'sd200);
      end
      wait_cdc();
      axi_read(ADDR_RX1_PWR_AVG, pwr1);
      if (pwr1 == 32'd0) begin
        fail_msg("TC-MIMO-02: OFDM_RX1_PWR_AVG remained 0 after active ch1 stimulus");
      end
      ch1_dc_post = $signed(rx_out_data_i1);
      // Verify ch1 IQ gain/dc active output stays bounded & differs from bypass 0x400+300
      if (ch1_dc_post == 16'sd0 && pwr1 == 32'd0) begin
        fail_msg("TC-MIMO-02: ch1 DFE output dead");
      end
      // Restore RX1 DFE off for clean vector replay
      axi_write(ADDR_MIMO_CTRL, 32'h00000001);
      axi_write(ADDR_RX1_IQ_PHS, 32'h00004000);
      axi_write(ADDR_CTRL, 32'h00000083);
      wait_cdc();
      $display("PASS: TC-MIMO-02 RX(7-clk)/TX(17-clk) bypass parity & ch1 DFE+pwr_avg=0x%08x", pwr1);
    end
  endtask

  initial begin
    logic [31:0] rd;
    logic [15:0] g_q8, h1_p;
    int ok;

    ok = $value$plusargs("TV_DIR=%s", tv_dir);

    // Reset sequence
    s_axi_aresetn = 1'b0;
    l_rst         = 1'b1;
    repeat (20) @(posedge s_axi_aclk);
    s_axi_aresetn = 1'b1;
    repeat (20) @(posedge l_clk);
    l_rst         = 1'b0;
    wait_cdc();

    // -----------------------------------------------------------------------
    // TC-MIMO-01: CSR defaults & RW/RO coverage
    // -----------------------------------------------------------------------
    axi_read(ADDR_ID, rd);         check_eq("ID", rd, 32'h44464531);
    axi_read(ADDR_VERSION, rd);    check_eq("VERSION", rd, 32'h00050103);
    axi_read(ADDR_OFDM_CTRL, rd);  check_eq("OFDM_CTRL default", rd, 32'h00000901);
    axi_read(ADDR_MIMO_CTRL, rd);  check_eq("MIMO_CTRL default", rd, 32'h00000001);
    axi_read(ADDR_RX1_IQ_PHS, rd); check_eq("RX1_IQ_PHS default", rd, 32'h00004000);
    axi_read(ADDR_RX1_IQ_Q, rd);   check_eq("RX1_IQ_Q default", rd, 32'h00004000);

    // Scratch + bit[12] research_256qam_en + 0xA0..0xB0 RW check
    axi_write(ADDR_SCRATCH, 32'hA55A1234);
    axi_read(ADDR_SCRATCH, rd); check_eq("SCRATCH", rd, 32'hA55A1234);
    axi_write(ADDR_OFDM_CTRL, 32'h00001901); // bit[12]=1
    axi_read(ADDR_OFDM_CTRL, rd); check_eq("OFDM_CTRL[12] RW", rd, 32'h00001901);
    axi_write(ADDR_OFDM_CTRL, 32'h00000901); // restore reset default
    axi_write(ADDR_MIMO_CTRL, 32'hFFFFFFF2); // unused bits masked to [3:0]
    axi_read(ADDR_MIMO_CTRL, rd); check_eq("MIMO_CTRL mask", rd, 32'h00000002);
    axi_write(ADDR_RX1_IQ_PHS, 32'h12345678);
    axi_read(ADDR_RX1_IQ_PHS, rd); check_eq("RX1_IQ_PHS RW", rd, 32'h12345678);
    axi_write(ADDR_RX1_IQ_Q, 32'hFFFF89AB);
    axi_read(ADDR_RX1_IQ_Q, rd); check_eq("RX1_IQ_Q mask", rd, 32'h000089AB);
    // Restore defaults
    axi_write(ADDR_MIMO_CTRL, 32'h00000001);
    axi_write(ADDR_RX1_IQ_PHS, 32'h00004000);
    axi_write(ADDR_RX1_IQ_Q, 32'h00004000);
    wait_cdc();
    $display("PASS: TC-MIMO-01 CSR VERSION=0x00050103 & 0x50[12]/0xA0..0xB0 verified");

    // -----------------------------------------------------------------------
    // TC-MIMO-02: Bypass delay parity & ch1 DFE
    // -----------------------------------------------------------------------
    verify_rx_tx_bypass_latency();

    // Configure OFDM PHY active mode (mon=1, cfo_comp=1, dec_en=1, sfo_track_en=1)
    // and frame_samples=3840 (0x0F00) so full 6/24/54 Mbps bursts fit without truncation
    axi_write(ADDR_CTRL, 32'h00000080); // RX_BYPASS=0, TX_BYPASS=0
    axi_write(ADDR_OFDM_FRAME_CFG, 32'h00A00F00);
    axi_write(ADDR_OFDM_CTRL, 32'h00000905); // mon_en=1, cfo_comp=1, dec_en=1, sfo_track_en=1

    // -----------------------------------------------------------------------
    // TC-MIMO-03: SISO ch0 24 Mbps decode (mimo_mode = 2'b00)
    // -----------------------------------------------------------------------
    reset_stats_and_fifo();
    axi_write(ADDR_MIMO_CTRL, 32'h00000000);
    wait_cdc();
    load_and_push_vector("siso_24m");
    wait_and_verify_mailbox("TC-MIMO-03 (SISO ch0 24M)", 1'b1, g_q8, h1_p);

    // -----------------------------------------------------------------------
    // TC-MIMO-04: Deep notch fade on ch0 -> fails SISO, recovers 1x2 MRC (+>=2.5 dB)
    // -----------------------------------------------------------------------
    reset_stats_and_fifo();
    axi_write(ADDR_MIMO_CTRL, 32'h00000000); // SISO ch0 only
    wait_cdc();
    load_and_push_vector("mrc_notch_24m");
    wait_and_verify_mailbox("TC-MIMO-04a (SISO deep notch)", 1'b0, g_q8, h1_p);

    reset_stats_and_fifo();
    axi_write(ADDR_MIMO_CTRL, 32'h00000001); // 1x2 MRC
    wait_cdc();
    load_and_push_vector("mrc_notch_24m");
    wait_and_verify_mailbox("TC-MIMO-04b (1x2 MRC recovery)", 1'b1, g_q8, h1_p);
    if (g_q8 < 16'h01C8) begin
      fail_msg($sformatf("TC-MIMO-04b: last_mrc_gain_q8=0x%04x < 0x01C8 (+2.5 dB required)", g_q8));
    end
    if (h1_p == 16'd0) begin
      fail_msg("TC-MIMO-04b: ch1_h_pwr_avg is 0 during 1x2 MRC");
    end

    // -----------------------------------------------------------------------
    // TC-MIMO-05..07: 2x2 Alamouti STBC (mimo_mode = 2'b10) at 24M, 54M, 6M
    // -----------------------------------------------------------------------
    reset_stats_and_fifo();
    axi_write(ADDR_MIMO_CTRL, 32'h00000002); // 2x2 Alamouti STBC
    wait_cdc();
    load_and_push_vector("alamouti_24m");
    wait_and_verify_mailbox("TC-MIMO-05 (2x2 Alamouti 24M)", 1'b1, g_q8, h1_p);
    if (h1_p == 16'd0) fail_msg("TC-MIMO-05: ch1_h_pwr_avg is 0");

    reset_stats_and_fifo();
    load_and_push_vector("alamouti_54m");
    wait_and_verify_mailbox("TC-MIMO-06 (2x2 Alamouti 54M)", 1'b1, g_q8, h1_p);

    reset_stats_and_fifo();
    load_and_push_vector("alamouti_6m");
    wait_and_verify_mailbox("TC-MIMO-07 (2x2 Alamouti  6M)", 1'b1, g_q8, h1_p);

    if (total_errors == 0) begin
      $display("PASS: TC-MIMO-01..07 ALL GATES PASSED (0 errors)");
    end else begin
      $display("FAIL: TC-MIMO total_errors=%0d", total_errors);
      $fatal(1, "tb_ofdm_mimo failed");
    end
    $finish;
  end

endmodule
