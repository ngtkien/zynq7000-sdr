`timescale 1ns/1ps
// sa_fft user slot: RX ch0 spectrum analyzer core for PlutoSky 7020.
//
// Datapath (all inside the ch0 RX splice; the ADC stream always passes through
// the slot bit-exactly, so the vendor receive chain is unaffected):
//   l_clk : NCO mixer -> 4th-order CIC decimator (R=2^DECIM) -> async FIFO
//   AXI   : window -> N_FFT-pt memory FFT (4096 or 8192) -> |X|^2 -> 0.01 dBFS -> banked
//           spectrum RAM at 0x43C1_0000 (bank 0) / 0x43C1_8000 (bank 1)
// The PS daemon reads the committed bank via AXI; the PL writes the other bank.
// One bin per 32-bit word (int16 in [15:0]) keeps the PL dump simple; the
// daemon packs int16 bins into the host frame payload.
`include "sa_defs.vh"

module user_slot_sa_fft #(
  parameter [31:0] MAGIC_ID = `SA_SLOT_MAGIC,
  parameter [31:0] VERSION  = `SA_SLOT_VERSION,
  parameter integer LOG2_N  = 12
) (
  // AXI4-Lite slave (sys_cpu_clk = 100 MHz), 128 KiB window
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn, FREQ_HZ 100000000" *)
  input  wire        s_axi_aclk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input  wire        s_axi_aresetn,

  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWADDR" *)
  (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 17, FREQ_HZ 100000000" *)
  input  wire [16:0] s_axi_awaddr,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWVALID" *)
  input  wire        s_axi_awvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWREADY" *)
  output wire        s_axi_awready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi WDATA" *)
  input  wire [31:0] s_axi_wdata,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi WSTRB" *)
  input  wire [3:0]  s_axi_wstrb,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi WVALID" *)
  input  wire        s_axi_wvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi WREADY" *)
  output wire        s_axi_wready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi BRESP" *)
  output wire [1:0]  s_axi_bresp,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi BVALID" *)
  output wire        s_axi_bvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi BREADY" *)
  input  wire        s_axi_bready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi ARADDR" *)
  input  wire [16:0] s_axi_araddr,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi ARVALID" *)
  input  wire        s_axi_arvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi ARREADY" *)
  output wire        s_axi_arready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi RDATA" *)
  output wire [31:0] s_axi_rdata,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi RRESP" *)
  output wire [1:0]  s_axi_rresp,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi RVALID" *)
  output wire        s_axi_rvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi RREADY" *)
  input  wire        s_axi_rready,

  // AD9361 datapath clock / reset
  (* X_INTERFACE_IGNORE = "true" *) input wire l_clk,
  (* X_INTERFACE_IGNORE = "true" *) input wire l_rst,

  // RX ch0 splice (axi_ad9361 -> slot -> rx_fir_decimator)
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_q0,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] rx_out_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] rx_out_data_q0
);

  localparam integer N_FFT  = (1 << LOG2_N);
  localparam [3:0] LOG2_N4  = LOG2_N;

  // ------------------------------------------------------------------
  // Pass-through RX path: one pipeline stage, always bit-exact.
  // ------------------------------------------------------------------
  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_out_valid_i0  <= 1'b0;
      rx_out_enable_i0 <= 1'b0;
      rx_out_data_i0   <= 16'd0;
      rx_out_valid_q0  <= 1'b0;
      rx_out_enable_q0 <= 1'b0;
      rx_out_data_q0   <= 16'd0;
    end else begin
      rx_out_valid_i0  <= rx_in_valid_i0;
      rx_out_enable_i0 <= rx_in_enable_i0;
      rx_out_data_i0   <= rx_in_data_i0;
      rx_out_valid_q0  <= rx_in_valid_q0;
      rx_out_enable_q0 <= rx_in_enable_q0;
      rx_out_data_q0   <= rx_in_data_q0;
    end
  end

  // ------------------------------------------------------------------
  // CSR
  // ------------------------------------------------------------------
  wire [31:0] cfg_ctrl, cfg_nco_ftw, cfg_decim, cfg_fft_cfg, cfg_trig_cfg;
  wire [31:0] cfg_fs_dec, cfg_rbw, cfg_span, cfg_center_lo, cfg_center_hi;
  wire [31:0] cfg_detector;
  wire        cfg_hold_en, cfg_hold_clear;
  wire        cfg_zspan_en;
  wire [5:0]  cfg_zs_deem;
  wire        cfg_nco_wr, cfg_decim_wr;
  wire [13:0] buf_raddr;
  wire        buf_re;
  reg  [31:0] buf_rdata;
  reg         zs_last;      // last committed frame is zero-span
  reg               trig_valid_r;
  reg [LOG2_N-1:0]  trig_bin_r;

  wire [31:0] st_trig_ts;
  wire [31:0] st_seq;
  wire [31:0] st_drops;
  wire        st_bank;
  wire signed [15:0] st_peak_level;
  wire [15:0] st_peak_bin;
  wire        st_busy;
  wire        st_ovf;
  wire        st_hb;

  sa_csr #(.MAGIC_ID(MAGIC_ID), .VERSION(VERSION), .LOG2_N(LOG2_N4)) u_csr (
    .s_axi_aclk    (s_axi_aclk),
    .s_axi_aresetn (s_axi_aresetn),
    .s_axi_awaddr  (s_axi_awaddr),
    .s_axi_awvalid (s_axi_awvalid),
    .s_axi_awready (s_axi_awready),
    .s_axi_wdata   (s_axi_wdata),
    .s_axi_wstrb   (s_axi_wstrb),
    .s_axi_wvalid  (s_axi_wvalid),
    .s_axi_wready  (s_axi_wready),
    .s_axi_bresp   (s_axi_bresp),
    .s_axi_bvalid  (s_axi_bvalid),
    .s_axi_bready  (s_axi_bready),
    .s_axi_araddr  (s_axi_araddr),
    .s_axi_arvalid (s_axi_arvalid),
    .s_axi_arready (s_axi_arready),
    .s_axi_rdata   (s_axi_rdata),
    .s_axi_rresp   (s_axi_rresp),
    .s_axi_rvalid  (s_axi_rvalid),
    .s_axi_rready  (s_axi_rready),
    .cfg_ctrl      (cfg_ctrl),
    .cfg_nco_ftw   (cfg_nco_ftw),
    .cfg_decim     (cfg_decim),
    .cfg_fft_cfg   (cfg_fft_cfg),
    .cfg_trig_cfg  (cfg_trig_cfg),
    .cfg_fs_dec    (cfg_fs_dec),
    .cfg_rbw       (cfg_rbw),
    .cfg_span      (cfg_span),
    .cfg_center_lo (cfg_center_lo),
    .cfg_center_hi (cfg_center_hi),
    .cfg_detector  (cfg_detector),
    .cfg_hold_en   (cfg_hold_en),
    .cfg_hold_clear(cfg_hold_clear),
    .cfg_zspan_en  (cfg_zspan_en),
    .cfg_zs_deem   (cfg_zs_deem),
    .cfg_nco_wr    (cfg_nco_wr),
    .cfg_decim_wr  (cfg_decim_wr),
    .st_hb         (st_hb),
    .st_busy       (st_busy),
    .st_ovf        (st_ovf),
    .st_zs         (zs_last),
    .st_trig_ts    (st_trig_ts),
    .st_seq        (st_seq),
    .st_drops      (st_drops),
    .st_bank       (st_bank),
    .st_peak_level (st_peak_level),
    .st_peak_bin   (st_peak_bin),
    .buf_raddr     (buf_raddr),
    .buf_re        (buf_re),
    .buf_rdata     (buf_rdata)
  );

  // ------------------------------------------------------------------
  // Spectrum buffer: 2 banks x 8192 words, one 0.01 dBFS bin per word.
  // ------------------------------------------------------------------
  (* ram_style = "block" *) reg [31:0] sbuf [0:16383];
  reg [13:0] sbuf_waddr;
  reg [31:0] sbuf_wdata;
  reg        sbuf_we;

  always @(posedge s_axi_aclk) begin
    if (sbuf_we) sbuf[sbuf_waddr] <= sbuf_wdata;
    if (buf_re)  buf_rdata <= sbuf[buf_raddr];
  end

  // ------------------------------------------------------------------
  // sys_cpu_clk -> l_clk quasi-static config handshake (FTW / decimation)
  // ------------------------------------------------------------------
  // Hold the bundle until the sample domain acknowledges capture. Writes
  // while l_clk is stopped coalesce into the most recent CSR values.
  reg        cfg_tog, cfg_pending;
  (* ASYNC_REG = "TRUE" *) reg ack_s1, ack_s2;
  (* ASYNC_REG = "TRUE" *) reg tog_s1, tog_s2;
  reg        tog_s3;
  reg [31:0] cfg_ftw_hold;
  reg [3:0]  cfg_dec_hold;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      cfg_tog      <= 1'b0;
      cfg_pending  <= 1'b0;
      ack_s1       <= 1'b0;
      ack_s2       <= 1'b0;
      cfg_ftw_hold <= 32'd0;
      cfg_dec_hold <= 4'd4;
    end else begin
      ack_s1 <= tog_s3;
      ack_s2 <= ack_s1;
      if (cfg_nco_wr || cfg_decim_wr)
        cfg_pending <= 1'b1;
      if ((cfg_tog == ack_s2) && (cfg_pending || cfg_nco_wr || cfg_decim_wr)) begin
        cfg_ftw_hold <= cfg_nco_ftw;
        cfg_dec_hold <= cfg_decim[3:0];
        cfg_tog      <= ~cfg_tog;
        cfg_pending  <= 1'b0;
      end
    end
  end

  reg [31:0] ftw_l;
  reg [3:0]  dec_l;
  (* ASYNC_REG = "TRUE" *) reg sa_en_meta, sa_en_l;

  always @(posedge l_clk) begin
    if (l_rst) begin
      tog_s1  <= 1'b0;
      tog_s2  <= 1'b0;
      tog_s3  <= 1'b0;
      ftw_l   <= 32'd0;
      dec_l   <= 4'd4;
      sa_en_meta <= 1'b0;
      sa_en_l <= 1'b0;
    end else begin
      tog_s1 <= cfg_tog;
      tog_s2 <= tog_s1;
      sa_en_meta <= cfg_ctrl[2];
      sa_en_l <= sa_en_meta;
      if (tog_s2 ^ tog_s3) begin
        ftw_l  <= cfg_ftw_hold;
        dec_l  <= cfg_dec_hold;
        tog_s3 <= tog_s2;
      end
    end
  end

  wire [3:0] dec_eff = (dec_l < 4'd2) ? 4'd2 : ((dec_l > 4'd8) ? 4'd8 : dec_l);

  // l_clk heartbeat (bit 9 toggles every 1024 l_clk cycles)
  reg [9:0] hb_cnt;
  always @(posedge l_clk) begin
    if (l_rst) hb_cnt <= 10'd0;
    else       hb_cnt <= hb_cnt + 10'd1;
  end
  assign st_hb = hb_cnt[9];

  // ------------------------------------------------------------------
  // DDC: NCO mixer -> CIC decimator
  // The AD9361 stream is 12-bit-scale (+-2048 = full scale) in the 16-bit
  // bus; scale the DDC input x16 (saturating) so the PL dBFS/window scale
  // uses the real 16-bit full-scale reference. The pass-through stays raw.
  // ------------------------------------------------------------------
  function signed [15:0] gain16;
    input signed [15:0] v;
    reg signed [19:0] t;
    begin
      t = v * 20'sd16;
      if (t > 20'sd32767) gain16 = 16'sd32767;
      else if (t < -20'sd32768) gain16 = -16'sd32768;
      else gain16 = t[15:0];
    end
  endfunction

  wire signed [15:0] ddc_i = gain16($signed(rx_in_data_i0));
  wire signed [15:0] ddc_q = gain16($signed(rx_in_data_q0));
  wire               mix_valid;
  wire signed [15:0] mix_i, mix_q;
  wire               cic_valid;
  wire signed [15:0] cic_i, cic_q;

  sa_nco_mixer u_mix (
    .clk       (l_clk),
    .rst       (l_rst),
    .ftw       (ftw_l),
    .in_valid  (rx_in_valid_i0),
    .in_i      (ddc_i),
    .in_q      (ddc_q),
    .out_valid (mix_valid),
    .out_i     (mix_i),
    .out_q     (mix_q)
  );

  sa_cic_decim #(.R_MAX(256), .W_IN(16), .W_INT(48), .DECIM_BITS(4)) u_cic (
    .clk       (l_clk),
    .rst       (l_rst),
    .decim_log (dec_eff),
    .in_valid  (mix_valid),
    .in_i      (mix_i),
    .in_q      (mix_q),
    .out_valid (cic_valid),
    .out_i     (cic_i),
    .out_q     (cic_q)
  );

  // ------------------------------------------------------------------
  // CDC: decimated IQ -> sys_cpu_clk
  // ------------------------------------------------------------------
  wire        fifo_full, fifo_empty, fifo_rd_valid;
  wire [31:0] fifo_rd_data;

  // FFT engine status (declared ahead of the read-enable expression)
  wire        fft_busy;
  wire        eng_commit;
  reg         wait_commit;

  wire fifo_rd_en = ~fifo_empty && ~fifo_rd_valid && cfg_ctrl[2] &&
                    ~fft_busy && ~wait_commit;

  ofdm_async_fifo #(.ADDR_W(12), .DATA_W(32)) u_sa_fifo (
    .wr_clk   (l_clk),
    .wr_rst   (l_rst),
    .wr_en    (cic_valid && sa_en_l),
    .wr_data  ({cic_q, cic_i}),
    .wr_full  (fifo_full),
    .rd_clk   (s_axi_aclk),
    .rd_rst   (~s_axi_aresetn),
    .rd_en    (fifo_rd_en),
    .rd_data  (fifo_rd_data),
    .rd_valid (fifo_rd_valid),
    .rd_empty (fifo_empty)
  );

  // FIFO overflow telemetry (approximate drop count: one per rising full edge)
  (* ASYNC_REG = "TRUE" *) reg of_s1, of_s2;
  reg of_s3;
  reg [31:0] drops_cnt;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      of_s1 <= 1'b0; of_s2 <= 1'b0; of_s3 <= 1'b0;
      drops_cnt <= 32'd0;
    end else begin
      of_s1 <= fifo_full;
      of_s2 <= of_s1;
      of_s3 <= of_s2;
      if (of_s2 && ~of_s3) drops_cnt <= drops_cnt + 32'd1;
    end
  end
  assign st_ovf  = of_s2;
  assign st_drops = drops_cnt;

  // ------------------------------------------------------------------
  // Window (indexed 0..N-1 by the slot sample counter)
  // ------------------------------------------------------------------
  reg  [LOG2_N-1:0] samp_idx;
  wire [15:0] samp_i = fifo_rd_data[15:0];
  wire [15:0] samp_q = fifo_rd_data[31:16];
  wire [2:0]  win_sel = cfg_fft_cfg[2:0];

  wire               win_valid;
  wire signed [15:0] win_i, win_q;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn)
      samp_idx <= {LOG2_N{1'b0}};
    else if (eng_commit)
      samp_idx <= {LOG2_N{1'b0}};
    else if (fifo_rd_valid)
      samp_idx <= (samp_idx == N_FFT-1) ? {LOG2_N{1'b0}} : samp_idx + 1'b1;
  end

  sa_window u_win (
    .clk       (s_axi_aclk),
    .rst       (~s_axi_aresetn),
    .win_sel   (win_sel),
    .log2n     (LOG2_N[3:0]),
    .in_valid  (fifo_rd_valid),
    .in_i      ($signed(samp_i)),
    .in_q      ($signed(samp_q)),
    .in_idx    ({{(14-LOG2_N){1'b0}}, samp_idx}),
    .out_valid (win_valid),
    .out_i     (win_i),
    .out_q     (win_q)
  );

  // ------------------------------------------------------------------
  // FFT engine
  // ------------------------------------------------------------------
  wire              eng_we;
  wire [LOG2_N-1:0] eng_bin;
  wire signed [15:0] eng_db;
  wire signed [15:0] eng_peak_level;
  wire [LOG2_N-1:0] eng_peak_bin;
  wire [31:0]       eng_frames;

  sa_fft_engine #(.LOG2_N(LOG2_N)) u_eng (
    .clk          (s_axi_aclk),
    .rst          (~s_axi_aresetn),
    .enable       (cfg_ctrl[2] && !cfg_zspan_en),
    .sample_valid (win_valid),
    .sample_i     (win_i),
    .sample_q     (win_q),
    .busy         (fft_busy),
    .out_we       (eng_we),
    .out_bin      (eng_bin),
    .out_db       (eng_db),
    .commit       (eng_commit),
    .peak_level   (eng_peak_level),
    .peak_bin     (eng_peak_bin),
    .frame_count  (eng_frames)
  );

  // ------------------------------------------------------------------
  // Zero-span power trace (Phase 4). Active after any in-flight FFT frame
  // commits; it uses the same decimated FIFO stream and writes the bank with
  // one 0.01 dBFS power sample per word.
  // ------------------------------------------------------------------
  wire zs_allow = cfg_ctrl[2] && cfg_zspan_en && !fft_busy && !wait_commit;
  wire              zs_we;
  wire [LOG2_N-1:0] zs_bin;
  wire signed [15:0] zs_db;
  wire              zs_commit;
  wire signed [15:0] zs_peak_level;
  wire [LOG2_N-1:0] zs_peak_bin;
  wire [LOG2_N-1:0] zs_trig_bin;
  wire              zs_trig_valid;

  sa_zerospan #(.N_SAMP(N_FFT), .LOG2_N(LOG2_N)) u_zspan (
    .clk          (s_axi_aclk),
    .rst          (~s_axi_aresetn),
    .enable       (zs_allow),
    .sample_valid (fifo_rd_valid),
    .sample_i     ($signed(samp_i)),
    .sample_q     ($signed(samp_q)),
    .deem         (cfg_zs_deem),
    .we           (zs_we),
    .bin_out      (zs_bin),
    .db_out       (zs_db),
    .commit       (zs_commit),
    .peak_level   (zs_peak_level),
    .peak_bin     (zs_peak_bin),
    .trig_en      (cfg_trig_cfg[0]),
    .trig_edge    (cfg_trig_cfg[1]),
    .trig_level   ($signed(cfg_trig_cfg[31:16])),
    .trig_bin_out (zs_trig_bin),
    .trig_valid_out (zs_trig_valid)
  );

  // ------------------------------------------------------------------
  // Max-hold trace + banked spectrum writes.
  // The hold RAM keeps a per-bin maximum across frames so transients that
  // occur between the daemon's 30 fps reads are still delivered. A TRACE
  // write clears the hold until the next commit, or enables/disables it.
  // ------------------------------------------------------------------
  reg        write_bank, read_bank;
  reg [31:0] frame_seq;
  reg        hold_ok;
  reg [1:0]  clr_hold_cnt;

  (* ram_style = "block" *) reg signed [15:0] hold_mem [0:N_FFT-1];
  reg [LOG2_N-1:0]  h_raddr;
  reg signed [15:0] h_q;
  reg               hv0, hv1;
  reg [LOG2_N-1:0]  hb1, hb2;
  reg signed [15:0] hd1, hd2;
  reg signed [15:0] merged;
  reg signed [15:0] sl_peak_lvl;
  reg [LOG2_N-1:0]  sl_peak_bin;
  reg [2:0]         commit_d;
  reg [2:0]         zs_commit_d;
  reg               dump_active;
  reg               zbuf_we;
  reg [13:0]        zbuf_waddr;
  reg [31:0]        zbuf_wdata;
  reg signed [15:0] peak_level_r;
  reg [LOG2_N-1:0]  peak_bin_r;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      write_bank <= 1'b0;
      read_bank  <= 1'b0;
      frame_seq  <= 32'd0;
      hold_ok    <= 1'b0;
      clr_hold_cnt <= 2'd0;
      h_raddr <= {LOG2_N{1'b0}}; h_q <= 16'sd0;
      hv0 <= 1'b0; hv1 <= 1'b0;
      hb1 <= {LOG2_N{1'b0}}; hb2 <= {LOG2_N{1'b0}}; hd1 <= 16'sd0; hd2 <= 16'sd0;
      merged <= 16'sd0;
      sl_peak_lvl <= -16'sd32768; sl_peak_bin <= {LOG2_N{1'b0}};
      commit_d <= 3'd0;
      zs_commit_d <= 3'd0; dump_active <= 1'b0; zbuf_we <= 1'b0; zs_last <= 1'b0;
      trig_valid_r <= 1'b0; trig_bin_r <= {LOG2_N{1'b0}}; zbuf_waddr <= 14'd0; zbuf_wdata <= 32'd0;
      peak_level_r <= -16'sd32768; peak_bin_r <= {LOG2_N{1'b0}};
      sbuf_we    <= 1'b0;
      sbuf_waddr <= 14'd0;
      sbuf_wdata <= 32'd0;
      wait_commit <= 1'b0;
    end else begin
      // Synchronous hold-RAM read
      h_q <= hold_mem[h_raddr];

      if (cfg_hold_clear)
        clr_hold_cnt <= dump_active ? 2'd2 : 2'd1;

      // Stage 0: issue the hold read for the incoming bin
      hv0 <= eng_we;
      if (eng_we) begin
        h_raddr <= eng_bin;
        hb1     <= eng_bin;
        hd1     <= eng_db;
      end
      // Stage 1
      hv1 <= hv0;
      hb2 <= hb1;
      hd2 <= hd1;

      // Stage 2: merge, write hold + bank, track the held peak
      sbuf_we <= 1'b0;
      if (hv1 && !zs_allow) begin
        if (cfg_hold_en && hold_ok && (clr_hold_cnt == 2'd0))
          merged = (h_q > hd2) ? h_q : hd2;
        else
          merged = hd2;
        hold_mem[hb2] <= merged;
        sbuf_we    <= 1'b1;
        sbuf_waddr <= (write_bank ? 14'h2000 : 14'h0000) +
                      {{(14-LOG2_N){1'b0}}, hb2};
        sbuf_wdata <= {{16{merged[15]}}, merged};
        if (merged > sl_peak_lvl) begin
          sl_peak_lvl <= merged;
          sl_peak_bin <= hb2;
        end
      end

      // Zero-span write + delayed commit
      zbuf_we    <= 1'b0;
      if (zs_we && zs_allow) begin
        zbuf_we    <= 1'b1;
        zbuf_waddr <= (write_bank ? 14'h2000 : 14'h0000) +
                      {{(14-LOG2_N){1'b0}}, zs_bin};
        zbuf_wdata <= {{16{zs_db[15]}}, zs_db};
      end
      if (eng_we) dump_active <= 1'b1;
      zs_commit_d <= {zs_commit_d[1:0], zs_commit};
      if (zs_commit_d[2]) begin
        frame_seq   <= frame_seq + 32'd1;
        read_bank   <= write_bank;
        write_bank  <= ~write_bank;
        peak_level_r <= zs_peak_level;
        peak_bin_r   <= zs_peak_bin;
        zs_last      <= 1'b1;
        trig_valid_r <= zs_trig_valid;
        trig_bin_r   <= zs_trig_bin;
        sl_peak_lvl  <= -16'sd32768;
        sl_peak_bin  <= {LOG2_N{1'b0}};
      end
      // Zero-span owns the bank while active (FFT/hold writes are held off)
      if (zbuf_we) begin
        sbuf_we    <= 1'b1;
        sbuf_waddr <= zbuf_waddr;
        sbuf_wdata <= zbuf_wdata;
      end

      // Delay the commit three cycles so the last bin's merge (and bank
      // write) completes before the bank flip and peak publish.
      commit_d <= {commit_d[1:0], eng_commit};
      if (commit_d[2]) begin
        dump_active  <= 1'b0;
        zs_last      <= 1'b0;
        trig_valid_r <= 1'b0;
        frame_seq    <= frame_seq + 32'd1;
        read_bank    <= write_bank;
        write_bank   <= ~write_bank;
        wait_commit  <= 1'b0;
        hold_ok      <= 1'b1;
        if (clr_hold_cnt != 2'd0)
          clr_hold_cnt <= clr_hold_cnt - 2'd1;
        peak_level_r <= sl_peak_lvl;
        peak_bin_r   <= sl_peak_bin;
        sl_peak_lvl  <= -16'sd32768;
        sl_peak_bin  <= {LOG2_N{1'b0}};
      end else if (fft_busy) begin
        // Hold input reads until the dump tail is committed so that the
        // window index and the engine capture index restart together at 0.
        wait_commit <= 1'b1;
      end
    end
  end

  assign st_seq        = frame_seq;
  assign st_bank       = read_bank;
  assign st_peak_level = peak_level_r;
  assign st_peak_bin   = {{(16-LOG2_N){1'b0}}, peak_bin_r};
  assign st_busy       = fft_busy;
  assign st_trig_ts    = trig_valid_r ? {20'd0, trig_bin_r} : 32'hFFFFFFFF;

endmodule
