`timescale 1ns/1ps
// Memory-based 4096-point radix-2 DIT FFT engine for the sa_fft profile.
//
// One true-dual-port block RAM holds 4096 complex samples (18-bit I/Q) and is
// transformed in place: capture stores sample n at bitrev(n), so the DIT stages
// produce natural bin order. Each butterfly costs three cycles (read, compute
// with registered write data, write), i.e. 12 x 2048 x 3 = 73728 cycles at
// sys_cpu_clk. The dump streams bins with |X|^2 -> 0.01 dBFS; external logic
// writes one bin per 32-bit spectrum word and flips the bank on commit.
// The FFT is scaled by 1/N (one rounding >>1 per stage).
module sa_fft_engine #(
  parameter integer LOG2_N = 12
) (
  input  wire                     clk,
  input  wire                     rst,
  input  wire                     enable,
  input  wire                     sample_valid,
  input  wire signed [15:0]       sample_i,
  input  wire signed [15:0]       sample_q,
  output reg                      busy,
  output reg                      out_we,
  output reg  [LOG2_N-1:0]        out_bin,
  output reg  signed [15:0]       out_db,
  output reg                      commit,
  output reg  signed [15:0]       peak_level,
  output reg  [LOG2_N-1:0]        peak_bin,
  output reg  [31:0]              frame_count
);

  localparam integer N = (1 << LOG2_N);
  localparam [1:0] ST_IDLE = 2'd0, ST_RUN = 2'd1, ST_DUMP = 2'd2;

  // ------------------------------------------------------------------
  // Quarter-wave sine table + 8-bit linear interpolation
  // ------------------------------------------------------------------
  function signed [15:0] sin_q15;
    input [8:0] idx;
    begin
      case (idx)
        9'd0: sin_q15 = 16'sd0;
        9'd1: sin_q15 = 16'sd201;
        9'd2: sin_q15 = 16'sd402;
        9'd3: sin_q15 = 16'sd603;
        9'd4: sin_q15 = 16'sd804;
        9'd5: sin_q15 = 16'sd1005;
        9'd6: sin_q15 = 16'sd1206;
        9'd7: sin_q15 = 16'sd1407;
        9'd8: sin_q15 = 16'sd1608;
        9'd9: sin_q15 = 16'sd1809;
        9'd10: sin_q15 = 16'sd2009;
        9'd11: sin_q15 = 16'sd2210;
        9'd12: sin_q15 = 16'sd2410;
        9'd13: sin_q15 = 16'sd2611;
        9'd14: sin_q15 = 16'sd2811;
        9'd15: sin_q15 = 16'sd3012;
        9'd16: sin_q15 = 16'sd3212;
        9'd17: sin_q15 = 16'sd3412;
        9'd18: sin_q15 = 16'sd3612;
        9'd19: sin_q15 = 16'sd3811;
        9'd20: sin_q15 = 16'sd4011;
        9'd21: sin_q15 = 16'sd4210;
        9'd22: sin_q15 = 16'sd4410;
        9'd23: sin_q15 = 16'sd4609;
        9'd24: sin_q15 = 16'sd4808;
        9'd25: sin_q15 = 16'sd5007;
        9'd26: sin_q15 = 16'sd5205;
        9'd27: sin_q15 = 16'sd5404;
        9'd28: sin_q15 = 16'sd5602;
        9'd29: sin_q15 = 16'sd5800;
        9'd30: sin_q15 = 16'sd5998;
        9'd31: sin_q15 = 16'sd6195;
        9'd32: sin_q15 = 16'sd6393;
        9'd33: sin_q15 = 16'sd6590;
        9'd34: sin_q15 = 16'sd6786;
        9'd35: sin_q15 = 16'sd6983;
        9'd36: sin_q15 = 16'sd7179;
        9'd37: sin_q15 = 16'sd7375;
        9'd38: sin_q15 = 16'sd7571;
        9'd39: sin_q15 = 16'sd7767;
        9'd40: sin_q15 = 16'sd7962;
        9'd41: sin_q15 = 16'sd8157;
        9'd42: sin_q15 = 16'sd8351;
        9'd43: sin_q15 = 16'sd8545;
        9'd44: sin_q15 = 16'sd8739;
        9'd45: sin_q15 = 16'sd8933;
        9'd46: sin_q15 = 16'sd9126;
        9'd47: sin_q15 = 16'sd9319;
        9'd48: sin_q15 = 16'sd9512;
        9'd49: sin_q15 = 16'sd9704;
        9'd50: sin_q15 = 16'sd9896;
        9'd51: sin_q15 = 16'sd10087;
        9'd52: sin_q15 = 16'sd10278;
        9'd53: sin_q15 = 16'sd10469;
        9'd54: sin_q15 = 16'sd10659;
        9'd55: sin_q15 = 16'sd10849;
        9'd56: sin_q15 = 16'sd11039;
        9'd57: sin_q15 = 16'sd11228;
        9'd58: sin_q15 = 16'sd11417;
        9'd59: sin_q15 = 16'sd11605;
        9'd60: sin_q15 = 16'sd11793;
        9'd61: sin_q15 = 16'sd11980;
        9'd62: sin_q15 = 16'sd12167;
        9'd63: sin_q15 = 16'sd12353;
        9'd64: sin_q15 = 16'sd12539;
        9'd65: sin_q15 = 16'sd12725;
        9'd66: sin_q15 = 16'sd12910;
        9'd67: sin_q15 = 16'sd13094;
        9'd68: sin_q15 = 16'sd13279;
        9'd69: sin_q15 = 16'sd13462;
        9'd70: sin_q15 = 16'sd13645;
        9'd71: sin_q15 = 16'sd13828;
        9'd72: sin_q15 = 16'sd14010;
        9'd73: sin_q15 = 16'sd14191;
        9'd74: sin_q15 = 16'sd14372;
        9'd75: sin_q15 = 16'sd14553;
        9'd76: sin_q15 = 16'sd14732;
        9'd77: sin_q15 = 16'sd14912;
        9'd78: sin_q15 = 16'sd15090;
        9'd79: sin_q15 = 16'sd15269;
        9'd80: sin_q15 = 16'sd15446;
        9'd81: sin_q15 = 16'sd15623;
        9'd82: sin_q15 = 16'sd15800;
        9'd83: sin_q15 = 16'sd15976;
        9'd84: sin_q15 = 16'sd16151;
        9'd85: sin_q15 = 16'sd16325;
        9'd86: sin_q15 = 16'sd16499;
        9'd87: sin_q15 = 16'sd16673;
        9'd88: sin_q15 = 16'sd16846;
        9'd89: sin_q15 = 16'sd17018;
        9'd90: sin_q15 = 16'sd17189;
        9'd91: sin_q15 = 16'sd17360;
        9'd92: sin_q15 = 16'sd17530;
        9'd93: sin_q15 = 16'sd17700;
        9'd94: sin_q15 = 16'sd17869;
        9'd95: sin_q15 = 16'sd18037;
        9'd96: sin_q15 = 16'sd18204;
        9'd97: sin_q15 = 16'sd18371;
        9'd98: sin_q15 = 16'sd18537;
        9'd99: sin_q15 = 16'sd18703;
        9'd100: sin_q15 = 16'sd18868;
        9'd101: sin_q15 = 16'sd19032;
        9'd102: sin_q15 = 16'sd19195;
        9'd103: sin_q15 = 16'sd19357;
        9'd104: sin_q15 = 16'sd19519;
        9'd105: sin_q15 = 16'sd19680;
        9'd106: sin_q15 = 16'sd19841;
        9'd107: sin_q15 = 16'sd20000;
        9'd108: sin_q15 = 16'sd20159;
        9'd109: sin_q15 = 16'sd20317;
        9'd110: sin_q15 = 16'sd20475;
        9'd111: sin_q15 = 16'sd20631;
        9'd112: sin_q15 = 16'sd20787;
        9'd113: sin_q15 = 16'sd20942;
        9'd114: sin_q15 = 16'sd21096;
        9'd115: sin_q15 = 16'sd21250;
        9'd116: sin_q15 = 16'sd21403;
        9'd117: sin_q15 = 16'sd21554;
        9'd118: sin_q15 = 16'sd21705;
        9'd119: sin_q15 = 16'sd21856;
        9'd120: sin_q15 = 16'sd22005;
        9'd121: sin_q15 = 16'sd22154;
        9'd122: sin_q15 = 16'sd22301;
        9'd123: sin_q15 = 16'sd22448;
        9'd124: sin_q15 = 16'sd22594;
        9'd125: sin_q15 = 16'sd22739;
        9'd126: sin_q15 = 16'sd22884;
        9'd127: sin_q15 = 16'sd23027;
        9'd128: sin_q15 = 16'sd23170;
        9'd129: sin_q15 = 16'sd23311;
        9'd130: sin_q15 = 16'sd23452;
        9'd131: sin_q15 = 16'sd23592;
        9'd132: sin_q15 = 16'sd23731;
        9'd133: sin_q15 = 16'sd23870;
        9'd134: sin_q15 = 16'sd24007;
        9'd135: sin_q15 = 16'sd24143;
        9'd136: sin_q15 = 16'sd24279;
        9'd137: sin_q15 = 16'sd24413;
        9'd138: sin_q15 = 16'sd24547;
        9'd139: sin_q15 = 16'sd24680;
        9'd140: sin_q15 = 16'sd24811;
        9'd141: sin_q15 = 16'sd24942;
        9'd142: sin_q15 = 16'sd25072;
        9'd143: sin_q15 = 16'sd25201;
        9'd144: sin_q15 = 16'sd25329;
        9'd145: sin_q15 = 16'sd25456;
        9'd146: sin_q15 = 16'sd25582;
        9'd147: sin_q15 = 16'sd25708;
        9'd148: sin_q15 = 16'sd25832;
        9'd149: sin_q15 = 16'sd25955;
        9'd150: sin_q15 = 16'sd26077;
        9'd151: sin_q15 = 16'sd26198;
        9'd152: sin_q15 = 16'sd26319;
        9'd153: sin_q15 = 16'sd26438;
        9'd154: sin_q15 = 16'sd26556;
        9'd155: sin_q15 = 16'sd26674;
        9'd156: sin_q15 = 16'sd26790;
        9'd157: sin_q15 = 16'sd26905;
        9'd158: sin_q15 = 16'sd27019;
        9'd159: sin_q15 = 16'sd27133;
        9'd160: sin_q15 = 16'sd27245;
        9'd161: sin_q15 = 16'sd27356;
        9'd162: sin_q15 = 16'sd27466;
        9'd163: sin_q15 = 16'sd27575;
        9'd164: sin_q15 = 16'sd27683;
        9'd165: sin_q15 = 16'sd27790;
        9'd166: sin_q15 = 16'sd27896;
        9'd167: sin_q15 = 16'sd28001;
        9'd168: sin_q15 = 16'sd28105;
        9'd169: sin_q15 = 16'sd28208;
        9'd170: sin_q15 = 16'sd28310;
        9'd171: sin_q15 = 16'sd28411;
        9'd172: sin_q15 = 16'sd28510;
        9'd173: sin_q15 = 16'sd28609;
        9'd174: sin_q15 = 16'sd28706;
        9'd175: sin_q15 = 16'sd28803;
        9'd176: sin_q15 = 16'sd28898;
        9'd177: sin_q15 = 16'sd28992;
        9'd178: sin_q15 = 16'sd29085;
        9'd179: sin_q15 = 16'sd29177;
        9'd180: sin_q15 = 16'sd29268;
        9'd181: sin_q15 = 16'sd29358;
        9'd182: sin_q15 = 16'sd29447;
        9'd183: sin_q15 = 16'sd29534;
        9'd184: sin_q15 = 16'sd29621;
        9'd185: sin_q15 = 16'sd29706;
        9'd186: sin_q15 = 16'sd29791;
        9'd187: sin_q15 = 16'sd29874;
        9'd188: sin_q15 = 16'sd29956;
        9'd189: sin_q15 = 16'sd30037;
        9'd190: sin_q15 = 16'sd30117;
        9'd191: sin_q15 = 16'sd30195;
        9'd192: sin_q15 = 16'sd30273;
        9'd193: sin_q15 = 16'sd30349;
        9'd194: sin_q15 = 16'sd30424;
        9'd195: sin_q15 = 16'sd30498;
        9'd196: sin_q15 = 16'sd30571;
        9'd197: sin_q15 = 16'sd30643;
        9'd198: sin_q15 = 16'sd30714;
        9'd199: sin_q15 = 16'sd30783;
        9'd200: sin_q15 = 16'sd30852;
        9'd201: sin_q15 = 16'sd30919;
        9'd202: sin_q15 = 16'sd30985;
        9'd203: sin_q15 = 16'sd31050;
        9'd204: sin_q15 = 16'sd31113;
        9'd205: sin_q15 = 16'sd31176;
        9'd206: sin_q15 = 16'sd31237;
        9'd207: sin_q15 = 16'sd31297;
        9'd208: sin_q15 = 16'sd31356;
        9'd209: sin_q15 = 16'sd31414;
        9'd210: sin_q15 = 16'sd31470;
        9'd211: sin_q15 = 16'sd31526;
        9'd212: sin_q15 = 16'sd31580;
        9'd213: sin_q15 = 16'sd31633;
        9'd214: sin_q15 = 16'sd31685;
        9'd215: sin_q15 = 16'sd31736;
        9'd216: sin_q15 = 16'sd31785;
        9'd217: sin_q15 = 16'sd31833;
        9'd218: sin_q15 = 16'sd31880;
        9'd219: sin_q15 = 16'sd31926;
        9'd220: sin_q15 = 16'sd31971;
        9'd221: sin_q15 = 16'sd32014;
        9'd222: sin_q15 = 16'sd32057;
        9'd223: sin_q15 = 16'sd32098;
        9'd224: sin_q15 = 16'sd32137;
        9'd225: sin_q15 = 16'sd32176;
        9'd226: sin_q15 = 16'sd32213;
        9'd227: sin_q15 = 16'sd32250;
        9'd228: sin_q15 = 16'sd32285;
        9'd229: sin_q15 = 16'sd32318;
        9'd230: sin_q15 = 16'sd32351;
        9'd231: sin_q15 = 16'sd32382;
        9'd232: sin_q15 = 16'sd32412;
        9'd233: sin_q15 = 16'sd32441;
        9'd234: sin_q15 = 16'sd32469;
        9'd235: sin_q15 = 16'sd32495;
        9'd236: sin_q15 = 16'sd32521;
        9'd237: sin_q15 = 16'sd32545;
        9'd238: sin_q15 = 16'sd32567;
        9'd239: sin_q15 = 16'sd32589;
        9'd240: sin_q15 = 16'sd32609;
        9'd241: sin_q15 = 16'sd32628;
        9'd242: sin_q15 = 16'sd32646;
        9'd243: sin_q15 = 16'sd32663;
        9'd244: sin_q15 = 16'sd32678;
        9'd245: sin_q15 = 16'sd32692;
        9'd246: sin_q15 = 16'sd32705;
        9'd247: sin_q15 = 16'sd32717;
        9'd248: sin_q15 = 16'sd32728;
        9'd249: sin_q15 = 16'sd32737;
        9'd250: sin_q15 = 16'sd32745;
        9'd251: sin_q15 = 16'sd32752;
        9'd252: sin_q15 = 16'sd32757;
        9'd253: sin_q15 = 16'sd32761;
        9'd254: sin_q15 = 16'sd32765;
        9'd255: sin_q15 = 16'sd32766;
        9'd256: sin_q15 = 16'sd32767;
        default: sin_q15 = 16'sd0;
      endcase
    end
  endfunction

  function [LOG2_N-1:0] bitrev;
    input [LOG2_N-1:0] idx;
    integer b;
    begin
      for (b = 0; b < LOG2_N; b = b + 1)
        bitrev[b] = idx[LOG2_N-1-b];
    end
  endfunction

  function signed [17:0] sat18n;
    input signed [19:0] v;
    begin
      if (v > 20'sd131071) sat18n = 18'sd131071;
      else if (v < -20'sd131072) sat18n = -18'sd131072;
      else sat18n = v[17:0];
    end
  endfunction

  function signed [15:0] sat16n;
    input signed [17:0] v;
    begin
      if (v > 18'sd32767) sat16n = 16'sd32767;
      else if (v < -18'sd32768) sat16n = -16'sd32768;
      else sat16n = v[15:0];
    end
  endfunction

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

  // ------------------------------------------------------------------
  // FSM state and butterfly geometry
  // ------------------------------------------------------------------
  reg [1:0]         st;
  reg [LOG2_N-1:0]  cap_idx;
  reg [3:0]         stage;
  reg [LOG2_N-2:0]  bf;
  reg [1:0]         arc;          // 0 read, 1 twiddle multiply, 2 sum/write
  reg signed [17:0] xa_ri, xa_rq, ti_ri, ti_rq;
  reg [LOG2_N-1:0]  dump_i;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] c_r, s_r;
  reg [31:0] tw_ph, tw_step;

  wire        run_rd  = (st == ST_RUN) && (arc == 1'b0);
  wire        run_wr  = (st == ST_RUN) && (arc == 2'd2);
  wire        dump_rd = (st == ST_DUMP);
  wire        cap_now = (st == ST_IDLE) && enable && sample_valid;

  wire [12:0] half_w = 13'd1 << stage;
  wire [12:0] j_w    = {1'b0, bf} & (half_w - 13'd1);
  wire [12:0] grp_w  = {1'b0, bf} >> stage;
  wire [12:0] ada_w  = (grp_w << (stage + 4'd1)) | j_w;
  wire [12:0] adb_w  = ada_w + half_w;
  // Next-butterfly twiddle phase (maintained by a phase accumulator so no
  // variable stage shifts sit in the ROM path). tw_step halves at every stage
  // wrap: stage s uses step = 1 << (31 - s).
  wire        last_bf_w = (bf == (N/2 - 1));
  wire        j_wrap_w  = (j_w == (half_w - 13'd1));
  wire [31:0] nph_w     = j_wrap_w ? 32'd0 : (tw_ph + tw_step);
  wire [31:0] nstep_w   = last_bf_w ? (tw_step >> 1) : tw_step;
  wire [31:0] nph_c     = nph_w + 32'h40000000;
  wire [1:0]  nqs       = nph_w[31:30];
  wire [8:0]  nis       = nqs[0] ? (9'd255 - {1'b0, nph_w[29:22]}) : {1'b0, nph_w[29:22]};
  wire [7:0]  nfs       = nqs[0] ? (8'd255 - nph_w[21:14]) : nph_w[21:14];
  wire [1:0]  nqc       = nph_c[31:30];
  wire [8:0]  nic       = nqc[0] ? (9'd255 - {1'b0, nph_c[29:22]}) : {1'b0, nph_c[29:22]};
  wire [7:0]  nfc       = nqc[0] ? (8'd255 - nph_c[21:14]) : nph_c[21:14];

  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] nt0s, nd_s, nt0c, nd_c;
  (* DONT_TOUCH = "TRUE" *) reg [7:0] nfs_r, nfc_r;
  (* DONT_TOUCH = "TRUE" *) reg ngs_r, ngc_r;
  wire signed [26:0] np_s = nd_s * $signed({1'b0, nfs_r});
  wire signed [26:0] np_c = nd_c * $signed({1'b0, nfc_r});
  wire signed [16:0] ns_v = nt0s + (np_s >>> 8);
  wire signed [16:0] nc_v = nt0c + (np_c >>> 8);

  // ------------------------------------------------------------------
  // Complex sample RAM (true dual port, in-place FFT)
  // ------------------------------------------------------------------
  wire [35:0] pa_dout, pb_dout;

  // DIT consumes bit-reversed input; the capture writes sample n to bitrev(n).
  wire [LOG2_N-1:0] cap_addr_w = bitrev(cap_idx);
  wire [LOG2_N-1:0] pa_addr = run_rd ? ada_w[LOG2_N-1:0] :
                              run_wr ? ada_w[LOG2_N-1:0] :
                              dump_rd ? dump_i : cap_addr_w;
  wire [LOG2_N-1:0] pb_addr = run_rd ? adb_w[LOG2_N-1:0] : adb_w[LOG2_N-1:0];

  // DIT butterfly: t = x_b * W, x_a' = x_a + t, x_b' = x_a - t.
  wire signed [17:0] xa_i = pa_dout[35:18];
  wire signed [17:0] xa_q = pa_dout[17:0];
  wire signed [17:0] xb_i = pb_dout[35:18];
  wire signed [17:0] xb_q = pb_dout[17:0];
  wire signed [35:0] ti_p = $signed(xb_i) * $signed(c_r) + $signed(xb_q) * $signed(s_r);
  wire signed [35:0] tq_p = $signed(xb_q) * $signed(c_r) - $signed(xb_i) * $signed(s_r);
  wire signed [18:0] oa_i_w = $signed(xa_ri) + $signed(ti_ri) + 19'sd1;
  wire signed [18:0] oa_q_w = $signed(xa_rq) + $signed(ti_rq) + 19'sd1;
  wire signed [18:0] ob_i_w = $signed(xa_ri) - $signed(ti_ri) + 19'sd1;
  wire signed [18:0] ob_q_w = $signed(xa_rq) - $signed(ti_rq) + 19'sd1;

  wire [35:0] cap_word = {{2{sample_i[15]}}, sample_i, {2{sample_q[15]}}, sample_q};
  wire [35:0] wr_a_comb = {oa_i_w[18:1], oa_q_w[18:1]};
  wire [35:0] wr_b_comb = {ob_i_w[18:1], ob_q_w[18:1]};
  wire [35:0] pa_din = run_wr ? wr_a_comb : cap_word;
  wire [35:0] pb_din = run_wr ? wr_b_comb : 36'd0;
  wire pa_we = run_wr || cap_now;
  wire pb_we = run_wr;

  // RAM lives in its own module so Vivado infers the true dual-port BRAM
  // cleanly regardless of the arithmetic cones feeding the write data.
  sa_ram_tdp #(.AW(LOG2_N), .W(36)) u_mem (
    .clk    (clk),
    .we_a   (pa_we),  .addr_a (pa_addr), .din_a (pa_din), .dout_a (pa_dout),
    .we_b   (pb_we),  .addr_b (pb_addr), .din_b (pb_din), .dout_b (pb_dout)
  );

  always @(posedge clk) begin
    if (rst) begin
      st <= ST_IDLE; cap_idx <= 0; stage <= 0;
      bf <= 0; arc <= 2'd0; dump_i <= 0; c_r <= 16'sd32767; s_r <= 16'sd0;
      nt0s <= 0; nd_s <= 0; nt0c <= 0; nd_c <= 0; nfs_r <= 0; nfc_r <= 0; ngs_r <= 0; ngc_r <= 0;
      tw_ph <= 32'd0; tw_step <= 32'h80000000;
      xa_ri <= 18'sd0; xa_rq <= 18'sd0; ti_ri <= 18'sd0; ti_rq <= 18'sd0;
      busy <= 0;
    end else begin
      busy <= (st != ST_IDLE);
      case (st)
        ST_IDLE: begin
          if (cap_now) begin
            if (cap_idx == N-1) begin
              st <= ST_RUN; stage <= 4'd0; bf <= 0; arc <= 2'd0;
              c_r <= 16'sd32767; s_r <= 16'sd0;
              tw_ph <= 32'd0; tw_step <= 32'h80000000;
            end else begin
              cap_idx <= cap_idx + 1'b1;
            end
          end
        end
        ST_RUN: begin
          if (arc == 2'd0) begin
            arc <= 2'd1;
          end else if (arc == 2'd1) begin
            // Register x_a and the twiddled x_b products (DSP outputs); the
            // sum/difference writes the RAM directly in arc 2.
            xa_ri <= pa_dout[35:18];
            xa_rq <= pa_dout[17:0];
            ti_ri <= ti_p[32:15];
            ti_rq <= tq_p[32:15];
            // Stage 0 of the next butterfly's twiddle (quarter-wave ROM)
            nt0s <= sin_q15(nis);
            nd_s <= sin_q15(nis + 9'd1) - sin_q15(nis);
            nt0c <= sin_q15(nic);
            nd_c <= sin_q15(nic + 9'd1) - sin_q15(nic);
            nfs_r <= nfs; nfc_r <= nfc; ngs_r <= nqs[1]; ngc_r <= nqc[1];
            arc <= 2'd2;
          end else begin
            // Stage 1 of the next twiddle: interpolate and apply quadrant sign
            tw_ph   <= nph_w;
            tw_step <= nstep_w;
            s_r <= ngs_r ? -ns_v[15:0] : ns_v[15:0];
            c_r <= ngc_r ? -nc_v[15:0] : nc_v[15:0];
            arc <= 2'd0;
            if (bf == (N/2 - 1)) begin
              bf <= 0;
              if (stage == LOG2_N-1) begin
                st <= ST_DUMP; dump_i <= 0;
              end else begin
                stage <= stage + 4'd1;
              end
            end else begin
              bf <= bf + 1'b1;
            end
          end
        end
        ST_DUMP: begin
          if (dump_i == N-1) begin
            st <= ST_IDLE;
            cap_idx <= 0;
            dump_i <= 0;
          end else begin
            dump_i <= dump_i + 1'b1;
          end
        end
        default: st <= ST_IDLE;
      endcase
    end
  end

  // ------------------------------------------------------------------
  // Dump pipeline: RAM read -> |X|^2/log -> bin stream
  // ------------------------------------------------------------------
  reg [LOG2_N-1:0]  idx_p;
  reg               dv, last_d;
  wire [LOG2_N-1:0] bin_v = idx_p;   // DIT output is in natural bin order
  reg dv0, last_d0;
  reg signed [15:0] ip_r, qp_r;
  reg [LOG2_N-1:0] bin_d0;
  wire [32:0] p_sum = ip_r * ip_r + qp_r * qp_r;

  reg v1, v2, pz1, pz2, last_d1, last_d2;
  reg [32:0] p1;
  reg [5:0] l1;
  reg [7:0] m1;
  reg [LOG2_N-1:0] bin_d1, bin_d2;
  reg signed [15:0] peak_lvl;
  reg [LOG2_N-1:0] peak_idx;

  wire [5:0]  l_w  = log2_floor(p1);
  wire [5:0]  sh_w = (l_w >= 6'd8) ? (l_w - 6'd8) : 6'd0;
  wire [32:0] mn_w = (l_w >= 6'd8) ? (p1 >> sh_w) : (p1 << (6'd8 - l_w));
  wire signed [17:0] db_w = $signed({2'b00, oct_db01(l1)}) +
                            $signed({2'b00, logm_db01(m1)}) - 18'sd11439;
  wire signed [15:0] db_s = (db_w > 18'sd32767) ? 16'sd32767 :
                           (db_w < -18'sd32768) ? -16'sd32768 : db_w[15:0];
  wire signed [15:0] db_v = pz2 ? -16'sd32768 : db_s;

  always @(posedge clk) begin
    if (rst) begin
      idx_p <= 0; dv <= 0; last_d <= 0;
      dv0 <= 0; ip_r <= 0; qp_r <= 0; bin_d0 <= 0; last_d0 <= 0;
      v1 <= 0; v2 <= 0; pz1 <= 0; pz2 <= 0; last_d1 <= 0; last_d2 <= 0;
      p1 <= 0; l1 <= 0; m1 <= 0; bin_d1 <= 0; bin_d2 <= 0;
      peak_lvl <= -16'sd32768; peak_idx <= 0;
      peak_level <= -16'sd32768; peak_bin <= 0; frame_count <= 0;
      out_we <= 0; out_bin <= 0; out_db <= 0; commit <= 0;
    end else begin
      commit <= 1'b0;
      idx_p  <= dump_rd ? pa_addr : idx_p;
      dv     <= dump_rd;
      last_d <= dump_rd && (pa_addr == N-1);

      dv0 <= dv;
      ip_r <= sat16n(pa_dout[35:18]);
      qp_r <= sat16n(pa_dout[17:0]);
      bin_d0  <= bin_v;
      last_d0 <= last_d;

      v1  <= dv0;
      p1  <= p_sum;
      pz1 <= (p_sum == 33'd0);
      bin_d1  <= bin_d0;
      last_d1 <= last_d0;

      v2  <= v1;
      l1  <= l_w;
      m1  <= mn_w[7:0];
      pz2 <= pz1;
      bin_d2  <= bin_d1;
      last_d2 <= last_d1;

      out_we <= v2;
      if (v2) begin
        out_bin <= bin_d2;
        out_db  <= db_v;
        if (db_v > peak_lvl) begin
          peak_lvl <= db_v;
          peak_idx <= bin_d2;
        end
        if (last_d2) begin
          commit      <= 1'b1;
          peak_level  <= (db_v > peak_lvl) ? db_v : peak_lvl;
          peak_bin    <= (db_v > peak_lvl) ? bin_d2 : peak_idx;
          frame_count <= frame_count + 32'd1;
          peak_lvl    <= -16'sd32768;
          peak_idx    <= 0;
        end
      end
    end
  end

endmodule

// ---------------------------------------------------------------------------
// Simple true-dual-port BRAM wrapper (36-bit words, registered reads).
// ---------------------------------------------------------------------------
module sa_ram_tdp #(
  parameter integer AW = 12,
  parameter integer W  = 36
) (
  input  wire          clk,
  input  wire          we_a,
  input  wire [AW-1:0] addr_a,
  input  wire [W-1:0]  din_a,
  output reg  [W-1:0]  dout_a,
  input  wire          we_b,
  input  wire [AW-1:0] addr_b,
  input  wire [W-1:0]  din_b,
  output reg  [W-1:0]  dout_b
);
  (* ram_style = "block" *) reg [W-1:0] mem [0:(1<<AW)-1];
  always @(posedge clk) begin
    if (we_a) mem[addr_a] <= din_a;
    dout_a <= mem[addr_a];
  end
  always @(posedge clk) begin
    if (we_b) mem[addr_b] <= din_b;
    dout_b <= mem[addr_b];
  end
endmodule
