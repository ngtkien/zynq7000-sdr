`timescale 1ns/1ps
// Packet-gated BRAM ring buffer, CFO derotator, frame tagger, and optional
// CP-stripping 64-pt R2^2SDF FFT feeder on l_clk.
//
// Pipeline & timing optimizations for 250 MHz (4.0 ns) closure:
//   - Local shadow registers for quasi-static CSR config inputs (cfg_frame_r,
//     cfg_pre_r, total_iq_r) isolate DONT_TOUCH CSR FFs and precompute sums.
//   - 2-stage rd_ptr initialization (ST_PREP1 -> ST_PREP2) splits the 3-input
//     subtraction across two clock cycles.
//   - Double-registered BRAM read (bram_rd_word -> bram_rd_word_d2) enables
//     BRAM output register (DOB_REG=1) packing before ofdm_cordic20 Stage 0.
module ofdm_frame_gate #(
  parameter integer BUF_ADDR_W = 10
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               stat_clear,
  input  wire               gate_en,
  input  wire               cfo_comp_en,
  input  wire               out_fft_en,
  input  wire               tag_en,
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
  output reg                out_valid,
  output reg  signed [15:0] out_i,
  output reg  signed [15:0] out_q,
  output wire               gate_busy,
  output reg         [31:0] gated_sample_cnt
);

  localparam integer BUF_DEPTH = (1 << BUF_ADDR_W);

  localparam [2:0] ST_IDLE      = 3'd0;
  localparam [2:0] ST_PREP1     = 3'd1;
  localparam [2:0] ST_PREP2     = 3'd2;
  localparam [2:0] ST_TAG       = 3'd3;
  localparam [2:0] ST_DRAIN     = 3'd4;
  localparam [2:0] ST_WAIT_TAIL = 3'd5;

  // -------------------------------------------------------------------------
  // 1. Local config shadows (breaks DONT_TOUCH CSR fanout + precomputes sum)
  // -------------------------------------------------------------------------
  reg        gate_en_r;
  reg        cfo_comp_en_r;
  reg        out_fft_en_r;
  reg        tag_en_r;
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
      cfg_frame_r   <= 16'd0;
      cfg_pre_r     <= 10'd0;
      total_iq_r    <= 17'd0;
      total_iq_nz_r <= 1'b0;
    end else begin
      gate_en_r     <= gate_en;
      cfo_comp_en_r <= cfo_comp_en;
      out_fft_en_r  <= out_fft_en;
      tag_en_r      <= tag_en;
      cfg_frame_r   <= cfg_frame_samples;
      cfg_pre_r     <= cfg_pre_samples;
      total_iq_r    <= {1'b0, cfg_frame_r} + {7'd0, cfg_pre_r};
      total_iq_nz_r <= (total_iq_r != 17'd0);
    end
  end

  // -------------------------------------------------------------------------
  // 2. 1024-deep dual-port BRAM ring buffer + 2-stage registered read output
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
  // 3. Drain FSM, frame metadata latch, and 4-word frame tag generator
  // -------------------------------------------------------------------------
  reg [2:0]            state;
  reg [1:0]            tag_idx;
  reg [16:0]           bram_rem;
  reg [16:0]           rot_out_rem;
  reg [16:0]           pre_out_rem;

  reg [BUF_ADDR_W-1:0] wr_ptr_snap;
  reg [9:0]            lookback_snap;
  reg [BUF_ADDR_W-1:0] rd_ptr_p1;

  reg signed [19:0]    dphi_raw_latched;
  reg signed [19:0]    neg_dphi_latched;
  reg        [15:0]    score_latched;
  reg                  he_latched;
  reg                  cfo_en_latched;
  reg                  fft_en_latched;
  reg                  tag_en_latched;
  reg        [15:0]    cfg_frame_latched;
  reg        [9:0]     cfg_pre_latched;
  reg        [15:0]    frame_seq_cnt;

  reg                  nco_load_r;
  reg                  bram_rd_en_d1;
  reg                  bram_rd_en_d2;

  reg                  tag_out_v_r;
  reg signed [15:0]    tag_out_i_r;
  reg signed [15:0]    tag_out_q_r;

  assign gate_busy = (state != ST_IDLE);

  // -------------------------------------------------------------------------
  // 4. Dedicated CFO derotator (ofdm_cordic20)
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
  // 5. Optional CP-strip + 64-pt R2^2SDF FFT + 256-entry in_valid rate FIFO
  // -------------------------------------------------------------------------
  reg        [6:0]  sym_smp_cnt;
  reg               fft_sym_open;
  reg               fft_in_valid_r;
  reg               fft_sym_start_r;
  reg signed [15:0] fft_in_i_r;
  reg signed [15:0] fft_in_q_r;
  reg        [15:0] fft_syms_sent;

  wire               fft_out_valid;
  wire               fft_out_sym_first;
  wire        [5:0]  fft_out_bin_idx;
  wire signed [15:0] fft_out_i;
  wire signed [15:0] fft_out_q;

  ofdm_fft_sdf #(
    .LOG2_N (6),
    .WIDTH  (16)
  ) u_gate_fft (
    .clk           (clk),
    .rst           (rst),
    .sym_start     (fft_sym_start_r),
    .in_valid      (fft_in_valid_r),
    .in_i          (fft_in_i_r),
    .in_q          (fft_in_q_r),
    .out_valid     (fft_out_valid),
    .out_sym_first (fft_out_sym_first),
    .out_bin_idx   (fft_out_bin_idx),
    .out_i         (fft_out_i),
    .out_q         (fft_out_q)
  );

  (* ram_style = "distributed" *) reg [31:0] fft_out_fifo [0:255];
  reg  [7:0]  fft_fifo_wr_ptr;
  reg  [7:0]  fft_fifo_rd_ptr;
  reg  [8:0]  fft_fifo_count;
  reg         fft_fifo_nonempty_r;
  reg         fft_fifo_notfull_r;
  reg         fft_drain_en_r;
  reg  [21:0] fft_bins_emitted;
  reg         fft_bins_done_r;

  wire fft_fifo_wr_en  = fft_en_latched && fft_out_valid && fft_fifo_notfull_r;
  wire fft_fifo_pop_en = fft_drain_en_r && in_valid && fft_fifo_nonempty_r;

  wire [31:0] fft_fifo_rd_word = fft_out_fifo[fft_fifo_rd_ptr];

  always @(posedge clk) begin
    if (fft_fifo_wr_en) begin
      fft_out_fifo[fft_fifo_wr_ptr] <= {fft_out_i, fft_out_q};
    end
  end

  // Direct IQ output registers (when out_fft_en == 0)
  reg               iq_out_v_r;
  reg signed [15:0] iq_out_i_r;
  reg signed [15:0] iq_out_q_r;

  // FFT output registers (when out_fft_en == 1)
  reg               fft_drain_v_r;
  reg signed [15:0] fft_drain_i_r;
  reg signed [15:0] fft_drain_q_r;

  wire [21:0] fft_bins_expected = {fft_syms_sent, 6'b000000};

  // -------------------------------------------------------------------------
  // 6. Main control and output mux
  // -------------------------------------------------------------------------
  always @(posedge clk) begin
    if (rst) begin
      wr_ptr              <= {BUF_ADDR_W{1'b0}};
      rd_ptr              <= {BUF_ADDR_W{1'b0}};
      wr_ptr_snap         <= {BUF_ADDR_W{1'b0}};
      lookback_snap       <= 10'd0;
      rd_ptr_p1           <= {BUF_ADDR_W{1'b0}};
      state               <= ST_IDLE;
      tag_idx             <= 2'd0;
      bram_rem            <= 17'd0;
      rot_out_rem         <= 17'd0;
      pre_out_rem         <= 17'd0;
      dphi_raw_latched    <= 20'sd0;
      neg_dphi_latched    <= 20'sd0;
      score_latched       <= 16'd0;
      he_latched          <= 1'b0;
      cfo_en_latched      <= 1'b0;
      fft_en_latched      <= 1'b0;
      tag_en_latched      <= 1'b0;
      cfg_frame_latched   <= 16'd0;
      cfg_pre_latched     <= 10'd0;
      frame_seq_cnt       <= 16'd0;
      nco_load_r          <= 1'b0;
      bram_rd_en_d1       <= 1'b0;
      bram_rd_en_d2       <= 1'b0;
      tag_out_v_r         <= 1'b0;
      tag_out_i_r         <= 16'sd0;
      tag_out_q_r         <= 16'sd0;
      sym_smp_cnt         <= 7'd0;
      fft_sym_open        <= 1'b0;
      fft_in_valid_r      <= 1'b0;
      fft_sym_start_r     <= 1'b0;
      fft_in_i_r          <= 16'sd0;
      fft_in_q_r          <= 16'sd0;
      fft_syms_sent       <= 16'd0;
      fft_fifo_wr_ptr     <= 8'd0;
      fft_fifo_rd_ptr     <= 8'd0;
      fft_fifo_count      <= 9'd0;
      fft_fifo_nonempty_r <= 1'b0;
      fft_fifo_notfull_r  <= 1'b1;
      fft_drain_en_r      <= 1'b0;
      fft_bins_emitted    <= 22'd0;
      fft_bins_done_r     <= 1'b1;
      iq_out_v_r          <= 1'b0;
      iq_out_i_r          <= 16'sd0;
      iq_out_q_r          <= 16'sd0;
      fft_drain_v_r       <= 1'b0;
      fft_drain_i_r       <= 16'sd0;
      fft_drain_q_r       <= 16'sd0;
      out_valid           <= 1'b0;
      out_i               <= 16'sd0;
      out_q               <= 16'sd0;
      gated_sample_cnt    <= 32'd0;
    end else begin
      if (in_valid) begin
        wr_ptr <= wr_ptr + 1'b1;
      end

      // Default single-cycle strobes
      nco_load_r      <= 1'b0;
      bram_rd_en_d1   <= 1'b0;
      bram_rd_en_d2   <= bram_rd_en_d1;
      tag_out_v_r     <= 1'b0;
      fft_in_valid_r  <= 1'b0;
      fft_sym_start_r <= 1'b0;
      iq_out_v_r      <= 1'b0;
      fft_drain_v_r   <= 1'b0;

      fft_bins_done_r <= (fft_bins_emitted == fft_bins_expected);

      // FFT output FIFO pointers & precomputed status flags
      if (state == ST_IDLE) begin
        fft_fifo_wr_ptr     <= 8'd0;
        fft_fifo_rd_ptr     <= 8'd0;
        fft_fifo_count      <= 9'd0;
        fft_fifo_nonempty_r <= 1'b0;
        fft_fifo_notfull_r  <= 1'b1;
      end else begin
        if (fft_fifo_wr_en) fft_fifo_wr_ptr <= fft_fifo_wr_ptr + 8'd1;
        if (fft_fifo_pop_en) fft_fifo_rd_ptr <= fft_fifo_rd_ptr + 8'd1;
        case ({fft_fifo_wr_en, fft_fifo_pop_en})
          2'b10: begin
            fft_fifo_count      <= fft_fifo_count + 9'd1;
            fft_fifo_nonempty_r <= 1'b1;
            fft_fifo_notfull_r  <= (fft_fifo_count != 9'd255);
          end
          2'b01: begin
            fft_fifo_count      <= fft_fifo_count - 9'd1;
            fft_fifo_nonempty_r <= (fft_fifo_count != 9'd1);
            fft_fifo_notfull_r  <= 1'b1;
          end
          default: begin
            fft_fifo_count <= fft_fifo_count;
          end
        endcase
      end

      if (!gate_en_r) begin
        state          <= ST_IDLE;
        bram_rem       <= 17'd0;
        rot_out_rem    <= 17'd0;
        pre_out_rem    <= 17'd0;
        fft_drain_en_r <= 1'b0;
      end else begin
        case (state)
          ST_IDLE: begin
            fft_drain_en_r <= 1'b0;
            if (frame_trig_pulse && total_iq_nz_r) begin
              wr_ptr_snap       <= wr_ptr;
              lookback_snap     <= trig_lookback_samples;
              bram_rem          <= total_iq_r;
              rot_out_rem       <= total_iq_r;
              pre_out_rem       <= {7'd0, cfg_pre_r};
              dphi_raw_latched  <= dphi_total_bam20;
              neg_dphi_latched  <= -dphi_total_bam20;
              score_latched     <= lts_score;
              he_latched        <= he_rlsig_flag;
              cfo_en_latched    <= cfo_comp_en_r;
              fft_en_latched    <= out_fft_en_r;
              tag_en_latched    <= tag_en_r;
              cfg_frame_latched <= cfg_frame_r;
              cfg_pre_latched   <= cfg_pre_r;
              frame_seq_cnt     <= frame_seq_cnt + 16'd1;
              nco_load_r        <= 1'b1;
              sym_smp_cnt       <= 7'd0;
              fft_sym_open      <= 1'b0;
              fft_syms_sent     <= 16'd0;
              fft_bins_emitted  <= 22'd0;
              tag_idx           <= 2'd0;
              state             <= ST_PREP1;
            end
          end

          ST_PREP1: begin
            rd_ptr_p1 <= wr_ptr_snap - lookback_snap;
            state     <= ST_PREP2;
          end

          ST_PREP2: begin
            rd_ptr         <= rd_ptr_p1 - cfg_pre_latched;
            fft_drain_en_r <= fft_en_latched && !tag_en_latched;
            state          <= tag_en_latched ? ST_TAG : ST_DRAIN;
          end

          ST_TAG: begin
            if (in_valid) begin
              tag_out_v_r <= 1'b1;
              case (tag_idx)
                2'd0: begin
                  tag_out_i_r <= 16'sh07A5;
                  tag_out_q_r <= {12'd0, fft_en_latched, cfo_en_latched, 1'b1, he_latched};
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
                fft_drain_en_r <= fft_en_latched;
                state          <= ST_DRAIN;
              end else begin
                tag_idx <= tag_idx + 2'd1;
              end
            end
          end

          ST_DRAIN: begin
            if (in_valid) begin
              bram_rd_en_d1 <= 1'b1;
              rd_ptr        <= rd_ptr + 1'b1;
              bram_rem      <= bram_rem - 17'd1;
              if (bram_rem == 17'd1) begin
                state <= ST_WAIT_TAIL;
              end
            end
          end

          ST_WAIT_TAIL: begin
            if (rot_out_rem == 17'd0) begin
              if (!fft_en_latched) begin
                if (!iq_out_v_r) begin
                  state <= ST_IDLE;
                end
              end else begin
                if (!fft_in_valid_r && fft_bins_done_r && !fft_fifo_nonempty_r && !fft_drain_v_r) begin
                  fft_drain_en_r <= 1'b0;
                  state          <= ST_IDLE;
                end
              end
            end
          end

          default: begin
            state <= ST_IDLE;
          end
        endcase
      end

      // Handle CORDIC derotator outputs (during ST_DRAIN and ST_WAIT_TAIL)
      if (gate_en_r && (state != ST_IDLE) && cordic_rot_valid && (rot_out_rem != 17'd0)) begin
        rot_out_rem <= rot_out_rem - 17'd1;
        if (!fft_en_latched) begin
          iq_out_v_r <= 1'b1;
          iq_out_i_r <= {{4{cordic_rot_i[11]}}, cordic_rot_i};
          iq_out_q_r <= {{4{cordic_rot_q[11]}}, cordic_rot_q};
        end else begin
          if (pre_out_rem != 17'd0) begin
            pre_out_rem <= pre_out_rem - 17'd1;
          end else begin
            if (sym_smp_cnt == 7'd79) begin
              sym_smp_cnt <= 7'd0;
            end else begin
              sym_smp_cnt <= sym_smp_cnt + 7'd1;
            end

            if (sym_smp_cnt >= 7'd16) begin
              // |rot_out_rem[16:6] tests rot_out_rem >= 64 with zero carry chain
              if ((sym_smp_cnt == 7'd16) && (|rot_out_rem[16:6])) begin
                fft_sym_open    <= 1'b1;
                fft_in_valid_r  <= 1'b1;
                fft_sym_start_r <= 1'b1;
                fft_in_i_r      <= {cordic_rot_i, 4'b0000};
                fft_in_q_r      <= {cordic_rot_q, 4'b0000};
                fft_syms_sent   <= fft_syms_sent + 16'd1;
              end else if ((sym_smp_cnt > 7'd16) && fft_sym_open) begin
                fft_in_valid_r  <= 1'b1;
                fft_sym_start_r <= 1'b0;
                fft_in_i_r      <= {cordic_rot_i, 4'b0000};
                fft_in_q_r      <= {cordic_rot_q, 4'b0000};
                if (sym_smp_cnt == 7'd79) begin
                  fft_sym_open <= 1'b0;
                end
              end
            end else begin
              fft_sym_open <= 1'b0;
            end
          end
        end
      end

      // Pop FFT output FIFO strictly at in_valid rate
      if (fft_fifo_pop_en) begin
        fft_drain_v_r    <= 1'b1;
        fft_drain_i_r    <= fft_fifo_rd_word[31:16];
        fft_drain_q_r    <= fft_fifo_rd_word[15:0];
        fft_bins_emitted <= fft_bins_emitted + 22'd1;
      end

      // Registered output stage
      out_valid <= tag_out_v_r | iq_out_v_r | fft_drain_v_r;
      if (tag_out_v_r) begin
        out_i <= tag_out_i_r;
        out_q <= tag_out_q_r;
      end else if (fft_drain_v_r) begin
        out_i <= fft_drain_i_r;
        out_q <= fft_drain_q_r;
      end else if (iq_out_v_r) begin
        out_i <= iq_out_i_r;
        out_q <= iq_out_q_r;
      end

      // Counter updates
      if (stat_clear) begin
        gated_sample_cnt <= 32'd0;
        frame_seq_cnt    <= 16'd0;
      end else if (tag_out_v_r || iq_out_v_r || fft_drain_v_r) begin
        if (gated_sample_cnt != 32'hFFFFFFFF) begin
          gated_sample_cnt <= gated_sample_cnt + 32'd1;
        end
      end
    end
  end

endmodule
