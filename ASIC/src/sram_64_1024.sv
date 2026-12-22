`timescale 1ns / 1ps
// 幅 64, 深さ 1024 の SRAM マクロの動作モデル. 仕様は sram_1r1w_model.sv を参照.
// 論理合成では, 同じ名前とポートで実際のマクロを包んだモジュールに差し替える.
module sram_64_1024 (
    input  logic        clock,
    input  logic        r_en,
    input  logic [9:0]  r_ram_idx,
    output logic [63:0] r_data,
    input  logic        w_en,
    input  logic [9:0]  w_ram_idx,
    input  logic [63:0] w_data,
    input  logic [7:0]  w_mask
);
  sram_1r1w_model #(.WIDTH(64), .DEPTH(1024)) model (.*);
endmodule
