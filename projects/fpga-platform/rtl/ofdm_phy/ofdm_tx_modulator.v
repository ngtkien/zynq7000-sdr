`timescale 1ns/1ps
// IEEE 802.11a/g + 256-QAM (6..72 Mbps) 100 MHz OFDM TX Baseband Modulator.
// Features:
//   - Asymmetric 512 x 32-bit LE TX PSDU BRAM (AXI write 0x800..0xFFC)
//   - Self-synchronizing IEEE 802.11 scrambler (x^7+x^4+1, seed=0 -> 7'h5D),
//     IEEE 802.11-2020 sec. 17.3.5.5 6-bit tail zeroing, K=7 encoder (133o/171o),
//     R=1/2, 2/3, 3/4 puncturer, 2-step block interleaver (N_CBPS=48..384),
//     Gray constellation mapper (BPSK..256-QAM Q3.12), 4-pilot polarity127 inserter
//   - Reuses ofdm_fft_sdf in conjugate-input / conjugate-output 64-pt IFFT mode
//   - PREAMBLE_320 ROM (STF 16x10 + LTF GI2+T1+T2) in Q3.12 (4096 = 1.0)
//   - Unsigned Q2.10 tx_gain_q10 scaling (1024 = 1.0x), symmetric sat12 [-2047..2047],
//     and 64-entry output skid FIFO feeding u_tx_to_dac_fifo ({is_last, i12, q12})
module ofdm_tx_modulator #(
  parameter integer PAIR_DATA = 0  // Append pilots only when DATA has odd length.
) (
  input  wire        clk,
  input  wire        rst,
  input  wire        clear_cnt_pulse,

  // TX PSDU Mailbox BRAM write port (0x800..0xFFC in s_axi_aclk domain)
  input  wire [3:0]  bram_we,
  input  wire [8:0]  bram_waddr,
  input  wire [31:0] bram_wdata,

  // Control & launch (s_axi_aclk domain)
  input  wire        tx_start_pulse,
  input  wire [3:0]  tx_rate_code,
  input  wire [6:0]  tx_scram_seed,
  input  wire [11:0] tx_gain_q10,
  input  wire [11:0] tx_psdu_len,

  // Drain completion toggle from l_clk domain (unsynchronized; 2-FF synced here)
  input  wire        tx_done_tog_lclk,

  // Output to u_tx_to_dac_fifo ({is_last, sat12_i[11:0], sat12_q[11:0]})
  output wire        out_fifo_wr_en,
  output wire [24:0] out_fifo_wr_data,
  input  wire        out_fifo_wr_full,

  // Status telemetry (s_axi_aclk domain)
  output wire        tx_busy,
  output wire        tx_fifo_afull,
  output reg  [15:0] tx_pkt_done_cnt
);

  localparam [1:0] R_HALF = 2'd0;
  localparam [1:0] R_23   = 2'd1;
  localparam [1:0] R_34   = 2'd2;

  localparam [1:0] ENC_IDLE      = 2'd0;
  localparam [1:0] ENC_LSIG      = 2'd1;
  localparam [1:0] ENC_DATA      = 2'd2;
  localparam [1:0] ENC_WAIT_BANK = 2'd3;

  localparam [1:0] TXF_IDLE      = 2'd0;
  localparam [1:0] TXF_PREAMBLE  = 2'd1;
  localparam [1:0] TXF_WAIT_SYM  = 2'd2;
  localparam [1:0] TXF_IFFT_FEED = 2'd3;

  // -------------------------------------------------------------------------
  // 1. 512 x 32-bit LE TX PSDU BRAM (Port A write from AXI, Port B sync read)
  // -------------------------------------------------------------------------
  (* ram_style = "block" *) reg [31:0] tx_psdu_bram [0:511];
  reg        psdu_rd_en;
  reg [8:0]  psdu_rd_addr;
  reg [31:0] psdu_rd_word;

  always @(posedge clk) begin
    if (bram_we[0]) tx_psdu_bram[bram_waddr][7:0]   <= bram_wdata[7:0];
    if (bram_we[1]) tx_psdu_bram[bram_waddr][15:8]  <= bram_wdata[15:8];
    if (bram_we[2]) tx_psdu_bram[bram_waddr][23:16] <= bram_wdata[23:16];
    if (bram_we[3]) tx_psdu_bram[bram_waddr][31:24] <= bram_wdata[31:24];
  end

  always @(posedge clk) begin
    if (psdu_rd_en) begin
      psdu_rd_word <= tx_psdu_bram[psdu_rd_addr];
    end
  end

  // -------------------------------------------------------------------------
  // 2. Preamble ROM (Q3.12, 4096 = 1.0), Pilot Polarity, Interleaver & Mapper
  // -------------------------------------------------------------------------
  function [31:0] stf16_q12;
    input [3:0] idx;
    begin
      case (idx)
        4'd0:  stf16_q12 = {16'sd188,  16'sd188};
        4'd1:  stf16_q12 = {-16'sd542, 16'sd10};
        4'd2:  stf16_q12 = {-16'sd55,  -16'sd322};
        4'd3:  stf16_q12 = {16'sd585,  -16'sd52};
        4'd4:  stf16_q12 = {16'sd377,  16'sd0};
        4'd5:  stf16_q12 = {16'sd585,  -16'sd52};
        4'd6:  stf16_q12 = {-16'sd55,  -16'sd322};
        4'd7:  stf16_q12 = {-16'sd542, 16'sd10};
        4'd8:  stf16_q12 = {16'sd188,  16'sd188};
        4'd9:  stf16_q12 = {16'sd10,   -16'sd542};
        4'd10: stf16_q12 = {-16'sd322, -16'sd55};
        4'd11: stf16_q12 = {-16'sd52,  16'sd585};
        4'd12: stf16_q12 = {16'sd0,    16'sd377};
        4'd13: stf16_q12 = {-16'sd52,  16'sd585};
        4'd14: stf16_q12 = {-16'sd322, -16'sd55};
        default: stf16_q12 = {16'sd10, -16'sd542};
      endcase
    end
  endfunction

  function [31:0] ltf64_q12;
    input [5:0] idx;
    begin
      case (idx)
        6'd0:  ltf64_q12 = {16'sd640,  16'sd0};
        6'd1:  ltf64_q12 = {-16'sd21,  -16'sd493};
        6'd2:  ltf64_q12 = {16'sd163,  -16'sd455};
        6'd3:  ltf64_q12 = {16'sd397,  16'sd339};
        6'd4:  ltf64_q12 = {16'sd86,   16'sd114};
        6'd5:  ltf64_q12 = {16'sd245,  -16'sd359};
        6'd6:  ltf64_q12 = {-16'sd472, -16'sd226};
        6'd7:  ltf64_q12 = {-16'sd157, -16'sd435};
        6'd8:  ltf64_q12 = {16'sd400,  -16'sd106};
        6'd9:  ltf64_q12 = {16'sd218,  16'sd17};
        6'd10: ltf64_q12 = {16'sd4,    -16'sd471};
        6'd11: ltf64_q12 = {-16'sd560, -16'sd194};
        6'd12: ltf64_q12 = {16'sd100,  -16'sd240};
        6'd13: ltf64_q12 = {16'sd240,  -16'sd61};
        6'd14: ltf64_q12 = {-16'sd92,  16'sd658};
        6'd15: ltf64_q12 = {16'sd488,  -16'sd17};
        6'd16: ltf64_q12 = {16'sd256,  -16'sd256};
        6'd17: ltf64_q12 = {16'sd151,  16'sd403};
        6'd18: ltf64_q12 = {-16'sd234, 16'sd161};
        6'd19: ltf64_q12 = {-16'sd538, 16'sd267};
        6'd20: ltf64_q12 = {16'sd337,  16'sd378};
        6'd21: ltf64_q12 = {16'sd285,  16'sd58};
        6'd22: ltf64_q12 = {-16'sd247, 16'sd333};
        6'd23: ltf64_q12 = {-16'sd231, -16'sd89};
        6'd24: ltf64_q12 = {-16'sd144, -16'sd618};
        6'd25: ltf64_q12 = {-16'sd499, -16'sd68};
        6'd26: ltf64_q12 = {-16'sd522, -16'sd84};
        6'd27: ltf64_q12 = {16'sd308,  -16'sd303};
        6'd28: ltf64_q12 = {-16'sd11,  16'sd220};
        6'd29: ltf64_q12 = {-16'sd376, 16'sd472};
        6'd30: ltf64_q12 = {16'sd376,  16'sd434};
        6'd31: ltf64_q12 = {16'sd50,   16'sd400};
        6'd32: ltf64_q12 = {-16'sd640, 16'sd0};
        6'd33: ltf64_q12 = {16'sd50,   -16'sd400};
        6'd34: ltf64_q12 = {16'sd376,  -16'sd434};
        6'd35: ltf64_q12 = {-16'sd376, -16'sd472};
        6'd36: ltf64_q12 = {-16'sd11,  -16'sd220};
        6'd37: ltf64_q12 = {16'sd308,  16'sd303};
        6'd38: ltf64_q12 = {-16'sd522, 16'sd84};
        6'd39: ltf64_q12 = {-16'sd499, 16'sd68};
        6'd40: ltf64_q12 = {-16'sd144, 16'sd618};
        6'd41: ltf64_q12 = {-16'sd231, 16'sd89};
        6'd42: ltf64_q12 = {-16'sd247, -16'sd333};
        6'd43: ltf64_q12 = {16'sd285,  -16'sd58};
        6'd44: ltf64_q12 = {16'sd337,  -16'sd378};
        6'd45: ltf64_q12 = {-16'sd538, -16'sd267};
        6'd46: ltf64_q12 = {-16'sd234, -16'sd161};
        6'd47: ltf64_q12 = {16'sd151,  -16'sd403};
        6'd48: ltf64_q12 = {16'sd256,  16'sd256};
        6'd49: ltf64_q12 = {16'sd488,  16'sd17};
        6'd50: ltf64_q12 = {-16'sd92,  -16'sd658};
        6'd51: ltf64_q12 = {16'sd240,  16'sd61};
        6'd52: ltf64_q12 = {16'sd100,  16'sd240};
        6'd53: ltf64_q12 = {-16'sd560, 16'sd194};
        6'd54: ltf64_q12 = {16'sd4,    16'sd471};
        6'd55: ltf64_q12 = {16'sd218,  -16'sd17};
        6'd56: ltf64_q12 = {16'sd400,  16'sd106};
        6'd57: ltf64_q12 = {-16'sd157, 16'sd435};
        6'd58: ltf64_q12 = {-16'sd472, 16'sd226};
        6'd59: ltf64_q12 = {16'sd245,  16'sd359};
        6'd60: ltf64_q12 = {16'sd86,   -16'sd114};
        6'd61: ltf64_q12 = {16'sd397,  -16'sd339};
        6'd62: ltf64_q12 = {16'sd163,  16'sd455};
        default: ltf64_q12 = {-16'sd21, 16'sd493};
      endcase
    end
  endfunction

  // IEEE 802.11 127-entry pilot polarity (+1 -> 1, -1 -> 0)
  localparam [126:0] PILOT_POL_VEC = 127'b0000000111000100111010110100000101010111101001000011000110101001100111110010010100010111001101110111111011011001011000010001111;

  function [4:0] mod3_5b;
    input [4:0] v;
    begin
      if (v >= 5'd15)      mod3_5b = v - 5'd15;
      else if (v >= 5'd12) mod3_5b = v - 5'd12;
      else if (v >= 5'd9)  mod3_5b = v - 5'd9;
      else if (v >= 5'd6)  mod3_5b = v - 5'd6;
      else if (v >= 5'd3)  mod3_5b = v - 5'd3;
      else                 mod3_5b = v;
    end
  endfunction

  function [4:0] mod3_6b;
    input [5:0] v;
    begin
      if (v >= 6'd33)      mod3_6b = v - 6'd33;
      else if (v >= 6'd30) mod3_6b = v - 6'd30;
      else if (v >= 6'd27) mod3_6b = v - 6'd27;
      else if (v >= 6'd24) mod3_6b = v - 6'd24;
      else if (v >= 6'd21) mod3_6b = v - 6'd21;
      else if (v >= 6'd18) mod3_6b = v - 6'd18;
      else if (v >= 6'd15) mod3_6b = v - 6'd15;
      else if (v >= 6'd12) mod3_6b = v - 6'd12;
      else if (v >= 6'd9)  mod3_6b = v - 6'd9;
      else if (v >= 6'd6)  mod3_6b = v - 6'd6;
      else if (v >= 6'd3)  mod3_6b = v - 6'd3;
      else                 mod3_6b = v[4:0];
    end
  endfunction

  function [8:0] interleave_j;
    input [8:0] k;
    input [3:0] nbpsc;
    reg [3:0] km16;
    reg [4:0] kd16;
    reg [8:0] i_val;
    reg [4:0] m3_a, m3_b;
    reg [1:0] m4_adj;
    begin
      km16 = k[3:0];
      kd16 = k[8:4];
      case (nbpsc)
        4'd1:    interleave_j = ({5'd0, km16} * 9'd3) + {4'd0, kd16};
        4'd2:    interleave_j = ({5'd0, km16} * 9'd6) + {4'd0, kd16};
        4'd4: begin
          i_val        = ({5'd0, km16} * 9'd12) + {4'd0, kd16};
          interleave_j = {i_val[8:1], i_val[0] ^ km16[0]};
        end
        4'd6: begin
          i_val        = ({5'd0, km16} * 9'd18) + {4'd0, kd16};
          m3_a         = mod3_5b(kd16);
          m3_b         = mod3_6b({1'b0, kd16} + 6'd18 - {2'd0, km16});
          interleave_j = i_val - {4'd0, m3_a} + {4'd0, m3_b};
        end
        default: begin // 4'd8: N_CBPS=384, s=4
          i_val        = ({5'd0, km16} * 9'd24) + {4'd0, kd16};
          m4_adj       = kd16[1:0] - km16[1:0];
          interleave_j = {i_val[8:2], m4_adj};
        end
      endcase
    end
  endfunction

  function [8:0] j_to_sc_bit; // {sc[5:0], bit[2:0]}
    input [8:0] j;
    input [3:0] nbpsc;
    reg [7:0]  jd2;
    reg [14:0] mul171;
    reg [5:0]  q3;
    reg [1:0]  r3;
    begin
      case (nbpsc)
        4'd1: j_to_sc_bit = {j[5:0], 3'd0};
        4'd2: j_to_sc_bit = {j[6:1], 2'd0, j[0]};
        4'd4: j_to_sc_bit = {j[7:2], 1'b0, j[1:0]};
        4'd6: begin
          jd2    = j[8:1];
          mul171 = {7'd0, jd2} * 15'd171;
          q3     = mul171[14:9];
          r3     = jd2 - ({2'd0, q3} * 8'd3);
          j_to_sc_bit = {q3, ({1'b0, r3} << 1) | {2'd0, j[0]}};
        end
        default: j_to_sc_bit = j;
      endcase
    end
  endfunction

  function signed [15:0] pam16_q12;
    input [3:0] idx; // {b0, b1, b2, b3} MSB-first
    begin
      case (idx)
        4'd0:  pam16_q12 = -16'sd4712; // -15
        4'd1:  pam16_q12 = -16'sd4084; // -13
        4'd2:  pam16_q12 = -16'sd2827; // -9
        4'd3:  pam16_q12 = -16'sd3456; // -11
        4'd4:  pam16_q12 = -16'sd314;  // -1
        4'd5:  pam16_q12 = -16'sd943;  // -3
        4'd6:  pam16_q12 = -16'sd2199; // -7
        4'd7:  pam16_q12 = -16'sd1571; // -5
        4'd8:  pam16_q12 =  16'sd4712; // +15
        4'd9:  pam16_q12 =  16'sd4084; // +13
        4'd10: pam16_q12 =  16'sd2827; // +9
        4'd11: pam16_q12 =  16'sd3456; // +11
        4'd12: pam16_q12 =  16'sd314;  // +1
        4'd13: pam16_q12 =  16'sd943;  // +3
        4'd14: pam16_q12 =  16'sd2199; // +7
        default: pam16_q12 = 16'sd1571; // +5
      endcase
    end
  endfunction

  function [31:0] map_const_q12;
    input [7:0] bits;
    input [3:0] nbpsc;
    reg signed [15:0] xi, xq;
    begin
      xi = 16'sd0;
      xq = 16'sd0;
      case (nbpsc)
        4'd1: begin // BPSK
          xi = bits[0] ? 16'sd4096 : -16'sd4096;
          xq = 16'sd0;
        end
        4'd2: begin // QPSK
          xi = bits[0] ? 16'sd2896 : -16'sd2896;
          xq = bits[1] ? 16'sd2896 : -16'sd2896;
        end
        4'd4: begin // 16-QAM: I={b0,b1}, Q={b2,b3}
          case ({bits[0], bits[1]})
            2'b00: xi = -16'sd3886;
            2'b01: xi = -16'sd1295;
            2'b10: xi =  16'sd3886;
            2'b11: xi =  16'sd1295;
          endcase
          case ({bits[2], bits[3]})
            2'b00: xq = -16'sd3886;
            2'b01: xq = -16'sd1295;
            2'b10: xq =  16'sd3886;
            2'b11: xq =  16'sd1295;
          endcase
        end
        4'd6: begin // 64-QAM: I={b0,b1,b2}, Q={b3,b4,b5}
          case ({bits[0], bits[1], bits[2]})
            3'b000: xi = -16'sd4424;
            3'b001: xi = -16'sd3160;
            3'b010: xi = -16'sd632;
            3'b011: xi = -16'sd1896;
            3'b100: xi =  16'sd4424;
            3'b101: xi =  16'sd3160;
            3'b110: xi =  16'sd632;
            3'b111: xi =  16'sd1896;
          endcase
          case ({bits[3], bits[4], bits[5]})
            3'b000: xq = -16'sd4424;
            3'b001: xq = -16'sd3160;
            3'b010: xq = -16'sd632;
            3'b011: xq = -16'sd1896;
            3'b100: xq =  16'sd4424;
            3'b101: xq =  16'sd3160;
            3'b110: xq =  16'sd632;
            3'b111: xq =  16'sd1896;
          endcase
        end
        default: begin // 4'd8: 256-QAM: I={b0..b3}, Q={b4..b7}
          xi = pam16_q12({bits[0], bits[1], bits[2], bits[3]});
          xq = pam16_q12({bits[4], bits[5], bits[6], bits[7]});
        end
      endcase
      map_const_q12 = {xi, xq};
    end
  endfunction

  // -------------------------------------------------------------------------
  // 3. Launch, Packet Latches, and CDC Done Handshake
  // -------------------------------------------------------------------------
  reg         tx_mod_active;
  reg         tx_drain_pending;
  reg         tx_pkt_launch_tog;
  (* ASYNC_REG = "TRUE" *) reg axi_done_sync1_r;
  (* ASYNC_REG = "TRUE" *) reg axi_done_sync2_r;

  assign tx_busy = tx_mod_active || tx_drain_pending;

  reg  [3:0]  lat_rate_code;
  reg  [11:0] lat_psdu_len;
  reg  [6:0]  lat_seed;
  reg  [11:0] lat_gain_q10;
  reg  [3:0]  lat_nbpsc;
  reg  [1:0]  lat_rmode;
  reg  [8:0]  lat_ndbps;
  reg  [15:0] lat_total_info_bits;
  reg  [23:0] lsig_word;

  wire launch_ok_w = tx_start_pulse && !tx_busy &&
                     (tx_psdu_len >= 12'd4) && (tx_psdu_len <= 12'd2044);

  reg  [3:0]  dec_nbpsc_w;
  reg  [1:0]  dec_rmode_w;
  reg  [8:0]  dec_ndbps_w;
  always @(*) begin
    case (tx_rate_code)
      4'hB: begin dec_nbpsc_w = 4'd1; dec_rmode_w = R_HALF; dec_ndbps_w = 9'd24;  end
      4'hF: begin dec_nbpsc_w = 4'd1; dec_rmode_w = R_34;   dec_ndbps_w = 9'd36;  end
      4'hA: begin dec_nbpsc_w = 4'd2; dec_rmode_w = R_HALF; dec_ndbps_w = 9'd48;  end
      4'hE: begin dec_nbpsc_w = 4'd2; dec_rmode_w = R_34;   dec_ndbps_w = 9'd72;  end
      4'h9: begin dec_nbpsc_w = 4'd4; dec_rmode_w = R_HALF; dec_ndbps_w = 9'd96;  end
      4'hD: begin dec_nbpsc_w = 4'd4; dec_rmode_w = R_34;   dec_ndbps_w = 9'd144; end
      4'h8: begin dec_nbpsc_w = 4'd6; dec_rmode_w = R_23;   dec_ndbps_w = 9'd192; end
      4'hC: begin dec_nbpsc_w = 4'd6; dec_rmode_w = R_34;   dec_ndbps_w = 9'd216; end
      4'h5: begin dec_nbpsc_w = 4'd8; dec_rmode_w = R_34;   dec_ndbps_w = 9'd288; end
      default: begin dec_nbpsc_w = 4'd1; dec_rmode_w = R_HALF; dec_ndbps_w = 9'd24; end
    endcase
  end

  // -------------------------------------------------------------------------
  // 4. Ping-Pong Symbol Bit RAMs (8x 128x1) + Serialized Encoder/Interleaver
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg sym_ram_b0 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b1 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b2 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b3 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b4 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b5 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b6 [0:127];
  (* ram_style = "distributed" *) reg sym_ram_b7 [0:127];
  reg         bank_full    [0:1];
  reg         bank_is_lsig [0:1];
  reg         bank_is_last [0:1];
  reg         enc_bank;
  reg         ifft_bank;

  reg  [1:0]  enc_state;
  reg  [15:0] enc_u_idx;
  reg  [8:0]  sym_u_cnt;
  reg  [8:0]  sym_bit_k;
  reg  [5:0]  conv_sr;
  reg  [6:0]  scram_sr;
  reg  [1:0]  punc_ph;

  reg         psdu_rd_d1, psdu_rd_d2;
  reg  [31:0] cur_psdu_word;
  reg  [31:0] next_psdu_word;

  wire [15:0] psdu_bit_end_w = 16'd16 + {1'b0, lat_psdu_len, 3'b000};
  wire [15:0] u_data_idx_w   = enc_u_idx - 16'd16;
  wire [4:0]  word_bit_pos_w = u_data_idx_w[4:0];
  wire        raw_u_bit_w    = (enc_u_idx < 16'd16) ? 1'b0 :
                               ((enc_u_idx < psdu_bit_end_w) ? cur_psdu_word[word_bit_pos_w] : 1'b0);
  wire        scram_fb_w     = scram_sr[6] ^ scram_sr[3];
  wire        scr_bit_w      = raw_u_bit_w ^ scram_fb_w;
  wire        is_tail_bit_w  = (enc_u_idx >= psdu_bit_end_w) && (enc_u_idx < (psdu_bit_end_w + 16'd6));
  wire        enc_in_bit_w   = (enc_state == ENC_LSIG) ? lsig_word[enc_u_idx[4:0]] :
                               (is_tail_bit_w ? 1'b0 : scr_bit_w);

  wire [6:0]  conv_reg7_w    = {enc_in_bit_w, conv_sr};
  wire        conv_a_w       = ^(conv_reg7_w & 7'o133);
  wire        conv_b_w       = ^(conv_reg7_w & 7'o171);

  reg         w0_en_w, w1_en_w, w0_bit_w, w1_bit_w;
  reg  [8:0]  k0_w, k1_w, next_bit_k_w;
  reg  [1:0]  next_punc_ph_w;
  always @(*) begin
    w0_en_w        = 1'b0;
    w1_en_w        = 1'b0;
    w0_bit_w       = 1'b0;
    w1_bit_w       = 1'b0;
    k0_w           = sym_bit_k;
    k1_w           = sym_bit_k + 9'd1;
    next_bit_k_w   = sym_bit_k;
    next_punc_ph_w = punc_ph;

    if (enc_state == ENC_LSIG || lat_rmode == R_HALF) begin
      w0_en_w      = 1'b1;
      w1_en_w      = 1'b1;
      w0_bit_w     = conv_a_w;
      w1_bit_w     = conv_b_w;
      next_bit_k_w = sym_bit_k + 9'd2;
    end else if (lat_rmode == R_23) begin
      if (punc_ph == 2'd0) begin
        w0_en_w        = 1'b1;
        w1_en_w        = 1'b1;
        w0_bit_w       = conv_a_w;
        w1_bit_w       = conv_b_w;
        next_bit_k_w   = sym_bit_k + 9'd2;
        next_punc_ph_w = 2'd1;
      end else begin
        w0_en_w        = 1'b1;
        w0_bit_w       = conv_a_w;
        next_bit_k_w   = sym_bit_k + 9'd1;
        next_punc_ph_w = 2'd0;
      end
    end else begin // R_34
      if (punc_ph == 2'd0) begin
        w0_en_w        = 1'b1;
        w1_en_w        = 1'b1;
        w0_bit_w       = conv_a_w;
        w1_bit_w       = conv_b_w;
        next_bit_k_w   = sym_bit_k + 9'd2;
        next_punc_ph_w = 2'd1;
      end else if (punc_ph == 2'd1) begin
        w0_en_w        = 1'b1;
        w0_bit_w       = conv_a_w;
        next_bit_k_w   = sym_bit_k + 9'd1;
        next_punc_ph_w = 2'd2;
      end else begin
        w0_en_w        = 1'b1;
        w0_bit_w       = conv_b_w;
        next_bit_k_w   = sym_bit_k + 9'd1;
        next_punc_ph_w = 2'd0;
      end
    end
  end

  reg         enc_pending_b1;
  reg         saved_b1_bit;
  reg  [8:0]  saved_b1_k;

  reg        p0_en_r;
  reg        p0_bank_r;
  reg  [3:0] p0_nbpsc_r;
  reg  [8:0] p0_j_r;
  reg        p0_bit_r;
  reg        p0_commit_r;
  reg        p0_lsig_r;
  reg        p0_last_r;

  reg        wr_pipe_en_r;
  reg        wr_pipe_bank_r;
  reg  [5:0] wr_pipe_sc_r;
  reg  [2:0] wr_pipe_b_r;
  reg        wr_pipe_bit_r;
  reg        wr_pipe_commit_r;
  reg        wr_pipe_lsig_r;
  reg        wr_pipe_last_r;

  wire [3:0] enc_nbpsc_w   = (enc_state == ENC_LSIG) ? 4'd1 : lat_nbpsc;
  wire       wr_en_w       = (enc_state == ENC_LSIG) || (enc_state == ENC_DATA);
  wire [8:0] wr_k_w        = enc_pending_b1 ? saved_b1_k   : k0_w;
  wire       wr_bit_w      = enc_pending_b1 ? saved_b1_bit : w0_bit_w;
  wire [8:0] wr_j_w        = interleave_j(wr_k_w, enc_nbpsc_w);
  wire [8:0] wr_sb_w       = j_to_sc_bit(p0_j_r, p0_nbpsc_r);
  wire [5:0] wr_sc_w       = wr_sb_w[8:3];
  wire [2:0] wr_b_w        = wr_sb_w[2:0];
  wire [6:0] wr_ram_addr_w = {wr_pipe_bank_r, wr_pipe_sc_r};

  // -------------------------------------------------------------------------
  // 5. Preamble + IFFT Feeder + 64-pt Inverse SDF FFT + Ping-Pong CP Buffer
  // -------------------------------------------------------------------------
  reg  [1:0]  txf_state;
  reg  [8:0]  pre_idx;
  reg  [6:0]  pilot_idx;
  reg  [5:0]  bin_cnt;
  reg         cur_sym_is_lsig;
  reg         cur_sym_is_last;
  reg         pad_pending, cur_pad;
  // L-SIG uses bank 0. Odd numbered DATA symbols therefore use bank 1.
  wire need_pad = PAIR_DATA && !pad_pending && ifft_bank && bank_is_last[ifft_bank];
  wire final_symbol = pad_pending || (bank_is_last[ifft_bank] && !need_pad);
  reg         cur_pol_pos;
  reg  [1:0]  fft_sym_in_flight;
  reg  [3:0]  sym_tag_last_q;
  reg  [1:0]  sym_tag_wr;
  reg  [1:0]  sym_tag_rd;

  reg                fft_sym_start_r;
  reg                fft_in_valid_r;
  reg  signed [15:0] fft_in_i_r;
  reg  signed [15:0] fft_in_q_r;

  wire               fft_out_valid_w;
  wire               fft_out_sym_first_w;
  wire        [5:0]  fft_out_bin_idx_w;
  wire signed [15:0] fft_out_i_w;
  wire signed [15:0] fft_out_q_w;

  ofdm_fft_sdf #(
    .LOG2_N (6),
    .WIDTH  (16)
  ) u_tx_fft (
    .clk           (clk),
    .rst           (rst),
    .sym_start     (fft_sym_start_r),
    .in_valid      (fft_in_valid_r),
    .in_i          (fft_in_i_r),
    .in_q          (fft_in_q_r),
    .out_valid     (fft_out_valid_w),
    .out_sym_first (fft_out_sym_first_w),
    .out_bin_idx   (fft_out_bin_idx_w),
    .out_i         (fft_out_i_w),
    .out_q         (fft_out_q_w)
  );

  // Ping-pong 2 x 64 x 32-bit IFFT time-domain output buffer for CP prepend
  (* ram_style = "block" *) reg [31:0] cp_buf [0:127];
  reg        cp_wr_bank;
  reg        cp_rd_bank;
  reg        cp_bank_full [0:1];
  reg        cp_bank_last [0:1];
  reg        cp_rd_active;
  reg  [6:0] cp_rd_cnt;
  reg [31:0] cp_rd_word_r;
  reg        cp_rd_v_r;
  reg        cp_rd_last_r;
  initial cp_rd_word_r = 32'd0;

  wire [5:0] cp_rd_idx_w   = (cp_rd_cnt < 7'd16) ? (cp_rd_cnt[3:0] + 6'd48) : (cp_rd_cnt[5:0] - 6'd16);

  // Subcarrier mapping for bin_cnt (0..63)
  reg        bin_is_data_w;
  reg        bin_is_pilot_w;
  reg        bin_pilot_neg_w;
  reg  [5:0] bin_data_sc_w;
  always @(*) begin
    bin_is_data_w   = 1'b0;
    bin_is_pilot_w  = 1'b0;
    bin_pilot_neg_w = 1'b0;
    bin_data_sc_w   = 6'd0;
    if (bin_cnt >= 6'd1 && bin_cnt <= 6'd6) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt + 6'd23; // sc +1..+6 -> idx 24..29
    end else if (bin_cnt == 6'd7) begin
      bin_is_pilot_w = 1'b1;
    end else if (bin_cnt >= 6'd8 && bin_cnt <= 6'd20) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt + 6'd22; // sc +8..+20 -> idx 30..42
    end else if (bin_cnt == 6'd21) begin
      bin_is_pilot_w  = 1'b1;
      bin_pilot_neg_w = 1'b1;          // sc +21 has base -1
    end else if (bin_cnt >= 6'd22 && bin_cnt <= 6'd26) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt + 6'd21; // sc +22..+26 -> idx 43..47
    end else if (bin_cnt >= 6'd38 && bin_cnt <= 6'd42) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt - 6'd38; // sc -26..-22 -> idx 0..4
    end else if (bin_cnt == 6'd43) begin
      bin_is_pilot_w = 1'b1;           // sc -21
    end else if (bin_cnt >= 6'd44 && bin_cnt <= 6'd56) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt - 6'd39; // sc -20..-8 -> idx 5..17
    end else if (bin_cnt == 6'd57) begin
      bin_is_pilot_w = 1'b1;           // sc -7
    end else if (bin_cnt >= 6'd58) begin
      bin_is_data_w = 1'b1;
      bin_data_sc_w = bin_cnt - 6'd40; // sc -6..-1 -> idx 18..23
    end
  end

  wire [6:0]  rd_ram_addr_w  = {ifft_bank, bin_data_sc_w};
  wire [7:0]  feed_sc_bits_w = {
    sym_ram_b7[rd_ram_addr_w], sym_ram_b6[rd_ram_addr_w],
    sym_ram_b5[rd_ram_addr_w], sym_ram_b4[rd_ram_addr_w],
    sym_ram_b3[rd_ram_addr_w], sym_ram_b2[rd_ram_addr_w],
    sym_ram_b1[rd_ram_addr_w], sym_ram_b0[rd_ram_addr_w]
  };
  wire [31:0] feed_data_iq_w = map_const_q12(feed_sc_bits_w, cur_sym_is_lsig ? 4'd1 : lat_nbpsc);
  wire signed [15:0] pilot_val_w = (cur_pol_pos ^ bin_pilot_neg_w) ? 16'sd4096 : -16'sd4096;
  wire signed [15:0] feed_x_i_w  = (bin_is_data_w && !cur_pad) ? $signed(feed_data_iq_w[31:16]) :
                                   (bin_is_pilot_w ? pilot_val_w : 16'sd0);
  wire signed [15:0] feed_x_q_w  = (bin_is_data_w && !cur_pad) ? $signed(feed_data_iq_w[15:0])  : 16'sd0;

  // -------------------------------------------------------------------------
  // 6. Gain Scaling (Q2.10), sat12 [-2047..2047], and 64-entry Output Skid
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [24:0] skid_mem [0:63];
  reg  [5:0]  skid_wr_ptr;
  reg  [5:0]  skid_rd_ptr;
  reg  [6:0]  skid_count;

  wire        cp_rd_issue_w = cp_rd_active && (skid_count < 7'd54);
  assign tx_fifo_afull = (skid_count >= 7'd40) || out_fifo_wr_full;

  reg                gain_in_v;
  reg                gain_in_last;
  reg  signed [15:0] gain_in_i, gain_in_q;

  reg                g1_v, g1_last;
  reg  signed [28:0] g1_prod_i, g1_prod_q;

  wire signed [28:0] g1_rnd_i_w = (g1_prod_i + 29'sd512) >>> 10;
  wire signed [28:0] g1_rnd_q_w = (g1_prod_q + 29'sd512) >>> 10;

  function signed [11:0] sat12_sym;
    input signed [28:0] v;
    begin
      if (v > 29'sd2047)       sat12_sym =  12'sd2047;
      else if (v < -29'sd2047) sat12_sym = -12'sd2047;
      else                     sat12_sym =  v[11:0];
    end
  endfunction

  reg         g2_v, g2_last;
  reg  [11:0] g2_i12, g2_q12;

  wire        skid_full_w     = (skid_count == 7'd64);
  wire        skid_empty_w    = (skid_count == 7'd0);
  wire        skid_wr_fire_w  = g2_v && !skid_full_w;
  wire        skid_pop_fire_w = !skid_empty_w && !out_fifo_wr_full;
  wire [24:0] skid_rd_data_w  = skid_mem[skid_rd_ptr];

  assign out_fifo_wr_en   = skid_pop_fire_w;
  assign out_fifo_wr_data = skid_rd_data_w;

  always @(posedge clk) begin
    if (wr_pipe_en_r) begin
      case (wr_pipe_b_r)
        3'd0: sym_ram_b0[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd1: sym_ram_b1[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd2: sym_ram_b2[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd3: sym_ram_b3[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd4: sym_ram_b4[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd5: sym_ram_b5[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd6: sym_ram_b6[wr_ram_addr_w] <= wr_pipe_bit_r;
        3'd7: sym_ram_b7[wr_ram_addr_w] <= wr_pipe_bit_r;
      endcase
    end
    if (fft_out_valid_w) begin
      cp_buf[{cp_wr_bank, fft_out_bin_idx_w}] <= {fft_out_i_w, -fft_out_q_w}; // conj(FFT(conj(X)))
    end
    if (cp_rd_issue_w) begin
      cp_rd_word_r <= cp_buf[{cp_rd_bank, cp_rd_idx_w}];
    end
    if (skid_wr_fire_w) begin
      skid_mem[skid_wr_ptr] <= {g2_last, g2_i12, g2_q12};
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      tx_mod_active       <= 1'b0;
      tx_drain_pending    <= 1'b0;
      tx_pkt_launch_tog   <= 1'b0;
      axi_done_sync1_r    <= 1'b0;
      axi_done_sync2_r    <= 1'b0;
      tx_pkt_done_cnt     <= 16'd0;

      lat_rate_code       <= 4'h9;
      lat_psdu_len        <= 12'd64;
      lat_seed            <= 7'h5D;
      lat_gain_q10        <= 12'd1024;
      lat_nbpsc           <= 4'd4;
      lat_rmode           <= R_HALF;
      lat_ndbps           <= 9'd96;
      lat_total_info_bits <= 16'd0;
      lsig_word           <= 24'd0;

      bank_full[0]        <= 1'b0; bank_full[1]    <= 1'b0;
      bank_is_lsig[0]     <= 1'b0; bank_is_lsig[1] <= 1'b0;
      bank_is_last[0]     <= 1'b0; bank_is_last[1] <= 1'b0;
      enc_bank            <= 1'b0;
      ifft_bank           <= 1'b0;
      enc_pending_b1      <= 1'b0;
      saved_b1_bit        <= 1'b0;
      saved_b1_k          <= 9'd0;
      p0_en_r             <= 1'b0;
      p0_bank_r           <= 1'b0;
      p0_nbpsc_r          <= 4'd1;
      p0_j_r              <= 9'd0;
      p0_bit_r            <= 1'b0;
      p0_commit_r         <= 1'b0;
      p0_lsig_r           <= 1'b0;
      p0_last_r           <= 1'b0;
      wr_pipe_en_r        <= 1'b0;
      wr_pipe_bank_r      <= 1'b0;
      wr_pipe_sc_r        <= 6'd0;
      wr_pipe_b_r         <= 3'd0;
      wr_pipe_bit_r       <= 1'b0;
      wr_pipe_commit_r    <= 1'b0;
      wr_pipe_lsig_r      <= 1'b0;
      wr_pipe_last_r      <= 1'b0;

      enc_state           <= ENC_IDLE;
      enc_u_idx           <= 16'd0;
      sym_u_cnt           <= 9'd0;
      sym_bit_k           <= 9'd0;
      conv_sr             <= 6'd0;
      scram_sr            <= 7'h5D;
      punc_ph             <= 2'd0;
      psdu_rd_en          <= 1'b0;
      psdu_rd_addr        <= 9'd0;
      psdu_rd_d1          <= 1'b0;
      psdu_rd_d2          <= 1'b0;
      cur_psdu_word       <= 32'd0;
      next_psdu_word      <= 32'd0;

      txf_state           <= TXF_IDLE;
      pre_idx             <= 9'd0;
      pilot_idx           <= 7'd0;
      bin_cnt             <= 6'd0;
      cur_sym_is_lsig     <= 1'b0;
      cur_sym_is_last     <= 1'b0;
      pad_pending         <= 1'b0;
      cur_pad             <= 1'b0;
      cur_pol_pos         <= 1'b1;
      fft_sym_in_flight   <= 2'd0;
      sym_tag_last_q      <= 4'd0;
      sym_tag_wr          <= 2'd0;
      sym_tag_rd          <= 2'd0;

      fft_sym_start_r     <= 1'b0;
      fft_in_valid_r      <= 1'b0;
      fft_in_i_r          <= 16'sd0;
      fft_in_q_r          <= 16'sd0;

      cp_wr_bank          <= 1'b0;
      cp_rd_bank          <= 1'b0;
      cp_bank_full[0]     <= 1'b0;
      cp_bank_full[1]     <= 1'b0;
      cp_bank_last[0]     <= 1'b0;
      cp_bank_last[1]     <= 1'b0;
      cp_rd_active        <= 1'b0;
      cp_rd_cnt           <= 7'd0;
      cp_rd_v_r           <= 1'b0;
      cp_rd_last_r        <= 1'b0;

      gain_in_v           <= 1'b0;
      gain_in_last        <= 1'b0;
      gain_in_i           <= 16'sd0;
      gain_in_q           <= 16'sd0;
      g1_v                <= 1'b0;
      g1_last             <= 1'b0;
      g1_prod_i           <= 29'sd0;
      g1_prod_q           <= 29'sd0;
      g2_v                <= 1'b0;
      g2_last             <= 1'b0;
      g2_i12              <= 12'd0;
      g2_q12              <= 12'd0;

      skid_wr_ptr         <= 6'd0;
      skid_rd_ptr         <= 6'd0;
      skid_count          <= 7'd0;
    end else begin
      axi_done_sync1_r <= tx_done_tog_lclk;
      axi_done_sync2_r <= axi_done_sync1_r;

      psdu_rd_en      <= 1'b0;
      psdu_rd_d1      <= psdu_rd_en;
      psdu_rd_d2      <= psdu_rd_d1;
      if (psdu_rd_d2) begin
        next_psdu_word <= psdu_rd_word;
      end

      fft_sym_start_r <= 1'b0;
      fft_in_valid_r  <= 1'b0;
      gain_in_v       <= 1'b0;
      gain_in_last    <= 1'b0;

      // Skid FIFO push/pop
      if (skid_wr_fire_w)  skid_wr_ptr <= skid_wr_ptr + 6'd1;
      if (skid_pop_fire_w) skid_rd_ptr <= skid_rd_ptr + 6'd1;
      case ({skid_wr_fire_w, skid_pop_fire_w})
        2'b10:   skid_count <= skid_count + 7'd1;
        2'b01:   skid_count <= skid_count - 7'd1;
        default: skid_count <= skid_count;
      endcase

      if (skid_pop_fire_w && skid_rd_data_w[24]) begin
        tx_mod_active <= 1'b0;
      end

      // Gain & sat12 pipeline
      g1_v    <= gain_in_v;
      g1_last <= gain_in_last;
      if (gain_in_v) begin
        g1_prod_i <= gain_in_i * $signed({1'b0, lat_gain_q10});
        g1_prod_q <= gain_in_q * $signed({1'b0, lat_gain_q10});
      end

      g2_v    <= g1_v;
      g2_last <= g1_last;
      if (g1_v) begin
        g2_i12 <= sat12_sym(g1_rnd_i_w);
        g2_q12 <= sat12_sym(g1_rnd_q_w);
      end

      // Done counter & drain completion
      if (clear_cnt_pulse) begin
        tx_pkt_done_cnt <= 16'd0;
      end else if (tx_drain_pending && !tx_mod_active && (axi_done_sync2_r == tx_pkt_launch_tog)) begin
        tx_drain_pending <= 1'b0;
        if (tx_pkt_done_cnt != 16'hFFFF) begin
          tx_pkt_done_cnt <= tx_pkt_done_cnt + 16'd1;
        end
      end

      // -------------------------------------------------------------------
      // Launch new packet
      // -------------------------------------------------------------------
      if (launch_ok_w) begin
        tx_mod_active       <= 1'b1;
        tx_drain_pending    <= 1'b1;
        tx_pkt_launch_tog   <= ~tx_pkt_launch_tog;

        lat_rate_code       <= tx_rate_code;
        lat_psdu_len        <= tx_psdu_len;
        lat_seed            <= (tx_scram_seed == 7'd0) ? 7'h5D : tx_scram_seed;
        lat_gain_q10        <= tx_gain_q10;
        lat_nbpsc           <= dec_nbpsc_w;
        lat_rmode           <= dec_rmode_w;
        lat_ndbps           <= dec_ndbps_w;
        lat_total_info_bits <= 16'd22 + {1'b0, tx_psdu_len, 3'b000};
        lsig_word           <= {6'd0, (^tx_rate_code) ^ (^tx_psdu_len), tx_psdu_len, 1'b0, tx_rate_code};

        bank_full[0]        <= 1'b0;
        bank_full[1]        <= 1'b0;
        enc_bank            <= 1'b0;
        ifft_bank           <= 1'b0;
        enc_pending_b1      <= 1'b0;
        p0_en_r             <= 1'b0;
        p0_commit_r         <= 1'b0;
        p0_lsig_r           <= 1'b0;
        p0_last_r           <= 1'b0;
        wr_pipe_en_r        <= 1'b0;
        wr_pipe_commit_r    <= 1'b0;
        wr_pipe_lsig_r      <= 1'b0;
        wr_pipe_last_r      <= 1'b0;
        enc_state           <= ENC_LSIG;
        enc_u_idx           <= 16'd0;
        sym_u_cnt           <= 9'd0;
        sym_bit_k           <= 9'd0;
        conv_sr             <= 6'd0;
        punc_ph             <= 2'd0;
        psdu_rd_en          <= 1'b1;
        psdu_rd_addr        <= 9'd0;

        txf_state           <= TXF_PREAMBLE;
        pre_idx             <= 9'd0;
        pilot_idx           <= 7'd0;
        bin_cnt             <= 6'd0;
        fft_sym_in_flight   <= 2'd0;
        sym_tag_wr          <= 2'd0;
        sym_tag_rd          <= 2'd0;
        cp_wr_bank          <= 1'b0;
        cp_rd_bank          <= 1'b0;
        cp_bank_full[0]     <= 1'b0;
        cp_bank_full[1]     <= 1'b0;
        cp_rd_active        <= 1'b0;
        cp_rd_v_r           <= 1'b0;
        cp_rd_last_r        <= 1'b0;
      end else begin
        // -----------------------------------------------------------------
        // Encoder / Interleaver 2-Stage Pipeline & FSM
        // -----------------------------------------------------------------
        p0_en_r     <= wr_en_w;
        p0_bank_r   <= enc_bank;
        p0_nbpsc_r  <= enc_nbpsc_w;
        p0_j_r      <= wr_j_w;
        p0_bit_r    <= wr_bit_w;
        p0_commit_r <= 1'b0;

        wr_pipe_en_r     <= p0_en_r;
        wr_pipe_bank_r   <= p0_bank_r;
        wr_pipe_sc_r     <= wr_sc_w;
        wr_pipe_b_r      <= wr_b_w;
        wr_pipe_bit_r    <= p0_bit_r;
        wr_pipe_commit_r <= p0_commit_r;
        wr_pipe_lsig_r   <= p0_lsig_r;
        wr_pipe_last_r   <= p0_last_r;

        if (wr_pipe_commit_r) begin
          bank_full[wr_pipe_bank_r]    <= 1'b1;
          bank_is_lsig[wr_pipe_bank_r] <= wr_pipe_lsig_r;
          bank_is_last[wr_pipe_bank_r] <= wr_pipe_last_r;
        end

        case (enc_state)
          ENC_LSIG: begin
            if (!enc_pending_b1 && w1_en_w) begin
              enc_pending_b1 <= 1'b1;
              saved_b1_bit   <= w1_bit_w;
              saved_b1_k     <= k1_w;
            end else begin
              enc_pending_b1 <= 1'b0;
              conv_sr        <= conv_reg7_w[6:1];
              if (enc_u_idx == 16'd23) begin
                p0_commit_r   <= 1'b1;
                p0_lsig_r     <= 1'b1;
                p0_last_r     <= 1'b0;
                enc_bank      <= ~enc_bank;
                enc_u_idx     <= 16'd0;
                sym_u_cnt     <= 9'd0;
                sym_bit_k     <= 9'd0;
                conv_sr       <= 6'd0;
                punc_ph       <= 2'd0;
                scram_sr      <= lat_seed;
                cur_psdu_word <= psdu_rd_word;
                enc_state     <= ENC_DATA;
              end else begin
                enc_u_idx <= enc_u_idx + 16'd1;
                sym_bit_k <= next_bit_k_w;
              end
            end
          end

          ENC_WAIT_BANK: begin
            if (!bank_full[enc_bank] &&
                !(p0_commit_r && (p0_bank_r == enc_bank)) &&
                !(wr_pipe_commit_r && (wr_pipe_bank_r == enc_bank))) begin
              enc_state <= ENC_DATA;
            end
          end

          ENC_DATA: begin
            if (!enc_pending_b1 && w1_en_w) begin
              enc_pending_b1 <= 1'b1;
              saved_b1_bit   <= w1_bit_w;
              saved_b1_k     <= k1_w;
            end else begin
              enc_pending_b1 <= 1'b0;
              scram_sr       <= {scram_sr[5:0], scram_fb_w};
              conv_sr        <= conv_reg7_w[6:1];
              punc_ph        <= next_punc_ph_w;

              if ((enc_u_idx >= 16'd16) && (word_bit_pos_w == 5'd0) && (enc_u_idx < psdu_bit_end_w)) begin
                psdu_rd_en   <= 1'b1;
                psdu_rd_addr <= u_data_idx_w[13:5] + 9'd1;
              end
              if ((enc_u_idx >= 16'd16) && (word_bit_pos_w == 5'd31)) begin
                cur_psdu_word <= next_psdu_word;
              end

              enc_u_idx <= enc_u_idx + 16'd1;
              if (sym_u_cnt == (lat_ndbps - 9'd1)) begin
                p0_commit_r <= 1'b1;
                p0_lsig_r   <= 1'b0;
                p0_last_r   <= ((enc_u_idx + 16'd1) >= lat_total_info_bits);
                enc_bank    <= ~enc_bank;
                sym_u_cnt   <= 9'd0;
                sym_bit_k   <= 9'd0;
                if ((enc_u_idx + 16'd1) >= lat_total_info_bits) begin
                  enc_state <= ENC_IDLE;
                end else if (bank_full[~enc_bank] ||
                             (p0_commit_r && (p0_bank_r == ~enc_bank)) ||
                             (wr_pipe_commit_r && (wr_pipe_bank_r == ~enc_bank))) begin
                  enc_state <= ENC_WAIT_BANK;
                end
              end else begin
                sym_u_cnt <= sym_u_cnt + 9'd1;
                sym_bit_k <= next_bit_k_w;
              end
            end
          end

          default: begin
            enc_pending_b1 <= 1'b0;
            enc_state      <= ENC_IDLE;
          end
        endcase

        // -----------------------------------------------------------------
        // Preamble + IFFT Feeder FSM
        // -----------------------------------------------------------------
        case (txf_state)
          TXF_PREAMBLE: begin
            if (skid_count < 7'd56) begin : blk_pre
              reg [31:0] pre_iq;
              pre_iq       = (pre_idx < 9'd160) ? stf16_q12(pre_idx[3:0]) : ltf64_q12(pre_idx[5:0]);
              gain_in_v    <= 1'b1;
              gain_in_last <= 1'b0;
              gain_in_i    <= $signed(pre_iq[31:16]);
              gain_in_q    <= $signed(pre_iq[15:0]);
              if (pre_idx == 9'd319) begin
                txf_state <= TXF_WAIT_SYM;
              end else begin
                pre_idx <= pre_idx + 9'd1;
              end
            end
          end

          TXF_WAIT_SYM: begin
            if ((bank_full[ifft_bank] || pad_pending) && (skid_count <= 7'd32) && (fft_sym_in_flight < 2'd2)) begin
              cur_sym_is_lsig            <= bank_is_lsig[ifft_bank];
              cur_sym_is_last            <= final_symbol;
              cur_pad                    <= pad_pending;
              pad_pending                <= need_pad;
              cur_pol_pos                <= PILOT_POL_VEC[pilot_idx];
              sym_tag_last_q[sym_tag_wr] <= final_symbol;
              sym_tag_wr                 <= sym_tag_wr + 2'd1;
              pilot_idx                  <= (pilot_idx == 7'd126) ? 7'd0 : (pilot_idx + 7'd1);
              bin_cnt                    <= 6'd0;
              txf_state                  <= TXF_IFFT_FEED;
            end
          end

          TXF_IFFT_FEED: begin
            fft_in_valid_r  <= 1'b1;
            fft_sym_start_r <= (bin_cnt == 6'd0);
            fft_in_i_r      <= feed_x_i_w;
            fft_in_q_r      <= -feed_x_q_w; // conj(X) input for inverse FFT
            if (bin_cnt == 6'd63) begin
              bank_full[ifft_bank] <= 1'b0;
              ifft_bank            <= ~ifft_bank;
              txf_state            <= cur_sym_is_last ? TXF_IDLE : TXF_WAIT_SYM;
            end else begin
              bin_cnt <= bin_cnt + 6'd1;
            end
          end

          default: begin
            txf_state <= TXF_IDLE;
          end
        endcase

        // -----------------------------------------------------------------
        // IFFT Output Capture & CP-Prepender Drainer
        // -----------------------------------------------------------------
        if (fft_out_valid_w && (fft_out_bin_idx_w == 6'd63)) begin
          cp_bank_full[cp_wr_bank] <= 1'b1;
          cp_bank_last[cp_wr_bank] <= sym_tag_last_q[sym_tag_rd];
          sym_tag_rd               <= sym_tag_rd + 2'd1;
          cp_wr_bank               <= ~cp_wr_bank;
        end

        cp_rd_v_r    <= 1'b0;
        cp_rd_last_r <= 1'b0;
        if (cp_rd_v_r) begin
          gain_in_v    <= 1'b1;
          gain_in_i    <= $signed(cp_rd_word_r[31:16]);
          gain_in_q    <= $signed(cp_rd_word_r[15:0]);
          gain_in_last <= cp_rd_last_r;
        end

        if (!cp_rd_active && cp_bank_full[cp_rd_bank]) begin
          cp_rd_active <= 1'b1;
          cp_rd_cnt    <= 7'd0;
        end else if (cp_rd_issue_w) begin
          cp_rd_v_r    <= 1'b1;
          cp_rd_last_r <= (cp_rd_cnt == 7'd79) && cp_bank_last[cp_rd_bank];
          if (cp_rd_cnt == 7'd79) begin
            cp_rd_active             <= 1'b0;
            cp_bank_full[cp_rd_bank] <= 1'b0;
            cp_rd_bank               <= ~cp_rd_bank;
          end else begin
            cp_rd_cnt <= cp_rd_cnt + 7'd1;
          end
        end

        // Track in-flight IFFT/CP symbols (+1 on bin 0 feed, -1 on CP drain end)
        case ({(txf_state == TXF_IFFT_FEED) && (bin_cnt == 6'd0),
               cp_rd_issue_w && (cp_rd_cnt == 7'd79)})
          2'b10:   fft_sym_in_flight <= fft_sym_in_flight + 2'd1;
          2'b01:   fft_sym_in_flight <= fft_sym_in_flight - 2'd1;
          default: fft_sym_in_flight <= fft_sym_in_flight;
        endcase
      end
    end
  end

endmodule
