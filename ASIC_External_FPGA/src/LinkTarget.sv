`timescale 1ns / 1ps
// [2026-12-15] ASIC(ExtLink.sv)と接続するFPGA側の回路.
//
// リンクから受け取った要求をAXI4(64bit)のマスタとしてメモリ(MIGのAXI,PSのS_AXI_HPなど)に出し,
// 読み出したデータをリンクで返す. プロトコルはASIC/src/ExtLink.svの先頭のコメントを参照.
//
//   ASIC --link--> [link_clk側: 受信 -> cmd FIFO] ==非同期FIFO==> [aclk側: AXIマスタ]
//   ASIC <--link-- [link_clk側: 送信 <- rsp FIFO] <==非同期FIFO== [aclk側: AXIマスタ]
//
// - link_clkはASICから来るクロックをそのまま(BUFG経由で)使う. 入力は立ち上がりでサンプルし,
//   出力も立ち上がりで変える(ExtLinkの規約どおり).
// - [2026-12-15] 読み出しは最大 MAX_RD_OST 個までAXIに続けて出す(応答を待たない). ARIDは全て同じなので
//   Rは出した順に返り,リンクの応答も受け取った順になる.
//   書き込みも最大 MAX_WR_OST 個まで書き込み応答(B)を待たずに続けて出す.
//   順番を守るため,同じライン(32B)に対して,完了していない書き込みがある間はその読み出しを出さず,
//   完了していない読み出しがある間はその書き込みを出さない. これで要求は受け取った順に処理されたのと同じになる.
// - 読み出しの大きさ: 8B(1ビート), 16B(INCR 2ビート), 32B(INCR 4ビート, 32B境界).
// - 書き込みの大きさ: 8B(1ビート, cmd 11はbyteマスク付き), 32B(INCR 4ビート, 32B境界).
// - rstはASICのCPUリセット(cpu_rstn)と連動させること. リセット中はlink_clkが止まる.
//   注意: AXIのトランザクション中にリセットすると,AXIの規約違反になる場合がある.
// - DRAMの範囲外(ASIC_DRAM_BASE〜+DRAM_SIZE)の要求はAXIに出さず,読み出しは0を返し,書き込みは捨てる.
//   CPUが投機的に範囲外を読む場合があるため(シミュレーションで物理アドレス0x20の読み出しを確認).

module LinkTarget #(
    parameter int unsigned W = 16,  // リンクの幅. ASIC側のEXT_LINK_WIDTHと同じにする.
    // ASICから見たDRAMの先頭アドレスと,それに対応するAXIのアドレス.
    parameter logic [31:0] ASIC_DRAM_BASE = 32'h8000_0000,
    parameter logic [31:0] AXI_DRAM_BASE = 32'h0000_0000,
    // DRAMの大きさ(byte). この範囲外の要求はAXIに出さない(読み出しは0を返し,書き込みは捨てる).
    parameter longint unsigned DRAM_SIZE = 64'h0400_0000,
    parameter int unsigned AXI_ADDR_WIDTH = 32,
    parameter int unsigned AXI_ID_WIDTH = 4,
    parameter int unsigned CMD_FIFO_DEPTH = 16,
    parameter int unsigned RSP_FIFO_DEPTH = 8,
    // AXIに同時に出しておける読み出しの数.
    parameter int unsigned MAX_RD_OST = 8,
    // AXIに同時に出しておける書き込みの数.
    parameter int unsigned MAX_WR_OST = 8,
    parameter bit L2_ENABLE = 1,
    parameter int unsigned L2_LINES = 8192,
    parameter int unsigned L2_LATENCY = 30,
    parameter logic [AXI_ADDR_WIDTH-1:0] FB_AXI_ADDR = AXI_ADDR_WIDTH'(AXI_DRAM_BASE + 32'h03f0_0000)
) (
    input logic rst,  // 非同期,Highでリセット

    // ---- リンク (link_clk) ----
    input  logic         link_clk,
    input  logic [W-1:0] link_req_data,
    input  logic         link_req_valid,
    input  logic         link_req_first,
    output logic         link_rsp_clk,
    link_rsp_first,
    output logic [W-1:0] link_rsp_data,
    output logic         link_rsp_valid,

    // ---- AXI4マスタ (aclk) ----
    input logic aclk,

    output logic [  AXI_ID_WIDTH-1:0] m_axi_awid,
    output logic [AXI_ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [               7:0] m_axi_awlen,
    output logic [               2:0] m_axi_awsize,
    output logic [               1:0] m_axi_awburst,
    output logic                      m_axi_awlock,
    output logic [               3:0] m_axi_awcache,
    output logic [               2:0] m_axi_awprot,
    output logic [               3:0] m_axi_awqos,
    output logic                      m_axi_awvalid,
    input  logic                      m_axi_awready,

    output logic [63:0] m_axi_wdata,
    output logic [ 7:0] m_axi_wstrb,
    output logic        m_axi_wlast,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,

    input  logic [AXI_ID_WIDTH-1:0] m_axi_bid,
    input  logic [             1:0] m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output logic                    m_axi_bready,

    output logic [  AXI_ID_WIDTH-1:0] m_axi_arid,
    output logic [AXI_ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [               7:0] m_axi_arlen,
    output logic [               2:0] m_axi_arsize,
    output logic [               1:0] m_axi_arburst,
    output logic                      m_axi_arlock,
    output logic [               3:0] m_axi_arcache,
    output logic [               2:0] m_axi_arprot,
    output logic [               3:0] m_axi_arqos,
    output logic                      m_axi_arvalid,
    input  logic                      m_axi_arready,

    input  logic [AXI_ID_WIDTH-1:0] m_axi_rid,
    input  logic [            63:0] m_axi_rdata,
    input  logic [             1:0] m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output logic                    m_axi_rready,

    // 応答エラー(SLVERR/DECERR)を受け取ったら1になる(リセットまで保持). LEDなどに出す.
    output logic axi_error,
    // DRAMの範囲外への要求が来たら1になる(リセットまで保持).
    output logic addr_error,
    output logic l2_hit,
    l2_miss
);

  // aclk側のリセット(非同期アサート,同期ネゲート).
  logic arst;
  (* ASYNC_REG = "TRUE" *) logic [1:0] arst_sync;
  always_ff @(posedge aclk or posedge rst) begin
    if (rst) arst_sync <= 2'b11;
    else arst_sync <= {arst_sync[0], 1'b0};
  end
  assign arst = arst_sync[1];

  // 固定の AXI 属性 (64-bit INCR) はそのまま外部へ出す。
  // L2 無効時は従来の複数 outstanding の経路に直結する。
  logic [AXI_ID_WIDTH-1:0] cpu_awid, cpu_bid, cpu_arid, cpu_rid;
  logic [AXI_ADDR_WIDTH-1:0] cpu_awaddr, cpu_araddr;
  logic [7:0] cpu_awlen, cpu_arlen, cpu_wstrb;
  logic [63:0] cpu_wdata, cpu_rdata;
  logic [1:0] cpu_bresp, cpu_rresp;
  logic cpu_awvalid, cpu_awready, cpu_wvalid, cpu_wready, cpu_wlast;
  logic cpu_bvalid, cpu_bready, cpu_arvalid, cpu_arready, cpu_rvalid, cpu_rready, cpu_rlast;

`ifdef EXTERNAL_DELAY
  localparam bit USE_L2 = L2_ENABLE;
