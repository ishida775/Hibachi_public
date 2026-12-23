`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "MemoryLayout.svh"

// Shared integration of the CPU and the on-chip peripherals.
module CoreSystem
  import HART_DEFS::*;
  import MemoryLayout::*;
(
    input logic clock,
    input logic reset,

    // cache と メインメモリの接続
    mm_icache_if.client mm_icache_port,
    mm_dcache_if.client mm_dcache_port,

    // LSUからフレームバッファへの書き込みはキャッシュをスキップ,
    // フレームバッファへのリクエストに変換されて外部に送られる
    output HART_DEFS::ext_mmio_req_t req_to_fb,
    input HART_DEFS::device_res_t res_from_fb,
    input logic fb_full,

    output HART_DEFS::debug_t debug_out,

    // uart接続
    input logic [7:0] rx_data,
    input logic rx_valid,
    output logic rx_ready,
    output logic [7:0] tx_data,
    output logic tx_valid,
    input logic tx_ready,

    // CoreSystemの外のMMIOデバイス (EXTDEV_BASE〜, DN_EXTDEV) と,その割り込み.
    //   ext_irq[i] は PLIC の割り込み源 11+i につながる. 使わないときは res を '0, irq を 0 にする.
    output HART_DEFS::device_req_t ext_dev_req,
    input HART_DEFS::device_res_t ext_dev_res,
    input logic [3:0] ext_irq,

    // テストモードの場合,cache_cbと外部のピンで直接やり取りする
    input HART_DEFS::cache_test_t cache_test,
    output logic [1:0][31:0] test_rdata
);

  device_req_t req, uart_req, accel_req;
  device_res_t res, uart_res, accel_res;
  logic uart_irq, tx_full;

  Top top (
      .cache_test,
      .test_rdata,
      .clock_in(clock),
      .reset_in(reset),
      .mm_icache_port,
      .mm_dcache_port,
      .req_to_fb,
      .res_from_fb,
      .fb_full,
      .debug_out,
      .mmio_req_out(req),
      .mmio_res_in(res),
      .mmio_full_in(tx_full),
      .external_irq_in({1'b0, ext_irq, uart_irq, 10'b0})
  );

  always_comb begin
    uart_req = '0;
    accel_req = '0;
    ext_dev_req = '0;
    if (req.valid) begin
      case (cache_test.active ? test_device(
          req.paddr
      ) : get_device_name(
          req.paddr
      ))
        DN_UART:   uart_req = req;
        DN_ACCEL:  accel_req = req;
        DN_EXTDEV: ext_dev_req = req;
        default:   ;
      endcase
    end
  end

  // Preserve the response register previously in PLIC. LSU serializes MMIO reads.
  always_ff @(posedge clock) begin
    if (reset) res <= '0;
    else res <= uart_res.valid ? uart_res : accel_res.valid ? accel_res : ext_dev_res;
  end

  uart_device uart (
      .clock,
      .reset,
      .req_in(uart_req),
      .res_out(uart_res),
      .rx_data,
      .rx_valid,
      .rx_ready,
      .tx_data,
      .tx_valid,
      .tx_ready,
      .irq(uart_irq),
      .tx_fifo_full(tx_full)
  );
  EcdsaAccelDevice accel (
      .clock,
      .reset,
      .req_in (accel_req),
      .res_out(accel_res)
  );
endmodule
