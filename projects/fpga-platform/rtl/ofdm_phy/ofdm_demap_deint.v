`timescale 1ns/1ps
// IEEE 802.11a/g Soft-LLR Demapper, 2-Step Block Deinterleaver, and Depuncturer (100 MHz).
// Verilog-2001 only.
//
// Features:
//   - Handles L-SIG (BPSK, N_CBPS=48, R=1/2, 24 steps -> vit_is_lsig=1)
//   - Handles all 8 IEEE 802.11a DATA rates via rate_code={b3,b2,b1,b0}:
//       4'hB=6M, 4'hF=9M, 4'hA=12M, 4'hE=18M, 4'h9=24M, 4'hD=36M, 4'h8=48M, 4'hC=54M
//   - 4-symbol Q3.12 input FIFO buffers DATA symbols until rate_valid arrives
//   - Gray soft-LLRs in signed 4-bit [-7..+7] (+ = bit 1, - = bit 0, 0 = erasure)
//     with Q3.12 thresholds: 16QAM 2591, 64QAM 2528 & 1264, 256QAM 2513 & 1257 & 628
//   - IEEE 2-step block deinterleaver (N_CBPS = 48/96/192/288/384)
//   - R=1/2, 2/3, 3/4 depuncturer streaming 1 trellis step/clk -> vit_valid
module ofdm_demap_deint (
  input  wire               clk,
  input  wire               rst,
  input  wire               pkt_start,
  input  wire               eq_valid,
  input  wire               eq_sym_start,
  input  wire               eq_is_lsig,
  input  wire signed [15:0] eq_i,
  input  wire signed [15:0] eq_q,
  input  wire        [3:0]  eq_csi,
  input  wire               rate_valid,
  input  wire        [3:0]  rate_code,
  input  wire        [15:0] n_data_syms,
  output reg                vit_valid,
  output reg                vit_blk_start,
  output reg                vit_blk_last,
  output reg                vit_is_lsig,
  output reg  signed [3:0]  vit_llr0,
  output reg  signed [3:0]  vit_llr1
);

  localparam [1:0] R_HALF = 2'd0; // 1/2
  localparam [1:0] R_23   = 2'd1; // 2/3
  localparam [1:0] R_34   = 2'd2; // 3/4

  localparam [1:0] ST_IDLE   = 2'd0;
  localparam [1:0] ST_DEMAP  = 2'd1;
  localparam [1:0] ST_STREAM = 2'd2;

  localparam signed [16:0] TH_16QAM = 17'sd2591;
  localparam signed [16:0] TH_64A   = 17'sd2528;
  localparam signed [16:0] TH_64B   = 17'sd1264;
  localparam signed [16:0] TH_256A  = 17'sd2513;
  localparam signed [16:0] TH_256B  = 17'sd1257;
  localparam signed [16:0] TH_256C  = 17'sd628;

  // -------------------------------------------------------------------------
  // 1. Helpers: Soft-LLR Quantizer & Deinterleaver Index Mapping
  // -------------------------------------------------------------------------
  function signed [3:0] quant_llr;
    input signed [16:0] val;
    input [3:0] shift;
    reg [16:0] aval;
    reg [16:0] half;
    reg [16:0] mag;
    begin
      aval = val[16] ? (~val + 17'd1) : val;
      half = (17'd1 << (shift - 4'd1));
      mag  = (aval + half) >> shift;
      if (mag > 17'd7) begin
        mag = 17'd7;
      end
      if (mag == 17'd0) begin
        quant_llr = 4'sd0;
      end else if (val[16]) begin
        quant_llr = -$signed({1'b0, mag[2:0]});
      end else begin
        quant_llr = $signed({1'b0, mag[2:0]});
      end
    end
  endfunction

  function signed [3:0] scale_llr;
    input signed [3:0] llr;
    input        [3:0] csi;
    reg [3:0] aval;
    reg [7:0] scaled;
    begin
      aval   = llr[3] ? (~llr + 4'd1) : llr;
      scaled = ({4'd0, aval} * {4'd0, csi} + 8'd4) >> 3;
      if (scaled > 8'd7) begin
        scaled = 8'd7;
      end
      if (scaled[2:0] == 3'd0) begin
        scale_llr = 4'sd0;
      end else if (llr[3]) begin
        scale_llr = -$signed({1'b0, scaled[2:0]});
      end else begin
        scale_llr = $signed({1'b0, scaled[2:0]});
      end
    end
  endfunction

  function [4:0] mod3_5b;
    input [4:0] v; // 0..17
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
    input [5:0] v; // 0..35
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

  // Inverse of 2-step IEEE deinterleaver: returns input bit position j in [0..N_CBPS-1]
  // for output deinterleaved index k in [0..N_CBPS-1].
  function [8:0] deint_j;
    input [8:0] k;
    input [3:0] nbpsc; // 1, 2, 4, 6, 8
    reg [3:0] km16;
    reg [4:0] kd16;
    reg [8:0] i_val;
    reg [4:0] m3_a, m3_b;
    reg [1:0] m4_adj;
    begin
      km16 = k[3:0];
      kd16 = k[8:4];
      case (nbpsc)
        4'd1: begin
          deint_j = ({5'd0, km16} * 9'd3) + {4'd0, kd16};
        end
        4'd2: begin
          deint_j = ({5'd0, km16} * 9'd6) + {4'd0, kd16};
        end
        4'd4: begin
          i_val   = ({5'd0, km16} * 9'd12) + {4'd0, kd16};
          deint_j = {i_val[8:1], i_val[0] ^ km16[0]};
        end
        4'd6: begin // nbpsc == 6 (N_CBPS == 288)
          i_val   = ({5'd0, km16} * 9'd18) + {4'd0, kd16};
          m3_a    = mod3_5b(kd16);
          m3_b    = mod3_6b({1'b0, kd16} + 6'd18 - {2'd0, km16});
          deint_j = i_val - {4'd0, m3_a} + {4'd0, m3_b};
        end
        default: begin // nbpsc == 8 (N_CBPS == 384, s == 4)
          i_val   = ({5'd0, km16} * 9'd24) + {4'd0, kd16};
          m4_adj  = kd16[1:0] - km16[1:0];
          deint_j = {i_val[8:2], m4_adj};
        end
      endcase
    end
  endfunction

  // Convert j in [0..383] into (subcarrier [0..47], bit_in_sc [0..7])
  function [8:0] j_to_sc_bit; // {sc[5:0], bit[2:0]}
    input [8:0] j;
    input [3:0] nbpsc;
    reg [7:0] jd2;
    reg [5:0] q3;
    reg [1:0] r3;
    begin
      case (nbpsc)
        4'd1: j_to_sc_bit = {j[5:0], 3'd0};
        4'd2: j_to_sc_bit = {j[6:1], 2'd0, j[0]};
        4'd4: j_to_sc_bit = {j[7:2], 1'b0, j[1:0]};
        4'd6: begin // nbpsc == 6: sc = (j>>1)/3, bit = 2*((j>>1)%3) + j[0]
          jd2 = j[8:1];
          q3  = jd2 / 8'd3;
          r3  = jd2 - (q3 * 8'd3);
          j_to_sc_bit = {q3, ({1'b0, r3} << 1) | {2'd0, j[0]}};
        end
        default: begin // nbpsc == 8: sc = j>>3, bit = j&7
          j_to_sc_bit = j;
        end
      endcase
    end
  endfunction

  // -------------------------------------------------------------------------
  // 2. 4-Slot Q3.12 Input Symbol FIFO & Rate Latch
  // -------------------------------------------------------------------------
  (* ram_style = "block" *) reg [35:0] sym_iq_ram [0:255]; // 1x RAMB18E1 (4 slots x 64-stride, {csi, I, Q})
  reg        slot_is_lsig [0:3];
  reg [1:0]  wr_slot, rd_slot;
  reg [2:0]  fifo_cnt;
  reg [5:0]  wr_sc;

  reg        rate_latched;
  reg [3:0]  rate_code_r;
  reg [15:0] n_data_syms_r;
  reg [15:0] data_syms_sent;

  reg [3:0]  cfg_nbpsc;
  reg [1:0]  cfg_rmode;
  reg [8:0]  cfg_nsteps;

  always @(*) begin
    case (rate_code_r)
      4'hB: begin cfg_nbpsc = 4'd1; cfg_rmode = R_HALF; cfg_nsteps = 9'd24;  end // 6 Mbps
      4'hF: begin cfg_nbpsc = 4'd1; cfg_rmode = R_34;   cfg_nsteps = 9'd36;  end // 9 Mbps
      4'hA: begin cfg_nbpsc = 4'd2; cfg_rmode = R_HALF; cfg_nsteps = 9'd48;  end // 12 Mbps
      4'hE: begin cfg_nbpsc = 4'd2; cfg_rmode = R_34;   cfg_nsteps = 9'd72;  end // 18 Mbps
      4'h9: begin cfg_nbpsc = 4'd4; cfg_rmode = R_HALF; cfg_nsteps = 9'd96;  end // 24 Mbps
      4'hD: begin cfg_nbpsc = 4'd4; cfg_rmode = R_34;   cfg_nsteps = 9'd144; end // 36 Mbps
      4'h8: begin cfg_nbpsc = 4'd6; cfg_rmode = R_23;   cfg_nsteps = 9'd192; end // 48 Mbps
      4'hC: begin cfg_nbpsc = 4'd6; cfg_rmode = R_34;   cfg_nsteps = 9'd216; end // 54 Mbps
      4'h5: begin cfg_nbpsc = 4'd8; cfg_rmode = R_34;   cfg_nsteps = 9'd288; end // 72 Mbps (256-QAM)
      default: begin cfg_nbpsc = 4'd1; cfg_rmode = R_HALF; cfg_nsteps = 9'd24; end
    endcase
  end

  wire [1:0]  wr_slot_eff = pkt_start ? 2'd0 : wr_slot;
  wire [5:0]  wr_sc_eff   = (pkt_start || eq_sym_start) ? 6'd0 : wr_sc;
  wire        fifo_push   = !pkt_start && eq_valid && (wr_sc_eff == 6'd47);
  wire        iq_wr_en    = eq_valid;
  wire [7:0]  iq_wr_addr  = {wr_slot_eff, wr_sc_eff};
  wire [35:0] iq_wr_data  = {eq_csi, eq_i, eq_q};

  // -------------------------------------------------------------------------
  // 3. Per-Symbol 8-Bank x 48 x 4-bit LLR RAM (Dual-Copy for 2 Reads/Clk)
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a0 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a1 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a2 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a3 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a4 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a5 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a6 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_a7 [0:47];

  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b0 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b1 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b2 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b3 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b4 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b5 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b6 [0:47];
  (* ram_style = "distributed" *) reg signed [3:0] llr_bank_b7 [0:47];

  // -------------------------------------------------------------------------
  // 4. Demap + Deinterleave + Depuncture Control & Multi-Stage Output Pipeline
  // -------------------------------------------------------------------------
  reg [1:0]  state;
  reg        cur_is_lsig;
  reg [3:0]  cur_nbpsc;
  reg [1:0]  cur_rmode;
  reg [8:0]  cur_nsteps;

  reg [5:0]  demap_sc;
  reg        demap_rd_v;
  reg [5:0]  demap_rd_sc;
  reg [35:0] demap_iq_r;

  // Stage P1: register BRAM output (allows DOA_REG packing / cuts 2.125 ns BRAM Tco)
  reg        demap_v_p1;
  reg [5:0]  demap_sc_p1;
  reg [35:0] demap_iq_p1;

  // Stage P2: register abs/TH1 differences
  reg               demap_v_p2;
  reg [5:0]         demap_sc_p2;
  reg [3:0]         dm_csi_p2;
  reg signed [16:0] dm_i_p2, dm_q_p2;
  reg signed [16:0] dm_d1_16i_p2, dm_d1_16q_p2;
  reg signed [16:0] dm_d1_64i_p2, dm_d1_64q_p2;
  reg signed [16:0] dm_abs_d1_64i_p2, dm_abs_d1_64q_p2;
  reg signed [16:0] dm_d1_256i_p2, dm_d1_256q_p2;
  reg signed [16:0] dm_abs_d1_256i_p2, dm_abs_d1_256q_p2;

  // Stage P3: register TH2 differences before d3 + quant_llr
  reg               demap_v_p3;
  reg [5:0]         demap_sc_p3;
  reg [3:0]         dm_csi_p3;
  reg signed [16:0] dm_i_p3, dm_q_p3;
  reg signed [16:0] dm_d1_16i_p3, dm_d1_16q_p3;
  reg signed [16:0] dm_d1_64i_p3, dm_d1_64q_p3;
  reg signed [16:0] dm_d2_64i_p3, dm_d2_64q_p3;
  reg signed [16:0] dm_d1_256i_p3, dm_d1_256q_p3;
  reg signed [16:0] dm_d2_256i_p3, dm_d2_256q_p3;
  reg signed [16:0] dm_abs_d2_256i_p3, dm_abs_d2_256q_p3;

  // Stage P4: register quantized LLRs before CSI scaling + LUTRAM writeback
  reg               demap_v_p4;
  reg [5:0]         demap_sc_p4;
  reg [3:0]         dm_csi_p4;
  reg signed [3:0]  dm_llr0_p4, dm_llr1_p4, dm_llr2_p4, dm_llr3_p4;
  reg signed [3:0]  dm_llr4_p4, dm_llr5_p4, dm_llr6_p4, dm_llr7_p4;

  // Dedicated single-port write + single-port sync read for clean RAMB18E1 inference
  wire       iq_rd_en   = (state == ST_DEMAP) && (demap_sc <= 6'd47);
  wire [7:0] iq_rd_addr = {rd_slot, demap_sc};

  always @(posedge clk) begin
    if (iq_wr_en) begin
      sym_iq_ram[iq_wr_addr] <= iq_wr_data;
    end
    if (iq_rd_en) begin
      demap_iq_r <= sym_iq_ram[iq_rd_addr];
    end
  end

  wire signed [16:0] dm_i = $signed({demap_iq_p1[31], demap_iq_p1[31:16]});
  wire signed [16:0] dm_q = $signed({demap_iq_p1[15], demap_iq_p1[15:0]});
  wire signed [16:0] dm_abs_i = dm_i[16] ? (~dm_i + 17'd1) : dm_i;
  wire signed [16:0] dm_abs_q = dm_q[16] ? (~dm_q + 17'd1) : dm_q;
  wire signed [16:0] dm_d1_16i = TH_16QAM - dm_abs_i;
  wire signed [16:0] dm_d1_16q = TH_16QAM - dm_abs_q;
  wire signed [16:0] dm_d1_64i = TH_64A - dm_abs_i;
  wire signed [16:0] dm_d1_64q = TH_64A - dm_abs_q;
  wire signed [16:0] dm_abs_d1_64i = dm_d1_64i[16] ? (~dm_d1_64i + 17'd1) : dm_d1_64i;
  wire signed [16:0] dm_abs_d1_64q = dm_d1_64q[16] ? (~dm_d1_64q + 17'd1) : dm_d1_64q;
  wire signed [16:0] dm_d1_256i = TH_256A - dm_abs_i;
  wire signed [16:0] dm_d1_256q = TH_256A - dm_abs_q;
  wire signed [16:0] dm_abs_d1_256i = dm_d1_256i[16] ? (~dm_d1_256i + 17'd1) : dm_d1_256i;
  wire signed [16:0] dm_abs_d1_256q = dm_d1_256q[16] ? (~dm_d1_256q + 17'd1) : dm_d1_256q;

  wire signed [16:0] dm_d2_64i  = TH_64B - dm_abs_d1_64i_p2;
  wire signed [16:0] dm_d2_64q  = TH_64B - dm_abs_d1_64q_p2;
  wire signed [16:0] dm_d2_256i = TH_256B - dm_abs_d1_256i_p2;
  wire signed [16:0] dm_d2_256q = TH_256B - dm_abs_d1_256q_p2;
  wire signed [16:0] dm_abs_d2_256i = dm_d2_256i[16] ? (~dm_d2_256i + 17'd1) : dm_d2_256i;
  wire signed [16:0] dm_abs_d2_256q = dm_d2_256q[16] ? (~dm_d2_256q + 17'd1) : dm_d2_256q;

  wire signed [16:0] dm_d3_256i = TH_256C - dm_abs_d2_256i_p3;
  wire signed [16:0] dm_d3_256q = TH_256C - dm_abs_d2_256q_p3;

  reg signed [3:0] dm_llr0_w, dm_llr1_w, dm_llr2_w, dm_llr3_w;
  reg signed [3:0] dm_llr4_w, dm_llr5_w, dm_llr6_w, dm_llr7_w;
  always @(*) begin
    dm_llr0_w = 4'sd0; dm_llr1_w = 4'sd0; dm_llr2_w = 4'sd0; dm_llr3_w = 4'sd0;
    dm_llr4_w = 4'sd0; dm_llr5_w = 4'sd0; dm_llr6_w = 4'sd0; dm_llr7_w = 4'sd0;
    case (cur_nbpsc)
      4'd1: begin // BPSK
        dm_llr0_w = quant_llr(dm_i_p3, 4'd9);
      end
      4'd2: begin // QPSK
        dm_llr0_w = quant_llr(dm_i_p3, 4'd9);
        dm_llr1_w = quant_llr(dm_q_p3, 4'd9);
      end
      4'd4: begin // 16-QAM: [I0, I1, Q0, Q1]
        dm_llr0_w = quant_llr(dm_i_p3, 4'd8);
        dm_llr1_w = quant_llr(dm_d1_16i_p3, 4'd8);
        dm_llr2_w = quant_llr(dm_q_p3, 4'd8);
        dm_llr3_w = quant_llr(dm_d1_16q_p3, 4'd8);
      end
      4'd6: begin // 64-QAM: [I0, I1, I2, Q0, Q1, Q2]
        dm_llr0_w = quant_llr(dm_i_p3, 4'd7);
        dm_llr1_w = quant_llr(dm_d1_64i_p3, 4'd7);
        dm_llr2_w = quant_llr(dm_d2_64i_p3, 4'd7);
        dm_llr3_w = quant_llr(dm_q_p3, 4'd7);
        dm_llr4_w = quant_llr(dm_d1_64q_p3, 4'd7);
        dm_llr5_w = quant_llr(dm_d2_64q_p3, 4'd7);
      end
      default: begin // 256-QAM: [I0, I1, I2, I3, Q0, Q1, Q2, Q3]
        dm_llr0_w = quant_llr(dm_i_p3, 4'd6);
        dm_llr1_w = quant_llr(dm_d1_256i_p3, 4'd6);
        dm_llr2_w = quant_llr(dm_d2_256i_p3, 4'd6);
        dm_llr3_w = quant_llr(dm_d3_256i, 4'd6);
        dm_llr4_w = quant_llr(dm_q_p3, 4'd6);
        dm_llr5_w = quant_llr(dm_d1_256q_p3, 4'd6);
        dm_llr6_w = quant_llr(dm_d2_256q_p3, 4'd6);
        dm_llr7_w = quant_llr(dm_d3_256q, 4'd6);
      end
    endcase
  end

  // Stream / Deinterleave / Depuncture counters & pipeline
  reg [8:0] step_cnt;
  reg [8:0] bit_k;
  reg [1:0] punc_phase;

  // Stage A: compute k0, k1 -> j0, j1
  reg       st_v_a, st_start_a, st_last_a, st_lsig_a;
  reg       st_era0_a, st_era1_a;
  reg [8:0] st_j0_a, st_j1_a;

  // Stage B: compute (sc0, b0), (sc1, b1)
  reg       st_v_b, st_start_b, st_last_b, st_lsig_b;
  reg       st_era0_b, st_era1_b;
  reg [5:0] st_sc0_b, st_sc1_b;
  reg [2:0] st_b0_b, st_b1_b;

  wire [8:0] sb0_w = j_to_sc_bit(st_j0_a, cur_nbpsc);
  wire [8:0] sb1_w = j_to_sc_bit(st_j1_a, cur_nbpsc);

  reg signed [3:0] rd_val_a, rd_val_b;
  always @(*) begin
    case (st_b0_b)
      3'd0: rd_val_a = llr_bank_a0[st_sc0_b];
      3'd1: rd_val_a = llr_bank_a1[st_sc0_b];
      3'd2: rd_val_a = llr_bank_a2[st_sc0_b];
      3'd3: rd_val_a = llr_bank_a3[st_sc0_b];
      3'd4: rd_val_a = llr_bank_a4[st_sc0_b];
      3'd5: rd_val_a = llr_bank_a5[st_sc0_b];
      3'd6: rd_val_a = llr_bank_a6[st_sc0_b];
      default: rd_val_a = llr_bank_a7[st_sc0_b];
    endcase
    case (st_b1_b)
      3'd0: rd_val_b = llr_bank_b0[st_sc1_b];
      3'd1: rd_val_b = llr_bank_b1[st_sc1_b];
      3'd2: rd_val_b = llr_bank_b2[st_sc1_b];
      3'd3: rd_val_b = llr_bank_b3[st_sc1_b];
      3'd4: rd_val_b = llr_bank_b4[st_sc1_b];
      3'd5: rd_val_b = llr_bank_b5[st_sc1_b];
      3'd6: rd_val_b = llr_bank_b6[st_sc1_b];
      default: rd_val_b = llr_bank_b7[st_sc1_b];
    endcase
  end

  reg fifo_pop;

  always @(posedge clk) begin
    if (rst) begin
      wr_slot        <= 2'd0;
      rd_slot        <= 2'd0;
      fifo_cnt       <= 3'd0;
      wr_sc          <= 6'd0;
      slot_is_lsig[0]<= 1'b0; slot_is_lsig[1] <= 1'b0;
      slot_is_lsig[2]<= 1'b0; slot_is_lsig[3] <= 1'b0;
      rate_latched   <= 1'b0;
      rate_code_r    <= 4'd0;
      n_data_syms_r  <= 16'd0;
      data_syms_sent <= 16'd0;
      state          <= ST_IDLE;
      cur_is_lsig    <= 1'b0;
      cur_nbpsc      <= 4'd1;
      cur_rmode      <= R_HALF;
      cur_nsteps     <= 9'd24;
      demap_sc       <= 6'd0;
      demap_rd_v     <= 1'b0;
      demap_rd_sc    <= 6'd0;
      demap_v_p1     <= 1'b0;
      demap_sc_p1    <= 6'd0;
      demap_iq_p1    <= 36'd0;
      demap_v_p2     <= 1'b0;
      demap_sc_p2    <= 6'd0;
      dm_csi_p2      <= 4'd8;
      dm_i_p2        <= 17'sd0; dm_q_p2        <= 17'sd0;
      dm_d1_16i_p2   <= 17'sd0; dm_d1_16q_p2   <= 17'sd0;
      dm_d1_64i_p2   <= 17'sd0; dm_d1_64q_p2   <= 17'sd0;
      dm_abs_d1_64i_p2 <= 17'sd0; dm_abs_d1_64q_p2 <= 17'sd0;
      dm_d1_256i_p2  <= 17'sd0; dm_d1_256q_p2  <= 17'sd0;
      dm_abs_d1_256i_p2 <= 17'sd0; dm_abs_d1_256q_p2 <= 17'sd0;
      demap_v_p3     <= 1'b0;
      demap_sc_p3    <= 6'd0;
      dm_csi_p3      <= 4'd8;
      dm_i_p3        <= 17'sd0; dm_q_p3        <= 17'sd0;
      dm_d1_16i_p3   <= 17'sd0; dm_d1_16q_p3   <= 17'sd0;
      dm_d1_64i_p3   <= 17'sd0; dm_d1_64q_p3   <= 17'sd0;
      dm_d2_64i_p3   <= 17'sd0; dm_d2_64q_p3   <= 17'sd0;
      dm_d1_256i_p3  <= 17'sd0; dm_d1_256q_p3  <= 17'sd0;
      dm_d2_256i_p3  <= 17'sd0; dm_d2_256q_p3  <= 17'sd0;
      dm_abs_d2_256i_p3 <= 17'sd0; dm_abs_d2_256q_p3 <= 17'sd0;
      demap_v_p4     <= 1'b0;
      demap_sc_p4    <= 6'd0;
      dm_csi_p4      <= 4'd8;
      dm_llr0_p4     <= 4'sd0; dm_llr1_p4     <= 4'sd0; dm_llr2_p4     <= 4'sd0; dm_llr3_p4 <= 4'sd0;
      dm_llr4_p4     <= 4'sd0; dm_llr5_p4     <= 4'sd0; dm_llr6_p4     <= 4'sd0; dm_llr7_p4 <= 4'sd0;
      step_cnt       <= 9'd0;
      bit_k          <= 9'd0;
      punc_phase     <= 2'd0;
      st_v_a         <= 1'b0; st_start_a <= 1'b0; st_last_a <= 1'b0; st_lsig_a <= 1'b0;
      st_era0_a      <= 1'b0; st_era1_a  <= 1'b0; st_j0_a   <= 9'd0; st_j1_a   <= 9'd0;
      st_v_b         <= 1'b0; st_start_b <= 1'b0; st_last_b <= 1'b0; st_lsig_b <= 1'b0;
      st_era0_b      <= 1'b0; st_era1_b  <= 1'b0;
      st_sc0_b       <= 6'd0; st_sc1_b   <= 6'd0; st_b0_b   <= 3'd0; st_b1_b   <= 3'd0;
      vit_valid      <= 1'b0;
      vit_blk_start  <= 1'b0;
      vit_blk_last   <= 1'b0;
      vit_is_lsig    <= 1'b0;
      vit_llr0       <= 4'sd0;
      vit_llr1       <= 4'sd0;
    end else if (pkt_start) begin
      wr_slot        <= 2'd0;
      rd_slot        <= 2'd0;
      fifo_cnt       <= 3'd0;
      wr_sc          <= 6'd0;
      rate_latched   <= 1'b0;
      rate_code_r    <= 4'd0;
      n_data_syms_r  <= 16'd0;
      data_syms_sent <= 16'd0;
      state          <= ST_IDLE;
      demap_rd_v     <= 1'b0;
      demap_v_p1     <= 1'b0;
      demap_v_p2     <= 1'b0;
      demap_v_p3     <= 1'b0;
      demap_v_p4     <= 1'b0;
      st_v_a         <= 1'b0;
      st_v_b         <= 1'b0;
      vit_valid      <= 1'b0;
      vit_blk_start  <= 1'b0;
      vit_blk_last   <= 1'b0;
      vit_is_lsig    <= 1'b0;
      if (eq_valid) begin
        slot_is_lsig[0] <= eq_is_lsig;
        wr_sc           <= 6'd1;
      end
    end else begin
      // Rate latch
      if (rate_valid) begin
        rate_latched  <= 1'b1;
        rate_code_r   <= rate_code;
        n_data_syms_r <= n_data_syms;
      end

      // Input EQ symbol metadata capture into 4-slot FIFO
      if (eq_valid) begin
        if (eq_sym_start) begin
          slot_is_lsig[wr_slot_eff] <= eq_is_lsig;
        end
        if (wr_sc_eff == 6'd47) begin
          wr_sc   <= 6'd0;
          wr_slot <= wr_slot + 2'd1;
        end else begin
          wr_sc <= wr_sc_eff + 6'd1;
        end
      end

      fifo_pop = 1'b0;
      demap_rd_v <= 1'b0;
      st_v_a <= 1'b0;

      // Demap pipeline P1 (BRAM reg) -> P2 (abs/TH1) -> P3 (TH2) -> P4 (quant) -> LLR RAM writeback
      demap_v_p1  <= demap_rd_v;
      demap_sc_p1 <= demap_rd_sc;
      demap_iq_p1 <= demap_iq_r;

      demap_v_p2        <= demap_v_p1;
      demap_sc_p2       <= demap_sc_p1;
      dm_csi_p2         <= demap_iq_p1[35:32];
      dm_i_p2           <= dm_i;
      dm_q_p2           <= dm_q;
      dm_d1_16i_p2      <= dm_d1_16i;
      dm_d1_16q_p2      <= dm_d1_16q;
      dm_d1_64i_p2      <= dm_d1_64i;
      dm_d1_64q_p2      <= dm_d1_64q;
      dm_abs_d1_64i_p2  <= dm_abs_d1_64i;
      dm_abs_d1_64q_p2  <= dm_abs_d1_64q;
      dm_d1_256i_p2     <= dm_d1_256i;
      dm_d1_256q_p2     <= dm_d1_256q;
      dm_abs_d1_256i_p2 <= dm_abs_d1_256i;
      dm_abs_d1_256q_p2 <= dm_abs_d1_256q;

      demap_v_p3        <= demap_v_p2;
      demap_sc_p3       <= demap_sc_p2;
      dm_csi_p3         <= dm_csi_p2;
      dm_i_p3           <= dm_i_p2;
      dm_q_p3           <= dm_q_p2;
      dm_d1_16i_p3      <= dm_d1_16i_p2;
      dm_d1_16q_p3      <= dm_d1_16q_p2;
      dm_d1_64i_p3      <= dm_d1_64i_p2;
      dm_d1_64q_p3      <= dm_d1_64q_p2;
      dm_d2_64i_p3      <= dm_d2_64i;
      dm_d2_64q_p3      <= dm_d2_64q;
      dm_d1_256i_p3     <= dm_d1_256i_p2;
      dm_d1_256q_p3     <= dm_d1_256q_p2;
      dm_d2_256i_p3     <= dm_d2_256i;
      dm_d2_256q_p3     <= dm_d2_256q;
      dm_abs_d2_256i_p3 <= dm_abs_d2_256i;
      dm_abs_d2_256q_p3 <= dm_abs_d2_256q;

      demap_v_p4  <= demap_v_p3;
      demap_sc_p4 <= demap_sc_p3;
      dm_csi_p4   <= dm_csi_p3;
      dm_llr0_p4  <= dm_llr0_w;
      dm_llr1_p4  <= dm_llr1_w;
      dm_llr2_p4  <= dm_llr2_w;
      dm_llr3_p4  <= dm_llr3_w;
      dm_llr4_p4  <= dm_llr4_w;
      dm_llr5_p4  <= dm_llr5_w;
      dm_llr6_p4  <= dm_llr6_w;
      dm_llr7_p4  <= dm_llr7_w;

      if (demap_v_p4) begin
        llr_bank_a0[demap_sc_p4] <= scale_llr(dm_llr0_p4, dm_csi_p4);
        llr_bank_b0[demap_sc_p4] <= scale_llr(dm_llr0_p4, dm_csi_p4);
        llr_bank_a1[demap_sc_p4] <= scale_llr(dm_llr1_p4, dm_csi_p4);
        llr_bank_b1[demap_sc_p4] <= scale_llr(dm_llr1_p4, dm_csi_p4);
        llr_bank_a2[demap_sc_p4] <= scale_llr(dm_llr2_p4, dm_csi_p4);
        llr_bank_b2[demap_sc_p4] <= scale_llr(dm_llr2_p4, dm_csi_p4);
        llr_bank_a3[demap_sc_p4] <= scale_llr(dm_llr3_p4, dm_csi_p4);
        llr_bank_b3[demap_sc_p4] <= scale_llr(dm_llr3_p4, dm_csi_p4);
        llr_bank_a4[demap_sc_p4] <= scale_llr(dm_llr4_p4, dm_csi_p4);
        llr_bank_b4[demap_sc_p4] <= scale_llr(dm_llr4_p4, dm_csi_p4);
        llr_bank_a5[demap_sc_p4] <= scale_llr(dm_llr5_p4, dm_csi_p4);
        llr_bank_b5[demap_sc_p4] <= scale_llr(dm_llr5_p4, dm_csi_p4);
        llr_bank_a6[demap_sc_p4] <= scale_llr(dm_llr6_p4, dm_csi_p4);
        llr_bank_b6[demap_sc_p4] <= scale_llr(dm_llr6_p4, dm_csi_p4);
        llr_bank_a7[demap_sc_p4] <= scale_llr(dm_llr7_p4, dm_csi_p4);
        llr_bank_b7[demap_sc_p4] <= scale_llr(dm_llr7_p4, dm_csi_p4);
      end

      // Main processing FSM
      case (state)
        ST_IDLE: begin
          if (fifo_cnt != 3'd0) begin
            if (slot_is_lsig[rd_slot]) begin
              cur_is_lsig <= 1'b1;
              cur_nbpsc   <= 4'd1;
              cur_rmode   <= R_HALF;
              cur_nsteps  <= 9'd24;
              demap_sc    <= 6'd0;
              state       <= ST_DEMAP;
            end else if (rate_latched) begin
              if (data_syms_sent >= n_data_syms_r) begin
                // Discard excess symbols beyond n_data_syms
                fifo_pop = 1'b1;
                rd_slot  <= rd_slot + 2'd1;
              end else begin
                cur_is_lsig <= 1'b0;
                cur_nbpsc   <= cfg_nbpsc;
                cur_rmode   <= cfg_rmode;
                cur_nsteps  <= cfg_nsteps;
                demap_sc    <= 6'd0;
                state       <= ST_DEMAP;
              end
            end
          end
        end

        ST_DEMAP: begin
          if (demap_sc <= 6'd47) begin
            demap_rd_v  <= 1'b1;
            demap_rd_sc <= demap_sc;
            demap_sc    <= demap_sc + 6'd1;
          end else if (!demap_rd_v && !demap_v_p1 && !demap_v_p2 && !demap_v_p3 && !demap_v_p4) begin
            // Last demap writeback (sc=47) completed
            fifo_pop   = 1'b1;
            rd_slot    <= rd_slot + 2'd1;
            step_cnt   <= 9'd0;
            bit_k      <= 9'd0;
            punc_phase <= 2'd0;
            state      <= ST_STREAM;
          end
        end

        ST_STREAM: begin
          st_v_a     <= 1'b1;
          st_lsig_a  <= cur_is_lsig;
          st_start_a <= (step_cnt == 9'd0) && (cur_is_lsig || (data_syms_sent == 16'd0));
          st_last_a  <= (step_cnt == (cur_nsteps - 9'd1)) &&
                        (cur_is_lsig || ((data_syms_sent + 16'd1) >= n_data_syms_r));

          if (cur_rmode == R_HALF) begin
            st_era0_a <= 1'b0;
            st_era1_a <= 1'b0;
            st_j0_a   <= deint_j(bit_k, cur_nbpsc);
            st_j1_a   <= deint_j(bit_k + 9'd1, cur_nbpsc);
            bit_k     <= bit_k + 9'd2;
          end else if (cur_rmode == R_23) begin
            if (punc_phase == 2'd0) begin
              st_era0_a  <= 1'b0;
              st_era1_a  <= 1'b0;
              st_j0_a    <= deint_j(bit_k, cur_nbpsc);
              st_j1_a    <= deint_j(bit_k + 9'd1, cur_nbpsc);
              bit_k      <= bit_k + 9'd2;
              punc_phase <= 2'd1;
            end else begin
              st_era0_a  <= 1'b0;
              st_era1_a  <= 1'b1;
              st_j0_a    <= deint_j(bit_k, cur_nbpsc);
              st_j1_a    <= 9'd0;
              bit_k      <= bit_k + 9'd1;
              punc_phase <= 2'd0;
            end
          end else begin // R_34
            if (punc_phase == 2'd0) begin
              st_era0_a  <= 1'b0;
              st_era1_a  <= 1'b0;
              st_j0_a    <= deint_j(bit_k, cur_nbpsc);
              st_j1_a    <= deint_j(bit_k + 9'd1, cur_nbpsc);
              bit_k      <= bit_k + 9'd2;
              punc_phase <= 2'd1;
            end else if (punc_phase == 2'd1) begin
              st_era0_a  <= 1'b0;
              st_era1_a  <= 1'b1;
              st_j0_a    <= deint_j(bit_k, cur_nbpsc);
              st_j1_a    <= 9'd0;
              bit_k      <= bit_k + 9'd1;
              punc_phase <= 2'd2;
            end else begin
              st_era0_a  <= 1'b1;
              st_era1_a  <= 1'b0;
              st_j0_a    <= 9'd0;
              st_j1_a    <= deint_j(bit_k, cur_nbpsc);
              bit_k      <= bit_k + 9'd1;
              punc_phase <= 2'd0;
            end
          end

          if (step_cnt == (cur_nsteps - 9'd1)) begin
            if (!cur_is_lsig) begin
              data_syms_sent <= data_syms_sent + 16'd1;
            end
            state <= ST_IDLE;
          end else begin
            step_cnt <= step_cnt + 9'd1;
          end
        end

        default: begin
          state <= ST_IDLE;
        end
      endcase

      // FIFO count update
      case ({fifo_push, fifo_pop})
        2'b10:   fifo_cnt <= fifo_cnt + 3'd1;
        2'b01:   fifo_cnt <= fifo_cnt - 3'd1;
        default: fifo_cnt <= fifo_cnt;
      endcase

      // Stage B: sc/bit decode
      st_v_b     <= st_v_a;
      st_start_b <= st_start_a;
      st_last_b  <= st_last_a;
      st_lsig_b  <= st_lsig_a;
      st_era0_b  <= st_era0_a;
      st_era1_b  <= st_era1_a;
      st_sc0_b   <= sb0_w[8:3];
      st_b0_b    <= sb0_w[2:0];
      st_sc1_b   <= sb1_w[8:3];
      st_b1_b    <= sb1_w[2:0];

      // Output Stage: LLR RAM read + erasure mux
      vit_valid     <= st_v_b;
      vit_blk_start <= st_v_b && st_start_b;
      vit_blk_last  <= st_v_b && st_last_b;
      vit_is_lsig   <= st_lsig_b;
      vit_llr0      <= (st_v_b && !st_era0_b) ? rd_val_a : 4'sd0;
      vit_llr1      <= (st_v_b && !st_era1_b) ? rd_val_b : 4'sd0;
    end
  end

endmodule
