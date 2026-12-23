`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "CACHE_PROPS.svh"

module fpga_top (
    input logic [31:0] usb_data,
    input logic usb_toggle,
    output logic usb_ack,
    // pmod出力
    output logic rts,
    input  logic cts,
    input  logic rxd,
    output logic txd,

    output logic led0,
    output logic led1,
    output logic led2,

    // [2026-12-20] Hibachiが送信した文字 (PSのローダへ渡して PS UART にも出す).
    output logic [7:0] dbg_tx_data,
    output logic dbg_tx_en,
    // [2026-12-20] CPUの状態 (CoreSystem の debug_out.status).
    output logic [735:0] dbg_status,

    // axi_icache_port
    output logic axi_icache_port_awuser,
    output logic axi_icache_port_aruser,

    output logic [ 5:0] axi_icache_port_awid,
    output logic [48:0] axi_icache_port_awaddr,
    output logic [ 7:0] axi_icache_port_awlen,
    output logic [ 2:0] axi_icache_port_awsize,
    output logic [ 1:0] axi_icache_port_awburst,
    output logic        axi_icache_port_awlock,
    output logic [ 3:0] axi_icache_port_awcache,
    output logic [ 2:0] axi_icache_port_awprot,
    output logic        axi_icache_port_awvalid,
    input  logic        axi_icache_port_awready,

    output logic [127:0] axi_icache_port_wdata,
    output logic [ 15:0] axi_icache_port_wstrb,
    output logic         axi_icache_port_wlast,
    output logic         axi_icache_port_wvalid,
    input  logic         axi_icache_port_wready,

    input  logic [5:0] axi_icache_port_bid,
    input  logic [1:0] axi_icache_port_bresp,
    input  logic       axi_icache_port_bvalid,
    output logic       axi_icache_port_bready,

    output logic [ 5:0] axi_icache_port_arid,
    output logic [48:0] axi_icache_port_araddr,
    output logic [ 7:0] axi_icache_port_arlen,
    output logic [ 2:0] axi_icache_port_arsize,
    output logic [ 1:0] axi_icache_port_arburst,
    output logic        axi_icache_port_arlock,
    output logic [ 3:0] axi_icache_port_arcache,
    output logic [ 2:0] axi_icache_port_arprot,
    output logic        axi_icache_port_arvalid,
    input  logic        axi_icache_port_arready,

    input  logic [  5:0] axi_icache_port_rid,
    input  logic [127:0] axi_icache_port_rdata,
    input  logic [  1:0] axi_icache_port_rresp,
    input  logic         axi_icache_port_rlast,
    input  logic         axi_icache_port_rvalid,
    output logic         axi_icache_port_rready,

    output logic [3:0] axi_icache_port_awqos,
    output logic [3:0] axi_icache_port_arqos,

    // axi_dcache_port
    output logic axi_dcache_port_awuser,
    output logic axi_dcache_port_aruser,

    output logic [ 5:0] axi_dcache_port_awid,
    output logic [48:0] axi_dcache_port_awaddr,
    output logic [ 7:0] axi_dcache_port_awlen,
    output logic [ 2:0] axi_dcache_port_awsize,
    output logic [ 1:0] axi_dcache_port_awburst,
    output logic        axi_dcache_port_awlock,
    output logic [ 3:0] axi_dcache_port_awcache,
    output logic [ 2:0] axi_dcache_port_awprot,
    output logic        axi_dcache_port_awvalid,
    input  logic        axi_dcache_port_awready,

    output logic [63:0] axi_dcache_port_wdata,
    output logic [ 7:0] axi_dcache_port_wstrb,
    output logic        axi_dcache_port_wlast,
    output logic        axi_dcache_port_wvalid,
    input  logic        axi_dcache_port_wready,

    input  logic [5:0] axi_dcache_port_bid,
    input  logic [1:0] axi_dcache_port_bresp,
    input  logic       axi_dcache_port_bvalid,
    output logic       axi_dcache_port_bready,

    output logic [ 5:0] axi_dcache_port_arid,
    output logic [48:0] axi_dcache_port_araddr,
    output logic [ 7:0] axi_dcache_port_arlen,
    output logic [ 2:0] axi_dcache_port_arsize,
    output logic [ 1:0] axi_dcache_port_arburst,
    output logic        axi_dcache_port_arlock,
    output logic [ 3:0] axi_dcache_port_arcache,
    output logic [ 2:0] axi_dcache_port_arprot,
    output logic        axi_dcache_port_arvalid,
    input  logic        axi_dcache_port_arready,

    input  logic [ 5:0] axi_dcache_port_rid,
    input  logic [63:0] axi_dcache_port_rdata,
    input  logic [ 1:0] axi_dcache_port_rresp,
    input  logic        axi_dcache_port_rlast,
    input  logic        axi_dcache_port_rvalid,
    output logic        axi_dcache_port_rready,

    output logic [3:0] axi_dcache_port_awqos,
    output logic [3:0] axi_dcache_port_arqos,

    // axi_fb_port ([2026-12-19] フレームバッファ用. FbAxiBridge -> S_AXI_HP2_FPD)
    output logic axi_fb_port_awuser,
    output logic axi_fb_port_aruser,

    output logic [ 5:0] axi_fb_port_awid,
    output logic [48:0] axi_fb_port_awaddr,
    output logic [ 7:0] axi_fb_port_awlen,
    output logic [ 2:0] axi_fb_port_awsize,
    output logic [ 1:0] axi_fb_port_awburst,
    output logic        axi_fb_port_awlock,
    output logic [ 3:0] axi_fb_port_awcache,
    output logic [ 2:0] axi_fb_port_awprot,
    output logic        axi_fb_port_awvalid,
    input  logic        axi_fb_port_awready,

    output logic [63:0] axi_fb_port_wdata,
    output logic [ 7:0] axi_fb_port_wstrb,
    output logic        axi_fb_port_wlast,
    output logic        axi_fb_port_wvalid,
    input  logic        axi_fb_port_wready,

    input  logic [5:0] axi_fb_port_bid,
    input  logic [1:0] axi_fb_port_bresp,
    input  logic       axi_fb_port_bvalid,
    output logic       axi_fb_port_bready,

    output logic [ 5:0] axi_fb_port_arid,
    output logic [48:0] axi_fb_port_araddr,
    output logic [ 7:0] axi_fb_port_arlen,
    output logic [ 2:0] axi_fb_port_arsize,
    output logic [ 1:0] axi_fb_port_arburst,
    output logic        axi_fb_port_arlock,
    output logic [ 3:0] axi_fb_port_arcache,
    output logic [ 2:0] axi_fb_port_arprot,
    output logic        axi_fb_port_arvalid,
    input  logic        axi_fb_port_arready,

    input  logic [ 5:0] axi_fb_port_rid,
    input  logic [63:0] axi_fb_port_rdata,
    input  logic [ 1:0] axi_fb_port_rresp,
    input  logic        axi_fb_port_rlast,
    input  logic        axi_fb_port_rvalid,
    output logic        axi_fb_port_rready,

    output logic [3:0] axi_fb_port_awqos,
    output logic [3:0] axi_fb_port_arqos,
    input logic clock_in,
    input logic reset_in
);
  import COMMON_PARAMS::*;
  import HART_DEFS::*;
  import CACHE_PROPS::*;
  wire cpu_clock = clock_in;
  wire cpu_reset = reset_in;

  // ICache の AXI 読み出しは1要求1ビート。AR と R の成立をリセットから数える。
  logic [15:0] dbg_ar, dbg_r;
  logic [31:0] dbg_araddr;
  logic [1:0] dbg_rerr;
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      dbg_ar <= 0;
      dbg_r <= 0;
      dbg_araddr <= 0;
      dbg_rerr <= 0;
    end else begin
      if (axi_icache_port_arvalid && axi_icache_port_arready) begin
        dbg_ar <= dbg_ar + 1'b1;
        dbg_araddr <= axi_icache_port_araddr[31:0];
      end
      if (axi_icache_port_rvalid && axi_icache_port_rready) begin
        dbg_r <= dbg_r + 1'b1;
        if (axi_icache_port_rresp[1]) dbg_rerr <= axi_icache_port_rresp;
      end
    end
  end
  assign dbg_status[735:640] = {8'hC2, 18'd0, dbg_rerr, axi_icache_port_rready,
      axi_icache_port_rvalid, axi_icache_port_arready, axi_icache_port_arvalid,
      dbg_araddr, dbg_r, dbg_ar};
  localparam int unsigned DEBUG_BUF_SIZE = 8;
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
  // [2026-12-19] uart_debug の受信データ. UartHidDevice がキーボード/マウスのパケットを抜き取り,
  //   残りを rx_* として CoreSystem (uart_device) へ渡す.
  logic [7:0] uart_rx_data;
  logic uart_rx_valid;
  device_req_t ext_dev_req;
  device_res_t ext_dev_res;
  logic hid_irq;
  debug_t core_debug;
  assign led1 = core_debug.active_list_busy;
  assign dbg_status[639:0] = core_debug.status;

  CoreSystem system_i (
      .cache_test('0), .test_rdata(),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .mm_icache_port,
      .mm_dcache_port,
      .req_to_fb,
      .res_from_fb,
      .fb_full,
      .debug_out(core_debug),
      .rx_data,
      .rx_valid,
      .rx_ready,
      .tx_data,
      .tx_valid,
      .tx_ready,
      .ext_dev_req,
      .ext_dev_res,
      .ext_irq({3'b0, hid_irq})
  );

  // [2026-12-19] UARTで送られてくるキーボード/マウスのイベントを MMIO (0x1000_3000) と PLIC の割り込み 11 にする.
  //   uart_debug には ready が無いので,uart_device の FIFO が満杯のときの文字は従来どおり捨てられる.
  UartHidDevice hid (
      .usb_data, .usb_toggle, .usb_ack,
      .clock(cpu_clock),
      .reset(cpu_reset),
      .in_data(uart_rx_data),
      .in_valid(uart_rx_valid),
      .in_ready(),
      .out_data(rx_data),
      .out_valid(rx_valid),
      .out_ready(rx_ready),
      .req_in(ext_dev_req),
      .res_out(ext_dev_res),
      .irq(hid_irq)
  );

  // [2026-12-19] フレームバッファへのアクセスはD$を通さずにPSのDDRへ書く. PSのDisplayPortがそこを表示する.
  axi_req64_t req_from_fb_to_dram;
  axi_res64_t res_from_dram_to_fb;
  FbAxiBridge fb_bridge (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .req_in(req_to_fb),
      .res_out(res_from_fb),
      .full(fb_full),
      .req_to_dram(req_from_fb_to_dram),
      .res_from_dram(res_from_dram_to_fb)
  );
  assign led0 = 1;
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) led2 <= 0;
    else if (led1) led2 <= 1;
  end

  // uart_debug includes data_in_en in stall_out. Register the transfer pulse.
  logic stall_from_uart_debug, data_print_en;
  logic [7:0] data_print;
  assign tx_ready = !stall_from_uart_debug;
  always_ff @(posedge cpu_clock) begin
    data_print_en <= !cpu_reset && tx_valid && tx_ready;
    if (tx_valid && tx_ready) data_print <= tx_data;
  end
  assign dbg_tx_data = data_print;
  assign dbg_tx_en = data_print_en;
  uart_debug #(
      .BUF_SIZE(DEBUG_BUF_SIZE)
  ) ud (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .cts(cts),
      .rts(rts),
      .rxd(rxd),
      .txd(txd),
      .data_in_en(data_print_en),
      .data_in(data_print),
      .char_from_uart_valid(uart_rx_valid),
      .char_from_uart(uart_rx_data),
      .stall_out(stall_from_uart_debug)
  );
  mm_req128_t req_from_icache_to_mm[NUM_OF_REQ_FROM_ICACHE_TO_MM];
  mm_res128_t res_from_mm_to_icache[NUM_OF_RES_FROM_MM_TO_ICACHE];
  mm_req64_t req_from_dcache_to_mm[NUM_OF_REQ_FROM_DCACHE_TO_MM];
  mm_res64_t res_from_mm_to_dcache[NUM_OF_RES_FROM_MM_TO_DCACHE];
  logic ready_from_mm_to_icache;
  logic ready_from_mm_to_dcache;
  always_comb begin
    // icacheとmmの接続.
    req_from_icache_to_mm = mm_icache_port.req;
    mm_icache_port.ready = ready_from_mm_to_icache;
    mm_icache_port.res = res_from_mm_to_icache;

    // dcacheとmmの接続.
    req_from_dcache_to_mm = mm_dcache_port.req;
    mm_dcache_port.ready = ready_from_mm_to_dcache;
    mm_dcache_port.res = res_from_mm_to_dcache;
  end
  axi_req128_t req_from_icache_to_dram;
  axi_res128_t res_from_dram_to_icache;
  axi_req64_t req_from_dcache_to_dram;
  axi_res64_t res_from_dram_to_dcache;
  always_comb begin
    // ---------------------------------------------------------------------------------------
    // icacheのメモリ調停と,dramの接続
    // ---------------------------------------------------------------------------------------
    // Write address channel: ICache -> DRAM
    axi_icache_port_awuser  = req_from_icache_to_dram.awuser;
    axi_icache_port_awid    = req_from_icache_to_dram.awid;
    axi_icache_port_awaddr  = req_from_icache_to_dram.awaddr;
    axi_icache_port_awlen   = req_from_icache_to_dram.awlen;
    axi_icache_port_awsize  = req_from_icache_to_dram.awsize;
    axi_icache_port_awburst = req_from_icache_to_dram.awburst;
    axi_icache_port_awlock  = req_from_icache_to_dram.awlock;
    axi_icache_port_awcache = req_from_icache_to_dram.awcache;
    axi_icache_port_awprot  = req_from_icache_to_dram.awprot;
    axi_icache_port_awqos   = req_from_icache_to_dram.awqos;
    axi_icache_port_awvalid = req_from_icache_to_dram.awvalid;

    // Write address ready: DRAM -> ICache
    res_from_dram_to_icache.awready = axi_icache_port_awready;

    // Write data channel: ICache -> DRAM
    axi_icache_port_wdata  = req_from_icache_to_dram.wdata;
    axi_icache_port_wstrb  = req_from_icache_to_dram.wstrb;
    axi_icache_port_wlast  = req_from_icache_to_dram.wlast;
    axi_icache_port_wvalid = req_from_icache_to_dram.wvalid;

    // Write data ready: DRAM -> ICache
    res_from_dram_to_icache.wready = axi_icache_port_wready;

    // Write response channel
    res_from_dram_to_icache.bid    = axi_icache_port_bid;
    res_from_dram_to_icache.bresp  = axi_icache_port_bresp;
    res_from_dram_to_icache.bvalid = axi_icache_port_bvalid;

    // ICache -> DRAM
    axi_icache_port_bready = req_from_icache_to_dram.bready;

    // Read address channel: ICache -> DRAM
    axi_icache_port_aruser  = req_from_icache_to_dram.aruser;
    axi_icache_port_arid    = req_from_icache_to_dram.arid;
    axi_icache_port_araddr  = req_from_icache_to_dram.araddr;
    axi_icache_port_arlen   = req_from_icache_to_dram.arlen;
    axi_icache_port_arsize  = req_from_icache_to_dram.arsize;
    axi_icache_port_arburst = req_from_icache_to_dram.arburst;
    axi_icache_port_arlock  = req_from_icache_to_dram.arlock;
    axi_icache_port_arcache = req_from_icache_to_dram.arcache;
    axi_icache_port_arprot  = req_from_icache_to_dram.arprot;
    axi_icache_port_arqos   = req_from_icache_to_dram.arqos;
    axi_icache_port_arvalid = req_from_icache_to_dram.arvalid;

    // Read address ready: DRAM -> ICache
    res_from_dram_to_icache.arready = axi_icache_port_arready;

    // Read data channel: DRAM -> ICache
    res_from_dram_to_icache.rid    = axi_icache_port_rid;
    res_from_dram_to_icache.rdata  = axi_icache_port_rdata;
    res_from_dram_to_icache.rresp  = axi_icache_port_rresp;
    res_from_dram_to_icache.rlast  = axi_icache_port_rlast;
    res_from_dram_to_icache.rvalid = axi_icache_port_rvalid;

    // ICache -> DRAM
    axi_icache_port_rready = req_from_icache_to_dram.rready;

    // ------------------------------------------------------------------------------------------------
    // dcacheのメモリ調停と,dramの接続
    // ------------------------------------------------------------------------------------------------
    // Write address channel: DCache -> DRAM
    axi_dcache_port_awuser  = req_from_dcache_to_dram.awuser;
    axi_dcache_port_awid    = req_from_dcache_to_dram.awid;
    axi_dcache_port_awaddr  = req_from_dcache_to_dram.awaddr;
    axi_dcache_port_awlen   = req_from_dcache_to_dram.awlen;
    axi_dcache_port_awsize  = req_from_dcache_to_dram.awsize;
    axi_dcache_port_awburst = req_from_dcache_to_dram.awburst;
    axi_dcache_port_awlock  = req_from_dcache_to_dram.awlock;
    axi_dcache_port_awcache = req_from_dcache_to_dram.awcache;
    axi_dcache_port_awprot  = req_from_dcache_to_dram.awprot;
    axi_dcache_port_awqos   = req_from_dcache_to_dram.awqos;
    axi_dcache_port_awvalid = req_from_dcache_to_dram.awvalid;

    // DRAM -> DCache
    res_from_dram_to_dcache.awready = axi_dcache_port_awready;

    // Write data channel: DCache -> DRAM
    axi_dcache_port_wdata  = req_from_dcache_to_dram.wdata;
    axi_dcache_port_wstrb  = req_from_dcache_to_dram.wstrb;
    axi_dcache_port_wlast  = req_from_dcache_to_dram.wlast;
    axi_dcache_port_wvalid = req_from_dcache_to_dram.wvalid;

    // DRAM -> DCache
    res_from_dram_to_dcache.wready = axi_dcache_port_wready;

    // Write response channel
    res_from_dram_to_dcache.bid    = axi_dcache_port_bid;
    res_from_dram_to_dcache.bresp  = axi_dcache_port_bresp;
    res_from_dram_to_dcache.bvalid = axi_dcache_port_bvalid;

    // DCache -> DRAM
    axi_dcache_port_bready = req_from_dcache_to_dram.bready;

    // Read address channel: DCache -> DRAM
    axi_dcache_port_aruser  = req_from_dcache_to_dram.aruser;
    axi_dcache_port_arid    = req_from_dcache_to_dram.arid;
    axi_dcache_port_araddr  = req_from_dcache_to_dram.araddr;
    axi_dcache_port_arlen   = req_from_dcache_to_dram.arlen;
    axi_dcache_port_arsize  = req_from_dcache_to_dram.arsize;
    axi_dcache_port_arburst = req_from_dcache_to_dram.arburst;
    axi_dcache_port_arlock  = req_from_dcache_to_dram.arlock;
    axi_dcache_port_arcache = req_from_dcache_to_dram.arcache;
    axi_dcache_port_arprot  = req_from_dcache_to_dram.arprot;
    axi_dcache_port_arqos   = req_from_dcache_to_dram.arqos;
    axi_dcache_port_arvalid = req_from_dcache_to_dram.arvalid;

    // DRAM -> DCache
    res_from_dram_to_dcache.arready = axi_dcache_port_arready;

    // Read data channel: DRAM -> DCache
    res_from_dram_to_dcache.rid    = axi_dcache_port_rid;
    res_from_dram_to_dcache.rdata  = axi_dcache_port_rdata;
    res_from_dram_to_dcache.rresp  = axi_dcache_port_rresp;
    res_from_dram_to_dcache.rlast  = axi_dcache_port_rlast;
    res_from_dram_to_dcache.rvalid = axi_dcache_port_rvalid;

    // DCache -> DRAM
    axi_dcache_port_rready = req_from_dcache_to_dram.rready;

    // ------------------------------------------------------------------------------------------------
    // フレームバッファ(FbAxiBridge)とdramの接続
    // ------------------------------------------------------------------------------------------------
    // Write address channel: FB -> DRAM
    axi_fb_port_awuser  = req_from_fb_to_dram.awuser;
    axi_fb_port_awid    = req_from_fb_to_dram.awid;
    axi_fb_port_awaddr  = req_from_fb_to_dram.awaddr;
    axi_fb_port_awlen   = req_from_fb_to_dram.awlen;
    axi_fb_port_awsize  = req_from_fb_to_dram.awsize;
    axi_fb_port_awburst = req_from_fb_to_dram.awburst;
    axi_fb_port_awlock  = req_from_fb_to_dram.awlock;
    axi_fb_port_awcache = req_from_fb_to_dram.awcache;
    axi_fb_port_awprot  = req_from_fb_to_dram.awprot;
    axi_fb_port_awqos   = req_from_fb_to_dram.awqos;
    axi_fb_port_awvalid = req_from_fb_to_dram.awvalid;

    // DRAM -> FB
    res_from_dram_to_fb.awready = axi_fb_port_awready;

    // Write data channel: FB -> DRAM
    axi_fb_port_wdata  = req_from_fb_to_dram.wdata;
    axi_fb_port_wstrb  = req_from_fb_to_dram.wstrb;
    axi_fb_port_wlast  = req_from_fb_to_dram.wlast;
    axi_fb_port_wvalid = req_from_fb_to_dram.wvalid;

    // DRAM -> FB
    res_from_dram_to_fb.wready = axi_fb_port_wready;

    // Write response channel
    res_from_dram_to_fb.bid    = axi_fb_port_bid;
    res_from_dram_to_fb.bresp  = axi_fb_port_bresp;
    res_from_dram_to_fb.bvalid = axi_fb_port_bvalid;

    // FB -> DRAM
    axi_fb_port_bready = req_from_fb_to_dram.bready;

    // Read address channel: FB -> DRAM
    axi_fb_port_aruser  = req_from_fb_to_dram.aruser;
    axi_fb_port_arid    = req_from_fb_to_dram.arid;
    axi_fb_port_araddr  = req_from_fb_to_dram.araddr;
    axi_fb_port_arlen   = req_from_fb_to_dram.arlen;
    axi_fb_port_arsize  = req_from_fb_to_dram.arsize;
    axi_fb_port_arburst = req_from_fb_to_dram.arburst;
    axi_fb_port_arlock  = req_from_fb_to_dram.arlock;
    axi_fb_port_arcache = req_from_fb_to_dram.arcache;
    axi_fb_port_arprot  = req_from_fb_to_dram.arprot;
    axi_fb_port_arqos   = req_from_fb_to_dram.arqos;
    axi_fb_port_arvalid = req_from_fb_to_dram.arvalid;

    // DRAM -> FB
    res_from_dram_to_fb.arready = axi_fb_port_arready;

    // Read data channel: DRAM -> FB
    res_from_dram_to_fb.rid    = axi_fb_port_rid;
    res_from_dram_to_fb.rdata  = axi_fb_port_rdata;
    res_from_dram_to_fb.rresp  = axi_fb_port_rresp;
    res_from_dram_to_fb.rlast  = axi_fb_port_rlast;
    res_from_dram_to_fb.rvalid = axi_fb_port_rvalid;

    // FB -> DRAM
    axi_fb_port_rready = req_from_fb_to_dram.rready;
  end
  // iacacheとdramとの接続
  AXI_memory_arbiter_buf #(
      .CACHE_BUF_SIZE(8),
      .mm_req_t(mm_req128_t),
      .mm_res_t(mm_res128_t),
      .axi_req_t(axi_req128_t),
      .axi_res_t(axi_res128_t),
      .DATA_SIZE(16),
      .NUM_OF_REQ_FROM_CACHE(NUM_OF_REQ_FROM_ICACHE_TO_MM),
      .NUM_OF_RES_TO_CACHE(NUM_OF_RES_FROM_MM_TO_ICACHE),
      .DEBUG_BUF_SIZE(DEBUG_BUF_SIZE)
  ) axi_icache_memory_arbiter_buf (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .req_from_cache(req_from_icache_to_mm),
      .res_to_cache(res_from_mm_to_icache),
      .ready_to_cache(ready_from_mm_to_icache),
      .req_to_dram(req_from_icache_to_dram),
      .res_from_dram(res_from_dram_to_icache)

  );

  // dcacheとdramとの接続.
  AXI_memory_arbiter_buf #(
      .CACHE_BUF_SIZE(8),
      .mm_req_t(mm_req64_t),
      .mm_res_t(mm_res64_t),
      .axi_req_t(axi_req64_t),
      .axi_res_t(axi_res64_t),
      .DATA_SIZE(8),
      .NUM_OF_REQ_FROM_CACHE(NUM_OF_REQ_FROM_DCACHE_TO_MM),
      .NUM_OF_RES_TO_CACHE(NUM_OF_RES_FROM_MM_TO_DCACHE),
      .DEBUG_BUF_SIZE(DEBUG_BUF_SIZE)
  ) axi_dcache_memory_arbiter_buf (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .req_from_cache(req_from_dcache_to_mm),
      .res_to_cache(res_from_mm_to_dcache),
      .ready_to_cache(ready_from_mm_to_dcache),
      .req_to_dram(req_from_dcache_to_dram),
      .res_from_dram(res_from_dram_to_dcache)
  );
endmodule
