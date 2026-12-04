`timescale 1ns/1ps
// CDC-safe AXI4-Lite CSR slave for the user_slot (base 0x43C0_0000, 4 KiB).
// Version 2.1 (0x00020101): closed-loop toggle handshakes for BOTH config writes
// (s_axi_aclk -> l_clk) and telemetry snapshots (l_clk -> s_axi_aclk), plus
// heartbeat l_clk_alive watchdog, l_rst-to-lclk_* config resync,
// RX IQ compensation, TX polar CFR / burst ramp controls, and power telemetry.
// AXI read/write handshakes always complete on s_axi_aclk and never stall when
// AD9361 l_clk is stopped at 0 Hz.
module user_slot_axi_csr #(
  parameter [31:0] MAGIC_ID = 32'h44464531, // "DFE1"
  parameter [31:0] VERSION  = 32'h00020101  // v2.1, profile 0x01 (dfe_rf)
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

  // Synchronized configuration outputs in l_clk domain.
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

  // Live telemetry inputs in l_clk domain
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
  input  wire [31:0] lclk_tx_pwr_avg
);

  localparam [31:0] CTRL_DEFAULT         = 32'h00000083; // RX_BYPASS=1, TX_BYPASS=1, DC_SHIFT=8
  localparam [31:0] TX_CLIP_DEFAULT      = 32'h00007FF0;
  localparam [31:0] RX_CLIP_DEFAULT      = 32'h000007E0; // 2016 out of 2048
  localparam [31:0] IQ_GAIN_PHS_DEFAULT  = 32'h00004000; // phase_c=0, gain_i=1.0 (+16384)
  localparam [31:0] IQ_GAIN_Q_DEFAULT    = 32'h00004000; // gain_q=1.0 (+16384)
  localparam [31:0] TX_RAMP_STEP_DEFAULT = 32'h00000100; // 256 -> 64-sample ramp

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

  // l_rst notification handshake (keeps lclk_* copies coherent with AXI regs after l_rst)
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

  wire axi_wr_fire = aw_seen && w_seen && ~s_axi_bvalid;

  // Write channel + closed-loop config/clear CDC launcher
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_awready           <= 1'b0;
      s_axi_wready            <= 1'b0;
      s_axi_bvalid            <= 1'b0;
      s_axi_bresp             <= 2'b00;
      aw_en                   <= 1'b1;
      aw_seen                 <= 1'b0;
      w_seen                  <= 1'b0;
      axi_awaddr_latched      <= 12'd0;
      wdata_latched           <= 32'd0;
      wstrb_latched           <= 4'd0;

      reg_scratch             <= 32'd0;
      reg_ctrl                <= CTRL_DEFAULT;
      reg_tx_clip_thresh      <= TX_CLIP_DEFAULT;
      reg_rx_clip_thresh      <= RX_CLIP_DEFAULT;
      reg_rx_iq_gain_phs      <= IQ_GAIN_PHS_DEFAULT;
      reg_rx_iq_gain_q        <= IQ_GAIN_Q_DEFAULT;
      reg_tx_ramp_step        <= TX_RAMP_STEP_DEFAULT;

      cfg_hold_rx_bypass      <= CTRL_DEFAULT[0];
      cfg_hold_tx_bypass      <= CTRL_DEFAULT[1];
      cfg_hold_rx_dc_en       <= CTRL_DEFAULT[2];
      cfg_hold_tx_clip_en     <= CTRL_DEFAULT[3];
      cfg_hold_rx_dc_shift    <= CTRL_DEFAULT[7:4];
      cfg_hold_rx_iq_en       <= CTRL_DEFAULT[8];
      cfg_hold_tx_cfr_mode    <= CTRL_DEFAULT[9];
      cfg_hold_tx_gate_en     <= CTRL_DEFAULT[10];
      cfg_hold_tx_burst_mute  <= CTRL_DEFAULT[11];
      cfg_hold_tx_clip_thresh <= TX_CLIP_DEFAULT[15:0];
      cfg_hold_rx_clip_thresh <= RX_CLIP_DEFAULT[11:0];
      cfg_hold_rx_iq_gain_i   <= IQ_GAIN_PHS_DEFAULT[15:0];
      cfg_hold_rx_iq_phase_c  <= IQ_GAIN_PHS_DEFAULT[31:16];
      cfg_hold_rx_iq_gain_q   <= IQ_GAIN_Q_DEFAULT[15:0];
      cfg_hold_tx_ramp_step   <= TX_RAMP_STEP_DEFAULT[15:0];

      cfg_dirty_reg           <= 1'b0;
      cfg_req_tog_reg         <= 1'b0;
      cfg_ack_sync1_reg       <= 1'b0;
      cfg_ack_sync2_reg       <= 1'b0;

      clr_dirty_reg           <= 1'b0;
      clr_req_tog_reg         <= 1'b0;
      clr_ack_sync1_reg       <= 1'b0;
      clr_ack_sync2_reg       <= 1'b0;

      axi_rst_state           <= RST_AXI_REQ;
      axi_rst_req_reg         <= 1'b1;
      axi_lrst_ack_reg        <= 1'b0;
      axi_lclk_ack_sync1_reg  <= 1'b0;
      axi_lclk_ack_sync2_reg  <= 1'b0;
      axi_lrst_req_sync1_reg  <= 1'b0;
      axi_lrst_req_sync2_reg  <= 1'b0;
      axi_lrst_resync_pending <= 1'b0;
    end else begin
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
            axi_lrst_ack_reg <= 1'b1;
            axi_rst_state    <= RST_WAIT_LRST_DROP;
          end
        end
        RST_AXI_REQ: begin
          axi_rst_req_reg  <= 1'b1;
          axi_lrst_ack_reg <= 1'b0;
          if (axi_lclk_ack_sync2_reg) begin
            axi_rst_req_reg <= 1'b0;
            axi_rst_state   <= RST_WAIT_LCLK_CLR;
          end
        end
        RST_WAIT_LCLK_CLR: begin
          if (!axi_lclk_ack_sync2_reg) begin
            axi_rst_state <= RST_IDLE;
          end
        end
        RST_WAIT_LRST_DROP: begin
          if (!axi_lrst_req_sync2_reg) begin
            axi_lrst_ack_reg        <= 1'b0;
            axi_lrst_resync_pending <= 1'b1;
            axi_rst_state           <= RST_IDLE;
          end
        end
        default: axi_rst_state <= RST_IDLE;
      endcase

      if (~s_axi_awready && s_axi_awvalid && ~aw_seen && ~s_axi_bvalid && aw_en) begin
        s_axi_awready      <= 1'b1;
        axi_awaddr_latched <= s_axi_awaddr;
      end else begin
        s_axi_awready      <= 1'b0;
      end

      if (~s_axi_wready && s_axi_wvalid && ~w_seen && ~s_axi_bvalid && aw_en) begin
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
        s_axi_bvalid <= 1'b1;
        s_axi_bresp  <= 2'b00; // OKAY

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
              clr_dirty_reg <= 1'b1;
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
          default: begin
            // Ignore writes to RO or unmapped offsets cleanly
          end
        endcase
      end else begin
        if (s_axi_bvalid && s_axi_bready) begin
          s_axi_bvalid <= 1'b0;
          aw_en        <= 1'b1;
        end

        if (axi_lrst_resync_pending) begin
          cfg_dirty_reg <= 1'b1;
        end

        // Launch config update when previous handshake is acknowledged and dirty
        if ((cfg_dirty_reg || axi_lrst_resync_pending) && (cfg_req_tog_reg == cfg_ack_sync2_reg)) begin
          cfg_hold_rx_bypass      <= reg_ctrl[0];
          cfg_hold_tx_bypass      <= reg_ctrl[1];
          cfg_hold_rx_dc_en       <= reg_ctrl[2];
          cfg_hold_tx_clip_en     <= reg_ctrl[3];
          cfg_hold_rx_dc_shift    <= reg_ctrl[7:4];
          cfg_hold_rx_iq_en       <= reg_ctrl[8];
          cfg_hold_tx_cfr_mode    <= reg_ctrl[9];
          cfg_hold_tx_gate_en     <= reg_ctrl[10];
          cfg_hold_tx_burst_mute  <= reg_ctrl[11];
          cfg_hold_tx_clip_thresh <= reg_tx_clip_thresh[15:0];
          cfg_hold_rx_clip_thresh <= reg_rx_clip_thresh[11:0];
          cfg_hold_rx_iq_gain_i   <= reg_rx_iq_gain_phs[15:0];
          cfg_hold_rx_iq_phase_c  <= reg_rx_iq_gain_phs[31:16];
          cfg_hold_rx_iq_gain_q   <= reg_rx_iq_gain_q[15:0];
          cfg_hold_tx_ramp_step   <= reg_tx_ramp_step[15:0];
          cfg_dirty_reg           <= 1'b0;
          cfg_req_tog_reg         <= ~cfg_req_tog_reg;
        end

        // Launch clear pulse when previous clear is acknowledged
        if (clr_dirty_reg && (clr_req_tog_reg == clr_ack_sync2_reg)) begin
          clr_dirty_reg   <= 1'b0;
          clr_req_tog_reg <= ~clr_req_tog_reg;
        end
      end
    end
  end

  // Read channel handling
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_arready <= 1'b0;
      s_axi_rvalid  <= 1'b0;
      s_axi_rresp   <= 2'b00;
      s_axi_rdata   <= 32'd0;
    end else begin
      if (~s_axi_arready && s_axi_arvalid && ~s_axi_rvalid) begin
        s_axi_arready <= 1'b1;
      end else begin
        s_axi_arready <= 1'b0;
      end

      if (s_axi_arready && s_axi_arvalid && ~s_axi_rvalid) begin
        s_axi_rvalid <= 1'b1;
        s_axi_rresp  <= 2'b00;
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
          default: s_axi_rdata <= 32'd0;
        endcase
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

  always @(posedge l_clk) begin
    lclk_axi_rst_sync1_reg  <= axi_rst_req_reg;
    lclk_axi_rst_sync2_reg  <= lclk_axi_rst_sync1_reg;
    lclk_lrst_ack_sync1_reg <= axi_lrst_ack_reg;
    lclk_lrst_ack_sync2_reg <= lclk_lrst_ack_sync1_reg;

    if (l_rst) begin
      lclk_axi_ack_reg       <= 1'b0;
      lclk_lrst_req_reg      <= 1'b1;

      cfg_req_sync1_reg      <= 1'b0;
      cfg_req_sync2_reg      <= 1'b0;
      cfg_ack_tog_reg        <= 1'b0;

      lclk_rx_bypass         <= CTRL_DEFAULT[0];
      lclk_tx_bypass         <= CTRL_DEFAULT[1];
      lclk_rx_dc_en          <= CTRL_DEFAULT[2];
      lclk_tx_clip_en        <= CTRL_DEFAULT[3];
      lclk_rx_dc_shift       <= CTRL_DEFAULT[7:4];
      lclk_rx_iq_en          <= CTRL_DEFAULT[8];
      lclk_tx_cfr_mode       <= CTRL_DEFAULT[9];
      lclk_tx_gate_en        <= CTRL_DEFAULT[10];
      lclk_tx_burst_mute     <= CTRL_DEFAULT[11];
      lclk_tx_clip_thresh    <= TX_CLIP_DEFAULT[15:0];
      lclk_rx_clip_thresh    <= RX_CLIP_DEFAULT[11:0];
      lclk_rx_iq_gain_i      <= IQ_GAIN_PHS_DEFAULT[15:0];
      lclk_rx_iq_phase_c     <= IQ_GAIN_PHS_DEFAULT[31:16];
      lclk_rx_iq_gain_q      <= IQ_GAIN_Q_DEFAULT[15:0];
      lclk_tx_ramp_step      <= TX_RAMP_STEP_DEFAULT[15:0];

      clr_tog_sync1_reg      <= 1'b0;
      clr_tog_sync2_reg      <= 1'b0;
      clr_ack_tog_reg        <= 1'b0;
      lclk_stat_clear_pulse  <= 1'b0;

      snap_req_sync1_reg     <= 1'b0;
      snap_req_sync2_reg     <= 1'b0;
      snap_ack_tog_reg       <= 1'b0;
      snap_rx_peak_reg       <= 32'd0;
      snap_rx_clip_cnt_reg   <= 32'd0;
      snap_tx_peak_reg       <= 32'd0;
      snap_tx_clip_cnt_reg   <= 32'd0;
      snap_rx_dc_est_reg     <= 32'd0;
      snap_rx_sample_cnt_reg <= 32'd0;
      snap_tx_sample_cnt_reg <= 32'd0;
      snap_rx_pwr_avg_reg    <= 32'd0;
      snap_tx_pwr_avg_reg    <= 32'd0;
    end else begin
      lclk_axi_ack_reg <= lclk_axi_rst_sync2_reg;
      if (lclk_lrst_ack_sync2_reg) begin
        lclk_lrst_req_reg <= 1'b0;
      end

      cfg_req_sync1_reg <= cfg_req_tog_reg;
      cfg_req_sync2_reg <= cfg_req_sync1_reg;

      if (cfg_req_sync2_reg != cfg_ack_tog_reg) begin
        lclk_rx_bypass      <= cfg_hold_rx_bypass;
        lclk_tx_bypass      <= cfg_hold_tx_bypass;
        lclk_rx_dc_en       <= cfg_hold_rx_dc_en;
        lclk_tx_clip_en     <= cfg_hold_tx_clip_en;
        lclk_rx_dc_shift    <= cfg_hold_rx_dc_shift;
        lclk_rx_iq_en       <= cfg_hold_rx_iq_en;
        lclk_tx_cfr_mode    <= cfg_hold_tx_cfr_mode;
        lclk_tx_gate_en     <= cfg_hold_tx_gate_en;
        lclk_tx_burst_mute  <= cfg_hold_tx_burst_mute;
        lclk_tx_clip_thresh <= cfg_hold_tx_clip_thresh;
        lclk_rx_clip_thresh <= cfg_hold_rx_clip_thresh;
        lclk_rx_iq_gain_i   <= cfg_hold_rx_iq_gain_i;
        lclk_rx_iq_phase_c  <= cfg_hold_rx_iq_phase_c;
        lclk_rx_iq_gain_q   <= cfg_hold_rx_iq_gain_q;
        lclk_tx_ramp_step   <= cfg_hold_tx_ramp_step;
        cfg_ack_tog_reg     <= cfg_req_sync2_reg;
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
        snap_rx_peak_reg       <= {lclk_rx_peak_q, lclk_rx_peak_i};
        snap_rx_clip_cnt_reg   <= lclk_rx_clip_cnt;
        snap_tx_peak_reg       <= {lclk_tx_peak_q, lclk_tx_peak_i};
        snap_tx_clip_cnt_reg   <= lclk_tx_clip_cnt;
        snap_rx_dc_est_reg     <= {{4{lclk_rx_dc_q[11]}}, lclk_rx_dc_q, {4{lclk_rx_dc_i[11]}}, lclk_rx_dc_i};
        snap_rx_sample_cnt_reg <= lclk_rx_sample_cnt;
        snap_tx_sample_cnt_reg <= lclk_tx_sample_cnt;
        snap_rx_pwr_avg_reg    <= lclk_rx_pwr_avg;
        snap_tx_pwr_avg_reg    <= lclk_tx_pwr_avg;
        snap_ack_tog_reg       <= snap_req_sync2_reg;
      end
    end
  end

  // s_axi_aclk side of ping-pong telemetry capture
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      snap_req_tog_reg       <= 1'b1; // Start != 0 so first l_clk edge triggers snapshot
      snap_ack_sync1_reg     <= 1'b0;
      snap_ack_sync2_reg     <= 1'b0;
      axi_lclk_alive         <= 1'b0;
      lclk_wd_cnt            <= 9'd0;
      axi_snap_tog_vis       <= 1'b0;
      axi_stat_rx_peak       <= 32'd0;
      axi_stat_rx_clip_cnt   <= 32'd0;
      axi_stat_tx_peak       <= 32'd0;
      axi_stat_tx_clip_cnt   <= 32'd0;
      axi_stat_rx_dc_est     <= 32'd0;
      axi_stat_rx_sample_cnt <= 32'd0;
      axi_stat_tx_sample_cnt <= 32'd0;
      axi_stat_rx_pwr_avg    <= 32'd0;
      axi_stat_tx_pwr_avg    <= 32'd0;
    end else begin
      snap_ack_sync1_reg <= snap_ack_tog_reg;
      snap_ack_sync2_reg <= snap_ack_sync1_reg;

      if (snap_ack_sync2_reg == snap_req_tog_reg) begin
        axi_stat_rx_peak       <= snap_rx_peak_reg;
        axi_stat_rx_clip_cnt   <= snap_rx_clip_cnt_reg;
        axi_stat_tx_peak       <= snap_tx_peak_reg;
        axi_stat_tx_clip_cnt   <= snap_tx_clip_cnt_reg;
        axi_stat_rx_dc_est     <= snap_rx_dc_est_reg;
        axi_stat_rx_sample_cnt <= snap_rx_sample_cnt_reg;
        axi_stat_tx_sample_cnt <= snap_tx_sample_cnt_reg;
        axi_stat_rx_pwr_avg    <= snap_rx_pwr_avg_reg;
        axi_stat_tx_pwr_avg    <= snap_tx_pwr_avg_reg;
        axi_lclk_alive         <= 1'b1;
        lclk_wd_cnt            <= 9'd0;
        axi_snap_tog_vis       <= ~axi_snap_tog_vis;
        snap_req_tog_reg       <= ~snap_req_tog_reg;
      end else if (lclk_wd_cnt == 9'd511) begin
        axi_lclk_alive <= 1'b0;
      end else begin
        lclk_wd_cnt <= lclk_wd_cnt + 9'd1;
      end
    end
  end

endmodule
