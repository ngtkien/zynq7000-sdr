`timescale 1ns/1ps
// PlutoSky fpga-platform user DSP slot (profile: ofdm_phy v4.0).
// Drop-in replacement for user_slot_dfe_rf with identical external ports:
//   - Preserves 100% of dfe_rf v2.0 RX DC blocker, RX IQ comp, TX Polar CFR/ramp,
//     power meters, and 0x00..0x4C CSRs (bit-exact bypass out of reset:
//     CTRL=0x00000083, OFDM_CTRL=0x00000101).
//   - Adds Phase C1+C2 IEEE 802.11a/g/ax-ready passive/gated OFDM PHY + 100 MHz
//     full RX decoder (6..54 Mbps) with 4-slot x 2 KiB packet mailbox at 0x800:
//     STF Schmidl-Cox + RL-SIG detector -> 20-bit BAM coarse CORDIC ->
//     64-tap LTF matched filter + twin-peak detector -> fine CORDIC ->
//     1024-deep BRAM packet gate -> Dual-Clock Async FIFOs ->
//     100 MHz FFT -> ChanEq -> Soft Demap/Deint -> K=7 Viterbi -> Descram/FCS.
module user_slot_ofdm_phy #(
  parameter [31:0] VERSION           = 32'h00040202,
  parameter [0:0]  ENABLE_HW_TX      = 1'b0,
  parameter [0:0]  DEFAULT_256QAM_EN = 1'b0
) (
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

  // Synced control signals from CSR (dfe_rf v2.0 + ofdm_phy v3.2)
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

  wire        lclk_ofdm_mon_en;
  wire        lclk_ofdm_gate_en;
  wire        lclk_ofdm_cfo_comp_en;
  wire        lclk_ofdm_out_fft_en;
  wire        lclk_ofdm_tag_en;
  wire        lclk_ofdm_he_detect_en;
  wire [1:0]  lclk_fft_size_sel;
  wire        lclk_ofdm_dec_en;
  wire [1:0]  lclk_ofdm_strm_mode;
  wire [7:0]  lclk_sc_thresh_num;
  wire [7:0]  lclk_min_plateau;
  wire [15:0] lclk_pwr_floor;
  wire [15:0] lclk_frame_samples;
  wire [9:0]  lclk_pre_ltf_samples;
  wire        lclk_tx_phy_en;
  wire [11:0] lclk_tx_inter_gap;

  // Live DFE telemetry in l_clk domain
  reg  [15:0] rx_peak_i_reg;
  reg  [15:0] rx_peak_q_reg;
  reg  [15:0] rx_peak_i_csr_r;
  reg  [15:0] rx_peak_q_csr_r;
  reg  [31:0] rx_clip_cnt_reg;
  reg  [15:0] tx_peak_i_reg;
  reg  [15:0] tx_peak_q_reg;
  reg  [15:0] tx_peak_i_csr_r;
  reg  [15:0] tx_peak_q_csr_r;
  reg  [31:0] tx_clip_cnt_reg;
  reg  [31:0] rx_sample_cnt_reg;
  reg  [31:0] tx_sample_cnt_reg;
  wire [31:0] rx_pwr_avg_w;
  wire [31:0] tx_pwr_avg_w;

  // Live OFDM PHY telemetry in l_clk domain
  wire        stf_active_w;
  reg         lts_locked_reg;
  wire        gate_busy_w;
  wire        pre_ltf_ovf_w;
  wire        he_rlsig_flag_w;
  reg  [15:0] last_lts_score_reg;
  wire [31:0] ofdm_stf_cnt_w;
  wire [31:0] ofdm_lts_cnt_w;
  wire [31:0] ofdm_he_cnt_w;
  reg  signed [19:0] last_cfo_reg;
  wire [31:0] ofdm_out_smp_cnt_w;

  // Two-domain async FIFO reset signals from u_csr
  wire        axi_fifo_rst_w;
  wire        lclk_fifo_rst_w;

  // Phase C2 RX decoder control & telemetry in s_axi_aclk domain
  wire        axi_dec_en_w;
  wire        axi_out_fft_en_w;
  wire [1:0]  axi_strm_mode_w;
  wire        axi_sfo_track_en_w;
  wire        axi_256qam_en_w;
  wire        axi_dec_clear_pulse_w;
  wire        axi_pkt_pop_pulse_w;
  wire [31:0] axi_lsig_cnt_w;
  wire [31:0] axi_fcs_ok_cnt_w;
  wire [31:0] axi_fcs_bad_cnt_w;
  wire [31:0] axi_last_sig_w;
  wire [31:0] axi_pkt_fifo_status_w;
  wire [31:0] axi_sfo_status_w;
  wire [8:0]  axi_pkt_rd_word_addr_w;
  wire [31:0] axi_pkt_rd_word_data_w;

  // Phase D1 HW OFDM TX control & telemetry (s_axi_aclk domain)
  wire        axi_tx_start_pulse_w;
  wire [3:0]  axi_tx_rate_code_w;
  wire [6:0]  axi_tx_scram_seed_w;
  wire [11:0] axi_tx_gain_q10_w;
  wire [11:0] axi_tx_psdu_len_w;
  wire [3:0]  axi_tx_bram_we_w;
  wire [8:0]  axi_tx_bram_addr_w;
  wire [31:0] axi_tx_bram_wdata_w;
  wire [31:0] axi_tx_status_w;

  wire signed [11:0] dc_out_i0;
  wire signed [11:0] dc_out_q0;
  wire signed [11:0] dc_est_i0;
  wire signed [11:0] dc_est_q0;

  // Instance name MUST remain u_csr to match user_slot_cdc.xdc
  ofdm_phy_csr #(
    .VERSION           (VERSION),
    .ENABLE_HW_TX      (ENABLE_HW_TX),
    .DEFAULT_256QAM_EN (DEFAULT_256QAM_EN)
  ) u_csr (
    .s_axi_aclk             (s_axi_aclk),
    .s_axi_aresetn          (s_axi_aresetn),
    .s_axi_awaddr           (s_axi_awaddr),
    .s_axi_awvalid          (s_axi_awvalid),
    .s_axi_awready          (s_axi_awready),
    .s_axi_wdata            (s_axi_wdata),
    .s_axi_wstrb            (s_axi_wstrb),
    .s_axi_wvalid           (s_axi_wvalid),
    .s_axi_wready           (s_axi_wready),
    .s_axi_bresp            (s_axi_bresp),
    .s_axi_bvalid           (s_axi_bvalid),
    .s_axi_bready           (s_axi_bready),
    .s_axi_araddr           (s_axi_araddr),
    .s_axi_arvalid          (s_axi_arvalid),
    .s_axi_arready          (s_axi_arready),
    .s_axi_rdata            (s_axi_rdata),
    .s_axi_rresp            (s_axi_rresp),
    .s_axi_rvalid           (s_axi_rvalid),
    .s_axi_rready           (s_axi_rready),
    .l_clk                  (l_clk),
    .l_rst                  (l_rst),
    .lclk_rx_bypass         (lclk_rx_bypass),
    .lclk_tx_bypass         (lclk_tx_bypass),
    .lclk_rx_dc_en          (lclk_rx_dc_en),
    .lclk_tx_clip_en        (lclk_tx_clip_en),
    .lclk_rx_dc_shift       (lclk_rx_dc_shift),
    .lclk_rx_iq_en          (lclk_rx_iq_en),
    .lclk_tx_cfr_mode       (lclk_tx_cfr_mode),
    .lclk_tx_gate_en        (lclk_tx_gate_en),
    .lclk_tx_burst_mute     (lclk_tx_burst_mute),
    .lclk_tx_clip_thresh    (lclk_tx_clip_thresh),
    .lclk_rx_clip_thresh    (lclk_rx_clip_thresh),
    .lclk_rx_iq_gain_i      (lclk_rx_iq_gain_i),
    .lclk_rx_iq_gain_q      (lclk_rx_iq_gain_q),
    .lclk_rx_iq_phase_c     (lclk_rx_iq_phase_c),
    .lclk_tx_ramp_step      (lclk_tx_ramp_step),
    .lclk_stat_clear_pulse  (lclk_stat_clear_pulse),
    .lclk_ofdm_mon_en       (lclk_ofdm_mon_en),
    .lclk_ofdm_gate_en      (lclk_ofdm_gate_en),
    .lclk_ofdm_cfo_comp_en  (lclk_ofdm_cfo_comp_en),
    .lclk_ofdm_out_fft_en   (lclk_ofdm_out_fft_en),
    .lclk_ofdm_tag_en       (lclk_ofdm_tag_en),
    .lclk_ofdm_he_detect_en (lclk_ofdm_he_detect_en),
    .lclk_fft_size_sel      (lclk_fft_size_sel),
    .lclk_ofdm_dec_en       (lclk_ofdm_dec_en),
    .lclk_ofdm_strm_mode    (lclk_ofdm_strm_mode),
    .lclk_sc_thresh_num     (lclk_sc_thresh_num),
    .lclk_min_plateau       (lclk_min_plateau),
    .lclk_pwr_floor         (lclk_pwr_floor),
    .lclk_frame_samples     (lclk_frame_samples),
    .lclk_pre_ltf_samples   (lclk_pre_ltf_samples),
    .lclk_tx_phy_en         (lclk_tx_phy_en),
    .lclk_tx_inter_gap      (lclk_tx_inter_gap),
    .lclk_rx_peak_i         (rx_peak_i_csr_r),
    .lclk_rx_peak_q         (rx_peak_q_csr_r),
    .lclk_rx_clip_cnt       (rx_clip_cnt_reg),
    .lclk_tx_peak_i         (tx_peak_i_csr_r),
    .lclk_tx_peak_q         (tx_peak_q_csr_r),
    .lclk_tx_clip_cnt       (tx_clip_cnt_reg),
    .lclk_rx_dc_i           (dc_est_i0),
    .lclk_rx_dc_q           (dc_est_q0),
    .lclk_rx_sample_cnt     (rx_sample_cnt_reg),
    .lclk_tx_sample_cnt     (tx_sample_cnt_reg),
    .lclk_rx_pwr_avg        (rx_pwr_avg_w),
    .lclk_tx_pwr_avg        (tx_pwr_avg_w),
    .lclk_stf_active        (stf_active_w),
    .lclk_lts_locked        (lts_locked_reg),
    .lclk_gate_busy         (gate_busy_w),
    .lclk_last_he_rlsig_flag(he_rlsig_flag_w),
    .lclk_pre_ltf_ovf       (pre_ltf_ovf_w),
    .lclk_last_lts_score    (last_lts_score_reg),
    .lclk_ofdm_stf_cnt      (ofdm_stf_cnt_w),
    .lclk_ofdm_lts_cnt      (ofdm_lts_cnt_w),
    .lclk_ofdm_he_cnt       (ofdm_he_cnt_w),
    .lclk_last_cfo_bam20    (last_cfo_reg),
    .lclk_ofdm_out_smp_cnt  (ofdm_out_smp_cnt_w),
    .axi_fifo_rst           (axi_fifo_rst_w),
    .lclk_fifo_rst          (lclk_fifo_rst_w),
    .axi_dec_en             (axi_dec_en_w),
    .axi_out_fft_en         (axi_out_fft_en_w),
    .axi_strm_mode          (axi_strm_mode_w),
    .axi_sfo_track_en       (axi_sfo_track_en_w),
    .axi_256qam_en          (axi_256qam_en_w),
    .axi_dec_clear_pulse    (axi_dec_clear_pulse_w),
    .axi_pkt_pop_pulse      (axi_pkt_pop_pulse_w),
    .axi_lsig_cnt           (axi_lsig_cnt_w),
    .axi_fcs_ok_cnt         (axi_fcs_ok_cnt_w),
    .axi_fcs_bad_cnt        (axi_fcs_bad_cnt_w),
    .axi_last_sig           (axi_last_sig_w),
    .axi_pkt_fifo_status    (axi_pkt_fifo_status_w),
    .axi_sfo_status         (axi_sfo_status_w),
    .axi_pkt_rd_word_addr   (axi_pkt_rd_word_addr_w),
    .axi_pkt_rd_word_data   (axi_pkt_rd_word_data_w),
    .axi_tx_start_pulse     (axi_tx_start_pulse_w),
    .axi_tx_rate_code       (axi_tx_rate_code_w),
    .axi_tx_scram_seed      (axi_tx_scram_seed_w),
    .axi_tx_gain_q10        (axi_tx_gain_q10_w),
    .axi_tx_psdu_len        (axi_tx_psdu_len_w),
    .axi_tx_bram_we         (axi_tx_bram_we_w),
    .axi_tx_bram_addr       (axi_tx_bram_addr_w),
    .axi_tx_bram_wdata      (axi_tx_bram_wdata_w),
    .axi_tx_status          (axi_tx_status_w)
  );

  // -------------------------------------------------------------------------
  // RX stages 1..4: boundary capture + DC blocker (with matched bypass)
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

  // RX stages 5..7: pipelined 2x2 IQ imbalance compensator (total DFE RX latency = 7 cycles)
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

  // Local pipelined reset and quasi-static OFDM CSR shadows to relieve fanout
  // on axi_ad9361/rst and DONT_TOUCH u_csr outputs for 250 MHz closure
  (* MAX_FANOUT = 128 *) reg l_rst_stf_r;
  (* MAX_FANOUT = 128 *) reg l_rst_coarse_r;
  (* MAX_FANOUT = 128 *) reg l_rst_lts_r;
  (* MAX_FANOUT = 128 *) reg l_rst_fine_r;
  (* MAX_FANOUT = 128 *) reg l_rst_gate_r;
  (* MAX_FANOUT = 128 *) reg l_rst_top_r;
  reg        ofdm_mon_en_r;
  reg        ofdm_gate_en_r;
  (* MAX_FANOUT = 4 *) reg ofdm_gate_en_mux_v_r;
  (* MAX_FANOUT = 4 *) reg ofdm_gate_en_mux_i_r;
  (* MAX_FANOUT = 4 *) reg ofdm_gate_en_mux_q_r;
  reg        ofdm_cfo_comp_en_r;
  reg        ofdm_out_fft_en_r;
  reg        ofdm_tag_en_r;
  reg        ofdm_he_detect_en_r;
  reg        ofdm_dec_en_r;
  reg [1:0]  ofdm_strm_mode_r;
  reg [7:0]  sc_thresh_num_r;
  reg [7:0]  min_plateau_r;
  reg [15:0] pwr_floor_r;
  reg        stat_clr_ofdm_r;

  always @(posedge l_clk) begin
    l_rst_stf_r         <= l_rst;
    l_rst_coarse_r      <= l_rst;
    l_rst_lts_r         <= l_rst;
    l_rst_fine_r        <= l_rst;
    l_rst_gate_r        <= l_rst;
    l_rst_top_r         <= l_rst;
    ofdm_mon_en_r       <= lclk_ofdm_mon_en;
    ofdm_gate_en_r      <= lclk_ofdm_gate_en;
    ofdm_gate_en_mux_v_r <= lclk_ofdm_gate_en;
    ofdm_gate_en_mux_i_r <= lclk_ofdm_gate_en;
    ofdm_gate_en_mux_q_r <= lclk_ofdm_gate_en;
    ofdm_cfo_comp_en_r  <= lclk_ofdm_cfo_comp_en;
    ofdm_out_fft_en_r   <= lclk_ofdm_out_fft_en;
    ofdm_tag_en_r       <= lclk_ofdm_tag_en;
    ofdm_he_detect_en_r <= lclk_ofdm_he_detect_en;
    ofdm_dec_en_r       <= lclk_ofdm_dec_en;
    ofdm_strm_mode_r    <= lclk_ofdm_strm_mode;
    sc_thresh_num_r     <= lclk_sc_thresh_num;
    min_plateau_r       <= lclk_min_plateau;
    pwr_floor_r         <= lclk_pwr_floor;
    stat_clr_ofdm_r     <= lclk_stat_clear_pulse;
  end

  // -------------------------------------------------------------------------
  // Phase C1 OFDM PHY RX chain (monitors post-DFE 12-bit RX IQ stream)
  // -------------------------------------------------------------------------
  wire               rx_pipe_valid = iq_out_valid_w;
  wire signed [11:0] rx_pipe_i     = iq_out_i_w[11:0];
  wire signed [11:0] rx_pipe_q     = iq_out_q_w[11:0];

  wire               stf_det_pulse_w;
  wire signed [27:0] stf_corr_re_w;
  wire signed [27:0] stf_corr_im_w;
  wire               he_rlsig_pulse_w;
  wire               lts_det_pulse_w;
  wire        [15:0] lts_peak_score_w;
  wire signed [27:0] fine_corr_re_w;
  wire signed [27:0] fine_corr_im_w;
  wire        [9:0]  lts_lookback_to_t1_w;

  ofdm_stf_sync #(
    .LAG_STF   (16),
    .LAG_RLSIG (80)
  ) u_stf_sync (
    .clk              (l_clk),
    .rst              (l_rst_stf_r),
    .stat_clear       (stat_clr_ofdm_r),
    .en               (ofdm_mon_en_r),
    .he_detect_en     (ofdm_he_detect_en_r),
    .sc_thresh_num    (sc_thresh_num_r),
    .min_plateau      (min_plateau_r),
    .pwr_floor        (pwr_floor_r),
    .in_valid         (rx_pipe_valid),
    .in_i             (rx_pipe_i),
    .in_q             (rx_pipe_q),
    .lts_locked_pulse (lts_det_pulse_w),
    .stf_active       (stf_active_w),
    .stf_det_pulse    (stf_det_pulse_w),
    .stf_corr_re      (stf_corr_re_w),
    .stf_corr_im      (stf_corr_im_w),
    .he_rlsig_pulse   (he_rlsig_pulse_w),
    .he_rlsig_flag    (he_rlsig_flag_w),
    .stf_det_cnt      (ofdm_stf_cnt_w),
    .he_det_cnt       (ofdm_he_cnt_w)
  );

  // Coarse CORDIC: 16-cycle vectoring (stf_corr -> dphi_coarse) + 18-cycle rotation
  localparam integer COARSE_ROT_LAT = 18;

  wire               coarse_vec_out_valid_w;
  wire signed [19:0] coarse_ang_bam20_w;
  wire               coarse_rot_out_valid_w;
  wire signed [11:0] coarse_rot_out_i_w;
  wire signed [11:0] coarse_rot_out_q_w;

  reg signed [19:0]  dphi_coarse_reg;
  reg signed [19:0]  neg_dphi_coarse_reg;
  reg                coarse_cfo_armed_reg;
  reg                coarse_nco_load_reg;

  // Divide 20-bit BAM by L=16 with rounding: floor((ang + 8) / 16)
  wire signed [20:0] coarse_ang_rnd_w = {coarse_ang_bam20_w[19], coarse_ang_bam20_w} + 21'sd8;
  wire signed [19:0] dphi_coarse_w    = {{3{coarse_ang_rnd_w[20]}}, coarse_ang_rnd_w[20:4]};

  ofdm_cordic20 #(
    .VEC_ITERATIVE (1)
  ) u_coarse_cordic (
    .clk             (l_clk),
    .rst             (l_rst_coarse_r),
    .vec_in_valid    (stf_det_pulse_w),
    .vec_x           (stf_corr_re_w),
    .vec_y           (stf_corr_im_w),
    .vec_out_valid   (coarse_vec_out_valid_w),
    .vec_angle_bam20 (coarse_ang_bam20_w),
    .nco_load        (coarse_nco_load_reg),
    .nco_step_bam20  (neg_dphi_coarse_reg),
    .rot_bypass      (~(ofdm_mon_en_r & coarse_cfo_armed_reg)),
    .rot_in_valid    (rx_pipe_valid),
    .rot_in_i        (rx_pipe_i),
    .rot_in_q        (rx_pipe_q),
    .rot_out_valid   (coarse_rot_out_valid_w),
    .rot_out_i       (coarse_rot_out_i_w),
    .rot_out_q       (coarse_rot_out_q_w)
  );

  // Exact COARSE_ROT_LAT-clk raw IQ delay line matching u_coarse_cordic rotation latency
  // so ofdm_frame_gate.wr_ptr advances on the identical cycle as u_lts_corr.in_valid
  reg        [COARSE_ROT_LAT-1:0] raw_dly_v;
  reg signed [11:0]               raw_dly_i [0:COARSE_ROT_LAT-1];
  reg signed [11:0]               raw_dly_q [0:COARSE_ROT_LAT-1];

  integer di;
  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      raw_dly_v <= {COARSE_ROT_LAT{1'b0}};
      for (di = 0; di < COARSE_ROT_LAT; di = di + 1) begin
        raw_dly_i[di] <= 12'sd0;
        raw_dly_q[di] <= 12'sd0;
      end
    end else begin
      raw_dly_v <= {raw_dly_v[COARSE_ROT_LAT-2:0], rx_pipe_valid};
      if (rx_pipe_valid) begin
        raw_dly_i[0] <= rx_pipe_i;
        raw_dly_q[0] <= rx_pipe_q;
      end
      for (di = 0; di < COARSE_ROT_LAT - 1; di = di + 1) begin
        if (raw_dly_v[di]) begin
          raw_dly_i[di + 1] <= raw_dly_i[di];
          raw_dly_q[di + 1] <= raw_dly_q[di];
        end
      end
    end
  end

  wire               raw_aligned_valid_w = raw_dly_v[COARSE_ROT_LAT-1];
  wire signed [11:0] raw_aligned_i_w     = raw_dly_i[COARSE_ROT_LAT-1];
  wire signed [11:0] raw_aligned_q_w     = raw_dly_q[COARSE_ROT_LAT-1];

  ofdm_lts_corr u_lts_corr (
    .clk                (l_clk),
    .rst                (l_rst_lts_r),
    .stat_clear         (stat_clr_ofdm_r),
    .en                 (ofdm_mon_en_r),
    .in_valid           (coarse_rot_out_valid_w),
    .in_i               (coarse_rot_out_i_w),
    .in_q               (coarse_rot_out_q_w),
    .lts_det_pulse      (lts_det_pulse_w),
    .lts_peak_score     (lts_peak_score_w),
    .fine_corr_re       (fine_corr_re_w),
    .fine_corr_im       (fine_corr_im_w),
    .lts_lookback_to_t1 (lts_lookback_to_t1_w),
    .lts_det_cnt        (ofdm_lts_cnt_w)
  );

  // Fine CORDIC: 16-cycle vectoring (fine_corr -> dphi_fine)
  wire               fine_vec_out_valid_w;
  wire signed [19:0] fine_ang_bam20_w;

  ofdm_cordic20 #(
    .VEC_ITERATIVE (1)
  ) u_fine_cordic (
    .clk             (l_clk),
    .rst             (l_rst_fine_r),
    .vec_in_valid    (lts_det_pulse_w),
    .vec_x           (fine_corr_re_w),
    .vec_y           (fine_corr_im_w),
    .vec_out_valid   (fine_vec_out_valid_w),
    .vec_angle_bam20 (fine_ang_bam20_w),
    .nco_load        (1'b0),
    .nco_step_bam20  (20'sd0),
    .rot_bypass      (1'b1),
    .rot_in_valid    (1'b0),
    .rot_in_i        (12'sd0),
    .rot_in_q        (12'sd0),
    .rot_out_valid   (),
    .rot_out_i       (),
    .rot_out_q       ()
  );

  // Divide 20-bit BAM by L=64 with rounding: floor((ang + 32) / 64)
  wire signed [20:0] fine_ang_rnd_w = {fine_ang_bam20_w[19], fine_ang_bam20_w} + 21'sd32;
  wire signed [19:0] dphi_fine_w    = {{5{fine_ang_rnd_w[20]}}, fine_ang_rnd_w[20:6]};

  reg signed [19:0] dphi_coarse_pkt_reg;
  reg signed [19:0] dphi_total_reg;
  reg               frame_trig_pulse_r;
  reg        [9:0]  lookback_adj_reg;
  reg               fine_pending_reg;

  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      dphi_coarse_reg      <= 20'sd0;
      neg_dphi_coarse_reg  <= 20'sd0;
      coarse_cfo_armed_reg <= 1'b0;
      coarse_nco_load_reg  <= 1'b0;
      dphi_coarse_pkt_reg  <= 20'sd0;
      dphi_total_reg       <= 20'sd0;
      frame_trig_pulse_r   <= 1'b0;
      lookback_adj_reg     <= 10'd0;
      fine_pending_reg     <= 1'b0;
      lts_locked_reg       <= 1'b0;
      last_lts_score_reg   <= 16'd0;
      last_cfo_reg         <= 20'sd0;
    end else begin
      coarse_nco_load_reg <= 1'b0;
      frame_trig_pulse_r  <= 1'b0;

      if (stat_clr_ofdm_r || !ofdm_mon_en_r) begin
        dphi_coarse_reg      <= 20'sd0;
        neg_dphi_coarse_reg  <= 20'sd0;
        coarse_cfo_armed_reg <= 1'b0;
        dphi_coarse_pkt_reg  <= 20'sd0;
        dphi_total_reg       <= 20'sd0;
        lookback_adj_reg     <= 10'd0;
        fine_pending_reg     <= 1'b0;
        lts_locked_reg       <= 1'b0;
        last_lts_score_reg   <= 16'd0;
        last_cfo_reg         <= 20'sd0;
      end else begin
        if (coarse_vec_out_valid_w) begin
          dphi_coarse_reg      <= dphi_coarse_w;
          neg_dphi_coarse_reg  <= -dphi_coarse_w;
          coarse_cfo_armed_reg <= 1'b1;
          coarse_nco_load_reg  <= 1'b1;
        end

        if (stf_det_pulse_w) begin
          lts_locked_reg <= 1'b0;
        end

        if (lts_det_pulse_w) begin
          lts_locked_reg      <= 1'b1;
          last_lts_score_reg  <= lts_peak_score_w;
          dphi_coarse_pkt_reg <= coarse_cfo_armed_reg ? dphi_coarse_reg : 20'sd0;
          lookback_adj_reg    <= lts_lookback_to_t1_w + (raw_aligned_valid_w ? 10'd1 : 10'd0);
          fine_pending_reg    <= 1'b1;
        end else if (fine_pending_reg) begin
          if (raw_aligned_valid_w) begin
            lookback_adj_reg <= lookback_adj_reg + 10'd1;
          end
          if (fine_vec_out_valid_w) begin
            fine_pending_reg   <= 1'b0;
            dphi_total_reg     <= dphi_coarse_pkt_reg + dphi_fine_w;
            last_cfo_reg       <= dphi_coarse_pkt_reg + dphi_fine_w;
            frame_trig_pulse_r <= 1'b1;
          end
        end
      end
    end
  end

  // BRAM Packet Gate + CFO derotator + Frame tagger + Async FIFO bridge to 100 MHz decoder
  wire               gate_out_valid_w;
  wire signed [15:0] gate_out_i_w;
  wire signed [15:0] gate_out_q_w;

  wire               dec_wr_en_w;
  wire        [35:0] dec_wr_data_w;
  wire               dec_wr_full_w;
  wire               in_fifo_rd_en_w;
  wire        [35:0] in_fifo_rd_data_w;
  wire               in_fifo_rd_valid_w;
  wire               in_fifo_rd_empty_w;

  wire               out_fifo_wr_en_w;
  wire        [35:0] out_fifo_wr_data_w;
  wire               out_fifo_wr_full_w;
  wire               ret_rd_en_w;
  wire        [35:0] ret_rd_data_w;
  wire               ret_rd_valid_w;
  wire               ret_rd_empty_w;

  wire               dec_burst_done_tog_w;
  wire               dec_strm_done_tog_w;

  ofdm_frame_gate #(
    .BUF_ADDR_W (10)
  ) u_frame_gate (
    .clk                   (l_clk),
    .rst                   (l_rst_gate_r),
    .stat_clear            (stat_clr_ofdm_r),
    .gate_en               (ofdm_gate_en_r),
    .cfo_comp_en           (ofdm_cfo_comp_en_r),
    .out_fft_en            (ofdm_out_fft_en_r),
    .tag_en                (ofdm_tag_en_r),
    .dec_en                (ofdm_dec_en_r),
    .strm_mode             (ofdm_strm_mode_r),
    .cfg_frame_samples     (lclk_frame_samples),
    .cfg_pre_samples       (lclk_pre_ltf_samples),
    .trig_lookback_samples (lookback_adj_reg),
    .in_valid              (raw_aligned_valid_w),
    .in_i                  (raw_aligned_i_w),
    .in_q                  (raw_aligned_q_w),
    .frame_trig_pulse      (frame_trig_pulse_r),
    .dphi_total_bam20      (dphi_total_reg),
    .he_rlsig_flag         (he_rlsig_flag_w),
    .lts_score             (last_lts_score_reg),
    .dec_wr_en             (dec_wr_en_w),
    .dec_wr_data           (dec_wr_data_w),
    .dec_wr_full           (dec_wr_full_w),
    .ret_rd_en             (ret_rd_en_w),
    .ret_rd_data           (ret_rd_data_w),
    .ret_rd_valid          (ret_rd_valid_w),
    .ret_rd_empty          (ret_rd_empty_w),
    .dec_burst_done_tog    (dec_burst_done_tog_w),
    .dec_strm_done_tog     (dec_strm_done_tog_w),
    .out_valid             (gate_out_valid_w),
    .out_i                 (gate_out_i_w),
    .out_q                 (gate_out_q_w),
    .gate_busy             (gate_busy_w),
    .pre_ltf_ovf           (pre_ltf_ovf_w),
    .gated_sample_cnt      (ofdm_out_smp_cnt_w)
  );

  // Dual-clock BRAM Async FIFOs (instance names MUST match user_slot_cdc.xdc / ofdm_phy_cdc.xdc)
  ofdm_async_fifo #(
    .ADDR_W (10),
    .DATA_W (36)
  ) u_rx_to_dec_fifo (
    .wr_clk   (l_clk),
    .wr_rst   (lclk_fifo_rst_w),
    .wr_en    (dec_wr_en_w),
    .wr_data  (dec_wr_data_w),
    .wr_full  (dec_wr_full_w),
    .rd_clk   (s_axi_aclk),
    .rd_rst   (axi_fifo_rst_w),
    .rd_en    (in_fifo_rd_en_w),
    .rd_data  (in_fifo_rd_data_w),
    .rd_valid (in_fifo_rd_valid_w),
    .rd_empty (in_fifo_rd_empty_w)
  );

  ofdm_async_fifo #(
    .ADDR_W (10),
    .DATA_W (36)
  ) u_dec_to_rx_fifo (
    .wr_clk   (s_axi_aclk),
    .wr_rst   (axi_fifo_rst_w),
    .wr_en    (out_fifo_wr_en_w),
    .wr_data  (out_fifo_wr_data_w),
    .wr_full  (out_fifo_wr_full_w),
    .rd_clk   (l_clk),
    .rd_rst   (lclk_fifo_rst_w),
    .rd_en    (ret_rd_en_w),
    .rd_data  (ret_rd_data_w),
    .rd_valid (ret_rd_valid_w),
    .rd_empty (ret_rd_empty_w)
  );

  // 100 MHz Full IEEE 802.11a/g OFDM RX Decoder + 4-slot Packet Ring Mailbox
  ofdm_rx_decoder u_rx_decoder (
    .clk                (s_axi_aclk),
    .rst                (~s_axi_aresetn),
    .dec_en             (axi_dec_en_w),
    .out_fft_en         (axi_out_fft_en_w),
    .strm_mode          (axi_strm_mode_w),
    .sfo_track_en       (axi_sfo_track_en_w),
    .research_256qam_en (axi_256qam_en_w),
    .clear_all          (axi_dec_clear_pulse_w),
    .pkt_pop_pulse      (axi_pkt_pop_pulse_w),
    .in_fifo_rd_en      (in_fifo_rd_en_w),
    .in_fifo_rd_data    (in_fifo_rd_data_w),
    .in_fifo_rd_valid   (in_fifo_rd_valid_w),
    .in_fifo_rd_empty   (in_fifo_rd_empty_w),
    .out_fifo_wr_en     (out_fifo_wr_en_w),
    .out_fifo_wr_data   (out_fifo_wr_data_w),
    .out_fifo_wr_full   (out_fifo_wr_full_w),
    .dec_burst_done_tog (dec_burst_done_tog_w),
    .dec_strm_done_tog  (dec_strm_done_tog_w),
    .rd_word_addr       (axi_pkt_rd_word_addr_w),
    .rd_word_data       (axi_pkt_rd_word_data_w),
    .pkt_avail_cnt      (),
    .pkt_overflow       (),
    .cur_pkt_meta       (axi_pkt_fifo_status_w),
    .lsig_ok_cnt        (axi_lsig_cnt_w),
    .fcs_ok_cnt         (axi_fcs_ok_cnt_w),
    .fcs_bad_cnt        (axi_fcs_bad_cnt_w),
    .last_sig_info      (axi_last_sig_w),
    .sfo_status         (axi_sfo_status_w)
  );

  // RX output mux: bit-exact DFE/bypass when ofdm_gate_en=0; packet-gated when ofdm_gate_en=1
  always @(*) begin
    rx_out_valid_i0  = ofdm_gate_en_mux_v_r ? gate_out_valid_w : iq_out_valid_w;
    rx_out_valid_q0  = ofdm_gate_en_mux_v_r ? gate_out_valid_w : iq_out_valid_w;
    rx_out_enable_i0 = iq_out_ei_w;
    rx_out_enable_q0 = iq_out_eq_w;
    rx_out_data_i0   = ofdm_gate_en_mux_i_r ? gate_out_i_w : iq_out_i_w;
    rx_out_data_q0   = ofdm_gate_en_mux_q_r ? gate_out_q_w : iq_out_q_w;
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

  // Post-DFE RX power meter (12-bit LSB^2)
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
  // Phase D1 On-FPGA OFDM TX Modulator + Async FIFO (optional ENABLE_HW_TX)
  // -------------------------------------------------------------------------
  wire signed [15:0] tx_cfr_in_i_w;
  wire signed [15:0] tx_cfr_in_q_w;

  generate
    if (ENABLE_HW_TX) begin : gen_hw_tx
      wire        tx_mod_fifo_wr_en_w;
      wire [24:0] tx_mod_fifo_wr_data_w;
      wire        tx_mod_fifo_wr_full_w;
      wire        tx_mod_busy_w;
      wire        tx_mod_afull_w;
      wire [15:0] tx_mod_done_cnt_w;

      wire        tx_fifo_rd_en_w;
      wire [35:0] tx_fifo_rd_data_w;
      wire        tx_fifo_rd_valid_w;
      wire        tx_fifo_rd_empty_w;

      (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) reg lclk_tx_done_tog_reg;
      reg         lclk_tx_phy_en_r;
      reg [11:0]  lclk_tx_inter_gap_r;
      reg [24:0]  tx_pref_q0, tx_pref_q1;
      reg [1:0]   tx_pref_cnt;
      reg         tx_fifo_rd_pend;
      reg         lclk_tx_gap_active_r;
      reg [11:0]  lclk_tx_gap_rem_r;

      assign axi_tx_status_w = {tx_mod_done_cnt_w, 14'd0, tx_mod_afull_w, tx_mod_busy_w};

      ofdm_tx_modulator u_tx_modulator (
        .clk              (s_axi_aclk),
        .rst              (~s_axi_aresetn || axi_fifo_rst_w),
        .clear_cnt_pulse  (axi_dec_clear_pulse_w),
        .bram_we          (axi_tx_bram_we_w),
        .bram_waddr       (axi_tx_bram_addr_w),
        .bram_wdata       (axi_tx_bram_wdata_w),
        .tx_start_pulse   (axi_tx_start_pulse_w),
        .tx_rate_code     (axi_tx_rate_code_w),
        .tx_scram_seed    (axi_tx_scram_seed_w),
        .tx_gain_q10      (axi_tx_gain_q10_w),
        .tx_psdu_len      (axi_tx_psdu_len_w),
        .tx_done_tog_lclk (lclk_tx_done_tog_reg),
        .out_fifo_wr_en   (tx_mod_fifo_wr_en_w),
        .out_fifo_wr_data (tx_mod_fifo_wr_data_w),
        .out_fifo_wr_full (tx_mod_fifo_wr_full_w),
        .tx_busy          (tx_mod_busy_w),
        .tx_fifo_afull    (tx_mod_afull_w),
        .tx_pkt_done_cnt  (tx_mod_done_cnt_w)
      );

      ofdm_async_fifo #(
        .ADDR_W (10),
        .DATA_W (36)
      ) u_tx_to_dac_fifo (
        .wr_clk   (s_axi_aclk),
        .wr_rst   (axi_fifo_rst_w),
        .wr_en    (tx_mod_fifo_wr_en_w),
        .wr_data  ({11'd0, tx_mod_fifo_wr_data_w}),
        .wr_full  (tx_mod_fifo_wr_full_w),
        .rd_clk   (l_clk),
        .rd_rst   (lclk_fifo_rst_w),
        .rd_en    (tx_fifo_rd_en_w),
        .rd_data  (tx_fifo_rd_data_w),
        .rd_valid (tx_fifo_rd_valid_w),
        .rd_empty (tx_fifo_rd_empty_w)
      );

      wire tx_dac_strobe_w = tx_valid_i0 || tx_valid_q0;
      wire tx_consume_w    = lclk_tx_phy_en_r && tx_dac_strobe_w &&
                             !lclk_tx_gap_active_r && (tx_pref_cnt != 2'd0);
      wire [1:0] tx_next_res_w = tx_pref_cnt + {1'b0, tx_fifo_rd_pend} - {1'b0, tx_consume_w};
      assign tx_fifo_rd_en_w   = !lclk_fifo_rst_w && !tx_fifo_rd_empty_w &&
                                 !lclk_tx_gap_active_r && (tx_next_res_w < 2'd2);

      wire [11:0] tx_eff_gap_w = (lclk_tx_inter_gap_r < 12'd64) ? 12'd64 : lclk_tx_inter_gap_r;

      always @(posedge l_clk) begin
        if (l_rst || lclk_fifo_rst_w) begin
          lclk_tx_phy_en_r     <= 1'b0;
          lclk_tx_inter_gap_r  <= 12'd512;
          lclk_tx_done_tog_reg <= 1'b0;
          tx_pref_q0           <= 25'd0;
          tx_pref_q1           <= 25'd0;
          tx_pref_cnt          <= 2'd0;
          tx_fifo_rd_pend      <= 1'b0;
          lclk_tx_gap_active_r <= 1'b0;
          lclk_tx_gap_rem_r    <= 12'd0;
        end else begin
          lclk_tx_phy_en_r    <= lclk_tx_phy_en;
          lclk_tx_inter_gap_r <= lclk_tx_inter_gap;
          tx_fifo_rd_pend     <= tx_fifo_rd_en_w;

          case ({tx_fifo_rd_valid_w, tx_consume_w})
            2'b10: begin
              if (tx_pref_cnt == 2'd0) tx_pref_q0 <= tx_fifo_rd_data_w[24:0];
              else                     tx_pref_q1 <= tx_fifo_rd_data_w[24:0];
              tx_pref_cnt <= tx_pref_cnt + 2'd1;
            end
            2'b01: begin
              tx_pref_q0  <= tx_pref_q1;
              tx_pref_cnt <= tx_pref_cnt - 2'd1;
            end
            2'b11: begin
              if (tx_pref_cnt == 2'd1) begin
                tx_pref_q0 <= tx_fifo_rd_data_w[24:0];
              end else begin
                tx_pref_q0 <= tx_pref_q1;
                tx_pref_q1 <= tx_fifo_rd_data_w[24:0];
              end
            end
            default: begin
              tx_pref_cnt <= tx_pref_cnt;
            end
          endcase

          if (tx_consume_w && tx_pref_q0[24]) begin
            lclk_tx_gap_active_r <= 1'b1;
            lclk_tx_gap_rem_r    <= tx_eff_gap_w;
          end else if (lclk_tx_gap_active_r && lclk_tx_phy_en_r && tx_dac_strobe_w) begin
            if (lclk_tx_gap_rem_r <= 12'd1) begin
              lclk_tx_gap_active_r <= 1'b0;
              lclk_tx_gap_rem_r    <= 12'd0;
              lclk_tx_done_tog_reg <= ~lclk_tx_done_tog_reg;
            end else begin
              lclk_tx_gap_rem_r <= lclk_tx_gap_rem_r - 12'd1;
            end
          end
        end
      end

      assign tx_cfr_in_i_w = lclk_tx_phy_en_r ?
                             (tx_consume_w ? $signed({tx_pref_q0[23:12], 4'b0000}) : 16'sd0) :
                             $signed(tx_in_data_i0);
      assign tx_cfr_in_q_w = lclk_tx_phy_en_r ?
                             (tx_consume_w ? $signed({tx_pref_q0[11:0],  4'b0000}) : 16'sd0) :
                             $signed(tx_in_data_q0);
    end else begin : gen_no_hw_tx
      assign axi_tx_status_w = 32'd0;
      assign tx_cfr_in_i_w   = $signed(tx_in_data_i0);
      assign tx_cfr_in_q_w   = $signed(tx_in_data_q0);
    end
  endgenerate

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
    .in_i         (tx_cfr_in_i_w),
    .in_q         (tx_cfr_in_q_w),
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
  reg        clr_mon_d1;
  reg        tx_mon_vld_d1, tx_clip_d1;
  reg        tx_mon_vld_d2, tx_clip_d2;
  reg [15:0] tx_mag_i_d1, tx_mag_q_d1;
  reg [15:0] tx_mag_i_d2, tx_mag_q_d2;

  reg        peak_phase_r;
  reg [15:0] rx_pair_a_i_r, rx_pair_a_q_r, tx_pair_a_i_r, tx_pair_a_q_r;
  reg [15:0] rx_pair_max_i_r, rx_pair_max_q_r, tx_pair_max_i_r, tx_pair_max_q_r;
  reg        rx_peak_cmp_i_r, rx_peak_cmp_q_r, tx_peak_cmp_i_r, tx_peak_cmp_q_r;
  reg [15:0] rx_peak_val_i_r, rx_peak_val_q_r, tx_peak_val_i_r, tx_peak_val_q_r;

  always @(posedge l_clk) begin
    tx_mag_i_d1     <= tx_cfr_mag_i_w;
    tx_mag_q_d1     <= tx_cfr_mag_q_w;
    tx_mag_i_d2     <= tx_mag_i_d1;
    tx_mag_q_d2     <= tx_mag_q_d1;
    rx_peak_i_csr_r <= rx_peak_i_reg;
    rx_peak_q_csr_r <= rx_peak_q_reg;
    tx_peak_i_csr_r <= tx_peak_i_reg;
    tx_peak_q_csr_r <= tx_peak_q_reg;
  end

  wire rx_clip_hit_d2 = (rx_mon_vld_i_d2 && (rx_abs_i_d2 > {1'b0, lclk_rx_clip_thresh})) ||
                        (rx_mon_vld_q_d2 && (rx_abs_q_d2 > {1'b0, lclk_rx_clip_thresh}));

  always @(posedge l_clk) begin
    if (l_rst) begin
      clr_mon_d1        <= 1'b0;
      tx_mon_vld_d1     <= 1'b0;
      tx_clip_d1        <= 1'b0;
      tx_mon_vld_d2     <= 1'b0;
      tx_clip_d2        <= 1'b0;
      peak_phase_r      <= 1'b0;
      rx_pair_a_i_r     <= 16'd0;
      rx_pair_a_q_r     <= 16'd0;
      tx_pair_a_i_r     <= 16'd0;
      tx_pair_a_q_r     <= 16'd0;
      rx_pair_max_i_r   <= 16'd0;
      rx_pair_max_q_r   <= 16'd0;
      tx_pair_max_i_r   <= 16'd0;
      tx_pair_max_q_r   <= 16'd0;
      rx_peak_cmp_i_r   <= 1'b0;
      rx_peak_cmp_q_r   <= 1'b0;
      tx_peak_cmp_i_r   <= 1'b0;
      tx_peak_cmp_q_r   <= 1'b0;
      rx_peak_val_i_r   <= 16'd0;
      rx_peak_val_q_r   <= 16'd0;
      tx_peak_val_i_r   <= 16'd0;
      tx_peak_val_q_r   <= 16'd0;
      rx_peak_i_reg     <= 16'd0;
      rx_peak_q_reg     <= 16'd0;
      rx_clip_cnt_reg   <= 32'd0;
      tx_peak_i_reg     <= 16'd0;
      tx_peak_q_reg     <= 16'd0;
      tx_clip_cnt_reg   <= 32'd0;
      rx_sample_cnt_reg <= 32'd0;
      tx_sample_cnt_reg <= 32'd0;
    end else begin
      clr_mon_d1    <= lclk_stat_clear_pulse;
      tx_mon_vld_d1 <= tx_cfr_valid_w;
      tx_clip_d1    <= tx_cfr_clip_hit_w;
      tx_mon_vld_d2 <= tx_mon_vld_d1;
      tx_clip_d2    <= tx_clip_d1;
      if (rx_mon_vld_i_d2) rx_sample_cnt_reg <= rx_sample_cnt_reg + 32'd1;
      if (tx_cfr_valid_w)  tx_sample_cnt_reg <= tx_sample_cnt_reg + 32'd1;

      if (clr_mon_d1) begin
        peak_phase_r    <= 1'b0;
        rx_pair_a_i_r   <= 16'd0;
        rx_pair_a_q_r   <= 16'd0;
        tx_pair_a_i_r   <= 16'd0;
        tx_pair_a_q_r   <= 16'd0;
        rx_pair_max_i_r <= 16'd0;
        rx_pair_max_q_r <= 16'd0;
        tx_pair_max_i_r <= 16'd0;
        tx_pair_max_q_r <= 16'd0;
        rx_peak_cmp_i_r <= 1'b0;
        rx_peak_cmp_q_r <= 1'b0;
        tx_peak_cmp_i_r <= 1'b0;
        tx_peak_cmp_q_r <= 1'b0;
        rx_peak_val_i_r <= 16'd0;
        rx_peak_val_q_r <= 16'd0;
        tx_peak_val_i_r <= 16'd0;
        tx_peak_val_q_r <= 16'd0;
        rx_peak_i_reg   <= 16'd0;
        rx_peak_q_reg   <= 16'd0;
        rx_clip_cnt_reg <= 32'd0;
        tx_peak_i_reg   <= 16'd0;
        tx_peak_q_reg   <= 16'd0;
        tx_clip_cnt_reg <= 32'd0;
      end else begin
        // Lossless 2-cycle pairwise peak tracker (breaks 16-bit cmp->CE loop for 250 MHz)
        peak_phase_r <= ~peak_phase_r;
        if (!peak_phase_r) begin
          rx_pair_a_i_r   <= rx_mon_vld_i_d2 ? {3'd0, rx_abs_i_d2} : 16'd0;
          rx_pair_a_q_r   <= rx_mon_vld_q_d2 ? {3'd0, rx_abs_q_d2} : 16'd0;
          tx_pair_a_i_r   <= tx_mon_vld_d2   ? tx_mag_i_d2          : 16'd0;
          tx_pair_a_q_r   <= tx_mon_vld_d2   ? tx_mag_q_d2          : 16'd0;
          rx_peak_cmp_i_r <= (rx_pair_max_i_r > rx_peak_i_reg);
          rx_peak_val_i_r <= rx_pair_max_i_r;
          rx_peak_cmp_q_r <= (rx_pair_max_q_r > rx_peak_q_reg);
          rx_peak_val_q_r <= rx_pair_max_q_r;
          tx_peak_cmp_i_r <= (tx_pair_max_i_r > tx_peak_i_reg);
          tx_peak_val_i_r <= tx_pair_max_i_r;
          tx_peak_cmp_q_r <= (tx_pair_max_q_r > tx_peak_q_reg);
          tx_peak_val_q_r <= tx_pair_max_q_r;
        end else begin
          rx_pair_max_i_r <= (rx_mon_vld_i_d2 && ({3'd0, rx_abs_i_d2} > rx_pair_a_i_r)) ? {3'd0, rx_abs_i_d2} : rx_pair_a_i_r;
          rx_pair_max_q_r <= (rx_mon_vld_q_d2 && ({3'd0, rx_abs_q_d2} > rx_pair_a_q_r)) ? {3'd0, rx_abs_q_d2} : rx_pair_a_q_r;
          tx_pair_max_i_r <= (tx_mon_vld_d2   && (tx_mag_i_d2          > tx_pair_a_i_r)) ? tx_mag_i_d2          : tx_pair_a_i_r;
          tx_pair_max_q_r <= (tx_mon_vld_d2   && (tx_mag_q_d2          > tx_pair_a_q_r)) ? tx_mag_q_d2          : tx_pair_a_q_r;
          if (rx_peak_cmp_i_r) rx_peak_i_reg <= rx_peak_val_i_r;
          if (rx_peak_cmp_q_r) rx_peak_q_reg <= rx_peak_val_q_r;
          if (tx_peak_cmp_i_r) tx_peak_i_reg <= tx_peak_val_i_r;
          if (tx_peak_cmp_q_r) tx_peak_q_reg <= tx_peak_val_q_r;
        end
        if (rx_clip_hit_d2 && (rx_clip_cnt_reg != 32'hFFFFFFFF)) begin
          rx_clip_cnt_reg <= rx_clip_cnt_reg + 32'd1;
        end
        if (tx_clip_d2 && (tx_clip_cnt_reg != 32'hFFFFFFFF)) begin
          tx_clip_cnt_reg <= tx_clip_cnt_reg + 32'd1;
        end
      end
    end
  end

endmodule
