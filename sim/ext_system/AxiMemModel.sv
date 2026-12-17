`timescale 1ns / 1ps
// [2026-12-15] シミュレーション用のAXI4スレーブのメモリ(64bit). DRAMの代わり.
// kernel.hex(32bit単位,MainMemory.svと同じ形式)をAXIアドレス0から読み込む.
// [2026-12-15] 読み出しはARを最大RD_QUEUE個まで受け付け,それぞれARを受けてからRESPONSE_CYCLESサイクル後に
// 受けた順に返す(パイプライン化されたDRAMのつもり). 書き込みも同様に複数受け付け,バーストに対応する.

module AxiMemModel #(
    parameter int unsigned MEM_BYTES = 64 * 1024 * 1024,
    parameter int unsigned LATENCY = 100,
    parameter int unsigned AXI_ADDR_WIDTH = 32,
    parameter int unsigned AXI_ID_WIDTH = 4,
    parameter string HEX_FILE = "kernel.hex",
    // 1: 範囲外のアドレスを折り返す(MainMemory.svと同じ挙動. 切り分け用).
    parameter bit ALIAS = 0,
    parameter int unsigned RD_QUEUE = 16
) (
    input logic aclk,
    input logic arst,

    input  logic [  AXI_ID_WIDTH-1:0] s_axi_awid,
    input  logic [AXI_ADDR_WIDTH-1:0] s_axi_awaddr,
    input  logic [               7:0] s_axi_awlen,
    input  logic                      s_axi_awvalid,
    output logic                      s_axi_awready,

    input  logic [63:0] s_axi_wdata,
    input  logic [ 7:0] s_axi_wstrb,
    input  logic        s_axi_wlast,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,

    output logic [AXI_ID_WIDTH-1:0] s_axi_bid,
    output logic [             1:0] s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready,

    input  logic [  AXI_ID_WIDTH-1:0] s_axi_arid,
    input  logic [AXI_ADDR_WIDTH-1:0] s_axi_araddr,
    input  logic [               7:0] s_axi_arlen,
    input  logic                      s_axi_arvalid,
    output logic                      s_axi_arready,

    output logic [AXI_ID_WIDTH-1:0] s_axi_rid,
    output logic [            63:0] s_axi_rdata,
    output logic [             1:0] s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready
);
  // EXTERNAL_DELAY 未定義時はパラメータを上書きしても最短応答に固定。
`ifdef EXTERNAL_DELAY
  localparam int unsigned RESPONSE_CYCLES = LATENCY;
