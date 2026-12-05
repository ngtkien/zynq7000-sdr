`timescale 1ns/1ps
// CDC-safe AXI4-Lite CSR slave for user_slot_ofdm_mimo (base 0x43C0_0000, 4 KiB).
// Version 5.1, profile 0x03 (ofdm_rx_mimo, VERSION = 0x00050103):
//   - Preserves 100% of dfe_rf v2.1 (0x00..0x4C) and ofdm_phy v4.2 (0x50..0x88,
//     0x800..0xFFC packet mailbox), plus OFDM_CTRL[12] research_256qam_en pass-through.
//   - Adds Phase D3 Dual-Channel MIMO CSRs at 0xA0..0xB0:
//       0xA0 OFDM_MIMO_CTRL       (RW, reset 0x00000001: [1:0]=mimo_mode, [2]=rx1_dc_en, [3]=rx1_iq_en)
//       0xA4 OFDM_RX1_PWR_AVG     (RO, ch1 post-DFE EWMA power)
//       0xA8 OFDM_MIMO_SNR_STATUS (RO, {last_mrc_gain_q8[31:16], ch1_h_pwr_avg[15:0]})
//       0xAC RX1_IQ_GAIN_PHS      (RW, reset 0x00004000)
//       0xB0 RX1_IQ_GAIN_Q        (RW, reset 0x00004000)
module ofdm_mimo_csr #(
  parameter [31:0] MAGIC_ID = 32'h44464531, // "DFE1"
  parameter [31:0] VERSION  = 32'h00050103  // v5.1, profile 0x03 (ofdm_rx_mimo)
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

  // Synchronized configuration outputs in l_clk domain (dfe_rf v2.0 + ch1 DFE)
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

  // Synchronized OFDM PHY & MIMO configuration outputs in l_clk domain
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

  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg  [1:0]  lclk_mimo_mode,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_rx1_dc_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg         lclk_rx1_iq_en,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx1_iq_gain_i,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx1_iq_gain_q,
  (* KEEP = "TRUE", DONT_TOUCH = "TRUE" *) output reg signed [15:0] lclk_rx1_iq_phase_c,

  // Live telemetry inputs in l_clk domain (dfe_rf + ch1 RX power)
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
  input  wire [31:0] lclk_rx1_pwr_avg,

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

  // Phase C2/C3 + D3 RX decoder control & telemetry in s_axi_aclk domain
  output wire        axi_dec_en,
  output wire        axi_out_fft_en,
  output wire [1:0]  axi_strm_mode,
  output wire        axi_sfo_track_en,
  output wire        axi_research_256qam_en,
  output wire [1:0]  axi_mimo_mode,
  output reg         axi_dec_clear_pulse,
  output reg         axi_pkt_pop_pulse,
  input  wire [31:0] axi_lsig_cnt,
  input  wire [31:0] axi_fcs_ok_cnt,
  input  wire [31:0] axi_fcs_bad_cnt,
  input  wire [31:0] axi_last_sig,
  input  wire [31:0] axi_pkt_fifo_status,
  input  wire [31:0] axi_sfo_status,
  input  wire [31:0] axi_mimo_snr_status,
  output reg  [8:0]  axi_pkt_rd_word_addr,
  input  wire [31:0] axi_pkt_rd_word_data
);

  localparam [31:0] CTRL_DEFAULT           = 32'h00000083; // RX_BYPASS=1, TX_BYPASS=1, DC_SHIFT=8
  localparam [31:0] TX_CLIP_DEFAULT        = 32'h00007FF0;
  localparam [31:0] RX_CLIP_DEFAULT        = 32'h000007E0;
  localparam [31:0] IQ_GAIN_PHS_DEFAULT    = 32'h00004000; // phase_c=0, gain_i=1.0 (+16384)
  localparam [31:0] IQ_GAIN_Q_DEFAULT      = 32'h00004000; // gain_q=1.0 (+16384)
  localparam [31:0] TX_RAMP_STEP_DEFAULT   = 32'h00000100;

  localparam [31:0] OFDM_CTRL_DEFAULT      = 32'h00000901; // mon_en=1, dec_en=1, sfo_track_en=1
  localparam [31:0] OFDM_THRESH_DEFAULT    = 32'h0040100B; // pwr_floor=64, min_plateau=16, sc_thresh_num=11
  localparam [31:0] OFDM_FRAME_CFG_DEFAULT = 32'h00A00320; // pre_ltf_samples=160, frame_samples=800
  localparam [31:0] MIMO_CTRL_DEFAULT      = 32'h00000001; // mimo_mode=01 (1x2 MRC), rx1_dc_en=0, rx1_iq_en=0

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
  reg [31:0] reg_ofdm_mimo_ctrl;
  reg [31:0] reg_rx1_iq_gain_phs;
  reg [31:0] reg_rx1_iq_gain_q;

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

  reg [1:0]  cfg_hold_mimo_mode;
  reg        cfg_hold_rx1_dc_en;
  reg        cfg_hold_rx1_iq_en;
  reg [15:0] cfg_hold_rx1_iq_gain_i;
  reg [15:0] cfg_hold_rx1_iq_gain_q;
  reg [15:0] cfg_hold_rx1_iq_phase_c;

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

  // Two-domain reset handshake registers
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

  localparam [1:0] RST_IDLE           = 2'd0;
  localparam [1:0] RST_AXI_REQ        = 2'd1;
  localparam [1:0] RST_WAIT_LCLK_CLR  = 2'd2;
  localparam [1:0] RST_WAIT_LRST_DROP = 2'd3;

  reg [31:0] axi_stat_rx_peak;
  reg [31:0] axi_stat_rx_clip_cnt;
  reg [31:0] axi_stat_tx_peak;
  reg [31:0] axi_stat_tx_clip_cnt;
  reg [31:0] axi_stat_rx_dc_est;
  reg [31:0] axi_stat_rx_sample_cnt;
  reg [31:0] axi_stat_tx_sample_cnt;
  reg [31:0] axi_stat_rx_pwr_avg;
  reg [31:0] axi_stat_tx_pwr_avg;
  reg [31:0] axi_stat_rx1_pwr_avg;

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

  assign axi_dec_en             = reg_ofdm_ctrl[8];
  assign axi_out_fft_en         = reg_ofdm_ctrl[3];
  assign axi_strm_mode          = reg_ofdm_ctrl[10:9];
  assign axi_sfo_track_en       = reg_ofdm_ctrl[11];
  assign axi_research_256qam_en = reg_ofdm_ctrl[12];
  assign axi_mimo_mode          = reg_ofdm_mimo_ctrl[1:0];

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
      reg_ofdm_mimo_ctrl        <= MIMO_CTRL_DEFAULT;
      reg_rx1_iq_gain_phs       <= IQ_GAIN_PHS_DEFAULT;
      reg_rx1_iq_gain_q         <= IQ_GAIN_Q_DEFAULT;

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

      cfg_hold_mimo_mode        <= MIMO_CTRL_DEFAULT[1:0];
      cfg_hold_rx1_dc_en        <= MIMO_CTRL_DEFAULT[2];
      cfg_hold_rx1_iq_en        <= MIMO_CTRL_DEFAULT[3];
      cfg_hold_rx1_iq_gain_i    <= IQ_GAIN_PHS_DEFAULT[15:0];
      cfg_hold_rx1_iq_phase_c   <= IQ_GAIN_PHS_DEFAULT[31:16];
      cfg_hold_rx1_iq_gain_q    <= IQ_GAIN_Q_DEFAULT[15:0];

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
    end else begin
      axi_dec_clear_pulse       <= 1'b0;
      axi_pkt_pop_pulse         <= 1'b0;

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
          s_axi_bresp  <= 2'b00;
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
            6'h14: begin // 0x50 OFDM_CTRL (incl. bit[12] research_256qam_en)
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
            6'h28: begin // 0xA0 OFDM_MIMO_CTRL
              reg_ofdm_mimo_ctrl <= apply_wstrb(reg_ofdm_mimo_ctrl, wdata_latched, wstrb_latched) & 32'h0000000F;
              cfg_dirty_reg      <= 1'b1;
            end
            6'h2B: begin // 0xAC RX1_IQ_GAIN_PHS
              reg_rx1_iq_gain_phs <= apply_wstrb(reg_rx1_iq_gain_phs, wdata_latched, wstrb_latched);
              cfg_dirty_reg       <= 1'b1;
            end
            6'h2C: begin // 0xB0 RX1_IQ_GAIN_Q
              reg_rx1_iq_gain_q <= apply_wstrb(reg_rx1_iq_gain_q, wdata_latched, wstrb_latched) & 32'h0000FFFF;
              cfg_dirty_reg     <= 1'b1;
            end
            default: begin
            end
          endcase
        end
      end else begin
        if (pop_bvalid_wait) begin
          pop_bvalid_wait <= 1'b0;
          s_axi_bvalid    <= 1'b1;
          s_axi_bresp     <= 2'b00;
        end else if (s_axi_bvalid && s_axi_bready) begin
          s_axi_bvalid <= 1'b0;
          aw_en        <= 1'b1;
        end

        if (axi_lrst_resync_pending) begin
          cfg_dirty_reg <= 1'b1;
        end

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

          cfg_hold_mimo_mode         <= reg_ofdm_mimo_ctrl[1:0];
          cfg_hold_rx1_dc_en         <= reg_ofdm_mimo_ctrl[2];
          cfg_hold_rx1_iq_en         <= reg_ofdm_mimo_ctrl[3];
          cfg_hold_rx1_iq_gain_i     <= reg_rx1_iq_gain_phs[15:0];
          cfg_hold_rx1_iq_phase_c    <= reg_rx1_iq_gain_phs[31:16];
          cfg_hold_rx1_iq_gain_q     <= reg_rx1_iq_gain_q[15:0];

          cfg_dirty_reg              <= 1'b0;
          cfg_req_tog_reg            <= ~cfg_req_tog_reg;
        end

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
              6'h28:   s_axi_rdata <= reg_ofdm_mimo_ctrl;
              6'h29:   s_axi_rdata <= axi_stat_rx1_pwr_avg;
              6'h2A:   s_axi_rdata <= axi_mimo_snr_status;
              6'h2B:   s_axi_rdata <= reg_rx1_iq_gain_phs;
              6'h2C:   s_axi_rdata <= reg_rx1_iq_gain_q;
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
  // Closed-loop CDC: s_axi_aclk <-> l_clk
  // -------------------------------------------------------------------------
  (* ASYNC_REG = "TRUE" *) reg cfg_req_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg cfg_req_sync2_reg;

  (* ASYNC_REG = "TRUE" *) reg clr_tog_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg clr_tog_sync2_reg;

  (* ASYNC_REG = "TRUE" *) reg snap_req_sync1_reg;
  (* ASYNC_REG = "TRUE" *) reg snap_req_sync2_reg;
  (* MAX_FANOUT = 32 *) reg snap_do_r;

  reg [31:0] snap_rx_peak_reg;
  reg [31:0] snap_rx_clip_cnt_reg;
  reg [31:0] snap_tx_peak_reg;
  reg [31:0] snap_tx_clip_cnt_reg;
  reg [31:0] snap_rx_dc_est_reg;
  reg [31:0] snap_rx_sample_cnt_reg;
  reg [31:0] snap_tx_sample_cnt_reg;
  reg [31:0] snap_rx_pwr_avg_reg;
  reg [31:0] snap_tx_pwr_avg_reg;
  reg [31:0] snap_rx1_pwr_avg_reg;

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

      lclk_mimo_mode            <= MIMO_CTRL_DEFAULT[1:0];
      lclk_rx1_dc_en            <= MIMO_CTRL_DEFAULT[2];
      lclk_rx1_iq_en            <= MIMO_CTRL_DEFAULT[3];
      lclk_rx1_iq_gain_i        <= IQ_GAIN_PHS_DEFAULT[15:0];
      lclk_rx1_iq_phase_c       <= IQ_GAIN_PHS_DEFAULT[31:16];
      lclk_rx1_iq_gain_q        <= IQ_GAIN_Q_DEFAULT[15:0];

      clr_tog_sync1_reg         <= 1'b0;
      clr_tog_sync2_reg         <= 1'b0;
      clr_ack_tog_reg           <= 1'b0;
      lclk_stat_clear_pulse     <= 1'b0;

      snap_req_sync1_reg        <= 1'b0;
      snap_req_sync2_reg        <= 1'b0;
      snap_do_r                 <= 1'b0;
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
      snap_rx1_pwr_avg_reg      <= 32'd0;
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

        lclk_mimo_mode         <= cfg_hold_mimo_mode;
        lclk_rx1_dc_en         <= cfg_hold_rx1_dc_en;
        lclk_rx1_iq_en         <= cfg_hold_rx1_iq_en;
        lclk_rx1_iq_gain_i     <= cfg_hold_rx1_iq_gain_i;
        lclk_rx1_iq_phase_c    <= cfg_hold_rx1_iq_phase_c;
        lclk_rx1_iq_gain_q     <= cfg_hold_rx1_iq_gain_q;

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
      snap_do_r          <= (snap_req_sync2_reg != snap_ack_tog_reg) && !snap_do_r;

      if (snap_do_r) begin
        snap_rx_peak_reg          <= {lclk_rx_peak_q, lclk_rx_peak_i};
        snap_rx_clip_cnt_reg      <= lclk_rx_clip_cnt;
        snap_tx_peak_reg          <= {lclk_tx_peak_q, lclk_tx_peak_i};
        snap_tx_clip_cnt_reg      <= lclk_tx_clip_cnt;
        snap_rx_dc_est_reg        <= {{4{lclk_rx_dc_q[11]}}, lclk_rx_dc_q, {4{lclk_rx_dc_i[11]}}, lclk_rx_dc_i};
        snap_rx_sample_cnt_reg    <= lclk_rx_sample_cnt;
        snap_tx_sample_cnt_reg    <= lclk_tx_sample_cnt;
        snap_rx_pwr_avg_reg       <= lclk_rx_pwr_avg;
        snap_tx_pwr_avg_reg       <= lclk_tx_pwr_avg;
        snap_rx1_pwr_avg_reg      <= lclk_rx1_pwr_avg;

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

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      snap_req_tog_reg          <= 1'b1;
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
      axi_stat_rx1_pwr_avg      <= 32'd0;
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
        axi_stat_rx1_pwr_avg      <= snap_rx1_pwr_avg_reg;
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
