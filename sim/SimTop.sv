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
  // [2026-12-19] FPGA(KV260)と同じく,UARTの受信データからキーボード/マウスのパケットを UartHidDevice が抜き取る.
  logic [7:0] host_rx_data;
  logic host_rx_valid, host_rx_ready;
  device_req_t ext_dev_req;
  device_res_t ext_dev_res;
  logic hid_irq;
  CoreSystem system_i (
      .cache_test('0), .test_rdata(),
      .clock(cpu_clock), .reset(cpu_reset),
      .mm_icache_port, .mm_dcache_port, .req_to_fb, .res_from_fb, .fb_full,
      .active_list_busy(),
      .dbg_status(),
      .rx_data, .rx_valid, .rx_ready, .tx_data, .tx_valid, .tx_ready,
      .ext_dev_req, .ext_dev_res, .ext_irq({3'b0, hid_irq})
  );
  UartHidDevice hid (
      .usb_data('0), .usb_toggle(1'b0), .usb_ack(),
      .clock(cpu_clock), .reset(cpu_reset),
      .in_data(host_rx_data), .in_valid(host_rx_valid), .in_ready(host_rx_ready),
      .out_data(rx_data), .out_valid(rx_valid), .out_ready(rx_ready),
      .req_in(ext_dev_req), .res_out(ext_dev_res), .irq(hid_irq)
  );

  // [2026-12-19] フレームバッファ. FPGA(KV260)と同じくFbAxiBridgeでAXIに変換し,DDRのモデルにつなぐ.
  axi_req64_t fb_axi_req;
  axi_res64_t fb_axi_res;
  FbAxiBridge fb_bridge (
      .clock(cpu_clock), .reset(cpu_reset),
      .req_in(req_to_fb), .res_out(res_from_fb), .full(fb_full),
      .req_to_dram(fb_axi_req), .res_from_dram(fb_axi_res)
  );
  SimFbAxiMem fb_mem (
      .clock(cpu_clock), .reset(cpu_reset), .req(fb_axi_req), .res(fb_axi_res)
  );
  assign mcycle = system_i.top.mcycle;
  assign minstret = system_i.top.minstret;
`ifdef SIM_AXI_DRAM
  // [2026-12-20] FPGA(KV260)と同じく AXI_memory_arbiter_buf で AXI に変換し,遅延のある DDR のモデルにつなぐ.
  //   (make SIM_AXI_DRAM=1). MainMemory は1サイクルで応答するので,実機でだけ起きるタイミングの問題を見られない.
  mm_req128_t req_from_icache_to_mm[NUM_OF_REQ_FROM_ICACHE_TO_MM];
  mm_res128_t res_from_mm_to_icache[NUM_OF_RES_FROM_MM_TO_ICACHE];
  mm_req64_t req_from_dcache_to_mm[NUM_OF_REQ_FROM_DCACHE_TO_MM];
  mm_res64_t res_from_mm_to_dcache[NUM_OF_RES_FROM_MM_TO_DCACHE];
  logic ready_from_mm_to_icache, ready_from_mm_to_dcache;
  always_comb begin
    req_from_icache_to_mm = mm_icache_port.req;
    mm_icache_port.ready = ready_from_mm_to_icache;
    mm_icache_port.res = res_from_mm_to_icache;
    req_from_dcache_to_mm = mm_dcache_port.req;
    mm_dcache_port.ready = ready_from_mm_to_dcache;
    mm_dcache_port.res = res_from_mm_to_dcache;
  end
  axi_req128_t i_axi_req;
  axi_res128_t i_axi_res;
  axi_req64_t d_axi_req;
  axi_res64_t d_axi_res;
  AXI_memory_arbiter_buf #(
      .CACHE_BUF_SIZE(8), .mm_req_t(mm_req128_t), .mm_res_t(mm_res128_t),
      .axi_req_t(axi_req128_t), .axi_res_t(axi_res128_t), .DATA_SIZE(16),
      .NUM_OF_REQ_FROM_CACHE(NUM_OF_REQ_FROM_ICACHE_TO_MM),
      .NUM_OF_RES_TO_CACHE(NUM_OF_RES_FROM_MM_TO_ICACHE)
  ) i_arb (
      .clock(cpu_clock), .reset(cpu_reset),
      .req_from_cache(req_from_icache_to_mm), .res_to_cache(res_from_mm_to_icache),
      .ready_to_cache(ready_from_mm_to_icache), .req_to_dram(i_axi_req), .res_from_dram(i_axi_res)
  );
  AXI_memory_arbiter_buf #(
      .CACHE_BUF_SIZE(8), .mm_req_t(mm_req64_t), .mm_res_t(mm_res64_t),
      .axi_req_t(axi_req64_t), .axi_res_t(axi_res64_t), .DATA_SIZE(8),
      .NUM_OF_REQ_FROM_CACHE(NUM_OF_REQ_FROM_DCACHE_TO_MM),
      .NUM_OF_RES_TO_CACHE(NUM_OF_RES_FROM_MM_TO_DCACHE)
  ) d_arb (
      .clock(cpu_clock), .reset(cpu_reset),
      .req_from_cache(req_from_dcache_to_mm), .res_to_cache(res_from_mm_to_dcache),
      .ready_to_cache(ready_from_mm_to_dcache), .req_to_dram(d_axi_req), .res_from_dram(d_axi_res)
  );
  SimAxiDram dram (
      .clock(cpu_clock), .reset(cpu_reset),
      .i_req(i_axi_req), .i_res(i_axi_res), .d_req(d_axi_req), .d_res(d_axi_res)
  );
`else
  MainMemory mm (
      .clock(cpu_clock), .reset(cpu_reset),
      .icache_port(mm_icache_port), .dcache_port(mm_dcache_port),
      .dump_mm(inv_dump_sig)
  );
`endif
  SimUart host (
      .clock(cpu_clock), .reset(cpu_reset),
      .rx_data(host_rx_data), .rx_valid(host_rx_valid), .rx_ready(host_rx_ready),
      .tx_data, .tx_valid, .tx_ready
  );
endmodule
