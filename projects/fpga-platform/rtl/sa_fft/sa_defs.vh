`timescale 1ns/1ps
// sa_fft register / frame definitions (v1.0, profile 0x06).
//
// AXI-Lite window is 128 KiB (ADDR_WIDTH = 17) at 0x43C0_0000:
//   0x00000..0x0FFFF : CSR registers
//   0x10000..         : spectrum buffer, bank 0 = 0x10000 + bin*4
//                       bank 1 = 0x18000 + bin*4 (8192 words per bank,
//                       one int16 0.01 dBFS bin per 32-bit word).
// The daemon reads the bank reported by SA_REG_BANK; the PL writes the other
// bank, so a host read never tears an in-progress FFT frame.
`define SA_SLOT_MAGIC   32'h44464531
`define SA_SLOT_VERSION 32'h0001000A
`define SA_SLOT_VERSION8K 32'h0001000B
`define SA_FRAME_MAGIC  32'h53414646

// Register offsets (AXI-Lite byte addresses from 0x43C00000)
`define SA_REG_CTRL        17'h00008
`define SA_REG_STATUS      17'h0000C
`define SA_REG_NCO_FTW     17'h00010
`define SA_REG_DECIM       17'h00014
`define SA_REG_FFT_CFG     17'h00018
`define SA_REG_TRIG_CFG    17'h0001C
`define SA_REG_FS_DEC      17'h00020
`define SA_REG_RBW         17'h00024
`define SA_REG_SPAN        17'h00028
`define SA_REG_PEAK_LEVEL  17'h0002C
`define SA_REG_PEAK_BIN    17'h00030
`define SA_REG_SEQ         17'h00034
`define SA_REG_DROPS       17'h00038
`define SA_REG_BANK        17'h0003C
`define SA_REG_CENTER_LO   17'h00040
`define SA_REG_CENTER_HI   17'h00044
`define SA_REG_FRAME_DIV   17'h00048
`define SA_REG_DETECTOR    17'h0004C
`define SA_REG_TRIG_TS     17'h00050
`define SA_REG_TRACE       17'h00054
`define SA_REG_ZSPAN       17'h00058

`define SA_BUF_BASE        17'h10000
`define SA_BUF_BANK_STRIDE 17'h08000
`define SA_BUF_WORDS_BANK  8192
`define SA_BUF_MAX_BINS    (2*`SA_BUF_WORDS_BANK)
