`timescale 1ns/1ps
// Windowed FFT input (sys_cpu_clk domain, clock-enabled by decimated samples).
// cos(theta) = sin(theta + pi/2) from a 256-entry quarter-wave ROM with 8-bit
// linear interpolation. rect / Hann / Hamming / Blackman / Nuttall.
// 4-stage pipeline: ROM -> interpolation -> coefficient -> multiply. Stage
// boundary registers are DONT_TOUCH so each multiply sits in its own cycle.
module sa_window (
  input  wire               clk,
  input  wire               rst,
  input  wire [2:0]         win_sel,
  input  wire [3:0]         log2n,
  input  wire               in_valid,
  input  wire signed [15:0] in_i,
  input  wire signed [15:0] in_q,
  input  wire [13:0]        in_idx,
  output reg                out_valid,
  output reg  signed [15:0] out_i,
  output reg  signed [15:0] out_q
);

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

  function signed [15:0] sat16;
    input signed [32:0] v;
    begin
      if (v > 33'sd32767) sat16 = 16'sd32767;
      else if (v < -33'sd32768) sat16 = -16'sd32768;
      else sat16 = v[15:0];
    end
  endfunction

  wire [31:0] ph0 = in_idx << (32 - log2n);
  wire [31:0] ph1 = {ph0[30:0], 1'b0};
  wire [31:0] ph2 = ph0 + ph1;
  wire [31:0] cph0 = ph0 + 32'h40000000;
  wire [31:0] cph1 = ph1 + 32'h40000000;
  wire [31:0] cph2 = ph2 + 32'h40000000;

  wire [1:0] q0 = cph0[31:30];
  wire [8:0] i0a = q0[0] ? (9'd255 - {1'b0, cph0[29:22]}) : {1'b0, cph0[29:22]};
  wire [7:0] f0a = q0[0] ? (8'd255 - cph0[21:14]) : cph0[21:14];
  wire [1:0] q1 = cph1[31:30];
  wire [8:0] i1a = q1[0] ? (9'd255 - {1'b0, cph1[29:22]}) : {1'b0, cph1[29:22]};
  wire [7:0] f1a = q1[0] ? (8'd255 - cph1[21:14]) : cph1[21:14];
  wire [1:0] q2 = cph2[31:30];
  wire [8:0] i2a = q2[0] ? (9'd255 - {1'b0, cph2[29:22]}) : {1'b0, cph2[29:22]};
  wire [7:0] f2a = q2[0] ? (8'd255 - cph2[21:14]) : cph2[21:14];

  // Stage 0: ROM lookups
  (* DONT_TOUCH = "TRUE" *) reg        v1;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] i_1, q_1;
  (* DONT_TOUCH = "TRUE" *) reg [2:0]  ws1;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] t0_1, t1_1, t0_2, t1_2, t0_3, t1_3;
  (* DONT_TOUCH = "TRUE" *) reg [7:0]  fr1, fr2, fr3;
  (* DONT_TOUCH = "TRUE" *) reg        ng1, ng2, ng3;

  // Stage 1: interpolation + quadrant sign
  wire signed [26:0] ip1 = (t1_1 - t0_1) * $signed({1'b0, fr1});
  wire signed [26:0] ip2 = (t1_2 - t0_2) * $signed({1'b0, fr2});
  wire signed [26:0] ip3 = (t1_3 - t0_3) * $signed({1'b0, fr3});
  wire signed [16:0] iv1 = t0_1 + (ip1 >>> 8);
  wire signed [16:0] iv2 = t0_2 + (ip2 >>> 8);
  wire signed [16:0] iv3 = t0_3 + (ip3 >>> 8);

  (* DONT_TOUCH = "TRUE" *) reg        v2;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] i_2, q_2;
  (* DONT_TOUCH = "TRUE" *) reg [2:0]  ws2;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] c1v, c2v, c3v;

  // Stage 2: window coefficient
  wire signed [31:0] p_hann  = c1v * 16'sd16384;
  wire signed [31:0] p_hamm  = c1v * 16'sd15073;
  wire signed [31:0] p_bb    = c2v * 16'sd2621;
  wire signed [31:0] p_nt1   = c1v * 16'sd15971;
  wire signed [31:0] p_nt2   = c2v * 16'sd4726;
  wire signed [31:0] p_nt3   = c3v * 16'sd413;
  wire signed [17:0] w_hann     = 18'sd16384 - (p_hann >>> 15);
  wire signed [17:0] w_hamming  = 18'sd17694 - (p_hamm >>> 15);
  wire signed [18:0] w_blackman = 19'sd13762 - (p_hann >>> 15) + (p_bb >>> 15);
  wire signed [19:0] w_nuttall  = 20'sd11659 - (p_nt1 >>> 15)
                                            + (p_nt2 >>> 15) - (p_nt3 >>> 15);
  reg [14:0] w_sel;
  always @(*) begin
    case (ws2)
      3'd1:    w_sel = (w_hann     < 0) ? 15'd0 : (w_hann     > 32767) ? 15'd32767 : w_hann[14:0];
      3'd2:    w_sel = (w_hamming  < 0) ? 15'd0 : (w_hamming  > 32767) ? 15'd32767 : w_hamming[14:0];
      3'd3:    w_sel = (w_blackman < 0) ? 15'd0 : (w_blackman > 32767) ? 15'd32767 : w_blackman[14:0];
      3'd4:    w_sel = (w_nuttall  < 0) ? 15'd0 : (w_nuttall  > 32767) ? 15'd32767 : w_nuttall[14:0];
      default: w_sel = 15'd32767;
    endcase
  end

  (* DONT_TOUCH = "TRUE" *) reg        v3;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] i_3, q_3;
  (* DONT_TOUCH = "TRUE" *) reg [14:0] w3;

  always @(posedge clk) begin
    if (rst) begin
      v1 <= 1'b0; i_1 <= 0; q_1 <= 0; ws1 <= 3'd0;
      t0_1 <= 0; t1_1 <= 0; t0_2 <= 0; t1_2 <= 0; t0_3 <= 0; t1_3 <= 0;
      fr1 <= 0; fr2 <= 0; fr3 <= 0; ng1 <= 0; ng2 <= 0; ng3 <= 0;
      v2 <= 1'b0; i_2 <= 0; q_2 <= 0; ws2 <= 3'd0; c1v <= 0; c2v <= 0; c3v <= 0;
      v3 <= 1'b0; i_3 <= 0; q_3 <= 0; w3 <= 0;
      out_valid <= 1'b0; out_i <= 0; out_q <= 0;
    end else begin
      // stage 0
      v1 <= in_valid; i_1 <= in_i; q_1 <= in_q; ws1 <= win_sel;
      t0_1 <= sin_q15(i0a);       t1_1 <= sin_q15(i0a + 9'd1);
      t0_2 <= sin_q15(i1a);       t1_2 <= sin_q15(i1a + 9'd1);
      t0_3 <= sin_q15(i2a);       t1_3 <= sin_q15(i2a + 9'd1);
      fr1 <= f0a; fr2 <= f1a; fr3 <= f2a;
      ng1 <= q0[1]; ng2 <= q1[1]; ng3 <= q2[1];
      // stage 1
      v2 <= v1; i_2 <= i_1; q_2 <= q_1; ws2 <= ws1;
      c1v <= ng1 ? -iv1[15:0] : iv1[15:0];
      c2v <= ng2 ? -iv2[15:0] : iv2[15:0];
      c3v <= ng3 ? -iv3[15:0] : iv3[15:0];
      // stage 2
      v3 <= v2; i_3 <= i_2; q_3 <= q_2; w3 <= w_sel;
      // stage 3
      out_valid <= v3;
      out_i <= sat16((i_3 * $signed({1'b0, w3})) >>> 15);
      out_q <= sat16((q_3 * $signed({1'b0, w3})) >>> 15);
    end
  end

endmodule
