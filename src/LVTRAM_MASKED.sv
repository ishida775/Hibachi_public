`timescale 1ns / 1ps

// LVTRAM_MASKEDでは,lvtramをbyte単位に分割し,byte単位で更新できるようにする.
// 具体的にはmaskを用いて,対応するbyteだけを更新する.
// LVTMASKEDでは,入力は8bitの倍数である必要がある.
//
// ASIC向け(ASIC_COMPILE)で書き込みポートが1つの場合は,byteごとに分けたRAMを並べず,
// byte単位の書き込みマスク付きの幅の広いRAM(ram_1r1w_bram)を読み出しポートの数だけ置く.
// SRAMマクロはマクロごとに周辺回路の固定面積がかかるので,細いマクロを多数並べるより1本にまとめた方が小さい.
// 振る舞い(読み出しは次サイクル,r_en=0の間は保持,同じサイクルの書き込みはbyte単位でバイパス)は同じ.

`include "COMMON_PARAMS.svh"

module LVTRAM_MASKED #(
    parameter int unsigned RAM_WIDTH = 64,
    parameter int unsigned RAM_DEPTH = 128,
    // RAM_WIDTH_BYTEはマスク用なのでバイト単位で切り上げ.
    parameter int unsigned RAM_BYTE_WIDTH = (RAM_WIDTH+7) / 8,
    parameter int unsigned RAM_IDX_WIDTH = $clog2(RAM_DEPTH),

    parameter int unsigned NUM_OF_READ_PORT  = 2,
    parameter int unsigned NUM_OF_WRITE_PORT = 2,

    // tohostの確認の為.
    parameter int unsigned IS_DCACHE = 0)(
    input logic clock,
    input logic reset,

    input logic r_en[NUM_OF_READ_PORT],
    input logic [RAM_IDX_WIDTH-1:0] r_ram_idx[NUM_OF_READ_PORT],
    output logic [RAM_WIDTH-1:0] r_data[NUM_OF_READ_PORT],

    input logic w_en[NUM_OF_WRITE_PORT],
    input logic [RAM_IDX_WIDTH-1:0] w_ram_idx[NUM_OF_WRITE_PORT],
    input logic [RAM_WIDTH-1:0] w_data[NUM_OF_WRITE_PORT],
    input logic [RAM_BYTE_WIDTH-1:0] w_mask[NUM_OF_WRITE_PORT]
);

  // byte単位のマスク付きの幅広RAMで実装するか(1ならg_wide,0ならbyteごとのLVT).
`ifdef ASIC_COMPILE
  localparam bit USE_WIDE_MASKED_RAM = (NUM_OF_WRITE_PORT == 1);
`else
  localparam bit USE_WIDE_MASKED_RAM = 0;
`endif

  // byte単位にlvtを持つ.
  logic [7:0] r_data_byte[RAM_BYTE_WIDTH][NUM_OF_READ_PORT];
  logic [7:0] w_data_byte[RAM_BYTE_WIDTH][NUM_OF_WRITE_PORT];
  logic w_en_byte[RAM_BYTE_WIDTH][NUM_OF_WRITE_PORT];

  // 幅広RAM(g_wide)で実装した場合の読み出しデータ.
  logic [RAM_BYTE_WIDTH*8-1:0] r_data_wide[NUM_OF_READ_PORT];

  always_comb begin
    for (int unsigned port_idx = 0; port_idx < NUM_OF_READ_PORT; port_idx++) begin
      if (USE_WIDE_MASKED_RAM) begin
        r_data[port_idx] = RAM_WIDTH'(r_data_wide[port_idx]);
      end else begin
        for (int unsigned byte_idx = 0; byte_idx < RAM_BYTE_WIDTH; byte_idx++) begin
          r_data[port_idx][8*byte_idx+:8] = r_data_byte[byte_idx][port_idx];
        end
      end
    end


    for (int unsigned port_idx = 0; port_idx < NUM_OF_WRITE_PORT; port_idx++) begin
      for (int unsigned byte_idx = 0; byte_idx < RAM_BYTE_WIDTH; byte_idx++) begin
        w_data_byte[byte_idx][port_idx] = w_data[port_idx][byte_idx*8+:8];
        w_en_byte[byte_idx][port_idx]   = w_en[port_idx] & w_mask[port_idx][byte_idx];
      end

    end
  end


  genvar byte_idx;
  generate
    if (USE_WIDE_MASKED_RAM) begin : g_wide
      // 読み出しポートごとに同じ内容の幅広RAMを持つ(書き込みは全てに同じものを書く).
      for (genvar read_port_idx = 0; read_port_idx < NUM_OF_READ_PORT; read_port_idx++) begin : g_read_port_idx
        ram_1r1w_bram #(
            .RAM_WIDTH(RAM_BYTE_WIDTH * 8),
            .RAM_DEPTH(RAM_DEPTH)
        ) wide_ram (
            .clock(clock),
            .r_en(r_en[read_port_idx]),
            .r_ram_idx(r_ram_idx[read_port_idx]),
            .r_data(r_data_wide[read_port_idx]),
            .w_en(w_en[0]),
            .w_ram_idx(w_ram_idx[0]),
            .w_data(w_data[0]),
            .w_mask(w_mask[0])
        );
      end
    end else begin : g_byte
    for (byte_idx = 0; byte_idx < RAM_BYTE_WIDTH; byte_idx++) begin
      LVTRAM #(
          .RAM_WIDTH(8),
          .RAM_DEPTH(RAM_DEPTH),
          .NUM_OF_READ_PORT(NUM_OF_READ_PORT),
          .NUM_OF_WRITE_PORT(NUM_OF_WRITE_PORT)
      ) lvt_byte (
          .clock(clock),
          .reset(reset),

          .r_en(r_en),
          .r_ram_idx(r_ram_idx),
          .r_data(r_data_byte[byte_idx]),

          .w_en(w_en_byte[byte_idx]),
          .w_ram_idx(w_ram_idx),
          .w_data(w_data_byte[byte_idx])
      );

    end
    end
  endgenerate

endmodule
