`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

// [2026-12-20] シミュレーション用: KV260 の PS DDR (S_AXI_HP0/HP1) のモデル.
//   FPGA と同じく AXI_memory_arbiter_buf の先につなぎ,AXI の遅延と ready の待ちを再現する.
//   I$ 用 (128bit) と D$ 用 (64bit) の2ポートで,中身は共通. 1beat のアクセスだけを受け付ける.
//   応答までの遅延は LATENCY + (0 .. RAND_LATENCY-1) サイクル. ready もときどき落とす.
module SimAxiDram
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    // AXI_memory_arbiter_buf の AXI_BASE_ADDR と合わせる (CPU の 0x8000_0000 が AXI の 0x1000_0000).
    parameter longint unsigned AXI_BASE_ADDR = 64'h1000_0000,
    parameter int unsigned LATENCY = 4,
    parameter int unsigned RAND_LATENCY = 8
) (
    input logic clock,
    input logic reset,
    input axi_req128_t i_req,
    output axi_res128_t i_res,
    input axi_req64_t d_req,
    output axi_res64_t d_res
);
  localparam int unsigned MEM_WORDS = 1024 * 1024 * 8;  // 64MiB (MainMemory.sv と同じ)

  logic [63:0] mem[MEM_WORDS];
  logic [31:0] mem_tmp[MEM_WORDS*2];
  initial begin
    $readmemh("kernel.hex", mem_tmp);
    for (int unsigned i = 0; i < MEM_WORDS; i++) mem[i] = {mem_tmp[2*i+1], mem_tmp[2*i]};
  end

  function automatic logic in_range(input logic [48:0] addr);
    return 64'(addr) >= AXI_BASE_ADDR && 64'(addr) - AXI_BASE_ADDR < 64'(MEM_WORDS) * 8;
  endfunction
  // 範囲外は0番地にする (範囲外の要求は受け付けたときに $fatal で止める).
  function automatic int unsigned widx(input logic [48:0] addr);
    return in_range(addr) ? int'((64'(addr) - AXI_BASE_ADDR) >> 3) : 0;
  endfunction

  // +axi_lat=N +axi_rand=N +axi_stall=N (readyを落とす確率 1/N, 0で落とさない) で実行時に変えられる.
  int unsigned lat = LATENCY, rand_lat = RAND_LATENCY, stall_div = 4;
  initial begin
    void'($value$plusargs("axi_lat=%d", lat));
    void'($value$plusargs("axi_rand=%d", rand_lat));
    void'($value$plusargs("axi_stall=%d", stall_div));
  end
  function automatic int unsigned delay();
    return lat + (rand_lat == 0 ? 0 : $urandom % rand_lat);
  endfunction
  function automatic logic stall();
    return stall_div != 0 && ($urandom % stall_div) == 0;
  endfunction

  // ---------------- I$ ポート (128bit, 読み出しだけ使われる) ----------------
  logic i_ar_got;
  logic [48:0] i_ar_addr;
  int unsigned i_r_wait;
  logic i_ar_stall;
  always_comb begin
    i_res = '{default: 0};
    i_res.awready = 0;
    i_res.wready = 0;
    i_res.arready = !i_ar_got && !i_ar_stall;
    i_res.rvalid = i_ar_got && i_r_wait == 0;
    i_res.rlast = 1;
    i_res.rdata = i_res.rvalid ? {mem[widx(i_ar_addr)+1], mem[widx(i_ar_addr)]} : '0;
  end
  always_ff @(posedge clock) begin
    i_ar_stall <= stall();
    if (reset) begin
      i_ar_got <= 0;
      i_r_wait <= 0;
    end else begin
      if (i_req.awvalid || i_req.wvalid) $fatal(1, "[SimAxiDram.sv] write from I$ port");
      if (i_req.arvalid && i_res.arready) begin
        if (!in_range(i_req.araddr)) $fatal(1, "[SimAxiDram.sv] I$ read out of range: %h", i_req.araddr);
        i_ar_got <= 1;
        i_ar_addr <= i_req.araddr;
        i_r_wait <= delay();
      end else if (i_ar_got && i_r_wait != 0) begin
        i_r_wait <= i_r_wait - 1;
      end
      if (i_res.rvalid && i_req.rready) i_ar_got <= 0;
    end
  end

  // ---------------- D$ ポート (64bit) ----------------
  logic d_aw_got, d_w_got, d_ar_got;
  logic [48:0] d_aw_addr, d_ar_addr;
  logic [63:0] d_w_data;
  logic [7:0] d_w_strb;
  int unsigned d_b_wait, d_r_wait;
  logic d_aw_stall, d_w_stall, d_ar_stall;
  logic d_b_counting;
  always_comb begin
    d_res = '{default: 0};
    d_res.awready = !d_aw_got && !d_aw_stall;
    d_res.wready = !d_w_got && !d_w_stall;
    d_res.arready = !d_ar_got && !d_ar_stall;
    d_res.bvalid = d_b_counting && d_b_wait == 0;
    d_res.rvalid = d_ar_got && d_r_wait == 0;
    d_res.rlast = 1;
    d_res.rdata = d_res.rvalid ? mem[widx(d_ar_addr)] : '0;
  end
  always_ff @(posedge clock) begin
    d_aw_stall <= stall();
    d_w_stall <= stall();
    d_ar_stall <= stall();
    if (reset) begin
      d_aw_got <= 0;
      d_w_got <= 0;
      d_ar_got <= 0;
      d_b_wait <= 0;
      d_b_counting <= 0;
      d_r_wait <= 0;
    end else begin
      if (d_req.awvalid && d_res.awready) begin
        if (!in_range(d_req.awaddr)) $fatal(1, "[SimAxiDram.sv] D$ write out of range: %h", d_req.awaddr);
        d_aw_got <= 1;
        d_aw_addr <= d_req.awaddr;
      end
      if (d_req.wvalid && d_res.wready) begin
        d_w_got <= 1;
        d_w_data <= d_req.wdata;
        d_w_strb <= d_req.wstrb;
      end
      // aw と w が揃ったら遅延を数え始める.
      if (d_aw_got && d_w_got && !d_b_counting) begin
        d_b_counting <= 1;
        d_b_wait <= delay();
      end else if (d_b_counting && d_b_wait != 0) begin
        d_b_wait <= d_b_wait - 1;
      end
      if (d_res.bvalid && d_req.bready) begin
        d_b_counting <= 0;
        for (int b = 0; b < 8; b++)
          if (d_w_strb[b]) mem[widx(d_aw_addr)][8*b+:8] <= d_w_data[8*b+:8];
        d_aw_got <= 0;
        d_w_got <= 0;
      end

      if (d_req.arvalid && d_res.arready) begin
        if (!in_range(d_req.araddr)) $fatal(1, "[SimAxiDram.sv] D$ read out of range: %h", d_req.araddr);
        d_ar_got <= 1;
        d_ar_addr <= d_req.araddr;
        d_r_wait <= delay();
      end else if (d_ar_got && d_r_wait != 0) begin
        d_r_wait <= d_r_wait - 1;
      end
      if (d_res.rvalid && d_req.rready) d_ar_got <= 0;
    end
  end
endmodule
