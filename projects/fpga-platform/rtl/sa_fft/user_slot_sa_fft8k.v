`timescale 1ns/1ps
// 8192-point FFT variant of the sa_fft user slot (profile sa_fft8k).
// Same datapath and register map as user_slot_sa_fft with LOG2_N=13 and a
// distinct VERSION; the spectrum banks hold 8192 bins each.
`include "sa_defs.vh"

module user_slot_sa_fft8k (

  // AXI4-Lite slave (sys_cpu_clk = 100 MHz), 128 KiB window
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn, FREQ_HZ 100000000" *)
  input  wire        s_axi_aclk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input  wire        s_axi_aresetn,

  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi AWADDR" *)
  (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 17, FREQ_HZ 100000000" *)
  input  wire [16:0] s_axi_awaddr,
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
  input  wire [16:0] s_axi_araddr,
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

  // AD9361 datapath clock / reset
  (* X_INTERFACE_IGNORE = "true" *) input wire l_clk,
  (* X_INTERFACE_IGNORE = "true" *) input wire l_rst,

  // RX ch0 splice (axi_ad9361 -> slot -> rx_fir_decimator)
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire        rx_in_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) input  wire [15:0] rx_in_data_q0,
  (* X_INTERFACE_IGNORE = "true" *) output wire         rx_out_valid_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire         rx_out_enable_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire  [15:0] rx_out_data_i0,
  (* X_INTERFACE_IGNORE = "true" *) output wire         rx_out_valid_q0,
  (* X_INTERFACE_IGNORE = "true" *) output wire         rx_out_enable_q0,
  (* X_INTERFACE_IGNORE = "true" *) output wire  [15:0] rx_out_data_q0
);

  user_slot_sa_fft #(
    .MAGIC_ID (`SA_SLOT_MAGIC),
    .VERSION  (32'h0001000B),
    .LOG2_N   (13)
  ) u_core (
    .s_axi_aclk(s_axi_aclk),
    .s_axi_aresetn(s_axi_aresetn),
    .s_axi_awaddr(s_axi_awaddr),
    .s_axi_awvalid(s_axi_awvalid),
    .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata),
    .s_axi_wstrb(s_axi_wstrb),
    .s_axi_wvalid(s_axi_wvalid),
    .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp),
    .s_axi_bvalid(s_axi_bvalid),
    .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr),
    .s_axi_arvalid(s_axi_arvalid),
    .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata),
    .s_axi_rresp(s_axi_rresp),
    .s_axi_rvalid(s_axi_rvalid),
    .s_axi_rready(s_axi_rready),
    .l_clk(l_clk),
    .l_rst(l_rst),
    .rx_in_valid_i0(rx_in_valid_i0),
    .rx_in_enable_i0(rx_in_enable_i0),
    .rx_in_data_i0(rx_in_data_i0),
    .rx_in_valid_q0(rx_in_valid_q0),
    .rx_in_enable_q0(rx_in_enable_q0),
    .rx_in_data_q0(rx_in_data_q0),
    .rx_out_valid_i0(rx_out_valid_i0),
    .rx_out_enable_i0(rx_out_enable_i0),
    .rx_out_data_i0(rx_out_data_i0),
    .rx_out_valid_q0(rx_out_valid_q0),
    .rx_out_enable_q0(rx_out_enable_q0),
    .rx_out_data_q0(rx_out_data_q0)
  );
endmodule
