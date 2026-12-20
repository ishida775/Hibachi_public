`include "HART_DEFS.svh"  // +incdir+src (DCではsearch_pathにsrcを追加)


module soc_top (
    // クロックとリセット
    input logic clk_in,
    input logic rstn_in,

    // テストモードでは CPU を停止し、外部 DRAM に 32bit 単位で書き込む。
    input logic cpu_rstn_in,
    input logic ext_mem_mode_in,

    input  logic        ext_mem_en_in,
    input  logic        ext_we_in,
    input  logic [14:0] ext_addr_in,
    input  logic [31:0] ext_wdata_in,
    output logic [31:0] ext_rdata_out,

    // 状態の出力
    output logic [15:0] cpu_status_out,  // data_out
    output logic        obs_out,         // data_out_valid
    output logic        data_out_first,
    output logic        data_clk_out,

    input logic [15:0] data_in,
    input logic data_in_valid,
    input logic data_in_first,
    input logic data_clk_in

);
  import COMMON_PARAMS::*;
  import HART_DEFS::*;

  localparam int unsigned W = EXT_LINK_WIDTH;
  initial if (W != 16) $error("soc_top requires a 16-bit link");

  // ext_mem_mode_in = 1: テストモード, 0: 一般動作モード.
  logic test_mode;
  assign test_mode = ext_mem_mode_in;

  // テストモード: ext_addr_in は DRAM 先頭からの32bitワード番号 (128 KiB).
  // ext_rdata_out[0] indicates that a test write can be accepted.
  localparam int unsigned BEATS = 128 / W;
  localparam int unsigned HALF_DIV = EXT_LINK_CLK_DIV / 2;
  logic [$clog2(HALF_DIV+1)-1:0] div_count;
  logic test_clk, sampled_ready, sending;
  logic [127:0] packet;
  logic [$clog2(BEATS+1)-1:0] remaining;
  logic input_ready;
  assign input_ready = rstn_in && test_mode && remaining == 0;

  always_ff @(posedge clk_in) begin
    if (!rstn_in || !test_mode) begin
      remaining <= '0;
      sending <= 0;
      sampled_ready <= 0;
      div_count <= '0;
      test_clk <= 0;
    end else begin
      if (input_ready && ext_mem_en_in && ext_we_in) begin
        // ExtLink CMD_WR_M: 8B境界のアドレスとバイトマスクで片側4Bを選ぶ.
        packet <= {
          24'b0,
          (ext_addr_in[0] ? 8'hf0 : 8'h0f),
          {2{ext_wdata_in}},
          2'b11,
          1'b0,
          DRAM_BASE[31:3] + {15'b0, ext_addr_in[14:1]}
        };
        remaining <= ($clog2(BEATS + 1))'(BEATS);
      end

      // ExtLink と同じく立ち上がりで ready を取り込み, 立ち下がりで出力を更新.
      if (div_count == ($clog2(HALF_DIV + 1))'(HALF_DIV - 1)) begin
        div_count <= '0;
        test_clk  <= !test_clk;
        if (!test_clk) begin
          sampled_ready <= can_send;
        end else if (!sending) begin
          sending <= remaining != 0;
        end else if (sampled_ready) begin
          packet <= packet >> W;
          remaining <= remaining - 1'b1;
          sending <= remaining != 1;
        end
      end else begin
        div_count <= div_count + 1'b1;
      end
    end
  end


  logic cpu_reset, link_clk, link_valid, link_first, sample_en;
  logic [W-1:0] link_data;
  assign cpu_reset = !rstn_in || !cpu_rstn_in || test_mode;
  wire link_reset = !rstn_in || (!test_mode && !cpu_rstn_in);

  // The returned clock samples the center of each beat. Cross only responses
  // and grants. Both ends run at the same beat rate, with a fixed phase offset.
  logic empty, full, rsp_valid, rsp_first;
  logic [15:0] rsp_data;
  wire sample = test_mode ? (!test_clk && div_count == ($clog2(HALF_DIV+1))'(HALF_DIV-1)) : sample_en;
  AsyncFifo #(.WIDTH(18), .DEPTH(8)) incoming (
      .wclk(data_clk_in), .wrst(link_reset), .wen(data_in_valid || data_in[0]),
      .wdata({data_in_valid,data_in_first,data_in}), .wfull(full), .wfree_cnt(),
      .rclk(clk_in), .rrst(link_reset), .ren(sample && !empty),
      .rdata({rsp_valid,rsp_first,rsp_data}), .rempty(empty)
  );

  wire first = test_mode ? (remaining == ($clog2(BEATS+1))'(BEATS)) : link_first;
  wire pending = test_mode ? sending : link_valid;
  logic [15:0] credits;
  wire can_send = !first || credits != 0;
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
  wire high_phase = test_mode ? test_clk : link_clk;
  wire valid = high_phase ? accepted : pending && can_send;
  always_ff @(posedge clk_in) begin
    if (link_reset) begin
      {data_clk_out, data_out_first, obs_out, cpu_status_out} <= '0;
    end else begin
      data_clk_out <= high_phase;
      data_out_first <= valid && first;
      obs_out <= valid;
      cpu_status_out <= test_mode ? packet[15:0] : link_data;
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
      .clock(cpu_clock), .reset(cpu_reset),
      .mm_icache_port, .mm_dcache_port, .req_to_fb, .res_from_fb, .fb_full,
      .active_list_busy(),
      .dbg_status(),
      .rx_data, .rx_valid, .rx_ready, .tx_data, .tx_valid, .tx_ready,
      // [2026-12-19] 外部MMIOデバイス (DN_EXTDEV) はASICでは無い. 読み出しには0を返す.
      .ext_dev_req, .ext_dev_res, .ext_irq('0)
  );
  // 応答しないとLSUが止まるので,読み出しには次のサイクルに0を返す (Linuxのドライバは ID が合わずに使わない).
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) ext_dev_res <= '0;
    else ext_dev_res <= '{valid: ext_dev_req.valid && !ext_dev_req.is_write, id: ext_dev_req.id, data: '0};
  end

  // Normal mode: external host reads the TX byte or writes an RX byte at
  // word 0. Status is always visible in bits 9:8, including a peek at word 1.
  wire access = !cpu_reset && ext_mem_en_in && ext_addr_in == 0;
  assign rx_data = ext_wdata_in[7:0];
  assign rx_valid = access && ext_we_in;
  assign tx_ready = access && !ext_we_in;
  assign ext_rdata_out = test_mode ? 32'(input_ready) :
                         {22'b0, rx_ready, tx_valid, tx_valid ? tx_data : 8'b0};

`ifdef VERILATOR_COMPILE
  always @(posedge data_clk_in)
    if (!link_reset && full && (data_in_valid || data_in[0])) $fatal(1, "Return FIFO overflow");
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
      .reset(cpu_reset),

      .req_from_icache(mm_icache_port.req[0]),
      .res_to_icache  (ext_link_res_to_icache),
      .ready_to_icache(ext_link_ready_to_icache),

      .req_from_dcache(mm_dcache_port.req[0]),
      .res_to_dcache  (ext_link_res_to_dcache),
      .ready_to_dcache(ext_link_ready_to_dcache),

      .req_from_mmio(req_to_fb),
      .res_to_mmio  (res_from_fb),
      .mmio_full    (fb_full),

      .link_clk_out(link_clk), .link_sample_out(sample_en),
      .link_req_data_out(link_data), .link_req_valid_out(link_valid),
      .link_req_first_out(link_first), .link_req_ready_in(can_send),
      .link_rsp_first_in(rsp_first), .link_rsp_data_in(rsp_data),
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
