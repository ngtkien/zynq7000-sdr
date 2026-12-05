`timescale 1ns/1ps
// IEEE 802.11a/g Dual-Channel MIMO 100 MHz OFDM RX Decoder Top (Phase D3).
// Consumes 54-bit interleaved ch0+ch1 burst words from u_rx_to_dec_fifo:
//   {is_last[53], is_first[52], he_flag[51], close_only[50], mimo_mode[49:48],
//    i0_12[47:36], q0_12[35:24], i1_12[23:12], q1_12[11:0]}
// Strips CP (0 CP on T1; 0 CP on T2 for SISO/MRC or 16 CP on T2 for 2x2 Alamouti;
// 16+/-1 CP on L-SIG & DATA) and time-shares ONE ofdm_fft_sdf (64 cycles ch0 + 64
// cycles ch1 = 128 cycles per symbol < 400 cycles/4us) feeding ofdm_mimo_chan_eq ->
// ofdm_demap_deint -> ofdm_viterbi_k7 -> ofdm_descram_fcs -> 4-slot x 2 KiB mailbox.
module ofdm_mimo_rx_decoder (
  input  wire        clk,
  input  wire        rst,

  // Control from ofdm_mimo_csr (s_axi_aclk domain)
  input  wire        dec_en,
  input  wire        out_fft_en,
  input  wire [1:0]  strm_mode,
  input  wire        sfo_track_en,
  input  wire        research_256qam_en,
  input  wire        clear_all,
  input  wire        pkt_pop_pulse,

  // Input async FIFO read port (u_rx_to_dec_fifo, l_clk -> clk)
  output wire        in_fifo_rd_en,
  input  wire [53:0] in_fifo_rd_data,
  input  wire        in_fifo_rd_valid,
  input  wire        in_fifo_rd_empty,

  // Output async FIFO write port (u_dec_to_rx_fifo, clk -> l_clk)
  output reg         out_fifo_wr_en,
  output reg  [35:0] out_fifo_wr_data,
  input  wire        out_fifo_wr_full,

  // Burst/stream completion toggles (clk -> l_clk via 2-FF sync in frame_gate)
  output reg         dec_burst_done_tog,
  output reg         dec_strm_done_tog,

  // Synchronous 4-slot x 512-word RX Packet Mailbox BRAM read (0x800..0xFFC)
  input  wire [8:0]  rd_word_addr,
  output reg  [31:0] rd_word_data,

  // Status & telemetry (s_axi_aclk domain)
  output reg  [2:0]  pkt_avail_cnt,
  output reg         pkt_overflow,
  output wire [31:0] cur_pkt_meta,
  output reg  [31:0] lsig_ok_cnt,
  output reg  [31:0] fcs_ok_cnt,
  output reg  [31:0] fcs_bad_cnt,
  output reg  [31:0] last_sig_info,
  output wire [31:0] sfo_status,
  output wire [31:0] mimo_snr_status
);

  localparam [1:0] MODE_SISO     = 2'b00;
  localparam [1:0] MODE_MRC_1X2  = 2'b01;
  localparam [1:0] MODE_ALAMOUTI = 2'b10;

  // -------------------------------------------------------------------------
  // 1. Submodule interconnect wires
  // -------------------------------------------------------------------------
  (* DONT_TOUCH = "TRUE" *) reg pipe_rst_fft_r;
  (* DONT_TOUCH = "TRUE" *) reg pipe_rst_eq_r;
  (* DONT_TOUCH = "TRUE" *) reg pipe_rst_demap_r;
  (* DONT_TOUCH = "TRUE" *) reg pipe_rst_vit_r;
  (* DONT_TOUCH = "TRUE" *) reg pipe_rst_fcs_r;
  reg                dec_pipe_rst_r;
  wire               pipe_rst_w = rst || dec_pipe_rst_r;

  // Pass-through attribute reserved for Contract A integration on ofdm_demap_deint/ofdm_descram_fcs
  wire               unused_256qam_w = research_256qam_en;

  reg                pkt_start_r;
  reg  [1:0]         pkt_mimo_mode_r;
  reg  [1:0]         eq_mimo_mode_r;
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
  ) u_dec_fft (
    .clk           (clk),
    .rst           (pipe_rst_fft_r),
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

  wire               eq_valid_w;
  wire               eq_sym_start_w;
  wire               eq_is_lsig_w;
  wire        [5:0]  eq_sc_idx_w;
  wire signed [15:0] eq_i_w;
  wire signed [15:0] eq_q_w;
  wire        [3:0]  eq_csi_w;

  wire        [1:0]  sfo_slip_req_w;
  reg                sfo_slip_ack_r;
  wire signed [15:0] sfo_omega_q26_w;
  wire               sfo_update_valid_w;
  wire        [15:0] ch1_h_pwr_avg_w;
  wire        [15:0] last_mrc_gain_q8_w;

  assign mimo_snr_status = {last_mrc_gain_q8_w, ch1_h_pwr_avg_w};

  reg  [1:0]         sym_slip_q      [0:15];
  reg  [3:0]         sym_slip_wr_ptr;
  reg  [3:0]         sym_slip_rd_ptr;
  reg  [1:0]         fft_in_slip_r;
  wire [1:0]         fft_sym_slip_w = sym_slip_q[sym_slip_rd_ptr];

  reg  [6:0]         cur_cp_len_r;
  reg  [6:0]         cur_sym_last_r;
  reg  [1:0]         cur_sym_slip_r;
  reg  signed [7:0]  pkt_net_slips_r;
  reg  signed [15:0] cur_pkt_omega_q26_r;
  reg  [7:0]         total_sfo_slips_r;
  reg  signed [7:0]  last_pkt_net_slips_r;
  reg  signed [15:0] last_pkt_omega_q26_r;

  assign sfo_status = {total_sfo_slips_r, last_pkt_net_slips_r, last_pkt_omega_q26_r};

  ofdm_mimo_chan_eq u_dec_eq (
    .clk              (clk),
    .rst              (pipe_rst_eq_r),
    .pkt_start        (pkt_start_r),
    .mimo_mode        (eq_mimo_mode_r),
    .sfo_track_en     (sfo_track_en),
    .fft_valid        (fft_out_valid_w),
    .fft_sym_first    (fft_out_sym_first_w),
    .fft_sym_slip     (fft_sym_slip_w),
    .fft_bin_idx      (fft_out_bin_idx_w),
    .fft_i            (fft_out_i_w),
    .fft_q            (fft_out_q_w),
    .sfo_slip_req     (sfo_slip_req_w),
    .sfo_slip_ack     (sfo_slip_ack_r),
    .sfo_omega_q26    (sfo_omega_q26_w),
    .sfo_update_valid (sfo_update_valid_w),
    .eq_valid         (eq_valid_w),
    .eq_sym_start     (eq_sym_start_w),
    .eq_is_lsig       (eq_is_lsig_w),
    .eq_sc_idx        (eq_sc_idx_w),
    .eq_i             (eq_i_w),
    .eq_q             (eq_q_w),
    .eq_csi           (eq_csi_w),
    .ch1_h_pwr_avg    (ch1_h_pwr_avg_w),
    .last_mrc_gain_q8 (last_mrc_gain_q8_w)
  );

  wire               rate_valid_w;
  wire        [3:0]  rate_code_w;
  wire        [11:0] psdu_len_w;
  wire        [15:0] n_data_syms_w;

  wire               vit_valid_w;
  wire               vit_blk_start_w;
  wire               vit_blk_last_w;
  wire               vit_is_lsig_w;
  wire signed [3:0]  vit_llr0_w;
  wire signed [3:0]  vit_llr1_w;

  ofdm_demap_deint u_dec_demap (
    .clk           (clk),
    .rst           (pipe_rst_demap_r),
    .pkt_start     (pkt_start_r),
    .eq_valid      (eq_valid_w),
    .eq_sym_start  (eq_sym_start_w),
    .eq_is_lsig    (eq_is_lsig_w),
    .eq_i          (eq_i_w),
    .eq_q          (eq_q_w),
    .eq_csi        (eq_csi_w),
    .rate_valid    (rate_valid_w),
    .rate_code     (rate_code_w),
    .n_data_syms   (n_data_syms_w),
    .vit_valid     (vit_valid_w),
    .vit_blk_start (vit_blk_start_w),
    .vit_blk_last  (vit_blk_last_w),
    .vit_is_lsig   (vit_is_lsig_w),
    .vit_llr0      (vit_llr0_w),
    .vit_llr1      (vit_llr1_w)
  );

  wire        vit_out_valid_w;
  wire        vit_out_blk_start_w;
  wire        vit_out_blk_last_w;
  wire        vit_out_is_lsig_w;
  wire        vit_out_bit_w;

  ofdm_viterbi_k7 u_dec_vit (
    .clk           (clk),
    .rst           (pipe_rst_vit_r),
    .pkt_start     (pkt_start_r),
    .in_valid      (vit_valid_w),
    .in_blk_start  (vit_blk_start_w),
    .in_blk_last   (vit_blk_last_w),
    .in_is_lsig    (vit_is_lsig_w),
    .in_llr0       (vit_llr0_w),
    .in_llr1       (vit_llr1_w),
    .out_valid     (vit_out_valid_w),
    .out_blk_start (vit_out_blk_start_w),
    .out_blk_last  (vit_out_blk_last_w),
    .out_is_lsig   (vit_out_is_lsig_w),
    .out_bit       (vit_out_bit_w)
  );

  wire        lsig_ok_pulse_w;
  wire        lsig_bad_pulse_w;
  wire        wr_word_en_w;
  wire [8:0]  wr_word_addr_w;
  wire [31:0] wr_word_data_w;
  wire        pkt_done_pulse_w;
  wire        fcs_ok_w;
  wire        service_ok_w;

  ofdm_descram_fcs u_dec_fcs (
    .clk            (clk),
    .rst            (pipe_rst_fcs_r),
    .pkt_start      (pkt_start_r),
    .in_valid       (vit_out_valid_w),
    .in_blk_start   (vit_out_blk_start_w),
    .in_blk_last    (vit_out_blk_last_w),
    .in_is_lsig     (vit_out_is_lsig_w),
    .in_bit         (vit_out_bit_w),
    .lsig_ok_pulse  (lsig_ok_pulse_w),
    .lsig_bad_pulse (lsig_bad_pulse_w),
    .rate_valid     (rate_valid_w),
    .rate_code      (rate_code_w),
    .psdu_len       (psdu_len_w),
    .n_data_syms    (n_data_syms_w),
    .wr_word_en     (wr_word_en_w),
    .wr_word_addr   (wr_word_addr_w),
    .wr_word_data   (wr_word_data_w),
    .pkt_done_pulse (pkt_done_pulse_w),
    .fcs_ok         (fcs_ok_w),
    .service_ok     (service_ok_w)
  );

  // -------------------------------------------------------------------------
  // 2. 4-slot x 512-word RX Decoded Packet Ring BRAM (2048 x 32-bit, TDP)
  // -------------------------------------------------------------------------
  (* ram_style = "block" *) reg [31:0] pkt_ring_bram [0:2047];

  reg  [1:0]  wr_slot;
  reg  [1:0]  rd_slot;
  reg         slot_fcs_ok   [0:3];
  reg         slot_he_flag  [0:3];
  reg  [3:0]  slot_rate     [0:3];
  reg  [11:0] slot_psdu_len [0:3];

  reg         cur_pkt_he_r;
  reg         cur_pkt_drop_r;
  reg  [15:0] pkt_seq_cnt;

  wire        ring_full_w = (pkt_avail_cnt == 3'd4);
  wire        bram_wr_en_w = wr_word_en_w && !cur_pkt_drop_r;

  reg         strm_bram_rd_en;
  reg  [1:0]  strm_bram_slot;
  reg  [8:0]  strm_bram_word_addr;
  reg  [31:0] strm_bram_rd_data;

  wire [10:0] port_a_addr_w = bram_wr_en_w ? {wr_slot, wr_word_addr_w} : {strm_bram_slot, strm_bram_word_addr};

  always @(posedge clk) begin
    if (bram_wr_en_w) begin
      pkt_ring_bram[port_a_addr_w] <= wr_word_data_w;
    end else if (strm_bram_rd_en) begin
      strm_bram_rd_data <= pkt_ring_bram[port_a_addr_w];
    end
  end

  always @(posedge clk) begin
    rd_word_data <= pkt_ring_bram[{rd_slot, rd_word_addr}];
  end

  wire        head_fcs_ok_w = (pkt_avail_cnt != 3'd0) ? slot_fcs_ok[rd_slot]   : 1'b0;
  wire        head_he_w     = (pkt_avail_cnt != 3'd0) ? slot_he_flag[rd_slot]  : 1'b0;
  wire [3:0]  head_rate_w   = (pkt_avail_cnt != 3'd0) ? slot_rate[rd_slot]     : 4'd0;
  wire [11:0] head_len_w    = (pkt_avail_cnt != 3'd0) ? slot_psdu_len[rd_slot] : 12'd0;

  assign cur_pkt_meta = {head_fcs_ok_w, head_he_w, 2'd0, head_rate_w,
                         pkt_overflow, pkt_avail_cnt, 8'd0, head_len_w};

  // -------------------------------------------------------------------------
  // 3. 256-entry output skid FIFO + 64-entry ch1 symbol buffer (distributed RAM)
  // -------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [31:0] skid_mem [0:255];
  reg  [7:0]  skid_wr_ptr, skid_rd_ptr;
  reg  [8:0]  skid_count;
  reg         skid_wr_en_r;
  reg  [31:0] skid_wr_data_r;

  wire        skid_full_w        = (skid_count == 9'd256);
  wire        skid_almost_full_w = (skid_count >= 9'd64);
  wire        skid_empty_w       = (skid_count == 9'd0);
  wire        skid_wr_fire_w     = skid_wr_en_r && !skid_full_w;
  wire        skid_pop_fire_w    = !skid_empty_w && !out_fifo_wr_full;

  always @(posedge clk) begin
    if (skid_wr_fire_w) begin
      skid_mem[skid_wr_ptr] <= skid_wr_data_r;
    end
  end

  always @(posedge clk) begin
    if (rst || clear_all) begin
      skid_wr_ptr <= 8'd0; skid_rd_ptr <= 8'd0; skid_count <= 9'd0;
      out_fifo_wr_en <= 1'b0; out_fifo_wr_data <= 36'd0;
    end else begin
      if (skid_wr_fire_w)  skid_wr_ptr <= skid_wr_ptr + 8'd1;
      if (skid_pop_fire_w) skid_rd_ptr <= skid_rd_ptr + 8'd1;
      case ({skid_wr_fire_w, skid_pop_fire_w})
        2'b10:   skid_count <= skid_count + 9'd1;
        2'b01:   skid_count <= skid_count - 9'd1;
        default: skid_count <= skid_count;
      endcase
      out_fifo_wr_en <= skid_pop_fire_w;
      if (skid_pop_fire_w) begin
        out_fifo_wr_data <= {4'd0, skid_mem[skid_rd_ptr]};
      end
    end
  end

  (* ram_style = "distributed" *) reg [23:0] ch1_sym_buf [0:63];
  reg  [5:0]  ch1_rd_idx;
  wire [23:0] ch1_rd_word_w = ch1_sym_buf[ch1_rd_idx];
  wire [11:0] ch1_rd_i12_w  = ch1_rd_word_w[23:12];
  wire [11:0] ch1_rd_q12_w  = ch1_rd_word_w[11:0];

  // -------------------------------------------------------------------------
  // 4. Input FIFO consumer, CP stripper, and time-shared ch0/ch1 FFT feeder
  // -------------------------------------------------------------------------
  localparam [2:0] RX_IDLE         = 3'd0;
  localparam [2:0] RX_ACTIVE       = 3'd1;
  localparam [2:0] RX_FEED_CH1     = 3'd2;
  localparam [2:0] RX_DRAIN_SKIP   = 3'd3;
  localparam [2:0] RX_WAIT_PIPE    = 3'd4;
  localparam [2:0] RX_RESTART_PIPE = 3'd5;
  localparam [2:0] RX_CLEAN_PIPE   = 3'd6;
  localparam [2:0] RX_FEED_SECOND  = 3'd7;

  localparam [2:0] STRM_IDLE       = 3'd0;
  localparam [2:0] STRM_HDR0       = 3'd1;
  localparam [2:0] STRM_HDR1       = 3'd2;
  localparam [2:0] STRM_RD_WAIT    = 3'd3;
  localparam [2:0] STRM_PSDU       = 3'd4;

  reg  [2:0]  rx_state;
  reg  [1:0]  rst_hold_cnt;
  reg  [11:0] wait_pipe_cnt;

  reg         saved_first_v_r;
  reg         saved_first_he_r;
  reg  [1:0]  saved_first_mode_r;
  reg  [11:0] saved_first_i0_r, saved_first_q0_r, saved_first_i1_r, saved_first_q1_r;

  reg         saved_second_v_r;
  reg         saved_second_last_r;
  reg         saved_second_close_r;
  reg  [11:0] saved_second_i0_r, saved_second_q0_r, saved_second_i1_r, saved_second_q1_r;

  reg         ch1_pend_done_r;
  reg         ch1_pend_is_last_r;
  reg         ch1_pend_trunc_r;
  reg         ch1_pend_lsig_sym_r;

  reg  [15:0] rx_sym_idx;
  reg  [6:0]  rx_smp_in_sym;
  reg  [15:0] ofdm_syms_fed;
  reg  [15:0] fft_syms_fed;
  reg  [15:0] fft_syms_out;
  reg  [15:0] eq_syms_out;

  reg         pkt_lsig_done_r;
  reg         pkt_lsig_ok_r;
  reg  [15:0] pkt_n_data_syms_r;
  reg         pkt_data_done_r;
  reg         pkt_done_seen_r;
  reg         pkt_trunc_r;
  reg         burst_done_sent_r;
  reg         strm_done_pending_r;

  reg  [2:0]  strm_state;
  reg  [9:0]  strm_words_rem;
  reg         strm_pend_fcs_ok;
  reg         strm_pend_he;
  reg  [3:0]  strm_pend_rate;
  reg  [11:0] strm_pend_len;
  reg  [15:0] strm_pend_seq;

  // 1-entry input FIFO skid register so 1-cycle registered rd_valid words arriving
  // right after transitioning into RX_FEED_CH1 or wait_lsig_pause_w are never lost.
  reg         hold_v_r;
  reg  [53:0] hold_data_r;

  wire        in_beat_valid_w = hold_v_r || in_fifo_rd_valid;
  wire [53:0] in_beat_data_w  = hold_v_r ? hold_data_r : in_fifo_rd_data;

  wire        in_is_last_w    = in_beat_data_w[53];
  wire        in_is_first_w   = in_beat_data_w[52];
  wire        in_he_flag_w    = in_beat_data_w[51];
  wire        in_close_only_w = in_beat_data_w[50];
  wire [1:0]  in_mimo_mode_w  = in_beat_data_w[49:48];
  wire [11:0] in_i0_12_w      = in_beat_data_w[47:36];
  wire [11:0] in_q0_12_w      = in_beat_data_w[35:24];
  wire [11:0] in_i1_12_w      = in_beat_data_w[23:12];
  wire [11:0] in_q1_12_w      = in_beat_data_w[11:0];

  wire        dec_pipe_active_w  = dec_en || out_fft_en || (strm_mode != 2'b00);
  wire [15:0] eq_syms_expected_w = (pkt_mimo_mode_r == MODE_ALAMOUTI) ?
                                   ((ofdm_syms_fed > 16'd3) ? (ofdm_syms_fed - 16'd3) : 16'd0) :
                                   ((ofdm_syms_fed > 16'd2) ? (ofdm_syms_fed - 16'd2) : 16'd0);
  wire        fft_flushed_w      = (fft_syms_out >= fft_syms_fed);
  wire        eq_flushed_w       = (eq_syms_out >= eq_syms_expected_w);

  wire [15:0] n_data_syms_tx_w   = (pkt_mimo_mode_r == MODE_ALAMOUTI) ?
                                   (pkt_n_data_syms_r + {15'd0, pkt_n_data_syms_r[0]}) :
                                   pkt_n_data_syms_r;
  wire [15:0] last_data_sym_w    = (pkt_mimo_mode_r == MODE_ALAMOUTI) ?
                                   (16'd3 + n_data_syms_tx_w) :
                                   (16'd2 + n_data_syms_tx_w);
  wire [15:0] lsig_pause_sym_w   = (pkt_mimo_mode_r == MODE_ALAMOUTI) ? 16'd4 : 16'd3;

  wire        wait_lsig_pause_w  = (rx_state == RX_ACTIVE) && (rx_sym_idx >= lsig_pause_sym_w) && !pkt_lsig_done_r;
  wire        rx_pause_in_w      = (rx_state == RX_FEED_CH1) ||
                                   (rx_state == RX_WAIT_PIPE) || (rx_state == RX_RESTART_PIPE) ||
                                   (rx_state == RX_CLEAN_PIPE) || (rx_state == RX_FEED_SECOND) ||
                                   ((rx_state == RX_IDLE) && saved_first_v_r);
  wire        can_consume_in_w   = !clear_all && !rx_pause_in_w && !wait_lsig_pause_w &&
                                   (strm_state == STRM_IDLE) && !skid_almost_full_w &&
                                   !((rx_state == RX_IDLE) && (pipe_rst_fft_r || !dec_pipe_active_w)) &&
                                   !((rx_state == RX_ACTIVE) && !dec_pipe_active_w);
  wire        can_read_in_fifo_w = !in_fifo_rd_empty &&
                                   !hold_v_r &&
                                   !rx_pause_in_w &&
                                   !wait_lsig_pause_w &&
                                   (strm_state == STRM_IDLE) &&
                                   !skid_almost_full_w;
  assign in_fifo_rd_en = can_read_in_fifo_w;

  wire        do_pop_w   = pkt_pop_pulse && (pkt_avail_cnt != 3'd0);
  wire        pkt_good_w = fcs_ok_w && service_ok_w;
  wire        drop_pkt_w = cur_pkt_drop_r || (ring_full_w && !do_pop_w);
  wire        do_push_w  = pkt_done_pulse_w && !drop_pkt_w;

  // Ch1 symbol buffer write during active sample window of RX_ACTIVE / RX_IDLE / RX_FEED_SECOND
  reg         ch1_buf_wr_en_w;
  reg  [5:0]  ch1_buf_wr_addr_w;
  reg  [23:0] ch1_buf_wr_data_w;

  always @(*) begin
    ch1_buf_wr_en_w   = 1'b0;
    ch1_buf_wr_addr_w = 6'd0;
    ch1_buf_wr_data_w = 24'd0;
    if (rx_state == RX_IDLE) begin
      if (saved_first_v_r && dec_pipe_active_w) begin
        ch1_buf_wr_en_w   = (saved_first_mode_r != MODE_SISO);
        ch1_buf_wr_addr_w = 6'd0;
        ch1_buf_wr_data_w = {saved_first_i1_r, saved_first_q1_r};
      end else if (!pipe_rst_fft_r && in_beat_valid_w && in_is_first_w && !in_is_last_w && dec_pipe_active_w) begin
        ch1_buf_wr_en_w   = (in_mimo_mode_w != MODE_SISO);
        ch1_buf_wr_addr_w = 6'd0;
        ch1_buf_wr_data_w = {in_i1_12_w, in_q1_12_w};
      end
    end else if (rx_state == RX_FEED_SECOND) begin
      if (!saved_second_close_r) begin
        ch1_buf_wr_en_w   = (pkt_mimo_mode_r != MODE_SISO);
        ch1_buf_wr_addr_w = 6'd1;
        ch1_buf_wr_data_w = {saved_second_i1_r, saved_second_q1_r};
      end
    end else if (rx_state == RX_ACTIVE) begin
      if (dec_pipe_active_w && in_beat_valid_w && !in_is_first_w && !(in_is_last_w && in_close_only_w) &&
          (pkt_mimo_mode_r != MODE_SISO)) begin
        if (rx_sym_idx == 16'd0) begin
          ch1_buf_wr_en_w   = 1'b1;
          ch1_buf_wr_addr_w = rx_smp_in_sym[5:0];
          ch1_buf_wr_data_w = {in_i1_12_w, in_q1_12_w};
        end else if ((rx_sym_idx == 16'd1) && (pkt_mimo_mode_r != MODE_ALAMOUTI)) begin
          ch1_buf_wr_en_w   = 1'b1;
          ch1_buf_wr_addr_w = rx_smp_in_sym[5:0];
          ch1_buf_wr_data_w = {in_i1_12_w, in_q1_12_w};
        end else if (rx_smp_in_sym >= cur_cp_len_r) begin
          ch1_buf_wr_en_w   = 1'b1;
          ch1_buf_wr_addr_w = rx_smp_in_sym - cur_cp_len_r;
          ch1_buf_wr_data_w = {in_i1_12_w, in_q1_12_w};
        end
      end
    end
  end

  always @(posedge clk) begin
    if (ch1_buf_wr_en_w) begin
      ch1_sym_buf[ch1_buf_wr_addr_w] <= ch1_buf_wr_data_w;
    end
  end

  integer idx;
  always @(posedge clk) begin
    if (rst) begin
      hold_v_r <= 1'b0; hold_data_r <= 54'd0;
      pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1; pipe_rst_demap_r <= 1'b1;
      pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1; dec_pipe_rst_r <= 1'b0;
      pkt_start_r <= 1'b0; pkt_mimo_mode_r <= MODE_MRC_1X2; eq_mimo_mode_r <= MODE_MRC_1X2;
      fft_sym_start_r <= 1'b0; fft_in_valid_r <= 1'b0;
      fft_in_i_r <= 16'sd0; fft_in_q_r <= 16'sd0;
      dec_burst_done_tog <= 1'b0; dec_strm_done_tog <= 1'b0;

      wr_slot <= 2'd0; rd_slot <= 2'd0; pkt_avail_cnt <= 3'd0; pkt_overflow <= 1'b0;
      lsig_ok_cnt <= 32'd0; fcs_ok_cnt <= 32'd0; fcs_bad_cnt <= 32'd0; last_sig_info <= 32'd0;
      total_sfo_slips_r <= 8'd0; last_pkt_net_slips_r <= 8'sd0; last_pkt_omega_q26_r <= 16'sd0;
      cur_pkt_omega_q26_r <= 16'sd0; pkt_net_slips_r <= 8'sd0;
      cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
      sfo_slip_ack_r <= 1'b0; fft_in_slip_r <= 2'd0;
      sym_slip_wr_ptr <= 4'd0; sym_slip_rd_ptr <= 4'd0;
      for (idx = 0; idx < 16; idx = idx + 1) sym_slip_q[idx] <= 2'd0;
      pkt_seq_cnt <= 16'd0;
      for (idx = 0; idx < 4; idx = idx + 1) begin
        slot_fcs_ok[idx] <= 1'b0; slot_he_flag[idx] <= 1'b0;
        slot_rate[idx] <= 4'd0; slot_psdu_len[idx] <= 12'd0;
      end

      cur_pkt_he_r <= 1'b0; cur_pkt_drop_r <= 1'b0;
      rx_state <= RX_IDLE; rst_hold_cnt <= 2'd0; wait_pipe_cnt <= 12'd0;
      saved_first_v_r <= 1'b0; saved_first_he_r <= 1'b0; saved_first_mode_r <= MODE_MRC_1X2;
      saved_first_i0_r <= 12'd0; saved_first_q0_r <= 12'd0; saved_first_i1_r <= 12'd0; saved_first_q1_r <= 12'd0;
      saved_second_v_r <= 1'b0; saved_second_last_r <= 1'b0; saved_second_close_r <= 1'b0;
      saved_second_i0_r <= 12'd0; saved_second_q0_r <= 12'd0; saved_second_i1_r <= 12'd0; saved_second_q1_r <= 12'd0;
      ch1_rd_idx <= 6'd0; ch1_pend_done_r <= 1'b0; ch1_pend_is_last_r <= 1'b0;
      ch1_pend_trunc_r <= 1'b0; ch1_pend_lsig_sym_r <= 1'b0;

      rx_sym_idx <= 16'd0; rx_smp_in_sym <= 7'd0;
      ofdm_syms_fed <= 16'd0; fft_syms_fed <= 16'd0; fft_syms_out <= 16'd0; eq_syms_out <= 16'd0;
      pkt_lsig_done_r <= 1'b0; pkt_lsig_ok_r <= 1'b0; pkt_n_data_syms_r <= 16'd0;
      pkt_data_done_r <= 1'b0; pkt_done_seen_r <= 1'b0; pkt_trunc_r <= 1'b0;
      burst_done_sent_r <= 1'b0; strm_done_pending_r <= 1'b0;

      skid_wr_en_r <= 1'b0; skid_wr_data_r <= 32'd0;
      strm_state <= STRM_IDLE; strm_bram_rd_en <= 1'b0;
      strm_bram_slot <= 2'd0; strm_bram_word_addr <= 9'd0; strm_words_rem <= 10'd0;
      strm_pend_fcs_ok <= 1'b0; strm_pend_he <= 1'b0;
      strm_pend_rate <= 4'd0; strm_pend_len <= 12'd0; strm_pend_seq <= 16'd0;
    end else begin
      pkt_start_r     <= 1'b0;
      fft_sym_start_r <= 1'b0;
      fft_in_valid_r  <= 1'b0;
      sfo_slip_ack_r  <= 1'b0;
      skid_wr_en_r    <= 1'b0;
      strm_bram_rd_en <= 1'b0;

      if (pipe_rst_w) begin
        sym_slip_wr_ptr <= 4'd0;
        sym_slip_rd_ptr <= 4'd0;
      end else if (pkt_start_r) begin
        sym_slip_q[0]   <= fft_in_slip_r;
        sym_slip_wr_ptr <= (fft_in_valid_r && fft_sym_start_r) ? 4'd1 : 4'd0;
        sym_slip_rd_ptr <= 4'd0;
      end else begin
        if (fft_in_valid_r && fft_sym_start_r) begin
          sym_slip_q[sym_slip_wr_ptr] <= fft_in_slip_r;
          sym_slip_wr_ptr             <= sym_slip_wr_ptr + 4'd1;
        end
        if (fft_out_valid_w && fft_out_sym_first_w) begin
          sym_slip_rd_ptr <= sym_slip_rd_ptr + 4'd1;
        end
      end

      if (pkt_start_r) begin
        cur_pkt_omega_q26_r <= 16'sd0;
      end else if (sfo_update_valid_w) begin
        cur_pkt_omega_q26_r <= sfo_omega_q26_w;
      end

      // Counters & 4-slot Packet Ring bookkeeping
      if (clear_all) begin
        wr_slot <= 2'd0; rd_slot <= 2'd0; pkt_avail_cnt <= 3'd0; pkt_overflow <= 1'b0;
        lsig_ok_cnt <= 32'd0; fcs_ok_cnt <= 32'd0; fcs_bad_cnt <= 32'd0; last_sig_info <= 32'd0;
        total_sfo_slips_r <= 8'd0; last_pkt_net_slips_r <= 8'sd0; last_pkt_omega_q26_r <= 16'sd0;
        cur_pkt_omega_q26_r <= 16'sd0; pkt_net_slips_r <= 8'sd0;
        cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
        hold_v_r <= 1'b0;
        pkt_seq_cnt <= 16'd0; strm_state <= STRM_IDLE;
        saved_first_v_r <= 1'b0; saved_second_v_r <= 1'b0; saved_second_close_r <= 1'b0;
        ofdm_syms_fed <= 16'd0; fft_syms_fed <= 16'd0; fft_syms_out <= 16'd0; eq_syms_out <= 16'd0;
        pkt_lsig_done_r <= 1'b0; pkt_lsig_ok_r <= 1'b0; pkt_n_data_syms_r <= 16'd0;
        pkt_data_done_r <= 1'b0; pkt_done_seen_r <= 1'b0; pkt_trunc_r <= 1'b0;
        burst_done_sent_r <= 1'b0; strm_done_pending_r <= 1'b0;
        dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
        pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
        rst_hold_cnt <= 2'd1; rx_state <= RX_CLEAN_PIPE;
      end else begin
        if (lsig_ok_pulse_w && (lsig_ok_cnt != 32'hFFFFFFFF)) begin
          lsig_ok_cnt <= lsig_ok_cnt + 32'd1;
        end
        if (pkt_done_pulse_w) begin
          if (pkt_good_w) begin
            if (fcs_ok_cnt != 32'hFFFFFFFF) fcs_ok_cnt <= fcs_ok_cnt + 32'd1;
          end else begin
            if (fcs_bad_cnt != 32'hFFFFFFFF) fcs_bad_cnt <= fcs_bad_cnt + 32'd1;
          end
          last_sig_info        <= {pkt_good_w, cur_pkt_he_r, 2'd0, rate_code_w, 12'd0, psdu_len_w};
          last_pkt_net_slips_r <= pkt_net_slips_r;
          last_pkt_omega_q26_r <= cur_pkt_omega_q26_r;
          pkt_seq_cnt          <= pkt_seq_cnt + 16'd1;
          if (drop_pkt_w) begin
            pkt_overflow <= 1'b1;
          end else begin
            slot_fcs_ok[wr_slot]   <= pkt_good_w;
            slot_he_flag[wr_slot]  <= cur_pkt_he_r;
            slot_rate[wr_slot]     <= rate_code_w;
            slot_psdu_len[wr_slot] <= psdu_len_w;
            wr_slot                <= wr_slot + 2'd1;
          end
        end
        if (do_pop_w) rd_slot <= rd_slot + 2'd1;
        case ({do_push_w, do_pop_w})
          2'b10:   pkt_avail_cnt <= pkt_avail_cnt + 3'd1;
          2'b01:   pkt_avail_cnt <= pkt_avail_cnt - 3'd1;
          default: pkt_avail_cnt <= pkt_avail_cnt;
        endcase
      end

      // FFT / Eq symbol output counters & L-SIG events
      if (!clear_all && !dec_pipe_rst_r) begin
        if (fft_out_valid_w && (fft_out_bin_idx_w == 6'd63)) begin
          fft_syms_out <= fft_syms_out + 16'd1;
        end
        if (eq_valid_w && (eq_sc_idx_w == 6'd47)) begin
          eq_syms_out <= eq_syms_out + 16'd1;
        end
        if (lsig_ok_pulse_w) begin
          pkt_lsig_done_r   <= 1'b1;
          pkt_lsig_ok_r     <= 1'b1;
          pkt_n_data_syms_r <= n_data_syms_w;
        end else if (lsig_bad_pulse_w) begin
          pkt_lsig_done_r <= 1'b1;
          pkt_lsig_ok_r   <= 1'b0;
          if (!burst_done_sent_r) begin
            dec_burst_done_tog <= ~dec_burst_done_tog;
            burst_done_sent_r  <= 1'b1;
          end
          if (rx_state == RX_ACTIVE) rx_state <= RX_DRAIN_SKIP;
        end
        if (pkt_done_pulse_w) pkt_done_seen_r <= 1'b1;
      end

      // Return stream output feeder
      if (!clear_all && !dec_pipe_rst_r) begin
        if (strm_mode == 2'b00) begin
          if (out_fft_en && fft_out_valid_w) begin
            skid_wr_en_r   <= 1'b1;
            skid_wr_data_r <= {fft_out_i_w, fft_out_q_w};
          end
        end else if (strm_mode == 2'b01) begin
          if (eq_valid_w) begin
            skid_wr_en_r   <= 1'b1;
            skid_wr_data_r <= {eq_i_w, eq_q_w};
          end
        end else if (strm_mode == 2'b10) begin
          case (strm_state)
            STRM_IDLE: begin
              if (do_push_w && pkt_good_w) begin
                strm_pend_fcs_ok <= 1'b1; strm_pend_he <= cur_pkt_he_r;
                strm_pend_rate <= rate_code_w; strm_pend_len <= psdu_len_w;
                strm_pend_seq <= pkt_seq_cnt; strm_bram_slot <= wr_slot;
                strm_state <= STRM_HDR0;
              end
            end
            STRM_HDR0: begin
              if (!skid_almost_full_w) begin
                skid_wr_en_r   <= 1'b1;
                skid_wr_data_r <= {16'h0FD4, strm_pend_fcs_ok, strm_pend_he, 2'd0, strm_pend_rate, 8'd0};
                strm_state     <= STRM_HDR1;
              end
            end
            STRM_HDR1: begin
              if (!skid_almost_full_w) begin
                skid_wr_en_r        <= 1'b1;
                skid_wr_data_r      <= {4'd0, strm_pend_len, strm_pend_seq};
                strm_bram_word_addr <= 9'd0;
                strm_words_rem      <= ({1'b0, strm_pend_len[11:2]} + (|strm_pend_len[1:0] ? 10'd1 : 10'd0));
                if (strm_pend_len == 12'd0) strm_state <= STRM_IDLE;
                else begin strm_bram_rd_en <= 1'b1; strm_state <= STRM_RD_WAIT; end
              end
            end
            STRM_RD_WAIT: strm_state <= STRM_PSDU;
            STRM_PSDU: begin
              if (!skid_almost_full_w) begin
                skid_wr_en_r   <= 1'b1;
                skid_wr_data_r <= {strm_bram_rd_data[15:0], strm_bram_rd_data[31:16]};
                if (strm_words_rem <= 10'd1) strm_state <= STRM_IDLE;
                else begin
                  strm_words_rem <= strm_words_rem - 10'd1;
                  strm_bram_word_addr <= strm_bram_word_addr + 9'd1;
                  strm_bram_rd_en <= 1'b1;
                  strm_state <= STRM_RD_WAIT;
                end
              end
            end
            default: strm_state <= STRM_IDLE;
          endcase
        end
      end

      // 1-entry FIFO hold/consume management
      if (!clear_all) begin
        if (hold_v_r) begin
          if (can_consume_in_w) begin
            hold_v_r <= in_fifo_rd_valid;
            if (in_fifo_rd_valid) hold_data_r <= in_fifo_rd_data;
          end
        end else if (in_fifo_rd_valid && !can_consume_in_w) begin
          hold_v_r    <= 1'b1;
          hold_data_r <= in_fifo_rd_data;
        end
      end

      // Main RX burst consumer + CP-stripping + ch0/ch1 FFT time-share FSM
      if (!clear_all) begin
        case (rx_state)
          RX_IDLE: begin
            dec_pipe_rst_r <= 1'b0; pipe_rst_fft_r <= 1'b0; pipe_rst_eq_r <= 1'b0;
            pipe_rst_demap_r <= 1'b0; pipe_rst_vit_r <= 1'b0; pipe_rst_fcs_r <= 1'b0;
            if (saved_first_v_r) begin
              saved_first_v_r <= 1'b0;
              if (dec_pipe_active_w) begin
                pkt_start_r         <= 1'b1;
                pkt_mimo_mode_r     <= saved_first_mode_r;
                eq_mimo_mode_r      <= saved_first_mode_r;
                cur_pkt_he_r        <= saved_first_he_r;
                cur_pkt_drop_r      <= ring_full_w && !do_pop_w;
                rx_sym_idx          <= 16'd0;
                rx_smp_in_sym       <= 7'd1;
                cur_cp_len_r        <= 7'd16;
                cur_sym_last_r      <= 7'd79;
                cur_sym_slip_r      <= 2'd0;
                pkt_net_slips_r     <= 8'sd0;
                fft_in_slip_r       <= 2'd0;
                ofdm_syms_fed       <= 16'd0;
                fft_syms_fed        <= 16'd0;
                fft_syms_out        <= 16'd0;
                eq_syms_out         <= 16'd0;
                pkt_lsig_done_r     <= 1'b0; pkt_lsig_ok_r <= 1'b0; pkt_n_data_syms_r <= 16'd0;
                pkt_data_done_r     <= 1'b0; pkt_done_seen_r <= 1'b0; pkt_trunc_r <= 1'b0;
                burst_done_sent_r   <= 1'b0; strm_done_pending_r <= 1'b1; wait_pipe_cnt <= 12'd0;

                fft_in_valid_r      <= 1'b1;
                fft_sym_start_r     <= 1'b1;
                fft_in_i_r          <= {saved_first_i0_r, 4'b0000};
                fft_in_q_r          <= {saved_first_q0_r, 4'b0000};
                rx_state            <= saved_second_v_r ? RX_FEED_SECOND : RX_ACTIVE;
              end else begin
                saved_second_v_r     <= 1'b0;
                saved_second_close_r <= 1'b0;
              end
            end else if (!pipe_rst_fft_r && in_beat_valid_w && in_is_first_w && !in_is_last_w && dec_pipe_active_w) begin
              pkt_start_r         <= 1'b1;
              pkt_mimo_mode_r     <= in_mimo_mode_w;
              eq_mimo_mode_r      <= in_mimo_mode_w;
              cur_pkt_he_r        <= in_he_flag_w;
              cur_pkt_drop_r      <= ring_full_w && !do_pop_w;
              rx_sym_idx          <= 16'd0;
              rx_smp_in_sym       <= 7'd1;
              cur_cp_len_r        <= 7'd16;
              cur_sym_last_r      <= 7'd79;
              cur_sym_slip_r      <= 2'd0;
              pkt_net_slips_r     <= 8'sd0;
              fft_in_slip_r       <= 2'd0;
              ofdm_syms_fed       <= 16'd0;
              fft_syms_fed        <= 16'd0;
              fft_syms_out        <= 16'd0;
              eq_syms_out         <= 16'd0;
              pkt_lsig_done_r     <= 1'b0; pkt_lsig_ok_r <= 1'b0; pkt_n_data_syms_r <= 16'd0;
              pkt_data_done_r     <= 1'b0; pkt_done_seen_r <= 1'b0; pkt_trunc_r <= 1'b0;
              burst_done_sent_r   <= 1'b0; strm_done_pending_r <= 1'b1; wait_pipe_cnt <= 12'd0;

              fft_in_valid_r      <= 1'b1;
              fft_sym_start_r     <= 1'b1;
              fft_in_i_r          <= {in_i0_12_w, 4'b0000};
              fft_in_q_r          <= {in_q0_12_w, 4'b0000};
              rx_state            <= RX_ACTIVE;
            end
          end

          RX_FEED_SECOND: begin
            saved_second_v_r     <= 1'b0;
            saved_second_close_r <= 1'b0;
            if (!saved_second_close_r) begin
              fft_in_valid_r  <= 1'b1;
              fft_sym_start_r <= 1'b0;
              fft_in_i_r      <= {saved_second_i0_r, 4'b0000};
              fft_in_q_r      <= {saved_second_q0_r, 4'b0000};
              rx_smp_in_sym   <= 7'd2;
            end
            if (saved_second_last_r) begin
              pkt_trunc_r <= 1'b1;
              if (!burst_done_sent_r) begin
                dec_burst_done_tog <= ~dec_burst_done_tog;
                burst_done_sent_r  <= 1'b1;
              end
              wait_pipe_cnt <= 12'd0;
              rx_state      <= RX_WAIT_PIPE;
            end else begin
              rx_state <= RX_ACTIVE;
            end
          end

          RX_ACTIVE: begin
            if (!dec_pipe_active_w) begin
              if (!burst_done_sent_r) begin
                dec_burst_done_tog <= ~dec_burst_done_tog;
                burst_done_sent_r  <= 1'b1;
              end
              if (strm_done_pending_r && (out_fft_en || (strm_mode != 2'b00))) begin
                dec_strm_done_tog <= ~dec_strm_done_tog;
              end
              strm_done_pending_r <= 1'b0;
              saved_first_v_r <= 1'b0; saved_second_v_r <= 1'b0;
              dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
              pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
              rst_hold_cnt <= 2'd1; rx_state <= RX_CLEAN_PIPE;
            end else if (in_beat_valid_w && (strm_state == STRM_IDLE) && !skid_almost_full_w && !wait_lsig_pause_w) begin
              if (in_is_first_w) begin
                if (in_is_last_w) begin
                  saved_first_v_r <= 1'b0; saved_second_v_r <= 1'b0; saved_second_close_r <= 1'b0;
                  dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
                  pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
                  rst_hold_cnt <= 2'd1; rx_state <= RX_CLEAN_PIPE;
                end else begin
                  saved_first_v_r      <= 1'b1;
                  saved_first_he_r     <= in_he_flag_w;
                  saved_first_mode_r   <= in_mimo_mode_w;
                  saved_first_i0_r     <= in_i0_12_w;
                  saved_first_q0_r     <= in_q0_12_w;
                  saved_first_i1_r     <= in_i1_12_w;
                  saved_first_q1_r     <= in_q1_12_w;
                  saved_second_v_r     <= 1'b0;
                  saved_second_close_r <= 1'b0;
                  dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
                  pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
                  rst_hold_cnt <= 2'd1; rx_state <= RX_RESTART_PIPE;
                end
              end else if (in_is_last_w && in_close_only_w) begin
                if (!(pkt_lsig_done_r && pkt_lsig_ok_r && pkt_data_done_r)) pkt_trunc_r <= 1'b1;
                if (!burst_done_sent_r) begin
                  dec_burst_done_tog <= ~dec_burst_done_tog;
                  burst_done_sent_r  <= 1'b1;
                end
                wait_pipe_cnt <= 12'd0;
                rx_state      <= RX_WAIT_PIPE;
              end else begin
                // Feed ch0 into FFT (0 CP for T1, 0 or 16 CP for T2 depending on mode, 16+/-1 CP for L-SIG/DATA)
                if ((rx_sym_idx == 16'd0) || ((rx_sym_idx == 16'd1) && (pkt_mimo_mode_r != MODE_ALAMOUTI))) begin
                  fft_in_valid_r  <= 1'b1;
                  fft_sym_start_r <= (rx_smp_in_sym == 7'd0);
                  fft_in_slip_r   <= 2'd0;
                  fft_in_i_r      <= {in_i0_12_w, 4'b0000};
                  fft_in_q_r      <= {in_q0_12_w, 4'b0000};

                  if (rx_smp_in_sym == 7'd63) begin
                    rx_smp_in_sym <= 7'd0;
                    rx_sym_idx    <= rx_sym_idx + 16'd1;
                    if (pkt_mimo_mode_r == MODE_SISO) begin
                      ofdm_syms_fed <= ofdm_syms_fed + 16'd1;
                      fft_syms_fed  <= fft_syms_fed + 16'd1;
                      if (in_is_last_w) begin
                        pkt_trunc_r <= 1'b1;
                        if (!burst_done_sent_r) begin
                          dec_burst_done_tog <= ~dec_burst_done_tog;
                          burst_done_sent_r  <= 1'b1;
                        end
                        wait_pipe_cnt <= 12'd0;
                        rx_state      <= RX_WAIT_PIPE;
                      end
                    end else begin
                      ch1_rd_idx          <= 6'd0;
                      ch1_pend_done_r     <= 1'b0;
                      ch1_pend_is_last_r  <= in_is_last_w;
                      ch1_pend_trunc_r    <= in_is_last_w;
                      ch1_pend_lsig_sym_r <= 1'b0;
                      rx_state            <= RX_FEED_CH1;
                    end
                  end else begin
                    rx_smp_in_sym <= rx_smp_in_sym + 7'd1;
                    if (in_is_last_w) begin
                      pkt_trunc_r <= 1'b1;
                      if (!burst_done_sent_r) begin
                        dec_burst_done_tog <= ~dec_burst_done_tog;
                        burst_done_sent_r  <= 1'b1;
                      end
                      wait_pipe_cnt <= 12'd0;
                      rx_state      <= RX_WAIT_PIPE;
                    end
                  end
                end else begin
                  // T2 in Alamouti (16 CP), L-SIG, or DATA (16 +/- 1 CP)
                  if (rx_smp_in_sym >= cur_cp_len_r) begin
                    fft_in_valid_r  <= 1'b1;
                    fft_sym_start_r <= (rx_smp_in_sym == cur_cp_len_r);
                    fft_in_slip_r   <= (rx_smp_in_sym == cur_cp_len_r) ? cur_sym_slip_r : 2'd0;
                    fft_in_i_r      <= {in_i0_12_w, 4'b0000};
                    fft_in_q_r      <= {in_q0_12_w, 4'b0000};
                  end

                  if (rx_smp_in_sym == cur_sym_last_r) begin
                    rx_smp_in_sym <= 7'd0;
                    rx_sym_idx    <= rx_sym_idx + 16'd1;
                    if (pkt_mimo_mode_r == MODE_SISO) begin
                      ofdm_syms_fed <= ofdm_syms_fed + 16'd1;
                      fft_syms_fed  <= fft_syms_fed + 16'd1;
                      if (pkt_lsig_done_r && pkt_lsig_ok_r && (rx_sym_idx == last_data_sym_w)) begin
                        pkt_data_done_r <= 1'b1;
                        cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
                        if (!burst_done_sent_r) begin
                          dec_burst_done_tog <= ~dec_burst_done_tog;
                          burst_done_sent_r  <= 1'b1;
                        end
                        wait_pipe_cnt <= 12'd0;
                        rx_state      <= in_is_last_w ? RX_WAIT_PIPE : RX_DRAIN_SKIP;
                      end else begin
                        if (sfo_track_en && (sfo_slip_req_w == 2'b01)) begin
                          cur_cp_len_r <= 7'd15; cur_sym_last_r <= 7'd78; cur_sym_slip_r <= 2'b01;
                          sfo_slip_ack_r <= 1'b1; pkt_net_slips_r <= pkt_net_slips_r - 8'sd1;
                          total_sfo_slips_r <= total_sfo_slips_r + 8'd1;
                        end else if (sfo_track_en && (sfo_slip_req_w == 2'b10)) begin
                          cur_cp_len_r <= 7'd17; cur_sym_last_r <= 7'd80; cur_sym_slip_r <= 2'b10;
                          sfo_slip_ack_r <= 1'b1; pkt_net_slips_r <= pkt_net_slips_r + 8'sd1;
                          total_sfo_slips_r <= total_sfo_slips_r + 8'd1;
                        end else begin
                          cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
                        end
                        if (in_is_last_w) begin
                          pkt_trunc_r <= 1'b1;
                          if (!burst_done_sent_r) begin
                            dec_burst_done_tog <= ~dec_burst_done_tog;
                            burst_done_sent_r  <= 1'b1;
                          end
                          wait_pipe_cnt <= 12'd0;
                          rx_state      <= RX_WAIT_PIPE;
                        end
                      end
                    end else begin
                      // MRC or Alamouti: proceed to RX_FEED_CH1 to feed the 64 ch1 samples
                      ch1_rd_idx          <= 6'd0;
                      ch1_pend_done_r     <= (pkt_lsig_done_r && pkt_lsig_ok_r && (rx_sym_idx == last_data_sym_w));
                      ch1_pend_is_last_r  <= in_is_last_w;
                      ch1_pend_trunc_r    <= in_is_last_w && !(pkt_lsig_done_r && pkt_lsig_ok_r && (rx_sym_idx == last_data_sym_w));
                      ch1_pend_lsig_sym_r <= (rx_sym_idx >= 16'd2);
                      rx_state            <= RX_FEED_CH1;
                    end
                  end else begin
                    rx_smp_in_sym <= rx_smp_in_sym + 7'd1;
                    if (in_is_last_w) begin
                      pkt_trunc_r <= 1'b1;
                      if (!burst_done_sent_r) begin
                        dec_burst_done_tog <= ~dec_burst_done_tog;
                        burst_done_sent_r  <= 1'b1;
                      end
                      wait_pipe_cnt <= 12'd0;
                      rx_state      <= RX_WAIT_PIPE;
                    end
                  end
                end
              end
            end
          end

          RX_FEED_CH1: begin
            fft_in_valid_r  <= 1'b1;
            fft_sym_start_r <= (ch1_rd_idx == 6'd0);
            fft_in_slip_r   <= (ch1_rd_idx == 6'd0) ? (ch1_pend_lsig_sym_r ? cur_sym_slip_r : 2'd0) : 2'd0;
            fft_in_i_r      <= {ch1_rd_i12_w, 4'b0000};
            fft_in_q_r      <= {ch1_rd_q12_w, 4'b0000};

            if (ch1_rd_idx == 6'd63) begin
              ofdm_syms_fed <= ofdm_syms_fed + 16'd1;
              fft_syms_fed  <= fft_syms_fed + 16'd2; // ch0 + ch1
              if (ch1_pend_done_r) begin
                pkt_data_done_r <= 1'b1;
                cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
                if (!burst_done_sent_r) begin
                  dec_burst_done_tog <= ~dec_burst_done_tog;
                  burst_done_sent_r  <= 1'b1;
                end
                wait_pipe_cnt <= 12'd0;
                rx_state      <= ch1_pend_is_last_r ? RX_WAIT_PIPE : RX_DRAIN_SKIP;
              end else if (ch1_pend_trunc_r) begin
                pkt_trunc_r <= 1'b1;
                if (!burst_done_sent_r) begin
                  dec_burst_done_tog <= ~dec_burst_done_tog;
                  burst_done_sent_r  <= 1'b1;
                end
                wait_pipe_cnt <= 12'd0;
                rx_state      <= RX_WAIT_PIPE;
              end else begin
                if (ch1_pend_lsig_sym_r && sfo_track_en && (sfo_slip_req_w == 2'b01)) begin
                  cur_cp_len_r <= 7'd15; cur_sym_last_r <= 7'd78; cur_sym_slip_r <= 2'b01;
                  sfo_slip_ack_r <= 1'b1; pkt_net_slips_r <= pkt_net_slips_r - 8'sd1;
                  total_sfo_slips_r <= total_sfo_slips_r + 8'd1;
                end else if (ch1_pend_lsig_sym_r && sfo_track_en && (sfo_slip_req_w == 2'b10)) begin
                  cur_cp_len_r <= 7'd17; cur_sym_last_r <= 7'd80; cur_sym_slip_r <= 2'b10;
                  sfo_slip_ack_r <= 1'b1; pkt_net_slips_r <= pkt_net_slips_r + 8'sd1;
                  total_sfo_slips_r <= total_sfo_slips_r + 8'd1;
                end else begin
                  cur_cp_len_r <= 7'd16; cur_sym_last_r <= 7'd79; cur_sym_slip_r <= 2'd0;
                end
                rx_state <= RX_ACTIVE;
              end
            end else begin
              ch1_rd_idx <= ch1_rd_idx + 6'd1;
            end
          end

          RX_DRAIN_SKIP: begin
            if (in_beat_valid_w && (strm_state == STRM_IDLE) && !skid_almost_full_w) begin
              if (in_is_last_w) begin
                wait_pipe_cnt <= 12'd0;
                rx_state      <= RX_WAIT_PIPE;
              end else if (in_is_first_w) begin
                if (dec_pipe_active_w) begin
                  saved_first_v_r <= 1'b1; saved_first_he_r <= in_he_flag_w;
                  saved_first_mode_r <= in_mimo_mode_w;
                  saved_first_i0_r <= in_i0_12_w; saved_first_q0_r <= in_q0_12_w;
                  saved_first_i1_r <= in_i1_12_w; saved_first_q1_r <= in_q1_12_w;
                  saved_second_v_r <= 1'b0; saved_second_close_r <= 1'b0;
                  dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
                  pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
                  rst_hold_cnt <= 2'd1; rx_state <= RX_RESTART_PIPE;
                end else begin
                  dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
                  pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
                  rst_hold_cnt <= 2'd1; rx_state <= RX_CLEAN_PIPE;
                end
              end
            end
          end

          RX_WAIT_PIPE: begin
            wait_pipe_cnt <= wait_pipe_cnt + 12'd1;

            if ((wait_pipe_cnt == 12'd4095) ||
                (fft_flushed_w && eq_flushed_w &&
                 ((ofdm_syms_fed < lsig_pause_sym_w) || pkt_lsig_done_r) &&
                 (!pkt_data_done_r || pkt_done_seen_r) &&
                 (strm_state == STRM_IDLE) && skid_empty_w && !skid_wr_en_r && !out_fifo_wr_en)) begin
              if (strm_done_pending_r && (out_fft_en || (strm_mode != 2'b00))) begin
                dec_strm_done_tog <= ~dec_strm_done_tog;
              end
              strm_done_pending_r <= 1'b0;
              if (pkt_trunc_r || (wait_pipe_cnt == 12'd4095) || !fft_flushed_w) begin
                dec_pipe_rst_r <= 1'b1; pipe_rst_fft_r <= 1'b1; pipe_rst_eq_r <= 1'b1;
                pipe_rst_demap_r <= 1'b1; pipe_rst_vit_r <= 1'b1; pipe_rst_fcs_r <= 1'b1;
                rst_hold_cnt <= 2'd1; rx_state <= RX_CLEAN_PIPE;
              end else begin
                rx_state <= RX_IDLE;
              end
            end
          end

          RX_RESTART_PIPE: begin
            if (rst_hold_cnt == 2'd0) begin
              dec_pipe_rst_r <= 1'b0; pipe_rst_fft_r <= 1'b0; pipe_rst_eq_r <= 1'b0;
              pipe_rst_demap_r <= 1'b0; pipe_rst_vit_r <= 1'b0; pipe_rst_fcs_r <= 1'b0;
              rx_state <= RX_IDLE;
            end else begin
              rst_hold_cnt <= rst_hold_cnt - 2'd1;
            end
          end

          RX_CLEAN_PIPE: begin
            if (rst_hold_cnt == 2'd0) begin
              dec_pipe_rst_r <= 1'b0; pipe_rst_fft_r <= 1'b0; pipe_rst_eq_r <= 1'b0;
              pipe_rst_demap_r <= 1'b0; pipe_rst_vit_r <= 1'b0; pipe_rst_fcs_r <= 1'b0;
              rx_state <= RX_IDLE;
            end else begin
              rst_hold_cnt <= rst_hold_cnt - 2'd1;
            end
          end

          default: begin
            rx_state <= RX_IDLE;
            dec_pipe_rst_r <= 1'b0; pipe_rst_fft_r <= 1'b0; pipe_rst_eq_r <= 1'b0;
            pipe_rst_demap_r <= 1'b0; pipe_rst_vit_r <= 1'b0; pipe_rst_fcs_r <= 1'b0;
          end
        endcase
      end
    end
  end

endmodule
