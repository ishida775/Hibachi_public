`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "MemoryLayout.svh"

// Shared integration of the CPU and the on-chip peripherals.
module CoreSystem (
    input logic clock, reset,
    mm_icache_if.client mm_icache_port,
    mm_dcache_if.client mm_dcache_port,
    output HART_DEFS::ext_mmio_req_t req_to_fb,
    input HART_DEFS::device_res_t res_from_fb,
    input logic fb_full,
    output logic active_list_busy,
    input logic [7:0] rx_data,
    input logic rx_valid,
    output logic rx_ready,
    output logic [7:0] tx_data,
    output logic tx_valid,
    input logic tx_ready
);
  import HART_DEFS::*;
  import MemoryLayout::*;
  device_req_t req, uart_req, accel_req;
  device_res_t res, uart_res, accel_res;
  logic uart_irq, tx_full;

  Top top (
      .clock_in(clock), .reset_in(reset),
      .mm_icache_port, .mm_dcache_port,
      .req_to_fb, .res_from_fb, .fb_full,
      .active_list_busy,
      .mmio_req_out(req), .mmio_res_in(res), .mmio_full_in(tx_full),
      .external_irq_in({5'b0, uart_irq, 10'b0})
  );

  always_comb begin
    uart_req = '0;
    accel_req = '0;
    if (req.valid) begin
      case (get_device_name(req.paddr))
        DN_UART: uart_req = req;
        DN_ACCEL: accel_req = req;
        default: ;
      endcase
    end
  end

  // Preserve the response register previously in PLIC. LSU serializes MMIO reads.
  always_ff @(posedge clock) begin
    if (reset) res <= '0;
    else res <= uart_res.valid ? uart_res : accel_res;
  end

  uart_device uart (
      .clock, .reset, .req_in(uart_req), .res_out(uart_res),
      .rx_data, .rx_valid, .rx_ready, .tx_data, .tx_valid, .tx_ready,
      .irq(uart_irq), .tx_fifo_full(tx_full)
  );
  EcdsaAccelDevice accel (
      .clock, .reset, .req_in(accel_req), .res_out(accel_res)
  );
endmodule
