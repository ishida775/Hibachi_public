`include "HART_DEFS.svh"  // +incdir+src (DCではsearch_pathにsrcを追加)


module soc_top (
    // クロックとリセット
    input logic clk_in,
    input logic rstn_in,

    // テストモードでは CPU を停止し、CacheCB 内部で直接 32bit 単位で書き込む。
    input logic cpu_rstn_in,
    input logic ext_mem_mode_in,

    input  logic        ext_mem_en_in,
    input  logic        ext_we_in,
    input  logic [14:0] ext_addr_in,
    input  logic [31:0] ext_wdata_in,
    output logic [31:0] ext_rdata_out,

    // 状態の出力
    output logic [3:0] cpu_status_out,
    output logic       obs_out,

    // 追加ピン
    output logic [15:0] data_out,
    output logic        data_out_valid,
    output logic [3:0] cpu_status_out,
    output logic       obs_out,

    // 追加ピン
    output logic [15:0] data_out,
    output logic        data_out_valid,
    output logic        data_out_first,
    output logic        data_clk_out,

    input logic [15:0] data_in,
    input logic data_in_valid,
    input logic data_in_first,
    input logic data_clk_in,


    output logic ext_rdata_out_valid
    input logic data_clk_in,


    output logic ext_rdata_out_valid

);
  import COMMON_PARAMS::*;
  import HART_DEFS::*;





  localparam int unsigned W = EXT_LINK_WIDTH;
  initial if (W != 16) $error("soc_top requires a 16-bit link");


  // soc_top以下に1段ffを入れないと、共有sramとの接続でクリティカルパスが長くなるっぽいのでffを入れる
  logic ext_mem_mode_in_internal;
  logic ext_mem_en_in_internal;
  logic ext_we_in_internal;
  logic [14:0] ext_addr_in_internal;
  logic [31:0] ext_wdata_in_internal;
  logic [31:0] ext_rdata_out_internal;

  // 入力はピンのすぐ内側で取り込む。アドレスとデータは制御信号が 0 の間は使われないのでリセットしない。
  always_ff @(posedge clk_in) begin
    if (!rstn_in) begin
      ext_mem_mode_in_internal <= 0;
      ext_mem_en_in_internal   <= 0;
      ext_we_in_internal       <= 0;
    end else begin
      ext_mem_mode_in_internal <= ext_mem_mode_in;
      ext_mem_en_in_internal   <= ext_mem_en_in;
      ext_we_in_internal       <= ext_we_in;
    end
    ext_addr_in_internal  <= ext_addr_in;
    ext_wdata_in_internal <= ext_wdata_in;
  end

  // 出力もピンの直前で FF に入れる。ext_rdata_out_internal はその入力 (次の値)。
  always_ff @(posedge clk_in) begin
    if (!rstn_in) ext_rdata_out <= '0;
    else ext_rdata_out <= ext_rdata_out_internal;
  end



  // Host ownership stops the CPU. Local execution persists until chip reset.
  logic local_mode;
  always_ff @(posedge clk_in) begin
    if (!rstn_in) local_mode <= 0;
    else if (ext_mem_mode_in_internal) local_mode <= 1;
  end
  wire test_mode = local_mode || ext_mem_mode_in_internal;
  cache_test_t cache_test;
  logic [1:0][31:0] test_rdata;
  assign cache_test = '{
          active: test_mode,
          host: ext_mem_mode_in_internal,
          en: rstn_in && ext_mem_en_in_internal && ext_addr_in_internal[13:12] == 0,
          we: ext_we_in_internal,
          dmem: ext_addr_in_internal[14],
          offset: {ext_addr_in_internal[11:0], 2'b00},
          data: ext_wdata_in_internal
      };

  logic can_send;
  logic cpu_reset, link_clk, link_valid, link_first, sample_en;
  logic [W-1:0] link_data;
  assign cpu_reset = !rstn_in || !cpu_rstn_in || ext_mem_mode_in_internal;
  wire link_reset = cpu_reset || test_mode;

  // The returned clock samples the center of each beat. Cross only responses
  // and grants. Both ends run at the same beat rate, with a fixed phase offset.
  logic empty, full, rsp_valid, rsp_first;
  logic [15:0] rsp_data;
  wire sample = sample_en;
  AsyncFifo #(
      .WIDTH(18),
      .DEPTH(8)
  ) incoming (
      .wclk(data_clk_in),
      .wrst(link_reset),
      .wen(data_in_valid || data_in[0]),
      .wdata({data_in_valid, data_in_first, data_in}),
      .wfull(full),
      .wfree_cnt(),
      .rclk(clk_in),
      .rrst(link_reset),
      .ren(sample && !empty),
      .rdata({rsp_valid, rsp_first, rsp_data}),
      .rempty(empty)
  wire sample = sample_en;
  AsyncFifo #(
      .WIDTH(18),
      .DEPTH(8)
  ) incoming (
      .wclk(data_clk_in),
      .wrst(link_reset),
      .wen(data_in_valid || data_in[0]),
      .wdata({data_in_valid, data_in_first, data_in}),
      .wfull(full),
      .wfree_cnt(),
      .rclk(clk_in),
      .rrst(link_reset),
      .ren(sample && !empty),
      .rdata({rsp_valid, rsp_first, rsp_data}),
      .rempty(empty)
  );

  wire first = link_first;
  wire pending = link_valid;
  wire first = link_first;
  wire pending = link_valid;
  logic [15:0] credits;
  assign can_send = !first || credits != 0;
  assign can_send = !first || credits != 0;
  wire take = pending && first && can_send;
  wire give = !empty && !rsp_valid;
  always_ff @(posedge clk_in) begin
    if (link_reset) credits <= 0;
    else if (sample) credits <= credits + 16'(give) - 16'(take);
  end

  // Delay all 19 outbound pins equally. At a rising edge the registered
  // valid and the internal transfer decision use the same credit count.
  logic accepted;
  always_ff @(posedge clk_in) begin
    if (link_reset) accepted <= 0;
    else if (sample) accepted <= pending && can_send;
  end
  wire high_phase = link_clk;
  wire high_phase = link_clk;
  wire valid = high_phase ? accepted : pending && can_send;
  always_ff @(posedge clk_in) begin
    if (link_reset) begin
      {data_clk_out, data_out_first, data_out_valid, data_out} <= '0;
      {data_clk_out, data_out_first, data_out_valid, data_out} <= '0;
    end else begin
      data_clk_out <= high_phase;
      data_out_first <= valid && first;
      data_out_valid <= valid;
      data_out <= link_data;
      data_out_valid <= valid;
      data_out <= link_data;
    end
  end
  wire cpu_clock = clk_in;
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
  device_req_t ext_dev_req;
  device_res_t ext_dev_res;
  CoreSystem system_i (
      .cache_test,
      .test_rdata,
      .clock(cpu_clock),
      .reset(cpu_reset),
      .mm_icache_port,
      .mm_dcache_port,
      .req_to_fb,
      .res_from_fb,
      .fb_full,
      .active_list_busy(),
      .dbg_status(),
      .rx_data,
      .rx_valid,
      .rx_ready,
      .tx_data,
      .tx_valid,
      .tx_ready,
      .ext_dev_req,
      .ext_dev_res,
      .ext_irq('0)
      .rx_data,
      .rx_valid,
      .rx_ready,
      .tx_data,
      .tx_valid,
      .tx_ready,
      .ext_dev_req,
      .ext_dev_res,
      .ext_irq('0)
  );

  // STATUS survives CPU reset for the result readback phase.
  localparam logic [PADDR_WIDTH-1:0] CYCLE_ADDR = 'h21000, STATUS_ADDR = 'h21004;
  logic [31:0] cycles;
  logic [15:0] divider;
  assign obs_out = divider[15];
  always_ff @(posedge clk_in) begin
    if (!rstn_in) begin
      divider <= 0;
      cpu_status_out <= 0;
    end else begin
      divider <= divider + 1'b1;
      if (test_mode && !cpu_reset && ext_dev_req.valid && ext_dev_req.is_write &&
          ext_dev_req.paddr == STATUS_ADDR)
        cpu_status_out <= ext_dev_req.data[3:0];
    end
    if (cpu_reset) cycles <= 0;
    else cycles <= cycles + 1'b1;

  // STATUS survives CPU reset for the result readback phase.
  localparam logic [PADDR_WIDTH-1:0] CYCLE_ADDR = 'h21000, STATUS_ADDR = 'h21004;
  logic [31:0] cycles;
  logic [15:0] divider;
  assign obs_out = divider[15];
  always_ff @(posedge clk_in) begin
    if (!rstn_in) begin
      divider <= 0;
      cpu_status_out <= 0;
    end else begin
      divider <= divider + 1'b1;
      if (test_mode && !cpu_reset && ext_dev_req.valid && ext_dev_req.is_write &&
          ext_dev_req.paddr == STATUS_ADDR)
        cpu_status_out <= ext_dev_req.data[3:0];
    end
    if (cpu_reset) cycles <= 0;
    else cycles <= cycles + 1'b1;
    if (cpu_reset) ext_dev_res <= '0;
    else begin
      ext_dev_res.valid <= ext_dev_req.valid && !ext_dev_req.is_write;
      ext_dev_res.id <= ext_dev_req.id;
      ext_dev_res.data <= '0;
      if (test_mode && ext_dev_req.paddr == CYCLE_ADDR) ext_dev_res.data <= 64'(cycles);
      if (test_mode && ext_dev_req.paddr == STATUS_ADDR) ext_dev_res.data <= 64'(cpu_status_out);
    end
    else begin
      ext_dev_res.valid <= ext_dev_req.valid && !ext_dev_req.is_write;
      ext_dev_res.id <= ext_dev_req.id;
      ext_dev_res.data <= '0;
      if (test_mode && ext_dev_req.paddr == CYCLE_ADDR) ext_dev_res.data <= 64'(cycles);
      if (test_mode && ext_dev_req.paddr == STATUS_ADDR) ext_dev_res.data <= 64'(cpu_status_out);
    end
  end

  // Normal mode: external host reads the TX byte or writes an RX byte at
  // word 0. Status is always visible in bits 9:8, including a peek at word 1.
  // The output register samples the TX byte on the same edge that pops it, so
  // ext_rdata_out_valid and ext_rdata_out refer to the same read.
  // Latency from ext_mem_en_in to valid: 2 cycles (normal), 3 cycles (test).
  wire access = !test_mode && !cpu_reset && ext_mem_en_in_internal && ext_addr_in_internal == 0;
  assign rx_data  = ext_wdata_in_internal[7:0];
  assign rx_valid = access && ext_we_in_internal;
  assign tx_ready = access && !ext_we_in_internal;
  logic read_pending, read_bank, read_in_range;
  always_ff @(posedge clk_in) begin
    read_pending <= rstn_in && ext_mem_mode_in_internal && ext_mem_en_in_internal && !ext_we_in_internal;
    read_bank <= ext_addr_in_internal[14];
    read_in_range <= cache_test.en;
    ext_rdata_out_valid <= rstn_in && (test_mode ? read_pending :
        !cpu_reset && ext_mem_en_in_internal && !ext_we_in_internal);
  end
  // Test mode: the SRAM data arrives one cycle after the request and is held
  // until the next read. Normal mode: status is refreshed every cycle.
  always_comb begin
    if (!test_mode) ext_rdata_out_internal = {22'b0, rx_ready, tx_valid, tx_valid ? tx_data : 8'b0};
    else if (read_pending) ext_rdata_out_internal = read_in_range ? test_rdata[read_bank] : '0;
    else ext_rdata_out_internal = ext_rdata_out;
  end

`ifdef VERILATOR_COMPILE
  always @(posedge data_clk_in)
    if (!link_reset && full && (data_in_valid || data_in[0]))
      $fatal(1, "Return FIFO overflow");
    if (!link_reset && full && (data_in_valid || data_in[0]))
      $fatal(1, "Return FIFO overflow");
