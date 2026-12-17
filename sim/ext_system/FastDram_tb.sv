`timescale 1ns / 1ps
// EXTERNAL_DELAY 未定義時は連続する要求も 1 サイクルで応答する。
module FastDram_tb;
  logic clk = 0, rst = 1;
  always #5 clk = !clk;
  logic aw, w, ar, awready, wready, arready, bvalid, rvalid, last;
  logic [3:0] write_id, read_id, bid, rid;
  logic [63:0] data, result;
  logic [1:0] bresp, rresp;
  AxiMemModel #(.MEM_BYTES(1024), .HEX_FILE(""), .LATENCY(100)) dut (
      .aclk(clk), .arst(rst),
      .s_axi_awid(write_id), .s_axi_awaddr({25'b0, write_id, 3'b0}), .s_axi_awlen('0),
      .s_axi_awvalid(aw), .s_axi_awready(awready),
      .s_axi_wdata(data), .s_axi_wstrb('1), .s_axi_wlast(1'b1),
      .s_axi_wvalid(w), .s_axi_wready(wready),
      .s_axi_bid(bid), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1), .s_axi_bresp(bresp),
      .s_axi_arid(read_id), .s_axi_araddr({25'b0, read_id, 3'b0}), .s_axi_arlen('0),
      .s_axi_arvalid(ar), .s_axi_arready(arready),
      .s_axi_rid(rid), .s_axi_rdata(result), .s_axi_rlast(last),
      .s_axi_rvalid(rvalid), .s_axi_rready(1'b1), .s_axi_rresp(rresp)
  );

  initial begin
    aw = 0;
    w = 0;
    ar = 0;
    repeat (3) @(negedge clk);
    rst = 0;
    // AW0 AW1  -   -   -   -   -
    //  -   W0  W1  -   -   -   -
    //  -   -   B0  B1  -   -   -
    //  -   -   -   -  AR0 AR1  -
    //  -   -   -   -   -   R0  R1
    for (int i = 0; i < 8; i++) begin
      aw = i < 2;
      write_id = 4'(i);
      w = i == 1 || i == 2;
      data = 64'h100 + 64'(i);
      ar = i == 4 || i == 5;
      read_id = 4'(i-4);
      @(posedge clk);
      if ((aw && !awready) || (w && !wready) || (ar && !arready)) $fatal(1, "unexpected stall");
      if (bvalid != (i == 2 || i == 3) || (bvalid && (bid != 4'(i-2) || bresp != 0)))
        $fatal(1, "B mismatch at %0d", i);
      if (rvalid != (i == 5 || i == 6) ||
          (rvalid && (rid != 4'(i-5) || result != 64'hfc + 64'(i) || !last || rresp != 0)))
        $fatal(1, "R mismatch at %0d", i);
      @(negedge clk);
    end
    $display("PASS fast DRAM R/B latency = 1 aclk");
    $finish;
  end
endmodule
