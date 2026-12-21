`timescale 1ns/1ps
`include "CACHE_PROPS.svh"
// M-mode の範囲外フェッチが MSHR を占有せず、後続の DRAM フェッチが完了すること。
module ICacheFaultTest;
  import COMMON_PARAMS::*;
  import HART_DEFS::*;
  import CACHE_PROPS::*;
  bit clock, reset = 1;
  always #5 clock = !clock;
  itlb_if tlb();
  mm_icache_if #(NUM_OF_REQ_FROM_ICACHE_TO_MM, NUM_OF_RES_FROM_MM_TO_ICACHE) im();
  mm_dcache_if #(NUM_OF_REQ_FROM_DCACHE_TO_MM, NUM_OF_RES_FROM_MM_TO_DCACHE) dm();
  icache_req_t req[NUM_OF_REQ_TO_ICACHE];
  icache_req_t stimulus;
  always_ff @(posedge clock) req[0] <= stimulus;
  icache_res_t res[NUM_OF_RES_FROM_ICACHE];
  cache_req64_t dr[NUM_OF_REQ_TO_DCACHE];
  logic stall;
  assign tlb.stall_req_to_itlb = 0;
  // ITLB ヒットを 1 クロック後に返す。FPGA ではこの応答も TMB 経由で再発行する。
  for (genvar i=0; i<NUM_OF_RES_FROM_ITLB; i++) begin
    always_ff @(posedge clock) begin
      tlb.res[i] <= '{default:'0, valid:!reset && tlb.req[i].valid,
          id:tlb.req[i].id, generation:tlb.req[i].generation,
          vaddr:tlb.req[i].vaddr, paddr:32'h800032c0, pma_type:PMA_MEMORY,
          is_page_fault:tlb.req[i].vaddr[12], pte_a:1, pte_d:1};
    end
  end
  assign im.ready = 1;
  assign dm.ready = 1;
  assign dm.res = '{default:'0};
  assign dr = '{default:'0};
  CacheSubsystem #(.icache_req_t(icache_req_t), .icache_res_t(icache_res_t)) dut (
      .cache_test('0), .test_rdata(),
      .clock, .reset, .itlb_port(tlb), .mm_icache_port(im), .mm_dcache_port(dm),
      .req_to_icache(req), .res_from_icache(res), .req_to_dcache(dr),
      .stall_req_to_icache(stall), .invalidate_icache(1'b0), .invalidate_dcache(1'b0),
      .invalidate_l2cache(1'b0));

  always @(posedge clock) begin
    im.res <= '{default:'0};
    for (int i=0; i<NUM_OF_REQ_FROM_ICACHE_TO_MM; i++) begin
      if (!reset && im.req[i].valid) begin
        if (im.req[i].paddr_mig_aligned[31:5] != 27'(32'h800032c0 >> 5))
          $fatal(1, "unexpected memory request %h", im.req[i].paddr_mig_aligned);
        im.res[0] <= '{valid:1, id:im.req[i].id, id_sub:im.req[i].id_sub,
                       paddr_mig_aligned:im.req[i].paddr_mig_aligned, data:'1};
      end
    end
  end

  task automatic fetch(input logic [31:0] addr, input bit fault, input bit translated = 0, input bit pf = 0);
    while (stall) @(negedge clock);
    stimulus = '{default:'0, valid:1, id:3, generation:1, paddr_valid:!translated,
               req_policy:READ_DOUBLE_WORD, cb_req_type:READ_REQ_FROM_UPPER,
               vaddr_db_aligned:VADDR_WIDTH'(addr), paddr_db_aligned:addr};
    @(negedge clock);
    stimulus = '0;
    while (!res[0].valid) @(negedge clock);
    if (res[0].id != 3 || res[0].generation != 1 || res[0].is_page_fault != pf ||
        res[0].is_access_fault != fault || (!pf && res[0].data != (fault ? '0 : '1)))
      $fatal(1, "bad fetch response for %h", addr);
    @(negedge clock);
  endtask

  // DCache の書き戻し候補を直列探索の結果と比較する。各ビットが
  // 先頭になるケースと複数候補の取り出し、空集合を含む。
  localparam int BLOCKS = DCACHE_CL_SIZE / 8;
  localparam int N = NUM_OF_DCACHE_MSHR * BLOCKS;
  task automatic check_wb(input logic [N-1:0] mask);
    logic [$clog2(N):0] pick;
    cache_req64_t wb;
    for (int i = 0; i < N; i++) begin
      if (mask[i]) begin
        pick = dut.dcache.pick_block(mask);
        wb = dut.dcache.writeback_read(pick, 32'h8000_0000);
        if (pick !== {1'b1, $clog2(N)'(i)} || !wb.valid ||
            wb.id != req_id_t'(i / BLOCKS) || wb.cb_req_type != READ_WRITE_BACK ||
            wb.addr_db_aligned != CACHE_ADDR_WIDTH'(32'h8000_0000) + CACHE_ADDR_WIDTH'(int'(i % BLOCKS)) * 8)
          $fatal(1, "writeback selection mismatch mask=%h index=%d", mask, i);
        mask[i] = 0;
      end
    end
    if (dut.dcache.pick_block(mask) !== '0) $fatal(1, "empty writeback mask");
  endtask

  initial begin
    check_wb('1);
    repeat (256) check_wb(N'($urandom));
    stimulus = '0;
    repeat(5) @(negedge clock);
    reset = 0;
    fetch(32'h20, 1);
    fetch(32'h10000000, 1);
    fetch(32'h83f00000, 1);
    fetch(32'h400002c0, 0, 1);
    fetch(32'h400012c0, 0, 1, 1);
    fetch(32'h400002c0, 0, 1);
    fetch(32'h800032c0, 0);
    fetch(32'h800032c8, 0);
    $display("ICacheFaultTest PASS");
    $finish;
  end
  initial #10000 $fatal(1, "fetch timeout");
endmodule
