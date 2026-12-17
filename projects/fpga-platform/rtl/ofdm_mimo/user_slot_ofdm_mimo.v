`timescale 1ns/1ps
// PlutoSky fpga-platform user DSP slot (profile: ofdm_rx_mimo v5.1, VERSION=0x00050103).
// Dual-channel 1x2 MRC & 2x2 Alamouti STBC OFDM PHY + 100 MHz MIMO RX decoder:
//   - Matched 7 l_clk RX latency on BOTH ch0 and ch1 (dfe_dc_blocker + dfe_iq_comp + dfe_pwr_meter)
//     and matched 17 l_clk TX latency on ch0 (dfe_tx_cfr_ramp + dfe_pwr_meter).
//   - Shared Schmidl-Cox STF (ofdm_stf_sync) + coarse CORDIC (ofdm_cordic20) +
//     LTS twin-peak trigger (ofdm_lts_corr for SISO/1x2 MRC, plus compact 4-bit
//     joint ch0+ch1 80-lag Alamouti LTF correlator for 2x2 STBC) locking BOTH
//     ch0 and ch1 1024-deep ofdm_frame_gate rings on the identical T1[0] sample index.
//   - Pushes 54-bit interleaved ch0+ch1 bursts across ONE 100 MHz async FIFO
//     (u_rx_to_dec_fifo) into ofdm_mimo_rx_decoder (time-sharing ONE ofdm_fft_sdf
//     for 64 cycles ch0 + 64 cycles ch1 -> ofdm_mimo_chan_eq -> ofdm_demap_deint ->
//     ofdm_viterbi_k7 -> ofdm_descram_fcs -> 0x800 mailbox).
module user_slot_ofdm_mimo (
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

  // RX channel-1 splice (axi_ad9361 -> user_slot_0 -> cpack)
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_i1,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_i1,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_i1,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_q1,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_q1,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_q1,

  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_valid_i1,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_enable_i1,
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] rx_out_data_i1,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_valid_q1,
  (* X_INTERFACE_IGNORE = "true" *) output reg         rx_out_enable_q1,
  (* X_INTERFACE_IGNORE = "true" *) output reg  [15:0] rx_out_data_q1,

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

  localparam [1:0] MODE_SISO     = 2'b00;
  localparam [1:0] MODE_MRC_1X2  = 2'b01;
  localparam [1:0] MODE_ALAMOUTI = 2'b10;

  // -------------------------------------------------------------------------
  // CSR signals
  // -------------------------------------------------------------------------
  wire        lclk_rx_bypass, lclk_tx_bypass, lclk_rx_dc_en, lclk_tx_clip_en;
  wire [3:0]  lclk_rx_dc_shift;
  wire        lclk_rx_iq_en, lclk_tx_cfr_mode, lclk_tx_gate_en, lclk_tx_burst_mute;
  wire [15:0] lclk_tx_clip_thresh;
  wire [11:0] lclk_rx_clip_thresh;
  wire signed [15:0] lclk_rx_iq_gain_i, lclk_rx_iq_gain_q, lclk_rx_iq_phase_c;
  wire [15:0] lclk_tx_ramp_step;
  wire        lclk_stat_clear_pulse;

  wire        lclk_ofdm_mon_en, lclk_ofdm_gate_en, lclk_ofdm_cfo_comp_en;
  wire        lclk_ofdm_out_fft_en, lclk_ofdm_tag_en, lclk_ofdm_he_detect_en;
  wire [1:0]  lclk_fft_size_sel;
  wire        lclk_ofdm_dec_en;
  wire [1:0]  lclk_ofdm_strm_mode;
  wire [7:0]  lclk_sc_thresh_num, lclk_min_plateau;
  wire [15:0] lclk_pwr_floor, lclk_frame_samples;
  wire [9:0]  lclk_pre_ltf_samples;

  wire [1:0]  lclk_mimo_mode;
  wire        lclk_rx1_dc_en, lclk_rx1_iq_en;
  wire signed [15:0] lclk_rx1_iq_gain_i, lclk_rx1_iq_gain_q, lclk_rx1_iq_phase_c;

  reg  [15:0] rx_peak_i_reg, rx_peak_q_reg, rx_peak_i_csr_r, rx_peak_q_csr_r;
  reg  [31:0] rx_clip_cnt_reg;
  reg  [15:0] tx_peak_i_reg, tx_peak_q_reg, tx_peak_i_csr_r, tx_peak_q_csr_r;
  reg  [31:0] tx_clip_cnt_reg, rx_sample_cnt_reg, tx_sample_cnt_reg;
  wire [31:0] rx_pwr_avg_w, tx_pwr_avg_w, rx1_pwr_avg_w;

  wire        stf_active_w;
  reg         lts_locked_reg;
  wire        gate_busy_w, gate1_busy_w;
  wire        pre_ltf_ovf_w, pre1_ltf_ovf_w;
  wire        he_rlsig_flag_w;
  reg  [15:0] last_lts_score_reg;
  wire [31:0] ofdm_stf_cnt_w, ofdm_lts_cnt_w, ofdm_he_cnt_w;
  wire [31:0] ala_lts_cnt_w = (lclk_mimo_mode == MODE_ALAMOUTI) ? ofdm_lts_cnt_w : 32'd0;
  reg  signed [19:0] last_cfo_reg;
  wire [31:0] ofdm_out_smp_cnt_w;

  wire        axi_fifo_rst_w, lclk_fifo_rst_w;
  wire        axi_dec_en_w, axi_out_fft_en_w;
  wire [1:0]  axi_strm_mode_w;
  wire        axi_sfo_track_en_w, axi_research_256qam_en_w;
  wire [1:0]  axi_mimo_mode_w;
  wire        axi_dec_clear_pulse_w, axi_pkt_pop_pulse_w;
  wire [31:0] axi_lsig_cnt_w, axi_fcs_ok_cnt_w, axi_fcs_bad_cnt_w;
  wire [31:0] axi_last_sig_w, axi_pkt_fifo_status_w, axi_sfo_status_w, axi_mimo_snr_status_w;
  wire [8:0]  axi_pkt_rd_word_addr_w;
  wire [31:0] axi_pkt_rd_word_data_w;

  wire signed [11:0] dc_out_i0, dc_out_q0, dc_est_i0, dc_est_q0;
  wire signed [11:0] dc_out_i1, dc_out_q1, dc_est_i1, dc_est_q1;

  // Instance name MUST remain u_csr to match user_slot_cdc.xdc
  ofdm_mimo_csr u_csr (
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
    .lclk_mimo_mode         (lclk_mimo_mode),
    .lclk_rx1_dc_en         (lclk_rx1_dc_en),
    .lclk_rx1_iq_en         (lclk_rx1_iq_en),
    .lclk_rx1_iq_gain_i     (lclk_rx1_iq_gain_i),
    .lclk_rx1_iq_gain_q     (lclk_rx1_iq_gain_q),
    .lclk_rx1_iq_phase_c    (lclk_rx1_iq_phase_c),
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
    .lclk_rx1_pwr_avg       (rx1_pwr_avg_w),
    .lclk_stf_active        (stf_active_w),
    .lclk_lts_locked        (lts_locked_reg),
    .lclk_gate_busy         (gate_busy_w || gate1_busy_w),
    .lclk_last_he_rlsig_flag(he_rlsig_flag_w),
    .lclk_pre_ltf_ovf       (pre_ltf_ovf_w || pre1_ltf_ovf_w),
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
    .axi_research_256qam_en (axi_research_256qam_en_w),
    .axi_mimo_mode          (axi_mimo_mode_w),
    .axi_dec_clear_pulse    (axi_dec_clear_pulse_w),
    .axi_pkt_pop_pulse      (axi_pkt_pop_pulse_w),
    .axi_lsig_cnt           (axi_lsig_cnt_w),
    .axi_fcs_ok_cnt         (axi_fcs_ok_cnt_w),
    .axi_fcs_bad_cnt        (axi_fcs_bad_cnt_w),
    .axi_last_sig           (axi_last_sig_w),
    .axi_pkt_fifo_status    (axi_pkt_fifo_status_w),
    .axi_sfo_status         (axi_sfo_status_w),
    .axi_mimo_snr_status    (axi_mimo_snr_status_w),
    .axi_pkt_rd_word_addr   (axi_pkt_rd_word_addr_w),
    .axi_pkt_rd_word_data   (axi_pkt_rd_word_data_w)
  );

  // -------------------------------------------------------------------------
  // RX ch0 & ch1 stages 1..7: DC blocker (4) + IQ comp (3) = 7 l_clk latency
  // -------------------------------------------------------------------------
  reg        rx_s1_valid_i0, rx_s1_valid_q0, rx_s1_enable_i0, rx_s1_enable_q0;
  reg [15:0] rx_s1_data_i0,  rx_s1_data_q0;
  reg        rx_s2_valid_i0, rx_s2_valid_q0, rx_s2_enable_i0, rx_s2_enable_q0;
  reg [15:0] rx_s2_data_i0,  rx_s2_data_q0;
  reg        rx_s3_valid_i0, rx_s3_valid_q0, rx_s3_enable_i0, rx_s3_enable_q0;
  reg [15:0] rx_s3_data_i0,  rx_s3_data_q0;
  reg        rx_s4_valid_i0, rx_s4_valid_q0, rx_s4_enable_i0, rx_s4_enable_q0;
  reg [15:0] rx_s4_data_i0,  rx_s4_data_q0;

  reg        rx1_s1_valid_i1, rx1_s1_valid_q1, rx1_s1_enable_i1, rx1_s1_enable_q1;
  reg [15:0] rx1_s1_data_i1,  rx1_s1_data_q1;
  reg        rx1_s2_valid_i1, rx1_s2_valid_q1, rx1_s2_enable_i1, rx1_s2_enable_q1;
  reg [15:0] rx1_s2_data_i1,  rx1_s2_data_q1;
  reg        rx1_s3_valid_i1, rx1_s3_valid_q1, rx1_s3_enable_i1, rx1_s3_enable_q1;
  reg [15:0] rx1_s3_data_i1,  rx1_s3_data_q1;
  reg        rx1_s4_valid_i1, rx1_s4_valid_q1, rx1_s4_enable_i1, rx1_s4_enable_q1;
  reg [15:0] rx1_s4_data_i1,  rx1_s4_data_q1;

  wire rx_dc_active  = (~lclk_rx_bypass) & lclk_rx_dc_en;
  wire rx_iq_active  = (~lclk_rx_bypass) & lclk_rx_iq_en;
  wire rx1_dc_active = (~lclk_rx_bypass) & lclk_rx1_dc_en;
  wire rx1_iq_active = (~lclk_rx_bypass) & lclk_rx1_iq_en;

  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_s1_valid_i0 <= 1'b0; rx_s1_valid_q0 <= 1'b0; rx_s1_enable_i0 <= 1'b0; rx_s1_enable_q0 <= 1'b0;
      rx_s1_data_i0  <= 16'd0; rx_s1_data_q0 <= 16'd0;
      rx_s2_valid_i0 <= 1'b0; rx_s2_valid_q0 <= 1'b0; rx_s2_enable_i0 <= 1'b0; rx_s2_enable_q0 <= 1'b0;
      rx_s2_data_i0  <= 16'd0; rx_s2_data_q0 <= 16'd0;
      rx_s3_valid_i0 <= 1'b0; rx_s3_valid_q0 <= 1'b0; rx_s3_enable_i0 <= 1'b0; rx_s3_enable_q0 <= 1'b0;
      rx_s3_data_i0  <= 16'd0; rx_s3_data_q0 <= 16'd0;
      rx_s4_valid_i0 <= 1'b0; rx_s4_valid_q0 <= 1'b0; rx_s4_enable_i0 <= 1'b0; rx_s4_enable_q0 <= 1'b0;
      rx_s4_data_i0  <= 16'd0; rx_s4_data_q0 <= 16'd0;

      rx1_s1_valid_i1 <= 1'b0; rx1_s1_valid_q1 <= 1'b0; rx1_s1_enable_i1 <= 1'b0; rx1_s1_enable_q1 <= 1'b0;
      rx1_s1_data_i1  <= 16'd0; rx1_s1_data_q1 <= 16'd0;
      rx1_s2_valid_i1 <= 1'b0; rx1_s2_valid_q1 <= 1'b0; rx1_s2_enable_i1 <= 1'b0; rx1_s2_enable_q1 <= 1'b0;
      rx1_s2_data_i1  <= 16'd0; rx1_s2_data_q1 <= 16'd0;
      rx1_s3_valid_i1 <= 1'b0; rx1_s3_valid_q1 <= 1'b0; rx1_s3_enable_i1 <= 1'b0; rx1_s3_enable_q1 <= 1'b0;
      rx1_s3_data_i1  <= 16'd0; rx1_s3_data_q1 <= 16'd0;
      rx1_s4_valid_i1 <= 1'b0; rx1_s4_valid_q1 <= 1'b0; rx1_s4_enable_i1 <= 1'b0; rx1_s4_enable_q1 <= 1'b0;
      rx1_s4_data_i1  <= 16'd0; rx1_s4_data_q1 <= 16'd0;
    end else begin
      rx_s1_valid_i0  <= rx_in_valid_i0;  rx_s1_valid_q0  <= rx_in_valid_q0;
      rx_s1_enable_i0 <= rx_in_enable_i0; rx_s1_enable_q0 <= rx_in_enable_q0;
      if (rx_in_valid_i0) rx_s1_data_i0 <= rx_in_data_i0;
      if (rx_in_valid_q0) rx_s1_data_q0 <= rx_in_data_q0;

      rx_s2_valid_i0  <= rx_s1_valid_i0;  rx_s2_valid_q0  <= rx_s1_valid_q0;
      rx_s2_enable_i0 <= rx_s1_enable_i0; rx_s2_enable_q0 <= rx_s1_enable_q0;
      if (rx_s1_valid_i0) rx_s2_data_i0 <= rx_s1_data_i0;
      if (rx_s1_valid_q0) rx_s2_data_q0 <= rx_s1_data_q0;

      rx_s3_valid_i0  <= rx_s2_valid_i0;  rx_s3_valid_q0  <= rx_s2_valid_q0;
      rx_s3_enable_i0 <= rx_s2_enable_i0; rx_s3_enable_q0 <= rx_s2_enable_q0;
      if (rx_s2_valid_i0) rx_s3_data_i0 <= rx_s2_data_i0;
      if (rx_s2_valid_q0) rx_s3_data_q0 <= rx_s2_data_q0;

      rx_s4_valid_i0  <= rx_s3_valid_i0;  rx_s4_valid_q0  <= rx_s3_valid_q0;
      rx_s4_enable_i0 <= rx_s3_enable_i0; rx_s4_enable_q0 <= rx_s3_enable_q0;
      if (rx_s3_valid_i0) rx_s4_data_i0 <= rx_dc_active ? {{4{dc_out_i0[11]}}, dc_out_i0} : rx_s3_data_i0;
      if (rx_s3_valid_q0) rx_s4_data_q0 <= rx_dc_active ? {{4{dc_out_q0[11]}}, dc_out_q0} : rx_s3_data_q0;

      rx1_s1_valid_i1  <= rx_in_valid_i1;  rx1_s1_valid_q1  <= rx_in_valid_q1;
      rx1_s1_enable_i1 <= rx_in_enable_i1; rx1_s1_enable_q1 <= rx_in_enable_q1;
      if (rx_in_valid_i1) rx1_s1_data_i1 <= rx_in_data_i1;
      if (rx_in_valid_q1) rx1_s1_data_q1 <= rx_in_data_q1;

      rx1_s2_valid_i1  <= rx1_s1_valid_i1;  rx1_s2_valid_q1  <= rx1_s1_valid_q1;
      rx1_s2_enable_i1 <= rx1_s1_enable_i1; rx1_s2_enable_q1 <= rx1_s1_enable_q1;
      if (rx1_s1_valid_i1) rx1_s2_data_i1 <= rx1_s1_data_i1;
      if (rx1_s1_valid_q1) rx1_s2_data_q1 <= rx1_s1_data_q1;

      rx1_s3_valid_i1  <= rx1_s2_valid_i1;  rx1_s3_valid_q1  <= rx1_s2_valid_q1;
      rx1_s3_enable_i1 <= rx1_s2_enable_i1; rx1_s3_enable_q1 <= rx1_s2_enable_q1;
      if (rx1_s2_valid_i1) rx1_s3_data_i1 <= rx1_s2_data_i1;
      if (rx1_s2_valid_q1) rx1_s3_data_q1 <= rx1_s2_data_q1;

      rx1_s4_valid_i1  <= rx1_s3_valid_i1;  rx1_s4_valid_q1  <= rx1_s3_valid_q1;
      rx1_s4_enable_i1 <= rx1_s3_enable_i1; rx1_s4_enable_q1 <= rx1_s3_enable_q1;
      if (rx1_s3_valid_i1) rx1_s4_data_i1 <= rx1_dc_active ? {{4{dc_out_i1[11]}}, dc_out_i1} : rx1_s3_data_i1;
      if (rx1_s3_valid_q1) rx1_s4_data_q1 <= rx1_dc_active ? {{4{dc_out_q1[11]}}, dc_out_q1} : rx1_s3_data_q1;
    end
  end

  dfe_dc_blocker #(.WIDTH(12), .ACC_WIDTH(26)) u_rx_dc_i0 (
    .clk(l_clk), .rst(l_rst), .en(rx_dc_active), .valid_in(rx_s1_valid_i0),
    .shift_k(lclk_rx_dc_shift), .in_data(rx_s1_data_i0[11:0]), .out_data(dc_out_i0), .dc_est(dc_est_i0)
  );
  dfe_dc_blocker #(.WIDTH(12), .ACC_WIDTH(26)) u_rx_dc_q0 (
    .clk(l_clk), .rst(l_rst), .en(rx_dc_active), .valid_in(rx_s1_valid_q0),
    .shift_k(lclk_rx_dc_shift), .in_data(rx_s1_data_q0[11:0]), .out_data(dc_out_q0), .dc_est(dc_est_q0)
  );
  dfe_dc_blocker #(.WIDTH(12), .ACC_WIDTH(26)) u_rx_dc_i1 (
    .clk(l_clk), .rst(l_rst), .en(rx1_dc_active), .valid_in(rx1_s1_valid_i1),
    .shift_k(lclk_rx_dc_shift), .in_data(rx1_s1_data_i1[11:0]), .out_data(dc_out_i1), .dc_est(dc_est_i1)
  );
  dfe_dc_blocker #(.WIDTH(12), .ACC_WIDTH(26)) u_rx_dc_q1 (
    .clk(l_clk), .rst(l_rst), .en(rx1_dc_active), .valid_in(rx1_s1_valid_q1),
    .shift_k(lclk_rx_dc_shift), .in_data(rx1_s1_data_q1[11:0]), .out_data(dc_out_q1), .dc_est(dc_est_q1)
  );

  wire        iq_out_valid_w, iq_out_ei_w, iq_out_eq_w;
  wire [15:0] iq_out_i_w, iq_out_q_w;
  dfe_iq_comp u_rx_iq_comp (
    .clk(l_clk), .rst(l_rst), .en(rx_iq_active),
    .valid_in(rx_s4_valid_i0), .enable_i_in(rx_s4_enable_i0), .enable_q_in(rx_s4_enable_q0),
    .in_full_i(rx_s4_data_i0), .in_full_q(rx_s4_data_q0),
    .gain_i(lclk_rx_iq_gain_i), .gain_q(lclk_rx_iq_gain_q), .phase_c(lclk_rx_iq_phase_c),
    .valid_out(iq_out_valid_w), .enable_i_out(iq_out_ei_w), .enable_q_out(iq_out_eq_w),
    .out_full_i(iq_out_i_w), .out_full_q(iq_out_q_w)
  );

  wire        iq1_out_valid_w, iq1_out_ei_w, iq1_out_eq_w;
  wire [15:0] iq1_out_i_w, iq1_out_q_w;
  dfe_iq_comp u_rx1_iq_comp (
    .clk(l_clk), .rst(l_rst), .en(rx1_iq_active),
    .valid_in(rx1_s4_valid_i1), .enable_i_in(rx1_s4_enable_i1), .enable_q_in(rx1_s4_enable_q1),
    .in_full_i(rx1_s4_data_i1), .in_full_q(rx1_s4_data_q1),
    .gain_i(lclk_rx1_iq_gain_i), .gain_q(lclk_rx1_iq_gain_q), .phase_c(lclk_rx1_iq_phase_c),
    .valid_out(iq1_out_valid_w), .enable_i_out(iq1_out_ei_w), .enable_q_out(iq1_out_eq_w),
    .out_full_i(iq1_out_i_w), .out_full_q(iq1_out_q_w)
  );

  // Local pipelined reset and quasi-static OFDM/MIMO CSR shadows
  (* MAX_FANOUT = 128 *) reg l_rst_stf_r;
  (* MAX_FANOUT = 128 *) reg l_rst_coarse_r;
  (* MAX_FANOUT = 128 *) reg l_rst_lts_r;
  (* MAX_FANOUT = 128 *) reg l_rst_fine_r;
  (* MAX_FANOUT = 128 *) reg l_rst_gate_r;
  (* MAX_FANOUT = 128 *) reg l_rst_top_r;
  reg        ofdm_mon_en_r, ofdm_gate_en_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux0_v_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux0_i_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux0_q_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux1_v_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux1_i_r;
  (* DONT_TOUCH = "TRUE" *) reg ofdm_gate_mux1_q_r;
  reg        ofdm_cfo_comp_en_r, ofdm_out_fft_en_r, ofdm_tag_en_r, ofdm_he_detect_en_r, ofdm_dec_en_r;
  reg [1:0]  ofdm_strm_mode_r, mimo_mode_r;
  reg [7:0]  sc_thresh_num_r, min_plateau_r;
  reg [15:0] pwr_floor_r;
  reg        stat_clr_ofdm_r;

  always @(posedge l_clk) begin
    l_rst_stf_r          <= l_rst;
    l_rst_coarse_r       <= l_rst;
    l_rst_lts_r          <= l_rst;
    l_rst_fine_r         <= l_rst;
    l_rst_gate_r         <= l_rst;
    l_rst_top_r          <= l_rst;
    ofdm_mon_en_r        <= lclk_ofdm_mon_en;
    ofdm_gate_en_r       <= lclk_ofdm_gate_en;
    ofdm_gate_mux0_v_r   <= lclk_ofdm_gate_en;
    ofdm_gate_mux0_i_r   <= lclk_ofdm_gate_en;
    ofdm_gate_mux0_q_r   <= lclk_ofdm_gate_en;
    ofdm_gate_mux1_v_r   <= lclk_ofdm_gate_en;
    ofdm_gate_mux1_i_r   <= lclk_ofdm_gate_en;
    ofdm_gate_mux1_q_r   <= lclk_ofdm_gate_en;
    ofdm_cfo_comp_en_r   <= lclk_ofdm_cfo_comp_en;
    ofdm_out_fft_en_r    <= lclk_ofdm_out_fft_en;
    ofdm_tag_en_r        <= lclk_ofdm_tag_en;
    ofdm_he_detect_en_r  <= lclk_ofdm_he_detect_en;
    ofdm_dec_en_r        <= lclk_ofdm_dec_en;
    ofdm_strm_mode_r     <= lclk_ofdm_strm_mode;
    mimo_mode_r          <= lclk_mimo_mode;
    sc_thresh_num_r      <= lclk_sc_thresh_num;
    min_plateau_r        <= lclk_min_plateau;
    pwr_floor_r          <= lclk_pwr_floor;
    stat_clr_ofdm_r      <= lclk_stat_clear_pulse;
  end

  // -------------------------------------------------------------------------
  // Post-DFE 12-bit RX streams + dedicated OFDM register stage + 2-cycle EWMA power switch
  // (keeps iq_out_*_w -> rx_out_* bypass latency exact while isolating OFDM/CORDIC/STF fanout)
  reg        ofdm_rx_v_r;
  (* MAX_FANOUT = 32 *) reg signed [11:0] ofdm_rx0_i_r, ofdm_rx0_q_r, ofdm_rx1_i_r, ofdm_rx1_q_r;
  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      ofdm_rx_v_r  <= 1'b0;
      ofdm_rx0_i_r <= 12'sd0; ofdm_rx0_q_r <= 12'sd0;
      ofdm_rx1_i_r <= 12'sd0; ofdm_rx1_q_r <= 12'sd0;
    end else begin
      ofdm_rx_v_r <= iq_out_valid_w;
      if (iq_out_valid_w) begin
        ofdm_rx0_i_r <= iq_out_i_w[11:0];
        ofdm_rx0_q_r <= iq_out_q_w[11:0];
        ofdm_rx1_i_r <= iq1_out_i_w[11:0];
        ofdm_rx1_q_r <= iq1_out_q_w[11:0];
      end
    end
  end

  wire               rx0_pipe_valid = ofdm_rx_v_r;
  wire signed [11:0] rx0_pipe_i     = ofdm_rx0_i_r;
  wire signed [11:0] rx0_pipe_q     = ofdm_rx0_q_r;

  wire signed [11:0] rx1_pipe_i     = ofdm_rx1_i_r;
  wire signed [11:0] rx1_pipe_q     = ofdm_rx1_q_r;

  wire [10:0] ewma_m0i_w = rx0_pipe_i[11] ? ~rx0_pipe_i[10:0] : rx0_pipe_i[10:0];
  wire [10:0] ewma_m0q_w = rx0_pipe_q[11] ? ~rx0_pipe_q[10:0] : rx0_pipe_q[10:0];
  wire [10:0] ewma_m1i_w = rx1_pipe_i[11] ? ~rx1_pipe_i[10:0] : rx1_pipe_i[10:0];
  wire [10:0] ewma_m1q_w = rx1_pipe_q[11] ? ~rx1_pipe_q[10:0] : rx1_pipe_q[10:0];

  reg        ewma_l1_v_r;
  reg [11:0] ewma_l1_0_r, ewma_l1_1_r;
  reg [17:0] pwr0_ewma_r, pwr1_ewma_r;
  reg        sync_ch_sel_r;
  reg        fine_pending_reg;

  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      ewma_l1_v_r   <= 1'b0;
      ewma_l1_0_r   <= 12'd0;
      ewma_l1_1_r   <= 12'd0;
      pwr0_ewma_r   <= 18'd0;
      pwr1_ewma_r   <= 18'd0;
      sync_ch_sel_r <= 1'b0;
    end else begin
      ewma_l1_v_r <= rx0_pipe_valid;
      if (rx0_pipe_valid) begin
        ewma_l1_0_r <= {1'b0, ewma_m0i_w} + {1'b0, ewma_m0q_w};
        ewma_l1_1_r <= {1'b0, ewma_m1i_w} + {1'b0, ewma_m1q_w};
      end
      if (ewma_l1_v_r) begin
        pwr0_ewma_r <= pwr0_ewma_r - {5'd0, pwr0_ewma_r[17:5]} + {6'd0, ewma_l1_0_r};
        pwr1_ewma_r <= pwr1_ewma_r - {5'd0, pwr1_ewma_r[17:5]} + {6'd0, ewma_l1_1_r};
      end
      if (mimo_mode_r == MODE_SISO) begin
        sync_ch_sel_r <= 1'b0;
      end else if (!stf_active_w && !gate_busy_w && !fine_pending_reg) begin
        if (!sync_ch_sel_r && ({1'b0, pwr1_ewma_r} > {pwr0_ewma_r, 1'b0})) begin
          sync_ch_sel_r <= 1'b1;
        end else if (sync_ch_sel_r && ({1'b0, pwr0_ewma_r} > {pwr1_ewma_r, 1'b0})) begin
          sync_ch_sel_r <= 1'b0;
        end
      end
    end
  end

  wire signed [11:0] sync_in_i_w = sync_ch_sel_r ? rx1_pipe_i : rx0_pipe_i;
  wire signed [11:0] sync_in_q_w = sync_ch_sel_r ? rx1_pipe_q : rx0_pipe_q;
  wire signed [11:0] alt_in_i_w  = sync_ch_sel_r ? rx0_pipe_i : rx1_pipe_i;
  wire signed [11:0] alt_in_q_w  = sync_ch_sel_r ? rx0_pipe_q : rx1_pipe_q;

  wire               stf_det_pulse_w, he_rlsig_pulse_w;
  wire signed [27:0] stf_corr_re_w, stf_corr_im_w;
  wire               lts_pulse_any_w;
  wire        [15:0] lts_score_any_w;
  wire signed [27:0] fine_vec_x_w, fine_vec_y_w;
  wire        [9:0]  lts_lookback_any_w;

  ofdm_stf_sync #(.LAG_STF(16), .LAG_RLSIG(80)) u_stf_sync (
    .clk              (l_clk),
    .rst              (l_rst_stf_r),
    .stat_clear       (stat_clr_ofdm_r),
    .en               (ofdm_mon_en_r),
    .he_detect_en     (ofdm_he_detect_en_r),
    .sc_thresh_num    (sc_thresh_num_r),
    .min_plateau      (min_plateau_r),
    .pwr_floor        (pwr_floor_r),
    .in_valid         (rx0_pipe_valid),
    .in_i             (sync_in_i_w),
    .in_q             (sync_in_q_w),
    .lts_locked_pulse (lts_pulse_any_w),
    .stf_active       (stf_active_w),
    .stf_det_pulse    (stf_det_pulse_w),
    .stf_corr_re      (stf_corr_re_w),
    .stf_corr_im      (stf_corr_im_w),
    .he_rlsig_pulse   (he_rlsig_pulse_w),
    .he_rlsig_flag    (he_rlsig_flag_w),
    .stf_det_cnt      (ofdm_stf_cnt_w),
    .he_det_cnt       (ofdm_he_cnt_w)
  );

  localparam integer COARSE_ROT_LAT = 18;

  wire               coarse_vec_out_valid_w;
  wire signed [19:0] coarse_ang_bam20_w;
  wire               sync_rot_out_valid_w, alt_rot_out_valid_w;
  wire signed [11:0] sync_rot_out_i_w, sync_rot_out_q_w;
  wire signed [11:0] alt_rot_out_i_w,  alt_rot_out_q_w;

  reg signed [19:0]  dphi_coarse_reg, neg_dphi_coarse_reg;
  reg                coarse_cfo_armed_reg, coarse_nco_load_reg;

  wire signed [20:0] coarse_ang_rnd_w = {coarse_ang_bam20_w[19], coarse_ang_bam20_w} + 21'sd8;
  wire signed [19:0] dphi_coarse_w    = {{3{coarse_ang_rnd_w[20]}}, coarse_ang_rnd_w[20:4]};

  ofdm_cordic20 #(.VEC_ITERATIVE(1)) u_coarse_cordic (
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
    .rot_in_valid    (rx0_pipe_valid),
    .rot_in_i        (sync_in_i_w),
    .rot_in_q        (sync_in_q_w),
    .rot_out_valid   (sync_rot_out_valid_w),
    .rot_out_i       (sync_rot_out_i_w),
    .rot_out_q       (sync_rot_out_q_w)
  );

  // Rotation-only coarse CFO corrector for the secondary RX channel (for Alamouti LTF sync)
  ofdm_cordic20 #(.VEC_ITERATIVE(1)) u_coarse_rot_alt (
    .clk             (l_clk),
    .rst             (l_rst_coarse_r),
    .vec_in_valid    (1'b0),
    .vec_x           (28'sd0),
    .vec_y           (28'sd0),
    .vec_out_valid   (),
    .vec_angle_bam20 (),
    .nco_load        (coarse_nco_load_reg),
    .nco_step_bam20  (neg_dphi_coarse_reg),
    .rot_bypass      (~(ofdm_mon_en_r & coarse_cfo_armed_reg)),
    .rot_in_valid    (rx0_pipe_valid),
    .rot_in_i        (alt_in_i_w),
    .rot_in_q        (alt_in_q_w),
    .rot_out_valid   (alt_rot_out_valid_w),
    .rot_out_i       (alt_rot_out_i_w),
    .rot_out_q       (alt_rot_out_q_w)
  );

  wire signed [11:0] ch0_rot_i_w = sync_ch_sel_r ? alt_rot_out_i_w  : sync_rot_out_i_w;
  wire signed [11:0] ch0_rot_q_w = sync_ch_sel_r ? alt_rot_out_q_w  : sync_rot_out_q_w;
  wire signed [11:0] ch1_rot_i_w = sync_ch_sel_r ? sync_rot_out_i_w : alt_rot_out_i_w;
  wire signed [11:0] ch1_rot_q_w = sync_ch_sel_r ? sync_rot_out_q_w : alt_rot_out_q_w;

  // Dual 18-cycle raw IQ delay lines matching COARSE_ROT_LAT
  reg        [COARSE_ROT_LAT-1:0] raw_dly_v;
  reg signed [11:0]               raw0_dly_i [0:COARSE_ROT_LAT-1];
  reg signed [11:0]               raw0_dly_q [0:COARSE_ROT_LAT-1];
  reg signed [11:0]               raw1_dly_i [0:COARSE_ROT_LAT-1];
  reg signed [11:0]               raw1_dly_q [0:COARSE_ROT_LAT-1];

  integer di;
  initial begin
    for (di = 0; di < COARSE_ROT_LAT; di = di + 1) begin
      raw0_dly_i[di] = 12'sd0; raw0_dly_q[di] = 12'sd0;
      raw1_dly_i[di] = 12'sd0; raw1_dly_q[di] = 12'sd0;
    end
  end

  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      raw_dly_v <= {COARSE_ROT_LAT{1'b0}};
    end else begin
      raw_dly_v <= {raw_dly_v[COARSE_ROT_LAT-2:0], rx0_pipe_valid};
    end
  end

  // Reset-free unconditional shifts so raw0/1_dly pack into SRLC32Es aligned to raw_dly_v
  always @(posedge l_clk) begin
    raw0_dly_i[0] <= rx0_pipe_i; raw0_dly_q[0] <= rx0_pipe_q;
    raw1_dly_i[0] <= rx1_pipe_i; raw1_dly_q[0] <= rx1_pipe_q;
    for (di = 0; di < COARSE_ROT_LAT - 1; di = di + 1) begin
      raw0_dly_i[di + 1] <= raw0_dly_i[di]; raw0_dly_q[di + 1] <= raw0_dly_q[di];
      raw1_dly_i[di + 1] <= raw1_dly_i[di]; raw1_dly_q[di + 1] <= raw1_dly_q[di];
    end
  end

  wire               raw_aligned_valid_w = raw_dly_v[COARSE_ROT_LAT-1];
  wire signed [11:0] raw0_aligned_i_w    = raw0_dly_i[COARSE_ROT_LAT-1];
  wire signed [11:0] raw0_aligned_q_w    = raw0_dly_q[COARSE_ROT_LAT-1];
  wire signed [11:0] raw1_aligned_i_w    = raw1_dly_i[COARSE_ROT_LAT-1];
  wire signed [11:0] raw1_aligned_q_w    = raw1_dly_q[COARSE_ROT_LAT-1];

  // Unified mode-aware LTF sync + fine CFO correlator (SISO 64-lag, 1x2 MRC 64-lag, 2x2 Alamouti 80-lag)
  ofdm_mimo_alamouti_ltf u_alamouti_ltf (
    .clk                (l_clk),
    .rst                (l_rst_lts_r),
    .stat_clear         (stat_clr_ofdm_r),
    .en                 (ofdm_mon_en_r),
    .mimo_mode          (mimo_mode_r),
    .stf_active         (stf_active_w),
    .in_valid           (sync_rot_out_valid_w),
    .in0_i              ((mimo_mode_r == MODE_SISO) ? sync_rot_out_i_w : ch0_rot_i_w),
    .in0_q              ((mimo_mode_r == MODE_SISO) ? sync_rot_out_q_w : ch0_rot_q_w),
    .in1_i              ((mimo_mode_r == MODE_SISO) ? 12'sd0           : ch1_rot_i_w),
    .in1_q              ((mimo_mode_r == MODE_SISO) ? 12'sd0           : ch1_rot_q_w),
    .lts_det_pulse      (lts_pulse_any_w),
    .lts_peak_score     (lts_score_any_w),
    .fine_corr_re       (fine_vec_x_w),
    .fine_corr_im       (fine_vec_y_w),
    .lts_lookback_to_t1 (lts_lookback_any_w),
    .lts_det_cnt        (ofdm_lts_cnt_w)
  );

  // Fine CORDIC: 30-cycle iterative vectoring
  wire               fine_vec_out_valid_w;
  wire signed [19:0] fine_ang_bam20_w;

  ofdm_cordic20 #(.VEC_ITERATIVE(1)) u_fine_cordic (
    .clk             (l_clk),
    .rst             (l_rst_fine_r),
    .vec_in_valid    (lts_pulse_any_w),
    .vec_x           (fine_vec_x_w),
    .vec_y           (fine_vec_y_w),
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

  wire signed [20:0] fine_ang_rnd_w = {fine_ang_bam20_w[19], fine_ang_bam20_w} + 21'sd32;
  wire signed [19:0] dphi_fine_w    = {{5{fine_ang_rnd_w[20]}}, fine_ang_rnd_w[20:6]};

  reg signed [19:0] dphi_coarse_pkt_reg, dphi_total_reg;
  reg               frame_trig_pulse_r;
  reg        [9:0]  lookback_adj_reg;
  reg        [1:0]  mimo_mode_latched_r;


  always @(posedge l_clk) begin
    if (l_rst_top_r) begin
      dphi_coarse_reg <= 20'sd0; neg_dphi_coarse_reg <= 20'sd0;
      coarse_cfo_armed_reg <= 1'b0; coarse_nco_load_reg <= 1'b0;
      dphi_coarse_pkt_reg <= 20'sd0; dphi_total_reg <= 20'sd0;
      frame_trig_pulse_r <= 1'b0; lookback_adj_reg <= 10'd0;
      fine_pending_reg <= 1'b0; lts_locked_reg <= 1'b0;
      last_lts_score_reg <= 16'd0; last_cfo_reg <= 20'sd0;
      mimo_mode_latched_r <= MODE_MRC_1X2;
    end else begin
      coarse_nco_load_reg <= 1'b0;
      frame_trig_pulse_r  <= 1'b0;

      if (stat_clr_ofdm_r || !ofdm_mon_en_r) begin
        dphi_coarse_reg <= 20'sd0; neg_dphi_coarse_reg <= 20'sd0;
        coarse_cfo_armed_reg <= 1'b0; dphi_coarse_pkt_reg <= 20'sd0;
        dphi_total_reg <= 20'sd0; lookback_adj_reg <= 10'd0;
        fine_pending_reg <= 1'b0; lts_locked_reg <= 1'b0;
        last_lts_score_reg <= 16'd0; last_cfo_reg <= 20'sd0;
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
        if (lts_pulse_any_w) begin
          lts_locked_reg      <= 1'b1;
          last_lts_score_reg  <= lts_score_any_w;
          dphi_coarse_pkt_reg <= coarse_cfo_armed_reg ? dphi_coarse_reg : 20'sd0;
          lookback_adj_reg    <= lts_lookback_any_w + (raw_aligned_valid_w ? 10'd1 : 10'd0);
          fine_pending_reg    <= 1'b1;
        end else if (fine_pending_reg) begin
          if (raw_aligned_valid_w) begin
            lookback_adj_reg <= lookback_adj_reg + 10'd1;
          end
          if (fine_vec_out_valid_w) begin
            fine_pending_reg    <= 1'b0;
            dphi_total_reg      <= dphi_coarse_pkt_reg + dphi_fine_w;
            last_cfo_reg        <= dphi_coarse_pkt_reg + dphi_fine_w;
            mimo_mode_latched_r <= mimo_mode_r;
            frame_trig_pulse_r  <= 1'b1;
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Dual 1024-deep BRAM Packet Gates (ch0 + ch1 locked on identical T1[0])
  // -------------------------------------------------------------------------
  wire               gate0_out_valid_w, gate1_out_valid_w;
  wire signed [15:0] gate0_out_i_w, gate0_out_q_w;
  wire signed [15:0] gate1_out_i_w, gate1_out_q_w;

  wire               dec0_wr_en_w, dec1_wr_en_w;
  wire        [35:0] dec0_wr_data_w, dec1_wr_data_w;
  wire               dec_wr_full_w;
  wire               in_fifo_rd_en_w;
  wire        [53:0] in_fifo_rd_data_w;
  wire               in_fifo_rd_valid_w, in_fifo_rd_empty_w;

  wire               out_fifo_wr_en_w, out_fifo_wr_full_w;
  wire        [35:0] out_fifo_wr_data_w;
  wire               ret_rd_en_w, ret_rd_valid_w, ret_rd_empty_w;
  wire        [35:0] ret_rd_data_w;
  wire               dec_burst_done_tog_w, dec_strm_done_tog_w;

  // Both gates contribute to the same FIFO word. Cross the completion
  // events once before distributing it to the two sample-domain machines.
  (* ASYNC_REG = "TRUE" *) reg burst_done_sync1_reg, burst_done_sync2_reg;
  (* ASYNC_REG = "TRUE" *) reg strm_done_sync1_reg, strm_done_sync2_reg;
  always @(posedge l_clk) begin
    if (l_rst_gate_r) begin
      strm_done_sync1_reg <= 1'b0;
      strm_done_sync2_reg <= 1'b0;
      burst_done_sync1_reg <= 1'b0;
      burst_done_sync2_reg <= 1'b0;
    end else begin
      strm_done_sync1_reg <= dec_strm_done_tog_w;
      strm_done_sync2_reg <= strm_done_sync1_reg;
      burst_done_sync1_reg <= dec_burst_done_tog_w;
      burst_done_sync2_reg <= burst_done_sync1_reg;
    end
  end

  ofdm_frame_gate #(.BUF_ADDR_W(10), .DONE_IS_LOCAL(1)) u_frame_gate_0 (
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
    .in_i                  (raw0_aligned_i_w),
    .in_q                  (raw0_aligned_q_w),
    .frame_trig_pulse      (frame_trig_pulse_r),
    .dphi_total_bam20      (dphi_total_reg),
    .he_rlsig_flag         (he_rlsig_flag_w),
    .lts_score             (last_lts_score_reg),
    .dec_wr_en             (dec0_wr_en_w),
    .dec_wr_data           (dec0_wr_data_w),
    .dec_wr_full           (dec_wr_full_w),
    .ret_rd_en             (ret_rd_en_w),
    .ret_rd_data           (ret_rd_data_w),
    .ret_rd_valid          (ret_rd_valid_w),
    .ret_rd_empty          (ret_rd_empty_w),
    .dec_burst_done_tog    (burst_done_sync2_reg),
    .dec_strm_done_tog     (strm_done_sync2_reg),
    .out_valid             (gate0_out_valid_w),
    .out_i                 (gate0_out_i_w),
    .out_q                 (gate0_out_q_w),
    .gate_busy             (gate_busy_w),
    .pre_ltf_ovf           (pre_ltf_ovf_w),
    .gated_sample_cnt      (ofdm_out_smp_cnt_w)
  );

  ofdm_frame_gate #(.BUF_ADDR_W(10), .DONE_IS_LOCAL(1)) u_frame_gate_1 (
    .clk                   (l_clk),
    .rst                   (l_rst_gate_r),
    .stat_clear            (stat_clr_ofdm_r),
    .gate_en               (ofdm_gate_en_r),
    .cfo_comp_en           (ofdm_cfo_comp_en_r),
    .out_fft_en            (1'b0),
    .tag_en                (ofdm_tag_en_r),
    .dec_en                (ofdm_dec_en_r),
    .strm_mode             (2'b00),
    .cfg_frame_samples     (lclk_frame_samples),
    .cfg_pre_samples       (lclk_pre_ltf_samples),
    .trig_lookback_samples (lookback_adj_reg),
    .in_valid              (raw_aligned_valid_w),
    .in_i                  (raw1_aligned_i_w),
    .in_q                  (raw1_aligned_q_w),
    .frame_trig_pulse      (frame_trig_pulse_r),
    .dphi_total_bam20      (dphi_total_reg),
    .he_rlsig_flag         (he_rlsig_flag_w),
    .lts_score             (last_lts_score_reg),
    .dec_wr_en             (dec1_wr_en_w),
    .dec_wr_data           (dec1_wr_data_w),
    .dec_wr_full           (dec_wr_full_w),
    .ret_rd_en             (),
    .ret_rd_data           (36'd0),
    .ret_rd_valid          (1'b0),
    .ret_rd_empty          (1'b1),
    .dec_burst_done_tog    (burst_done_sync2_reg),
    .dec_strm_done_tog     (strm_done_sync2_reg),
    .out_valid             (gate1_out_valid_w),
    .out_i                 (gate1_out_i_w),
    .out_q                 (gate1_out_q_w),
    .gate_busy             (gate1_busy_w),
    .pre_ltf_ovf           (pre1_ltf_ovf_w),
    .gated_sample_cnt      ()
  );

  // Pack interleaved ch0 + ch1 12-bit IQ + packet metadata into 54-bit async FIFO
  wire [53:0] dec_wr_data_packed_w = {
    dec0_wr_data_w[35:32], // {is_last, is_first, he_flag, close_only}
    mimo_mode_latched_r,   // latched mimo_mode for this burst
    dec0_wr_data_w[31:20], // i0_12
    dec0_wr_data_w[15:4],  // q0_12
    dec1_wr_data_w[31:20], // i1_12
    dec1_wr_data_w[15:4]   // q1_12
  };

  ofdm_async_fifo #(.ADDR_W(10), .DATA_W(54)) u_rx_to_dec_fifo (
    .wr_clk   (l_clk),
    .wr_rst   (lclk_fifo_rst_w),
    .wr_en    (dec0_wr_en_w),
    .wr_data  (dec_wr_data_packed_w),
    .wr_full  (dec_wr_full_w),
    .rd_clk   (s_axi_aclk),
    .rd_rst   (axi_fifo_rst_w),
    .rd_en    (in_fifo_rd_en_w),
    .rd_data  (in_fifo_rd_data_w),
    .rd_valid (in_fifo_rd_valid_w),
    .rd_empty (in_fifo_rd_empty_w)
  );

  ofdm_async_fifo #(.ADDR_W(10), .DATA_W(36)) u_dec_to_rx_fifo (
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

  // 100 MHz Full MIMO OFDM RX Decoder + 4-slot Packet Ring Mailbox
  ofdm_mimo_rx_decoder u_rx_decoder (
    .clk                (s_axi_aclk),
    .rst                (~s_axi_aresetn),
    .dec_en             (axi_dec_en_w),
    .out_fft_en         (axi_out_fft_en_w),
    .strm_mode          (axi_strm_mode_w),
    .sfo_track_en       (axi_sfo_track_en_w),
    .research_256qam_en (axi_research_256qam_en_w),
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
    .sfo_status         (axi_sfo_status_w),
    .mimo_snr_status    (axi_mimo_snr_status_w)
  );

  // RX ch0 & ch1 output muxes
  always @(*) begin
    rx_out_valid_i0  = ofdm_gate_mux0_v_r ? gate0_out_valid_w : iq_out_valid_w;
    rx_out_valid_q0  = ofdm_gate_mux0_v_r ? gate0_out_valid_w : iq_out_valid_w;
    rx_out_enable_i0 = iq_out_ei_w;
    rx_out_enable_q0 = iq_out_eq_w;
    rx_out_data_i0   = ofdm_gate_mux0_i_r ? gate0_out_i_w : iq_out_i_w;
    rx_out_data_q0   = ofdm_gate_mux0_q_r ? gate0_out_q_w : iq_out_q_w;

    rx_out_valid_i1  = ofdm_gate_mux1_v_r ? gate1_out_valid_w : iq1_out_valid_w;
    rx_out_valid_q1  = ofdm_gate_mux1_v_r ? gate1_out_valid_w : iq1_out_valid_w;
    rx_out_enable_i1 = iq1_out_ei_w;
    rx_out_enable_q1 = iq1_out_eq_w;
    rx_out_data_i1   = ofdm_gate_mux1_i_r ? gate1_out_i_w : iq1_out_i_w;
    rx_out_data_q1   = ofdm_gate_mux1_q_r ? gate1_out_q_w : iq1_out_q_w;
  end

  // RX magnitude / peak / clip monitor (ch0)
  wire signed [12:0] rx_i_s = $signed({rx_s1_data_i0[11], rx_s1_data_i0[11:0]});
  wire signed [12:0] rx_q_s = $signed({rx_s1_data_q0[11], rx_s1_data_q0[11:0]});
  wire [12:0] rx_abs_i_w = rx_i_s[12] ? (~rx_i_s + 13'd1) : rx_i_s;
  wire [12:0] rx_abs_q_w = rx_q_s[12] ? (~rx_q_s + 13'd1) : rx_q_s;

  reg [12:0] rx_abs_i_d2, rx_abs_q_d2;
  reg        rx_mon_vld_i_d2, rx_mon_vld_q_d2;
  always @(posedge l_clk) begin
    if (l_rst) begin
      rx_abs_i_d2 <= 13'd0; rx_abs_q_d2 <= 13'd0;
      rx_mon_vld_i_d2 <= 1'b0; rx_mon_vld_q_d2 <= 1'b0;
    end else begin
      rx_mon_vld_i_d2 <= rx_s1_valid_i0; rx_mon_vld_q_d2 <= rx_s1_valid_q0;
      if (rx_s1_valid_i0) rx_abs_i_d2 <= rx_abs_i_w;
      if (rx_s1_valid_q0) rx_abs_q_d2 <= rx_abs_q_w;
    end
  end

  // Post-DFE RX power meters (ch0 + ch1)
  dfe_pwr_meter u_rx_pwr (
    .clk(l_clk), .rst(l_rst), .clear_pulse(lclk_stat_clear_pulse),
    .valid_in(iq_out_valid_w), .in_i(iq_out_i_w[11:0]), .in_q(iq_out_q_w[11:0]),
    .pwr_avg(rx_pwr_avg_w)
  );
  dfe_pwr_meter u_rx1_pwr (
    .clk(l_clk), .rst(l_rst), .clear_pulse(lclk_stat_clear_pulse),
    .valid_in(iq1_out_valid_w), .in_i(iq1_out_i_w[11:0]), .in_q(iq1_out_q_w[11:0]),
    .pwr_avg(rx1_pwr_avg_w)
  );

  // TX path: 17-stage pipelined rectangular/polar CFR + burst envelope ramp
  wire               tx_cfr_valid_w, tx_cfr_clip_hit_w;
  wire signed [15:0] tx_cfr_out_i_w, tx_cfr_out_q_w;
  wire        [15:0] tx_cfr_mag_i_w, tx_cfr_mag_q_w;

  dfe_tx_cfr_ramp u_tx_cfr (
    .clk(l_clk), .rst(l_rst),
    .tx_bypass(lclk_tx_bypass), .clip_en(lclk_tx_clip_en), .cfr_mode(lclk_tx_cfr_mode),
    .gate_en(lclk_tx_gate_en), .burst_mute(lclk_tx_burst_mute),
    .clip_thresh(lclk_tx_clip_thresh), .ramp_step(lclk_tx_ramp_step),
    .valid_i(tx_valid_i0), .valid_q(tx_valid_q0),
    .in_i(tx_in_data_i0), .in_q(tx_in_data_q0),
    .out_valid(tx_cfr_valid_w), .out_i(tx_cfr_out_i_w), .out_q(tx_cfr_out_q_w),
    .out_mag_i(tx_cfr_mag_i_w), .out_mag_q(tx_cfr_mag_q_w), .clip_hit_out(tx_cfr_clip_hit_w)
  );

  always @(*) begin
    tx_out_data_i0 = tx_cfr_out_i_w;
    tx_out_data_q0 = tx_cfr_out_q_w;
  end

  dfe_pwr_meter u_tx_pwr (
    .clk(l_clk), .rst(l_rst), .clear_pulse(lclk_stat_clear_pulse),
    .valid_in(tx_cfr_valid_w), .in_i(tx_cfr_out_i_w[15:4]), .in_q(tx_cfr_out_q_w[15:4]),
    .pwr_avg(tx_pwr_avg_w)
  );

  // Telemetry accumulators (lossless 2-cycle pairwise peak tracker for 250 MHz rx_clk closure)
  reg        clr_mon_d1, tx_mon_vld_d1, tx_clip_d1, tx_mon_vld_d2, tx_clip_d2;
  reg [15:0] tx_mag_i_d1, tx_mag_q_d1, tx_mag_i_d2, tx_mag_q_d2;
  reg        peak_phase_r;
  reg [15:0] rx_pair_a_i_r, rx_pair_a_q_r, tx_pair_a_i_r, tx_pair_a_q_r;
  reg [15:0] rx_pair_max_i_r, rx_pair_max_q_r, tx_pair_max_i_r, tx_pair_max_q_r;
  reg        rx_peak_cmp_i_r, rx_peak_cmp_q_r, tx_peak_cmp_i_r, tx_peak_cmp_q_r;

  always @(posedge l_clk) begin
    tx_mag_i_d1 <= tx_cfr_mag_i_w; tx_mag_q_d1 <= tx_cfr_mag_q_w;
    tx_mag_i_d2 <= tx_mag_i_d1;    tx_mag_q_d2 <= tx_mag_q_d1;
    rx_peak_i_csr_r <= rx_peak_i_reg; rx_peak_q_csr_r <= rx_peak_q_reg;
    tx_peak_i_csr_r <= tx_peak_i_reg; tx_peak_q_csr_r <= tx_peak_q_reg;
  end

  wire rx_clip_hit_d2 = (rx_mon_vld_i_d2 && (rx_abs_i_d2 > {1'b0, lclk_rx_clip_thresh})) ||
                        (rx_mon_vld_q_d2 && (rx_abs_q_d2 > {1'b0, lclk_rx_clip_thresh}));
  wire [15:0] rx_peak_cand_i_w = rx_mon_vld_i_d2 ? {3'd0, rx_abs_i_d2} : 16'd0;
  wire [15:0] rx_peak_cand_q_w = rx_mon_vld_q_d2 ? {3'd0, rx_abs_q_d2} : 16'd0;
  wire [15:0] tx_peak_cand_i_w = tx_mon_vld_d2   ? tx_mag_i_d2          : 16'd0;
  wire [15:0] tx_peak_cand_q_w = tx_mon_vld_d2   ? tx_mag_q_d2          : 16'd0;

  always @(posedge l_clk) begin
    if (l_rst) begin
      clr_mon_d1 <= 1'b0; tx_mon_vld_d1 <= 1'b0; tx_clip_d1 <= 1'b0;
      tx_mon_vld_d2 <= 1'b0; tx_clip_d2 <= 1'b0;
      peak_phase_r <= 1'b0;
      rx_pair_a_i_r <= 16'd0; rx_pair_a_q_r <= 16'd0;
      tx_pair_a_i_r <= 16'd0; tx_pair_a_q_r <= 16'd0;
      rx_pair_max_i_r <= 16'd0; rx_pair_max_q_r <= 16'd0;
      tx_pair_max_i_r <= 16'd0; tx_pair_max_q_r <= 16'd0;
      rx_peak_cmp_i_r <= 1'b0; rx_peak_cmp_q_r <= 1'b0;
      tx_peak_cmp_i_r <= 1'b0; tx_peak_cmp_q_r <= 1'b0;
      rx_peak_i_reg <= 16'd0; rx_peak_q_reg <= 16'd0; rx_clip_cnt_reg <= 32'd0;
      tx_peak_i_reg <= 16'd0; tx_peak_q_reg <= 16'd0; tx_clip_cnt_reg <= 32'd0;
      rx_sample_cnt_reg <= 32'd0; tx_sample_cnt_reg <= 32'd0;
    end else begin
      clr_mon_d1 <= lclk_stat_clear_pulse;
      tx_mon_vld_d1 <= tx_cfr_valid_w; tx_clip_d1 <= tx_cfr_clip_hit_w;
      tx_mon_vld_d2 <= tx_mon_vld_d1;  tx_clip_d2 <= tx_clip_d1;
      if (rx_mon_vld_i_d2) rx_sample_cnt_reg <= rx_sample_cnt_reg + 32'd1;
      if (tx_cfr_valid_w)  tx_sample_cnt_reg <= tx_sample_cnt_reg + 32'd1;

      if (clr_mon_d1) begin
        peak_phase_r <= 1'b0;
        rx_pair_a_i_r <= 16'd0; rx_pair_a_q_r <= 16'd0;
        tx_pair_a_i_r <= 16'd0; tx_pair_a_q_r <= 16'd0;
        rx_pair_max_i_r <= 16'd0; rx_pair_max_q_r <= 16'd0;
        tx_pair_max_i_r <= 16'd0; tx_pair_max_q_r <= 16'd0;
        rx_peak_cmp_i_r <= 1'b0; rx_peak_cmp_q_r <= 1'b0;
        tx_peak_cmp_i_r <= 1'b0; tx_peak_cmp_q_r <= 1'b0;
        rx_peak_i_reg <= 16'd0; rx_peak_q_reg <= 16'd0; rx_clip_cnt_reg <= 32'd0;
        tx_peak_i_reg <= 16'd0; tx_peak_q_reg <= 16'd0; tx_clip_cnt_reg <= 32'd0;
      end else begin
        peak_phase_r <= ~peak_phase_r;
        if (!peak_phase_r) begin
          rx_pair_a_i_r   <= rx_peak_cand_i_w;
          rx_pair_a_q_r   <= rx_peak_cand_q_w;
          tx_pair_a_i_r   <= tx_peak_cand_i_w;
          tx_pair_a_q_r   <= tx_peak_cand_q_w;
          rx_peak_cmp_i_r <= (rx_pair_max_i_r > rx_peak_i_reg);
          rx_peak_cmp_q_r <= (rx_pair_max_q_r > rx_peak_q_reg);
          tx_peak_cmp_i_r <= (tx_pair_max_i_r > tx_peak_i_reg);
          tx_peak_cmp_q_r <= (tx_pair_max_q_r > tx_peak_q_reg);
        end else begin
          rx_pair_max_i_r <= (rx_peak_cand_i_w > rx_pair_a_i_r) ? rx_peak_cand_i_w : rx_pair_a_i_r;
          rx_pair_max_q_r <= (rx_peak_cand_q_w > rx_pair_a_q_r) ? rx_peak_cand_q_w : rx_pair_a_q_r;
          tx_pair_max_i_r <= (tx_peak_cand_i_w > tx_pair_a_i_r) ? tx_peak_cand_i_w : tx_pair_a_i_r;
          tx_pair_max_q_r <= (tx_peak_cand_q_w > tx_pair_a_q_r) ? tx_peak_cand_q_w : tx_pair_a_q_r;
          if (rx_peak_cmp_i_r) rx_peak_i_reg <= rx_pair_max_i_r;
          if (rx_peak_cmp_q_r) rx_peak_q_reg <= rx_pair_max_q_r;
          if (tx_peak_cmp_i_r) tx_peak_i_reg <= tx_pair_max_i_r;
          if (tx_peak_cmp_q_r) tx_peak_q_reg <= tx_pair_max_q_r;
        end
        if (rx_clip_hit_d2 && (rx_clip_cnt_reg != 32'hFFFFFFFF)) rx_clip_cnt_reg <= rx_clip_cnt_reg + 32'd1;
        if (tx_clip_d2 && (tx_clip_cnt_reg != 32'hFFFFFFFF)) tx_clip_cnt_reg <= tx_clip_cnt_reg + 32'd1;
      end
    end
  end

endmodule

// Compact 250 MHz joint ch0+ch1 80-lag Alamouti [L,L; L,-L] LTF matched filter
// and 96-sample argmax peak detector + 32-sample lag-64 fine-CFO correlator.
module ofdm_mimo_alamouti_ltf (
  input  wire               clk,
  input  wire               rst,
  input  wire               stat_clear,
  input  wire               en,
  input  wire        [1:0]  mimo_mode,
  input  wire               stf_active,
  input  wire               in_valid,
  input  wire signed [11:0] in0_i,
  input  wire signed [11:0] in0_q,
  input  wire signed [11:0] in1_i,
  input  wire signed [11:0] in1_q,
  output reg                lts_det_pulse,
  output reg         [15:0] lts_peak_score,
  output reg  signed [27:0] fine_corr_re,
  output reg  signed [27:0] fine_corr_im,
  output reg         [9:0]  lts_lookback_to_t1,
  output reg         [31:0] lts_det_cnt
);

  localparam [63:0] LTF_SIGN_I = 64'h79DB9826C833B73D;
  localparam [63:0] LTF_SIGN_Q = 64'hCF7B03E1F07E4219;

  reg       en_r, stat_clear_r, ctrl_rst_r;
  reg [1:0] mode_r;
  always @(posedge clk) begin
    if (rst) begin
      en_r <= 1'b0; stat_clear_r <= 1'b0; mode_r <= 2'b00; ctrl_rst_r <= 1'b1;
    end else begin
      en_r <= en; stat_clear_r <= stat_clear; mode_r <= mimo_mode;
      ctrl_rst_r <= !en || (mode_r != mimo_mode);
    end
  end

  wire is_siso_r = (mode_r == 2'b00);
  wire is_ala_r  = (mode_r == 2'b10);
  wire v_in = en_r & in_valid;

  // CARRY4-free 4-stage bitwise-OR MSB AGC + pipelined shift/clamp (A0 -> A1 -> A2 -> A3 -> s0)
  reg [9:0] raw_smp_cnt;
  reg       pre_v0, pre_v1, pre_v2, pre_v3;
  reg signed [11:0] pre0_i0, pre0_q0, pre1_i0, pre1_q0;
  reg signed [11:0] pre0_i1, pre0_q1, pre1_i1, pre1_q1;
  reg signed [11:0] pre0_i2, pre0_q2, pre1_i2, pre1_q2;
  reg signed [11:0] pre0_i3, pre0_q3, pre1_i3, pre1_q3;
  reg signed [11:0] vs0_i3, vs0_q3, vs1_i3, vs1_q3;
  reg [9:0]  smp_id_a0, smp_id_a1, smp_id_a2, smp_id_a3;
  reg [10:0] pk_or_r, stf_or_acc_r;
  (* MAX_FANOUT = 12, DONT_TOUCH = "TRUE" *) reg [3:0] agc_sh_0_r, agc_sh_1_r;
  reg        stf_act_d1;

  wire [10:0] m0i = pre0_i0[11] ? ~pre0_i0[10:0] : pre0_i0[10:0];
  wire [10:0] m0q = pre0_q0[11] ? ~pre0_q0[10:0] : pre0_q0[10:0];
  wire [10:0] m1i = pre1_i0[11] ? ~pre1_i0[10:0] : pre1_i0[10:0];
  wire [10:0] m1q = pre1_q0[11] ? ~pre1_q0[10:0] : pre1_q0[10:0];
  wire [3:0] agc_sh_nxt_w = stf_or_acc_r[10] ? 4'd8 :
                            stf_or_acc_r[9]  ? 4'd7 :
                            stf_or_acc_r[8]  ? 4'd6 :
                            stf_or_acc_r[7]  ? 4'd5 :
                            stf_or_acc_r[6]  ? 4'd4 :
                            stf_or_acc_r[5]  ? 4'd3 : 4'd2;

  always @(posedge clk) begin
    if (rst) begin
      raw_smp_cnt <= 10'd0;
      pre_v0 <= 1'b0; pre_v1 <= 1'b0; pre_v2 <= 1'b0; pre_v3 <= 1'b0;
      pre0_i0 <= 12'sd0; pre0_q0 <= 12'sd0; pre1_i0 <= 12'sd0; pre1_q0 <= 12'sd0;
      pre0_i1 <= 12'sd0; pre0_q1 <= 12'sd0; pre1_i1 <= 12'sd0; pre1_q1 <= 12'sd0;
      pre0_i2 <= 12'sd0; pre0_q2 <= 12'sd0; pre1_i2 <= 12'sd0; pre1_q2 <= 12'sd0;
      pre0_i3 <= 12'sd0; pre0_q3 <= 12'sd0; pre1_i3 <= 12'sd0; pre1_q3 <= 12'sd0;
      vs0_i3  <= 12'sd0; vs0_q3  <= 12'sd0; vs1_i3  <= 12'sd0; vs1_q3  <= 12'sd0;
      smp_id_a0 <= 10'd0; smp_id_a1 <= 10'd0; smp_id_a2 <= 10'd0; smp_id_a3 <= 10'd0;
      pk_or_r <= 11'd0; stf_or_acc_r <= 11'd0; agc_sh_0_r <= 4'd2; agc_sh_1_r <= 4'd2;
      stf_act_d1 <= 1'b0;
    end else if (ctrl_rst_r) begin
      raw_smp_cnt <= 10'd0;
      pre_v0 <= 1'b0; pre_v1 <= 1'b0; pre_v2 <= 1'b0; pre_v3 <= 1'b0;
      pk_or_r <= 11'd0; stf_or_acc_r <= 11'd0; agc_sh_0_r <= 4'd2; agc_sh_1_r <= 4'd2;
      stf_act_d1 <= 1'b0;
    end else begin
      pre_v0 <= v_in;
      if (v_in) begin
        raw_smp_cnt <= raw_smp_cnt + 10'd1;
        pre0_i0     <= in0_i;
        pre0_q0     <= in0_q;
        pre1_i0     <= is_siso_r ? 12'sd0 : in1_i;
        pre1_q0     <= is_siso_r ? 12'sd0 : in1_q;
        smp_id_a0   <= raw_smp_cnt;
      end

      pre_v1 <= pre_v0;
      if (pre_v0) begin
        pk_or_r   <= m0i | m0q | m1i | m1q;
        pre0_i1   <= pre0_i0;
        pre0_q1   <= pre0_q0;
        pre1_i1   <= pre1_i0;
        pre1_q1   <= pre1_q0;
        smp_id_a1 <= smp_id_a0;
      end

      pre_v2     <= pre_v1;
      stf_act_d1 <= stf_active;
      if (stf_active && !stf_act_d1) begin
        stf_or_acc_r <= pre_v1 ? pk_or_r : 11'd0;
      end else if (stf_active && pre_v1) begin
        stf_or_acc_r <= stf_or_acc_r | pk_or_r;
      end
      agc_sh_0_r <= agc_sh_nxt_w;
      agc_sh_1_r <= agc_sh_nxt_w;
      if (pre_v1) begin
        pre0_i2   <= pre0_i1;
        pre0_q2   <= pre0_q1;
        pre1_i2   <= pre1_i1;
        pre1_q2   <= pre1_q1;
        smp_id_a2 <= smp_id_a1;
      end

      pre_v3 <= pre_v2;
      if (pre_v2) begin
        vs0_i3    <= pre0_i2 >>> agc_sh_0_r;
        vs0_q3    <= pre0_q2 >>> agc_sh_0_r;
        vs1_i3    <= pre1_i2 >>> agc_sh_1_r;
        vs1_q3    <= pre1_q2 >>> agc_sh_1_r;
        pre0_i3   <= pre0_i2;
        pre0_q3   <= pre0_q2;
        pre1_i3   <= pre1_i2;
        pre1_q3   <= pre1_q2;
        smp_id_a3 <= smp_id_a2;
      end
    end
  end

  function signed [3:0] sat4_fast;
    input signed [11:0] vs;
    begin
      if (!vs[11] && (|vs[9:3]))      sat4_fast =  4'sd7;
      else if (vs[11] && (~&vs[9:3])) sat4_fast = -4'sd8;
      else                            sat4_fast =  vs[3:0];
    end
  endfunction

  // Stage 0: 64-entry SRL-packed shift registers (rdy_144 masks post-reset warmup)
  reg signed [3:0]  q0i_sr [0:63];
  reg signed [3:0]  q0q_sr [0:63];
  reg signed [3:0]  q1i_sr [0:63];
  reg signed [3:0]  q1q_sr [0:63];
  reg signed [11:0] d0i_sr [0:63];
  reg signed [11:0] d0q_sr [0:63];
  reg signed [11:0] d1i_sr [0:63];
  reg signed [11:0] d1q_sr [0:63];

  reg [9:0] t1_id_s0;
  reg [7:0] warmup_cnt;
  reg       rdy_144;
  reg       v_s0, rdy_s0;
  reg signed [3:0]  cur0_q4i_s0, cur0_q4q_s0, cur1_q4i_s0, cur1_q4q_s0;
  reg signed [11:0] cur0_i_s0, cur0_q_s0, del0_i_s0, del0_q_s0;
  reg signed [11:0] cur1_i_s0, cur1_q_s0, del1_i_s0, del1_q_s0;

  wire signed [3:0] in0_q4i_w = sat4_fast(vs0_i3);
  wire signed [3:0] in0_q4q_w = sat4_fast(vs0_q3);
  wire signed [3:0] in1_q4i_w = sat4_fast(vs1_i3);
  wire signed [3:0] in1_q4q_w = sat4_fast(vs1_q3);

  integer si;
  initial begin
    cur0_q4i_s0 = 4'sd0; cur0_q4q_s0 = 4'sd0; cur1_q4i_s0 = 4'sd0; cur1_q4q_s0 = 4'sd0;
    cur0_i_s0 = 12'sd0; cur0_q_s0 = 12'sd0; del0_i_s0 = 12'sd0; del0_q_s0 = 12'sd0;
    cur1_i_s0 = 12'sd0; cur1_q_s0 = 12'sd0; del1_i_s0 = 12'sd0; del1_q_s0 = 12'sd0;
    for (si = 0; si < 64; si = si + 1) begin
      q0i_sr[si] = 4'sd0;  q0q_sr[si] = 4'sd0;
      q1i_sr[si] = 4'sd0;  q1q_sr[si] = 4'sd0;
      d0i_sr[si] = 12'sd0; d0q_sr[si] = 12'sd0;
      d1i_sr[si] = 12'sd0; d1q_sr[si] = 12'sd0;
    end
  end

  always @(posedge clk) begin
    if (pre_v3) begin
      cur0_q4i_s0 <= in0_q4i_w; cur0_q4q_s0 <= in0_q4q_w;
      cur1_q4i_s0 <= in1_q4i_w; cur1_q4q_s0 <= in1_q4q_w;
      cur0_i_s0   <= pre0_i3;   cur0_q_s0   <= pre0_q3;
      del0_i_s0   <= d0i_sr[0]; del0_q_s0   <= d0q_sr[0];
      cur1_i_s0   <= pre1_i3;   cur1_q_s0   <= pre1_q3;
      del1_i_s0   <= d1i_sr[0]; del1_q_s0   <= d1q_sr[0];

      q0i_sr[63] <= in0_q4i_w; q0q_sr[63] <= in0_q4q_w;
      q1i_sr[63] <= in1_q4i_w; q1q_sr[63] <= in1_q4q_w;
      d0i_sr[63] <= pre0_i3;   d0q_sr[63] <= pre0_q3;
      d1i_sr[63] <= pre1_i3;   d1q_sr[63] <= pre1_q3;
      for (si = 0; si < 63; si = si + 1) begin
        q0i_sr[si] <= q0i_sr[si + 1]; q0q_sr[si] <= q0q_sr[si + 1];
        q1i_sr[si] <= q1i_sr[si + 1]; q1q_sr[si] <= q1q_sr[si + 1];
        d0i_sr[si] <= d0i_sr[si + 1]; d0q_sr[si] <= d0q_sr[si + 1];
        d1i_sr[si] <= d1i_sr[si + 1]; d1q_sr[si] <= d1q_sr[si + 1];
      end
    end
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      warmup_cnt <= 8'd0; rdy_144 <= 1'b0;
      v_s0 <= 1'b0; rdy_s0 <= 1'b0; t1_id_s0 <= 10'd0;
    end else begin
      v_s0 <= pre_v3;
      if (pre_v3) begin
        t1_id_s0 <= smp_id_a3 - (is_ala_r ? 10'd143 : 10'd127);
        rdy_s0   <= rdy_144;
        if (warmup_cnt >= (is_ala_r ? 8'd143 : 8'd127)) rdy_144 <= 1'b1;
        else warmup_cnt <= warmup_cnt + 8'd1;
      end
    end
  end

  // Stage 1: 64-tap sign-only tap pre-adds + lag-64 fine-CFO DSPs + 4-bit energy
  reg signed [4:0] t0_re [0:63];
  reg signed [4:0] t0_im [0:63];
  reg signed [4:0] t1_re [0:63];
  reg signed [4:0] t1_im [0:63];
  reg [8:0]        pwr0_s1, pwr1_s1;
  (* use_dsp = "yes" *) reg signed [23:0] f0_ii_s1, f0_qq_s1, f0_qi_s1, f0_iq_s1;
  (* use_dsp = "yes" *) reg signed [23:0] f1_ii_s1, f1_qq_s1, f1_qi_s1, f1_iq_s1;
  reg v_s1, v_s2, v_s3, v_s4, v_s5, v_s6, v_s7, v_s8, v_s8b, v_s9;

  integer ki;
  always @(posedge clk) begin
    if (v_s0) begin
      pwr0_s1 <= ($signed(cur0_q4i_s0) * $signed(cur0_q4i_s0)) + ($signed(cur0_q4q_s0) * $signed(cur0_q4q_s0));
      pwr1_s1 <= ($signed(cur1_q4i_s0) * $signed(cur1_q4i_s0)) + ($signed(cur1_q4q_s0) * $signed(cur1_q4q_s0));
      f0_ii_s1 <= cur0_i_s0 * del0_i_s0; f0_qq_s1 <= cur0_q_s0 * del0_q_s0;
      f0_qi_s1 <= cur0_q_s0 * del0_i_s0; f0_iq_s1 <= cur0_i_s0 * del0_q_s0;
      f1_ii_s1 <= cur1_i_s0 * del1_i_s0; f1_qq_s1 <= cur1_q_s0 * del1_q_s0;
      f1_qi_s1 <= cur1_q_s0 * del1_i_s0; f1_iq_s1 <= cur1_i_s0 * del1_q_s0;

      for (ki = 0; ki < 64; ki = ki + 1) begin
        t0_re[ki] <= (LTF_SIGN_I[ki] ?  $signed({q0i_sr[ki][3], q0i_sr[ki]}) : -$signed({q0i_sr[ki][3], q0i_sr[ki]})) +
                     (LTF_SIGN_Q[ki] ?  $signed({q0q_sr[ki][3], q0q_sr[ki]}) : -$signed({q0q_sr[ki][3], q0q_sr[ki]}));
        t0_im[ki] <= (LTF_SIGN_I[ki] ?  $signed({q0q_sr[ki][3], q0q_sr[ki]}) : -$signed({q0q_sr[ki][3], q0q_sr[ki]})) -
                     (LTF_SIGN_Q[ki] ?  $signed({q0i_sr[ki][3], q0i_sr[ki]}) : -$signed({q0i_sr[ki][3], q0i_sr[ki]}));
        t1_re[ki] <= (LTF_SIGN_I[ki] ?  $signed({q1i_sr[ki][3], q1i_sr[ki]}) : -$signed({q1i_sr[ki][3], q1i_sr[ki]})) +
                     (LTF_SIGN_Q[ki] ?  $signed({q1q_sr[ki][3], q1q_sr[ki]}) : -$signed({q1q_sr[ki][3], q1q_sr[ki]}));
        t1_im[ki] <= (LTF_SIGN_I[ki] ?  $signed({q1q_sr[ki][3], q1q_sr[ki]}) : -$signed({q1q_sr[ki][3], q1q_sr[ki]})) -
                     (LTF_SIGN_Q[ki] ?  $signed({q1i_sr[ki][3], q1i_sr[ki]}) : -$signed({q1i_sr[ki][3], q1i_sr[ki]}));
      end
    end
  end

  // Stages 2..7: 6-level binary adder tree for xc0_re/im and xc1_re/im
  reg signed [5:0]  a1_0r [0:31], a1_0i [0:31], a1_1r [0:31], a1_1i [0:31];
  reg signed [6:0]  a2_0r [0:15], a2_0i [0:15], a2_1r [0:15], a2_1i [0:15];
  reg signed [7:0]  a3_0r [0:7],  a3_0i [0:7],  a3_1r [0:7],  a3_1i [0:7];
  reg signed [8:0]  a4_0r [0:3],  a4_0i [0:3],  a4_1r [0:3],  a4_1i [0:3];
  reg signed [9:0]  a5_0r [0:1],  a5_0i [0:1],  a5_1r [0:1],  a5_1i [0:1];
  reg signed [10:0] xc0_re_s7, xc0_im_s7, xc1_re_s7, xc1_im_s7;

  integer ti;
  always @(posedge clk) begin
    if (v_s1) for (ti = 0; ti < 32; ti = ti + 1) begin
      a1_0r[ti] <= {t0_re[2*ti][4], t0_re[2*ti]} + {t0_re[2*ti+1][4], t0_re[2*ti+1]};
      a1_0i[ti] <= {t0_im[2*ti][4], t0_im[2*ti]} + {t0_im[2*ti+1][4], t0_im[2*ti+1]};
      a1_1r[ti] <= {t1_re[2*ti][4], t1_re[2*ti]} + {t1_re[2*ti+1][4], t1_re[2*ti+1]};
      a1_1i[ti] <= {t1_im[2*ti][4], t1_im[2*ti]} + {t1_im[2*ti+1][4], t1_im[2*ti+1]};
    end
    if (v_s2) for (ti = 0; ti < 16; ti = ti + 1) begin
      a2_0r[ti] <= {a1_0r[2*ti][5], a1_0r[2*ti]} + {a1_0r[2*ti+1][5], a1_0r[2*ti+1]};
      a2_0i[ti] <= {a1_0i[2*ti][5], a1_0i[2*ti]} + {a1_0i[2*ti+1][5], a1_0i[2*ti+1]};
      a2_1r[ti] <= {a1_1r[2*ti][5], a1_1r[2*ti]} + {a1_1r[2*ti+1][5], a1_1r[2*ti+1]};
      a2_1i[ti] <= {a1_1i[2*ti][5], a1_1i[2*ti]} + {a1_1i[2*ti+1][5], a1_1i[2*ti+1]};
    end
    if (v_s3) for (ti = 0; ti < 8; ti = ti + 1) begin
      a3_0r[ti] <= {a2_0r[2*ti][6], a2_0r[2*ti]} + {a2_0r[2*ti+1][6], a2_0r[2*ti+1]};
      a3_0i[ti] <= {a2_0i[2*ti][6], a2_0i[2*ti]} + {a2_0i[2*ti+1][6], a2_0i[2*ti+1]};
      a3_1r[ti] <= {a2_1r[2*ti][6], a2_1r[2*ti]} + {a2_1r[2*ti+1][6], a2_1r[2*ti+1]};
      a3_1i[ti] <= {a2_1i[2*ti][6], a2_1i[2*ti]} + {a2_1i[2*ti+1][6], a2_1i[2*ti+1]};
    end
    if (v_s4) for (ti = 0; ti < 4; ti = ti + 1) begin
      a4_0r[ti] <= {a3_0r[2*ti][7], a3_0r[2*ti]} + {a3_0r[2*ti+1][7], a3_0r[2*ti+1]};
      a4_0i[ti] <= {a3_0i[2*ti][7], a3_0i[2*ti]} + {a3_0i[2*ti+1][7], a3_0i[2*ti+1]};
      a4_1r[ti] <= {a3_1r[2*ti][7], a3_1r[2*ti]} + {a3_1r[2*ti+1][7], a3_1r[2*ti+1]};
      a4_1i[ti] <= {a3_1i[2*ti][7], a3_1i[2*ti]} + {a3_1i[2*ti+1][7], a3_1i[2*ti+1]};
    end
    if (v_s5) for (ti = 0; ti < 2; ti = ti + 1) begin
      a5_0r[ti] <= {a4_0r[2*ti][8], a4_0r[2*ti]} + {a4_0r[2*ti+1][8], a4_0r[2*ti+1]};
      a5_0i[ti] <= {a4_0i[2*ti][8], a4_0i[2*ti]} + {a4_0i[2*ti+1][8], a4_0i[2*ti+1]};
      a5_1r[ti] <= {a4_1r[2*ti][8], a4_1r[2*ti]} + {a4_1r[2*ti+1][8], a4_1r[2*ti+1]};
      a5_1i[ti] <= {a4_1i[2*ti][8], a4_1i[2*ti]} + {a4_1i[2*ti+1][8], a4_1i[2*ti+1]};
    end
    if (v_s6) begin
      xc0_re_s7 <= {a5_0r[0][9], a5_0r[0]} + {a5_0r[1][9], a5_0r[1]};
      xc0_im_s7 <= {a5_0i[0][9], a5_0i[0]} + {a5_0i[1][9], a5_0i[1]};
      xc1_re_s7 <= {a5_1r[0][9], a5_1r[0]} + {a5_1r[1][9], a5_1r[1]};
      xc1_im_s7 <= {a5_1i[0][9], a5_1i[0]} + {a5_1i[1][9], a5_1i[1]};
    end
  end

  // Parallel 64-sample running energy (e0+e1) & mode-aware (16 or 64) running fine-CFO
  (* ram_style = "distributed" *) reg [9:0]         e64_mem  [0:63];
  (* ram_style = "distributed" *) reg signed [25:0] fre_mem  [0:63];
  (* ram_style = "distributed" *) reg signed [25:0] fim_mem  [0:63];

  reg [5:0]  ewin_ptr;
  reg        ewin_full;
  reg [5:0]  fwin_ptr;
  reg        fwin_full;
  wire [5:0] fwin_max_w = is_ala_r ? 6'd15 : 6'd63;
  reg [9:0]  new_e_s2, old_e_s2;
  reg signed [10:0] dif_e_s3;
  reg [15:0] e64_s4, e64_s5, e64_s6, e64_s7, e64_s8;

  reg signed [24:0] fp0_re_s2, fp1_re_s2, fp0_im_s2, fp1_im_s2;
  reg signed [25:0] fp_re_s3, fp_im_s3, new_fre_s4, old_fre_s4, new_fim_s4, old_fim_s4;
  reg signed [26:0] dif_fre_s5, dif_fim_s5;
  reg signed [31:0] fine16_re_s6, fine16_im_s6;
  reg signed [27:0] fine_re_dly [0:1];
  reg signed [27:0] fine_im_dly [0:1];

  always @(posedge clk) begin
    if (v_s1) begin
      new_e_s2  <= {1'b0, pwr0_s1} + {1'b0, pwr1_s1};
      fp0_re_s2 <= {f0_ii_s1[23], f0_ii_s1} + {f0_qq_s1[23], f0_qq_s1};
      fp1_re_s2 <= {f1_ii_s1[23], f1_ii_s1} + {f1_qq_s1[23], f1_qq_s1};
      fp0_im_s2 <= {f0_qi_s1[23], f0_qi_s1} - {f0_iq_s1[23], f0_iq_s1};
      fp1_im_s2 <= {f1_qi_s1[23], f1_qi_s1} - {f1_iq_s1[23], f1_iq_s1};
    end
    if (v_s2) begin
      old_e_s2          <= ewin_full ? e64_mem[ewin_ptr] : 10'd0;
      e64_mem[ewin_ptr] <= new_e_s2;
      fp_re_s3          <= {fp0_re_s2[24], fp0_re_s2} + {fp1_re_s2[24], fp1_re_s2};
      fp_im_s3          <= {fp0_im_s2[24], fp0_im_s2} + {fp1_im_s2[24], fp1_im_s2};
    end
    if (v_s3) begin
      dif_e_s3          <= $signed({1'b0, new_e_s2}) - $signed({1'b0, old_e_s2});
      new_fre_s4        <= fp_re_s3;
      old_fre_s4        <= fwin_full ? fre_mem[fwin_ptr] : 26'sd0;
      new_fim_s4        <= fp_im_s3;
      old_fim_s4        <= fwin_full ? fim_mem[fwin_ptr] : 26'sd0;
      fre_mem[fwin_ptr] <= fp_re_s3;
      fim_mem[fwin_ptr] <= fp_im_s3;
    end
    if (v_s4) begin
      e64_s5     <= e64_s4;
      dif_fre_s5 <= {new_fre_s4[25], new_fre_s4} - {old_fre_s4[25], old_fre_s4};
      dif_fim_s5 <= {new_fim_s4[25], new_fim_s4} - {old_fim_s4[25], old_fim_s4};
    end
    if (v_s5) begin e64_s6 <= e64_s5; end
    if (v_s6) begin
      e64_s7         <= e64_s6;
      fine_re_dly[0] <= is_ala_r ? fine16_re_s6[29:2] : fine16_re_s6[31:4];
      fine_im_dly[0] <= is_ala_r ? fine16_im_s6[29:2] : fine16_im_s6[31:4];
    end
    if (v_s7) begin e64_s8 <= e64_s7; fine_re_dly[1] <= fine_re_dly[0]; fine_im_dly[1] <= fine_im_dly[0]; end
  end

  // Fix e64 alignment: pwr_s1 (s1) -> new_e_s2 (s2) -> dif_e_s3 (s3) -> e64_s4 (s4) -> ... -> e64_s8 (s8)
  reg [9:0] new_e_s3_r;
  always @(posedge clk) begin
    if (v_s2) new_e_s3_r <= new_e_s2;
  end

  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      v_s1 <= 1'b0; v_s2 <= 1'b0; v_s3 <= 1'b0; v_s4 <= 1'b0;
      v_s5 <= 1'b0; v_s6 <= 1'b0; v_s7 <= 1'b0; v_s8 <= 1'b0; v_s8b <= 1'b0; v_s9 <= 1'b0;
      ewin_ptr <= 6'd0; ewin_full <= 1'b0;
      fwin_ptr <= 6'd0; fwin_full <= 1'b0;
      e64_s4 <= 16'd0; fine16_re_s6 <= 32'sd0; fine16_im_s6 <= 32'sd0;
    end else begin
      v_s1 <= v_s0; v_s2 <= v_s1; v_s3 <= v_s2; v_s4 <= v_s3;
      v_s5 <= v_s4; v_s6 <= v_s5; v_s7 <= v_s6; v_s8 <= v_s7; v_s8b <= v_s8; v_s9 <= v_s8b;
      if (v_s2) begin
        if (ewin_ptr == 6'd63) begin ewin_ptr <= 6'd0; ewin_full <= 1'b1; end
        else ewin_ptr <= ewin_ptr + 6'd1;
      end
      if (v_s3) begin
        e64_s4 <= $unsigned($signed({1'b0, e64_s4}) + {{6{dif_e_s3[10]}}, dif_e_s3});
        if (fwin_ptr >= fwin_max_w) begin fwin_ptr <= 6'd0; fwin_full <= 1'b1; end
        else fwin_ptr <= fwin_ptr + 6'd1;
      end
      if (v_s5) begin
        fine16_re_s6 <= fine16_re_s6 + {{5{dif_fre_s5[26]}}, dif_fre_s5};
        fine16_im_s6 <= fine16_im_s6 + {{5{dif_fim_s5[26]}}, dif_fim_s5};
      end
    end
  end

  // Wait: dif_e_s3 was computed at v_s3 using old_e_s2 and new_e_s2 (Wait: new_e_s2 was from v_s1 -> ready at s2, old_e_s2 was read at v_s2 -> ready at s3!).
  // In the block above, `new_e_s2` changed on v_s1, so at v_s3 `new_e_s2` is STILL the s2 value unless v_s1 fired back-to-back!
  // Let's use `new_e_s3_r`? Actually if v_s1 fires every cycle (stride=1), `new_e_s2` updates at s2 while `old_e_s2` updates at s3 -- use `new_e_s3_r`!
  // Let's compute `dif_e_s3_fix = new_e_s3_r - old_e_s2` combinationally or in s3!
  wire signed [10:0] dif_e_fixed_w = $signed({1'b0, new_e_s3_r}) - $signed({1'b0, old_e_s2});
  // (We use dif_e_fixed_w below in Stage 4 accumulator!)

  // Stage 8 -> 8b -> 9: X = (|xc0|^2) + (|xc1|^2) split across two 2-input add stages
  reg [15:0] e64_acc_r;
  reg [15:0] e64_acc_s4, e64_acc_s5, e64_acc_s6, e64_acc_s7, e64_acc_s8;
  (* use_dsp = "yes" *) reg [21:0] sq_0r_s8, sq_0i_s8, sq_1r_s8, sq_1i_s8;
  reg [22:0] x0_mag2_s8b, x1_mag2_s8b;
  reg [15:0] e64_s8b, e64_s9;
  reg signed [27:0] fine_re_s8b, fine_im_s8b;
  reg [23:0] x_mag2_s9;
  reg signed [27:0] fine_re_s9, fine_im_s9;

  always @(posedge clk) begin
    if (v_s7) begin
      sq_0r_s8 <= $signed(xc0_re_s7) * $signed(xc0_re_s7);
      sq_0i_s8 <= $signed(xc0_im_s7) * $signed(xc0_im_s7);
      sq_1r_s8 <= $signed(xc1_re_s7) * $signed(xc1_re_s7);
      sq_1i_s8 <= $signed(xc1_im_s7) * $signed(xc1_im_s7);
    end
    if (v_s8) begin
      x0_mag2_s8b <= {1'b0, sq_0r_s8} + {1'b0, sq_0i_s8};
      x1_mag2_s8b <= {1'b0, sq_1r_s8} + {1'b0, sq_1i_s8};
      e64_s8b     <= e64_acc_s8;
      fine_re_s8b <= fine_re_dly[1];
      fine_im_s8b <= fine_im_dly[1];
    end
    if (v_s8b) begin
      x_mag2_s9  <= {1'b0, x0_mag2_s8b} + {1'b0, x1_mag2_s8b};
      e64_s9     <= e64_s8b;
      fine_re_s9 <= fine_re_s8b;
      fine_im_s9 <= fine_im_s8b;
    end
  end

  // Fix e64_s4 accumulator to use dif_e_fixed_w cleanly
  always @(posedge clk) begin
    if (ctrl_rst_r) begin
      e64_acc_r <= 16'd0;
    end else if (v_s3) begin
      e64_acc_r <= $unsigned($signed({1'b0, e64_acc_r}) + {{6{dif_e_fixed_w[10]}}, dif_e_fixed_w});
    end
    if (v_s4) e64_acc_s5 <= e64_acc_r;
    if (v_s5) e64_acc_s6 <= e64_acc_s5;
    if (v_s6) e64_acc_s7 <= e64_acc_s6;
    if (v_s7) e64_acc_s8 <= e64_acc_s7;
  end

  // Pipeline t1_id and rdy across Stages 1..9 (extra s8b stage -> 10 entries)
  reg [9:0] t1_id_pipe [0:9];
  reg       rdy_pipe   [0:9];
  integer pi;
  always @(posedge clk) begin
    t1_id_pipe[0] <= t1_id_s0;
    rdy_pipe[0]   <= rdy_s0;
    for (pi = 0; pi < 9; pi = pi + 1) begin
      t1_id_pipe[pi + 1] <= t1_id_pipe[pi];
      rdy_pipe[pi + 1]   <= rdy_pipe[pi];
    end
  end

  // Stage 9: mode-aware circular delay RAM (BRAM DOA_REG prefetch on v_s8 -> v_s8b)
  (* ram_style = "block" *) reg [95:0] lag80_ram [0:127];
  reg [6:0]  lag_wr_ptr;
  reg [95:0] lag_bram_r, lag_prev_r;
  initial begin
    lag_bram_r = 96'd0;
    lag_prev_r = 96'd0;
  end
  wire [1:0] wr_adv_v8_w   = {1'b0, v_s8b} + {1'b0, v_s9};
  wire [6:0] lag_base_w    = is_ala_r ? 7'd80 : 7'd64;
  wire [6:0] lag_rd_v8_ptr = lag_wr_ptr - lag_base_w + {5'd0, wr_adv_v8_w};

  // Split s9 -> s10 (sums only) -> s10b (compares only) for 250 MHz rx_clk closure
  reg        v_s10, rdy_s10;
  reg [24:0] pair_num_s10;
  reg [16:0] pair_den_s10;
  reg [23:0] cur_x_s10, prv_x_s10;
  reg [26:0] cur_24e_s10, prv_24e_s10;
  reg signed [27:0] pair_fre_s10, pair_fim_s10;
  reg [9:0]  t1_id_s10;

  reg        v_s10b, pair_ok_s10b;
  reg [24:0] pair_num_s10b;
  reg [16:0] pair_den_s10b;
  reg signed [27:0] pair_fre_s10b, pair_fim_s10b;
  reg [9:0]  t1_id_s10b;

  wire [24:0] pair_num_w = {1'b0, x_mag2_s9} + {1'b0, lag_prev_r[95:72]};
  wire [16:0] pair_den_w = {1'b0, e64_s9}    + {1'b0, lag_prev_r[71:56]};

  always @(posedge clk) begin
    if (v_s8) begin
      lag_bram_r <= lag80_ram[lag_rd_v8_ptr];
    end
    if (v_s8b) begin
      lag_prev_r <= lag_bram_r;
    end
    if (v_s9) begin
      lag80_ram[lag_wr_ptr] <= {x_mag2_s9, e64_s9, fine_re_s9, fine_im_s9};
      pair_num_s10 <= pair_num_w;
      pair_den_s10 <= pair_den_w;
      cur_x_s10    <= x_mag2_s9;
      prv_x_s10    <= lag_prev_r[95:72];
      cur_24e_s10  <= {7'd0, e64_s9, 4'd0} + {8'd0, e64_s9, 3'd0};
      prv_24e_s10  <= {7'd0, lag_prev_r[71:56], 4'd0} + {8'd0, lag_prev_r[71:56], 3'd0};
      pair_fre_s10 <= is_ala_r ? (fine_re_s9 + $signed(lag_prev_r[55:28])) : fine_re_s9;
      pair_fim_s10 <= is_ala_r ? (fine_im_s9 + $signed(lag_prev_r[27:0]))  : fine_im_s9;
      t1_id_s10    <= t1_id_pipe[9];
      rdy_s10      <= rdy_pipe[9];
    end
    if (v_s10) begin
      pair_num_s10b <= pair_num_s10;
      pair_den_s10b <= pair_den_s10;
      pair_fre_s10b <= pair_fre_s10;
      pair_fim_s10b <= pair_fim_s10;
      t1_id_s10b    <= t1_id_s10;
      pair_ok_s10b  <= rdy_s10 && (pair_den_s10 > 17'd64) &&
                       (is_ala_r ? ({3'd0, pair_num_s10} >= {6'd0, pair_den_s10, 5'd0})
                                 : (({3'd0, cur_x_s10} >= cur_24e_s10) && ({3'd0, prv_x_s10} >= prv_24e_s10)));
    end
  end

  // Stage 10b..13: 96-sample argmax window with single-DSP 23x17 cross-multiply & 3-cycle settle
  localparam [2:0] ST_IDLE   = 3'd0;
  localparam [2:0] ST_TRACK  = 3'd1;
  localparam [2:0] ST_SETTLE = 3'd2;
  localparam [2:0] ST_EMIT   = 3'd3;
  localparam [2:0] ST_COOL   = 3'd4;

  reg [2:0]  det_state;
  reg [6:0]  win_cnt;
  reg [1:0]  settle_cnt;
  reg [7:0]  cool_cnt;
  reg [24:0] best_num_r;
  reg [16:0] best_den_r;
  reg signed [27:0] best_fre_r, best_fim_r;
  reg [9:0]  best_t1_id_r;
  reg        lts_cnt_sat_r;

  wire [6:0] win_max_w = 7'd95;

  // Cross-multiply comparison pipelined across 4 cycles: AREG/BREG -> DSP MREG -> cmp_win -> best_*
  reg        mul_v_r;
  reg [22:0] mul_la_r, mul_ra_r;
  reg [16:0] mul_lb_r, mul_rb_r;
  reg [24:0] mul_num_r;
  reg [16:0] mul_den_r;
  reg signed [27:0] mul_fre_r, mul_fim_r;
  reg [9:0]  mul_t1_id_r;

  reg        cmp_v_r, cmp_win_r;
  (* DONT_TOUCH = "TRUE" *) reg take_meta_a_r, take_meta_b_r;
  reg [24:0] cmp_num_r, cmp_num_d1_r;
  reg [16:0] cmp_den_r, cmp_den_d1_r;
  reg signed [27:0] cmp_fre_r, cmp_fim_r, cmp_fre_d1_r, cmp_fim_d1_r;
  reg [9:0]  cmp_t1_id_r, cmp_t1_id_d1_r;
  (* use_dsp = "yes" *) reg [39:0] lhs_prod_r, rhs_prod_r;

  wire [9:0] in_smp_cnt_next = raw_smp_cnt + (v_in ? 10'd1 : 10'd0);

  always @(posedge clk) begin
    if (rst) begin
      lag_wr_ptr <= 7'd0; v_s10 <= 1'b0; v_s10b <= 1'b0; det_state <= ST_IDLE;
      win_cnt <= 7'd0; settle_cnt <= 2'd0; cool_cnt <= 8'd0;
      best_num_r <= 25'd0; best_den_r <= 17'd1;
      best_fre_r <= 28'sd0; best_fim_r <= 28'sd0; best_t1_id_r <= 10'd0;
      mul_v_r <= 1'b0; mul_la_r <= 23'd0; mul_lb_r <= 17'd1; mul_ra_r <= 23'd0; mul_rb_r <= 17'd1;
      mul_num_r <= 25'd0; mul_den_r <= 17'd1; mul_fre_r <= 28'sd0; mul_fim_r <= 28'sd0; mul_t1_id_r <= 10'd0;
      cmp_v_r <= 1'b0; cmp_win_r <= 1'b0; take_meta_a_r <= 1'b0; take_meta_b_r <= 1'b0;
      cmp_num_r <= 25'd0; cmp_den_r <= 17'd1;
      cmp_fre_r <= 28'sd0; cmp_fim_r <= 28'sd0; cmp_t1_id_r <= 10'd0;
      cmp_num_d1_r <= 25'd0; cmp_den_d1_r <= 17'd1;
      cmp_fre_d1_r <= 28'sd0; cmp_fim_d1_r <= 28'sd0; cmp_t1_id_d1_r <= 10'd0;
      lhs_prod_r <= 40'd0; rhs_prod_r <= 40'd0;
      lts_det_pulse <= 1'b0; lts_peak_score <= 16'd0;
      fine_corr_re <= 28'sd0; fine_corr_im <= 28'sd0;
      lts_lookback_to_t1 <= 10'd0; lts_det_cnt <= 32'd0; lts_cnt_sat_r <= 1'b0;
    end else begin
      lts_det_pulse <= 1'b0;
      if (stat_clear_r) begin
        lts_det_cnt <= 32'd0; lts_cnt_sat_r <= 1'b0;
      end else if (lts_det_pulse && !lts_cnt_sat_r) begin
        lts_det_cnt <= lts_det_cnt + 32'd1;
        lts_cnt_sat_r <= (lts_det_cnt == 32'hFFFF_FFFE);
      end

      if (ctrl_rst_r) begin
        lag_wr_ptr <= 7'd0; v_s10 <= 1'b0; v_s10b <= 1'b0; det_state <= ST_IDLE;
        win_cnt <= 7'd0; settle_cnt <= 2'd0; cool_cnt <= 8'd0;
        mul_v_r <= 1'b0; cmp_v_r <= 1'b0; cmp_win_r <= 1'b0;
        take_meta_a_r <= 1'b0; take_meta_b_r <= 1'b0;
      end else begin
        v_s10  <= v_s9;
        v_s10b <= v_s10;
        if (v_s9) lag_wr_ptr <= lag_wr_ptr + 7'd1;

        mul_v_r <= 1'b0;
        cmp_v_r <= mul_v_r;
        if (mul_v_r) begin
          lhs_prod_r  <= mul_la_r * mul_lb_r;
          rhs_prod_r  <= mul_ra_r * mul_rb_r;
          cmp_num_r   <= mul_num_r;
          cmp_den_r   <= mul_den_r;
          cmp_fre_r   <= mul_fre_r;
          cmp_fim_r   <= mul_fim_r;
          cmp_t1_id_r <= mul_t1_id_r;
        end

        cmp_win_r     <= cmp_v_r && (lhs_prod_r > rhs_prod_r);
        take_meta_a_r <= cmp_v_r && (lhs_prod_r > rhs_prod_r);
        take_meta_b_r <= cmp_v_r && (lhs_prod_r > rhs_prod_r);
        cmp_num_d1_r  <= cmp_num_r;
        cmp_den_d1_r  <= cmp_den_r;
        cmp_fre_d1_r  <= cmp_fre_r;
        cmp_fim_d1_r  <= cmp_fim_r;
        cmp_t1_id_d1_r <= cmp_t1_id_r;

        if (cmp_win_r) begin
          best_num_r <= cmp_num_d1_r;
          best_den_r <= cmp_den_d1_r;
        end
        if (take_meta_a_r) begin
          best_fre_r   <= cmp_fre_d1_r;
          best_t1_id_r <= cmp_t1_id_d1_r;
        end
        if (take_meta_b_r) begin
          best_fim_r <= cmp_fim_d1_r;
        end

        case (det_state)
          ST_IDLE: begin
            if (v_s10b && pair_ok_s10b) begin
              det_state    <= ST_TRACK;
              win_cnt      <= 7'd1;
              best_num_r   <= pair_num_s10b;
              best_den_r   <= pair_den_s10b;
              best_fre_r   <= pair_fre_s10b;
              best_fim_r   <= pair_fim_s10b;
              best_t1_id_r <= t1_id_s10b;
            end
          end

          ST_TRACK: begin
            if (v_s10b) begin
              if (pair_ok_s10b) begin
                mul_v_r     <= 1'b1;
                mul_la_r    <= pair_num_s10b[24:2];
                mul_lb_r    <= best_den_r;
                mul_ra_r    <= best_num_r[24:2];
                mul_rb_r    <= pair_den_s10b;
                mul_num_r   <= pair_num_s10b;
                mul_den_r   <= pair_den_s10b;
                mul_fre_r   <= pair_fre_s10b;
                mul_fim_r   <= pair_fim_s10b;
                mul_t1_id_r <= t1_id_s10b;
              end
              if (win_cnt >= win_max_w) begin
                settle_cnt <= 2'd0;
                det_state  <= ST_SETTLE;
              end else begin
                win_cnt <= win_cnt + 7'd1;
              end
            end
          end

          ST_SETTLE: begin
            if (settle_cnt == 2'd3) begin
              det_state <= ST_EMIT;
            end else begin
              settle_cnt <= settle_cnt + 2'd1;
            end
          end

          ST_EMIT: begin
            lts_det_pulse      <= 1'b1;
            lts_peak_score     <= best_num_r[24:9];
            fine_corr_re       <= best_fre_r;
            fine_corr_im       <= best_fim_r;
            lts_lookback_to_t1 <= in_smp_cnt_next - best_t1_id_r;
            cool_cnt           <= 8'd0;
            det_state          <= ST_COOL;
          end

          ST_COOL: begin
            if (v_s10b) begin
              if (cool_cnt >= 8'd127) det_state <= ST_IDLE;
              else cool_cnt <= cool_cnt + 8'd1;
            end
          end

          default: det_state <= ST_IDLE;
        endcase
      end
    end
  end

endmodule
