`timescale 1ns / 1ps
// ASIC 用 SRAM マクロの動作モデル (シミュレーション用). モジュール名は sram_幅_深さ.
//
// 1 読み出しポート + 1 書き込みポート, クロック 1 本, byte 単位の書き込みマスク付き.
//   - 読み出し: r_en=1 のサイクルの立ち上がりでアドレスを取り込み, 次のサイクルに r_data が出る.
//               r_en=0 の間は r_data を保持する.
//   - 書き込み: w_en=1 のサイクルの立ち上がりで, w_mask[i]=1 の byte だけを書く.
//   - 同じサイクルに同じアドレスを読み書きした場合, r_data には書く前の値が出る.
//     書いた byte は外側 (ram_1r1w_bram) でバイパスするので, その byte は不定でもよい.
//     ただし, キャッシュデータで使う sram_64_1024 と sram_64_256 では,
//     マスクで書かなかった byte は元の値が正しく読める必要がある.
//   - 中身はリセットされない. 実際のマクロでは電源投入時の値は不定.
//
// 論理合成ではsram_*.sv を読まず, 同じ名前とポートでファウンドリのマクロを包んだモジュールを使う.
// (このまま合成すると FF の配列になる.)
// 使う場所は src/ram_1r1w_bram.sv.

module sram_1r1w_model #(
    parameter int unsigned WIDTH = 64,
    parameter int unsigned DEPTH = 256
) (
    input logic clock,

    input  logic                     r_en,
    input  logic [$clog2(DEPTH)-1:0] r_ram_idx,
    output logic [        WIDTH-1:0] r_data,

    input logic                     w_en,
    input logic [$clog2(DEPTH)-1:0] w_ram_idx,
    input logic [        WIDTH-1:0] w_data,
    input logic [      WIDTH/8-1:0] w_mask
);
  logic [WIDTH-1:0] ram[0:DEPTH-1];

  always_ff @(posedge clock) begin
    if (r_en) r_data <= ram[r_ram_idx];
    if (w_en) begin
      for (int unsigned b = 0; b < WIDTH / 8; b++) begin
        if (w_mask[b]) ram[w_ram_idx][8*b+:8] <= w_data[8*b+:8];
      end
    end
  end
endmodule
