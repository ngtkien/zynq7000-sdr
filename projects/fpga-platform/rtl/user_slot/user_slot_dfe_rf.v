`timescale 1ns/1ps
// PlutoSky fpga-platform user DSP slot (profile: dfe_rf v2.0).
// Splices cleanly into channel-0 RX and TX IQ streams on l_clk, with runtime
// AXI4-Lite CSR control and telemetry at 0x43C0_0000. All datapath and
// telemetry arithmetic is flip-flop pipelined for 250 MHz timing closure.
// Defaults to bit-exact bypass (RX_BYPASS=1, TX_BYPASS=1) out of reset.
// Pipeline latencies: RX = 7 l_clk cycles, TX = 17 l_clk cycles.
module user_slot_dfe_rf (
  // AXI4-Lite slave (sys_cpu_clk = 100 MHz)
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn, FREQ_HZ 100000000" *)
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

  // AD9361 datapath clock and reset (plain wires — avoid bogus IP Integrator bus inference)
  (* X_INTERFACE_IGNORE = "true" *)
  input  wire        l_clk,
  (* X_INTERFACE_IGNORE = "true" *)
  input  wire        l_rst,

  // RX channel-0 splice (axi_ad9361 -> user_slot_0 -> rx_fir_decimator)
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
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] rx_out_data_q0,

  // TX channel-0 splice (tx_fir_interpolator -> user_slot_0 -> axi_ad9361)
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] tx_in_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] tx_in_data_q0,

  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] tx_out_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] tx_out_data_q0
);

  // Synced control signals from CSR
  wire        lclk_rx_bypass;
  wire        lclk_tx_bypass;
  wire        lclk_rx_dc_en;
  wire        lclk_tx_clip_en;
  wire [3:0]  lclk_rx_dc_shift;
  wire        lclk_rx_iq_en;
  wire        lclk_tx_cfr_mode;
  wire        lclk_tx_gate_en;
  wire        lclk_tx_burst_mute;
  wire [15:0] lclk_tx_clip_thresh;
  wire [11:0] lclk_rx_clip_thresh;
  wire signed [15:0] lclk_rx_iq_gain_i;
  wire signed [15:0] lclk_rx_iq_gain_q;
  wire signed [15:0] lclk_rx_iq_phase_c;
  wire [15:0] lclk_tx_ramp_step;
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
  wire [31:0] rx_pwr_avg_w;
  wire [31:0] tx_pwr_avg_w;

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
    .lclk_rx_iq_en         (lclk_rx_iq_en),
    .lclk_tx_cfr_mode      (lclk_tx_cfr_mode),
    .lclk_tx_gate_en       (lclk_tx_gate_en),
    .lclk_tx_burst_mute    (lclk_tx_burst_mute),
    .lclk_tx_clip_thresh   (lclk_tx_clip_thresh),
    .lclk_rx_clip_thresh   (lclk_rx_clip_thresh),
    .lclk_rx_iq_gain_i     (lclk_rx_iq_gain_i),
    .lclk_rx_iq_gain_q     (lclk_rx_iq_gain_q),
    .lclk_rx_iq_phase_c    (lclk_rx_iq_phase_c),
    .lclk_tx_ramp_step     (lclk_tx_ramp_step),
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
    .lclk_tx_sample_cnt    (tx_sample_cnt_reg),
    .lclk_rx_pwr_avg       (rx_pwr_avg_w),
    .lclk_tx_pwr_avg       (tx_pwr_avg_w)
  );

  // -------------------------------------------------------------------------
  // RX stages 1..3: boundary capture + DC blocker (with matched bypass)
  // -------------------------------------------------------------------------
  reg        rx_s1_valid_i0, rx_s1_valid_q0;
  reg        rx_s1_enable_i0, rx_s1_enable_q0;
  reg [15:0] rx_s1_data_i0, rx_s1_data_q0;

  reg        rx_s2_valid_i0, rx_s2_valid_q0;
  reg        rx_s2_enable_i0, rx_s2_enable_q0;
  reg [15:0] rx_s2_data_i0, rx_s2_data_q0;

  reg        rx_s3_valid_i0, rx_s3_valid_q0;
  reg        rx_s3_enable_i0, rx_s3_enable_q0;
  reg [15:0] rx_s3_data_i0, rx_s3_data_q0;

  reg        rx_s4_valid_i0, rx_s4_valid_q0;
  reg        rx_s4_enable_i0, rx_s4_enable_q0;
  reg [15:0] rx_s4_data_i0, rx_s4_data_q0;

  wire rx_dc_active = (~lclk_rx_bypass) & lclk_rx_dc_en;
  wire rx_iq_active = (~lclk_rx_bypass) & lclk_rx_iq_en;

  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_s1_valid_i0  <= 1'b0; rx_s1_valid_q0  <= 1'b0;
      rx_s1_enable_i0 <= 1'b0; rx_s1_enable_q0 <= 1'b0;
      rx_s1_data_i0   <= 16'd0; rx_s1_data_q0  <= 16'd0;
      rx_s2_valid_i0  <= 1'b0; rx_s2_valid_q0  <= 1'b0;
      rx_s2_enable_i0 <= 1'b0; rx_s2_enable_q0 <= 1'b0;
      rx_s2_data_i0   <= 16'd0; rx_s2_data_q0  <= 16'd0;
      rx_s3_valid_i0  <= 1'b0; rx_s3_valid_q0  <= 1'b0;
      rx_s3_enable_i0 <= 1'b0; rx_s3_enable_q0 <= 1'b0;
      rx_s3_data_i0   <= 16'd0; rx_s3_data_q0  <= 16'd0;
      rx_s4_valid_i0  <= 1'b0; rx_s4_valid_q0  <= 1'b0;
      rx_s4_enable_i0 <= 1'b0; rx_s4_enable_q0 <= 1'b0;
      rx_s4_data_i0   <= 16'd0; rx_s4_data_q0  <= 16'd0;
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

      rx_s4_valid_i0  <= rx_s3_valid_i0;
      rx_s4_valid_q0  <= rx_s3_valid_q0;
      rx_s4_enable_i0 <= rx_s3_enable_i0;
      rx_s4_enable_q0 <= rx_s3_enable_q0;
      if (rx_s3_valid_i0) rx_s4_data_i0 <= rx_dc_active ? {{4{dc_out_i0[11]}}, dc_out_i0} : rx_s3_data_i0;
      if (rx_s3_valid_q0) rx_s4_data_q0 <= rx_dc_active ? {{4{dc_out_q0[11]}}, dc_out_q0} : rx_s3_data_q0;
    end
  end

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

  // RX stages 5..7: pipelined 2x2 IQ imbalance compensator (total RX latency = 7 cycles)
  wire        iq_out_valid_w;
  wire        iq_out_ei_w, iq_out_eq_w;
  wire [15:0] iq_out_i_w, iq_out_q_w;

  dfe_iq_comp u_rx_iq_comp (
    .clk          (l_clk),
    .rst          (l_rst),
    .en           (rx_iq_active),
    .valid_in     (rx_s4_valid_i0),
    .enable_i_in  (rx_s4_enable_i0),
    .enable_q_in  (rx_s4_enable_q0),
    .in_full_i    (rx_s4_data_i0),
    .in_full_q    (rx_s4_data_q0),
    .gain_i       (lclk_rx_iq_gain_i),
    .gain_q       (lclk_rx_iq_gain_q),
    .phase_c      (lclk_rx_iq_phase_c),
    .valid_out    (iq_out_valid_w),
    .enable_i_out (iq_out_ei_w),
    .enable_q_out (iq_out_eq_w),
    .out_full_i   (iq_out_i_w),
    .out_full_q   (iq_out_q_w)
  );

  always @(*) begin
    rx_out_valid_i0  = iq_out_valid_w;
    rx_out_valid_q0  = iq_out_valid_w;
    rx_out_enable_i0 = iq_out_ei_w;
    rx_out_enable_q0 = iq_out_eq_w;
    rx_out_data_i0   = iq_out_i_w;
    rx_out_data_q0   = iq_out_q_w;
  end

  // RX magnitude / peak / clip monitor (after s1 boundary register)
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

  // Post-slot RX power meter (12-bit LSB^2)
  dfe_pwr_meter u_rx_pwr (
    .clk         (l_clk),
    .rst         (l_rst),
    .clear_pulse (lclk_stat_clear_pulse),
    .valid_in    (iq_out_valid_w),
    .in_i        (iq_out_i_w[11:0]),
    .in_q        (iq_out_q_w[11:0]),
    .pwr_avg     (rx_pwr_avg_w)
  );

  // -------------------------------------------------------------------------
  // TX path: 17-stage pipelined rectangular/polar CFR + burst envelope ramp
  // -------------------------------------------------------------------------
  wire               tx_cfr_valid_w;
  wire signed [15:0] tx_cfr_out_i_w, tx_cfr_out_q_w;
  wire        [15:0] tx_cfr_mag_i_w, tx_cfr_mag_q_w;
  wire               tx_cfr_clip_hit_w;

  dfe_tx_cfr_ramp u_tx_cfr (
    .clk          (l_clk),
    .rst          (l_rst),
    .tx_bypass    (lclk_tx_bypass),
    .clip_en      (lclk_tx_clip_en),
    .cfr_mode     (lclk_tx_cfr_mode),
    .gate_en      (lclk_tx_gate_en),
    .burst_mute   (lclk_tx_burst_mute),
    .clip_thresh  (lclk_tx_clip_thresh),
    .ramp_step    (lclk_tx_ramp_step),
    .valid_i      (tx_valid_i0),
    .valid_q      (tx_valid_q0),
    .in_i         (tx_in_data_i0),
    .in_q         (tx_in_data_q0),
    .out_valid    (tx_cfr_valid_w),
    .out_i        (tx_cfr_out_i_w),
    .out_q        (tx_cfr_out_q_w),
    .out_mag_i    (tx_cfr_mag_i_w),
    .out_mag_q    (tx_cfr_mag_q_w),
    .clip_hit_out (tx_cfr_clip_hit_w)
  );

  always @(*) begin
    tx_out_data_i0 = tx_cfr_out_i_w;
    tx_out_data_q0 = tx_cfr_out_q_w;
  end

  // Post-slot TX power meter (top 12 DAC bits [15:4] in 12-bit LSB^2)
  dfe_pwr_meter u_tx_pwr (
    .clk         (l_clk),
    .rst         (l_rst),
    .clear_pulse (lclk_stat_clear_pulse),
    .valid_in    (tx_cfr_valid_w),
    .in_i        (tx_cfr_out_i_w[15:4]),
    .in_q        (tx_cfr_out_q_w[15:4]),
    .pwr_avg     (tx_pwr_avg_w)
  );

  // Telemetry accumulators (peak, clip, sample counts) with local clear FF
  reg clr_mon_d1;
  wire rx_clip_hit_d2 = (rx_mon_vld_i_d2 && (rx_abs_i_d2 > {1'b0, lclk_rx_clip_thresh})) ||
                        (rx_mon_vld_q_d2 && (rx_abs_q_d2 > {1'b0, lclk_rx_clip_thresh}));

  always @(posedge l_clk) begin
    if (l_rst) begin
      clr_mon_d1        <= 1'b0;
      rx_peak_i_reg     <= 16'd0;
      rx_peak_q_reg     <= 16'd0;
      rx_clip_cnt_reg   <= 32'd0;
      tx_peak_i_reg     <= 16'd0;
      tx_peak_q_reg     <= 16'd0;
      tx_clip_cnt_reg   <= 32'd0;
      rx_sample_cnt_reg <= 32'd0;
      tx_sample_cnt_reg <= 32'd0;
    end else begin
      clr_mon_d1 <= lclk_stat_clear_pulse;
      if (rx_mon_vld_i_d2) rx_sample_cnt_reg <= rx_sample_cnt_reg + 32'd1;
      if (tx_cfr_valid_w)  tx_sample_cnt_reg <= tx_sample_cnt_reg + 32'd1;

      if (clr_mon_d1) begin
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
        if (tx_cfr_valid_w && (tx_cfr_mag_i_w > tx_peak_i_reg)) begin
          tx_peak_i_reg <= tx_cfr_mag_i_w;
        end
        if (tx_cfr_valid_w && (tx_cfr_mag_q_w > tx_peak_q_reg)) begin
          tx_peak_q_reg <= tx_cfr_mag_q_w;
        end
        if (tx_cfr_clip_hit_w && (tx_clip_cnt_reg != 32'hFFFFFFFF)) begin
          tx_clip_cnt_reg <= tx_clip_cnt_reg + 32'd1;
        end
      end
    end
  end

endmodule
