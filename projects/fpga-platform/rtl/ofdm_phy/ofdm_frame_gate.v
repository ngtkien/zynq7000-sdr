`timescale 1ns/1ps
// Packet-gated BRAM ring buffer, CFO derotator, frame tagger, and 100 MHz
// decoder async-FIFO bridge on l_clk.
//
// Phase C2 (v4.0) architecture:
//   - Removes the duplicate 250 MHz u_gate_fft from l_clk (freeing critical path).
//   - Preserves out_fft_en=0, strm_mode=00 gated raw IQ + 0x07A5 tag bit-exactly.
//   - Pushes CFO-derotated bursts (starting strictly at T1[0], independent of
//     cfg_pre_samples) into u_rx_to_dec_fifo (l_clk -> s_axi_aclk) whenever
//     dec_en=1 (both passive and gated modes) or out_fft_en/strm_mode!=0.
//   - Paces return words from u_dec_to_rx_fifo (s_axi_aclk -> l_clk) at in_valid
//     when gate_en=1 and (out_fft_en || strm_mode!=0).
module ofdm_frame_gate #(
  parameter integer BUF_ADDR_W = 10,
  parameter integer DONE_IS_LOCAL = 0
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               stat_clear,
  input  wire               gate_en,
  input  wire               cfo_comp_en,
  input  wire               out_fft_en,
  input  wire               tag_en,
  input  wire               dec_en,
  input  wire        [1:0]  strm_mode,
  input  wire        [15:0] cfg_frame_samples,
  input  wire        [9:0]  cfg_pre_samples,
  input  wire        [9:0]  trig_lookback_samples,
  input  wire               in_valid,
  input  wire signed [11:0] in_i,
  input  wire signed [11:0] in_q,
  input  wire               frame_trig_pulse,
  input  wire signed [19:0] dphi_total_bam20,
  input  wire               he_rlsig_flag,
  input  wire        [15:0] lts_score,

  // Async FIFO bridge to 100 MHz ofdm_rx_decoder (l_clk -> s_axi_aclk)
  output reg                dec_wr_en,
  output wire        [35:0] dec_wr_data,
  input  wire               dec_wr_full,

  // Async FIFO bridge from 100 MHz ofdm_rx_decoder (s_axi_aclk -> l_clk)
  output wire               ret_rd_en,
  input  wire        [35:0] ret_rd_data,
  input  wire               ret_rd_valid,
  input  wire               ret_rd_empty,

  // Decoder burst/stream completion toggles from s_axi_aclk domain
  input  wire               dec_burst_done_tog,
  input  wire               dec_strm_done_tog,

  output reg                out_valid,
  output reg  signed [15:0] out_i,
  output reg  signed [15:0] out_q,
  output wire               gate_busy,
  output reg                pre_ltf_ovf,
  output reg         [31:0] gated_sample_cnt
);

  localparam integer BUF_DEPTH     = (1 << BUF_ADDR_W);
  // Reserve 8 samples of BRAM headroom across ST_PREP1/2 + 4-word ST_TAG so
  // incoming writes cannot lap rd_ptr before ST_DRAIN begins reading.
  localparam [10:0]  MAX_TOTAL_LBK = BUF_DEPTH - 8;

  localparam [2:0] ST_IDLE      = 3'd0;
  localparam [2:0] ST_PREP1     = 3'd1;
  localparam [2:0] ST_PREP2     = 3'd2;
  localparam [2:0] ST_TAG       = 3'd3;
  localparam [2:0] ST_DRAIN     = 3'd4;
  localparam [2:0] ST_WAIT_TAIL = 3'd5;
  localparam [2:0] ST_PREP3     = 3'd6;

  localparam [16:0] DEC_MAX_SAMPLES = 17'd56000;

  // -------------------------------------------------------------------------
  // 1. Local config shadows (breaks DONT_TOUCH CSR fanout + precomputes sum)
  // -------------------------------------------------------------------------
  reg gate_en_r;
  reg        cfo_comp_en_r;
  reg        out_fft_en_r;
  reg        tag_en_r;
  reg        dec_en_r;
  reg [1:0]  strm_mode_r;
  reg        ret_stream_r;
  reg [15:0] cfg_frame_r;
  reg [9:0]  cfg_pre_r;
  reg [16:0] total_iq_r;
  reg        total_iq_nz_r;

  always @(posedge clk) begin
    if (rst) begin
      gate_en_r     <= 1'b0;
      cfo_comp_en_r <= 1'b0;
      out_fft_en_r  <= 1'b0;
      tag_en_r      <= 1'b0;
      dec_en_r      <= 1'b0;
      strm_mode_r   <= 2'b00;
      ret_stream_r  <= 1'b0;
      cfg_frame_r   <= 16'd0;
      cfg_pre_r     <= 10'd0;
      total_iq_r    <= 17'd0;
      total_iq_nz_r <= 1'b0;
    end else begin
      gate_en_r     <= gate_en;
      cfo_comp_en_r <= cfo_comp_en;
      out_fft_en_r  <= out_fft_en;
      tag_en_r      <= tag_en;
      dec_en_r      <= dec_en;
      strm_mode_r   <= strm_mode;
      ret_stream_r  <= gate_en_r && (out_fft_en_r || (strm_mode_r != 2'b00));
      cfg_frame_r   <= cfg_frame_samples;
      cfg_pre_r     <= cfg_pre_samples;
      total_iq_r    <= {1'b0, cfg_frame_r} + {7'd0, cfg_pre_r};
      total_iq_nz_r <= (total_iq_r != 17'd0);
    end
  end

  // -------------------------------------------------------------------------
  // 2. 2-FF CDC synchronizers for decoder completion toggles (s_axi_aclk -> l_clk)
  // -------------------------------------------------------------------------
  // MIMO synchronizes once before fan-out so the gates see the same cycle.
  wire burst_done_local, strm_done_local;
  generate
    if (DONE_IS_LOCAL) begin : g_local
      assign burst_done_local = dec_burst_done_tog;
      assign strm_done_local = dec_strm_done_tog;
    end else begin : g_sync
      (* ASYNC_REG = "TRUE" *) reg dec_burst_done_sync1_reg, dec_burst_done_sync2_reg;
      (* ASYNC_REG = "TRUE" *) reg dec_strm_done_sync1_reg, dec_strm_done_sync2_reg;
      always @(posedge clk) begin
        if (rst) begin
          dec_burst_done_sync1_reg <= 1'b0;
          dec_burst_done_sync2_reg <= 1'b0;
          dec_strm_done_sync1_reg  <= 1'b0;
          dec_strm_done_sync2_reg  <= 1'b0;
        end else begin
          dec_burst_done_sync1_reg <= dec_burst_done_tog;
          dec_burst_done_sync2_reg <= dec_burst_done_sync1_reg;
          dec_strm_done_sync1_reg  <= dec_strm_done_tog;
          dec_strm_done_sync2_reg  <= dec_strm_done_sync1_reg;
        end
      end
      assign burst_done_local = dec_burst_done_sync2_reg;
      assign strm_done_local = dec_strm_done_sync2_reg;
    end
  endgenerate

  reg dec_burst_done_prev_r;
  reg dec_strm_done_prev_r;
  reg dec_burst_done_seen;
  reg dec_strm_done_seen;

  // -------------------------------------------------------------------------
  // 3. 1024-deep dual-port BRAM ring buffer + 2-stage registered read output
  // -------------------------------------------------------------------------
  (* ram_style = "block" *) reg [23:0] ring_bram [0:BUF_DEPTH-1];
  reg [BUF_ADDR_W-1:0] wr_ptr;
  reg [BUF_ADDR_W-1:0] rd_ptr;
  reg [23:0]           bram_rd_word;
  reg [23:0]           bram_rd_word_d2;

  always @(posedge clk) begin
    if (in_valid) begin
      ring_bram[wr_ptr] <= {in_i, in_q};
    end
    bram_rd_word    <= ring_bram[rd_ptr];
    bram_rd_word_d2 <= bram_rd_word;
  end

  // -------------------------------------------------------------------------
  // 4. Drain FSM, frame metadata latch, and 4-word frame tag generator
  // -------------------------------------------------------------------------
  (* MAX_FANOUT = 32 *) reg [2:0] state;
  (* MAX_FANOUT = 32 *) reg       state_nonidle_r;
  reg [1:0]            tag_idx;
  reg [16:0]           iq_bram_rem;
  reg [16:0]           iq_rot_rem;
  reg [16:0]           dec_bram_rem;
  reg [16:0]           pre_out_rem;
  reg [5:0]            inflight_cnt;
  reg                  inflight_zero_r;
  reg                  inflight_one_r;
  reg                  iq_bram_zero_r;
  reg                  iq_bram_le1_r;
  reg                  dec_bram_zero_r;
  reg                  dec_bram_le1_r;
  reg                  iq_rot_zero_r;
  reg                  pre_out_zero_r;
  reg                  state_wait_tail_r;

  reg [BUF_ADDR_W-1:0] wr_ptr_snap;
  reg [9:0]            lookback_snap;
  reg [BUF_ADDR_W-1:0] rd_ptr_p1;
  reg [10:0]           max_pre_p1;
  reg                  ovf_p2;
  reg [16:0]           clamped_total_iq_p2;
  reg [16:0]           clamped_dec_rem_p2;

  reg signed [19:0]    dphi_raw_latched;
  reg signed [19:0]    neg_dphi_latched;
  reg        [15:0]    score_latched;
  reg                  he_latched;
  reg                  gate_en_latched;
  reg                  cfo_en_latched;
  reg                  out_fft_en_latched;
  reg        [1:0]     strm_mode_latched;
  reg                  tag_en_latched;
  reg                  iq_active_latched;
  reg                  ret_active_latched;
  reg                  dec_active_latched;
  reg                  dec_first_sent;
  reg                  dec_last_sent;
  reg                  dec_abort_r;
  reg        [15:0]    cfg_frame_latched;
  reg        [9:0]     cfg_pre_latched;
  reg        [15:0]    frame_seq_cnt;

  reg                  nco_load_r;
  reg                  bram_rd_en_d1;
  reg                  bram_rd_en_d2;

  reg                  tag_out_v_r;
  reg signed [15:0]    tag_out_i_r;
  reg signed [15:0]    tag_out_q_r;

  reg [3:0]            dec_wr_meta_r;
  reg [31:0]           dec_wr_iq_r;
  assign dec_wr_data = {dec_wr_meta_r, dec_wr_iq_r};

  assign gate_busy = state_nonidle_r;

  // -------------------------------------------------------------------------
  // 5. Dedicated CFO derotator (ofdm_cordic20)
  // -------------------------------------------------------------------------
  wire               cordic_rot_valid;
  wire signed [11:0] cordic_rot_i;
  wire signed [11:0] cordic_rot_q;

  ofdm_cordic20 u_gate_cordic (
    .clk             (clk),
    .rst             (rst),
    .vec_in_valid    (1'b0),
    .vec_x           (28'sd0),
    .vec_y           (28'sd0),
    .vec_out_valid   (),
    .vec_angle_bam20 (),
    .nco_load        (nco_load_r),
    .nco_step_bam20  (neg_dphi_latched),
    .rot_bypass      (~cfo_en_latched),
    .rot_in_valid    (bram_rd_en_d2),
    .rot_in_i        (bram_rd_word_d2[23:12]),
    .rot_in_q        (bram_rd_word_d2[11:0]),
    .rot_out_valid   (cordic_rot_valid),
    .rot_out_i       (cordic_rot_i),
    .rot_out_q       (cordic_rot_q)
  );

  // -------------------------------------------------------------------------
  // 6. Output registers & return-FIFO pacing at in_valid
  // -------------------------------------------------------------------------
  reg               ret_drain_en_r;
  reg               iq_out_v_r;
  reg signed [15:0] iq_out_i_r;
  reg signed [15:0] iq_out_q_r;

  reg               ret_drain_v_r;
  reg signed [15:0] ret_drain_i_r;
  reg signed [15:0] ret_drain_q_r;

  assign ret_rd_en = ret_drain_en_r && in_valid && !ret_rd_empty;

  wire need_iq_read_w  = iq_active_latched && !iq_bram_zero_r;
  wire need_dec_read_w = dec_active_latched && !dec_burst_done_seen && !dec_bram_zero_r && !dec_abort_r;
  wire active_en_w     = gate_en_r || dec_en_r;
  wire issue_bram_rd_w = active_en_w && !dec_abort_r && (state == ST_DRAIN) && in_valid && (need_iq_read_w || need_dec_read_w);

  reg [5:0] inflight_next_w;
  always @(*) begin
    case ({issue_bram_rd_w, cordic_rot_valid})
      2'b10:   inflight_next_w = inflight_cnt + 6'd1;
      2'b01:   inflight_next_w = (inflight_cnt != 6'd0) ? (inflight_cnt - 6'd1) : 6'd0;
      default: inflight_next_w = inflight_cnt;
    endcase
  end

  wire is_last_cordic_w = dec_burst_done_seen || (state_wait_tail_r && inflight_one_r);

  // -------------------------------------------------------------------------
  // 7. Main control, async-FIFO push/pop, and output mux
  // -------------------------------------------------------------------------
  always @(posedge clk) begin
    if (rst) begin
      wr_ptr                   <= {BUF_ADDR_W{1'b0}};
      rd_ptr                   <= {BUF_ADDR_W{1'b0}};
      wr_ptr_snap              <= {BUF_ADDR_W{1'b0}};
      lookback_snap            <= 10'd0;
      rd_ptr_p1                <= {BUF_ADDR_W{1'b0}};
      max_pre_p1               <= 11'd0;
      ovf_p2                   <= 1'b0;
      clamped_total_iq_p2      <= 17'd0;
      clamped_dec_rem_p2       <= 17'd0;
      pre_ltf_ovf              <= 1'b0;
      state                    <= ST_IDLE;
      state_nonidle_r          <= 1'b0;
      tag_idx                  <= 2'd0;
      iq_bram_rem              <= 17'd0;
      iq_rot_rem               <= 17'd0;
      dec_bram_rem             <= 17'd0;
      pre_out_rem              <= 17'd0;
      inflight_cnt             <= 6'd0;
      inflight_zero_r          <= 1'b1;
      inflight_one_r           <= 1'b0;
      iq_bram_zero_r           <= 1'b1;
      iq_bram_le1_r            <= 1'b1;
      dec_bram_zero_r          <= 1'b1;
      dec_bram_le1_r           <= 1'b1;
      iq_rot_zero_r            <= 1'b1;
      pre_out_zero_r           <= 1'b1;
      state_wait_tail_r        <= 1'b0;
      dphi_raw_latched         <= 20'sd0;
      neg_dphi_latched         <= 20'sd0;
      score_latched            <= 16'd0;
      he_latched               <= 1'b0;
      gate_en_latched          <= 1'b0;
      cfo_en_latched           <= 1'b0;
      out_fft_en_latched       <= 1'b0;
      strm_mode_latched        <= 2'b00;
      tag_en_latched           <= 1'b0;
      iq_active_latched        <= 1'b0;
      ret_active_latched       <= 1'b0;
      dec_active_latched       <= 1'b0;
      dec_first_sent           <= 1'b0;
      dec_last_sent            <= 1'b0;
      dec_abort_r              <= 1'b0;
      cfg_frame_latched        <= 16'd0;
      cfg_pre_latched          <= 10'd0;
      frame_seq_cnt            <= 16'd0;
      nco_load_r               <= 1'b0;
      bram_rd_en_d1            <= 1'b0;
      bram_rd_en_d2            <= 1'b0;
      tag_out_v_r              <= 1'b0;
      tag_out_i_r              <= 16'sd0;
      tag_out_q_r              <= 16'sd0;
      dec_wr_en                <= 1'b0;
      dec_wr_meta_r            <= 4'd0;
      ret_drain_en_r           <= 1'b0;
      iq_out_v_r               <= 1'b0;
      ret_drain_v_r            <= 1'b0;
      ret_drain_i_r            <= 16'sd0;
      ret_drain_q_r            <= 16'sd0;
      out_valid                <= 1'b0;
      out_i                    <= 16'sd0;
      out_q                    <= 16'sd0;
      gated_sample_cnt         <= 32'd0;
      dec_burst_done_prev_r    <= 1'b0;
      dec_strm_done_prev_r     <= 1'b0;
      dec_burst_done_seen      <= 1'b0;
      dec_strm_done_seen       <= 1'b0;
    end else begin
      if (in_valid) begin
        wr_ptr <= wr_ptr + 1'b1;
      end

      if (state_nonidle_r) begin
        if (burst_done_local != dec_burst_done_prev_r) begin
          dec_burst_done_seen <= 1'b1;
        end
        if (strm_done_local != dec_strm_done_prev_r) begin
          dec_strm_done_seen <= 1'b1;
        end
      end

      // Default single-cycle strobes
      nco_load_r    <= 1'b0;
      bram_rd_en_d1 <= 1'b0;
      bram_rd_en_d2 <= bram_rd_en_d1;
      tag_out_v_r   <= 1'b0;
      dec_wr_en     <= 1'b0;
      iq_out_v_r    <= 1'b0;
      ret_drain_v_r <= 1'b0;

      // Pre-registered pipeline occupancy and zero flags (eliminates multi-bit compare on 250 MHz FDRE/R)
      inflight_cnt    <= inflight_next_w;
      inflight_zero_r <= (inflight_next_w == 6'd0);
      inflight_one_r  <= (inflight_next_w == 6'd1);

      if ((!active_en_w || stat_clear) && !dec_abort_r) begin
        if (state_nonidle_r && dec_active_latched && dec_first_sent && !dec_last_sent) begin
          // Close an open burst cleanly with is_last=1 before returning to ST_IDLE
          dec_abort_r        <= 1'b1;
          state              <= ST_WAIT_TAIL;
          state_nonidle_r    <= 1'b1;
          state_wait_tail_r  <= 1'b1;
          iq_bram_rem        <= 17'd0;
          iq_bram_zero_r     <= 1'b1;
          iq_bram_le1_r      <= 1'b1;
          iq_rot_rem         <= 17'd0;
          iq_rot_zero_r      <= 1'b1;
          dec_bram_rem       <= 17'd0;
          dec_bram_zero_r    <= 1'b1;
          dec_bram_le1_r     <= 1'b1;
          pre_out_rem        <= 17'd0;
          pre_out_zero_r     <= 1'b1;
          ret_drain_en_r     <= 1'b0;
          iq_active_latched  <= 1'b0;
          ret_active_latched <= 1'b0;
        end else begin
          state              <= ST_IDLE;
          state_nonidle_r    <= 1'b0;
          state_wait_tail_r  <= 1'b0;
          iq_bram_rem        <= 17'd0;
          iq_bram_zero_r     <= 1'b1;
          iq_bram_le1_r      <= 1'b1;
          iq_rot_rem         <= 17'd0;
          iq_rot_zero_r      <= 1'b1;
          dec_bram_rem       <= 17'd0;
          dec_bram_zero_r    <= 1'b1;
          dec_bram_le1_r     <= 1'b1;
          pre_out_rem        <= 17'd0;
          pre_out_zero_r     <= 1'b1;
          ret_drain_en_r     <= 1'b0;
          iq_active_latched  <= 1'b0;
          ret_active_latched <= 1'b0;
          dec_active_latched <= 1'b0;
          dec_abort_r        <= 1'b0;
        end
      end else begin
        case (state)
          ST_IDLE: begin
            state_nonidle_r   <= 1'b0;
            state_wait_tail_r <= 1'b0;
            ret_drain_en_r    <= 1'b0;
            dec_abort_r       <= 1'b0;
            if (frame_trig_pulse && ((gate_en_r && total_iq_nz_r) || dec_en_r || ret_stream_r)) begin
              wr_ptr_snap           <= wr_ptr;
              lookback_snap         <= trig_lookback_samples;
              dphi_raw_latched      <= dphi_total_bam20;
              neg_dphi_latched      <= -dphi_total_bam20;
              score_latched         <= lts_score;
              he_latched            <= he_rlsig_flag;
              gate_en_latched       <= gate_en_r;
              cfo_en_latched        <= (!gate_en_r) || cfo_comp_en_r;
              out_fft_en_latched    <= out_fft_en_r;
              strm_mode_latched     <= strm_mode_r;
              tag_en_latched        <= gate_en_r && tag_en_r;
              iq_active_latched     <= gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00);
              ret_active_latched    <= gate_en_r && (out_fft_en_r || (strm_mode_r != 2'b00));
              dec_active_latched    <= dec_en_r || ret_stream_r;
              dec_first_sent        <= 1'b0;
              dec_last_sent         <= 1'b0;
              dec_abort_r           <= 1'b0;
              cfg_frame_latched     <= cfg_frame_r;
              cfg_pre_latched       <= gate_en_r ? cfg_pre_r : 10'd0;
              iq_bram_rem           <= (gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00)) ? total_iq_r : 17'd0;
              iq_bram_zero_r        <= !(gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00)) || !total_iq_nz_r;
              iq_bram_le1_r         <= !(gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00)) || (total_iq_r <= 17'd1);
              iq_rot_rem            <= (gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00)) ? total_iq_r : 17'd0;
              iq_rot_zero_r         <= !(gate_en_r && !out_fft_en_r && (strm_mode_r == 2'b00)) || !total_iq_nz_r;
              pre_out_rem           <= gate_en_r ? {7'd0, cfg_pre_r} : 17'd0;
              pre_out_zero_r        <= (!gate_en_r) || (cfg_pre_r == 10'd0);
              dec_bram_rem          <= (dec_en_r || ret_stream_r) ?
                                       ((gate_en_r ? {7'd0, cfg_pre_r} : 17'd0) + DEC_MAX_SAMPLES) : 17'd0;
              dec_bram_zero_r       <= !(dec_en_r || ret_stream_r);
              dec_bram_le1_r        <= !(dec_en_r || ret_stream_r);
              dec_burst_done_prev_r <= burst_done_local;
              dec_strm_done_prev_r  <= strm_done_local;
              dec_burst_done_seen   <= 1'b0;
              dec_strm_done_seen    <= 1'b0;
              if (gate_en_r) begin
                frame_seq_cnt       <= frame_seq_cnt + 16'd1;
              end
              nco_load_r            <= 1'b1;
              tag_idx               <= 2'd0;
              state                 <= ST_PREP1;
              state_nonidle_r       <= 1'b1;
            end
          end

          ST_PREP1: begin
            rd_ptr_p1  <= wr_ptr_snap - lookback_snap;
            max_pre_p1 <= (MAX_TOTAL_LBK > {1'b0, lookback_snap}) ?
                          (MAX_TOTAL_LBK - {1'b0, lookback_snap}) : 11'd0;
            state      <= ST_PREP2;
          end

          ST_PREP2: begin
            ovf_p2              <= ({1'b0, cfg_pre_latched} > max_pre_p1);
            clamped_total_iq_p2 <= {1'b0, cfg_frame_latched} + {7'd0, max_pre_p1[9:0]};
            clamped_dec_rem_p2  <= (gate_en_latched ? {7'd0, max_pre_p1[9:0]} : 17'd0) + DEC_MAX_SAMPLES;
            if ({1'b0, cfg_pre_latched} > max_pre_p1) begin
              pre_ltf_ovf     <= 1'b1;
              cfg_pre_latched <= max_pre_p1[9:0];
            end
            state <= ST_PREP3;
          end

          ST_PREP3: begin
            rd_ptr <= rd_ptr_p1 - cfg_pre_latched;
            if (ovf_p2) begin
              pre_out_rem    <= gate_en_latched ? {7'd0, cfg_pre_latched} : 17'd0;
              pre_out_zero_r <= (!gate_en_latched) || (cfg_pre_latched == 10'd0);
              if (iq_active_latched) begin
                iq_bram_rem    <= clamped_total_iq_p2;
                iq_bram_zero_r <= (clamped_total_iq_p2 == 17'd0);
                iq_bram_le1_r  <= (clamped_total_iq_p2 <= 17'd1);
                iq_rot_rem     <= clamped_total_iq_p2;
                iq_rot_zero_r  <= (clamped_total_iq_p2 == 17'd0);
              end
              if (dec_active_latched) begin
                dec_bram_rem <= clamped_dec_rem_p2;
              end
            end
            ret_drain_en_r <= ret_active_latched && !tag_en_latched;
            state          <= tag_en_latched ? ST_TAG : ST_DRAIN;
          end

          ST_TAG: begin
            if (in_valid) begin
              tag_out_v_r <= 1'b1;
              case (tag_idx)
                2'd0: begin
                  tag_out_i_r <= 16'sh07A5;
                  tag_out_q_r <= {10'd0, strm_mode_latched, out_fft_en_latched, cfo_en_latched, 1'b1, he_latched};
                end
                2'd1: begin
                  tag_out_i_r <= dphi_raw_latched[15:0];
                  tag_out_q_r <= {{12{dphi_raw_latched[19]}}, dphi_raw_latched[19:16]};
                end
                2'd2: begin
                  tag_out_i_r <= score_latched;
                  tag_out_q_r <= frame_seq_cnt;
                end
                default: begin
                  tag_out_i_r <= cfg_frame_latched;
                  tag_out_q_r <= {6'd0, cfg_pre_latched};
                end
              endcase

              if (tag_idx == 2'd3) begin
                ret_drain_en_r <= ret_active_latched;
                state          <= ST_DRAIN;
              end else begin
                tag_idx <= tag_idx + 2'd1;
              end
            end
          end

          ST_DRAIN: begin
            if (!need_iq_read_w && !need_dec_read_w) begin
              state             <= ST_WAIT_TAIL;
              state_wait_tail_r <= 1'b1;
            end else if (in_valid) begin
              bram_rd_en_d1 <= 1'b1;
              rd_ptr        <= rd_ptr + 1'b1;
              if (!iq_bram_zero_r) begin
                iq_bram_rem    <= iq_bram_rem - 17'd1;
                iq_bram_zero_r <= (iq_bram_rem == 17'd1);
                iq_bram_le1_r  <= iq_bram_le1_r || (iq_bram_rem == 17'd2);
              end
              if (!dec_bram_zero_r) begin
                dec_bram_rem    <= dec_bram_rem - 17'd1;
                dec_bram_zero_r <= (dec_bram_rem == 17'd1);
                dec_bram_le1_r  <= dec_bram_le1_r || (dec_bram_rem == 17'd2);
              end
              if (iq_bram_le1_r && (!dec_active_latched || dec_burst_done_seen || dec_abort_r || dec_bram_le1_r)) begin
                state             <= ST_WAIT_TAIL;
                state_wait_tail_r <= 1'b1;
              end
            end
          end

          ST_WAIT_TAIL: begin
            if (inflight_zero_r && iq_rot_zero_r && !iq_out_v_r) begin
              if (dec_active_latched && !dec_last_sent) begin
                if (!dec_wr_full) begin
                  dec_wr_en      <= 1'b1;
                  dec_wr_meta_r  <= {1'b1, ~dec_first_sent, he_latched, 1'b1};
                  dec_first_sent <= 1'b1;
                  dec_last_sent  <= 1'b1;
                end
              end else if (!dec_wr_en) begin
                if (!ret_active_latched || dec_abort_r) begin
                  state             <= ST_IDLE;
                  state_nonidle_r   <= 1'b0;
                  state_wait_tail_r <= 1'b0;
                  dec_abort_r       <= 1'b0;
                end else if (dec_strm_done_seen && ret_rd_empty && !ret_rd_valid && !ret_drain_v_r) begin
                  ret_drain_en_r    <= 1'b0;
                  state             <= ST_IDLE;
                  state_nonidle_r   <= 1'b0;
                  state_wait_tail_r <= 1'b0;
                end
              end
            end
          end

          default: begin
            state             <= ST_IDLE;
            state_nonidle_r   <= 1'b0;
            state_wait_tail_r <= 1'b0;
          end
        endcase
      end

      // Handle CORDIC derotator outputs (during ST_DRAIN and ST_WAIT_TAIL)
      if (state_nonidle_r && cordic_rot_valid) begin
        if (active_en_w && !dec_abort_r && iq_active_latched && !iq_rot_zero_r) begin
          iq_rot_rem    <= iq_rot_rem - 17'd1;
          iq_rot_zero_r <= (iq_rot_rem == 17'd1);
          iq_out_v_r    <= 1'b1;
        end

        if (!pre_out_zero_r) begin
          pre_out_rem    <= pre_out_rem - 17'd1;
          pre_out_zero_r <= (pre_out_rem == 17'd1);
        end else if (active_en_w && !dec_abort_r && dec_active_latched && !dec_last_sent) begin
          if (!dec_wr_full) begin
            dec_wr_en      <= 1'b1;
            dec_wr_meta_r  <= {is_last_cordic_w, ~dec_first_sent, he_latched, 1'b0};
            dec_first_sent <= 1'b1;
            if (is_last_cordic_w) begin
              dec_last_sent <= 1'b1;
            end
          end else if (dec_first_sent) begin
            // FIFO full mid-burst: abort cleanly so ST_WAIT_TAIL sends closing is_last=1
            dec_abort_r <= 1'b1;
          end
        end
      end

      // Capture return-FIFO output words (valid 1 l_clk cycle after ret_rd_en)
      if (ret_rd_valid && ret_drain_en_r) begin
        ret_drain_v_r <= 1'b1;
        ret_drain_i_r <= ret_rd_data[31:16];
        ret_drain_q_r <= ret_rd_data[15:0];
      end

      // Registered output stage (only drives RX DMA when gate_en_latched=1)
      out_valid <= gate_en_latched && (tag_out_v_r || iq_out_v_r || ret_drain_v_r);
      if (tag_out_v_r) begin
        out_i <= tag_out_i_r;
        out_q <= tag_out_q_r;
      end else if (ret_drain_v_r) begin
        out_i <= ret_drain_i_r;
        out_q <= ret_drain_q_r;
      end else if (iq_out_v_r) begin
        out_i <= iq_out_i_r;
        out_q <= iq_out_q_r;
      end

      // Counter updates
      if (stat_clear) begin
        gated_sample_cnt <= 32'd0;
        frame_seq_cnt    <= 16'd0;
        pre_ltf_ovf      <= 1'b0;
      end else if (gate_en_latched && (tag_out_v_r || iq_out_v_r || ret_drain_v_r)) begin
        if (gated_sample_cnt != 32'hFFFFFFFF) begin
          gated_sample_cnt <= gated_sample_cnt + 32'd1;
        end
      end
    end
  end

  // Reset-free datapath registers for dec_wr_iq_r / iq_out_i_r / iq_out_q_r
  // (eliminates high-fanout /R and state-dependent /CE on 250 MHz l_clk)
  always @(posedge clk) begin
    dec_wr_iq_r <= {cordic_rot_i, 4'b0000, cordic_rot_q, 4'b0000};
    if (cordic_rot_valid) begin
      iq_out_i_r <= {{4{cordic_rot_i[11]}}, cordic_rot_i};
      iq_out_q_r <= {{4{cordic_rot_q[11]}}, cordic_rot_q};
    end
  end

endmodule
