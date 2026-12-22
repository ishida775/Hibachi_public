`timescale 1ns / 1ps
// [2026-12-15] 非同期FIFO (グレイコードのポインタを2段FFで受け渡す一般的な構成).
// DEPTHは2のべき乗. 書き込み側のfree_cntは読み出し側の進みを遅れて見るので,実際より少なめ(安全側)になる.

module AsyncFifo #(
    parameter int unsigned WIDTH = 32,
    parameter int unsigned DEPTH = 8
) (
    // 書き込み側
    input  logic             wclk,
    input  logic             wrst,
    input  logic             wen,
    input  logic [WIDTH-1:0] wdata,
    output logic             wfull,
    output logic [$clog2(DEPTH):0] wfree_cnt,

    // 読み出し側
    input  logic             rclk,
    input  logic             rrst,
    input  logic             ren,
    output logic [WIDTH-1:0] rdata,
    output logic             rempty
);
  localparam int unsigned AW = $clog2(DEPTH);

  initial begin
    if (DEPTH < 2 || (1 << AW) != DEPTH) begin
      $error("[AsyncFifo.sv] DEPTH must be a power of 2 (%0d)", DEPTH);
    end
  end

  logic [WIDTH-1:0] mem[DEPTH];

  function automatic logic [AW:0] bin2gray(input logic [AW:0] b);
    return b ^ (b >> 1);
  endfunction

  function automatic logic [AW:0] gray2bin(input logic [AW:0] g);
    logic [AW:0] b;
    b[AW] = g[AW];
    for (int i = AW - 1; i >= 0; i--) b[i] = b[i+1] ^ g[i];
    return b;
  endfunction

  // ---- 書き込み側 ----
  logic [AW:0] wptr_bin, wptr_gray;
  (* ASYNC_REG = "TRUE" *) logic [AW:0] rptr_gray_w1, rptr_gray_w2;
  logic [AW:0] rptr_bin_w;
  // 読み出し側のポインタ. 使用箇所より前で宣言する(Design Compiler対応).
  logic [AW:0] rptr_bin, rptr_gray;

  always_comb begin
    rptr_bin_w = gray2bin(rptr_gray_w2);
    wfree_cnt = (AW + 1)'(DEPTH) - (wptr_bin - rptr_bin_w);
    wfull = (wfree_cnt == 0);
  end

  always_ff @(posedge wclk or posedge wrst) begin
    if (wrst) begin
      wptr_bin <= '0;
      wptr_gray <= '0;
      rptr_gray_w1 <= '0;
      rptr_gray_w2 <= '0;
    end else begin
      rptr_gray_w1 <= rptr_gray;
      rptr_gray_w2 <= rptr_gray_w1;
      if (wen && !wfull) begin
        wptr_bin  <= wptr_bin + 1'b1;
        wptr_gray <= bin2gray(wptr_bin + 1'b1);
      end
    end
  end

  always_ff @(posedge wclk) begin
    if (wen && !wfull) mem[wptr_bin[AW-1:0]] <= wdata;
  end

  // ---- 読み出し側 ----
  (* ASYNC_REG = "TRUE" *) logic [AW:0] wptr_gray_r1, wptr_gray_r2;

  always_comb begin
    rempty = (rptr_gray == wptr_gray_r2);
    rdata  = mem[rptr_bin[AW-1:0]];
  end

  always_ff @(posedge rclk or posedge rrst) begin
    if (rrst) begin
      rptr_bin <= '0;
      rptr_gray <= '0;
      wptr_gray_r1 <= '0;
      wptr_gray_r2 <= '0;
    end else begin
      wptr_gray_r1 <= wptr_gray;
      wptr_gray_r2 <= wptr_gray_r1;
      if (ren && !rempty) begin
        rptr_bin  <= rptr_bin + 1'b1;
        rptr_gray <= bin2gray(rptr_bin + 1'b1);
      end
    end
  end

endmodule
