`timescale 1ns/1ps
module tb_tx_mimo_slot;
  reg clk=0, lclk=0, reset=1;
  always #5 clk=!clk;
  always #50 lclk=!lclk;
  reg [1:0] phase=0;
  always @(posedge lclk) phase<=phase+1'b1;
  reg [11:0] aw, ar;
  reg [31:0] w;
  reg [3:0] strb;
  reg av=0,wv=0,rv=0,br=0,rr=0;
  wire aready,wready,rready,bvalid,rvalid;
  wire [31:0] r;
  wire [63:0] dac;
  localparam [63:0] RAW=64'h1234abcd9876ef32;
  user_slot_ofdm_tx_mimo dut(
    .s_axi_aclk(clk),.s_axi_aresetn(!reset),.l_clk(lclk),.l_rst(reset),
    .s_axi_awaddr(aw),.s_axi_awvalid(av),.s_axi_awready(aready),
    .s_axi_wdata(w),.s_axi_wvalid(wv),.s_axi_wready(wready),.s_axi_wstrb(strb),
    .s_axi_bvalid(bvalid),.s_axi_bready(br),.s_axi_bresp(),
    .s_axi_araddr(ar),.s_axi_arvalid(rv),.s_axi_arready(rready),
    .s_axi_rvalid(rvalid),.s_axi_rready(rr),.s_axi_rdata(r),.s_axi_rresp(),
    .raw_i0(RAW[63:48]),.raw_q0(RAW[47:32]),.raw_i1(RAW[31:16]),.raw_q1(RAW[15:0]),
    .dac_i0(dac[63:48]),.dac_q0(dac[47:32]),.dac_i1(dac[31:16]),.dac_q1(dac[15:0]),
    .sample_tick(phase==0)
  );

  task automatic write(input [11:0] a,input [31:0] d,input [3:0] s);
    begin
      @(negedge clk); aw=a; w=d; strb=s;
      fork
        begin
          if (a[2]) repeat(2) @(negedge clk);
          av=1; do @(posedge clk); while(!aready);
          @(negedge clk); av=0;
        end
        begin
          if (!a[2]) repeat(2) @(negedge clk);
          wv=1; do @(posedge clk); while(!wready);
          @(negedge clk); wv=0;
        end
      join
      wait(bvalid); repeat(2) @(negedge clk);
      br=1; @(negedge clk); br=0;
    end
  endtask
  task automatic check(input [11:0] a,input [31:0] expected);
    begin
      @(negedge clk); ar=a; rv=1;
      do @(posedge clk); while(!rready);
      @(negedge clk); rv=0;
      wait(rvalid); repeat(2) @(negedge clk);
      if (r!==expected) $fatal(1,"CSR %h got %h expected %h",a,r,expected);
      rr=1; @(negedge clk); rr=0;
    end
  endtask

  reg [31:0] video [0:287];
  integer gap_ticks=0;
  integer j,fd,n=0,cycles=0,last=-1;
  reg [63:0] ref_word;
  always @(posedge lclk) begin
    cycles=cycles+1;
    if (n==31376 && phase==0) gap_ticks=gap_ticks+1;
    if (dut.valid && !reset) begin
      if (last>=0 && cycles-last!=4) $fatal(1,"sample discontinuity");
      last=cycles;
      ref_word=dut.iq;
      #1;
      if (dac!==ref_word || ^dac===1'bx) $fatal(1,"misaligned DAC lanes");
      $fdisplay(fd,"%d %d %d %d",$signed(dac[63:52]),$signed(dac[47:36]),
                $signed(dac[31:20]),$signed(dac[15:4]));
      n=n+1;
    end
  end
  initial begin
    fd=$fopen("slot.txt","w");
    $readmemh("video.mem",video);
    repeat(10) @(negedge lclk); reset=0;
    repeat(10) @(negedge lclk);
    check('h000,'h44464531); check('h004,'h00060004);
    if (dac!==RAW) $fatal(1,"raw bypass");
    write('h090,'h04005d2f,15);
    check('h098,8);
    write('h098,8,1);
    check('h098,0);
    write('h0a0,'h02000000,12); check('h0a0,'h02000400);
    for(j=0;j<288;j=j+1) write('h800+4*j,video[j],15);
    write('h094,'h00800480,15);
    write('h090,'h04005d2f,15);
    check('h090,'h04005d2d); check('h098,1);
    write('h800,0,15); check('h098,9);
    wait(!dut.busy);
    check('h098,'h10008);
    if(n!=31376 || gap_ticks!=128 || dac!==0) $fatal(1,"gap or length ticks=%d n=%d dac=%h",gap_ticks,n,dac);
    $fclose(fd);
    write('h090,0,1);
    repeat(8) @(negedge lclk);
    if (dac!==RAW) $fatal(1,"restore DMA");
    $display("PASS: TX slot mailbox, gap, playback, busy protection and bypass");
    $finish;
  end
  initial #15000000 $fatal(1,"slot timeout");
endmodule
