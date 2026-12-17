`timescale 1ns/1ps
// AXI4-Lite CSR + 128 KiB spectrum read window for the sa_fft profile
// (base 0x43C0_0000). Host-driven config registers, DSP telemetry readback,
// and a banked spectrum buffer read port. No synthetic data paths remain.
`include "sa_defs.vh"

module sa_csr #(
  parameter [31:0] MAGIC_ID = `SA_SLOT_MAGIC,
  parameter [31:0] VERSION  = `SA_SLOT_VERSION,
  parameter [3:0]  LOG2_N   = 4'd12
) (
  input  wire        s_axi_aclk,
  input  wire        s_axi_aresetn,
  input  wire [16:0] s_axi_awaddr,
  input  wire        s_axi_awvalid,
  output reg         s_axi_awready,
  input  wire [31:0] s_axi_wdata,
  input  wire [3:0]  s_axi_wstrb,
  input  wire        s_axi_wvalid,
  output reg         s_axi_wready,
  output reg  [1:0]  s_axi_bresp,
  output reg         s_axi_bvalid,
  input  wire        s_axi_bready,
  input  wire [16:0] s_axi_araddr,
  input  wire        s_axi_arvalid,
  output reg         s_axi_arready,
  output reg  [31:0] s_axi_rdata,
  output reg  [1:0]  s_axi_rresp,
  output reg         s_axi_rvalid,
  input  wire        s_axi_rready,

  // Host-written configuration
  output reg  [31:0] cfg_ctrl,
  output reg  [31:0] cfg_nco_ftw,
  output reg  [31:0] cfg_decim,
  output reg  [31:0] cfg_fft_cfg,
  output reg  [31:0] cfg_trig_cfg,
  output reg  [31:0] cfg_fs_dec,
  output reg  [31:0] cfg_rbw,
  output reg  [31:0] cfg_span,
  output reg  [31:0] cfg_center_lo,
  output reg  [31:0] cfg_center_hi,
  output reg  [31:0] cfg_detector,
  output reg         cfg_hold_en,
  output reg         cfg_hold_clear,
  output reg         cfg_zspan_en,
  output reg  [5:0]  cfg_zs_deem,
  output reg         cfg_nco_wr,     // one-cycle pulse on NCO_FTW write
  output reg         cfg_decim_wr,   // one-cycle pulse on DECIM write

  // DSP telemetry
  input  wire        st_hb,          // l_clk heartbeat bit (async)
  input  wire        st_busy,
  input  wire        st_ovf,
  input  wire        st_zs,          // last committed frame is zero-span
  input  wire [31:0] st_trig_ts,     // trigger bin in the last zero-span frame (0xFFFFFFFF none)
  input  wire [31:0] st_seq,
  input  wire [31:0] st_drops,
  input  wire        st_bank,
  input  wire signed [15:0] st_peak_level,
  input  wire [15:0] st_peak_bin,

  // Spectrum buffer read port (RAM lives in the slot)
  output reg  [13:0] buf_raddr,
  output reg         buf_re,
  input  wire [31:0] buf_rdata
);

  reg [31:0] reg_peak_level;
  reg [31:0] reg_peak_bin;
  reg [31:0] reg_frame_div;
  reg [31:0] reg_trace;

  // l_clk heartbeat watchdog
  (* ASYNC_REG = "TRUE" *) reg hb_s1, hb_s2;
  reg hb_s3;
  reg [15:0] hb_wd;
  wire hb_edge = hb_s2 ^ hb_s3;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      hb_s1 <= 1'b0; hb_s2 <= 1'b0; hb_s3 <= 1'b0;
      hb_wd <= 16'd0;
    end else begin
      hb_s1 <= st_hb;
      hb_s2 <= hb_s1;
      hb_s3 <= hb_s2;
      if (hb_edge) hb_wd <= 16'd0;
      else if (hb_wd != 16'hFFFF) hb_wd <= hb_wd + 16'd1;
    end
  end

  wire l_clk_alive = (hb_wd != 16'hFFFF);

  // ------------------------------------------------------------------
  // AXI-Lite write channel
  // ------------------------------------------------------------------
  reg        aw_seen, w_seen, aw_en;
  reg [16:0] axi_awaddr;
  reg [31:0] axi_wdata;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_awready <= 1'b0;
      s_axi_wready  <= 1'b0;
      s_axi_bvalid  <= 1'b0;
      s_axi_bresp   <= 2'b00;
      aw_seen       <= 1'b0;
      w_seen        <= 1'b0;
      aw_en         <= 1'b1;
      axi_awaddr    <= 17'd0;
      axi_wdata     <= 32'd0;
      cfg_ctrl       <= 32'h00000001;  // RX pass-through, SA engine off
      cfg_nco_ftw    <= 32'd0;
      cfg_decim      <= 32'd4;         // log2(R): R=16
      cfg_fft_cfg    <= 32'h000000C1;  // Hann window; [7:4] readback returns LOG2_N
      cfg_trig_cfg   <= 32'd0;
      cfg_fs_dec     <= 32'd2_400_000;
      cfg_rbw        <= 32'd2344;
      cfg_span       <= 32'd2_400_000;
      cfg_center_lo  <= 32'd1_000_000_000;
      cfg_center_hi  <= 32'd0;
      cfg_detector   <= 32'd0;
      cfg_hold_en    <= 1'b0;
      cfg_hold_clear <= 1'b0;
      cfg_zspan_en   <= 1'b0;
      cfg_zs_deem    <= 6'd6;
      cfg_nco_wr     <= 1'b0;
      cfg_decim_wr   <= 1'b0;
      reg_peak_level <= 32'd0;
      reg_peak_bin   <= 32'd0;
      reg_frame_div  <= 32'd100_000;
    end else begin
      cfg_nco_wr    <= 1'b0;
      cfg_decim_wr  <= 1'b0;
      cfg_hold_clear<= 1'b0;

      if (~s_axi_awready && s_axi_awvalid && ~aw_seen && ~s_axi_bvalid && aw_en) begin
        s_axi_awready <= 1'b1;
        axi_awaddr    <= s_axi_awaddr;
      end else begin
        s_axi_awready <= 1'b0;
      end
      if (~s_axi_wready && s_axi_wvalid && ~w_seen && ~s_axi_bvalid && aw_en) begin
        s_axi_wready <= 1'b1;
        axi_wdata    <= s_axi_wdata;
      end else begin
        s_axi_wready <= 1'b0;
      end
      if (s_axi_awready && s_axi_awvalid) aw_seen <= 1'b1;
      if (s_axi_wready && s_axi_wvalid)   w_seen  <= 1'b1;

      if (aw_seen && w_seen && ~s_axi_bvalid) begin
        aw_seen      <= 1'b0;
        w_seen       <= 1'b0;
        aw_en        <= 1'b0;
        s_axi_bvalid <= 1'b1;
        s_axi_bresp  <= 2'b00;
        case (axi_awaddr)
          `SA_REG_CTRL:        cfg_ctrl       <= axi_wdata;
          `SA_REG_NCO_FTW:   begin
            cfg_nco_ftw <= axi_wdata;
            cfg_nco_wr  <= 1'b1;
          end
          `SA_REG_DECIM:     begin
            cfg_decim   <= axi_wdata;
            cfg_decim_wr<= 1'b1;
          end
          `SA_REG_FFT_CFG:     cfg_fft_cfg    <= axi_wdata;
          `SA_REG_TRIG_CFG:    cfg_trig_cfg   <= axi_wdata;
          `SA_REG_FS_DEC:      cfg_fs_dec     <= axi_wdata;
          `SA_REG_RBW:         cfg_rbw        <= axi_wdata;
          `SA_REG_SPAN:        cfg_span       <= axi_wdata;
          `SA_REG_CENTER_LO:   cfg_center_lo  <= axi_wdata;
          `SA_REG_CENTER_HI:   cfg_center_hi  <= axi_wdata;
          `SA_REG_FRAME_DIV:   reg_frame_div  <= axi_wdata;
          `SA_REG_DETECTOR:    cfg_detector   <= axi_wdata;
          `SA_REG_TRACE: begin
            reg_trace      <= axi_wdata;
            cfg_hold_en    <= axi_wdata[1];
            cfg_hold_clear <= axi_wdata[0];
          end
          `SA_REG_ZSPAN: begin
            cfg_zspan_en <= axi_wdata[0];
            cfg_zs_deem  <= (axi_wdata[13:8] < 6'd4) ? 6'd4 :
                            (axi_wdata[13:8] > 6'd10) ? 6'd10 : axi_wdata[13:8];
          end
          default: ;
        endcase
      end else if (s_axi_bvalid && s_axi_bready) begin
        s_axi_bvalid <= 1'b0;
        aw_en        <= 1'b1;
      end
    end
  end

  // ------------------------------------------------------------------
  // AXI-Lite read channel (CSR combinational, buffer registered)
  // ------------------------------------------------------------------
  reg [1:0] r_dly;   // 1: RAM read in flight, 2: capture RAM output

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      s_axi_arready <= 1'b0;
      s_axi_rvalid  <= 1'b0;
      s_axi_rresp   <= 2'b00;
      s_axi_rdata   <= 32'd0;
      buf_raddr     <= 14'd0;
      buf_re        <= 1'b0;
      r_dly         <= 2'd0;
    end else begin
      buf_re <= 1'b0;
      if (~s_axi_arready && s_axi_arvalid && ~s_axi_rvalid && (r_dly == 2'd0)) begin
        s_axi_arready <= 1'b1;
      end else begin
        s_axi_arready <= 1'b0;
      end
      if (s_axi_arready && s_axi_arvalid && ~s_axi_rvalid && (r_dly == 2'd0)) begin
        if (s_axi_araddr[16]) begin
          buf_raddr <= {s_axi_araddr[15], s_axi_araddr[14:2]};
          buf_re    <= 1'b1;
          r_dly     <= 2'd1;
        end else begin
          s_axi_rvalid <= 1'b1;
          s_axi_rresp  <= 2'b00;
          case (s_axi_araddr[7:0])
            8'h00: s_axi_rdata <= MAGIC_ID;
            8'h04: s_axi_rdata <= VERSION;
            8'h08: s_axi_rdata <= cfg_ctrl;
            8'h0C: s_axi_rdata <= {28'd0, st_zs, st_ovf, st_busy, l_clk_alive};
            8'h10: s_axi_rdata <= cfg_nco_ftw;
            8'h14: s_axi_rdata <= cfg_decim;
            8'h18: s_axi_rdata <= {24'd0, LOG2_N, cfg_fft_cfg[3:0]};
            8'h1C: s_axi_rdata <= cfg_trig_cfg;
            8'h20: s_axi_rdata <= cfg_fs_dec;
            8'h24: s_axi_rdata <= cfg_rbw;
            8'h28: s_axi_rdata <= cfg_span;
            8'h2C: s_axi_rdata <= {16'd0, st_peak_level};
            8'h30: s_axi_rdata <= {16'd0, st_peak_bin};
            8'h34: s_axi_rdata <= st_seq;
            8'h38: s_axi_rdata <= st_drops;
            8'h3C: s_axi_rdata <= {31'd0, st_bank};
            8'h40: s_axi_rdata <= cfg_center_lo;
            8'h44: s_axi_rdata <= cfg_center_hi;
            8'h48: s_axi_rdata <= reg_frame_div;
            8'h4C: s_axi_rdata <= cfg_detector;
            8'h50: s_axi_rdata <= st_trig_ts;
            8'h54: s_axi_rdata <= {30'd0, cfg_hold_en, 1'b0};
            8'h58: s_axi_rdata <= {18'd0, cfg_zs_deem, 7'd0, cfg_zspan_en};
            default: s_axi_rdata <= 32'd0;
          endcase
        end
      end else if (r_dly == 2'd1) begin
        r_dly <= 2'd2;              // RAM samples buf_raddr this cycle
      end else if (r_dly == 2'd2) begin
        r_dly        <= 2'd0;
        s_axi_rvalid <= 1'b1;
        s_axi_rresp  <= 2'b00;
        s_axi_rdata  <= buf_rdata;
      end else if (s_axi_rvalid && s_axi_rready) begin
        s_axi_rvalid <= 1'b0;
      end
    end
  end

endmodule
