`timescale 1ns/1ps
module tb_tx_alamouti;
  reg clk=0, rst=1, start=0, done=0;
  always #5 clk = !clk;
  reg [3:0] we=0, rate;
  reg [8:0] addr;
  reg [31:0] data;
  reg [6:0] seed;
  reg [11:0] len;
  wire busy, push;
  wire [48:0] word;
  wire [15:0] completed;
  integer cycle=0;
  always @(posedge clk) cycle <= cycle+1;
  wire full = cycle%13 < 3 || cycle%701 < 180;
  ofdm_tx_alamouti dut (
    .clk(clk), .rst(rst), .clear_cnt_pulse(1'b0),
    .bram_we(we), .bram_waddr(addr), .bram_wdata(data),
    .tx_start_pulse(start), .tx_rate_code(rate), .tx_scram_seed(seed),
    .tx_gain_q10(12'd1024), .tx_psdu_len(len), .tx_done_tog_lclk(done),
    .out_fifo_wr_full(full), .out_fifo_wr_en(push), .out_fifo_wr_data(word),
    .tx_busy(busy), .tx_pkt_done_cnt(completed)
  );

  integer fd, count, n, j, packet, lane, errors, peak, delta;
  integer expected [0:3];
  initial begin
    fd=$fopen("vectors.txt","r");
    if (!fd) $fatal(1,"missing Octave reference");
    repeat (8) @(negedge clk);
    rst=0;
    for (packet=1;packet<=9;packet=packet+1) begin
      if ($fscanf(fd,"%d %d %d %d",len,rate,seed,count)!=4) $fatal(1,"metadata");
      for (j=0;j<(len+3)/4;j=j+1) begin
        we=15;
        addr=j;
        if ($fscanf(fd,"%h",data)!=1) $fatal(1,"mailbox");
        @(negedge clk);
      end
      we=0;
      start=1;
      @(negedge clk);
      start=0;
      n=0;
      peak=0;
      errors=0;
      while (n<count) begin
        @(posedge clk);
        if (!busy || (push && full)) $fatal(1,"handshake");
        if (push) begin
          if (^word === 1'bx || word[48] !== (n==count-1)) $fatal(1,"invalid pair %d",n);
          if ($fscanf(fd,"%d %d %d %d",expected[0],expected[1],expected[2],expected[3])!=4)
            $fatal(1,"reference truncated");
          for (lane=0;lane<4;lane=lane+1) begin
            delta=$signed(word[47-12*lane -: 12])-expected[lane];
            if (delta<0) delta=-delta;
            if (delta>peak) peak=delta;
            if (delta>1) begin
              if (errors<3) $display("pair=%d lane=%d ref=%d got=%d",n,lane,expected[lane],$signed(word[47-12*lane -: 12]));
              errors=errors+1;
            end
          end
          n=n+1;
        end
      end
      repeat (10) begin
        @(negedge clk);
        if (!busy || push) $fatal(1,"premature completion or extra output");
      end
      done=!done;
      repeat (6) @(negedge clk);
      if (busy || completed!==packet) $fatal(1,"drain count");
      $display("case %0d pairs=%0d peak_error=%0d errors=%0d",packet,n,peak,errors);
      if (errors) $fatal(1,"waveform mismatch");
    end
    $display("PASS: Alamouti TX 9/9");
    $finish;
  end
  initial #10000000 $fatal(1,"timeout");
endmodule
