`timescale 1ns/1ps
// Pipelined 14-stage 20-bit BAM CORDIC vectoring and NCO-driven derotation.
// - Angle unit: 20-bit signed Binary Angle Measurement (2^20 = 2*pi).
// - Vectoring path latency: 16 clk cycles (vec_in_valid -> vec_out_valid).
// - Rotation path latency : 18 clk cycles (rot_in_valid -> rot_out_valid).
// - CFO convention: positive dphi gives positive vec_angle_bam20; pass -dphi
//   into nco_step_bam20 to derotate.
module ofdm_cordic20 #(
  parameter integer VEC_ITERATIVE = 0
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               vec_in_valid,
  input  wire signed [27:0] vec_x,
  input  wire signed [27:0] vec_y,
  output wire               vec_out_valid,
  output wire signed [19:0] vec_angle_bam20,
  input  wire               nco_load,
  input  wire signed [19:0] nco_step_bam20,
  input  wire               rot_bypass,
  input  wire               rot_in_valid,
  input  wire signed [11:0] rot_in_i,
  input  wire signed [11:0] rot_in_q,
  output wire               rot_out_valid,
  output wire signed [11:0] rot_out_i,
  output wire signed [11:0] rot_out_q
);

  localparam signed [15:0] K_GAIN_Q14 = 16'sd9949;  // round(16384 * prod(cos(atan(2^-k)), k=0..13))

  function signed [19:0] atan_bam20;
    input integer idx;
    begin
      case (idx)
        0:  atan_bam20 = 20'sd131072;
        1:  atan_bam20 = 20'sd77376;
        2:  atan_bam20 = 20'sd40884;
        3:  atan_bam20 = 20'sd20753;
        4:  atan_bam20 = 20'sd10417;
        5:  atan_bam20 = 20'sd5213;
        6:  atan_bam20 = 20'sd2607;
        7:  atan_bam20 = 20'sd1304;
        8:  atan_bam20 = 20'sd652;
        9:  atan_bam20 = 20'sd326;
        10: atan_bam20 = 20'sd163;
        11: atan_bam20 = 20'sd81;
        12: atan_bam20 = 20'sd41;
        13: atan_bam20 = 20'sd20;
        default: atan_bam20 = 20'sd0;
      endcase
    end
  endfunction

  function signed [11:0] sat12;
    input signed [15:0] val;
    begin
      if (!val[15] && (val[14:11] != 4'b0000)) begin
        sat12 = 12'sd2047;
      end else if (val[15] && (val[14:11] != 4'b1111)) begin
        sat12 = -12'sd2048;
      end else begin
        sat12 = val[11:0];
      end
    end
  endfunction

  // -------------------------------------------------------------------------
  // 1. Vectoring CORDIC (Input reg + Stage 0 quadrant map + Stages 1..14)
  // -------------------------------------------------------------------------
  reg               vec_in_v_r;
  reg signed [27:0] vec_in_x_r, vec_in_y_r;

  wire signed [33:0] vx_scaled   = {{2{vec_in_x_r[27]}}, vec_in_x_r, 4'b0000};
  wire signed [33:0] vy_scaled   = {{2{vec_in_y_r[27]}}, vec_in_y_r, 4'b0000};
  wire               vec_is_zero = (vec_in_x_r == 28'sd0) && (vec_in_y_r == 28'sd0);

  generate
    if (VEC_ITERATIVE != 0) begin : gen_vec_iter
      reg               it_active_r;
      reg               it_phase_r;
      reg        [3:0]  it_step_r;
      reg               it_zero_r;
      reg               it_out_v_r;
      reg signed [33:0] it_x_r, it_y_r;
      reg signed [19:0] it_a_r;
      reg signed [19:0] it_out_a_r;
      reg signed [33:0] it_sx_r, it_sy_r;
      reg signed [19:0] it_da_r;
      (* MAX_FANOUT = 16 *) reg it_neg_r;

      wire signed [33:0] it_nx_w = it_neg_r ? (it_x_r - it_sy_r) : (it_x_r + it_sy_r);
      wire signed [33:0] it_ny_w = it_neg_r ? (it_y_r + it_sx_r) : (it_y_r - it_sx_r);
      wire signed [19:0] it_na_w = it_neg_r ? (it_a_r - it_da_r) : (it_a_r + it_da_r);

      // Reset-free 2-subcycle datapath pipeline eliminates barrel-shift+add critical path at 250 MHz
      always @(posedge clk) begin
        if (vec_in_valid) begin
          vec_in_x_r <= vec_x;
          vec_in_y_r <= vec_y;
        end

        it_sx_r  <= it_x_r >>> it_step_r;
        it_sy_r  <= it_y_r >>> it_step_r;
        it_da_r  <= atan_bam20(it_step_r);
        it_neg_r <= it_y_r[33];

        if (vec_in_v_r) begin
          if (!vec_in_x_r[27]) begin
            it_x_r <= vx_scaled;
            it_y_r <= vy_scaled;
            it_a_r <= 20'sd0;
          end else if (!vec_in_y_r[27]) begin
            it_x_r <= vy_scaled;
            it_y_r <= -vx_scaled;
            it_a_r <= 20'sd262144;   // +pi/2
          end else begin
            it_x_r <= -vy_scaled;
            it_y_r <= vx_scaled;
            it_a_r <= -20'sd262144;  // -pi/2
          end
        end else if (it_active_r && it_phase_r) begin
          if (it_step_r == 4'd13) begin
            it_out_a_r <= it_zero_r ? 20'sd0 : it_na_w;
          end else begin
            it_x_r <= it_nx_w;
            it_y_r <= it_ny_w;
            it_a_r <= it_na_w;
          end
        end
      end

      always @(posedge clk) begin
        if (rst) begin
          vec_in_v_r  <= 1'b0;
          it_active_r <= 1'b0;
          it_phase_r  <= 1'b0;
          it_step_r   <= 4'd0;
          it_zero_r   <= 1'b0;
          it_out_v_r  <= 1'b0;
        end else begin
          vec_in_v_r <= vec_in_valid;
          it_out_v_r <= 1'b0;
          if (vec_in_v_r) begin
            it_zero_r   <= vec_is_zero;
            it_step_r   <= 4'd0;
            it_phase_r  <= 1'b0;
            it_active_r <= 1'b1;
          end else if (it_active_r) begin
            if (!it_phase_r) begin
              it_phase_r <= 1'b1;
            end else if (it_step_r == 4'd13) begin
              it_out_v_r  <= 1'b1;
              it_active_r <= 1'b0;
              it_phase_r  <= 1'b0;
              it_step_r   <= 4'd0;
            end else begin
              it_step_r  <= it_step_r + 4'd1;
              it_phase_r <= 1'b0;
            end
          end
        end
      end

      assign vec_out_valid   = it_out_v_r;
      assign vec_angle_bam20 = it_out_a_r;
    end else begin : gen_vec_pipe
      reg               vec_v_s    [0:14];
      reg               vec_zero_s [0:14];
      reg signed [33:0] vec_x_s    [0:14];
      reg signed [33:0] vec_y_s    [0:14];
      reg signed [19:0] vec_a_s    [0:14];

      integer vi;
      // Reset-free datapath FFs eliminate /R pin routing and speed up 250 MHz closure
      always @(posedge clk) begin
        if (vec_in_valid) begin
          vec_in_x_r <= vec_x;
          vec_in_y_r <= vec_y;
        end

        if (vec_in_v_r) begin
          if (!vec_in_x_r[27]) begin
            vec_x_s[0] <= vx_scaled;
            vec_y_s[0] <= vy_scaled;
            vec_a_s[0] <= 20'sd0;
          end else if (!vec_in_y_r[27]) begin
            vec_x_s[0] <= vy_scaled;
            vec_y_s[0] <= -vx_scaled;
            vec_a_s[0] <= 20'sd262144;   // +pi/2
          end else begin
            vec_x_s[0] <= -vy_scaled;
            vec_y_s[0] <= vx_scaled;
            vec_a_s[0] <= -20'sd262144;  // -pi/2
          end
        end

        for (vi = 0; vi < 14; vi = vi + 1) begin
          if (vec_v_s[vi]) begin
            if (vec_y_s[vi][33]) begin
              vec_x_s[vi + 1] <= vec_x_s[vi] - (vec_y_s[vi] >>> vi);
              vec_y_s[vi + 1] <= vec_y_s[vi] + (vec_x_s[vi] >>> vi);
              vec_a_s[vi + 1] <= vec_a_s[vi] - atan_bam20(vi);
            end else begin
              vec_x_s[vi + 1] <= vec_x_s[vi] + (vec_y_s[vi] >>> vi);
              vec_y_s[vi + 1] <= vec_y_s[vi] - (vec_x_s[vi] >>> vi);
              vec_a_s[vi + 1] <= vec_a_s[vi] + atan_bam20(vi);
            end
          end
        end
      end

      always @(posedge clk) begin
        if (rst) begin
          vec_in_v_r <= 1'b0;
          for (vi = 0; vi <= 14; vi = vi + 1) begin
            vec_v_s[vi]    <= 1'b0;
            vec_zero_s[vi] <= 1'b0;
          end
        end else begin
          vec_in_v_r    <= vec_in_valid;
          vec_v_s[0]    <= vec_in_v_r;
          vec_zero_s[0] <= vec_is_zero;
          for (vi = 0; vi < 14; vi = vi + 1) begin
            vec_v_s[vi + 1]    <= vec_v_s[vi];
            vec_zero_s[vi + 1] <= vec_zero_s[vi];
          end
        end
      end

      assign vec_out_valid   = vec_v_s[14];
      assign vec_angle_bam20 = vec_zero_s[14] ? 20'sd0 : vec_a_s[14];
    end
  endgenerate

  // -------------------------------------------------------------------------
  // 2. NCO + Rotation CORDIC (Stage 0..14 + Stage 15 DSP MREG + Stage 16 PREG + Stage 17 out)
  // -------------------------------------------------------------------------
  reg signed [19:0] nco_phase;
  reg               rot_v_s    [0:16];
  reg               rot_byp_s  [0:16];
  reg signed [11:0] rot_bi_s   [0:16];
  reg signed [11:0] rot_bq_s   [0:16];

  reg signed [19:0] rot_x_s    [0:14];
  reg signed [19:0] rot_y_s    [0:14];
  reg signed [19:0] rot_a_s    [0:14];

  // Free-running DSP48E1 MREG + PREG pipeline stages for 250 MHz closure
  (* use_dsp = "yes" *) reg signed [35:0] rot_prod_m_i_s15;
  (* use_dsp = "yes" *) reg signed [35:0] rot_prod_m_q_s15;
  (* use_dsp = "yes" *) reg signed [35:0] rot_prod_p_i_s16;
  (* use_dsp = "yes" *) reg signed [35:0] rot_prod_p_q_s16;

  // Stage 17 registered outputs
  reg               rot_out_v_r;
  reg signed [11:0] rot_out_i_r;
  reg signed [11:0] rot_out_q_r;

  wire signed [19:0] phase_use     = nco_load ? 20'sd0 : nco_phase;
  wire               phase_gt_pi2  = (phase_use[19:18] == 2'b01) && (|phase_use[17:0]);
  wire               phase_lt_npi2 = (phase_use[19:18] == 2'b10);
  wire signed [19:0] rx_scaled     = {{2{rot_in_i[11]}}, rot_in_i, 6'b000000};
  wire signed [19:0] ry_scaled     = {{2{rot_in_q[11]}}, rot_in_q, 6'b000000};

  integer ri;
  // Reset-free DSP48/CORDIC datapath registers for clean slice & DSP packing
  always @(posedge clk) begin
    if (rot_in_valid) begin
      rot_bi_s[0] <= rot_in_i;
      rot_bq_s[0] <= rot_in_q;
      if (phase_gt_pi2) begin
        rot_x_s[0] <= -ry_scaled;
        rot_y_s[0] <= rx_scaled;
        rot_a_s[0] <= phase_use - 20'sd262144;
      end else if (phase_lt_npi2) begin
        rot_x_s[0] <= ry_scaled;
        rot_y_s[0] <= -rx_scaled;
        rot_a_s[0] <= phase_use + 20'sd262144;
      end else begin
        rot_x_s[0] <= rx_scaled;
        rot_y_s[0] <= ry_scaled;
        rot_a_s[0] <= phase_use;
      end
    end

    for (ri = 0; ri < 14; ri = ri + 1) begin
      if (rot_v_s[ri]) begin
        rot_bi_s[ri + 1] <= rot_bi_s[ri];
        rot_bq_s[ri + 1] <= rot_bq_s[ri];
        if (!rot_a_s[ri][19]) begin
          rot_x_s[ri + 1] <= rot_x_s[ri] - (rot_y_s[ri] >>> ri);
          rot_y_s[ri + 1] <= rot_y_s[ri] + (rot_x_s[ri] >>> ri);
          rot_a_s[ri + 1] <= rot_a_s[ri] - atan_bam20(ri);
        end else begin
          rot_x_s[ri + 1] <= rot_x_s[ri] + (rot_y_s[ri] >>> ri);
          rot_y_s[ri + 1] <= rot_y_s[ri] - (rot_x_s[ri] >>> ri);
          rot_a_s[ri + 1] <= rot_a_s[ri] + atan_bam20(ri);
        end
      end
    end

    // Free-running bypass data & DSP48E1 MREG -> PREG pipeline (no CE)
    rot_bi_s[15]     <= rot_bi_s[14];
    rot_bq_s[15]     <= rot_bq_s[14];
    rot_bi_s[16]     <= rot_bi_s[15];
    rot_bq_s[16]     <= rot_bq_s[15];

    rot_prod_m_i_s15 <= rot_x_s[14] * K_GAIN_Q14;
    rot_prod_m_q_s15 <= rot_y_s[14] * K_GAIN_Q14;
    rot_prod_p_i_s16 <= rot_prod_m_i_s15 + 36'sd524288;
    rot_prod_p_q_s16 <= rot_prod_m_q_s15 + 36'sd524288;
  end

  always @(posedge clk) begin
    if (rst) begin
      nco_phase   <= 20'sd0;
      rot_out_v_r <= 1'b0;
      rot_out_i_r <= 12'sd0;
      rot_out_q_r <= 12'sd0;
      for (ri = 0; ri <= 16; ri = ri + 1) begin
        rot_v_s[ri]   <= 1'b0;
        rot_byp_s[ri] <= 1'b0;
      end
    end else begin
      if (rot_in_valid) begin
        nco_phase <= phase_use + nco_step_bam20;
      end else if (nco_load) begin
        nco_phase <= 20'sd0;
      end

      rot_v_s[0]   <= rot_in_valid;
      rot_byp_s[0] <= rot_bypass;
      for (ri = 0; ri < 16; ri = ri + 1) begin
        rot_v_s[ri + 1]   <= rot_v_s[ri];
        rot_byp_s[ri + 1] <= rot_byp_s[ri];
      end

      rot_out_v_r <= rot_v_s[16];
      if (rot_v_s[16]) begin
        rot_out_i_r <= rot_byp_s[16] ? rot_bi_s[16] : sat12(rot_prod_p_i_s16[35:20]);
        rot_out_q_r <= rot_byp_s[16] ? rot_bq_s[16] : sat12(rot_prod_p_q_s16[35:20]);
      end
    end
  end

  assign rot_out_valid = rot_out_v_r;
  assign rot_out_i     = rot_out_i_r;
  assign rot_out_q     = rot_out_q_r;

endmodule
