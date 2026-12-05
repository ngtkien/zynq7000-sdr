`timescale 1ns/1ps
// IEEE 802.11a/g L-SIG parser + 7-bit self-sync descrambler + 32-bit LE PSDU packer + IEEE CRC-32 FCS checker (100 MHz).
// - L-SIG mode (in_is_lsig=1): parses 24 decoded bits, checks rate_code[3]==1, even parity ^(lsig[17:0])==0,
//   tail lsig[23:18]==0, and 4 <= psdu_len <= 2044; computes exact n_data_syms = ceil((16 + 8*psdu_len + 6) / N_DBPS);
//   pulses lsig_ok_pulse (+ rate_valid) or lsig_bad_pulse.
// - DATA mode (in_is_lsig=0): recovers 7-bit LFSR (x^7+x^4+1) state from first 7 bits (matching _descramble),
//   verifies SERVICE[15:0]==0, emits 32-bit LE PSDU words (wr_word_en/wr_word_addr[8:0]/wr_word_data[31:0]),
//   and checks reflected IEEE CRC-32 (0xEDB88320, ~crc == last 4 bytes LE) -> pkt_done_pulse + fcs_ok + service_ok.
module ofdm_descram_fcs (
  input  wire        clk,
  input  wire        rst,
  input  wire        pkt_start,
  input  wire        research_256qam_en,
  input  wire        in_valid,
  input  wire        in_blk_start,
  input  wire        in_blk_last,
  input  wire        in_is_lsig,
  input  wire        in_bit,

  output reg         lsig_ok_pulse,
  output reg         lsig_bad_pulse,
  output reg         rate_valid,
  output reg  [3:0]  rate_code,
  output reg  [11:0] psdu_len,
  output reg  [15:0] n_data_syms,

  output reg         wr_word_en,
  output reg  [8:0]  wr_word_addr,
  output reg  [31:0] wr_word_data,

  output reg         pkt_done_pulse,
  output reg         fcs_ok,
  output reg         service_ok
);

  // -------------------------------------------------------------------------
  // 1. L-SIG accumulator, validator, and 2^22 reciprocal ceil divider
  // -------------------------------------------------------------------------
  reg  [23:0] lsig_bits_r;
  reg  [4:0]  lsig_idx_r;
  reg         lsig_calc_s1;
  reg         lsig_calc_s2;
  reg  [14:0] lsig_total_r;
  reg  [17:0] lsig_recip_r;
  reg  [32:0] lsig_prod_r;

  wire [4:0]  eff_lsig_idx_w = (pkt_start || in_blk_start) ? 5'd0 : lsig_idx_r;

  function [8:0] get_ndbps;
    input [3:0] rc;
    begin
      case (rc)
        4'hB:    get_ndbps = 9'd24;  // 6 Mbps
        4'hF:    get_ndbps = 9'd36;  // 9 Mbps
        4'hA:    get_ndbps = 9'd48;  // 12 Mbps
        4'hE:    get_ndbps = 9'd72;  // 18 Mbps
        4'h9:    get_ndbps = 9'd96;  // 24 Mbps
        4'hD:    get_ndbps = 9'd144; // 36 Mbps
        4'h8:    get_ndbps = 9'd192; // 48 Mbps
        4'hC:    get_ndbps = 9'd216; // 54 Mbps
        4'h5:    get_ndbps = 9'd288; // 72 Mbps (research 256-QAM R=3/4)
        default: get_ndbps = 9'd24;
      endcase
    end
  endfunction

  // ceil(2^22 / N_DBPS): exact for all L in [4..2044]
  function [17:0] get_recip_q22;
    input [3:0] rc;
    begin
      case (rc)
        4'hB:    get_recip_q22 = 18'd174763; // 24
        4'hF:    get_recip_q22 = 18'd116509; // 36
        4'hA:    get_recip_q22 = 18'd87382;  // 48
        4'hE:    get_recip_q22 = 18'd58255;  // 72
        4'h9:    get_recip_q22 = 18'd43691;  // 96
        4'hD:    get_recip_q22 = 18'd29128;  // 144
        4'h8:    get_recip_q22 = 18'd21846;  // 192
        4'hC:    get_recip_q22 = 18'd19419;  // 216
        4'h5:    get_recip_q22 = 18'd14564;  // 288
        default: get_recip_q22 = 18'd174763;
      endcase
    end
  endfunction

  // -------------------------------------------------------------------------
  // 2. DATA descrambler, 32-bit LE packer, and bit-serial IEEE CRC-32
  // -------------------------------------------------------------------------
  reg  [15:0] data_bit_cnt;
  reg  [6:0]  scram_sr;
  reg  [2:0]  psdu_bit_in_byte;
  reg  [11:0] psdu_byte_cnt;
  reg         data_done_psdu;
  reg  [31:0] word_acc;
  reg  [31:0] crc_reg;
  reg  [31:0] last4_le;

  wire [15:0] eff_data_cnt_w = (pkt_start || in_blk_start) ? 16'd0 : data_bit_cnt;
  wire        scram_fb_w     = scram_sr[6] ^ scram_sr[3];
  wire        dec_bit_w      = (eff_data_cnt_w < 16'd7) ? 1'b0 : (scram_fb_w ^ in_bit);

  wire [4:0]  word_bit_pos_w = {psdu_byte_cnt[1:0], psdu_bit_in_byte};
  wire [31:0] word_next_w    = word_acc | ({{31{1'b0}}, dec_bit_w} << word_bit_pos_w);
  wire        crc_fb_w       = crc_reg[0] ^ dec_bit_w;
  wire [31:0] crc_next_w     = {1'b0, crc_reg[31:1]} ^ (crc_fb_w ? 32'hEDB88320 : 32'd0);

  always @(posedge clk) begin
    if (rst) begin
      lsig_ok_pulse    <= 1'b0;
      lsig_bad_pulse   <= 1'b0;
      rate_valid       <= 1'b0;
      rate_code        <= 4'd0;
      psdu_len         <= 12'd0;
      n_data_syms      <= 16'd0;
      wr_word_en       <= 1'b0;
      wr_word_addr     <= 9'd0;
      wr_word_data     <= 32'd0;
      pkt_done_pulse   <= 1'b0;
      fcs_ok           <= 1'b0;
      service_ok       <= 1'b0;

      lsig_bits_r      <= 24'd0;
      lsig_idx_r       <= 5'd0;
      lsig_calc_s1     <= 1'b0;
      lsig_calc_s2     <= 1'b0;
      lsig_total_r     <= 15'd0;
      lsig_recip_r     <= 18'd0;
      lsig_prod_r      <= 33'd0;

      data_bit_cnt     <= 16'd0;
      scram_sr         <= 7'd0;
      psdu_bit_in_byte <= 3'd0;
      psdu_byte_cnt    <= 12'd0;
      data_done_psdu   <= 1'b0;
      word_acc         <= 32'd0;
      crc_reg          <= 32'hFFFFFFFF;
      last4_le         <= 32'd0;
    end else begin
      lsig_ok_pulse  <= 1'b0;
      lsig_bad_pulse <= 1'b0;
      rate_valid     <= 1'b0;
      wr_word_en     <= 1'b0;
      pkt_done_pulse <= 1'b0;
      lsig_calc_s1   <= 1'b0;
      lsig_calc_s2   <= 1'b0;

      if (pkt_start) begin
        lsig_bits_r      <= 24'd0;
        lsig_idx_r       <= 5'd0;
        lsig_calc_s1     <= 1'b0;
        lsig_calc_s2     <= 1'b0;
        rate_code        <= 4'd0;
        psdu_len         <= 12'd0;
        n_data_syms      <= 16'd0;
        fcs_ok           <= 1'b0;
        service_ok       <= 1'b0;
        data_bit_cnt     <= 16'd0;
        scram_sr         <= 7'd0;
        psdu_bit_in_byte <= 3'd0;
        psdu_byte_cnt    <= 12'd0;
        data_done_psdu   <= 1'b0;
        word_acc         <= 32'd0;
        crc_reg          <= 32'hFFFFFFFF;
        last4_le         <= 32'd0;
      end

      // ---------------------------------------------------------------------
      // L-SIG pipeline stage 1 -> stage 2 -> output pulse
      // ---------------------------------------------------------------------
      if (!pkt_start && lsig_calc_s1) begin
        lsig_prod_r  <= lsig_total_r * lsig_recip_r;
        lsig_calc_s2 <= 1'b1;
      end
      if (!pkt_start && lsig_calc_s2) begin
        n_data_syms   <= {5'd0, lsig_prod_r[32:22]};
        lsig_ok_pulse <= 1'b1;
        rate_valid    <= 1'b1;
      end

      // ---------------------------------------------------------------------
      // Input bit stream processing
      // ---------------------------------------------------------------------
      if (in_valid) begin
        if (in_is_lsig) begin : blk_lsig_rx
          reg [23:0] cand_lsig;
          reg [3:0]  cand_rc;
          reg [11:0] cand_len;
          reg [8:0]  cand_ndbps;
          reg        cand_rc_ok;
          reg        cand_ok;

          cand_lsig = (in_blk_start ? 24'd0 : lsig_bits_r);
          if (eff_lsig_idx_w <= 5'd23) begin
            cand_lsig[eff_lsig_idx_w] = in_bit;
          end
          lsig_bits_r <= cand_lsig;
          lsig_idx_r  <= eff_lsig_idx_w + 5'd1;

          if (in_blk_last) begin
            cand_rc    = cand_lsig[3:0];
            cand_len   = cand_lsig[16:5];
            cand_ndbps = get_ndbps(cand_rc);
            cand_rc_ok = (cand_rc[3] == 1'b1) || (research_256qam_en && (cand_rc == 4'h5));
            cand_ok    = (eff_lsig_idx_w == 5'd23) &&
                         cand_rc_ok &&
                         ((^cand_lsig[17:0]) == 1'b0) &&
                         (cand_lsig[23:18] == 6'd0) &&
                         (cand_len >= 12'd4) &&
                         (cand_len <= 12'd2044);
            rate_code <= cand_rc;
            psdu_len  <= cand_len;
            if (cand_ok) begin
              lsig_total_r <= 15'd22 + {cand_len, 3'b000} + {6'd0, cand_ndbps} - 15'd1;
              lsig_recip_r <= get_recip_q22(cand_rc);
              lsig_calc_s1 <= 1'b1;
            end else begin
              lsig_bad_pulse <= 1'b1;
            end
          end
        end else begin : blk_data_rx
          reg        cur_service_ok;
          reg        cur_done_psdu;
          reg [31:0] cur_crc_next;
          reg [31:0] cur_last4_next;

          cur_service_ok = in_blk_start ? 1'b1 : service_ok;
          cur_done_psdu  = in_blk_start ? 1'b0 : data_done_psdu;
          cur_crc_next   = in_blk_start ? 32'hFFFFFFFF : crc_reg;
          cur_last4_next = in_blk_start ? 32'd0 : last4_le;

          if (in_blk_start) begin
            psdu_bit_in_byte <= 3'd0;
            psdu_byte_cnt    <= 12'd0;
            word_acc         <= 32'd0;
            crc_reg          <= 32'hFFFFFFFF;
            last4_le         <= 32'd0;
            data_done_psdu   <= 1'b0;
          end

          if (eff_data_cnt_w < 16'd7) begin
            scram_sr <= {(in_blk_start ? 6'd0 : scram_sr[5:0]), in_bit};
          end else begin
            scram_sr <= {scram_sr[5:0], scram_fb_w};
          end

          if ((eff_data_cnt_w >= 16'd7) && (eff_data_cnt_w < 16'd16)) begin
            if (dec_bit_w != 1'b0) begin
              cur_service_ok = 1'b0;
            end
          end
          service_ok   <= cur_service_ok;
          data_bit_cnt <= eff_data_cnt_w + 16'd1;

          if ((eff_data_cnt_w >= 16'd16) && !cur_done_psdu) begin
            if (psdu_byte_cnt < (psdu_len - 12'd4)) begin
              cur_crc_next = crc_next_w;
              crc_reg <= cur_crc_next;
            end else begin
              cur_last4_next = {dec_bit_w, cur_last4_next[31:1]};
              last4_le <= cur_last4_next;
            end

            if (psdu_bit_in_byte == 3'd7) begin
              psdu_bit_in_byte <= 3'd0;
              psdu_byte_cnt    <= psdu_byte_cnt + 12'd1;
              if ((psdu_byte_cnt[1:0] == 2'd3) || ((psdu_byte_cnt + 12'd1) == psdu_len)) begin
                wr_word_en   <= 1'b1;
                wr_word_addr <= psdu_byte_cnt[10:2];
                wr_word_data <= word_next_w;
                word_acc     <= 32'd0;
              end else begin
                word_acc <= word_next_w;
              end
              if ((psdu_byte_cnt + 12'd1) == psdu_len) begin
                cur_done_psdu = 1'b1;
                data_done_psdu <= 1'b1;
              end
            end else begin
              psdu_bit_in_byte <= psdu_bit_in_byte + 3'd1;
              word_acc         <= word_next_w;
            end
          end

          if (in_blk_last) begin
            pkt_done_pulse <= 1'b1;
            fcs_ok         <= cur_done_psdu && ((~cur_crc_next) == cur_last4_next);
          end
        end
      end
    end
  end

endmodule
