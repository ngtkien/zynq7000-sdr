`timescale 1ns/1ps
// CDC-safe AXI4-Lite CSR slave for user_slot_ofdm_phy (base 0x43C0_0000, 4 KiB).
// Version 4.2 (0x00040202): preserves 100% of dfe_rf v2.1 (0x00020101) and
// ofdm_phy v3.2..v4.1 (0x50..0x84, 0x800..0xFFC), adds OFDM_CTRL[11] sfo_track_en
// and read-only 0x88 OFDM_SFO_STATUS ({total_slips, last_net_slips, last_omega_q26}).
// AXI read/write handshakes always complete on s_axi_aclk and never stall when
// AD9361 l_clk is stopped at 0 Hz.
module ofdm_phy_csr #(
  parameter [31:0] MAGIC_ID          = 32'h44464531, // "DFE1"
  parameter [31:0] VERSION           = 32'h00040202, // v4.2, profile 0x02 (ofdm_phy)
  parameter [0:0]  ENABLE_HW_TX      = 1'b0,
  parameter [0:0]  DEFAULT_256QAM_EN = 1'b0
) (
  // AXI4-Lite slave interface (100 MHz CPU clock domain)
  input  wire        s_axi_aclk,
  input  wire        s_axi_aresetn,
  input  wire [11:0] s_axi_awaddr,
  input  wire        s_axi_awvalid,
  output reg         s_axi_awready,
  input  wire [31:0] s_axi_wdata,
  input  wire [3:0]  s_axi_wstrb,
  input  wire        s_axi_wvalid,
  output reg         s_axi_wready,
  output reg  [1:0]  s_axi_bresp,
  output reg         s_axi_bvalid,
  input  wire        s_axi_bready,
  input  wire [11:0] s_axi_araddr,
  input  wire        s_axi_arvalid,
  output reg         s_axi_arready,
  output reg  [31:0] s_axi_rdata,
  output reg  [1:0]  s_axi_rresp,
  output reg         s_axi_rvalid,
  input  wire        s_axi_rready,

  // AD9361 datapath clock domain (l_clk, up to 250 MHz)
  input  wire        l_clk,
  input  wire        l_rst,

  // Synchronized configuration outputs in l_clk domain (dfe_rf v2.0).
  // DONT_TOUCH keeps lclk_*_reg out of downstream DSP48 AREG/BREG packing so
  // user_slot_cdc.xdc matches 100% of cfg_hold -> lclk_* CDC endpoints inside u_csr.
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_rx_bypass,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_bypass,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_rx_dc_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_clip_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [3:0]  lclk_rx_dc_shift,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_rx_iq_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_cfr_mode,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_gate_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_burst_mute,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [15:0] lclk_tx_clip_thresh,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [11:0] lclk_rx_clip_thresh,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx_iq_gain_i,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx_iq_gain_q,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx_iq_phase_c,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [15:0] lclk_tx_ramp_step,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_stat_clear_pulse,

  // Synchronized OFDM PHY configuration outputs in l_clk domain
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_mon_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_gate_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_cfo_comp_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_out_fft_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_tag_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_he_detect_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [1:0]  lclk_fft_size_sel,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_ofdm_dec_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [1:0]  lclk_ofdm_strm_mode,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [7:0]  lclk_sc_thresh_num,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [7:0]  lclk_min_plateau,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [15:0] lclk_pwr_floor,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [15:0] lclk_frame_samples,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [9:0]  lclk_pre_ltf_samples,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_tx_phy_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [11:0] lclk_tx_inter_gap,

  // Live telemetry inputs in l_clk domain (dfe_rf v2.0)
  input  wire [15:0] lclk_rx_peak_i,
  input  wire [15:0] lclk_rx_peak_q,
  input  wire [31:0] lclk_rx_clip_cnt,
  input  wire [15:0] lclk_tx_peak_i,
  input  wire [15:0] lclk_tx_peak_q,
  input  wire [31:0] lclk_tx_clip_cnt,
  input  wire signed [11:0] lclk_rx_dc_i,
  input  wire signed [11:0] lclk_rx_dc_q,
  input  wire [31:0] lclk_rx_sample_cnt,
  input  wire [31:0] lclk_tx_sample_cnt,
  input  wire [31:0] lclk_rx_pwr_avg,
  input  wire [31:0] lclk_tx_pwr_avg,

  // Live OFDM PHY telemetry inputs in l_clk domain
  input  wire        lclk_stf_active,
  input  wire        lclk_lts_locked,
  input  wire        lclk_gate_busy,
  input  wire        lclk_last_he_rlsig_flag,
  input  wire        lclk_pre_ltf_ovf,
  input  wire [15:0] lclk_last_lts_score,
  input  wire [31:0] lclk_ofdm_stf_cnt,
  input  wire [31:0] lclk_ofdm_lts_cnt,
  input  wire [31:0] lclk_ofdm_he_cnt,
  input  wire signed [19:0] lclk_last_cfo_bam20,
  input  wire [31:0] lclk_ofdm_out_smp_cnt,

  // Synchronized two-domain async FIFO resets
  output reg         axi_fifo_rst,
  output reg         lclk_fifo_rst,

  // Phase C2/C3 RX decoder control & telemetry in s_axi_aclk domain
  output wire        axi_dec_en,
  output wire        axi_out_fft_en,
  output wire [1:0]  axi_strm_mode,
  output wire        axi_sfo_track_en,
  output wire        axi_256qam_en,
  output reg         axi_dec_clear_pulse,
  output reg         axi_pkt_pop_pulse,
  input  wire [31:0] axi_lsig_cnt,
  input  wire [31:0] axi_fcs_ok_cnt,
  input  wire [31:0] axi_fcs_bad_cnt,
  input  wire [31:0] axi_last_sig,
  input  wire [31:0] axi_pkt_fifo_status,
  input  wire [31:0] axi_sfo_status,
  output reg  [8:0]  axi_pkt_rd_word_addr,
  input  wire [31:0] axi_pkt_rd_word_data,

  // Phase D1 HW OFDM TX control & asymmetric 0x800 write port (s_axi_aclk domain)
  output reg         axi_tx_start_pulse,
  output wire [3:0]  axi_tx_rate_code,
  output wire [6:0]  axi_tx_scram_seed,
  output wire [11:0] axi_tx_gain_q10,
  output wire [11:0] axi_tx_psdu_len,
  output reg  [3:0]  axi_tx_bram_we,
  output reg  [8:0]  axi_tx_bram_addr,
  output reg  [31:0] axi_tx_bram_wdata,
  input  wire [31:0] axi_tx_status
);

  localparam [31:0] CTRL_DEFAULT           = 32'h00000083; // RX_BYPASS=1, TX_BYPASS=1, DC_SHIFT=8
  localparam [31:0] TX_CLIP_DEFAULT        = 32'h00007FF0;
  localparam [31:0] RX_CLIP_DEFAULT        = 32'h000007E0; // 2016 out of 2048
  localparam [31:0] IQ_GAIN_PHS_DEFAULT    = 32'h00004000; // phase_c=0, gain_i=1.0 (+16384)
  localparam [31:0] IQ_GAIN_Q_DEFAULT      = 32'h00004000; // gain_q=1.0 (+16384)
  localparam [31:0] TX_RAMP_STEP_DEFAULT   = 32'h00000100; // 256 -> 64-sample ramp

  localparam [31:0] OFDM_CTRL_DEFAULT      = DEFAULT_256QAM_EN ? 32'h00001901 : 32'h00000901;
  localparam [31:0] OFDM_THRESH_DEFAULT    = 32'h0040100B; // pwr_floor=64, min_plateau=16, sc_thresh_num=11
  localparam [31:0] OFDM_FRAME_CFG_DEFAULT = 32'h00A00320; // pre_ltf_samples=160, frame_samples=800
  localparam [31:0] TX_CTRL_DEFAULT        = ENABLE_HW_TX ? 32'h04005D24 : 32'h00000000;
  localparam [31:0] TX_LEN_DEFAULT         = ENABLE_HW_TX ? 32'h02000040 : 32'h00000000;

  // -------------------------------------------------------------------------
  // s_axi_aclk domain registers
  // -------------------------------------------------------------------------
  reg [31:0] reg_scratch;
  reg [31:0] reg_ctrl;
  reg [31:0] reg_tx_clip_thresh;
  reg [31:0] reg_rx_clip_thresh;
  reg [31:0] reg_rx_iq_gain_phs;
  reg [31:0] reg_rx_iq_gain_q;
  reg [31:0] reg_tx_ramp_step;
  reg [31:0] reg_ofdm_ctrl;
  reg [31:0] reg_ofdm_thresh;
  reg [31:0] reg_ofdm_frame_cfg;
  reg [31:0] reg_ofdm_tx_ctrl;
  reg [31:0] reg_ofdm_tx_len;

  // Quasi-static config holding registers for closed-loop CDC into l_clk
  reg        cfg_hold_rx_bypass;
  reg        cfg_hold_tx_bypass;
  reg        cfg_hold_rx_dc_en;
  reg        cfg_hold_tx_clip_en;
  reg [3:0]  cfg_hold_rx_dc_shift;
  reg        cfg_hold_rx_iq_en;
  reg        cfg_hold_tx_cfr_mode;
  reg        cfg_hold_tx_gate_en;
  reg        cfg_hold_tx_burst_mute;
  reg [15:0] cfg_hold_tx_clip_thresh;
  reg [11:0] cfg_hold_rx_clip_thresh;
  reg [15:0] cfg_hold_rx_iq_gain_i;
  reg [15:0] cfg_hold_rx_iq_gain_q;
  reg [15:0] cfg_hold_rx_iq_phase_c;
  reg [15:0] cfg_hold_tx_ramp_step;

  reg        cfg_hold_ofdm_mon_en;
  reg        cfg_hold_ofdm_gate_en;
  reg        cfg_hold_ofdm_cfo_comp_en;
  reg        cfg_hold_ofdm_out_fft_en;
  reg        cfg_hold_ofdm_tag_en;
  reg        cfg_hold_ofdm_he_detect_en;
  reg [1:0]  cfg_hold_fft_size_sel;
  reg        cfg_hold_ofdm_dec_en;
  reg [1:0]  cfg_hold_ofdm_strm_mode;
  reg [7:0]  cfg_hold_sc_thresh_num;
  reg [7:0]  cfg_hold_min_plateau;
  reg [15:0] cfg_hold_pwr_floor;
  reg [15:0] cfg_hold_frame_samples;
  reg [9:0]  cfg_hold_pre_ltf_samples;
  reg        cfg_hold_tx_phy_en;
  reg [11:0] cfg_hold_tx_inter_gap;

  reg        cfg_dirty_reg;
  reg        cfg_req_tog_reg;
  reg        cfg_ack_tog_reg;
  (* ASYNC_REG = "TRUE" *) reg cfg_ack_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg cfg_ack_sync2_reg;

  reg        clr_dirty_reg;
  reg        clr_req_tog_reg;
  reg        clr_ack_tog_reg;
  (* ASYNC_REG = "TRUE" *) reg clr_ack_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg clr_ack_sync2_reg;

  wire cfg_busy_w = (cfg_req_tog_reg != cfg_ack_sync2_reg) | cfg_dirty_reg;

  // Ping-pong telemetry snapshot handshake (l_clk -> s_axi_aclk)
  reg        snap_req_tog_reg;
  reg        snap_ack_tog_reg;
  (* ASYNC_REG = "TRUE" *) reg snap_ack_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg snap_ack_sync2_reg;
  reg        axi_lclk_alive;
  reg [8:0]  lclk_wd_cnt;
  reg        axi_snap_tog_vis;

  // Two-domain reset handshake registers (keeps async FIFOs and lclk_* coherent across l_rst)
  reg [1:0]  axi_rst_state;
  reg        axi_rst_req_reg;
  reg        axi_lrst_ack_reg;
  (* ASYNC_REG = "TRUE" *) reg axi_lclk_ack_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg axi_lclk_ack_sync2_reg;
  (* ASYNC_REG = "TRUE" *) reg axi_lrst_req_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg axi_lrst_req_sync2_reg;
  reg        axi_lrst_resync_pending;

  (* ASYNC_REG = "TRUE" *) reg lclk_axi_rst_sync1_reg = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg lclk_axi_rst_sync2_reg = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg lclk_lrst_ack_sync1_reg = 1'b0;
  (* ASYNC_REG = "TRUE" *) reg lclk_lrst_ack_sync2_reg = 1'b0;
  reg        lclk_axi_ack_reg  = 1'b0;
  reg        lclk_lrst_req_reg = 1'b0;

  localparam [1:0] RST_IDLE             = 2'd0;
  localparam [1:0] RST_AXI_REQ          = 2'd1;
  localparam [1:0] RST_WAIT_LCLK_CLR    = 2'd2;
  localparam [1:0] RST_WAIT_LRST_DROP   = 2'd3;

  reg [31:0] axi_stat_rx_peak;
  reg [31:0] axi_stat_rx_clip_cnt;
  reg [31:0] axi_stat_tx_peak;
  reg [31:0] axi_stat_tx_clip_cnt;
  reg [31:0] axi_stat_rx_dc_est;
  reg [31:0] axi_stat_rx_sample_cnt;
  reg [31:0] axi_stat_tx_sample_cnt;
  reg [31:0] axi_stat_rx_pwr_avg;
  reg [31:0] axi_stat_tx_pwr_avg;

  reg [31:0] axi_stat_ofdm_status;
  reg [31:0] axi_stat_ofdm_stf_cnt;
  reg [31:0] axi_stat_ofdm_lts_cnt;
  reg [31:0] axi_stat_ofdm_he_cnt;
  reg [31:0] axi_stat_ofdm_last_cfo;
  reg [31:0] axi_stat_ofdm_out_smp_cnt;

  // AXI write FSM state
  reg        aw_en;
  reg [11:0] axi_awaddr_latched;
  reg        aw_seen;
  reg        w_seen;
  reg [31:0] wdata_latched;
  reg [3:0]  wstrb_latched;

  function [31:0] apply_wstrb;
    input [31:0] old_val;
    input [31:0] new_val;
    input [3:0]  strb;
    begin
      apply_wstrb[7:0]   = strb[0] ? new_val[7:0]   : old_val[7:0];
      apply_wstrb[15:8]  = strb[1] ? new_val[15:8]  : old_val[15:8];
      apply_wstrb[23:16] = strb[2] ? new_val[23:16] : old_val[23:16];
      apply_wstrb[31:24] = strb[3] ? new_val[31:24] : old_val[31:24];
    end
  endfunction

  reg        pop_bvalid_wait;
  reg        bram_rd_wait;

  wire is_pop_wr_w = (axi_awaddr_latched[11:8] == 4'h0) &&
                     (axi_awaddr_latched[7:2] == 6'h21) &&
                     wstrb_latched[0] && wdata_latched[0];
  wire read_inflight_w = s_axi_arready || bram_rd_wait;
  wire axi_wr_fire = aw_seen && w_seen && ~s_axi_bvalid && ~pop_bvalid_wait &&
                     !(is_pop_wr_w && read_inflight_w);

  assign axi_dec_en       = reg_ofdm_ctrl[8];
  assign axi_out_fft_en   = reg_ofdm_ctrl[3];
  assign axi_strm_mode    = reg_ofdm_ctrl[10:9];
  assign axi_sfo_track_en = reg_ofdm_ctrl[11];
  assign axi_256qam_en    = reg_ofdm_ctrl[12];
  assign axi_tx_rate_code  = reg_ofdm_tx_ctrl[5:2];
  assign axi_tx_scram_seed = reg_ofdm_tx_ctrl[14:8];
  assign axi_tx_gain_q10   = reg_ofdm_tx_ctrl[27:16];
  assign axi_tx_psdu_len   = reg_ofdm_tx_len[11:0];

  // Write channel + closed-loop config/clear CDC launcher + two-domain reset handshake
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_awready             <= 1'b0;
      s_axi_wready              <= 1'b0;
      s_axi_bvalid              <= 1'b0;
      s_axi_bresp               <= 2'b00;
      aw_en                     <= 1'b1;
      aw_seen                   <= 1'b0;
      w_seen                    <= 1'b0;
      axi_awaddr_latched        <= 12'd0;
      wdata_latched             <= 32'd0;
      wstrb_latched             <= 4'd0;
      pop_bvalid_wait           <= 1'b0;

      axi_rst_state             <= RST_AXI_REQ;
      axi_rst_req_reg           <= 1'b1;
      axi_lrst_ack_reg          <= 1'b0;
      axi_lclk_ack_sync1_reg    <= 1'b0;
      axi_lclk_ack_sync2_reg    <= 1'b0;
      axi_lrst_req_sync1_reg    <= 1'b0;
      axi_lrst_req_sync2_reg    <= 1'b0;
      axi_lrst_resync_pending   <= 1'b0;
      axi_fifo_rst              <= 1'b1;

      reg_scratch               <= 32'd0;
      reg_ctrl                  <= CTRL_DEFAULT;
      reg_tx_clip_thresh        <= TX_CLIP_DEFAULT;
      reg_rx_clip_thresh        <= RX_CLIP_DEFAULT;
      reg_rx_iq_gain_phs        <= IQ_GAIN_PHS_DEFAULT;
      reg_rx_iq_gain_q          <= IQ_GAIN_Q_DEFAULT;
      reg_tx_ramp_step          <= TX_RAMP_STEP_DEFAULT;
      reg_ofdm_ctrl             <= OFDM_CTRL_DEFAULT;
      reg_ofdm_thresh           <= OFDM_THRESH_DEFAULT;
      reg_ofdm_frame_cfg        <= OFDM_FRAME_CFG_DEFAULT;
      reg_ofdm_tx_ctrl          <= TX_CTRL_DEFAULT;
      reg_ofdm_tx_len           <= TX_LEN_DEFAULT;

      cfg_hold_rx_bypass        <= CTRL_DEFAULT[0];
      cfg_hold_tx_bypass        <= CTRL_DEFAULT[1];
      cfg_hold_rx_dc_en         <= CTRL_DEFAULT[2];
      cfg_hold_tx_clip_en       <= CTRL_DEFAULT[3];
      cfg_hold_rx_dc_shift      <= CTRL_DEFAULT[7:4];
      cfg_hold_rx_iq_en         <= CTRL_DEFAULT[8];
      cfg_hold_tx_cfr_mode      <= CTRL_DEFAULT[9];
      cfg_hold_tx_gate_en       <= CTRL_DEFAULT[10];
      cfg_hold_tx_burst_mute    <= CTRL_DEFAULT[11];
      cfg_hold_tx_clip_thresh   <= TX_CLIP_DEFAULT[15:0];
      cfg_hold_rx_clip_thresh   <= RX_CLIP_DEFAULT[11:0];
      cfg_hold_rx_iq_gain_i     <= IQ_GAIN_PHS_DEFAULT[15:0];
      cfg_hold_rx_iq_phase_c    <= IQ_GAIN_PHS_DEFAULT[31:16];
      cfg_hold_rx_iq_gain_q     <= IQ_GAIN_Q_DEFAULT[15:0];
      cfg_hold_tx_ramp_step     <= TX_RAMP_STEP_DEFAULT[15:0];

      cfg_hold_ofdm_mon_en      <= OFDM_CTRL_DEFAULT[0];
      cfg_hold_ofdm_gate_en     <= OFDM_CTRL_DEFAULT[1];
      cfg_hold_ofdm_cfo_comp_en <= OFDM_CTRL_DEFAULT[2];
      cfg_hold_ofdm_out_fft_en  <= OFDM_CTRL_DEFAULT[3];
      cfg_hold_ofdm_tag_en      <= OFDM_CTRL_DEFAULT[4];
      cfg_hold_ofdm_he_detect_en <= OFDM_CTRL_DEFAULT[5];
      cfg_hold_fft_size_sel     <= OFDM_CTRL_DEFAULT[7:6];
      cfg_hold_ofdm_dec_en      <= OFDM_CTRL_DEFAULT[8];
      cfg_hold_ofdm_strm_mode   <= OFDM_CTRL_DEFAULT[10:9];
      cfg_hold_sc_thresh_num    <= OFDM_THRESH_DEFAULT[7:0];
      cfg_hold_min_plateau      <= OFDM_THRESH_DEFAULT[15:8];
      cfg_hold_pwr_floor        <= OFDM_THRESH_DEFAULT[31:16];
      cfg_hold_frame_samples    <= OFDM_FRAME_CFG_DEFAULT[15:0];
      cfg_hold_pre_ltf_samples  <= OFDM_FRAME_CFG_DEFAULT[25:16];
      cfg_hold_tx_phy_en        <= TX_CTRL_DEFAULT[0];
      cfg_hold_tx_inter_gap     <= TX_LEN_DEFAULT[27:16];

      cfg_dirty_reg             <= 1'b0;
      cfg_req_tog_reg           <= 1'b0;
      cfg_ack_sync1_reg         <= 1'b0;
      cfg_ack_sync2_reg         <= 1'b0;

      clr_dirty_reg             <= 1'b0;
      clr_req_tog_reg           <= 1'b0;
      clr_ack_sync1_reg         <= 1'b0;
      clr_ack_sync2_reg         <= 1'b0;
      axi_dec_clear_pulse       <= 1'b0;
      axi_pkt_pop_pulse         <= 1'b0;
      axi_tx_start_pulse        <= 1'b0;
      axi_tx_bram_we            <= 4'd0;
      axi_tx_bram_addr          <= 9'd0;
      axi_tx_bram_wdata         <= 32'd0;
    end else begin
      axi_dec_clear_pulse       <= 1'b0;
      axi_pkt_pop_pulse         <= 1'b0;
      axi_tx_start_pulse        <= 1'b0;
      axi_tx_bram_we            <= 4'd0;

      // Closed-loop ack synchronizers from l_clk
      cfg_ack_sync1_reg      <= cfg_ack_tog_reg;
      cfg_ack_sync2_reg      <= cfg_ack_sync1_reg;
      clr_ack_sync1_reg      <= clr_ack_tog_reg;
      clr_ack_sync2_reg      <= clr_ack_sync1_reg;
      axi_lclk_ack_sync1_reg <= lclk_axi_ack_reg;
      axi_lclk_ack_sync2_reg <= axi_lclk_ack_sync1_reg;
      axi_lrst_req_sync1_reg <= lclk_lrst_req_reg;
      axi_lrst_req_sync2_reg <= axi_lrst_req_sync1_reg;

      axi_lrst_resync_pending <= 1'b0;
      case (axi_rst_state)
        RST_IDLE: begin
          axi_rst_req_reg  <= 1'b0;
          axi_lrst_ack_reg <= 1'b0;
          if (axi_lrst_req_sync2_reg) begin
            axi_fifo_rst     <= 1'b1;
            axi_lrst_ack_reg <= 1'b1;
            axi_rst_state    <= RST_WAIT_LRST_DROP;
          end else begin
            axi_fifo_rst <= 1'b0;
          end
        end
        RST_AXI_REQ: begin
          axi_fifo_rst     <= 1'b1;
          axi_rst_req_reg  <= 1'b1;
          axi_lrst_ack_reg <= 1'b0;
          if (axi_lclk_ack_sync2_reg) begin
            axi_rst_req_reg <= 1'b0;
            axi_rst_state   <= RST_WAIT_LCLK_CLR;
          end
        end
        RST_WAIT_LCLK_CLR: begin
          axi_fifo_rst <= 1'b1;
          if (!axi_lclk_ack_sync2_reg) begin
            axi_rst_state <= RST_IDLE;
          end
        end
        RST_WAIT_LRST_DROP: begin
          axi_fifo_rst <= 1'b1;
          if (!axi_lrst_req_sync2_reg) begin
            axi_lrst_ack_reg        <= 1'b0;
            axi_fifo_rst            <= 1'b0;
            axi_lrst_resync_pending <= 1'b1;
            axi_rst_state           <= RST_IDLE;
          end
        end
        default: axi_rst_state <= RST_IDLE;
      endcase

      if (~s_axi_awready && s_axi_awvalid && ~aw_seen && ~s_axi_bvalid && ~pop_bvalid_wait && aw_en) begin
        s_axi_awready      <= 1'b1;
        axi_awaddr_latched <= s_axi_awaddr;
      end else begin
        s_axi_awready      <= 1'b0;
      end

      if (~s_axi_wready && s_axi_wvalid && ~w_seen && ~s_axi_bvalid && ~pop_bvalid_wait && aw_en) begin
        s_axi_wready  <= 1'b1;
        wdata_latched <= s_axi_wdata;
        wstrb_latched <= s_axi_wstrb;
      end else begin
        s_axi_wready  <= 1'b0;
      end

      if (s_axi_awready && s_axi_awvalid) aw_seen <= 1'b1;
      if (s_axi_wready && s_axi_wvalid)   w_seen  <= 1'b1;

      if (axi_wr_fire) begin
        aw_en        <= 1'b0;
        aw_seen      <= 1'b0;
        w_seen       <= 1'b0;
        if (is_pop_wr_w) begin
          pop_bvalid_wait <= 1'b1;
        end else begin
          s_axi_bvalid <= 1'b1;
          s_axi_bresp  <= 2'b00; // OKAY
        end

        if (axi_awaddr_latched[11:8] == 4'h0) begin
          case (axi_awaddr_latched[7:2])
            6'h02: begin // 0x08 SCRATCH
              reg_scratch <= apply_wstrb(reg_scratch, wdata_latched, wstrb_latched);
            end
            6'h03: begin // 0x0C CTRL
              reg_ctrl      <= apply_wstrb(reg_ctrl, wdata_latched, wstrb_latched) & 32'h00000FFF;
              cfg_dirty_reg <= 1'b1;
            end
            6'h04: begin // 0x10 TX_CLIP_THRESH
              reg_tx_clip_thresh <= apply_wstrb(reg_tx_clip_thresh, wdata_latched, wstrb_latched) & 32'h00007FFF;
              cfg_dirty_reg      <= 1'b1;
            end
            6'h05: begin // 0x14 RX_CLIP_THRESH
              reg_rx_clip_thresh <= apply_wstrb(reg_rx_clip_thresh, wdata_latched, wstrb_latched) & 32'h000007FF;
              cfg_dirty_reg      <= 1'b1;
            end
            6'h06: begin // 0x18 STAT_CTRL (W1T clear)
              if (wstrb_latched[0] && wdata_latched[0]) begin
                clr_dirty_reg       <= 1'b1;
                axi_dec_clear_pulse <= 1'b1;
              end
            end
            6'h11: begin // 0x44 RX_IQ_GAIN_PHS
              reg_rx_iq_gain_phs <= apply_wstrb(reg_rx_iq_gain_phs, wdata_latched, wstrb_latched);
              cfg_dirty_reg      <= 1'b1;
            end
            6'h12: begin // 0x48 RX_IQ_GAIN_Q
              reg_rx_iq_gain_q <= apply_wstrb(reg_rx_iq_gain_q, wdata_latched, wstrb_latched) & 32'h0000FFFF;
              cfg_dirty_reg    <= 1'b1;
            end
            6'h13: begin // 0x4C TX_RAMP_STEP
              reg_tx_ramp_step <= apply_wstrb(reg_tx_ramp_step, wdata_latched, wstrb_latched) & 32'h0000FFFF;
              cfg_dirty_reg    <= 1'b1;
            end
            6'h14: begin // 0x50 OFDM_CTRL
              reg_ofdm_ctrl <= apply_wstrb(reg_ofdm_ctrl, wdata_latched, wstrb_latched) & 32'h00001FFF;
              cfg_dirty_reg <= 1'b1;
            end
            6'h15: begin // 0x54 OFDM_THRESH
              reg_ofdm_thresh <= apply_wstrb(reg_ofdm_thresh, wdata_latched, wstrb_latched);
              cfg_dirty_reg   <= 1'b1;
            end
            6'h16: begin // 0x58 OFDM_FRAME_CFG
              reg_ofdm_frame_cfg <= apply_wstrb(reg_ofdm_frame_cfg, wdata_latched, wstrb_latched) & 32'h03FFFFFF;
              cfg_dirty_reg      <= 1'b1;
            end
            6'h21: begin // 0x84 OFDM_PKT_FIFO_STATUS (W1P bit0 pkt_pop_pulse)
              if (wstrb_latched[0] && wdata_latched[0]) begin
                axi_pkt_pop_pulse <= 1'b1;
              end
            end
            6'h24: begin // 0x90 OFDM_TX_CTRL (bit[1] tx_start W1P, reads 0)
              if (ENABLE_HW_TX) begin
                reg_ofdm_tx_ctrl <= apply_wstrb(reg_ofdm_tx_ctrl, wdata_latched, wstrb_latched) & 32'h0FFF7F3D;
                cfg_dirty_reg    <= 1'b1;
                if (wstrb_latched[0] && wdata_latched[1]) begin
                  axi_tx_start_pulse <= 1'b1;
                end
              end
            end
            6'h25: begin // 0x94 OFDM_TX_LEN
              if (ENABLE_HW_TX) begin
                reg_ofdm_tx_len <= apply_wstrb(reg_ofdm_tx_len, wdata_latched, wstrb_latched) & 32'h0FFF0FFF;
                cfg_dirty_reg   <= 1'b1;
              end
            end
            default: begin
              // Ignore writes to RO or unmapped offsets cleanly
            end
          endcase
        end else if (ENABLE_HW_TX && axi_awaddr_latched[11]) begin
          // 0x800..0xFFC: Asymmetric TX PSDU Mailbox BRAM write port
          axi_tx_bram_we    <= wstrb_latched;
          axi_tx_bram_addr  <= axi_awaddr_latched[10:2];
          axi_tx_bram_wdata <= wdata_latched;
        end
      end else begin
        if (pop_bvalid_wait) begin
          pop_bvalid_wait <= 1'b0;
          s_axi_bvalid    <= 1'b1;
          s_axi_bresp     <= 2'b00; // OKAY
        end else if (s_axi_bvalid && s_axi_bready) begin
          s_axi_bvalid <= 1'b0;
          aw_en        <= 1'b1;
        end

        if (axi_lrst_resync_pending) begin
          cfg_dirty_reg <= 1'b1;
        end

        // Launch config update when previous handshake is acknowledged and dirty
        if ((cfg_dirty_reg || axi_lrst_resync_pending) && (cfg_req_tog_reg == cfg_ack_sync2_reg)) begin
          cfg_hold_rx_bypass         <= reg_ctrl[0];
          cfg_hold_tx_bypass         <= reg_ctrl[1];
          cfg_hold_rx_dc_en          <= reg_ctrl[2];
          cfg_hold_tx_clip_en        <= reg_ctrl[3];
          cfg_hold_rx_dc_shift       <= reg_ctrl[7:4];
          cfg_hold_rx_iq_en          <= reg_ctrl[8];
          cfg_hold_tx_cfr_mode       <= reg_ctrl[9];
          cfg_hold_tx_gate_en        <= reg_ctrl[10];
          cfg_hold_tx_burst_mute     <= reg_ctrl[11];
          cfg_hold_tx_clip_thresh    <= reg_tx_clip_thresh[15:0];
          cfg_hold_rx_clip_thresh    <= reg_rx_clip_thresh[11:0];
          cfg_hold_rx_iq_gain_i      <= reg_rx_iq_gain_phs[15:0];
          cfg_hold_rx_iq_phase_c     <= reg_rx_iq_gain_phs[31:16];
          cfg_hold_rx_iq_gain_q      <= reg_rx_iq_gain_q[15:0];
          cfg_hold_tx_ramp_step      <= reg_tx_ramp_step[15:0];

          cfg_hold_ofdm_mon_en       <= reg_ofdm_ctrl[0];
          cfg_hold_ofdm_gate_en      <= reg_ofdm_ctrl[1];
          cfg_hold_ofdm_cfo_comp_en  <= reg_ofdm_ctrl[2];
          cfg_hold_ofdm_out_fft_en   <= reg_ofdm_ctrl[3];
          cfg_hold_ofdm_tag_en       <= reg_ofdm_ctrl[4];
          cfg_hold_ofdm_he_detect_en <= reg_ofdm_ctrl[5];
          cfg_hold_fft_size_sel      <= reg_ofdm_ctrl[7:6];
          cfg_hold_ofdm_dec_en       <= reg_ofdm_ctrl[8];
          cfg_hold_ofdm_strm_mode    <= reg_ofdm_ctrl[10:9];
          cfg_hold_sc_thresh_num     <= reg_ofdm_thresh[7:0];
          cfg_hold_min_plateau       <= reg_ofdm_thresh[15:8];
          cfg_hold_pwr_floor         <= reg_ofdm_thresh[31:16];
          cfg_hold_frame_samples     <= reg_ofdm_frame_cfg[15:0];
          cfg_hold_pre_ltf_samples   <= reg_ofdm_frame_cfg[25:16];
          cfg_hold_tx_phy_en         <= reg_ofdm_tx_ctrl[0];
          cfg_hold_tx_inter_gap      <= reg_ofdm_tx_len[27:16];

          cfg_dirty_reg              <= 1'b0;
          cfg_req_tog_reg            <= ~cfg_req_tog_reg;
        end

        // Launch clear pulse when previous clear is acknowledged
        if (clr_dirty_reg && (clr_req_tog_reg == clr_ack_sync2_reg)) begin
          clr_dirty_reg   <= 1'b0;
          clr_req_tog_reg <= ~clr_req_tog_reg;
        end
      end
    end
  end

  // Read channel handling (0x00..0xFF CSRs + 0x800..0xFFC 1-cycle packet BRAM)
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_arready        <= 1'b0;
      s_axi_rvalid         <= 1'b0;
      s_axi_rresp          <= 2'b00;
      s_axi_rdata          <= 32'd0;
      axi_pkt_rd_word_addr <= 9'd0;
      bram_rd_wait         <= 1'b0;
    end else begin
      if (~s_axi_arready && s_axi_arvalid && ~s_axi_rvalid && ~bram_rd_wait &&
          ~axi_pkt_pop_pulse && ~pop_bvalid_wait && !(axi_wr_fire && is_pop_wr_w)) begin
        s_axi_arready        <= 1'b1;
        axi_pkt_rd_word_addr <= s_axi_araddr[10:2];
      end else begin
        s_axi_arready <= 1'b0;
      end

      if (bram_rd_wait) begin
        bram_rd_wait <= 1'b0;
        s_axi_rvalid <= 1'b1;
        s_axi_rresp  <= 2'b00;
        s_axi_rdata  <= axi_pkt_rd_word_data;
      end else if (s_axi_arready && s_axi_arvalid && ~s_axi_rvalid) begin
        if (s_axi_araddr[11]) begin
          bram_rd_wait <= 1'b1;
        end else begin
          s_axi_rvalid <= 1'b1;
          s_axi_rresp  <= 2'b00;
          if (s_axi_araddr[10:8] != 3'd0) begin
            s_axi_rdata <= 32'd0;
          end else begin
            case (s_axi_araddr[7:2])
              6'h00:   s_axi_rdata <= MAGIC_ID;
              6'h01:   s_axi_rdata <= VERSION;
              6'h02:   s_axi_rdata <= reg_scratch;
              6'h03:   s_axi_rdata <= reg_ctrl;
              6'h04:   s_axi_rdata <= reg_tx_clip_thresh;
              6'h05:   s_axi_rdata <= reg_rx_clip_thresh;
              6'h07:   s_axi_rdata <= {21'd0, reg_ctrl[11:8], cfg_busy_w, axi_snap_tog_vis, reg_ctrl[3:0], axi_lclk_alive};
              6'h08:   s_axi_rdata <= axi_stat_rx_peak;
              6'h09:   s_axi_rdata <= axi_stat_rx_clip_cnt;
              6'h0A:   s_axi_rdata <= axi_stat_tx_peak;
              6'h0B:   s_axi_rdata <= axi_stat_tx_clip_cnt;
              6'h0C:   s_axi_rdata <= axi_stat_rx_dc_est;
              6'h0D:   s_axi_rdata <= axi_stat_rx_sample_cnt;
              6'h0E:   s_axi_rdata <= axi_stat_tx_sample_cnt;
              6'h0F:   s_axi_rdata <= axi_stat_rx_pwr_avg;
              6'h10:   s_axi_rdata <= axi_stat_tx_pwr_avg;
              6'h11:   s_axi_rdata <= reg_rx_iq_gain_phs;
              6'h12:   s_axi_rdata <= reg_rx_iq_gain_q;
              6'h13:   s_axi_rdata <= reg_tx_ramp_step;
              6'h14:   s_axi_rdata <= reg_ofdm_ctrl;
              6'h15:   s_axi_rdata <= reg_ofdm_thresh;
              6'h16:   s_axi_rdata <= reg_ofdm_frame_cfg;
              6'h17:   s_axi_rdata <= axi_stat_ofdm_status;
              6'h18:   s_axi_rdata <= axi_stat_ofdm_stf_cnt;
              6'h19:   s_axi_rdata <= axi_stat_ofdm_lts_cnt;
              6'h1A:   s_axi_rdata <= axi_stat_ofdm_he_cnt;
              6'h1B:   s_axi_rdata <= axi_stat_ofdm_last_cfo;
              6'h1C:   s_axi_rdata <= axi_stat_ofdm_out_smp_cnt;
              6'h1D:   s_axi_rdata <= axi_lsig_cnt;
              6'h1E:   s_axi_rdata <= axi_fcs_ok_cnt;
              6'h1F:   s_axi_rdata <= axi_fcs_bad_cnt;
              6'h20:   s_axi_rdata <= axi_last_sig;
              6'h21:   s_axi_rdata <= axi_pkt_fifo_status;
              6'h22:   s_axi_rdata <= axi_sfo_status;
              6'h24:   s_axi_rdata <= ENABLE_HW_TX ? reg_ofdm_tx_ctrl : 32'd0;
              6'h25:   s_axi_rdata <= ENABLE_HW_TX ? reg_ofdm_tx_len  : 32'd0;
              6'h26:   s_axi_rdata <= ENABLE_HW_TX ? axi_tx_status    : 32'd0;
              default: s_axi_rdata <= 32'd0;
            endcase
          end
        end
      end else if (s_axi_rvalid && s_axi_rready) begin
        s_axi_rvalid <= 1'b0;
      end
    end
  end

  // -------------------------------------------------------------------------
  // Closed-loop CDC: s_axi_aclk -> l_clk (config & clear)
  // -------------------------------------------------------------------------
  (* ASYNC_REG = "TRUE" *) reg cfg_req_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg cfg_req_sync2_reg;

  (* ASYNC_REG = "TRUE" *) reg clr_tog_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg clr_tog_sync2_reg;

  // Closed-loop CDC: l_clk -> s_axi_aclk (telemetry snapshot)
  (* ASYNC_REG = "TRUE" *) reg snap_req_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg snap_req_sync2_reg;

  reg [31:0] snap_rx_peak_reg;
  reg [31:0] snap_rx_clip_cnt_reg;
  reg [31:0] snap_tx_peak_reg;
  reg [31:0] snap_tx_clip_cnt_reg;
  reg [31:0] snap_rx_dc_est_reg;
  reg [31:0] snap_rx_sample_cnt_reg;
  reg [31:0] snap_tx_sample_cnt_reg;
  reg [31:0] snap_rx_pwr_avg_reg;
  reg [31:0] snap_tx_pwr_avg_reg;

  reg [31:0] snap_ofdm_status_reg;
  reg [31:0] snap_ofdm_stf_cnt_reg;
  reg [31:0] snap_ofdm_lts_cnt_reg;
  reg [31:0] snap_ofdm_he_cnt_reg;
  reg [31:0] snap_ofdm_last_cfo_reg;
  reg [31:0] snap_ofdm_out_smp_cnt_reg;

  always @(posedge l_clk) begin
    lclk_axi_rst_sync1_reg  <= axi_rst_req_reg;
    lclk_axi_rst_sync2_reg  <= lclk_axi_rst_sync1_reg;
    lclk_lrst_ack_sync1_reg <= axi_lrst_ack_reg;
    lclk_lrst_ack_sync2_reg <= lclk_lrst_ack_sync1_reg;

    if (l_rst) begin
      lclk_axi_ack_reg          <= 1'b0;
      lclk_lrst_req_reg         <= 1'b1;
      lclk_fifo_rst             <= 1'b1;

      cfg_req_sync1_reg         <= 1'b0;
      cfg_req_sync2_reg         <= 1'b0;
      cfg_ack_tog_reg           <= 1'b0;

      lclk_rx_bypass            <= CTRL_DEFAULT[0];
      lclk_tx_bypass            <= CTRL_DEFAULT[1];
      lclk_rx_dc_en             <= CTRL_DEFAULT[2];
      lclk_tx_clip_en           <= CTRL_DEFAULT[3];
      lclk_rx_dc_shift          <= CTRL_DEFAULT[7:4];
      lclk_rx_iq_en             <= CTRL_DEFAULT[8];
      lclk_tx_cfr_mode          <= CTRL_DEFAULT[9];
      lclk_tx_gate_en           <= CTRL_DEFAULT[10];
      lclk_tx_burst_mute        <= CTRL_DEFAULT[11];
      lclk_tx_clip_thresh       <= TX_CLIP_DEFAULT[15:0];
      lclk_rx_clip_thresh       <= RX_CLIP_DEFAULT[11:0];
      lclk_rx_iq_gain_i         <= IQ_GAIN_PHS_DEFAULT[15:0];
      lclk_rx_iq_phase_c        <= IQ_GAIN_PHS_DEFAULT[31:16];
      lclk_rx_iq_gain_q         <= IQ_GAIN_Q_DEFAULT[15:0];
      lclk_tx_ramp_step         <= TX_RAMP_STEP_DEFAULT[15:0];

      lclk_ofdm_mon_en          <= OFDM_CTRL_DEFAULT[0];
      lclk_ofdm_gate_en         <= OFDM_CTRL_DEFAULT[1];
      lclk_ofdm_cfo_comp_en     <= OFDM_CTRL_DEFAULT[2];
      lclk_ofdm_out_fft_en      <= OFDM_CTRL_DEFAULT[3];
      lclk_ofdm_tag_en          <= OFDM_CTRL_DEFAULT[4];
      lclk_ofdm_he_detect_en    <= OFDM_CTRL_DEFAULT[5];
      lclk_fft_size_sel         <= OFDM_CTRL_DEFAULT[7:6];
      lclk_ofdm_dec_en          <= OFDM_CTRL_DEFAULT[8];
      lclk_ofdm_strm_mode       <= OFDM_CTRL_DEFAULT[10:9];
      lclk_sc_thresh_num        <= OFDM_THRESH_DEFAULT[7:0];
      lclk_min_plateau          <= OFDM_THRESH_DEFAULT[15:8];
      lclk_pwr_floor            <= OFDM_THRESH_DEFAULT[31:16];
      lclk_frame_samples        <= OFDM_FRAME_CFG_DEFAULT[15:0];
      lclk_pre_ltf_samples      <= OFDM_FRAME_CFG_DEFAULT[25:16];
      lclk_tx_phy_en            <= TX_CTRL_DEFAULT[0];
      lclk_tx_inter_gap         <= TX_LEN_DEFAULT[27:16];

      clr_tog_sync1_reg         <= 1'b0;
      clr_tog_sync2_reg         <= 1'b0;
      clr_ack_tog_reg           <= 1'b0;
      lclk_stat_clear_pulse     <= 1'b0;

      snap_req_sync1_reg        <= 1'b0;
      snap_req_sync2_reg        <= 1'b0;
      snap_ack_tog_reg          <= 1'b0;
      snap_rx_peak_reg          <= 32'd0;
      snap_rx_clip_cnt_reg      <= 32'd0;
      snap_tx_peak_reg          <= 32'd0;
      snap_tx_clip_cnt_reg      <= 32'd0;
      snap_rx_dc_est_reg        <= 32'd0;
      snap_rx_sample_cnt_reg    <= 32'd0;
      snap_tx_sample_cnt_reg    <= 32'd0;
      snap_rx_pwr_avg_reg       <= 32'd0;
      snap_tx_pwr_avg_reg       <= 32'd0;
      snap_ofdm_status_reg      <= 32'd0;
      snap_ofdm_stf_cnt_reg     <= 32'd0;
      snap_ofdm_lts_cnt_reg     <= 32'd0;
      snap_ofdm_he_cnt_reg      <= 32'd0;
      snap_ofdm_last_cfo_reg    <= 32'd0;
      snap_ofdm_out_smp_cnt_reg <= 32'd0;
    end else begin
      lclk_axi_ack_reg <= lclk_axi_rst_sync2_reg;
      if (lclk_lrst_ack_sync2_reg) begin
        lclk_lrst_req_reg <= 1'b0;
      end
      lclk_fifo_rst <= lclk_axi_rst_sync2_reg | lclk_axi_ack_reg | lclk_lrst_req_reg | lclk_lrst_ack_sync2_reg;

      cfg_req_sync1_reg <= cfg_req_tog_reg;
      cfg_req_sync2_reg <= cfg_req_sync1_reg;

      if (cfg_req_sync2_reg != cfg_ack_tog_reg) begin
        lclk_rx_bypass         <= cfg_hold_rx_bypass;
        lclk_tx_bypass         <= cfg_hold_tx_bypass;
        lclk_rx_dc_en          <= cfg_hold_rx_dc_en;
        lclk_tx_clip_en        <= cfg_hold_tx_clip_en;
        lclk_rx_dc_shift       <= cfg_hold_rx_dc_shift;
        lclk_rx_iq_en          <= cfg_hold_rx_iq_en;
        lclk_tx_cfr_mode       <= cfg_hold_tx_cfr_mode;
        lclk_tx_gate_en        <= cfg_hold_tx_gate_en;
        lclk_tx_burst_mute     <= cfg_hold_tx_burst_mute;
        lclk_tx_clip_thresh    <= cfg_hold_tx_clip_thresh;
        lclk_rx_clip_thresh    <= cfg_hold_rx_clip_thresh;
        lclk_rx_iq_gain_i      <= cfg_hold_rx_iq_gain_i;
        lclk_rx_iq_phase_c     <= cfg_hold_rx_iq_phase_c;
        lclk_rx_iq_gain_q      <= cfg_hold_rx_iq_gain_q;
        lclk_tx_ramp_step      <= cfg_hold_tx_ramp_step;

        lclk_ofdm_mon_en       <= cfg_hold_ofdm_mon_en;
        lclk_ofdm_gate_en      <= cfg_hold_ofdm_gate_en;
        lclk_ofdm_cfo_comp_en  <= cfg_hold_ofdm_cfo_comp_en;
        lclk_ofdm_out_fft_en   <= cfg_hold_ofdm_out_fft_en;
        lclk_ofdm_tag_en       <= cfg_hold_ofdm_tag_en;
        lclk_ofdm_he_detect_en <= cfg_hold_ofdm_he_detect_en;
        lclk_fft_size_sel      <= cfg_hold_fft_size_sel;
        lclk_ofdm_dec_en       <= cfg_hold_ofdm_dec_en;
        lclk_ofdm_strm_mode    <= cfg_hold_ofdm_strm_mode;
        lclk_sc_thresh_num     <= cfg_hold_sc_thresh_num;
        lclk_min_plateau       <= cfg_hold_min_plateau;
        lclk_pwr_floor         <= cfg_hold_pwr_floor;
        lclk_frame_samples     <= cfg_hold_frame_samples;
        lclk_pre_ltf_samples   <= cfg_hold_pre_ltf_samples;
        lclk_tx_phy_en         <= cfg_hold_tx_phy_en;
        lclk_tx_inter_gap      <= cfg_hold_tx_inter_gap;

        cfg_ack_tog_reg        <= cfg_req_sync2_reg;
      end

      clr_tog_sync1_reg <= clr_req_tog_reg;
      clr_tog_sync2_reg <= clr_tog_sync1_reg;
      if (clr_tog_sync2_reg != clr_ack_tog_reg) begin
        lclk_stat_clear_pulse <= 1'b1;
        clr_ack_tog_reg       <= clr_tog_sync2_reg;
      end else begin
        lclk_stat_clear_pulse <= 1'b0;
      end

      snap_req_sync1_reg <= snap_req_tog_reg;
      snap_req_sync2_reg <= snap_req_sync1_reg;

      if (snap_req_sync2_reg != snap_ack_tog_reg) begin
        snap_rx_peak_reg          <= {lclk_rx_peak_q, lclk_rx_peak_i};
        snap_rx_clip_cnt_reg      <= lclk_rx_clip_cnt;
        snap_tx_peak_reg          <= {lclk_tx_peak_q, lclk_tx_peak_i};
        snap_tx_clip_cnt_reg      <= lclk_tx_clip_cnt;
        snap_rx_dc_est_reg        <= {{4{lclk_rx_dc_q[11]}}, lclk_rx_dc_q, {4{lclk_rx_dc_i[11]}}, lclk_rx_dc_i};
        snap_rx_sample_cnt_reg    <= lclk_rx_sample_cnt;
        snap_tx_sample_cnt_reg    <= lclk_tx_sample_cnt;
        snap_rx_pwr_avg_reg       <= lclk_rx_pwr_avg;
        snap_tx_pwr_avg_reg       <= lclk_tx_pwr_avg;

        snap_ofdm_status_reg      <= {11'd0, lclk_pre_ltf_ovf, lclk_last_lts_score, lclk_last_he_rlsig_flag,
                                      lclk_gate_busy, lclk_lts_locked, lclk_stf_active};
        snap_ofdm_stf_cnt_reg     <= lclk_ofdm_stf_cnt;
        snap_ofdm_lts_cnt_reg     <= lclk_ofdm_lts_cnt;
        snap_ofdm_he_cnt_reg      <= lclk_ofdm_he_cnt;
        snap_ofdm_last_cfo_reg    <= {{12{lclk_last_cfo_bam20[19]}}, lclk_last_cfo_bam20};
        snap_ofdm_out_smp_cnt_reg <= lclk_ofdm_out_smp_cnt;

        snap_ack_tog_reg          <= snap_req_sync2_reg;
      end
    end
  end

  // s_axi_aclk side of ping-pong telemetry capture
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      snap_req_tog_reg          <= 1'b1; // Start != 0 so first l_clk edge triggers snapshot
      snap_ack_sync1_reg        <= 1'b0;
      snap_ack_sync2_reg        <= 1'b0;
      axi_lclk_alive            <= 1'b0;
      lclk_wd_cnt               <= 9'd0;
      axi_snap_tog_vis          <= 1'b0;
      axi_stat_rx_peak          <= 32'd0;
      axi_stat_rx_clip_cnt      <= 32'd0;
      axi_stat_tx_peak          <= 32'd0;
      axi_stat_tx_clip_cnt      <= 32'd0;
      axi_stat_rx_dc_est        <= 32'd0;
      axi_stat_rx_sample_cnt    <= 32'd0;
      axi_stat_tx_sample_cnt    <= 32'd0;
      axi_stat_rx_pwr_avg       <= 32'd0;
      axi_stat_tx_pwr_avg       <= 32'd0;
      axi_stat_ofdm_status      <= 32'd0;
      axi_stat_ofdm_stf_cnt     <= 32'd0;
      axi_stat_ofdm_lts_cnt     <= 32'd0;
      axi_stat_ofdm_he_cnt      <= 32'd0;
      axi_stat_ofdm_last_cfo    <= 32'd0;
      axi_stat_ofdm_out_smp_cnt <= 32'd0;
    end else begin
      snap_ack_sync1_reg <= snap_ack_tog_reg;
      snap_ack_sync2_reg <= snap_ack_sync1_reg;

      if (snap_ack_sync2_reg == snap_req_tog_reg) begin
        axi_stat_rx_peak          <= snap_rx_peak_reg;
        axi_stat_rx_clip_cnt      <= snap_rx_clip_cnt_reg;
        axi_stat_tx_peak          <= snap_tx_peak_reg;
        axi_stat_tx_clip_cnt      <= snap_tx_clip_cnt_reg;
        axi_stat_rx_dc_est        <= snap_rx_dc_est_reg;
        axi_stat_rx_sample_cnt    <= snap_rx_sample_cnt_reg;
        axi_stat_tx_sample_cnt    <= snap_tx_sample_cnt_reg;
        axi_stat_rx_pwr_avg       <= snap_rx_pwr_avg_reg;
        axi_stat_tx_pwr_avg       <= snap_tx_pwr_avg_reg;
        axi_stat_ofdm_status      <= snap_ofdm_status_reg;
        axi_stat_ofdm_stf_cnt     <= snap_ofdm_stf_cnt_reg;
        axi_stat_ofdm_lts_cnt     <= snap_ofdm_lts_cnt_reg;
        axi_stat_ofdm_he_cnt      <= snap_ofdm_he_cnt_reg;
        axi_stat_ofdm_last_cfo    <= snap_ofdm_last_cfo_reg;
        axi_stat_ofdm_out_smp_cnt <= snap_ofdm_out_smp_cnt_reg;
        axi_lclk_alive            <= 1'b1;
        lclk_wd_cnt               <= 9'd0;
        axi_snap_tog_vis          <= ~axi_snap_tog_vis;
        snap_req_tog_reg          <= ~snap_req_tog_reg;
      end else if (lclk_wd_cnt == 9'd511) begin
        axi_lclk_alive <= 1'b0;
      end else begin
        lclk_wd_cnt <= lclk_wd_cnt + 9'd1;
      end
    end
  end

endmodule
