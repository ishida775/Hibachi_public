`timescale 1ns / 1ps

// ASIC_COMPILE のときは, 次の大きさの RAM を SRAM マクロ (sram_幅_深さ) に差し替える.
// 幅が足りない分は上位 bit に 0 を書いて使わない. それ以外の大きさは配列のまま.
//   幅 33〜64, 深さ 1024 -> sram_64_1024
//   幅 33〜64, 深さ 160/256 -> sram_64_256 (160段時は上位96段を使わない)
//   幅 17〜64, 深さ 96/128 -> sram_64_128 (96段時は上位32段を使わない)
//   幅 17〜32, 深さ  256 -> sram_32_256
// 64bit の倍数の広いデータも同じ深さの 64bit マクロを並べて扱う.
module ram_1r1w_bram #(
    parameter int unsigned RAM_WIDTH     = 64,
    parameter int unsigned RAM_DEPTH     = 512,
    parameter int unsigned RAM_IDX_WIDTH = $clog2(RAM_DEPTH),

    // この容量以上ならURAMを使用する。単位はbit。
    parameter longint unsigned URAM_MIN_BITS = 32 * 64
) (
    input logic clock,

    // 読み出しポート
    input  logic                     r_en,
    input  logic [RAM_IDX_WIDTH-1:0] r_ram_idx,
    output logic [    RAM_WIDTH-1:0] r_data,

    // 書き込みポート
    input logic                     w_en,
    input logic [RAM_IDX_WIDTH-1:0] w_ram_idx,
    input logic [    RAM_WIDTH-1:0] w_data,
    // 1 で対応する byte を更新。端数の上位ビットも最後のマスクに含む。
    input logic [(RAM_WIDTH+7)/8-1:0] w_mask
    input logic [    RAM_WIDTH-1:0] w_data,
    // 1 で対応する byte を更新。端数の上位ビットも最後のマスクに含む。
    input logic [(RAM_WIDTH+7)/8-1:0] w_mask
);

  localparam longint unsigned RAM_BITS = longint'(RAM_WIDTH) * RAM_DEPTH;

  localparam bit USE_URAM = RAM_BITS >= URAM_MIN_BITS;

  // RAM出力
  logic [RAM_WIDTH-1:0] r_data_tmp;

  localparam int unsigned BYTES = (RAM_WIDTH + 7) / 8;
  logic [BYTES-1:0] bypass_mask;
  localparam int unsigned BYTES = (RAM_WIDTH + 7) / 8;
  logic [BYTES-1:0] bypass_mask;
  logic [RAM_WIDTH-1:0] w_data_prev;

  // 同一番地の同時読み書きは更新したバイトだけ転送し、読出し休止中は保持する。

  // 同一番地の同時読み書きは更新したバイトだけ転送し、読出し休止中は保持する。
  always_ff @(posedge clock) begin
    if (r_en) begin
      bypass_mask <= (w_en && w_ram_idx == r_ram_idx) ? w_mask : '0;
      bypass_mask <= (w_en && w_ram_idx == r_ram_idx) ? w_mask : '0;
      w_data_prev <= w_data;
    end
  end
  for (genvar i = 0; i < RAM_WIDTH; i++) begin : g_bypass
    assign r_data[i] = bypass_mask[i/8] ? w_data_prev[i] : r_data_tmp[i];
  end
  for (genvar i = 0; i < RAM_WIDTH; i++) begin : g_bypass
    assign r_data[i] = bypass_mask[i/8] ? w_data_prev[i] : r_data_tmp[i];
  end

  generate
`ifdef ASIC_COMPILE
    if (RAM_DEPTH == 256 && RAM_WIDTH > 16 && RAM_WIDTH <= 32) begin : g_sram_32_256
      logic [31:0] data;
      assign r_data_tmp = RAM_WIDTH'(data);
      sram_32_256 sram (
          .clock, .r_en, .r_ram_idx, .r_data(data),
          .w_en, .w_ram_idx, .w_data(32'(w_data)), .w_mask(4'(w_mask))
      );
    end else if ((RAM_DEPTH == 96 || RAM_DEPTH == 128 || RAM_DEPTH == 160 || RAM_DEPTH == 256 || RAM_DEPTH == 1024) &&
                 ((RAM_WIDTH > (RAM_DEPTH <= 128 ? 16 : 32) && RAM_WIDTH <= 64) ||
                  RAM_WIDTH % 64 == 0)) begin : g_wide
      localparam int unsigned SLICES = (RAM_WIDTH + 63) / 64;
      logic [SLICES*64-1:0] data;
      wire [SLICES*64-1:0] padded = (SLICES*64)'(w_data);
      wire [SLICES*8-1:0] mask = (SLICES*8)'(w_mask);
      assign r_data_tmp = RAM_WIDTH'(data);
      for (genvar s = 0; s < SLICES; s++) begin : g_slice
        if (RAM_DEPTH == 1024) begin : g_sram_64_1024
          sram_64_1024 sram (
              .clock, .r_en, .r_ram_idx, .r_data(data[64*s+:64]),
              .w_en, .w_ram_idx, .w_data(padded[64*s+:64]), .w_mask(mask[8*s+:8])
          );
        end else if (RAM_DEPTH == 160 || RAM_DEPTH == 256) begin : g_sram_64_256
          sram_64_256 sram (
              .clock, .r_en, .r_ram_idx, .r_data(data[64*s+:64]),
              .w_en, .w_ram_idx, .w_data(padded[64*s+:64]), .w_mask(mask[8*s+:8])
          );
        end else begin : g_sram_64_128
          sram_64_128 sram (
              .clock, .r_en, .r_ram_idx, .r_data(data[64*s+:64]),
              .w_en, .w_ram_idx, .w_data(padded[64*s+:64]), .w_mask(mask[8*s+:8])
          );
        end
      end
    end else
