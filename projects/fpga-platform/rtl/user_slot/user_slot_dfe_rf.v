`timescale 1ns/1ps
// PlutoSky fpga-platform user DSP slot (profile: dfe_rf).
// Splices cleanly into channel-0 RX and TX IQ streams on l_clk, with runtime
// AXI4-Lite CSR control and telemetry at 0x43C0_0000. All datapath and
// telemetry arithmetic is flip-flop pipelined for 250 MHz timing closure.
// Defaults to bit-exact bypass (RX_BYPASS=1, TX_BYPASS=1) out of reset.
module user_slot_dfe_rf (
  // AXI4-Lite slave (sys_cpu_clk = 100 MHz)
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn" *)
  input  wire        s_axi_aclk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input  wire        s_axi_aresetn,

  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWADDR" *)
  (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 12, FREQ_HZ 100000000" *)
  input  wire [11:0] s_axi_awaddr,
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
  input  wire [11:0] s_axi_araddr,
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

  // AD9361 datapath clock and reset
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 l_clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_RESET l_rst" *)
  input  wire        l_clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 l_rst RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
  input  wire        l_rst,

  // RX channel-0 splice (axi_ad9361 -> user_slot_0 -> rx_fir_decimator)
  input  wire        rx_in_valid_i0,
  input  wire        rx_in_enable_i0,
  input  wire [15:0] rx_in_data_i0,
  input  wire        rx_in_valid_q0,
  input  wire        rx_in_enable_q0,
  input  wire [15:0] rx_in_data_q0,

  output reg         rx_out_valid_i0,
  output reg         rx_out_enable_i0,
  output reg  [15:0] rx_out_data_i0,
  output reg         rx_out_valid_q0,
  output reg         rx_out_enable_q0,
  output reg  [15:0] rx_out_data_q0,

  // TX channel-0 splice (tx_fir_interpolator -> user_slot_0 -> axi_ad9361)
  input  wire        tx_valid_i0,
  input  wire        tx_enable_i0,
  input  wire [15:0] tx_in_data_i0,
  input  wire        tx_valid_q0,
  input  wire        tx_enable_q0,
  input  wire [15:0] tx_in_data_q0,

  output reg  [15:0] tx_out_data_i0,
  output reg  [15:0] tx_out_data_q0
);

  // Synced control signals from CSR
  wire        lclk_rx_bypass;
  wire        lclk_tx_bypass;
  wire        lclk_rx_dc_en;
  wire        lclk_tx_clip_en;
  wire [3:0]  lclk_rx_dc_shift;
  wire [15:0] lclk_tx_clip_thresh;
  wire [11:0] lclk_rx_clip_thresh;
  wire        lclk_stat_clear_pulse;

  // Live telemetry in l_clk domain
  reg  [15:0] rx_peak_i_reg;
  reg  [15:0] rx_peak_q_reg;
  reg  [31:0] rx_clip_cnt_reg;
  reg  [15:0] tx_peak_i_reg;
  reg  [15:0] tx_peak_q_reg;
  reg  [31:0] tx_clip_cnt_reg;
  reg  [31:0] rx_sample_cnt_reg;
  reg  [31:0] tx_sample_cnt_reg;

  wire signed [11:0] dc_out_i0;
  wire signed [11:0] dc_out_q0;
  wire signed [11:0] dc_est_i0;
  wire signed [11:0] dc_est_q0;

  user_slot_axi_csr u_csr (
    .s_axi_aclk            (s_axi_aclk),
    .s_axi_aresetn         (s_axi_aresetn),
    .s_axi_awaddr          (s_axi_awaddr),
    .s_axi_awvalid         (s_axi_awvalid),
    .s_axi_awready         (s_axi_awready),
    .s_axi_wdata           (s_axi_wdata),
    .s_axi_wstrb           (s_axi_wstrb),
    .s_axi_wvalid          (s_axi_wvalid),
    .s_axi_wready          (s_axi_wready),
    .s_axi_bresp           (s_axi_bresp),
    .s_axi_bvalid          (s_axi_bvalid),
    .s_axi_bready          (s_axi_bready),
    .s_axi_araddr          (s_axi_araddr),
    .s_axi_arvalid         (s_axi_arvalid),
    .s_axi_arready         (s_axi_arready),
    .s_axi_rdata           (s_axi_rdata),
    .s_axi_rresp           (s_axi_rresp),
    .s_axi_rvalid          (s_axi_rvalid),
    .s_axi_rready          (s_axi_rready),
    .l_clk                 (l_clk),
    .l_rst                 (l_rst),
    .lclk_rx_bypass        (lclk_rx_bypass),
    .lclk_tx_bypass        (lclk_tx_bypass),
    .lclk_rx_dc_en         (lclk_rx_dc_en),
    .lclk_tx_clip_en       (lclk_tx_clip_en),
    .lclk_rx_dc_shift      (lclk_rx_dc_shift),
    .lclk_tx_clip_thresh   (lclk_tx_clip_thresh),
    .lclk_rx_clip_thresh   (lclk_rx_clip_thresh),
    .lclk_stat_clear_pulse (lclk_stat_clear_pulse),
    .lclk_rx_peak_i        (rx_peak_i_reg),
    .lclk_rx_peak_q        (rx_peak_q_reg),
    .lclk_rx_clip_cnt      (rx_clip_cnt_reg),
    .lclk_tx_peak_i        (tx_peak_i_reg),
    .lclk_tx_peak_q        (tx_peak_q_reg),
    .lclk_tx_clip_cnt      (tx_clip_cnt_reg),
    .lclk_rx_dc_i          (dc_est_i0),
    .lclk_rx_dc_q          (dc_est_q0),
    .lclk_rx_sample_cnt    (rx_sample_cnt_reg),
    .lclk_tx_sample_cnt    (tx_sample_cnt_reg)
  );

  // -------------------------------------------------------------------------
  // RX stage 1: input boundary registers (isolates axi_ad9361 routing)
  // -------------------------------------------------------------------------
  reg        rx_s1_valid_i0, rx_s1_valid_q0;
  reg        rx_s1_enable_i0, rx_s1_enable_q0;
  reg [15:0] rx_s1_data_i0, rx_s1_data_q0;

  // RX stage 2 & 3: aligned valid/enable + bypass data matching 2-stage DC blocker latency
  reg        rx_s2_valid_i0, rx_s2_valid_q0;
  reg        rx_s2_enable_i0, rx_s2_enable_q0;
  reg [15:0] rx_s2_data_i0, rx_s2_data_q0;

  reg        rx_s3_valid_i0, rx_s3_valid_q0;
  reg        rx_s3_enable_i0, rx_s3_enable_q0;
  reg [15:0] rx_s3_data_i0, rx_s3_data_q0;

  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_s1_valid_i0  <= 1'b0;
      rx_s1_valid_q0  <= 1'b0;
      rx_s1_enable_i0 <= 1'b0;
      rx_s1_enable_q0 <= 1'b0;
      rx_s1_data_i0   <= 16'd0;
      rx_s1_data_q0   <= 16'd0;
      rx_s2_valid_i0  <= 1'b0;
      rx_s2_valid_q0  <= 1'b0;
      rx_s2_enable_i0 <= 1'b0;
      rx_s2_enable_q0 <= 1'b0;
      rx_s2_data_i0   <= 16'd0;
      rx_s2_data_q0   <= 16'd0;
      rx_s3_valid_i0  <= 1'b0;
      rx_s3_valid_q0  <= 1'b0;
      rx_s3_enable_i0 <= 1'b0;
      rx_s3_enable_q0 <= 1'b0;
      rx_s3_data_i0   <= 16'd0;
      rx_s3_data_q0   <= 16'd0;
    end else begin
      rx_s1_valid_i0  <= rx_in_valid_i0;
      rx_s1_valid_q0  <= rx_in_valid_q0;
      rx_s1_enable_i0 <= rx_in_enable_i0;
      rx_s1_enable_q0 <= rx_in_enable_q0;
      if (rx_in_valid_i0) rx_s1_data_i0 <= rx_in_data_i0;
      if (rx_in_valid_q0) rx_s1_data_q0 <= rx_in_data_q0;

      rx_s2_valid_i0  <= rx_s1_valid_i0;
      rx_s2_valid_q0  <= rx_s1_valid_q0;
      rx_s2_enable_i0 <= rx_s1_enable_i0;
      rx_s2_enable_q0 <= rx_s1_enable_q0;
      if (rx_s1_valid_i0) rx_s2_data_i0 <= rx_s1_data_i0;
      if (rx_s1_valid_q0) rx_s2_data_q0 <= rx_s1_data_q0;

      rx_s3_valid_i0  <= rx_s2_valid_i0;
      rx_s3_valid_q0  <= rx_s2_valid_q0;
      rx_s3_enable_i0 <= rx_s2_enable_i0;
      rx_s3_enable_q0 <= rx_s2_enable_q0;
      if (rx_s2_valid_i0) rx_s3_data_i0 <= rx_s2_data_i0;
      if (rx_s2_valid_q0) rx_s3_data_q0 <= rx_s2_data_q0;
    end
  end

  wire rx_dc_active = (~lclk_rx_bypass) & lclk_rx_dc_en;

  dfe_dc_blocker #(
    .WIDTH     (12),
    .ACC_WIDTH (26)
  ) u_rx_dc_i0 (
    .clk      (l_clk),
    .rst      (l_rst),
    .en       (rx_dc_active),
    .valid_in (rx_s1_valid_i0),
    .shift_k  (lclk_rx_dc_shift),
    .in_data  (rx_s1_data_i0[11:0]),
    .out_data (dc_out_i0),
    .dc_est   (dc_est_i0)
  );

  dfe_dc_blocker #(
    .WIDTH     (12),
    .ACC_WIDTH (26)
  ) u_rx_dc_q0 (
    .clk      (l_clk),
    .rst      (l_rst),
    .en       (rx_dc_active),
    .valid_in (rx_s1_valid_q0),
    .shift_k  (lclk_rx_dc_shift),
    .in_data  (rx_s1_data_q0[11:0]),
    .out_data (dc_out_q0),
    .dc_est   (dc_est_q0)
  );

  // RX stage 4: registered output mux directly into rx_fir_decimator
  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_out_valid_i0  <= 1'b0;
      rx_out_enable_i0 <= 1'b0;
      rx_out_data_i0   <= 16'd0;
      rx_out_valid_q0  <= 1'b0;
      rx_out_enable_q0 <= 1'b0;
      rx_out_data_q0   <= 16'd0;
    end else begin
      rx_out_valid_i0  <= rx_s3_valid_i0;
      rx_out_enable_i0 <= rx_s3_enable_i0;
      rx_out_data_i0   <= rx_dc_active ? {{4{dc_out_i0[11]}}, dc_out_i0} : rx_s3_data_i0;
      rx_out_valid_q0  <= rx_s3_valid_q0;
      rx_out_enable_q0 <= rx_s3_enable_q0;
      rx_out_data_q0   <= rx_dc_active ? {{4{dc_out_q0[11]}}, dc_out_q0} : rx_s3_data_q0;
    end
  end

  // RX magnitude / peak / clip monitor (2-stage registered pipeline)
  wire signed [12:0] rx_i_s = $signed({rx_s1_data_i0[11], rx_s1_data_i0[11:0]});
  wire signed [12:0] rx_q_s = $signed({rx_s1_data_q0[11], rx_s1_data_q0[11:0]});
  wire [12:0]        rx_abs_i_w = rx_i_s[12] ? (~rx_i_s + 13'd1) : rx_i_s;
  wire [12:0]        rx_abs_q_w = rx_q_s[12] ? (~rx_q_s + 13'd1) : rx_q_s;

  reg [12:0] rx_abs_i_d2, rx_abs_q_d2;
  reg        rx_mon_vld_i_d2, rx_mon_vld_q_d2;

  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_abs_i_d2     <= 13'd0;
      rx_abs_q_d2     <= 13'd0;
      rx_mon_vld_i_d2 <= 1'b0;
      rx_mon_vld_q_d2 <= 1'b0;
    end else begin
      rx_mon_vld_i_d2 <= rx_s1_valid_i0;
      rx_mon_vld_q_d2 <= rx_s1_valid_q0;
      if (rx_s1_valid_i0) rx_abs_i_d2 <= rx_abs_i_w;
      if (rx_s1_valid_q0) rx_abs_q_d2 <= rx_abs_q_w;
    end
  end

  // -------------------------------------------------------------------------
  // TX stage 1: boundary capture from tx_fir_interpolator (breaks -2.9ns path)
  // -------------------------------------------------------------------------
  reg        tx_s1_vld_i0, tx_s1_vld_q0;
  reg [15:0] tx_s1_data_i0, tx_s1_data_q0;

  always @(posedge l_clk) begin
    if (l_rst) begin
      tx_s1_vld_i0  <= 1'b0;
      tx_s1_vld_q0  <= 1'b0;
      tx_s1_data_i0 <= 16'd0;
      tx_s1_data_q0 <= 16'd0;
    end else begin
      tx_s1_vld_i0 <= tx_valid_i0;
      tx_s1_vld_q0 <= tx_valid_q0;
      if (tx_valid_i0) tx_s1_data_i0 <= tx_in_data_i0;
      if (tx_valid_q0) tx_s1_data_q0 <= tx_in_data_q0;
    end
  end

  // TX stage 2: symmetric signed clipper + registered magnitude monitor
  wire               tx_clip_active = (~lclk_tx_bypass) & lclk_tx_clip_en;
  wire signed [15:0] tx_lim_pos = $signed({1'b0, lclk_tx_clip_thresh[14:0]});
  wire signed [15:0] tx_lim_neg = -$signed({1'b0, lclk_tx_clip_thresh[14:0]});
  wire signed [15:0] tx_i_s     = $signed(tx_s1_data_i0);
  wire signed [15:0] tx_q_s     = $signed(tx_s1_data_q0);

  wire tx_i_hi = (tx_i_s > tx_lim_pos);
  wire tx_i_lo = (tx_i_s < tx_lim_neg);
  wire tx_q_hi = (tx_q_s > tx_lim_pos);
  wire tx_q_lo = (tx_q_s < tx_lim_neg);

  wire [15:0] tx_clipped_i = tx_i_hi ? tx_lim_pos : (tx_i_lo ? tx_lim_neg : tx_s1_data_i0);
  wire [15:0] tx_clipped_q = tx_q_hi ? tx_lim_pos : (tx_q_lo ? tx_lim_neg : tx_s1_data_q0);

  wire signed [16:0] tx_i_w = $signed({tx_s1_data_i0[15], tx_s1_data_i0});
  wire signed [16:0] tx_q_w = $signed({tx_s1_data_q0[15], tx_s1_data_q0});
  wire [16:0]        tx_abs_i_w = tx_i_w[16] ? (~tx_i_w + 17'd1) : tx_i_w;
  wire [16:0]        tx_abs_q_w = tx_q_w[16] ? (~tx_q_w + 17'd1) : tx_q_w;
  wire [15:0]        tx_mag_i_w = tx_abs_i_w[16] ? 16'h7FFF : tx_abs_i_w[15:0];
  wire [15:0]        tx_mag_q_w = tx_abs_q_w[16] ? 16'h7FFF : tx_abs_q_w[15:0];

  reg [15:0] tx_mag_i_d2, tx_mag_q_d2;
  reg        tx_mon_vld_i_d2, tx_mon_vld_q_d2;
  reg        tx_clip_hit_d2;

  always @(posedge l_clk) begin
    if (l_rst) begin
      tx_out_data_i0  <= 16'd0;
      tx_out_data_q0  <= 16'd0;
      tx_mag_i_d2     <= 16'd0;
      tx_mag_q_d2     <= 16'd0;
      tx_mon_vld_i_d2 <= 1'b0;
      tx_mon_vld_q_d2 <= 1'b0;
      tx_clip_hit_d2  <= 1'b0;
    end else begin
      if (tx_s1_vld_i0) begin
        tx_out_data_i0 <= tx_clip_active ? tx_clipped_i : tx_s1_data_i0;
        tx_mag_i_d2    <= tx_mag_i_w;
      end
      if (tx_s1_vld_q0) begin
        tx_out_data_q0 <= tx_clip_active ? tx_clipped_q : tx_s1_data_q0;
        tx_mag_q_d2    <= tx_mag_q_w;
      end
      tx_mon_vld_i_d2 <= tx_s1_vld_i0;
      tx_mon_vld_q_d2 <= tx_s1_vld_q0;
      tx_clip_hit_d2  <= tx_clip_active && (
                           (tx_s1_vld_i0 && (tx_i_hi || tx_i_lo)) ||
                           (tx_s1_vld_q0 && (tx_q_hi || tx_q_lo)));
    end
  end

  // Telemetry accumulators (comparing against already-registered magnitudes)
  wire rx_clip_hit_d2 = (rx_mon_vld_i_d2 && (rx_abs_i_d2 > {1'b0, lclk_rx_clip_thresh})) ||
                        (rx_mon_vld_q_d2 && (rx_abs_q_d2 > {1'b0, lclk_rx_clip_thresh}));

  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_peak_i_reg     <= 16'd0;
      rx_peak_q_reg     <= 16'd0;
      rx_clip_cnt_reg   <= 32'd0;
      tx_peak_i_reg     <= 16'd0;
      tx_peak_q_reg     <= 16'd0;
      tx_clip_cnt_reg   <= 32'd0;
      rx_sample_cnt_reg <= 32'd0;
      tx_sample_cnt_reg <= 32'd0;
    end else begin
      if (rx_mon_vld_i_d2) rx_sample_cnt_reg <= rx_sample_cnt_reg + 32'd1;
      if (tx_mon_vld_i_d2) tx_sample_cnt_reg <= tx_sample_cnt_reg + 32'd1;

      if (lclk_stat_clear_pulse) begin
        rx_peak_i_reg   <= 16'd0;
        rx_peak_q_reg   <= 16'd0;
        rx_clip_cnt_reg <= 32'd0;
        tx_peak_i_reg   <= 16'd0;
        tx_peak_q_reg   <= 16'd0;
        tx_clip_cnt_reg <= 32'd0;
      end else begin
        if (rx_mon_vld_i_d2 && ({3'd0, rx_abs_i_d2} > rx_peak_i_reg)) begin
          rx_peak_i_reg <= {3'd0, rx_abs_i_d2};
        end
        if (rx_mon_vld_q_d2 && ({3'd0, rx_abs_q_d2} > rx_peak_q_reg)) begin
          rx_peak_q_reg <= {3'd0, rx_abs_q_d2};
        end
        if (rx_clip_hit_d2 && (rx_clip_cnt_reg != 32'hFFFFFFFF)) begin
          rx_clip_cnt_reg <= rx_clip_cnt_reg + 32'd1;
        end
        if (tx_mon_vld_i_d2 && (tx_mag_i_d2 > tx_peak_i_reg)) begin
          tx_peak_i_reg <= tx_mag_i_d2;
        end
        if (tx_mon_vld_q_d2 && (tx_mag_q_d2 > tx_peak_q_reg)) begin
          tx_peak_q_reg <= tx_mag_q_d2;
        end
        if (tx_clip_hit_d2 && (tx_clip_cnt_reg != 32'hFFFFFFFF)) begin
          tx_clip_cnt_reg <= tx_clip_cnt_reg + 32'd1;
        end
      end
    end
  end

endmodule
