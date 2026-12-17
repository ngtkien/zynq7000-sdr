`timescale 1ns/1ps
// Zero-span power-trace engine for the sa_fft profile.
//
// Accumulates |I|^2+|Q|^2 of the decimated DDC stream over 2^deem samples,
// converts the mean power to 0.01 dBFS and writes 4096 time samples into
// the spectrum bank (same scale as the spectrum bins: full-scale complex
// amplitude 32768 = 0 dBFS). The trace spans 4096 * 2^deem decimated
// samples (e.g. 273 ms at 960 kSPS with deem=6).
module sa_zerospan #(
  parameter integer N_SAMP = 4096,
  parameter integer LOG2_N = 12
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               enable,
  input  wire               sample_valid,
  input  wire signed [15:0] sample_i,
  input  wire signed [15:0] sample_q,
  input  wire [5:0]         deem,
  input  wire               trig_en,
  input  wire               trig_edge,     // 0 rising, 1 falling
  input  wire signed [15:0] trig_level,    // 0.01 dBFS
  output reg                we,
  output reg  [LOG2_N-1:0]  bin_out,
  output reg  signed [15:0] db_out,
  output reg                commit,
  output reg  signed [15:0] peak_level,
  output reg  [LOG2_N-1:0]  peak_bin,
  output reg  [LOG2_N-1:0]  trig_bin_out,
  output reg                trig_valid_out
);

  function [5:0] log2_floor;
    input [32:0] v;
    integer j;
    begin
      log2_floor = 6'd0;
      for (j = 0; j < 33; j = j + 1)
        if (v >= (33'd1 << j)) log2_floor = j[5:0];
    end
  endfunction

  function [15:0] oct_db01;
    input [5:0] L;
    begin
      case (L)
        6'd0: oct_db01 = 16'd0;
        6'd1: oct_db01 = 16'd301;
        6'd2: oct_db01 = 16'd602;
        6'd3: oct_db01 = 16'd903;
        6'd4: oct_db01 = 16'd1204;
        6'd5: oct_db01 = 16'd1505;
        6'd6: oct_db01 = 16'd1806;
        6'd7: oct_db01 = 16'd2107;
        6'd8: oct_db01 = 16'd2408;
        6'd9: oct_db01 = 16'd2709;
        6'd10: oct_db01 = 16'd3010;
        6'd11: oct_db01 = 16'd3311;
        6'd12: oct_db01 = 16'd3612;
        6'd13: oct_db01 = 16'd3913;
        6'd14: oct_db01 = 16'd4214;
        6'd15: oct_db01 = 16'd4515;
        6'd16: oct_db01 = 16'd4816;
        6'd17: oct_db01 = 16'd5118;
        6'd18: oct_db01 = 16'd5419;
        6'd19: oct_db01 = 16'd5720;
        6'd20: oct_db01 = 16'd6021;
        6'd21: oct_db01 = 16'd6322;
        6'd22: oct_db01 = 16'd6623;
        6'd23: oct_db01 = 16'd6924;
        6'd24: oct_db01 = 16'd7225;
        6'd25: oct_db01 = 16'd7526;
        6'd26: oct_db01 = 16'd7827;
        6'd27: oct_db01 = 16'd8128;
        6'd28: oct_db01 = 16'd8429;
        6'd29: oct_db01 = 16'd8730;
        6'd30: oct_db01 = 16'd9031;
        6'd31: oct_db01 = 16'd9332;
        default: oct_db01 = 16'd0;
      endcase
    end
  endfunction

  function [15:0] logm_db01;
    input [7:0] m;
    begin
      case (m)
        8'd0: logm_db01 = 16'd2408;
        8'd1: logm_db01 = 16'd2410;
        8'd2: logm_db01 = 16'd2412;
        8'd3: logm_db01 = 16'd2413;
        8'd4: logm_db01 = 16'd2415;
        8'd5: logm_db01 = 16'd2417;
        8'd6: logm_db01 = 16'd2418;
        8'd7: logm_db01 = 16'd2420;
        8'd8: logm_db01 = 16'd2422;
        8'd9: logm_db01 = 16'd2423;
        8'd10: logm_db01 = 16'd2425;
        8'd11: logm_db01 = 16'd2427;
        8'd12: logm_db01 = 16'd2428;
        8'd13: logm_db01 = 16'd2430;
        8'd14: logm_db01 = 16'd2431;
        8'd15: logm_db01 = 16'd2433;
        8'd16: logm_db01 = 16'd2435;
        8'd17: logm_db01 = 16'd2436;
        8'd18: logm_db01 = 16'd2438;
        8'd19: logm_db01 = 16'd2439;
        8'd20: logm_db01 = 16'd2441;
        8'd21: logm_db01 = 16'd2442;
        8'd22: logm_db01 = 16'd2444;
        8'd23: logm_db01 = 16'd2446;
        8'd24: logm_db01 = 16'd2447;
        8'd25: logm_db01 = 16'd2449;
        8'd26: logm_db01 = 16'd2450;
        8'd27: logm_db01 = 16'd2452;
        8'd28: logm_db01 = 16'd2453;
        8'd29: logm_db01 = 16'd2455;
        8'd30: logm_db01 = 16'd2456;
        8'd31: logm_db01 = 16'd2458;
        8'd32: logm_db01 = 16'd2459;
        8'd33: logm_db01 = 16'd2461;
        8'd34: logm_db01 = 16'd2462;
        8'd35: logm_db01 = 16'd2464;
        8'd36: logm_db01 = 16'd2465;
        8'd37: logm_db01 = 16'd2467;
        8'd38: logm_db01 = 16'd2468;
        8'd39: logm_db01 = 16'd2470;
        8'd40: logm_db01 = 16'd2471;
        8'd41: logm_db01 = 16'd2473;
        8'd42: logm_db01 = 16'd2474;
        8'd43: logm_db01 = 16'd2476;
        8'd44: logm_db01 = 16'd2477;
        8'd45: logm_db01 = 16'd2479;
        8'd46: logm_db01 = 16'd2480;
        8'd47: logm_db01 = 16'd2481;
        8'd48: logm_db01 = 16'd2483;
        8'd49: logm_db01 = 16'd2484;
        8'd50: logm_db01 = 16'd2486;
        8'd51: logm_db01 = 16'd2487;
        8'd52: logm_db01 = 16'd2489;
        8'd53: logm_db01 = 16'd2490;
        8'd54: logm_db01 = 16'd2491;
        8'd55: logm_db01 = 16'd2493;
        8'd56: logm_db01 = 16'd2494;
        8'd57: logm_db01 = 16'd2496;
        8'd58: logm_db01 = 16'd2497;
        8'd59: logm_db01 = 16'd2498;
        8'd60: logm_db01 = 16'd2500;
        8'd61: logm_db01 = 16'd2501;
        8'd62: logm_db01 = 16'd2502;
        8'd63: logm_db01 = 16'd2504;
        8'd64: logm_db01 = 16'd2505;
        8'd65: logm_db01 = 16'd2507;
        8'd66: logm_db01 = 16'd2508;
        8'd67: logm_db01 = 16'd2509;
        8'd68: logm_db01 = 16'd2511;
        8'd69: logm_db01 = 16'd2512;
        8'd70: logm_db01 = 16'd2513;
        8'd71: logm_db01 = 16'd2515;
        8'd72: logm_db01 = 16'd2516;
        8'd73: logm_db01 = 16'd2517;
        8'd74: logm_db01 = 16'd2519;
        8'd75: logm_db01 = 16'd2520;
        8'd76: logm_db01 = 16'd2521;
        8'd77: logm_db01 = 16'd2522;
        8'd78: logm_db01 = 16'd2524;
        8'd79: logm_db01 = 16'd2525;
        8'd80: logm_db01 = 16'd2526;
        8'd81: logm_db01 = 16'd2528;
        8'd82: logm_db01 = 16'd2529;
        8'd83: logm_db01 = 16'd2530;
        8'd84: logm_db01 = 16'd2531;
        8'd85: logm_db01 = 16'd2533;
        8'd86: logm_db01 = 16'd2534;
        8'd87: logm_db01 = 16'd2535;
        8'd88: logm_db01 = 16'd2537;
        8'd89: logm_db01 = 16'd2538;
        8'd90: logm_db01 = 16'd2539;
        8'd91: logm_db01 = 16'd2540;
        8'd92: logm_db01 = 16'd2542;
        8'd93: logm_db01 = 16'd2543;
        8'd94: logm_db01 = 16'd2544;
        8'd95: logm_db01 = 16'd2545;
        8'd96: logm_db01 = 16'd2547;
        8'd97: logm_db01 = 16'd2548;
        8'd98: logm_db01 = 16'd2549;
        8'd99: logm_db01 = 16'd2550;
        8'd100: logm_db01 = 16'd2551;
        8'd101: logm_db01 = 16'd2553;
        8'd102: logm_db01 = 16'd2554;
        8'd103: logm_db01 = 16'd2555;
        8'd104: logm_db01 = 16'd2556;
        8'd105: logm_db01 = 16'd2558;
        8'd106: logm_db01 = 16'd2559;
        8'd107: logm_db01 = 16'd2560;
        8'd108: logm_db01 = 16'd2561;
        8'd109: logm_db01 = 16'd2562;
        8'd110: logm_db01 = 16'd2563;
        8'd111: logm_db01 = 16'd2565;
        8'd112: logm_db01 = 16'd2566;
        8'd113: logm_db01 = 16'd2567;
        8'd114: logm_db01 = 16'd2568;
        8'd115: logm_db01 = 16'd2569;
        8'd116: logm_db01 = 16'd2571;
        8'd117: logm_db01 = 16'd2572;
        8'd118: logm_db01 = 16'd2573;
        8'd119: logm_db01 = 16'd2574;
        8'd120: logm_db01 = 16'd2575;
        8'd121: logm_db01 = 16'd2576;
        8'd122: logm_db01 = 16'd2577;
        8'd123: logm_db01 = 16'd2579;
        8'd124: logm_db01 = 16'd2580;
        8'd125: logm_db01 = 16'd2581;
        8'd126: logm_db01 = 16'd2582;
        8'd127: logm_db01 = 16'd2583;
        8'd128: logm_db01 = 16'd2584;
        8'd129: logm_db01 = 16'd2585;
        8'd130: logm_db01 = 16'd2587;
        8'd131: logm_db01 = 16'd2588;
        8'd132: logm_db01 = 16'd2589;
        8'd133: logm_db01 = 16'd2590;
        8'd134: logm_db01 = 16'd2591;
        8'd135: logm_db01 = 16'd2592;
        8'd136: logm_db01 = 16'd2593;
        8'd137: logm_db01 = 16'd2594;
        8'd138: logm_db01 = 16'd2595;
        8'd139: logm_db01 = 16'd2597;
        8'd140: logm_db01 = 16'd2598;
        8'd141: logm_db01 = 16'd2599;
        8'd142: logm_db01 = 16'd2600;
        8'd143: logm_db01 = 16'd2601;
        8'd144: logm_db01 = 16'd2602;
        8'd145: logm_db01 = 16'd2603;
        8'd146: logm_db01 = 16'd2604;
        8'd147: logm_db01 = 16'd2605;
        8'd148: logm_db01 = 16'd2606;
        8'd149: logm_db01 = 16'd2607;
        8'd150: logm_db01 = 16'd2609;
        8'd151: logm_db01 = 16'd2610;
        8'd152: logm_db01 = 16'd2611;
        8'd153: logm_db01 = 16'd2612;
        8'd154: logm_db01 = 16'd2613;
        8'd155: logm_db01 = 16'd2614;
        8'd156: logm_db01 = 16'd2615;
        8'd157: logm_db01 = 16'd2616;
        8'd158: logm_db01 = 16'd2617;
        8'd159: logm_db01 = 16'd2618;
        8'd160: logm_db01 = 16'd2619;
        8'd161: logm_db01 = 16'd2620;
        8'd162: logm_db01 = 16'd2621;
        8'd163: logm_db01 = 16'd2622;
        8'd164: logm_db01 = 16'd2623;
        8'd165: logm_db01 = 16'd2624;
        8'd166: logm_db01 = 16'd2625;
        8'd167: logm_db01 = 16'd2626;
        8'd168: logm_db01 = 16'd2627;
        8'd169: logm_db01 = 16'd2628;
        8'd170: logm_db01 = 16'd2629;
        8'd171: logm_db01 = 16'd2630;
        8'd172: logm_db01 = 16'd2631;
        8'd173: logm_db01 = 16'd2632;
        8'd174: logm_db01 = 16'd2633;
        8'd175: logm_db01 = 16'd2634;
        8'd176: logm_db01 = 16'd2635;
        8'd177: logm_db01 = 16'd2636;
        8'd178: logm_db01 = 16'd2637;
        8'd179: logm_db01 = 16'd2638;
        8'd180: logm_db01 = 16'd2639;
        8'd181: logm_db01 = 16'd2640;
        8'd182: logm_db01 = 16'd2641;
        8'd183: logm_db01 = 16'd2642;
        8'd184: logm_db01 = 16'd2643;
        8'd185: logm_db01 = 16'd2644;
        8'd186: logm_db01 = 16'd2645;
        8'd187: logm_db01 = 16'd2646;
        8'd188: logm_db01 = 16'd2647;
        8'd189: logm_db01 = 16'd2648;
        8'd190: logm_db01 = 16'd2649;
        8'd191: logm_db01 = 16'd2650;
        8'd192: logm_db01 = 16'd2651;
        8'd193: logm_db01 = 16'd2652;
        8'd194: logm_db01 = 16'd2653;
        8'd195: logm_db01 = 16'd2654;
        8'd196: logm_db01 = 16'd2655;
        8'd197: logm_db01 = 16'd2656;
        8'd198: logm_db01 = 16'd2657;
        8'd199: logm_db01 = 16'd2658;
        8'd200: logm_db01 = 16'd2659;
        8'd201: logm_db01 = 16'd2660;
        8'd202: logm_db01 = 16'd2661;
        8'd203: logm_db01 = 16'd2662;
        8'd204: logm_db01 = 16'd2663;
        8'd205: logm_db01 = 16'd2664;
        8'd206: logm_db01 = 16'd2665;
        8'd207: logm_db01 = 16'd2666;
        8'd208: logm_db01 = 16'd2667;
        8'd209: logm_db01 = 16'd2667;
        8'd210: logm_db01 = 16'd2668;
        8'd211: logm_db01 = 16'd2669;
        8'd212: logm_db01 = 16'd2670;
        8'd213: logm_db01 = 16'd2671;
        8'd214: logm_db01 = 16'd2672;
        8'd215: logm_db01 = 16'd2673;
        8'd216: logm_db01 = 16'd2674;
        8'd217: logm_db01 = 16'd2675;
        8'd218: logm_db01 = 16'd2676;
        8'd219: logm_db01 = 16'd2677;
        8'd220: logm_db01 = 16'd2678;
        8'd221: logm_db01 = 16'd2679;
        8'd222: logm_db01 = 16'd2679;
        8'd223: logm_db01 = 16'd2680;
        8'd224: logm_db01 = 16'd2681;
        8'd225: logm_db01 = 16'd2682;
        8'd226: logm_db01 = 16'd2683;
        8'd227: logm_db01 = 16'd2684;
        8'd228: logm_db01 = 16'd2685;
        8'd229: logm_db01 = 16'd2686;
        8'd230: logm_db01 = 16'd2687;
        8'd231: logm_db01 = 16'd2688;
        8'd232: logm_db01 = 16'd2688;
        8'd233: logm_db01 = 16'd2689;
        8'd234: logm_db01 = 16'd2690;
        8'd235: logm_db01 = 16'd2691;
        8'd236: logm_db01 = 16'd2692;
        8'd237: logm_db01 = 16'd2693;
        8'd238: logm_db01 = 16'd2694;
        8'd239: logm_db01 = 16'd2695;
        8'd240: logm_db01 = 16'd2695;
        8'd241: logm_db01 = 16'd2696;
        8'd242: logm_db01 = 16'd2697;
        8'd243: logm_db01 = 16'd2698;
        8'd244: logm_db01 = 16'd2699;
        8'd245: logm_db01 = 16'd2700;
        8'd246: logm_db01 = 16'd2701;
        8'd247: logm_db01 = 16'd2702;
        8'd248: logm_db01 = 16'd2702;
        8'd249: logm_db01 = 16'd2703;
        8'd250: logm_db01 = 16'd2704;
        8'd251: logm_db01 = 16'd2705;
        8'd252: logm_db01 = 16'd2706;
        8'd253: logm_db01 = 16'd2707;
        8'd254: logm_db01 = 16'd2708;
        8'd255: logm_db01 = 16'd2708;
        default: logm_db01 = 16'd0;
      endcase
    end
  endfunction

  // Stage 1: register the decimated I/Q samples
  reg signed [15:0] i_r, q_r;
  reg v1;
  // Stage 2: power
  reg [32:0] p_r;
  reg v2;
  // Stage 3: accumulation and mean
  reg [41:0] acc;
  reg [10:0] cnt;
  reg [32:0] mean_r;
  reg        mv;
  wire [10:0] target_w = (11'd1 << deem) - 11'd1;
  wire [41:0] acc_new_w = acc + {9'd0, p_r};

  // Log pipeline
  reg [32:0] mean_l;
  reg        l1_v;
  reg [5:0]  l2_L;
  reg [7:0]  l2_m;
  reg        l2_pz;
  reg        l2_v;
  wire [5:0]  L_w  = log2_floor(mean_l);
  wire [5:0]  sh_w = (L_w >= 6'd8) ? (L_w - 6'd8) : 6'd0;
  wire [32:0] mn_w = (L_w >= 6'd8) ? (mean_l >> sh_w) : (mean_l << (6'd8 - L_w));
  // logm_db01[m] = 1000*log10(256 + m); subtract the 1000*log10(256) offset
  // together with the 1000*log10(32768^2) full-scale reference.
  wire signed [17:0] db_w = $signed({2'b00, oct_db01(l2_L)}) +
                            $signed({2'b00, logm_db01(l2_m)}) - 18'sd11439;
  wire signed [15:0] db_s = (db_w > 18'sd32767) ? 16'sd32767 :
                            (db_w < -18'sd32768) ? -16'sd32768 : db_w[15:0];

  reg [LOG2_N-1:0]  bin_cnt;
  reg signed [15:0] peak_cur;
  reg [LOG2_N-1:0]  peak_bin_cur;
  wire signed [15:0] db_v = l2_pz ? -16'sd32768 : db_s;

  // First threshold crossing per frame (level in 0.01 dBFS, selectable edge)
  reg signed [15:0] prev_db;
  reg               prev_valid;
  reg               trig_hit;
  reg [LOG2_N-1:0]  trig_bin_cur;
  wire cross_w = trig_en && prev_valid && !trig_hit &&
                 ((!trig_edge && prev_db < trig_level && db_v >= trig_level) ||
                  ( trig_edge && prev_db >= trig_level && db_v < trig_level));
  wire hit_w = trig_hit || cross_w;
  wire [LOG2_N-1:0] hit_bin_w = trig_hit ? trig_bin_cur : bin_cnt;

  always @(posedge clk) begin
    if (rst) begin
      i_r <= 0; q_r <= 0; v1 <= 0; p_r <= 0; v2 <= 0;
      acc <= 0; cnt <= 0; mean_r <= 0; mv <= 0;
      mean_l <= 0; l1_v <= 0; l2_L <= 0; l2_m <= 0; l2_pz <= 0; l2_v <= 0;
      we <= 0; bin_out <= 0; db_out <= 0; commit <= 0;
      bin_cnt <= 0; peak_cur <= -16'sd32768; peak_bin_cur <= 0;
      peak_level <= -16'sd32768; peak_bin <= 0;
      prev_db <= 0; prev_valid <= 0; trig_hit <= 0; trig_bin_cur <= 0;
      trig_bin_out <= 0; trig_valid_out <= 0;
    end else begin
      we     <= 1'b0;
      commit <= 1'b0;
      mv     <= 1'b0;
      l1_v   <= 1'b0;
      l2_v   <= 1'b0;

      // Stage 1: capture samples
      v1 <= sample_valid && enable;
      if (sample_valid && enable) begin
        i_r <= sample_i;
        q_r <= sample_q;
      end

      // Stage 2: |I|^2 + |Q|^2
      v2 <= v1;
      if (v1) begin
        p_r <= ($signed(i_r) * $signed(i_r)) + ($signed(q_r) * $signed(q_r));
      end

      // Stage 3: accumulate 2^deem samples and take the mean
      if (!enable) begin
        acc  <= 42'd0;
        cnt  <= 11'd0;
        mean_r <= 33'd0;
        mv   <= 1'b0;
        bin_cnt <= {LOG2_N{1'b0}};
        peak_cur <= -16'sd32768;
        peak_bin_cur <= {LOG2_N{1'b0}};
        prev_valid <= 1'b0; trig_hit <= 1'b0; trig_bin_cur <= {LOG2_N{1'b0}};
      end else if (v2) begin
        if (cnt == target_w) begin
          mean_r <= (acc_new_w >> deem);
          mv     <= 1'b1;
          acc    <= 42'd0;
          cnt    <= 11'd0;
        end else begin
          acc <= acc_new_w;
          cnt <= cnt + 11'd1;
        end
      end

      // Log stage 1: latch the mean
      l1_v <= mv;
      if (mv) begin
        mean_l <= mean_r;
      end

      // Log stage 2: exponent + normalized mantissa
      l2_v <= l1_v;
      if (l1_v) begin
        l2_L  <= L_w;
        l2_m  <= mn_w[7:0];
        l2_pz <= (mean_l == 33'd0);
      end

      // Log stage 3: 0.01 dBFS sample + frame packing
      if (l2_v && enable) begin
        we      <= 1'b1;
        bin_out <= bin_cnt;
        db_out  <= db_v;
        if (db_v > peak_cur) begin
          peak_cur <= db_v;
          peak_bin_cur <= bin_cnt;
        end
        prev_db    <= db_v;
        prev_valid <= 1'b1;
        if (bin_cnt == N_SAMP - 1) begin
          commit         <= 1'b1;
          peak_level     <= (db_v > peak_cur) ? db_v : peak_cur;
          peak_bin       <= (db_v > peak_cur) ? bin_cnt : peak_bin_cur;
          trig_valid_out <= hit_w;
          trig_bin_out   <= hit_bin_w;
          trig_hit       <= 1'b0;
          trig_bin_cur   <= {LOG2_N{1'b0}};
          prev_valid     <= 1'b0;
          bin_cnt        <= {LOG2_N{1'b0}};
          peak_cur       <= -16'sd32768;
          peak_bin_cur   <= {LOG2_N{1'b0}};
        end else begin
          bin_cnt <= bin_cnt + 1'b1;
          if (cross_w) begin
            trig_hit     <= 1'b1;
            trig_bin_cur <= bin_cnt;
          end
        end
      end
    end
  end

endmodule
