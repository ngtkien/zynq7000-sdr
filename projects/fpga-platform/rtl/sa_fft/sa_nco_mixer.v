`timescale 1ns/1ps
// 32-bit NCO complex mixer for the sa_fft DDC (l_clk domain).
// 6-stage pipeline for 250 MHz: ROM -> difference register -> interpolate
// (DSP) -> add/sign -> complex multiply (DSP) -> sum/saturate. Every cycle
// contains at most one register-to-register multiply or add.
module sa_nco_mixer (
  input  wire               clk,
  input  wire               rst,
  input  wire signed [31:0] ftw,
  input  wire               in_valid,
  input  wire signed [15:0] in_i,
  input  wire signed [15:0] in_q,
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
    input signed [33:0] v;
    begin
      if (v > 34'sd32767) sat16 = 16'sd32767;
      else if (v < -34'sd32768) sat16 = -16'sd32768;
      else sat16 = v[15:0];
    end
  endfunction

  reg  [31:0] phase;
  wire [31:0] ph_sin = phase;
  wire [31:0] ph_cos = phase + 32'h40000000;
  wire [1:0] qs = ph_sin[31:30];
  wire [8:0] is = {1'b0, ph_sin[29:22]};
  wire [7:0] fs = ph_sin[21:14];
  wire [8:0] i0s = qs[0] ? (9'd255 - is) : is;
  wire [7:0] frs = qs[0] ? (8'd255 - fs) : fs;
  wire       ngs = qs[1];
  wire [1:0] qc = ph_cos[31:30];
  wire [8:0] ic = {1'b0, ph_cos[29:22]};
  wire [7:0] fc = ph_cos[21:14];
  wire [8:0] i0c = qc[0] ? (9'd255 - ic) : ic;
  wire [7:0] frc = qc[0] ? (8'd255 - fc) : fc;
  wire       ngc = qc[1];

  // S0a: phase index extraction
  reg        v0a;
  reg [8:0]  i0s_a, i0c_a;
  reg [7:0]  frs_a, frc_a;
  reg        ngs_a0, ngc_a0;
  reg signed [15:0] ia_s, qa_s;
  // S0: ROM lookups
  reg        v0;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] t0s0, t1s0, t0c0, t1c0;
  reg signed [15:0] i0, q0;
  reg [7:0]  frs0, frc0;
  reg        ngs0, ngc0;
  // S1: differences and registered multiply operands
  reg        v1;
  reg signed [16:0] ds1, dc1;
  reg [8:0]  frs1, frc1;
  reg signed [15:0] t0s1, t0c1, i1, q1;
  reg        ngs1, ngc1;
  // S2: interpolated products (DSP output registers)
  reg        v2;
  reg signed [26:0] ps2, pc2;
  reg signed [15:0] t0s2, t0c2, i2, q2;
  reg        ngs2, ngc2;
  // S3a: interpolated magnitude (add)
  reg        v3a;
  reg signed [16:0] sv_a, cv_a;
  reg        ngs_a, ngc_a;
  reg signed [15:0] i3a, q3a;
  // S3b: quadrant sign
  reg        v3;
  (* DONT_TOUCH = "TRUE" *) reg signed [15:0] sin_r, cos_r;
  reg signed [15:0] i3, q3;
  // S4a: operand copy registers (absorbed into the DSP input registers)
  reg        v3b;
  reg signed [15:0] sin_b, cos_b, ib, qb;
  // S4: complex multiply products
  reg        v4;
  reg signed [32:0] p_ii, p_qi, p_iq, p_qq;
  // S5: sums
  reg        v5;
  reg signed [33:0] sum_i_s, sum_q_s;

  wire signed [16:0] sv_w = t0s2 + (ps2 >>> 8);
  wire signed [16:0] cv_w = t0c2 + (pc2 >>> 8);

  always @(posedge clk) begin
    if (rst) begin
      phase <= 32'd0;
      v0a <= 0; i0s_a <= 0; i0c_a <= 0; frs_a <= 0; frc_a <= 0; ngs_a0 <= 0; ngc_a0 <= 0;
      ia_s <= 0; qa_s <= 0;
      v0 <= 0; t0s0 <= 0; t1s0 <= 0; t0c0 <= 0; t1c0 <= 0; i0 <= 0; q0 <= 0;
      frs0 <= 0; frc0 <= 0; ngs0 <= 0; ngc0 <= 0;
      v1 <= 0; ds1 <= 0; dc1 <= 0; frs1 <= 0; frc1 <= 0;
      t0s1 <= 0; t0c1 <= 0; i1 <= 0; q1 <= 0; ngs1 <= 0; ngc1 <= 0;
      v2 <= 0; ps2 <= 0; pc2 <= 0; t0s2 <= 0; t0c2 <= 0; i2 <= 0; q2 <= 0;
      ngs2 <= 0; ngc2 <= 0;
      v3a <= 0; sv_a <= 0; cv_a <= 0; ngs_a <= 0; ngc_a <= 0; i3a <= 0; q3a <= 0;
      v3 <= 0; sin_r <= 0; cos_r <= 0; i3 <= 0; q3 <= 0;
      v3b <= 0; sin_b <= 0; cos_b <= 0; ib <= 0; qb <= 0;
      v4 <= 0; p_ii <= 0; p_qi <= 0; p_iq <= 0; p_qq <= 0;
      v5 <= 0; sum_i_s <= 0; sum_q_s <= 0;
      out_valid <= 0; out_i <= 0; out_q <= 0;
    end else begin
      // S0a: phase + index extraction
      v0a <= in_valid;
      if (in_valid) phase <= phase + ftw;
      i0s_a <= i0s; i0c_a <= i0c;
      frs_a <= frs; frc_a <= frc; ngs_a0 <= ngs; ngc_a0 <= ngc;
      ia_s <= in_i; qa_s <= in_q;
      // S0: ROM lookups
      v0 <= v0a;
      t0s0 <= sin_q15(i0s_a); t1s0 <= sin_q15(i0s_a + 9'd1);
      t0c0 <= sin_q15(i0c_a); t1c0 <= sin_q15(i0c_a + 9'd1);
      frs0 <= frs_a; frc0 <= frc_a; ngs0 <= ngs_a0; ngc0 <= ngc_a0;
      i0 <= ia_s; q0 <= qa_s;
      // S1: differences + operands
      v1 <= v0;
      ds1 <= t1s0 - t0s0; dc1 <= t1c0 - t0c0;
      frs1 <= {1'b0, frs0}; frc1 <= {1'b0, frc0};
      t0s1 <= t0s0; t0c1 <= t0c0; ngs1 <= ngs0; ngc1 <= ngc0; i1 <= i0; q1 <= q0;
      // S2: interpolate
      v2 <= v1;
      ps2 <= ds1 * $signed(frs1);
      pc2 <= dc1 * $signed(frc1);
      t0s2 <= t0s1; t0c2 <= t0c1; ngs2 <= ngs1; ngc2 <= ngc1; i2 <= i1; q2 <= q1;
      // S3a: add
      v3a <= v2;
      sv_a <= sv_w; cv_a <= cv_w; ngs_a <= ngs2; ngc_a <= ngc2;
      i3a <= i2; q3a <= q2;
      // S3b: sign
      v3 <= v3a;
      sin_r <= ngs_a ? -sv_a[15:0] : sv_a[15:0];
      cos_r <= ngc_a ? -cv_a[15:0] : cv_a[15:0];
      i3 <= i3a; q3 <= q3a;
      // S3b: copy operands (keeps the add/sign logic out of the DSP BREG)
      v3b <= v3;
      sin_b <= sin_r; cos_b <= cos_r; ib <= i3; qb <= q3;
      // S4: complex multiply
      v4 <= v3b;
      p_ii <= $signed(ib) * $signed(cos_b);
      p_qi <= $signed(qb) * $signed(sin_b);
      p_iq <= $signed(ib) * $signed(sin_b);
      p_qq <= $signed(qb) * $signed(cos_b);
      // S5: sums
      v5 <= v4;
      sum_i_s <= $signed(p_ii) + $signed(p_qi);
      sum_q_s <= $signed(p_qq) - $signed(p_iq);
      // S6: scale and saturate
      out_valid <= v5;
      out_i <= sat16(sum_i_s >>> 15);
      out_q <= sat16(sum_q_s >>> 15);
    end
  end

endmodule