`endif
    begin : g_inferred
      // FPGA の BRAM/URAM と ASIC のマクロ対象外の配列。
      wire [BYTES*8-1:0] padded = (BYTES*8)'(w_data);
      if (USE_URAM) begin : g_uram
        (* ram_style = "ultra" *)
        logic [BYTES*8-1:0] ram[0:RAM_DEPTH-1];
        always_ff @(posedge clock) begin
          if (r_en) r_data_tmp <= RAM_WIDTH'(ram[r_ram_idx]);
          if (w_en) begin
            for (int b = 0; b < BYTES; b++)
              if (w_mask[b]) ram[w_ram_idx][8*b+:8] <= padded[8*b+:8];
          end
        end
      end else begin : g_bram
        (* ram_style = "block" *)
        logic [BYTES*8-1:0] ram[0:RAM_DEPTH-1];
        always_ff @(posedge clock) begin
          if (r_en) r_data_tmp <= RAM_WIDTH'(ram[r_ram_idx]);
          if (w_en) begin
            for (int b = 0; b < BYTES; b++)
              if (w_mask[b]) ram[w_ram_idx][8*b+:8] <= padded[8*b+:8];
          end
    end else
`endif
    begin : g_inferred
      // FPGA の BRAM/URAM と ASIC のマクロ対象外の配列。
      wire [BYTES*8-1:0] padded = (BYTES*8)'(w_data);
      if (USE_URAM) begin : g_uram
        (* ram_style = "ultra" *)
        logic [BYTES*8-1:0] ram[0:RAM_DEPTH-1];
        always_ff @(posedge clock) begin
          if (r_en) r_data_tmp <= RAM_WIDTH'(ram[r_ram_idx]);
          if (w_en) begin
            for (int b = 0; b < BYTES; b++)
              if (w_mask[b]) ram[w_ram_idx][8*b+:8] <= padded[8*b+:8];
          end
        end
      end else begin : g_bram
        (* ram_style = "block" *)
        logic [BYTES*8-1:0] ram[0:RAM_DEPTH-1];
        always_ff @(posedge clock) begin
          if (r_en) r_data_tmp <= RAM_WIDTH'(ram[r_ram_idx]);
          if (w_en) begin
            for (int b = 0; b < BYTES; b++)
              if (w_mask[b]) ram[w_ram_idx][8*b+:8] <= padded[8*b+:8];
          end
        end
      end
    end
  endgenerate
endmodule
