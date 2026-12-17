`timescale 1ns / 1ps
module BlockingL2_tb;
  logic aclk, arst;
  logic [3:0] s_awid, s_arid;
  logic [31:0] s_awaddr, s_araddr;
  logic [7:0] s_awlen, s_arlen;
  logic s_awvalid, s_arvalid;
  logic s_awready, s_arready;
  logic [63:0] s_wdata;
  logic [7:0] s_wstrb;
  logic s_wlast, s_wvalid;
  logic s_wready;
  logic [3:0] s_bid, s_rid;
  logic [1:0] s_bresp, s_rresp;
  logic s_bvalid, s_rvalid, s_rlast;
  logic [63:0] s_rdata;
  logic s_bready, s_rready;

  logic [3:0] m_awid, m_arid;
  logic [31:0] m_awaddr, m_araddr;
  logic [7:0] m_awlen, m_arlen;
  logic m_awvalid, m_arvalid;
  logic m_awready, m_arready;
  logic [63:0] m_wdata;
  logic [7:0] m_wstrb;
  logic m_wlast, m_wvalid;
  logic m_wready;
  logic [3:0] m_bid, m_rid;
  logic [1:0] m_bresp, m_rresp;
  logic m_bvalid, m_rvalid, m_rlast;
  logic [63:0] m_rdata;
  logic m_bready, m_rready;

  logic hit_event, miss_event;

  BlockingL2 #(.LINES(4), .FB_BASE(32'h300)) dut (.*);
  AxiMemModel #(.MEM_BYTES(1024), .HEX_FILE("")) dram (
      .aclk, .arst,
      .s_axi_awid(m_awid),
      .s_axi_arid(m_arid),
      .s_axi_awaddr(m_awaddr),
      .s_axi_araddr(m_araddr),
      .s_axi_awlen(m_awlen),
      .s_axi_arlen(m_arlen),
      .s_axi_awvalid(m_awvalid),
      .s_axi_arvalid(m_arvalid),
      .s_axi_awready(m_awready),
      .s_axi_arready(m_arready),
      .s_axi_wdata(m_wdata),
      .s_axi_wstrb(m_wstrb),
      .s_axi_wlast(m_wlast),
      .s_axi_wvalid(m_wvalid),
      .s_axi_wready(m_wready),
      .s_axi_bid(m_bid),
      .s_axi_rid(m_rid),
      .s_axi_bresp(m_bresp),
      .s_axi_rresp(m_rresp),
      .s_axi_bvalid(m_bvalid),
      .s_axi_rvalid(m_rvalid),
      .s_axi_rlast(m_rlast),
      .s_axi_rdata(m_rdata),
      .s_axi_bready(m_bready),
      .s_axi_rready(m_rready)
  );
  always #5 aclk = !aclk;
  int cycle, hits, misses, reads, start_r, start_b;
  bit waiting_r, waiting_b;
  always @(posedge aclk) begin
    cycle++;
    if (cycle > 4000) $fatal(1, "timeout");
    if (hit_event) hits++;
    if (miss_event) misses++;
    if (m_arvalid && m_arready) begin
      start_r = cycle;
      waiting_r = 1;
      reads++;
    end
    if (waiting_r && m_rvalid) begin
      if (cycle - start_r != 100) $fatal(1, "DRAM read latency %0d", cycle-start_r);
      waiting_r = 0;
    end
    if (m_wvalid && m_wready && m_wlast) begin
      start_b = cycle;
      waiting_b = 1;
    end
    if (waiting_b && m_bvalid) begin
      if (cycle - start_b != 100) $fatal(1, "DRAM write latency %0d", cycle-start_b);
      waiting_b = 0;
    end
  end

  logic [63:0] expected[128];
  task automatic write_burst(input int addr, count, input logic [63:0] data,
                             input logic [7:0] mask);
    s_awaddr = addr;
    s_awid = 3;
    s_awlen = 8'(count-1);
    s_awvalid = 1;
    do @(posedge aclk); while (!s_awready);
    @(negedge aclk);
    s_awvalid = 0;
    for (int i = 0; i < count; i++) begin
      s_wdata = data + 64'(i);
      s_wstrb = mask;
      s_wlast = i == count-1;
      s_wvalid = 1;
      do @(posedge aclk); while (!s_wready);
      for (int b = 0; b < 8; b++)
        if (mask[b]) expected[addr/8+i][8*b+:8] = s_wdata[8*b+:8];
      @(negedge aclk);
    end
    s_wvalid = 0;
    while (!s_bvalid) begin
      if (s_arready || s_awready) $fatal(1, "request accepted during write");
      @(negedge aclk);
    end
    repeat (3) @(negedge aclk);
    if (!s_bvalid || s_bresp != 0 || s_bid != 3) $fatal(1, "bad write response");
    s_bready = 1;
    @(negedge aclk);
    s_bready = 0;
  endtask

  // 134 = 30 lookup + 100 DRAM + 3 remaining beats + 1 registered reply.
  task automatic read_burst(input int addr, count, latency);
    int start, before_reads;
    before_reads = reads;
    s_araddr = addr;
    s_arid = 5;
    s_arlen = 8'(count-1);
    s_arvalid = 1;
    do @(posedge aclk); while (!s_arready);
    @(negedge aclk);
    start = cycle;
    s_arvalid = 0;
    while (!s_rvalid) begin
      if (s_arready || s_awready) $fatal(1, "request accepted during read");
      @(negedge aclk);
    end
    if (cycle + 1 - start != latency) $fatal(1, "addr=%h latency=%0d expected=%0d", addr, cycle+1-start, latency);
    if (reads - before_reads != int'(latency != 30)) $fatal(1, "wrong DRAM request count");
    for (int i = 0; i < count; i++) begin
      repeat (3) begin
        if (!s_rvalid || s_rid != 5 || s_rresp != 0 || s_rlast != (i == count-1) ||
            s_rdata !== expected[addr/8+i] || s_arready || s_awready)
          $fatal(1, "invalid or unstable read at %h beat %0d", addr, i);
        @(negedge aclk);
      end
      s_rready = 1;
      @(negedge aclk);
      s_rready = 0;
    end
  endtask

  initial begin
    aclk = 0;
    arst = 1;
    s_awvalid = 0;
    s_wvalid = 0;
    s_arvalid = 0;
    s_rready = 0;
    s_bready = 0;
    repeat (3) @(negedge aclk);
    arst = 0;
    write_burst(0, 4, 64'h1122334455667788, '1);
    write_burst(32, 4, 64'hdd00, '1);
    read_burst(8, 1, 134);
    read_burst(32, 4, 134);  // two live lines sharing one mask
    read_burst(0, 4, 30);
    read_burst(16, 2, 30);
    read_burst(24, 2, 101);  // crosses a line, bypass
    write_burst(8, 1, 64'hdeadbeef, 8'h05);
    read_burst(32, 4, 30);   // invalidating a neighbor must preserve this line
    read_burst(0, 4, 134);
    read_burst(8, 1, 30);
    write_burst(128, 4, 64'hff00, '1);
    read_burst(0, 1, 30);    // different tag at same index
    read_burst(128, 4, 134);
    read_burst(0, 1, 134);
    write_burst('h300, 1, 64'h1234, '1);
    read_burst('h300, 1, 101);
    read_burst('h300, 1, 101);
    arst = 1;
    repeat (2) @(negedge aclk);
    arst = 0;
    read_burst(0, 1, 134);
    if (hits != 5 || misses != 6 || reads != 9) $fatal(1, "bad counters");
    $display("PASS L2 hit=30 DRAM=100 miss=134 bypass=101 hits=%0d misses=%0d", hits, misses);
    $finish;
  end
endmodule
