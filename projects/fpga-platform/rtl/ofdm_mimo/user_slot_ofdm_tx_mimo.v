`timescale 1ns/1ps
// TX-only PlutoSky profile. ADC data stays on the raw IIO path.
module user_slot_ofdm_tx_mimo (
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

  (* X_INTERFACE_IGNORE = "true" *) input wire sample_tick,
  (* X_INTERFACE_IGNORE = "true" *) input wire [15:0] raw_i0, raw_q0, raw_i1, raw_q1,
  (* X_INTERFACE_IGNORE = "true" *) output wire [15:0] dac_i0, dac_q0, dac_i1, dac_q1
);
  // Synchronous two-domain reset coordination (avoids LUTAR-1 and async recovery CDC).
  reg axi_local_rst = 1'b1;
  reg lclk_local_rst = 1'b1;
  (* ASYNC_REG = "TRUE" *) reg [1:0] lrst_to_axi_sync = 2'b11;
  (* ASYNC_REG = "TRUE" *) reg [1:0] arst_to_lclk_sync = 2'b11;
  reg [2:0] ar = 3'b111;
  reg [2:0] lr = 3'b111;

  always @(posedge s_axi_aclk) begin
    axi_local_rst <= !s_axi_aresetn;
    lrst_to_axi_sync <= {lrst_to_axi_sync[0], lclk_local_rst};
    if (!s_axi_aresetn || lrst_to_axi_sync[1]) ar <= 3'b111;
    else ar <= {ar[1:0], 1'b0};
  end

  always @(posedge l_clk) begin
    lclk_local_rst <= l_rst;
    arst_to_lclk_sync <= {arst_to_lclk_sync[0], axi_local_rst};
    if (l_rst || arst_to_lclk_sync[1]) lr <= 3'b111;
    else lr <= {lr[1:0], 1'b0};
  end

  reg have_addr, have_data, bvalid, rvalid;
  reg [11:0] addr;
  reg [31:0] data, rdata;
  reg [3:0] strb;
  reg [31:0] ctrl, lengths, trims, cfr;
  reg start, rejected;
  wire busy, underrun, valid;
  wire [15:0] completed;
  wire [63:0] iq;
  wire [1:0] clips;
  wire pending = busy || start;
  wire commit = have_addr && have_data && !bvalid;
  wire [3:0] we = (commit && addr[11] && !pending) ? strb : 4'd0;
  wire [31:0] mask = {{8{strb[3]}},{8{strb[2]}},{8{strb[1]}},{8{strb[0]}}};
  wire [31:0] next_ctrl = (ctrl & ~mask) | (data & mask);
  assign s_axi_awready = !ar[2] && !have_addr && !bvalid;
  assign s_axi_wready = !ar[2] && !have_data && !bvalid;
  assign s_axi_arready = !ar[2] && !rvalid;
  assign s_axi_bresp = 0;
  assign s_axi_bvalid = bvalid;
  assign s_axi_rresp = 0;
  assign s_axi_rvalid = rvalid;
  assign s_axi_rdata = rdata;

  // Software updates these quasi-static fields only while idle. Start is
  // delayed by the 256-sample FIFO prefill, well beyond the two sync stages.
  (* ASYNC_REG="TRUE" *) reg [50:0] cfg_meta, cfg_sync;
  (* ASYNC_REG="TRUE" *) reg [1:0] err_sync;
  wire [50:0] cfg = {ctrl[0], cfr[15:0], lengths[27:16], trims[26:16], trims[10:0]};
  always @(posedge l_clk) begin
    cfg_meta <= cfg;
    cfg_sync <= cfg_meta;
  end
  always @(posedge s_axi_aclk) begin
    err_sync <= {err_sync[0],underrun};
    if (ar[2]) begin
      have_addr <= 0;
      have_data <= 0;
      bvalid <= 0;
      rvalid <= 0;
      start <= 0;
      rejected <= 0;
      ctrl <= 32'h04005D2C;
      lengths <= 32'h00800000;
      trims <= 32'h04000400;
      cfr <= 32'd0;
    end else begin
      start <= 0;
      if (s_axi_awready && s_axi_awvalid) begin
        addr <= s_axi_awaddr;
        have_addr <= 1;
      end
      if (s_axi_wready && s_axi_wvalid) begin
        data <= s_axi_wdata;
        strb <= s_axi_wstrb;
        have_data <= 1;
      end
      if (bvalid && s_axi_bready) bvalid <= 0;
      if (commit) begin
        have_addr <= 0;
        have_data <= 0;
        bvalid <= 1;
        if (pending) rejected <= 1;
        else case (addr)
          12'h090: begin
            ctrl <= next_ctrl & 32'h0fff7f3d;
            if (strb[0] && data[1]) begin
              if (data[0] && lengths[11:0]>=4 && lengths[11:0]<=2044)
                start <= 1;
              else rejected <= 1;
            end
          end
          12'h094: lengths <= (lengths & ~mask) | (data & mask);
          12'h098: if (strb[0] && data[3]) rejected <= 0;
          12'h0a0: trims <= (trims & ~mask) | (data & mask);
          12'h0a4: cfr <= (cfr & ~mask) | (data & mask);
          default: ;
        endcase
      end
      if (rvalid && s_axi_rready) rvalid <= 0;
      if (s_axi_arready && s_axi_arvalid) begin
        rvalid <= 1;
        case (s_axi_araddr)
          12'h000: rdata <= 32'h44464531;
          12'h004: rdata <= 32'h00060004;
          12'h090: rdata <= ctrl;
          12'h094: rdata <= lengths;
          12'h098: rdata <= {completed,12'd0,rejected,err_sync[1],1'b0,pending};
          12'h0a0: rdata <= trims;
          12'h0a4: rdata <= cfr;
          default: rdata <= 0;
        endcase
      end
    end
  end

  ofdm_tx_mimo modem (
    .clk(s_axi_aclk), .rst(ar[2]), .clear_cnt_pulse(1'b0),
    .bram_we(we), .bram_waddr(addr[10:2]), .bram_wdata(data),
    .tx_start_pulse(start), .tx_rate_code(ctrl[5:2]),
    .tx_scram_seed(ctrl[14:8]), .tx_gain_q10(ctrl[27:16]),
    .tx_psdu_len(lengths[11:0]), .tx_busy(busy), .tx_pkt_done_cnt(completed),
    .l_clk(l_clk), .l_rst(lr[2]), .sample_tick(sample_tick),
    .gap_samples(cfg_sync[33:22]), .gain0_q10(cfg_sync[10:0]),
    .gain1_q10(cfg_sync[21:11]), .clip_en(cfg_sync[49]),
    .clip_thresh({1'b0,cfg_sync[48:34]}), .valid(valid), .dac_iq(iq),
    .clip_hit(clips), .underrun(underrun)
  );

  // Hold each output for a complete sample interval. Shift the request
  // alongside the FIFO read, rd_d1 stage, multiplier and 17 CFR stages, including idle.
  reg [19:0] tick_pipe;
  reg [63:0] held;
  always @(posedge l_clk) begin
    if (lr[2]) begin
      tick_pipe <= 0;
      held <= 0;
    end else begin
      tick_pipe <= {tick_pipe[18:0],sample_tick};
      if (tick_pipe[19]) held <= valid ? iq : 64'd0;
    end
  end
  assign {dac_i0,dac_q0,dac_i1,dac_q1} = cfg_sync[50] ? held :
                                            {raw_i0,raw_q0,raw_i1,raw_q1};
endmodule
