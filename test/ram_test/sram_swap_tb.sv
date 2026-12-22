`timescale 1ns / 1ps
// SRAM マクロ (sram_幅_深さ) に差し替わる大きさの RAM を, 配列のモデルと比べる.
// USE_MASKED=0: 全幅書き込み, 1: バイトマスク書き込み.
module sram_swap_tb;
  parameter int unsigned W = 64;
  parameter int unsigned D = 256;
  parameter bit USE_MASKED = 0;
  localparam int unsigned B = (W + 7) / 8;
  localparam int unsigned A = $clog2(D);
  localparam int unsigned CHECKS = 200000;

  logic clock = 0;
  always #5 clock = ~clock;
  logic r_en = 0, w_en = 0;
  logic [A-1:0] r_idx = 0, w_idx = 0;
  logic [W-1:0] w_data = 0, r_data;
  logic [B-1:0] mask = 0;

  ram_1r1w_bram #(
      .RAM_WIDTH(W),
      .RAM_DEPTH(D)
  ) dut (
      .clock(clock),
      .r_en(r_en),
      .r_ram_idx(r_idx),
      .r_data(r_data),
      .w_en(w_en),
      .w_ram_idx(w_idx),
      .w_data(w_data),
      .w_mask(USE_MASKED ? mask : '1)
  );

  logic [W-1:0] model[D];
  logic [W-1:0] expected;
  int unsigned collisions = 0;

  task automatic tick();
    @(posedge clock);
    if (w_en) begin
      for (int unsigned i = 0; i < W; i++)
      if (!USE_MASKED || mask[i/8]) model[w_idx][i] = w_data[i];
      if (r_en && r_idx == w_idx) collisions++;
    end
    if (r_en) expected = model[r_idx];
    #1;
    if (r_data !== expected) $fatal(1, "W=%0d D=%0d got=%h expected=%h", W, D, r_data, expected);
    @(negedge clock);
  endtask

  initial begin
    @(negedge clock);
    // 全アドレスを書いてから (同時に同じアドレスを読む), 全部読み返す.
    mask = '1;
    for (int unsigned a = 0; a < D; a++) begin
      r_en   = 1;
      w_en   = 1;
      r_idx  = A'(a);
      w_idx  = A'(a);
      w_data = W'({$urandom, $urandom, $urandom, $urandom});
      tick();
    end
    w_en = 0;
    for (int unsigned a = 0; a < D; a++) begin
      r_idx = A'(a);
      tick();
    end
    for (int unsigned n = 0; n < CHECKS; n++) begin
      r_en   = $urandom_range(3) != 0;
      w_en   = $urandom_range(3) != 0;
      w_idx  = A'($urandom_range(D - 1, 0));
      r_idx  = $urandom_range(3) == 0 ? w_idx : A'($urandom_range(D - 1, 0));
      mask   = B'($urandom);
      w_data = W'({$urandom, $urandom, $urandom, $urandom});
      tick();
    end
    if (collisions < 1000) $fatal(1, "too few collisions");
    $display("PASS %s W=%0d D=%0d checks=%0d collisions=%0d", USE_MASKED ? "masked" : "bram", W, D,
             CHECKS + 2 * D, collisions);
    $finish;
  end
endmodule