`endif

  mm_res128_t ext_link_res_to_icache;
  mm_res64_t ext_link_res_to_dcache;
  logic ext_link_ready_to_icache;
  logic ext_link_ready_to_dcache;

  always_comb begin
    mm_icache_port.ready = ext_link_ready_to_icache;
    mm_icache_port.res = '{default: '0};
    mm_icache_port.res[0] = ext_link_res_to_icache;
    mm_dcache_port.ready = ext_link_ready_to_dcache;
    mm_dcache_port.res = '{default: '0};
    mm_dcache_port.res[0] = ext_link_res_to_dcache;
  end

  ExtLink ext_link (
      .clock(cpu_clock),
      .reset(link_reset),
      .reset(link_reset),

      .req_from_icache(mm_icache_port.req[0]),
      .res_to_icache  (ext_link_res_to_icache),
      .ready_to_icache(ext_link_ready_to_icache),

      .req_from_dcache(mm_dcache_port.req[0]),
      .res_to_dcache  (ext_link_res_to_dcache),
      .ready_to_dcache(ext_link_ready_to_dcache),

      .req_from_mmio(req_to_fb),
      .res_to_mmio  (res_from_fb),
      .mmio_full    (fb_full),

      .link_clk_out(link_clk),
      .link_sample_out(sample_en),
      .link_req_data_out(link_data),
      .link_req_valid_out(link_valid),
      .link_req_first_out(link_first),
      .link_req_ready_in(can_send),
      .link_rsp_first_in(rsp_first),
      .link_rsp_data_in(rsp_data),
      .link_clk_out(link_clk),
      .link_sample_out(sample_en),
      .link_req_data_out(link_data),
      .link_req_valid_out(link_valid),
      .link_req_first_out(link_first),
      .link_req_ready_in(can_send),
      .link_rsp_first_in(rsp_first),
      .link_rsp_data_in(rsp_data),
      .link_rsp_valid_in(!empty && rsp_valid)
  );
`ifdef VERILATOR_COMPILE
  initial begin
    if (NUM_OF_REQ_FROM_ICACHE_TO_MM != 1 || NUM_OF_REQ_FROM_DCACHE_TO_MM != 1) begin
      $error("[soc_top.sv] ExtLink assumes one mm port for each cache");
    end
  end
`endif  // VERILATOR_COMPILE
endmodule
