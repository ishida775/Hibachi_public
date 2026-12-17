`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "MemoryLayout.svh"

module SimTop (
    input logic clock_in, reset_in, inv_dump_sig,
    output logic [63:0] mcycle, minstret
);
  import COMMON_PARAMS::*;
  import HART_DEFS::*;
  wire cpu_clock = clock_in;
  wire cpu_reset = reset_in;
  // icache <=> メインメモリ
  mm_icache_if #(
      .NUM_OF_REQS(NUM_OF_REQ_FROM_ICACHE_TO_MM),
      .NUM_OF_RES (NUM_OF_RES_FROM_MM_TO_ICACHE)
  ) mm_icache_port ();

  // dcache <=> メインメモリ
  mm_dcache_if #(
      .NUM_OF_REQS(NUM_OF_REQ_FROM_DCACHE_TO_MM),
      .NUM_OF_RES (NUM_OF_RES_FROM_MM_TO_DCACHE)
  ) mm_dcache_port ();

  ext_mmio_req_t req_to_fb;
  device_res_t res_from_fb;
  logic fb_full;
  logic [7:0] rx_data, tx_data;
  logic rx_valid, rx_ready, tx_valid, tx_ready;
  CoreSystem system_i (
      .clock(cpu_clock), .reset(cpu_reset),
      .mm_icache_port, .mm_dcache_port, .req_to_fb, .res_from_fb, .fb_full,
      .active_list_busy(),
      .rx_data, .rx_valid, .rx_ready, .tx_data, .tx_valid, .tx_ready
  );

  assign res_from_fb = '0;
  assign fb_full = 0;
  assign mcycle = system_i.top.mcycle;
  assign minstret = system_i.top.minstret;
  MainMemory mm (
      .clock(cpu_clock), .reset(cpu_reset),
      .icache_port(mm_icache_port), .dcache_port(mm_dcache_port),
      .dump_mm(inv_dump_sig)
  );
  SimUart host (
      .clock(cpu_clock), .reset(cpu_reset),
      .rx_data, .rx_valid, .rx_ready, .tx_data, .tx_valid, .tx_ready
  );
endmodule
