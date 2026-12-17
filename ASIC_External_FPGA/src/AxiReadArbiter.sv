`timescale 1ns / 1ps
// [2026-12-15] AXI4の読み出しチャネル(AR/R)を2つのマスタで共有する調停回路.
//   M0: LinkTarget (CPUからのアクセス), M1: VgaScanout (画面の読み出し)
// 書き込みチャネル(AW/W/B)はLinkTargetだけが使うので,この回路を通さず直接つなぐ.
// [2026-12-15] 読み出しを複数同時に通す(最大ORDER_DEPTH個). ARは両方が要求していれば交互に通す.
// スレーブへのARIDは全て0にするので,Rは通した順に返る. 通した順(どちらのマスタか)を記録しておき,
// Rをその順にマスタへ返す.

module AxiReadArbiter #(
    parameter int unsigned AXI_ADDR_WIDTH = 32,
    parameter int unsigned AXI_ID_WIDTH = 4,
    // 同時に通しておける読み出しの数
    parameter int unsigned ORDER_DEPTH = 16
) (
    input logic aclk,
    input logic arst,

    // ---- M0 ----
    input  logic [  AXI_ID_WIDTH-1:0] m0_arid,
    input  logic [AXI_ADDR_WIDTH-1:0] m0_araddr,
    input  logic [               7:0] m0_arlen,
    input  logic [               2:0] m0_arsize,
    input  logic [               1:0] m0_arburst,
    input  logic                      m0_arvalid,
    output logic                      m0_arready,
    output logic [  AXI_ID_WIDTH-1:0] m0_rid,
    output logic [              63:0] m0_rdata,
    output logic [               1:0] m0_rresp,
    output logic                      m0_rlast,
    output logic                      m0_rvalid,
    input  logic                      m0_rready,

    // ---- M1 ----
    input  logic [  AXI_ID_WIDTH-1:0] m1_arid,
    input  logic [AXI_ADDR_WIDTH-1:0] m1_araddr,
    input  logic [               7:0] m1_arlen,
    input  logic [               2:0] m1_arsize,
    input  logic [               1:0] m1_arburst,
    input  logic                      m1_arvalid,
    output logic                      m1_arready,
    output logic [  AXI_ID_WIDTH-1:0] m1_rid,
    output logic [              63:0] m1_rdata,
    output logic [               1:0] m1_rresp,
    output logic                      m1_rlast,
    output logic                      m1_rvalid,
    input  logic                      m1_rready,

    // ---- スレーブ側 ----
    output logic [  AXI_ID_WIDTH-1:0] s_arid,
    output logic [AXI_ADDR_WIDTH-1:0] s_araddr,
    output logic [               7:0] s_arlen,
    output logic [               2:0] s_arsize,
    output logic [               1:0] s_arburst,
    output logic                      s_arvalid,
    input  logic                      s_arready,
    input  logic [  AXI_ID_WIDTH-1:0] s_rid,
    input  logic [              63:0] s_rdata,
    input  logic [               1:0] s_rresp,
    input  logic                      s_rlast,
    input  logic                      s_rvalid,
    output logic                      s_rready
);

  localparam int unsigned OIDX = $clog2(ORDER_DEPTH);

  // ---- AR: 選んだマスタのARを,スレーブが受け取るまで出し続ける ----
  logic ar_busy;
  logic ar_owner;    // 0: M0, 1: M1
  logic last_owner;  // 直前に通したマスタ(交互にするため)

  // ---- 通した順の記録 ----
  logic order_q[ORDER_DEPTH];
  logic [OIDX-1:0] order_wp, order_rp;
  logic [OIDX:0] order_cnt;
  logic order_push, order_pop;
  logic r_owner;

  always_comb begin
    order_push = ar_busy && s_arready;  // s_arvalid=ar_busy && 選んだマスタのarvalid(下で)
    order_push = order_push && (ar_owner ? m1_arvalid : m0_arvalid);
    order_pop = (order_cnt != 0) && s_rvalid && s_rready && s_rlast;
    r_owner = order_q[order_rp];
  end

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      ar_busy <= 0;
      ar_owner <= 0;
      last_owner <= 1;
      order_wp <= '0;
      order_rp <= '0;
      order_cnt <= '0;
    end else begin
      if (!ar_busy) begin
        // 記録に空きがあるときだけ次を選ぶ.
        if (order_cnt < (OIDX + 1)'(ORDER_DEPTH)) begin
          if (m0_arvalid && m1_arvalid) begin
            ar_owner <= !last_owner;
            ar_busy <= 1;
          end else if (m0_arvalid) begin
            ar_owner <= 0;
            ar_busy <= 1;
          end else if (m1_arvalid) begin
            ar_owner <= 1;
            ar_busy <= 1;
          end
        end
      end else if (order_push) begin
        ar_busy <= 0;
        last_owner <= ar_owner;
      end

      if (order_push) begin
        order_q[order_wp] <= ar_owner;
        order_wp <= order_wp + 1'b1;
      end
      if (order_pop) order_rp <= order_rp + 1'b1;
      order_cnt <= order_cnt + (OIDX + 1)'(order_push) - (OIDX + 1)'(order_pop);
    end
  end

  always_comb begin
    // AR
    s_arid = '0;
    s_araddr = ar_owner ? m1_araddr : m0_araddr;
    s_arlen = ar_owner ? m1_arlen : m0_arlen;
    s_arsize = ar_owner ? m1_arsize : m0_arsize;
    s_arburst = ar_owner ? m1_arburst : m0_arburst;
    s_arvalid = ar_busy && (ar_owner ? m1_arvalid : m0_arvalid);
    m0_arready = ar_busy && !ar_owner && s_arready;
    m1_arready = ar_busy && ar_owner && s_arready;

    // R
    m0_rid = m0_arid;
    m0_rdata = s_rdata;
    m0_rresp = s_rresp;
    m0_rlast = s_rlast;
    m0_rvalid = (order_cnt != 0) && !r_owner && s_rvalid;
    m1_rid = m1_arid;
    m1_rdata = s_rdata;
    m1_rresp = s_rresp;
    m1_rlast = s_rlast;
    m1_rvalid = (order_cnt != 0) && r_owner && s_rvalid;
    s_rready = (order_cnt != 0) && (r_owner ? m1_rready : m0_rready);
  end

endmodule
