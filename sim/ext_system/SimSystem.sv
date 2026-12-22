`timescale 1ns / 1ps
// [2026-12-15] ASIC + 外部FPGA の全体シミュレーション.
//   soc_top (ASIC側. VERILATOR_COMPILE + ASIC_COMPILE で,メモリをExtLink経由で使う)
//     --リンク--> LinkTarget → BlockingL2 --AXI(書き込み)-----------------+
//                   --AXI(読み出し)--> AxiReadArbiter --AXI--> AxiMemModel (DRAMの代わり)  <-+
//     VgaScanout (ASIC_External_FPGA. フレームバッファの読み出し) --AXI(読み出し)--^
// SimUart が UART ホストとして soc_top の ext_* ポートを読み書きする。
// VGAの出力はポートに出し,sim_main.cppが取り込んで確認する.

`include "COMMON_PARAMS.svh"

module SimSystem #(
    parameter int unsigned MEM_LATENCY = 100,
    parameter int unsigned L2_LATENCY = 30,
    parameter int unsigned L2_LINES = 8192,
    parameter bit L2_ENABLE = 1,
    // 1: MainMemory.svと同じく,DRAMの範囲外のアドレスを折り返して読み書きする(切り分け用).
    parameter bit ALIAS_LIKE_MAINMEMORY = 0,
    // 0: VGAの読み出しを止める(切り分け用).
    parameter bit VGA_ENABLE = 1
) (
    input logic clock_in,     // ASICのコアのクロック
    input logic aclk,         // FPGA側のメモリ(AXI)のクロック
    input logic pix_clk,      // VGAの画素クロック
    input logic reset_in,
    input logic inv_dump_sig,

    output logic [ 7:0] vga_r,
    output logic [ 7:0] vga_g,
    output logic [ 7:0] vga_b,
    output logic        vga_hsync,
    output logic        vga_vsync,
    output logic        vga_de,
    output logic        vga_underflow,
    output logic [63:0] retired,
    l2_hits,
    l2_misses,
    output logic        link_addr_error
);
  assign retired = asic.system_i.top.minstret;
  localparam int unsigned W = COMMON_PARAMS::EXT_LINK_WIDTH;
  // フレームバッファのAXIアドレス (ASICから見て0x83f0_0000. test/linux/platform.dtsと合わせる).
  localparam logic [31:0] FB_AXI_ADDR = 32'h03f0_0000;

  logic link_clk;
  logic [W-1:0] link_req_data;
  logic link_req_valid;

  logic [W-1:0] link_rsp_data;
  logic link_rsp_valid;

  logic req_first, rsp_first, rsp_clk;

  logic [31:0] host_status;
  logic [7:0] host_byte;
  logic host_write, host_read, host_rvalid;
  // soc_top の ext_* はピンの内側で FF に入るので、ステータスは要求の 2 サイクル後に
  // ext_rdata_out_valid と一緒に返る。受信は SimUart に任せ、送信バイトの表示はここで行う。
  SimUart host (
      .clock(clock_in),
      .reset(reset_in),
      .rx_data(host_byte),
      .rx_valid(host_write),
      .rx_ready(host_status[9]),
      .tx_data(host_status[7:0]),
      .tx_valid(1'b0),
      .tx_ready(host_read)
  );
  import "DPI-C" function void print_char_verilator(input int ch);
  always_ff @(posedge clock_in)
    if (!reset_in && host_rvalid && host_status[8])
      print_char_verilator(32'(host_status[7:0]));
  soc_top asic (
      .clk_in(clock_in),
      .rstn_in(!reset_in),
      .cpu_rstn_in(!reset_in),
      .ext_mem_mode_in(1'b0),
      .ext_mem_en_in(host_read || host_write),
      .ext_we_in(host_write),
      .ext_addr_in('0),
      .ext_wdata_in({24'b0, host_byte}),
      .ext_rdata_out(host_status),
      .cpu_status_out(),
      .obs_out(),
      .ext_rdata_out_valid(host_rvalid),
      .data_out(link_req_data),
      .data_out_valid(link_req_valid),
      .data_out_first(req_first),
      .data_clk_out(link_clk),
      .data_in(link_rsp_data),
      .data_in_valid(link_rsp_valid),
      .data_in_first(rsp_first),
      .data_clk_in(rsp_clk)
  );

  // ---- LinkTarget のAXI ----
  logic [3:0] awid, bid;
  logic [31:0] awaddr;
  logic [7:0] awlen;
  logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic [63:0] wdata;
  logic [7:0] wstrb;
  logic [1:0] bresp;

  logic [3:0] m0_arid, m0_rid;
  logic [31:0] m0_araddr;
  logic [7:0] m0_arlen;
  logic [2:0] m0_arsize;
  logic [1:0] m0_arburst;
  logic m0_arvalid, m0_arready, m0_rvalid, m0_rready, m0_rlast;
  logic [63:0] m0_rdata;
  logic [1:0] m0_rresp;
  logic axi_error;

  logic hit_event, miss_event;
  always_ff @(posedge aclk) begin
    if (reset_in) begin
      l2_hits   <= 0;
      l2_misses <= 0;
    end else begin
      if (hit_event) l2_hits <= l2_hits + 1;
      if (miss_event) l2_misses <= l2_misses + 1;
      if (axi_error) $fatal(1, "LinkTarget AXI error");
    end
  end

  LinkTarget #(
      .W(W),
      .L2_LINES(L2_LINES),
      .L2_LATENCY(L2_LATENCY),
      .L2_ENABLE(L2_ENABLE),
      .FB_AXI_ADDR(FB_AXI_ADDR),
      .ASIC_DRAM_BASE(ALIAS_LIKE_MAINMEMORY ? 32'h0 : 32'h8000_0000),
      .DRAM_SIZE(ALIAS_LIKE_MAINMEMORY ? 64'h1_0000_0000 : 64'h0400_0000)
  ) fpga (
      .rst(reset_in),
      .link_clk(link_clk),
      .link_req_data(link_req_data),
      .link_req_valid(link_req_valid),
      .link_req_first(req_first),
      .link_rsp_first(rsp_first),
      .link_rsp_clk(rsp_clk),
      .link_rsp_data(link_rsp_data),
      .link_rsp_valid(link_rsp_valid),
      .aclk(aclk),
      .m_axi_awid(awid),
      .m_axi_awaddr(awaddr),
      .m_axi_awlen(awlen),
      .m_axi_awsize(),
      .m_axi_awburst(),
      .m_axi_awlock(),
      .m_axi_awcache(),
      .m_axi_awprot(),
      .m_axi_awqos(),
      .m_axi_awvalid(awvalid),
      .m_axi_awready(awready),
      .m_axi_wdata(wdata),
      .m_axi_wstrb(wstrb),
      .m_axi_wlast(wlast),
      .m_axi_wvalid(wvalid),
      .m_axi_wready(wready),
      .m_axi_bid(bid),
      .m_axi_bresp(bresp),
      .m_axi_bvalid(bvalid),
      .m_axi_bready(bready),
      .m_axi_arid(m0_arid),
      .m_axi_araddr(m0_araddr),
      .m_axi_arlen(m0_arlen),
      .m_axi_arsize(m0_arsize),
      .m_axi_arburst(m0_arburst),
      .m_axi_arlock(),
      .m_axi_arcache(),
      .m_axi_arprot(),
      .m_axi_arqos(),
      .m_axi_arvalid(m0_arvalid),
      .m_axi_arready(m0_arready),
      .m_axi_rid(m0_rid),
      .m_axi_rdata(m0_rdata),
      .m_axi_rresp(m0_rresp),
      .m_axi_rlast(m0_rlast),
      .m_axi_rvalid(m0_rvalid),
      .m_axi_rready(m0_rready),
      .l2_hit(hit_event),
      .l2_miss(miss_event),
      .axi_error(axi_error),
      .addr_error(link_addr_error)
  );

  // ---- VgaScanout のAXI(読み出しのみ) ----
  logic [3:0] m1_arid, m1_rid;
  logic [31:0] m1_araddr;
  logic [7:0] m1_arlen;
  logic [2:0] m1_arsize;
  logic [1:0] m1_arburst;
  logic m1_arvalid, m1_arready, m1_rvalid, m1_rready, m1_rlast;
  logic [63:0] m1_rdata;
  logic [1:0] m1_rresp;

  VgaScanout #(
      .FB_AXI_ADDR(FB_AXI_ADDR)
  ) vga (
      .rst(reset_in),
      .aclk(aclk),
      .m_axi_arid(m1_arid),
      .m_axi_araddr(m1_araddr),
      .m_axi_arlen(m1_arlen),
      .m_axi_arsize(m1_arsize),
      .m_axi_arburst(m1_arburst),
      .m_axi_arvalid(m1_arvalid),
      .m_axi_arready(m1_arready),
      .m_axi_rdata(m1_rdata),
      .m_axi_rresp(m1_rresp),
      .m_axi_rlast(m1_rlast),
      .m_axi_rvalid(m1_rvalid),
      .m_axi_rready(m1_rready),
      .pix_clk(pix_clk),
      .vga_r(vga_r),
      .vga_g(vga_g),
      .vga_b(vga_b),
      .vga_hsync(vga_hsync),
      .vga_vsync(vga_vsync),
      .vga_de(vga_de),
      .underflow(vga_underflow)
  );

  // ---- 読み出しの調停 ----
  logic [3:0] s_arid, s_rid;
  logic [31:0] s_araddr;
  logic [7:0] s_arlen;
  logic [2:0] s_arsize;
  logic [1:0] s_arburst;
  logic s_arvalid, s_arready, s_rvalid, s_rready, s_rlast;
  logic [63:0] s_rdata;
  logic [1:0] s_rresp;

  AxiReadArbiter arb (
      .aclk(aclk),
      .arst(reset_in),
      .m0_arid(m0_arid),
      .m0_araddr(m0_araddr),
      .m0_arlen(m0_arlen),
      .m0_arsize(m0_arsize),
      .m0_arburst(m0_arburst),
      .m0_arvalid(m0_arvalid),
      .m0_arready(m0_arready),
      .m0_rid(m0_rid),
      .m0_rdata(m0_rdata),
      .m0_rresp(m0_rresp),
      .m0_rlast(m0_rlast),
      .m0_rvalid(m0_rvalid),
      .m0_rready(m0_rready),
      .m1_arid(m1_arid),
      .m1_araddr(m1_araddr),
      .m1_arlen(m1_arlen),
      .m1_arsize(m1_arsize),
      .m1_arburst(m1_arburst),
      .m1_arvalid(VGA_ENABLE ? m1_arvalid : 1'b0),
      .m1_arready(m1_arready),
      .m1_rid(m1_rid),
      .m1_rdata(m1_rdata),
      .m1_rresp(m1_rresp),
      .m1_rlast(m1_rlast),
      .m1_rvalid(m1_rvalid),
      .m1_rready(m1_rready),
      .s_arid(s_arid),
      .s_araddr(s_araddr),
      .s_arlen(s_arlen),
      .s_arsize(s_arsize),
      .s_arburst(s_arburst),
      .s_arvalid(s_arvalid),
      .s_arready(s_arready),
      .s_rid(s_rid),
      .s_rdata(s_rdata),
      .s_rresp(s_rresp),
      .s_rlast(s_rlast),
      .s_rvalid(s_rvalid),
      .s_rready(s_rready)
  );

  AxiMemModel #(
      .LATENCY(MEM_LATENCY),
      .ALIAS  (ALIAS_LIKE_MAINMEMORY)
  ) mem (
      .aclk(aclk),
      .arst(reset_in),
      .s_axi_awid(awid),
      .s_axi_awaddr(awaddr),
      .s_axi_awlen(awlen),
      .s_axi_awvalid(awvalid),
      .s_axi_awready(awready),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wlast(wlast),
      .s_axi_wvalid(wvalid),
      .s_axi_wready(wready),
      .s_axi_bid(bid),
      .s_axi_bresp(bresp),
      .s_axi_bvalid(bvalid),
      .s_axi_bready(bready),
      .s_axi_arid(s_arid),
      .s_axi_araddr(s_araddr),
      .s_axi_arlen(s_arlen),
      .s_axi_arvalid(s_arvalid),
      .s_axi_arready(s_arready),
      .s_axi_rid(s_rid),
      .s_axi_rdata(s_rdata),
      .s_axi_rresp(s_rresp),
      .s_axi_rlast(s_rlast),
      .s_axi_rvalid(s_rvalid),
      .s_axi_rready(s_rready)
  );

  initial
    $display(
        "[Memory] L2=%0d hit_cycles=%0d DRAM_cycles=%0d (aclk)",
        fpga.USE_L2,
        fpga.USE_L2 ? L2_LATENCY : 0,
        mem.RESPONSE_CYCLES
    );

  // ---- 監視: リンクに未処理の要求があるのに何も流れない状態が続いたら,内部状態を表示して止める ----
  longint unsigned idle_cycles;
  logic link_pending;
  assign link_pending = asic.ext_link.ififo_cnt != 0 || asic.ext_link.dfifo_cnt != 0 ||
                        asic.ext_link.ost_cnt != 0 || link_req_valid;
  always_ff @(posedge clock_in) begin
    if (reset_in || !link_pending || link_req_valid || link_rsp_valid) begin
      idle_cycles <= 0;
    end else begin
      idle_cycles <= idle_cycles + 1;
      if (idle_cycles == 2_000_000) begin
        $display("[SimSystem] link stalled for %0d cycles", idle_cycles);
        $display(
            "  ExtLink: ififo=%0d dfifo=%0d ost=%0d req_valid=%0d beats_left=%0d s_req_ready=%0d rsp_beats=%0d",
            asic.ext_link.ififo_cnt, asic.ext_link.dfifo_cnt, asic.ext_link.ost_cnt, link_req_valid,
            asic.ext_link.req_beats_left, asic.ext_link.s_req_ready, asic.ext_link.rsp_beats);
        $display(
            "  LinkTarget: state=%0d req_ready=%0d cmd_empty=%0d cmd_wfree=%0d rsp_empty=%0d rsp_wfree=%0d tx_left=%0d rx_cnt=%0d",
            fpga.state, asic.can_send, fpga.cmd_empty, fpga.cmd_wfree, fpga.rsp_empty,
            fpga.rsp_wfree, fpga.tx_left, fpga.rx_cnt);
        $display(
            "  AXI: awvalid=%0d awready=%0d wvalid=%0d wready=%0d bvalid=%0d bready=%0d m0_arvalid=%0d m0_arready=%0d m0_rvalid=%0d m0_rready=%0d",
            awvalid, awready, wvalid, wready, bvalid, bready, m0_arvalid, m0_arready, m0_rvalid,
            m0_rready);
        $display(
            "  Arbiter: ar_busy=%0d order_cnt=%0d m1_arvalid=%0d s_arvalid=%0d s_arready=%0d s_rvalid=%0d s_rready=%0d",
            arb.ar_busy, arb.order_cnt, m1_arvalid, s_arvalid, s_arready, s_rvalid, s_rready);
        $display("  Mem: awq=%0d bq=%0d r_active=%0d", mem.awq.size(), mem.bq.size(), mem.r_active);
        $display("  VGA: fetching=%0d in_burst=%0d burst_cnt=%0d", vga.fetching, vga.in_burst,
                 vga.burst_cnt);
        $finish;
      end
    end
  end

  // ---- 監視: 一定サイクルごとにコミット数,特権レベル,ALの先頭のPCを表示する ----
  // (例外/割り込みの表示は Renamer.sv の TRAPLOG_EN. Makefileで定義している)
  // リンクの使用率と要求の内訳も区間ごとに表示する.
  localparam longint unsigned MON_INTERVAL = 2_000_000;
  longint unsigned mon_cnt;
  longint unsigned m_dwr32, m_dpromo, m_ipromo, m_pf;
  longint unsigned
      m_req_busy, m_rsp_busy, m_dwr, m_drd_lead, m_drd_fol, m_ird_lead, m_ird_fol, m_mmio;
  always_ff @(posedge clock_in) begin
    if (reset_in) begin
      mon_cnt <= 0;
      m_req_busy <= 0;
      m_rsp_busy <= 0;
      m_dwr <= 0;
      m_drd_lead <= 0;
      m_drd_fol <= 0;
      m_ird_lead <= 0;
      m_ird_fol <= 0;
      m_mmio <= 0;
      m_dwr32 <= 0;
      m_dpromo <= 0;
      m_ipromo <= 0;
      m_pf <= 0;
    end else begin
      automatic logic dpop = asic.ext_link.dfifo_pop != 0;
      automatic logic dwr32 = asic.ext_link.dfifo_pop == 3'd4;
      automatic logic ipop = asic.ext_link.ififo_pop;
      automatic
      logic
      fol = asic.ext_link.ost_push && asic.ext_link.ost_push_data.etype == asic.ext_link.E_FOL;
      automatic
      logic
      promo = asic.ext_link.ost_push && asic.ext_link.ost_push_data.etype == asic.ext_link.E_PROMO;
      mon_cnt <= mon_cnt + 1;
      m_req_busy <= m_req_busy + 64'(link_req_valid);
      m_rsp_busy <= m_rsp_busy + 64'(link_rsp_valid);
      m_dwr <= m_dwr + 64'(dpop && !dwr32 && asic.ext_link.dfifo[asic.ext_link.dfifo_rp].is_write);
      m_dwr32 <= m_dwr32 + 64'(dwr32);
      m_drd_lead <= m_drd_lead + 64'(dpop && !asic.ext_link.dfifo[asic.ext_link.dfifo_rp].is_write && !fol && !promo);
      m_dpromo <= m_dpromo + 64'(dpop && promo);
      m_ipromo <= m_ipromo + 64'(ipop && promo);
      m_pf <= m_pf + 64'(asic.ext_link.pf_issue);
      m_drd_fol <= m_drd_fol + 64'(dpop && fol);
      m_ird_lead <= m_ird_lead + 64'(ipop && !fol && !promo);
      m_ird_fol <= m_ird_fol + 64'(ipop && fol);
      m_mmio <= m_mmio + 64'(asic.ext_link.mfifo_pop);
      if (mon_cnt % MON_INTERVAL == MON_INTERVAL - 1) begin
        $display("[MON] cycle=%0d minstret=%0d priv=%0d al_head_pc=%h", mon_cnt + 1,
                 asic.system_i.top.minstret, asic.system_i.top.priv_rval,
                 asic.system_i.top.renamer.al_meta_heads[0].op_vaddr);
        $display(
            "[MON]   link req_busy=%0d%% rsp_busy=%0d%% | D wr8=%0d wr32=%0d rd_lead=%0d rd_fol=%0d | I lead=%0d fol=%0d | promo D=%0d I=%0d pf=%0d | mmio=%0d",
            m_req_busy * 100 / MON_INTERVAL, m_rsp_busy * 100 / MON_INTERVAL, m_dwr, m_dwr32,
            m_drd_lead, m_drd_fol, m_ird_lead, m_ird_fol, m_dpromo, m_ipromo, m_pf, m_mmio);
        m_req_busy <= 0;
        m_rsp_busy <= 0;
        m_dwr <= 0;
        m_drd_lead <= 0;
        m_drd_fol <= 0;
        m_ird_lead <= 0;
        m_ird_fol <= 0;
        m_mmio <= 0;
        m_dwr32 <= 0;
        m_dpromo <= 0;
        m_ipromo <= 0;
        m_pf <= 0;
      end
    end
  end

`ifdef AXI_WTRACE
  int unsigned wtrace_n = 0;
  always_ff @(posedge aclk) begin
    if (wtrace_n < 200) begin
      if (awvalid && awready) begin
        $display("[WTRACE] AW addr=%h len=%0d", fpga.m_axi_awaddr, awlen);
        wtrace_n++;
      end
      if (wvalid && wready) begin
        $display("[WTRACE] W  data=%h strb=%h last=%0d awq=%0d", fpga.m_axi_wdata,
                 fpga.m_axi_wstrb, wlast, mem.awq.size());
        wtrace_n++;
      end
      if (bvalid && bready) begin
        $display("[WTRACE] B");
        wtrace_n++;
      end
    end
  end
`endif

  // AXIのエラーは表示して止める.
  always_ff @(posedge aclk) begin
    if (axi_error) begin
      $display("[SimSystem] AXI error response");
      $finish;
    end
  end

endmodule
