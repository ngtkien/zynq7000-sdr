`timescale 1ns/1ps
// License-free parameterized Radix-2^2 SDF streaming FFT (LOG2_N=6 -> 64-pt active,
// parameterized for even LOG2_N such as LOG2_N=8 -> 256-pt Wi-Fi 6).
// Features:
//   - 1/N scaling (convergent-style +1 rounding per radix-2 butterfly)
//   - Pipelined DSP48E1 complex twiddle multipliers (quarter-wave Q1.14 ROM)
//   - Natural bin order 0..N-1 output via ping-pong bit-reversal reorder buffer
//   - Supports arbitrary in_valid duty cycles, CP-gap skipping between sym_start
//     pulses, back-to-back frames, and automatic idle flush for single-symbol bursts
//   - Designed for 250 MHz (4.0 ns) timing closure on Zynq-7020 (-2)
module ofdm_fft_sdf #(
  parameter integer LOG2_N = 6,
  parameter integer WIDTH  = 16
) (
  input  wire                     clk,
  input  wire                     rst,
  input  wire                     sym_start,
  input  wire                     in_valid,
  input  wire signed [WIDTH-1:0]  in_i,
  input  wire signed [WIDTH-1:0]  in_q,
  output reg                      out_valid,
  output reg                      out_sym_first,
  output reg         [LOG2_N-1:0] out_bin_idx,
  output wire signed [WIDTH-1:0]  out_i,
  output wire signed [WIDTH-1:0]  out_q
);

  localparam integer N          = (1 << LOG2_N);
  localparam integer W_INT      = WIDTH + 3; // 1 MSB headroom + WIDTH + 2 fractional bits
  localparam integer NUM_PAIRS  = LOG2_N / 2;
  localparam integer FLUSH_WAIT = 2 * N;

  // -------------------------------------------------------------------------
  // 1. Input symbol framing, 2*N-deep FIFO, and auto-flush scheduler
  // -------------------------------------------------------------------------
  localparam integer FIFO_AW = LOG2_N + 1;
  localparam integer FIFO_D  = (1 << FIFO_AW);

  (* ram_style = "distributed" *) reg [2*WIDTH:0] in_fifo_mem [0:FIFO_D-1];
  reg [FIFO_AW-1:0] fifo_wr_ptr;
  reg [FIFO_AW-1:0] fifo_rd_ptr;
  reg [FIFO_AW:0]   fifo_count;

  reg [LOG2_N-1:0]  in_rem;
  reg               in_active_r;
  reg               fifo_nonempty_r;
  reg [LOG2_N+1:0]  sdf_flush_rem;
  reg               flush_nonzero_r;
  reg [LOG2_N+1:0]  idle_cnt;
  reg               flushing_active;

  wire accept_start  = in_valid && sym_start;
  wire accept_body   = in_valid && !sym_start && in_active_r;
  wire fifo_wr_en    = accept_start || accept_body;
  wire [2*WIDTH:0] fifo_wr_data = {accept_start, in_i, in_q};

  wire can_pop_fifo  = fifo_nonempty_r && !flushing_active;
  wire do_flush_step = flushing_active && flush_nonzero_r;
  wire launch_step_w = can_pop_fifo || do_flush_step;

  // Combinational FIFO read aligned with fifo_rd_ptr
  wire [2*WIDTH:0]  fifo_rd_word = in_fifo_mem[fifo_rd_ptr];
  wire              fifo_rd_first = fifo_rd_word[2*WIDTH];
  wire signed [WIDTH-1:0] fifo_rd_i = fifo_rd_word[2*WIDTH-1:WIDTH];
  wire signed [WIDTH-1:0] fifo_rd_q = fifo_rd_word[WIDTH-1:0];

  (* MAX_FANOUT = 32 *) reg sdf_step_r;
  reg [LOG2_N-1:0]        sdf_in_cnt;
  reg [LOG2_N-1:0]        sdf_next_cnt;
  reg                     sdf_in_tok;
  reg                     sdf_in_first;
  reg signed [W_INT-1:0]  sdf_in_i;
  reg signed [W_INT-1:0]  sdf_in_q;

  always @(posedge clk) begin
    if (fifo_wr_en) begin
      in_fifo_mem[fifo_wr_ptr] <= fifo_wr_data;
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      fifo_wr_ptr     <= {FIFO_AW{1'b0}};
      fifo_rd_ptr     <= {FIFO_AW{1'b0}};
      fifo_count      <= {(FIFO_AW+1){1'b0}};
      fifo_nonempty_r <= 1'b0;
      in_rem          <= {LOG2_N{1'b0}};
      in_active_r     <= 1'b0;
      sdf_flush_rem   <= {(LOG2_N+2){1'b0}};
      flush_nonzero_r <= 1'b0;
      idle_cnt        <= {(LOG2_N+2){1'b0}};
      flushing_active <= 1'b0;
      sdf_step_r      <= 1'b0;
      sdf_in_cnt      <= {LOG2_N{1'b0}};
      sdf_next_cnt    <= {LOG2_N{1'b0}};
      sdf_in_tok      <= 1'b0;
      sdf_in_first    <= 1'b0;
      sdf_in_i        <= {W_INT{1'b0}};
      sdf_in_q        <= {W_INT{1'b0}};
    end else begin
      if (accept_start) begin
        in_rem      <= N - 1;
        in_active_r <= 1'b1;
      end else if (accept_body) begin
        in_rem      <= in_rem - 1'b1;
        in_active_r <= (in_rem != {{(LOG2_N-1){1'b0}}, 1'b1});
      end

      if (fifo_wr_en) begin
        fifo_wr_ptr <= fifo_wr_ptr + 1'b1;
      end
      if (can_pop_fifo) begin
        fifo_rd_ptr <= fifo_rd_ptr + 1'b1;
      end

      case ({fifo_wr_en, can_pop_fifo})
        2'b10: begin
          fifo_count      <= fifo_count + 1'b1;
          fifo_nonempty_r <= 1'b1;
        end
        2'b01: begin
          fifo_count      <= fifo_count - 1'b1;
          fifo_nonempty_r <= (fifo_count != {{FIFO_AW{1'b0}}, 1'b1});
        end
        default: begin
          fifo_count <= fifo_count;
        end
      endcase

      // Track whether SDF still holds an un-flushed symbol tail (2*N covers N-1 + pipe stages and aligns cnt to 0)
      if (can_pop_fifo && (sdf_next_cnt == (N - 1))) begin
        sdf_flush_rem   <= (2 * N);
        flush_nonzero_r <= 1'b1;
      end else if (do_flush_step) begin
        sdf_flush_rem   <= sdf_flush_rem - 1'b1;
        flush_nonzero_r <= (sdf_flush_rem != {{(LOG2_N+1){1'b0}}, 1'b1});
      end

      // Idle timer before auto-flushing remaining SDF delay stages
      if (fifo_wr_en || in_active_r || fifo_nonempty_r || !flush_nonzero_r) begin
        idle_cnt <= {(LOG2_N+2){1'b0}};
      end else if (!flushing_active && (idle_cnt < FLUSH_WAIT[LOG2_N+1:0])) begin
        idle_cnt <= idle_cnt + 1'b1;
      end

      if (!flushing_active && (idle_cnt == FLUSH_WAIT[LOG2_N+1:0]) &&
          flush_nonzero_r && !fifo_wr_en && !fifo_nonempty_r) begin
        flushing_active <= 1'b1;
      end else if (do_flush_step && (sdf_flush_rem == {{(LOG2_N+1){1'b0}}, 1'b1})) begin
        flushing_active <= 1'b0;
      end

      // Pure FF-registered stage step & input feed (0 LUT levels before CE)
      sdf_step_r <= launch_step_w;
      if (launch_step_w) begin
        sdf_in_cnt   <= sdf_next_cnt;
        sdf_next_cnt <= sdf_next_cnt + 1'b1;
        sdf_in_tok   <= can_pop_fifo;
        sdf_in_first <= can_pop_fifo && fifo_rd_first;
        sdf_in_i     <= can_pop_fifo ? {{1{fifo_rd_i[WIDTH-1]}}, fifo_rd_i, 2'b00} : {W_INT{1'b0}};
        sdf_in_q     <= can_pop_fifo ? {{1{fifo_rd_q[WIDTH-1]}}, fifo_rd_q, 2'b00} : {W_INT{1'b0}};
      end
    end
  end

  wire sdf_step = sdf_step_r;

  // -------------------------------------------------------------------------
  // 2. Radix-2^2 SDF Stages (NUM_PAIRS pairs of BF2I -> (-j) -> BF2II -> TW)
  // -------------------------------------------------------------------------
  wire signed [W_INT-1:0] stg_i     [0:NUM_PAIRS];
  wire signed [W_INT-1:0] stg_q     [0:NUM_PAIRS];
  wire [LOG2_N-1:0]       stg_cnt   [0:NUM_PAIRS];
  wire                    stg_tok   [0:NUM_PAIRS];
  wire                    stg_first [0:NUM_PAIRS];

  assign stg_i[0]     = sdf_in_i;
  assign stg_q[0]     = sdf_in_q;
  assign stg_cnt[0]   = sdf_in_cnt;
  assign stg_tok[0]   = sdf_in_tok;
  assign stg_first[0] = sdf_in_first;

  genvar p;
  generate
    for (p = 0; p < NUM_PAIRS; p = p + 1) begin : gen_r22_pair
      localparam integer S1       = LOG2_N - 1 - 2 * p;
      localparam integer S0       = S1 - 1;
      localparam integer D1       = (1 << S1);
      localparam integer D2       = (1 << S0);
      localparam integer TW_SHIFT = LOG2_N - 1 - S1;

      wire signed [W_INT-1:0] bf1_out_i, bf1_out_q;
      wire [LOG2_N-1:0]       bf1_out_cnt;
      wire                    bf1_out_tok, bf1_out_first;

      ofdm_fft_bf2 #(
        .LOG2_N    (LOG2_N),
        .WIDTH_INT (W_INT),
        .STAGE_BIT (S1),
        .IS_BF2I   (1)
      ) u_bf2i (
        .clk       (clk),
        .rst       (rst),
        .step_en   (sdf_step),
        .in_cnt    (stg_cnt[p]),
        .in_tok    (stg_tok[p]),
        .in_first  (stg_first[p]),
        .in_i      (stg_i[p]),
        .in_q      (stg_q[p]),
        .out_cnt   (bf1_out_cnt),
        .out_tok   (bf1_out_tok),
        .out_first (bf1_out_first),
        .out_i     (bf1_out_i),
        .out_q     (bf1_out_q)
      );

      wire signed [W_INT-1:0] bf2_out_i, bf2_out_q;
      wire [LOG2_N-1:0]       bf2_out_cnt;
      wire                    bf2_out_tok, bf2_out_first;

      ofdm_fft_bf2 #(
        .LOG2_N    (LOG2_N),
        .WIDTH_INT (W_INT),
        .STAGE_BIT (S0),
        .IS_BF2I   (0)
      ) u_bf2ii (
        .clk       (clk),
        .rst       (rst),
        .step_en   (sdf_step),
        .in_cnt    (bf1_out_cnt),
        .in_tok    (bf1_out_tok),
        .in_first  (bf1_out_first),
        .in_i      (bf1_out_i),
        .in_q      (bf1_out_q),
        .out_cnt   (bf2_out_cnt),
        .out_tok   (bf2_out_tok),
        .out_first (bf2_out_first),
        .out_i     (bf2_out_i),
        .out_q     (bf2_out_q)
      );

      if (S0 > 0) begin : gen_twiddle
        // Twiddle multiplier index from BF2II output phase (shift-add only)
        wire b1_w = bf2_out_cnt[S1];
        wire b0_w = bf2_out_cnt[S0];
        wire [LOG2_N-1:0] r_part_w = {{(LOG2_N-S0){1'b0}}, bf2_out_cnt[S0-1:0]};
        reg  [LOG2_N-1:0] r_scaled_w;
        always @(*) begin
          case ({b1_w, b0_w})
            2'b11:   r_scaled_w = {LOG2_N{1'b0}};
            2'b01:   r_scaled_w = r_part_w;
            2'b00:   r_scaled_w = r_part_w << 1;
            default: r_scaled_w = r_part_w + (r_part_w << 1); // 2'b10 -> 3*r
          endcase
        end
        wire [LOG2_N-1:0] tw_idx_w = r_scaled_w << TW_SHIFT;

        ofdm_fft_tw_mul #(
          .LOG2_N    (LOG2_N),
          .WIDTH_INT (W_INT)
        ) u_tw (
          .clk       (clk),
          .rst       (rst),
          .step_en   (sdf_step),
          .in_cnt    (bf2_out_cnt),
          .in_tok    (bf2_out_tok),
          .in_first  (bf2_out_first),
          .tw_idx    (tw_idx_w),
          .in_i      (bf2_out_i),
          .in_q      (bf2_out_q),
          .out_cnt   (stg_cnt[p+1]),
          .out_tok   (stg_tok[p+1]),
          .out_first (stg_first[p+1]),
          .out_i     (stg_i[p+1]),
          .out_q     (stg_q[p+1])
        );
      end else begin : gen_no_twiddle
        assign stg_cnt[p+1]   = bf2_out_cnt;
        assign stg_tok[p+1]   = bf2_out_tok;
        assign stg_first[p+1] = bf2_out_first;
        assign stg_i[p+1]     = bf2_out_i;
        assign stg_q[p+1]     = bf2_out_q;
      end
    end
  endgenerate

  // -------------------------------------------------------------------------
  // 3. Output rounding + saturation and Ping-Pong Bit-Reversal Reorder Buffer
  // -------------------------------------------------------------------------
  wire                    sdf_out_tok   = stg_tok[NUM_PAIRS];
  wire                    sdf_out_first = stg_first[NUM_PAIRS];
  wire signed [W_INT-1:0] sdf_out_i     = stg_i[NUM_PAIRS];
  wire signed [W_INT-1:0] sdf_out_q     = stg_q[NUM_PAIRS];

  // Round >> 2 and saturate to signed WIDTH bits
  wire signed [W_INT-1:0] rnd_i_sum = sdf_out_i + {{(W_INT-2){1'b0}}, 2'd2};
  wire signed [W_INT-1:0] rnd_q_sum = sdf_out_q + {{(W_INT-2){1'b0}}, 2'd2};
  wire signed [WIDTH:0]   shr_i_w   = rnd_i_sum[W_INT-1:2];
  wire signed [WIDTH:0]   shr_q_w   = rnd_q_sum[W_INT-1:2];

  localparam signed [WIDTH-1:0] SAT_MAX = (1 <<< (WIDTH - 1)) - 1;
  localparam signed [WIDTH-1:0] SAT_MIN = -(1 <<< (WIDTH - 1));

  function signed [WIDTH-1:0] sat_out;
    input signed [WIDTH:0] v;
    begin
      if (!v[WIDTH] && v[WIDTH-1]) begin
        sat_out = SAT_MAX;
      end else if (v[WIDTH] && !v[WIDTH-1]) begin
        sat_out = SAT_MIN;
      end else begin
        sat_out = v[WIDTH-1:0];
      end
    end
  endfunction

  function [LOG2_N-1:0] bitrev;
    input [LOG2_N-1:0] idx;
    integer b;
    begin
      for (b = 0; b < LOG2_N; b = b + 1) begin
        bitrev[b] = idx[LOG2_N - 1 - b];
      end
    end
  endfunction

  (* ram_style = "block" *) reg [2*WIDTH-1:0] reord_ram [0:(2*N)-1];

  reg               wr_bank;
  reg [LOG2_N-1:0]  wr_idx;
  reg               rd_active;
  reg               rd_bank;
  reg [LOG2_N-1:0]  rd_idx;
  reg [2*WIDTH-1:0] reord_rd_word_r;
  initial reord_rd_word_r = {(2*WIDTH){1'b0}};

  wire [LOG2_N-1:0] wr_idx_eff = sdf_out_first ? {LOG2_N{1'b0}} : wr_idx;
  wire              wr_fire    = sdf_step && sdf_out_tok;
  wire              wr_done    = wr_fire && (wr_idx_eff == (N - 1));
  wire [LOG2_N:0]   wr_addr    = {wr_bank, bitrev(wr_idx_eff)};

  // Pipeline stage between final rounding/saturation and reord_ram write
  // for >1 ns setup slack at 250 MHz rx_clk (cuts CARRY4+sat+RAM_WA path).
  reg                     sc_wr_fire_r;
  reg                     sc_wr_done_r;
  reg                     sc_wr_bank_r;
  reg [LOG2_N:0]          sc_wr_addr_r;
  reg signed [WIDTH-1:0]  sc_i_r;
  reg signed [WIDTH-1:0]  sc_q_r;

  wire [LOG2_N:0]   rd_addr = {rd_bank, rd_idx};
  assign out_i = reord_rd_word_r[2*WIDTH-1:WIDTH];
  assign out_q = reord_rd_word_r[WIDTH-1:0];

  always @(posedge clk) begin
    if (wr_fire) begin
      sc_i_r       <= sat_out(shr_i_w);
      sc_q_r       <= sat_out(shr_q_w);
      sc_wr_addr_r <= wr_addr;
      sc_wr_bank_r <= wr_bank;
    end
    if (sc_wr_fire_r) begin
      reord_ram[sc_wr_addr_r] <= {sc_i_r, sc_q_r};
    end
    if (rd_active) begin
      reord_rd_word_r <= reord_ram[rd_addr];
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      wr_bank       <= 1'b0;
      wr_idx        <= {LOG2_N{1'b0}};
      sc_wr_fire_r  <= 1'b0;
      sc_wr_done_r  <= 1'b0;
      rd_active     <= 1'b0;
      rd_bank       <= 1'b0;
      rd_idx        <= {LOG2_N{1'b0}};
      out_valid     <= 1'b0;
      out_sym_first <= 1'b0;
      out_bin_idx   <= {LOG2_N{1'b0}};
    end else begin
      sc_wr_fire_r <= wr_fire;
      sc_wr_done_r <= wr_done;

      if (wr_fire) begin
        if (wr_done) begin
          wr_idx  <= {LOG2_N{1'b0}};
          wr_bank <= ~wr_bank;
        end else begin
          wr_idx <= wr_idx_eff + 1'b1;
        end
      end

      if (sc_wr_done_r) begin
        rd_active <= 1'b1;
        rd_bank   <= sc_wr_bank_r;
        rd_idx    <= {LOG2_N{1'b0}};
      end else if (rd_active) begin
        if (rd_idx == (N - 1)) begin
          rd_active <= 1'b0;
          rd_idx    <= {LOG2_N{1'b0}};
        end else begin
          rd_idx <= rd_idx + 1'b1;
        end
      end

      out_valid     <= rd_active;
      out_sym_first <= rd_active && (rd_idx == {LOG2_N{1'b0}});
      out_bin_idx   <= rd_idx;
    end
  end

endmodule


// ---------------------------------------------------------------------------
// Single SDF Radix-2 Butterfly Stage (BF2I with -j swap, or BF2II)
//   - For STAGE_BIT <= 3 (D <= 8): 1-cycle pipelined shift-register butterfly
//   - For STAGE_BIT >= 4 (D >= 16): 2-cycle pipelined distributed-RAM butterfly
// ---------------------------------------------------------------------------
module ofdm_fft_bf2 #(
  parameter integer LOG2_N    = 6,
  parameter integer WIDTH_INT = 19,
  parameter integer STAGE_BIT = 5,
  parameter integer IS_BF2I   = 1
) (
  input  wire                         clk,
  input  wire                         rst,
  input  wire                         step_en,
  input  wire        [LOG2_N-1:0]     in_cnt,
  input  wire                         in_tok,
  input  wire                         in_first,
  input  wire signed [WIDTH_INT-1:0]  in_i,
  input  wire signed [WIDTH_INT-1:0]  in_q,
  output reg         [LOG2_N-1:0]     out_cnt,
  output reg                          out_tok,
  output reg                          out_first,
  output reg  signed [WIDTH_INT-1:0]  out_i,
  output reg  signed [WIDTH_INT-1:0]  out_q
);

  localparam integer D = (1 << STAGE_BIT);

  function signed [WIDTH_INT-1:0] rnd_div2;
    input signed [WIDTH_INT:0] sum_in;
    reg   signed [WIDTH_INT:0] biased;
    begin
      biased   = sum_in + {{WIDTH_INT{1'b0}}, 1'b1};
      rnd_div2 = biased[WIDTH_INT:1];
    end
  endfunction

  // Delay lines for symbol token and first-sample marker (D steps)
  reg [D-1:0] tok_sr;
  reg [D-1:0] first_sr;

  generate
    if (STAGE_BIT <= 3) begin : gen_sr_bf
      // D = 1, 2, 4, or 8: FF shift register + 1-cycle output FF
      reg signed [WIDTH_INT-1:0] dly_i [0:D-1];
      reg signed [WIDTH_INT-1:0] dly_q [0:D-1];

      wire signed [WIDTH_INT-1:0] old_i = dly_i[D-1];
      wire signed [WIDTH_INT-1:0] old_q = dly_q[D-1];

      wire signed [WIDTH_INT:0] sum_i_w = $signed({old_i[WIDTH_INT-1], old_i}) + $signed({in_i[WIDTH_INT-1], in_i});
      wire signed [WIDTH_INT:0] sum_q_w = $signed({old_q[WIDTH_INT-1], old_q}) + $signed({in_q[WIDTH_INT-1], in_q});
      wire signed [WIDTH_INT:0] dif_i_w = $signed({old_i[WIDTH_INT-1], old_i}) - $signed({in_i[WIDTH_INT-1], in_i});
      wire signed [WIDTH_INT:0] dif_q_w = $signed({old_q[WIDTH_INT-1], old_q}) - $signed({in_q[WIDTH_INT-1], in_q});

      wire signed [WIDTH_INT-1:0] sum_i_r = rnd_div2(sum_i_w);
      wire signed [WIDTH_INT-1:0] sum_q_r = rnd_div2(sum_q_w);
      wire signed [WIDTH_INT-1:0] dif_i_r = rnd_div2(dif_i_w);
      wire signed [WIDTH_INT-1:0] dif_q_r = rnd_div2(dif_q_w);

      localparam integer PREV_BIT  = (STAGE_BIT > 0) ? (STAGE_BIT - 1) : 0;
      wire b_sel     = in_cnt[STAGE_BIT];
      wire neg_j_sel = (IS_BF2I != 0) && (STAGE_BIT > 0) && !b_sel && in_cnt[PREV_BIT];

      integer k;
      always @(posedge clk) begin
        if (rst) begin
          tok_sr    <= {D{1'b0}};
          first_sr  <= {D{1'b0}};
          out_cnt   <= {LOG2_N{1'b0}};
          out_tok   <= 1'b0;
          out_first <= 1'b0;
          out_i     <= {WIDTH_INT{1'b0}};
          out_q     <= {WIDTH_INT{1'b0}};
          for (k = 0; k < D; k = k + 1) begin
            dly_i[k] <= {WIDTH_INT{1'b0}};
            dly_q[k] <= {WIDTH_INT{1'b0}};
          end
        end else if (step_en) begin
          if (D == 1) begin
            tok_sr[0]   <= in_tok;
            first_sr[0] <= in_first;
            dly_i[0]    <= b_sel ? dif_i_r : in_i;
            dly_q[0]    <= b_sel ? dif_q_r : in_q;
          end else begin
            tok_sr   <= {tok_sr[D-2:0], in_tok};
            first_sr <= {first_sr[D-2:0], in_first};
            for (k = D - 1; k >= 1; k = k - 1) begin
              dly_i[k] <= dly_i[k-1];
              dly_q[k] <= dly_q[k-1];
            end
            dly_i[0] <= b_sel ? dif_i_r : in_i;
            dly_q[0] <= b_sel ? dif_q_r : in_q;
          end

          out_cnt   <= in_cnt;
          out_tok   <= tok_sr[D-1];
          out_first <= first_sr[D-1];
          if (b_sel) begin
            out_i <= sum_i_r;
            out_q <= sum_q_r;
          end else if (neg_j_sel) begin
            out_i <= old_q;
            out_q <= -old_i;
          end else begin
            out_i <= old_i;
            out_q <= old_q;
          end
        end
      end
    end else begin : gen_ram_bf
      // D >= 16: 2-cycle pipelined distributed-RAM butterfly (safe read/write separation >= 14)
      (* ram_style = "distributed" *) reg [2*WIDTH_INT-1:0] delay_ram [0:D-1];

      wire [STAGE_BIT-1:0] rd_addr = in_cnt[STAGE_BIT-1:0];
      reg  [STAGE_BIT-1:0] addr_d1, wr_addr_d2;
      reg                  b_sel_d1, nj_sel_d1;
      reg  [LOG2_N-1:0]    cnt_d1;
      reg                  tok_d1, first_d1;
      reg  signed [WIDTH_INT-1:0] in_i_d1, in_q_d1;
      reg  signed [WIDTH_INT-1:0] rd_i_d1, rd_q_d1;
      reg                  wr_en_d2;
      reg  signed [WIDTH_INT-1:0] wr_i_d2, wr_q_d2;

      wire signed [WIDTH_INT:0] sum_i_w = $signed({rd_i_d1[WIDTH_INT-1], rd_i_d1}) + $signed({in_i_d1[WIDTH_INT-1], in_i_d1});
      wire signed [WIDTH_INT:0] sum_q_w = $signed({rd_q_d1[WIDTH_INT-1], rd_q_d1}) + $signed({in_q_d1[WIDTH_INT-1], in_q_d1});
      wire signed [WIDTH_INT:0] dif_i_w = $signed({rd_i_d1[WIDTH_INT-1], rd_i_d1}) - $signed({in_i_d1[WIDTH_INT-1], in_i_d1});
      wire signed [WIDTH_INT:0] dif_q_w = $signed({rd_q_d1[WIDTH_INT-1], rd_q_d1}) - $signed({in_q_d1[WIDTH_INT-1], in_q_d1});

      wire signed [WIDTH_INT-1:0] sum_i_r = rnd_div2(sum_i_w);
      wire signed [WIDTH_INT-1:0] sum_q_r = rnd_div2(sum_q_w);
      wire signed [WIDTH_INT-1:0] dif_i_r = rnd_div2(dif_i_w);
      wire signed [WIDTH_INT-1:0] dif_q_r = rnd_div2(dif_q_w);

      wire [2*WIDTH_INT-1:0] ram_rd_word = delay_ram[rd_addr];

      always @(posedge clk) begin
        if (step_en && wr_en_d2) begin
          delay_ram[wr_addr_d2] <= {wr_i_d2, wr_q_d2};
        end
      end

      always @(posedge clk) begin
        if (rst) begin
          tok_sr     <= {D{1'b0}};
          first_sr   <= {D{1'b0}};
          addr_d1    <= {STAGE_BIT{1'b0}};
          wr_addr_d2 <= {STAGE_BIT{1'b0}};
          b_sel_d1   <= 1'b0;
          nj_sel_d1  <= 1'b0;
          cnt_d1     <= {LOG2_N{1'b0}};
          tok_d1     <= 1'b0;
          first_d1   <= 1'b0;
          in_i_d1    <= {WIDTH_INT{1'b0}};
          in_q_d1    <= {WIDTH_INT{1'b0}};
          rd_i_d1    <= {WIDTH_INT{1'b0}};
          rd_q_d1    <= {WIDTH_INT{1'b0}};
          wr_en_d2   <= 1'b0;
          wr_i_d2    <= {WIDTH_INT{1'b0}};
          wr_q_d2    <= {WIDTH_INT{1'b0}};
          out_cnt    <= {LOG2_N{1'b0}};
          out_tok    <= 1'b0;
          out_first  <= 1'b0;
          out_i      <= {WIDTH_INT{1'b0}};
          out_q      <= {WIDTH_INT{1'b0}};
        end else if (step_en) begin
          // Stage 1: RAM read + input capture
          tok_sr    <= {tok_sr[D-2:0], in_tok};
          first_sr  <= {first_sr[D-2:0], in_first};
          tok_d1    <= tok_sr[D-1];
          first_d1  <= first_sr[D-1];
          cnt_d1    <= in_cnt;
          addr_d1   <= rd_addr;
          b_sel_d1  <= in_cnt[STAGE_BIT];
          nj_sel_d1 <= (IS_BF2I != 0) && !in_cnt[STAGE_BIT] && in_cnt[STAGE_BIT - 1];
          in_i_d1   <= in_i;
          in_q_d1   <= in_q;
          rd_i_d1   <= ram_rd_word[2*WIDTH_INT-1:WIDTH_INT];
          rd_q_d1   <= ram_rd_word[WIDTH_INT-1:0];

          // Stage 2: Butterfly output + writeback register
          out_cnt    <= cnt_d1;
          out_tok    <= tok_d1;
          out_first  <= first_d1;
          wr_en_d2   <= 1'b1;
          wr_addr_d2 <= addr_d1;
          if (b_sel_d1) begin
            out_i   <= sum_i_r;
            out_q   <= sum_q_r;
            wr_i_d2 <= dif_i_r;
            wr_q_d2 <= dif_q_r;
          end else begin
            wr_i_d2 <= in_i_d1;
            wr_q_d2 <= in_q_d1;
            if (nj_sel_d1) begin
              out_i <= rd_q_d1;
              out_q <= -rd_i_d1;
            end else begin
              out_i <= rd_i_d1;
              out_q <= rd_q_d1;
            end
          end
        end
      end
    end
  endgenerate

endmodule


// ---------------------------------------------------------------------------
// 4-stage Pipelined DSP48E1 Complex Twiddle Multiplier (Q1.14 quarter-wave ROM)
// Supports LOG2_N <= 8 (up to 256-pt FFT) with zero $cos/$sin synthesis calls.
// ---------------------------------------------------------------------------
module ofdm_fft_tw_mul #(
  parameter integer LOG2_N    = 6,
  parameter integer WIDTH_INT = 19
) (
  input  wire                         clk,
  input  wire                         rst,
  input  wire                         step_en,
  input  wire        [LOG2_N-1:0]     in_cnt,
  input  wire                         in_tok,
  input  wire                         in_first,
  input  wire        [LOG2_N-1:0]     tw_idx,
  input  wire signed [WIDTH_INT-1:0]  in_i,
  input  wire signed [WIDTH_INT-1:0]  in_q,
  output reg         [LOG2_N-1:0]     out_cnt,
  output reg                          out_tok,
  output reg                          out_first,
  output reg  signed [WIDTH_INT-1:0]  out_i,
  output reg  signed [WIDTH_INT-1:0]  out_q
);

  // Quarter-wave cosine table: round(16384 * cos(2*pi*p/256)) for p = 0..64
  function signed [15:0] cos_q14;
    input [6:0] p;
    begin
      case (p)
        7'd0:  cos_q14 = 16'sd16384;
        7'd1:  cos_q14 = 16'sd16379;
        7'd2:  cos_q14 = 16'sd16364;
        7'd3:  cos_q14 = 16'sd16340;
        7'd4:  cos_q14 = 16'sd16305;
        7'd5:  cos_q14 = 16'sd16261;
        7'd6:  cos_q14 = 16'sd16207;
        7'd7:  cos_q14 = 16'sd16143;
        7'd8:  cos_q14 = 16'sd16069;
        7'd9:  cos_q14 = 16'sd15986;
        7'd10: cos_q14 = 16'sd15893;
        7'd11: cos_q14 = 16'sd15791;
        7'd12: cos_q14 = 16'sd15679;
        7'd13: cos_q14 = 16'sd15557;
        7'd14: cos_q14 = 16'sd15426;
        7'd15: cos_q14 = 16'sd15286;
        7'd16: cos_q14 = 16'sd15137;
        7'd17: cos_q14 = 16'sd14978;
        7'd18: cos_q14 = 16'sd14811;
        7'd19: cos_q14 = 16'sd14635;
        7'd20: cos_q14 = 16'sd14449;
        7'd21: cos_q14 = 16'sd14256;
        7'd22: cos_q14 = 16'sd14053;
        7'd23: cos_q14 = 16'sd13842;
        7'd24: cos_q14 = 16'sd13623;
        7'd25: cos_q14 = 16'sd13395;
        7'd26: cos_q14 = 16'sd13160;
        7'd27: cos_q14 = 16'sd12916;
        7'd28: cos_q14 = 16'sd12665;
        7'd29: cos_q14 = 16'sd12406;
        7'd30: cos_q14 = 16'sd12140;
        7'd31: cos_q14 = 16'sd11866;
        7'd32: cos_q14 = 16'sd11585;
        7'd33: cos_q14 = 16'sd11297;
        7'd34: cos_q14 = 16'sd11003;
        7'd35: cos_q14 = 16'sd10702;
        7'd36: cos_q14 = 16'sd10394;
        7'd37: cos_q14 = 16'sd10080;
        7'd38: cos_q14 = 16'sd9760;
        7'd39: cos_q14 = 16'sd9434;
        7'd40: cos_q14 = 16'sd9102;
        7'd41: cos_q14 = 16'sd8765;
        7'd42: cos_q14 = 16'sd8423;
        7'd43: cos_q14 = 16'sd8076;
        7'd44: cos_q14 = 16'sd7723;
        7'd45: cos_q14 = 16'sd7366;
        7'd46: cos_q14 = 16'sd7005;
        7'd47: cos_q14 = 16'sd6639;
        7'd48: cos_q14 = 16'sd6270;
        7'd49: cos_q14 = 16'sd5897;
        7'd50: cos_q14 = 16'sd5520;
        7'd51: cos_q14 = 16'sd5139;
        7'd52: cos_q14 = 16'sd4756;
        7'd53: cos_q14 = 16'sd4370;
        7'd54: cos_q14 = 16'sd3981;
        7'd55: cos_q14 = 16'sd3590;
        7'd56: cos_q14 = 16'sd3196;
        7'd57: cos_q14 = 16'sd2801;
        7'd58: cos_q14 = 16'sd2404;
        7'd59: cos_q14 = 16'sd2006;
        7'd60: cos_q14 = 16'sd1606;
        7'd61: cos_q14 = 16'sd1205;
        7'd62: cos_q14 = 16'sd804;
        7'd63: cos_q14 = 16'sd402;
        7'd64: cos_q14 = 16'sd0;
        default: cos_q14 = 16'sd0;
      endcase
    end
  endfunction

  localparam integer PROD_W = WIDTH_INT + 16; // 35 bits

  // Stage 0: register tw_idx and data after external r*m multiply (< 1.2 ns)
  reg        [LOG2_N-1:0]    tw_idx_s0;
  reg signed [WIDTH_INT-1:0] x_re_s0, x_im_s0;
  reg        [LOG2_N-1:0]    cnt_s0;
  reg                        tok_s0, first_s0;

  wire [7:0] idx256_s0 = {{(8-LOG2_N){1'b0}}, tw_idx_s0} << (8 - LOG2_N);
  wire [1:0] quad_s0   = idx256_s0[7:6];
  wire [6:0] pos_s0    = {1'b0, idx256_s0[5:0]};
  wire [6:0] comp_s0   = 7'd64 - pos_s0;

  // Stage 1: quarter-wave ROM lookup registers
  reg        [1:0]           quad_s1;
  reg signed [15:0]          c_pos_s1, c_comp_s1;
  reg signed [WIDTH_INT-1:0] x_re_s1, x_im_s1;
  reg        [LOG2_N-1:0]    cnt_s1;
  reg                        tok_s1, first_s1;

  // Stage 2: quadrant sign/negate registers
  reg signed [WIDTH_INT-1:0] x_re_s2, x_im_s2;
  reg signed [15:0]          w_re_s2, w_im_s2;
  reg        [LOG2_N-1:0]    cnt_s2;
  reg                        tok_s2, first_s2;

  // Stage 2b: fanout=1 dedicated input registers for DSP48E1 AREG/BREG packing
  (* equivalent_register_removal = "no" *) reg signed [WIDTH_INT-1:0] x_re_rr_s2b, x_im_ii_s2b, x_re_ri_s2b, x_im_ir_s2b;
  (* equivalent_register_removal = "no" *) reg signed [15:0]          w_re_rr_s2b, w_im_ii_s2b, w_im_ri_s2b, w_re_ir_s2b;
  reg        [LOG2_N-1:0]    cnt_s2b;
  reg                        tok_s2b, first_s2b;

  // Stage 3: DSP48E1 MREG product registers (reset-free for DSP packing)
  (* use_dsp = "yes" *) reg signed [PROD_W-1:0] m_rr_s3, m_ii_s3, m_ri_s3, m_ir_s3;
  reg        [LOG2_N-1:0] cnt_s3;
  reg                     tok_s3, first_s3;

  // Stage 3b: DSP48E1 PREG output registers
  (* use_dsp = "yes" *) reg signed [PROD_W-1:0] p_rr_s3b, p_ii_s3b, p_ri_s3b, p_ir_s3b;
  reg        [LOG2_N-1:0] cnt_s3b;
  reg                     tok_s3b, first_s3b;

  // Stage 4: pure 2-operand 35-bit add/sub
  reg signed [PROD_W-1:0]    diff_re_s4, sum_im_s4;
  reg        [LOG2_N-1:0]    cnt_s4;
  reg                        tok_s4, first_s4;

  wire signed [PROD_W-1:0] p_rr_w = x_re_rr_s2b * w_re_rr_s2b;
  wire signed [PROD_W-1:0] p_ii_w = x_im_ii_s2b * w_im_ii_s2b;
  wire signed [PROD_W-1:0] p_ri_w = x_re_ri_s2b * w_im_ri_s2b;
  wire signed [PROD_W-1:0] p_ir_w = x_im_ir_s2b * w_re_ir_s2b;

  // Stage 5: 22-bit Q1.14 rounding (+1 at bit 13)
  wire signed [WIDTH_INT:0] rnd_re_w = diff_re_s4[WIDTH_INT+14:13] + {{WIDTH_INT{1'b0}}, 1'b1};
  wire signed [WIDTH_INT:0] rnd_im_w = sum_im_s4[WIDTH_INT+14:13]  + {{WIDTH_INT{1'b0}}, 1'b1};

  // Reset-free DSP datapath registers
  always @(posedge clk) begin
    if (step_en) begin
      tw_idx_s0 <= tw_idx;
      x_re_s0   <= in_i;
      x_im_s0   <= in_q;

      quad_s1   <= quad_s0;
      c_pos_s1  <= cos_q14(pos_s0);
      c_comp_s1 <= cos_q14(comp_s0);
      x_re_s1   <= x_re_s0;
      x_im_s1   <= x_im_s0;

      x_re_s2   <= x_re_s1;
      x_im_s2   <= x_im_s1;
      case (quad_s1)
        2'd0: begin w_re_s2 <=  c_pos_s1;  w_im_s2 <= -c_comp_s1; end
        2'd1: begin w_re_s2 <= -c_comp_s1; w_im_s2 <= -c_pos_s1;  end
        2'd2: begin w_re_s2 <= -c_pos_s1;  w_im_s2 <=  c_comp_s1; end
        default: begin w_re_s2 <= c_comp_s1; w_im_s2 <= c_pos_s1; end
      endcase

      x_re_rr_s2b <= x_re_s2; w_re_rr_s2b <= w_re_s2;
      x_im_ii_s2b <= x_im_s2; w_im_ii_s2b <= w_im_s2;
      x_re_ri_s2b <= x_re_s2; w_im_ri_s2b <= w_im_s2;
      x_im_ir_s2b <= x_im_s2; w_re_ir_s2b <= w_re_s2;

      m_rr_s3 <= p_rr_w;
      m_ii_s3 <= p_ii_w;
      m_ri_s3 <= p_ri_w;
      m_ir_s3 <= p_ir_w;

      p_rr_s3b <= m_rr_s3;
      p_ii_s3b <= m_ii_s3;
      p_ri_s3b <= m_ri_s3;
      p_ir_s3b <= m_ir_s3;

      diff_re_s4 <= p_rr_s3b - p_ii_s3b;
      sum_im_s4  <= p_ri_s3b + p_ir_s3b;
    end
  end

  // Control + Stage 5 final shift register
  always @(posedge clk) begin
    if (rst) begin
      cnt_s0    <= {LOG2_N{1'b0}}; tok_s0    <= 1'b0; first_s0  <= 1'b0;
      cnt_s1    <= {LOG2_N{1'b0}}; tok_s1    <= 1'b0; first_s1  <= 1'b0;
      cnt_s2    <= {LOG2_N{1'b0}}; tok_s2    <= 1'b0; first_s2  <= 1'b0;
      cnt_s2b   <= {LOG2_N{1'b0}}; tok_s2b   <= 1'b0; first_s2b <= 1'b0;
      cnt_s3    <= {LOG2_N{1'b0}}; tok_s3    <= 1'b0; first_s3  <= 1'b0;
      cnt_s3b   <= {LOG2_N{1'b0}}; tok_s3b   <= 1'b0; first_s3b <= 1'b0;
      cnt_s4    <= {LOG2_N{1'b0}}; tok_s4    <= 1'b0; first_s4  <= 1'b0;
      out_cnt   <= {LOG2_N{1'b0}}; out_tok   <= 1'b0; out_first <= 1'b0;
      out_i     <= {WIDTH_INT{1'b0}};
      out_q     <= {WIDTH_INT{1'b0}};
    end else if (step_en) begin
      cnt_s0    <= in_cnt;  tok_s0    <= in_tok;  first_s0  <= in_first;
      cnt_s1    <= cnt_s0;  tok_s1    <= tok_s0;  first_s1  <= first_s0;
      cnt_s2    <= cnt_s1;  tok_s2    <= tok_s1;  first_s2  <= first_s1;
      cnt_s2b   <= cnt_s2;  tok_s2b   <= tok_s2;  first_s2b <= first_s2;
      cnt_s3    <= cnt_s2b; tok_s3    <= tok_s2b; first_s3  <= first_s2b;
      cnt_s3b   <= cnt_s3;  tok_s3b   <= tok_s3;  first_s3b <= first_s3;
      cnt_s4    <= cnt_s3b; tok_s4    <= tok_s3b; first_s4  <= first_s3b;
      out_cnt   <= cnt_s4;  out_tok   <= tok_s4;  out_first <= first_s4;
      out_i     <= rnd_re_w[WIDTH_INT:1];
      out_q     <= rnd_im_w[WIDTH_INT:1];
    end
  end

endmodule