`else
  localparam bit USE_L2 = 0;
`endif
  if (USE_L2) begin : g_l2
    BlockingL2 #(
        .LINES(L2_LINES),
        .HIT_LATENCY(L2_LATENCY),
        .FB_BASE(FB_AXI_ADDR),
        .ADDR_WIDTH(AXI_ADDR_WIDTH),
        .ID_WIDTH(AXI_ID_WIDTH)
    ) cache (
        .aclk,
        .arst,
        .hit_event(l2_hit),
        .miss_event(l2_miss),
        .s_awid(cpu_awid),
        .m_awid(m_axi_awid),
        .s_awaddr(cpu_awaddr),
        .m_awaddr(m_axi_awaddr),
        .s_awlen(cpu_awlen),
        .m_awlen(m_axi_awlen),
        .s_awvalid(cpu_awvalid),
        .m_awvalid(m_axi_awvalid),
        .s_awready(cpu_awready),
        .m_awready(m_axi_awready),
        .s_wdata(cpu_wdata),
        .m_wdata(m_axi_wdata),
        .s_wstrb(cpu_wstrb),
        .m_wstrb(m_axi_wstrb),
        .s_wlast(cpu_wlast),
        .m_wlast(m_axi_wlast),
        .s_wvalid(cpu_wvalid),
        .m_wvalid(m_axi_wvalid),
        .s_wready(cpu_wready),
        .m_wready(m_axi_wready),
        .s_bid(cpu_bid),
        .m_bid(m_axi_bid),
        .s_bresp(cpu_bresp),
        .m_bresp(m_axi_bresp),
        .s_bvalid(cpu_bvalid),
        .m_bvalid(m_axi_bvalid),
        .s_bready(cpu_bready),
        .m_bready(m_axi_bready),
        .s_arid(cpu_arid),
        .m_arid(m_axi_arid),
        .s_araddr(cpu_araddr),
        .m_araddr(m_axi_araddr),
        .s_arlen(cpu_arlen),
        .m_arlen(m_axi_arlen),
        .s_arvalid(cpu_arvalid),
        .m_arvalid(m_axi_arvalid),
        .s_arready(cpu_arready),
        .m_arready(m_axi_arready),
        .s_rid(cpu_rid),
        .m_rid(m_axi_rid),
        .s_rdata(cpu_rdata),
        .m_rdata(m_axi_rdata),
        .s_rresp(cpu_rresp),
        .m_rresp(m_axi_rresp),
        .s_rlast(cpu_rlast),
        .m_rlast(m_axi_rlast),
        .s_rvalid(cpu_rvalid),
        .m_rvalid(m_axi_rvalid),
        .s_rready(cpu_rready),
        .m_rready(m_axi_rready)
    );
  end else begin : g_direct
    assign l2_hit = 0;
    assign l2_miss = 0;
    assign m_axi_awid = cpu_awid;
    assign m_axi_awaddr = cpu_awaddr;
    assign m_axi_awlen = cpu_awlen;
    assign m_axi_awvalid = cpu_awvalid;
    assign cpu_awready = m_axi_awready;
    assign m_axi_wdata = cpu_wdata;
    assign m_axi_wstrb = cpu_wstrb;
    assign m_axi_wlast = cpu_wlast;
    assign m_axi_wvalid = cpu_wvalid;
    assign cpu_wready = m_axi_wready;
    assign cpu_bid = m_axi_bid;
    assign cpu_bresp = m_axi_bresp;
    assign cpu_bvalid = m_axi_bvalid;
    assign m_axi_bready = cpu_bready;
    assign m_axi_arid = cpu_arid;
    assign m_axi_araddr = cpu_araddr;
    assign m_axi_arlen = cpu_arlen;
    assign m_axi_arvalid = cpu_arvalid;
    assign cpu_arready = m_axi_arready;
    assign cpu_rid = m_axi_rid;
    assign cpu_rdata = m_axi_rdata;
    assign cpu_rresp = m_axi_rresp;
    assign cpu_rlast = m_axi_rlast;
    assign cpu_rvalid = m_axi_rvalid;
    assign m_axi_rready = cpu_rready;
  end

  initial begin
    if (!(W == 8 || W == 16 || W == 32)) begin
      $error("[LinkTarget.sv] W must be 8, 16 or 32 (%0d)", W);
    end
  end

  localparam logic [1:0] CMD_RD_D = 2'b00;
  localparam logic [1:0] CMD_RD_I = 2'b01;
  localparam logic [1:0] CMD_WR_D = 2'b10;
  localparam logic [1:0] CMD_WR_M = 2'b11;  // マスク付き書き込み (D$を通さないst)

  localparam int unsigned HDR_BEATS = 32 / W;
  localparam int unsigned WR_BEATS = 96 / W;
  localparam int unsigned WR_M_BEATS = 128 / W;
  localparam int unsigned WR_32_BEATS = 288 / W;
  localparam int unsigned CMD_BITS = 288;
  localparam int unsigned RSP_8_BEATS = 64 / W;
  localparam int unsigned RSP_16_BEATS = 128 / W;
  localparam int unsigned RSP_32_BEATS = 256 / W;
  localparam int unsigned BEAT_CNT_WIDTH = $clog2(WR_32_BEATS + 1);

  // 読み出しの種類 (応答の長さ)
  localparam logic [1:0] RK_8 = 2'd0;
  localparam logic [1:0] RK_16 = 2'd1;
  localparam logic [1:0] RK_32 = 2'd2;

  // ===============================================================================================
  // link_clk側: 受信
  // ===============================================================================================
  // 要求パケット: [31:0]ヘッダ ([31:30] cmd, [29] cmd 00のとき32B読み出し, [28:0] addr[31:3]),
  //             [95:32] 書き込みデータ (cmd 10 + ext のときは [287:32] の32B),
  //             [103:96] byteマスク (cmd 11のみ)
  logic cmd_wen;
  logic [CMD_BITS-1:0] cmd_wdata;
  logic [$clog2(CMD_FIFO_DEPTH):0] cmd_wfree;

  // ピンの入力は一度レジスタで受ける(IOBに入れる).
  (* IOB = "TRUE" *) logic [W-1:0] in_data_q;
  logic xfer_q;  // 直前の立ち上がりで1ビート受け取った
  logic [CMD_BITS-1:0] rx_buf;
  logic [BEAT_CNT_WIDTH-1:0] rx_cnt;
  logic first_q;
  // 1 grant reserves one command slot until the complete packet enters the FIFO.
  logic [$clog2(CMD_FIFO_DEPTH):0] reserved;
  logic grant;
  assign link_rsp_clk = ~link_clk;


  always_comb begin
    automatic logic [CMD_BITS-1:0] buf_next;
    automatic logic [BEAT_CNT_WIDTH-1:0] cnt_next;
    buf_next = first_q ? '0 : rx_buf;
    buf_next[(first_q?0 : 32'(rx_cnt))*W+:W] = in_data_q;
    cnt_next = first_q ? BEAT_CNT_WIDTH'(1) : rx_cnt + 1'b1;
    cmd_wen = 0;
    cmd_wdata = buf_next;
    if (xfer_q) begin
      if ((cnt_next == BEAT_CNT_WIDTH'(HDR_BEATS) &&
           (buf_next[31:30] == CMD_RD_D || buf_next[31:30] == CMD_RD_I)) ||
          (cnt_next == BEAT_CNT_WIDTH'(WR_BEATS) && buf_next[31:29] == {CMD_WR_D, 1'b0}) ||
          (cnt_next == BEAT_CNT_WIDTH'(WR_M_BEATS) && buf_next[31:30] == CMD_WR_M) ||
          cnt_next == BEAT_CNT_WIDTH'(WR_32_BEATS)) begin
        cmd_wen = 1;
      end
    end
  end

  always_ff @(posedge link_clk or posedge rst) begin
    if (rst) begin
      in_data_q <= '0;
      xfer_q <= 0;
      rx_buf <= '0;
      rx_cnt <= '0;
      reserved <= '0;
      first_q <= 0;
    end else begin
      in_data_q <= link_req_data;
      xfer_q <= link_req_valid;
      first_q <= link_req_first;
      reserved <= reserved + ($clog2(
          CMD_FIFO_DEPTH
      ) + 1)'(grant) - ($clog2(
          CMD_FIFO_DEPTH
      ) + 1)'(cmd_wen);
      if (xfer_q) begin
        rx_buf <= cmd_wen ? '0 : cmd_wdata;
        rx_cnt <= cmd_wen ? '0 : (first_q ? BEAT_CNT_WIDTH'(1) : rx_cnt + 1'b1);
      end
    end
  end

  // ===============================================================================================
`ifdef VERILATOR_COMPILE
  always @(posedge link_clk) begin
    if (!rst && xfer_q && first_q != (rx_cnt == 0)) $fatal(1, "Invalid request boundary");
    if (!rst && cmd_wen && (reserved == 0 || cmd_wfree == 0)) $fatal(1, "Unreserved command");
  end
`endif
  // link_clk側: 送信
  // ===============================================================================================
  // 応答: [257:256] 種類(RK_*), [255:0] データ(下位から詰める)
  localparam int unsigned RSP_BITS = 2 + 256;
  logic rsp_ren;
  logic rsp_empty;
  logic [RSP_BITS-1:0] rsp_rdata;
  logic [255:0] tx_buf;
  logic [BEAT_CNT_WIDTH-1:0] tx_left;

  assign grant   = tx_left == 0 && rsp_empty && reserved < cmd_wfree;
  assign rsp_ren = (tx_left == 0) && !rsp_empty;

  always_ff @(posedge link_clk or posedge rst) begin
    if (rst) begin
      link_rsp_first <= 0;
      tx_buf <= '0;
      tx_left <= '0;
      link_rsp_valid <= 0;
      link_rsp_data <= '0;
    end else begin
      link_rsp_first <= rsp_ren;
      if (tx_left != 0) begin
        link_rsp_valid <= 1;
        link_rsp_data <= tx_buf[W-1:0];
        tx_buf <= tx_buf >> W;
        tx_left <= tx_left - 1'b1;
      end else if (!rsp_empty) begin
        link_rsp_valid <= 1;
        link_rsp_data <= rsp_rdata[W-1:0];
        tx_buf <= rsp_rdata[255:0] >> W;
        case (rsp_rdata[257:256])
          RK_8:    tx_left <= BEAT_CNT_WIDTH'(RSP_8_BEATS - 1);
          RK_16:   tx_left <= BEAT_CNT_WIDTH'(RSP_16_BEATS - 1);
          default: tx_left <= BEAT_CNT_WIDTH'(RSP_32_BEATS - 1);
        endcase
      end else begin
        link_rsp_valid <= 0;
        link_rsp_data  <= W'(grant);
      end
    end
  end

  // ===============================================================================================
  // クロックをまたぐFIFO
  // ===============================================================================================
  logic cmd_ren;
  logic cmd_empty;
  logic [CMD_BITS-1:0] cmd_rdata;

  AsyncFifo #(
      .WIDTH(CMD_BITS),
      .DEPTH(CMD_FIFO_DEPTH)
  ) cmd_fifo (
      .wclk(link_clk),
      .wrst(rst),
      .wen(cmd_wen),
      .wdata(cmd_wdata),
      .wfull(),
      .wfree_cnt(cmd_wfree),
      .rclk(aclk),
      .rrst(arst),
      .ren(cmd_ren),
      .rdata(cmd_rdata),
      .rempty(cmd_empty)
  );

  logic rsp_wen;
  logic [RSP_BITS-1:0] rsp_wdata;
  logic [$clog2(RSP_FIFO_DEPTH):0] rsp_wfree;

  AsyncFifo #(
      .WIDTH(RSP_BITS),
      .DEPTH(RSP_FIFO_DEPTH)
  ) rsp_fifo (
      .wclk(aclk),
      .wrst(arst),
      .wen(rsp_wen),
      .wdata(rsp_wdata),
      .wfull(),
      .wfree_cnt(rsp_wfree),
      .rclk(link_clk),
      .rrst(rst),
      .ren(rsp_ren),
      .rdata(rsp_rdata),
      .rempty(rsp_empty)
  );

  // ===============================================================================================
  // aclk側: AXIマスタ
  // ===============================================================================================
  function automatic logic in_dram(input logic [31:0] a, input logic [31:0] len);
    return 64'(a) >= 64'(ASIC_DRAM_BASE) && 64'(a) + 64'(len) <= 64'(ASIC_DRAM_BASE) + DRAM_SIZE;
  endfunction

  function automatic logic [AXI_ADDR_WIDTH-1:0] to_axi_addr(input logic [31:0] a);
    return AXI_ADDR_WIDTH'(a - ASIC_DRAM_BASE + AXI_DRAM_BASE);
  endfunction

  // 固定値
  always_comb begin
    cpu_awid = '0;
    m_axi_awsize = 3'b011;  // 8B
    m_axi_awburst = 2'b01;  // INCR
    m_axi_awlock = 0;
    m_axi_awcache = 4'b0011;
    m_axi_awprot = 3'b000;
    m_axi_awqos = 4'd0;
    cpu_arid = '0;  // 全て同じID: Rは出した順に返る
    m_axi_arsize = 3'b011;
    m_axi_arburst = 2'b01;
    m_axi_arlock = 0;
    m_axi_arcache = 4'b0011;
    m_axi_arprot = 3'b000;
    m_axi_arqos = 4'd0;
  end

  // ---- 読み出しの記録 (出した順). fake: DRAMの範囲外なのでAXIに出さず0を返すもの ----
  // line0/line1: 読み出す範囲の最初と最後のライン(32B). 書き込みとの順番の判定に使う.
  localparam int unsigned RT_IDX_WIDTH = (MAX_RD_OST > 1) ? $clog2(MAX_RD_OST) : 1;
  localparam int unsigned WT_IDX_WIDTH = (MAX_WR_OST > 1) ? $clog2(MAX_WR_OST) : 1;
  typedef struct packed {
    logic [1:0] kind;
    logic fake;
    logic [26:0] line0;
    logic [26:0] line1;
  } rtrk_t;
  rtrk_t rtrk[MAX_RD_OST];
  logic [RT_IDX_WIDTH-1:0] rtrk_wp, rtrk_rp;
  logic [RT_IDX_WIDTH:0] rtrk_cnt;
  logic rtrk_push, rtrk_pop;
  rtrk_t rtrk_push_data;

  function automatic logic [RT_IDX_WIDTH-1:0] rt_inc(input logic [RT_IDX_WIDTH-1:0] p);
    return (p == RT_IDX_WIDTH'(MAX_RD_OST - 1)) ? '0 : p + 1'b1;
  endfunction

  // ---- 書き込みの記録 (出した順. Bも同じ順で返る) ----
  logic [26:0] wtrk[MAX_WR_OST];
  logic wtrk_valid[MAX_WR_OST];
  logic [WT_IDX_WIDTH-1:0] wtrk_wp, wtrk_rp;
  logic [WT_IDX_WIDTH:0] wtrk_cnt;
  logic wtrk_push, wtrk_pop;

  function automatic logic [WT_IDX_WIDTH-1:0] wt_inc(input logic [WT_IDX_WIDTH-1:0] p);
    return (p == WT_IDX_WIDTH'(MAX_WR_OST - 1)) ? '0 : p + 1'b1;
  endfunction

  // ---- 要求の取り出し ----
  typedef enum logic [1:0] {
    S_IDLE,
    S_WR  // AWとWを出している
  } state_t;
  state_t state;

  logic [1:0] head_cmd;
  logic head_ext;
  logic head_is_wr;
  logic [1:0] head_kind;
  logic [31:0] head_addr;  // 32Bの要求は32B境界にそろえたもの
  logic [31:0] head_len;
  logic head_outside;
  logic [26:0] head_line0, head_line1;
  logic rd_conflict, wr_conflict;
  logic rd_can_issue, wr_can_issue;

  always_comb begin
    head_cmd   = cmd_rdata[31:30];
    head_ext   = cmd_rdata[29];
    head_is_wr = (head_cmd == CMD_WR_D || head_cmd == CMD_WR_M);
    head_kind  = (head_cmd == CMD_RD_I) ? RK_16 : (head_ext ? RK_32 : RK_8);
    head_addr  = {cmd_rdata[28:0], 3'b000};
    if (head_ext && (head_cmd == CMD_RD_D || head_cmd == CMD_WR_D)) begin
      head_addr[4:0] = 5'b0;
      head_len = 32'd32;
    end else if (head_cmd == CMD_RD_I) begin
      head_len = 32'd16;
    end else begin
      head_len = 32'd8;
    end
    head_outside = !in_dram(head_addr, head_len);
    head_line0   = head_addr[31:5];
    head_line1   = 27'((head_addr + head_len - 32'd1) >> 5);

    // 同じラインの完了していない書き込み/読み出しがあるか.
    rd_conflict  = 0;
    for (int unsigned k = 0; k < MAX_WR_OST; k++) begin
      if (wtrk_valid[k] && wtrk[k] >= head_line0 && wtrk[k] <= head_line1) rd_conflict = 1;
    end
    wr_conflict = 0;
    for (int unsigned k = 0; k < MAX_RD_OST; k++) begin
      // rtrkの有効な範囲: rtrk_rpから rtrk_cnt 個
      if (32'((32'(k) + MAX_RD_OST - 32'(rtrk_rp)) % MAX_RD_OST) < 32'(rtrk_cnt) && !rtrk[k].fake &&
          rtrk[k].line0 <= head_line1 && rtrk[k].line1 >= head_line0) begin
        wr_conflict = 1;
      end
    end

    // 読み出しは,記録に空きがあり,応答の置き場所(rsp FIFO)が確保でき,ARのレジスタが空いているときに出す.
    // rsp FIFOは,まだ書いていない読み出し(rtrk_cnt)と書き込み中(rsp_wen)の分を引いて数える.
    rd_can_issue = (rtrk_cnt < (RT_IDX_WIDTH + 1)'(MAX_RD_OST)) &&
                   (32'(rtrk_cnt) + 32'(rsp_wen) < 32'(rsp_wfree)) && !cpu_arvalid && !rd_conflict;
    wr_can_issue = (wtrk_cnt < (WT_IDX_WIDTH + 1)'(MAX_WR_OST)) && !wr_conflict;
    cmd_ren = (state == S_IDLE) && !cmd_empty && (head_is_wr ? wr_can_issue : rd_can_issue);
  end

  // ---- AR, AW, W ----
  logic [255:0] wr_buf;
  logic [1:0] wr_idx;
  logic [1:0] wr_last_idx;
  logic aw_done;

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      state <= S_IDLE;
      cpu_awaddr <= '0;
      cpu_awlen <= '0;
      cpu_awvalid <= 0;
      cpu_wdata <= '0;
      cpu_wstrb <= '0;
      cpu_wlast <= 0;
      cpu_wvalid <= 0;
      cpu_araddr <= '0;
      cpu_arlen <= '0;
      cpu_arvalid <= 0;
      wr_buf <= '0;
      wr_idx <= '0;
      wr_last_idx <= '0;
      aw_done <= 0;
      axi_error <= 0;
      addr_error <= 0;
    end else begin
      if (cpu_arvalid && cpu_arready) cpu_arvalid <= 0;

      case (state)
        S_IDLE: begin
          if (cmd_ren) begin
            if (head_outside) begin
              // DRAMの範囲外: AXIには出さない. 書き込みは捨て,読み出しは0を返す(rtrkのfake).
              addr_error <= 1;
`ifdef VERILATOR_COMPILE
              $display("[LinkTarget] request outside DRAM is ignored: cmd=%0d ext=%0d addr=%h",
                       head_cmd, head_ext, head_addr);
`endif
            end else if (head_is_wr) begin
              automatic logic is32 = (head_cmd == CMD_WR_D) && head_ext;
              cpu_awaddr <= to_axi_addr(head_addr);
              cpu_awlen <= is32 ? 8'd3 : 8'd0;
              cpu_awvalid <= 1;
              aw_done <= 0;
              cpu_wdata <= cmd_rdata[95:32];
              cpu_wstrb <= (head_cmd == CMD_WR_M) ? cmd_rdata[103:96] : 8'hff;
              cpu_wlast <= !is32;
              cpu_wvalid <= 1;
              wr_buf <= cmd_rdata[287:32];
              wr_idx <= '0;
              wr_last_idx <= is32 ? 2'd3 : 2'd0;
              state <= S_WR;
            end else begin
              // 16Bの読み出しが8B境界から始まる場合もINCRの2ビートで読む(4KB境界をまたぐ場合は未対応).
              cpu_araddr  <= to_axi_addr(head_addr);
              cpu_arlen   <= (head_kind == RK_8) ? 8'd0 : (head_kind == RK_16 ? 8'd1 : 8'd3);
              cpu_arvalid <= 1;
            end
          end
        end

        S_WR: begin
          automatic logic aw_fin = aw_done || (cpu_awvalid && cpu_awready);
          automatic logic w_fin = 0;
          if (cpu_awvalid && cpu_awready) begin
            cpu_awvalid <= 0;
            aw_done <= 1;
          end
          if (cpu_wvalid && cpu_wready) begin
            if (wr_idx == wr_last_idx) begin
              cpu_wvalid <= 0;
              cpu_wlast  <= 0;
              w_fin = 1;
            end else begin
              automatic logic [1:0] n = wr_idx + 1'b1;
              wr_idx <= n;
              cpu_wdata <= wr_buf[n*64+:64];
              cpu_wlast <= (n == wr_last_idx);
            end
          end else if (!cpu_wvalid) begin
            w_fin = 1;
          end
          if (aw_fin && w_fin) state <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase

      if (cpu_rvalid && cpu_rready && cpu_rresp[1]) axi_error <= 1;
      if (cpu_bvalid && cpu_bready && cpu_bresp[1]) axi_error <= 1;
    end
  end

  // 出した読み出し/書き込みを記録する.
  always_comb begin
    rtrk_push = cmd_ren && !head_is_wr;
    rtrk_push_data = '{
        kind: head_kind,
        fake: head_outside,
        line0: head_line0,
        line1: head_line1
    };
    wtrk_push = cmd_ren && head_is_wr && !head_outside;
    cpu_bready = (wtrk_cnt != 0);
    wtrk_pop = cpu_bvalid && cpu_bready;
  end

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      wtrk_wp  <= '0;
      wtrk_rp  <= '0;
      wtrk_cnt <= '0;
      for (int unsigned k = 0; k < MAX_WR_OST; k++) wtrk_valid[k] <= 0;
    end else begin
      if (wtrk_pop) begin
        wtrk_valid[wtrk_rp] <= 0;
        wtrk_rp <= wt_inc(wtrk_rp);
      end
      if (wtrk_push) begin
        wtrk[wtrk_wp] <= head_line0;
        wtrk_valid[wtrk_wp] <= 1;
        wtrk_wp <= wt_inc(wtrk_wp);
      end
      wtrk_cnt <= wtrk_cnt + (WT_IDX_WIDTH + 1)'(wtrk_push) - (WT_IDX_WIDTH + 1)'(wtrk_pop);
    end
  end

  // ---- Rの受け取り: 記録の先頭から順に,rsp FIFOへ書く ----
  logic [2:0] rd_beat;
  logic [255:0] rd_buf;
  rtrk_t rtrk_head;

  always_comb begin
    rtrk_head  = rtrk[rtrk_rp];
    cpu_rready = (rtrk_cnt != 0) && !rtrk_head.fake;
    rtrk_pop   = (rtrk_cnt != 0) && (rtrk_head.fake || (cpu_rvalid && cpu_rlast));
  end

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      rtrk_wp <= '0;
      rtrk_rp <= '0;
      rtrk_cnt <= '0;
      rd_beat <= '0;
      rd_buf <= '0;
      rsp_wen <= 0;
      rsp_wdata <= '0;
    end else begin
      rsp_wen <= 0;
      if (rtrk_push) begin
        rtrk[rtrk_wp] <= rtrk_push_data;
        rtrk_wp <= rt_inc(rtrk_wp);
      end
      if (rtrk_cnt != 0) begin
        if (rtrk_head.fake) begin
          rsp_wen   <= 1;
          rsp_wdata <= {rtrk_head.kind, 256'h0};
        end else if (cpu_rvalid) begin
          automatic logic [255:0] buf_next = rd_buf;
          buf_next[rd_beat*64+:64] = cpu_rdata;
          if (cpu_rlast) begin
            rsp_wen <= 1;
            rsp_wdata <= {rtrk_head.kind, buf_next};
            rd_beat <= '0;
            rd_buf <= '0;
          end else begin
            rd_buf  <= buf_next;
            rd_beat <= rd_beat + 1'b1;
          end
        end
      end
      if (rtrk_pop) rtrk_rp <= rt_inc(rtrk_rp);
      rtrk_cnt <= rtrk_cnt + (RT_IDX_WIDTH + 1)'(rtrk_push) - (RT_IDX_WIDTH + 1)'(rtrk_pop);
    end
  end

endmodule
