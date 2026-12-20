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
  assign tlb.res = '{default:'0};
  assign im.ready = 1;
  assign dm.ready = 1;
  assign dm.res = '{default:'0};
  assign dr = '{default:'0};
  CacheSubsystem #(.icache_req_t(icache_req_t), .icache_res_t(icache_res_t)) dut (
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

  task automatic fetch(input logic [31:0] addr, input bit fault);
    while (stall) @(negedge clock);
    stimulus = '{default:'0, valid:1, id:3, generation:1, paddr_valid:1,
               req_policy:READ_DOUBLE_WORD, cb_req_type:READ_REQ_FROM_UPPER,
               vaddr_db_aligned:VADDR_WIDTH'(addr), paddr_db_aligned:addr};
    @(negedge clock);
    stimulus = '0;
    while (!res[0].valid) @(negedge clock);
    if (res[0].id != 3 || res[0].generation != 1 || res[0].is_page_fault ||
        res[0].is_access_fault != fault || res[0].data != (fault ? '0 : '1))
      $fatal(1, "bad fetch response for %h", addr);
    @(negedge clock);
  endtask

  initial begin
    stimulus = '0;
    repeat(5) @(negedge clock);
    reset = 0;
    fetch(32'h20, 1);
    fetch(32'h10000000, 1);
    fetch(32'h83f00000, 1);
    fetch(32'h800032c0, 0);
    fetch(32'h800032c8, 0);
    $display("ICacheFaultTest PASS");
    $finish;
  end
  initial #10000 $fatal(1, "fetch timeout");
endmodule
