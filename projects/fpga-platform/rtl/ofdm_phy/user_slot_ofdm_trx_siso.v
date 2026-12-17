`timescale 1ns/1ps
// PlutoSky fpga-platform user DSP slot (profile: ofdm_trx_siso, VERSION=0x00050002).
// Thin wrapper over user_slot_ofdm_phy enabling Phase D1 on-FPGA ofdm_tx
// IFFT modulator (0x90..0x98 CSRs + asymmetric 0x800..0xFFC TX/RX mailbox)
// and Phase D2 256-QAM 72 Mbps RX out of reset (OFDM_CTRL[12]=1 -> 0x00001901).
module user_slot_ofdm_trx_siso (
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

  (* X_INTERFACE_IGNORE = "true" *) output wire        rx_out_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire        rx_out_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire [15:0] rx_out_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire        rx_out_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) output wire        rx_out_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) output wire [15:0] rx_out_data_q0,

  // TX channel-0 splice (tx_fir_interpolator -> user_slot_0 -> axi_ad9361)
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] tx_in_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        tx_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] tx_in_data_q0,

  (* X_INTERFACE_IGNORE = "true" *) output wire [15:0] tx_out_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire [15:0] tx_out_data_q0
);

  user_slot_ofdm_phy #(
    .VERSION           (32'h00050002),
    .ENABLE_HW_TX      (1'b1),
    .DEFAULT_256QAM_EN (1'b1)
  ) u_core (
    .s_axi_aclk       (s_axi_aclk),
    .s_axi_aresetn    (s_axi_aresetn),
    .s_axi_awaddr     (s_axi_awaddr),
    .s_axi_awvalid    (s_axi_awvalid),
    .s_axi_awready    (s_axi_awready),
    .s_axi_wdata      (s_axi_wdata),
    .s_axi_wstrb      (s_axi_wstrb),
    .s_axi_wvalid     (s_axi_wvalid),
    .s_axi_wready     (s_axi_wready),
    .s_axi_bresp      (s_axi_bresp),
    .s_axi_bvalid     (s_axi_bvalid),
    .s_axi_bready     (s_axi_bready),
    .s_axi_araddr     (s_axi_araddr),
    .s_axi_arvalid    (s_axi_arvalid),
    .s_axi_arready    (s_axi_arready),
    .s_axi_rdata      (s_axi_rdata),
    .s_axi_rresp      (s_axi_rresp),
    .s_axi_rvalid     (s_axi_rvalid),
    .s_axi_rready     (s_axi_rready),
    .l_clk            (l_clk),
    .l_rst            (l_rst),
    .rx_in_valid_i0   (rx_in_valid_i0),
    .rx_in_enable_i0  (rx_in_enable_i0),
    .rx_in_data_i0    (rx_in_data_i0),
    .rx_in_valid_q0   (rx_in_valid_q0),
    .rx_in_enable_q0  (rx_in_enable_q0),
    .rx_in_data_q0    (rx_in_data_q0),
    .rx_out_valid_i0  (rx_out_valid_i0),
    .rx_out_enable_i0 (rx_out_enable_i0),
    .rx_out_data_i0   (rx_out_data_i0),
    .rx_out_valid_q0  (rx_out_valid_q0),
    .rx_out_enable_q0 (rx_out_enable_q0),
    .rx_out_data_q0   (rx_out_data_q0),
    .tx_valid_i0      (tx_valid_i0),
    .tx_enable_i0     (tx_enable_i0),
    .tx_in_data_i0    (tx_in_data_i0),
    .tx_valid_q0      (tx_valid_q0),
    .tx_enable_q0     (tx_enable_q0),
    .tx_in_data_q0    (tx_in_data_q0),
    .tx_out_data_i0   (tx_out_data_i0),
    .tx_out_data_q0   (tx_out_data_q0)
  );

endmodule