`else
  localparam int unsigned RESPONSE_CYCLES = 1;
`endif
  localparam int unsigned NUM_WORDS32 = MEM_BYTES / 4;

  logic [31:0] mem[NUM_WORDS32];

  initial begin
    if (RESPONSE_CYCLES < 1) $fatal(1, "LATENCY must be positive");
    if (HEX_FILE != "") $readmemh(HEX_FILE, mem);
  end

  function automatic logic in_range(input logic [AXI_ADDR_WIDTH-1:0] a);
    return ALIAS || 64'(a) < 64'(MEM_BYTES);
  endfunction

  function automatic int unsigned word_idx(input logic [AXI_ADDR_WIDTH-1:0] a);
    return (32'(a >> 2) & ~32'd1) % NUM_WORDS32;
  endfunction

  function automatic logic [63:0] read64(input logic [AXI_ADDR_WIDTH-1:0] a);
    int unsigned i;
    if (!in_range(a)) return '0;
    i = word_idx(a);
    return {mem[i+1], mem[i]};
  endfunction

  longint unsigned now;

  // ------------------------------------------------------------------
  // 読み出し
  // ------------------------------------------------------------------
  typedef struct {
    logic [AXI_ADDR_WIDTH-1:0] addr;
    logic [7:0] len;
    logic [AXI_ID_WIDTH-1:0] id;
    longint unsigned ready_at;
  } ar_t;
  ar_t arq[$];

  logic r_active;
  logic [AXI_ADDR_WIDTH-1:0] raddr;
  logic [7:0] rlen;
  logic [7:0] rbeat;

  // readyはキューの大きさではなく,ノンブロッキングで更新するカウンタから作る
  // (always_ff内でキューを直接変えると,同じクロックの他のブロックとレースになるため).
  int unsigned arq_cnt;
  assign s_axi_arready = arq_cnt < RD_QUEUE;

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      now <= 0;
      arq_cnt <= 0;
      arq.delete();
      r_active <= 0;
      raddr <= '0;
      rlen <= '0;
      rbeat <= '0;
      s_axi_rid <= '0;
      s_axi_rdata <= '0;
      s_axi_rresp <= '0;
      s_axi_rlast <= 0;
      s_axi_rvalid <= 0;
    end else begin
      now <= now + 1;
      arq_cnt <= arq_cnt + 32'(s_axi_arvalid && s_axi_arready);
      if (s_axi_arvalid && s_axi_arready) begin
        ar_t e;
        e.addr = s_axi_araddr;
        e.len = s_axi_arlen;
        e.id = s_axi_arid;
        e.ready_at = now + 64'(RESPONSE_CYCLES) - 1;  // 登録した valid は次の立ち上がりで転送
        arq.push_back(e);
      end

      if (!r_active || (s_axi_rvalid && s_axi_rready && s_axi_rlast)) begin
        // 次の読み出しを始める
        if (arq.size() != 0 && arq[0].ready_at <= now) begin
          ar_t e;
          e = arq.pop_front();
          arq_cnt <= arq_cnt + 32'(s_axi_arvalid && s_axi_arready) - 1;
          r_active <= 1;
          raddr <= e.addr;
          rlen <= e.len;
          rbeat <= '0;
          s_axi_rid <= e.id;
          s_axi_rvalid <= 1;
          s_axi_rdata <= read64(e.addr);
          s_axi_rresp <= in_range(e.addr) ? 2'b00 : 2'b10;
          if (!in_range(e.addr)) $display("[AxiMemModel] read out of range: addr=%h", e.addr);
          s_axi_rlast <= (e.len == 0);
        end else begin
          r_active <= 0;
          s_axi_rvalid <= 0;
          s_axi_rlast <= 0;
        end
      end else if (s_axi_rvalid && s_axi_rready) begin
        automatic logic [AXI_ADDR_WIDTH-1:0] na = raddr + 8;
        raddr <= na;
        rbeat <= rbeat + 1'b1;
        s_axi_rdata <= read64(na);
        s_axi_rresp <= in_range(na) ? 2'b00 : 2'b10;
        s_axi_rlast <= (rbeat + 1'b1 == rlen);
      end
    end
  end

  // ------------------------------------------------------------------
  // 書き込み: AWを最大RD_QUEUE個受け付け,Wを受けた順に書き込む(バースト対応).
  // 最後のWを受けてからRESPONSE_CYCLESサイクル後に,受けた順にBを返す.
  // ------------------------------------------------------------------
  typedef struct {
    logic [AXI_ADDR_WIDTH-1:0] addr;
    logic [AXI_ID_WIDTH-1:0] id;
  } aw_t;
  aw_t awq[$];
  typedef struct {
    logic [AXI_ID_WIDTH-1:0] id;
    logic [1:0] resp;
    longint unsigned ready_at;
  } b_t;
  b_t bq[$];
  logic w_err;  // 今のバーストに範囲外があった

  int unsigned awq_cnt;
  assign s_axi_awready = awq_cnt < RD_QUEUE;
  assign s_axi_wready = awq_cnt != 0;

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      awq_cnt <= 0;
      awq.delete();
      bq.delete();
      w_err <= 0;
      s_axi_bid <= '0;
      s_axi_bresp <= '0;
      s_axi_bvalid <= 0;
    end else begin
      awq_cnt <= awq_cnt + 32'(s_axi_awvalid && s_axi_awready)
                 - 32'(s_axi_wvalid && s_axi_wready && s_axi_wlast);
      if (s_axi_awvalid && s_axi_awready) begin
        aw_t e;
        e.addr = s_axi_awaddr;
        e.id = s_axi_awid;
        awq.push_back(e);
      end
      if (s_axi_wvalid && s_axi_wready) begin
        automatic logic [AXI_ADDR_WIDTH-1:0] a = awq[0].addr;
        automatic logic err = w_err;
        if (in_range(a)) begin
          automatic int unsigned i = word_idx(a);
          for (int b = 0; b < 4; b++) begin
            if (s_axi_wstrb[b]) mem[i][b*8+:8] <= s_axi_wdata[b*8+:8];
            if (s_axi_wstrb[b+4]) mem[i+1][b*8+:8] <= s_axi_wdata[32+b*8+:8];
          end
        end else begin
          $display("[AxiMemModel] write out of range: addr=%h data=%h", a, s_axi_wdata);
          err = 1;
        end
        if (s_axi_wlast) begin
          b_t bb;
          bb.id = awq[0].id;
          bb.resp = err ? 2'b10 : 2'b00;
          bb.ready_at = now + 64'(RESPONSE_CYCLES) - 1;  // 登録した valid は次の立ち上がりで転送
          bq.push_back(bb);
          void'(awq.pop_front());
          w_err <= 0;
        end else begin
          awq[0].addr = a + 8;
          w_err <= err;
        end
      end
      // 消費と同時に次の応答を載せ、連続する単発書き込みでも空きを挟まない。
      if (!s_axi_bvalid || s_axi_bready) begin
        if (bq.size() != 0 && bq[0].ready_at <= now) begin
          b_t bb;
          bb = bq.pop_front();
          s_axi_bid <= bb.id;
          s_axi_bresp <= bb.resp;
          s_axi_bvalid <= 1;
        end else begin
          s_axi_bvalid <= 0;
        end
      end
    end
  end

endmodule
