`timescale 1ns/1ps
module tb_tx_pair_dac;
  reg clk=0, l_clk=0, rst=1, start=0;
  always #5 clk=!clk;
  always #50 l_clk=!l_clk;
  reg [1:0] phase=0;
  always @(posedge l_clk) phase <= phase+1'b1;
  wire tick=phase==0; // 2.5 MSPS
  wire busy, valid, underrun;
  wire [63:0] iq;
  wire [1:0] clips;
  reg [3:0] we=0;
  reg [8:0] addr;
  reg [31:0] data;
  reg [31:0] video [0:287];
  integer fd;
  wire [15:0] completed;
  integer packet=0;
  ofdm_tx_mimo dut (
    .clk(clk), .rst(rst), .clear_cnt_pulse(1'b0), .bram_we(we),
    .bram_waddr(addr), .bram_wdata(data), .tx_start_pulse(start),
    .tx_rate_code(4'hb), .tx_scram_seed(7'd93), .tx_gain_q10(12'd1024),
    .tx_psdu_len(12'd1152),
    .tx_busy(busy), .tx_pkt_done_cnt(completed),
    .l_clk(l_clk), .l_rst(rst), .sample_tick(tick), .gap_samples(12'd128),
    .gain0_q10(11'd1024), .gain1_q10(11'd512),
    .clip_en(packet==2), .clip_thresh(16'd12000),
    .valid(valid), .dac_iq(iq), .clip_hit(clips),
    .underrun(underrun)
  );
  reg [48:0] queue [0:62751];
  integer sent=0, received=0, previous=-1, cycles=0, clip_count=0;
  reg [48:0] expected;
  always @(posedge clk) if (dut.push) begin
    queue[sent]=dut.word;
    sent=sent+1;
  end
  always @(posedge l_clk) if (!rst) begin
    cycles=cycles+1;
    if (underrun) $fatal(1,"FIFO underrun");
    if (valid) begin
      if (received>=sent || ^iq===1'bx) $fatal(1,"invalid DAC pair");
      if (previous>=0 && cycles-previous!=4) $fatal(1,"sample gap");
      $fdisplay(fd,"%d %d %d %d",$signed(iq[63:52]),$signed(iq[47:36]),
                $signed(iq[31:20]),$signed(iq[15:4]));
      expected=queue[received];
      if (packet==1 && iq!=={expected[47:36],4'b0,expected[35:24],4'b0,
                              expected[23],expected[23:12],3'b0,expected[11],expected[11:0],3'b0})
        $fatal(1,"gain or pairing mismatch at %d",received);
      if (packet==2 && |clips) clip_count=clip_count+1;
      received=received+1;
      previous=expected[48] ? -1 : cycles;
    end else if (iq!==0) $fatal(1,"nonzero idle output");
  end
  integer j;
  initial begin
    $readmemh("video.mem",video);
    fd=$fopen("dac.txt","w");
    if (!fd) $fatal(1,"cannot write DAC capture");
    repeat(8) @(negedge l_clk);
    rst=0;
    for (j=0;j<288;j=j+1) begin
      @(negedge clk);
      we=15; addr=j; data=video[j];
    end
    @(negedge clk);
    we=0;
    for (packet=1;packet<=2;packet=packet+1) begin
      start=1;
      @(negedge clk);
      start=0;
      wait(!busy);
      @(negedge clk);
      if (completed!==packet || sent!=31376*packet || received!=sent || previous!=-1)
        $fatal(1,"packet %d sent=%d received=%d",packet,sent,received);
    end
    $fclose(fd);
    if (!clip_count) $fatal(1,"CFR not exercised");
    $display("PASS: paired DAC %0d samples, %0d clipped pairs", received,clip_count);
    $finish;
  end
  initial #30000000 $fatal(1,"timeout");
endmodule
