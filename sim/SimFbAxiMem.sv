`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "MemoryLayout.svh"

// [2026-12-19] シミュレーション用: FbAxiBridgeの先にあるPSのDDR(フレームバッファの領域だけ)のモデル.
// 1beat(8B)のAXIアクセスだけを受け付け,数サイクル遅らせて応答する.
module SimFbAxiMem
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    // FbAxiBridgeのAXI_BASE_ADDRと合わせる.
    parameter longint unsigned AXI_BASE_ADDR = 64'h1000_0000,
    parameter int unsigned LATENCY = 3
) (
    input logic clock,
    input logic reset,
    input axi_req64_t req,
    output axi_res64_t res
);
  localparam int unsigned WORDS = int'(MemoryLayout::FB_SIZE / 8);
  localparam longint unsigned FB_AXI_ADDR = MemoryLayout::FB_BASE - DRAM_BASE + AXI_BASE_ADDR;

  logic [63:0] mem[WORDS];
  initial for (int unsigned i = 0; i < WORDS; i++) mem[i] = '0;

  // [2026-12-20] 範囲外は0にする (always_comb の中でも呼ばれるため). 範囲外の要求は受け付けたときに止める.
  function automatic logic in_fb(input logic [48:0] addr);
    return 64'(addr) >= FB_AXI_ADDR && 64'(addr) - FB_AXI_ADDR < MemoryLayout::FB_SIZE;
  endfunction
  function automatic int unsigned word_idx(input logic [48:0] addr);
    return in_fb(addr) ? int'((64'(addr) - FB_AXI_ADDR) >> 3) : 0;
  endfunction

  logic aw_got, w_got;
  logic [48:0] aw_addr;
  logic [63:0] w_data;
  logic [7:0] w_strb;
  logic ar_got;
  logic [48:0] ar_addr;
  int unsigned w_wait, r_wait;

  always_comb begin
    res = '{default: 0};
    res.awready = !aw_got;
    res.wready = !w_got;
    res.arready = !ar_got;
    res.bvalid = aw_got && w_got && w_wait == 0;
    res.rvalid = ar_got && r_wait == 0;
    res.rlast = 1;
    res.rdata = ar_got ? mem[word_idx(ar_addr)] : '0;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      aw_got <= 0;
      w_got <= 0;
      ar_got <= 0;
      w_wait <= 0;
      r_wait <= 0;
    end else begin
      if (req.awvalid && res.awready) begin
        if (!in_fb(req.awaddr)) $fatal(1, "[SimFbAxiMem.sv] write out of framebuffer: %h", req.awaddr);
        aw_got <= 1;
        aw_addr <= req.awaddr;
        w_wait <= LATENCY;
      end
      if (req.wvalid && res.wready) begin
        w_got <= 1;
        w_data <= req.wdata;
        w_strb <= req.wstrb;
      end
      if (aw_got && w_got && w_wait != 0) w_wait <= w_wait - 1;
      if (res.bvalid && req.bready) begin
        for (int b = 0; b < 8; b++)
          if (w_strb[b]) mem[word_idx(aw_addr)][8*b+:8] <= w_data[8*b+:8];
        aw_got <= 0;
        w_got <= 0;
      end

      if (req.arvalid && res.arready) begin
        if (!in_fb(req.araddr)) $fatal(1, "[SimFbAxiMem.sv] read out of framebuffer: %h", req.araddr);
        ar_got <= 1;
        ar_addr <= req.araddr;
        r_wait <= LATENCY;
      end
      if (ar_got && r_wait != 0) r_wait <= r_wait - 1;
      if (res.rvalid && req.rready) ar_got <= 0;
    end
  end
endmodule
