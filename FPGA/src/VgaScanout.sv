`timescale 1ns / 1ps
// [2026-12-15] フレームバッファ(DRAM上, RGB565)をAXIで読み出して,VGA(640x480@60Hz)に出力する.
//
//   aclk側: フレームの先頭からAXIのINCRバーストで読み,非同期FIFOに積む.
//   pix_clk側 (25.175〜25.2MHz): VGAのタイミングを作り,FIFOから画素を取り出して出力する.
//
// - Linuxのsimple-framebuffer(format="r5g6b5", stride=1280)と同じ形式.
// - 垂直帰線期間の始めに,pix_clk側が「次のフレームを読め」と aclk側に伝える.
//   FIFOの各語にはフレームの番号(1bit)を付け,古いフレームの残りは帰線期間中に捨てる.
//   そのため,一度読み出しが間に合わなく(アンダーフロー)なっても,次のフレームで元に戻る.
// - 出力はRGB各8bit (RGB565を拡張). ボードのDACが4bitなら上位4bitを使う.
// - FB_AXI_ADDRは128B境界であること(バーストが4KB境界をまたがないため).

module VgaScanout #(
    parameter int unsigned AXI_ADDR_WIDTH = 49,
    // AXI_memory_arbiter_buf: CPU 0x8000_0000 → PS DDR 0x1000_0000
    parameter logic [AXI_ADDR_WIDTH-1:0] FB_AXI_ADDR = AXI_ADDR_WIDTH'(32'h13f0_0000),
    parameter int unsigned AXI_ID_WIDTH = 6,
    parameter int unsigned FIFO_DEPTH = 64,  // 64bit(4画素)単位

    // 640x480@60Hz のタイミング
    parameter int unsigned H_ACTIVE = 640,
    parameter int unsigned H_FRONT  = 16,
    parameter int unsigned H_SYNC   = 96,
    parameter int unsigned H_BACK   = 48,
    parameter int unsigned V_ACTIVE = 480,
    parameter int unsigned V_FRONT  = 10,
    parameter int unsigned V_SYNC   = 2,
    parameter int unsigned V_BACK   = 33
) (
    input logic rst,  // 非同期,Highでリセット

    // ---- AXI4 読み出し専用マスタ (aclk) ----
    input logic aclk,

    output logic [  AXI_ID_WIDTH-1:0] m_axi_arid,
    output logic [AXI_ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [               7:0] m_axi_arlen,
    output logic [               2:0] m_axi_arsize,
    output logic [               1:0] m_axi_arburst,
    output logic                      m_axi_arvalid,
    input  logic                      m_axi_arready,

    input  logic [63:0] m_axi_rdata,
    input  logic [ 1:0] m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready,

    // ---- VGA出力 (pix_clk) ----
    input  logic       pix_clk,
    output logic [7:0] vga_r,
    output logic [7:0] vga_g,
    output logic [7:0] vga_b,
    output logic       vga_hsync,  // 負論理
    output logic       vga_vsync,  // 負論理
    output logic       vga_de,     // 表示期間

    // 表示期間に画素が間に合わなかったら1 (リセットまで保持).
    output logic underflow
);
  localparam int unsigned H_TOTAL = H_ACTIVE + H_FRONT + H_SYNC + H_BACK;
  localparam int unsigned V_TOTAL = V_ACTIVE + V_FRONT + V_SYNC + V_BACK;
  localparam int unsigned FRAME_WORDS = H_ACTIVE * V_ACTIVE / 4;  // 64bit語の数
  localparam int unsigned BURST_WORDS = 16;  // 1バースト = 128B = 64画素
  localparam int unsigned NUM_BURSTS = FRAME_WORDS / BURST_WORDS;

  initial begin
    if ((H_ACTIVE % 64) != 0) $error("[VgaScanout.sv] H_ACTIVE must be a multiple of 64");
    if (FB_AXI_ADDR[6:0] != 0) $error("[VgaScanout.sv] FB_AXI_ADDR must be 128B aligned");
    if (FIFO_DEPTH < 2 * BURST_WORDS) $error("[VgaScanout.sv] FIFO_DEPTH is too small");
  end

  // aclk側のリセット
  logic arst;
  (* ASYNC_REG = "TRUE" *) logic [1:0] arst_sync;
  always_ff @(posedge aclk or posedge rst) begin
    if (rst) arst_sync <= 2'b11;
    else arst_sync <= {arst_sync[0], 1'b0};
  end
  assign arst = arst_sync[1];

  // pix_clk側のリセット
  logic prst;
  (* ASYNC_REG = "TRUE" *) logic [1:0] prst_sync;
  always_ff @(posedge pix_clk or posedge rst) begin
    if (rst) prst_sync <= 2'b11;
    else prst_sync <= {prst_sync[0], 1'b0};
  end
  assign prst = prst_sync[1];

  // ===============================================================================================
  // FIFO: {フレーム番号, 4画素}
  // ===============================================================================================
  logic fifo_wen;
  logic [64:0] fifo_wdata;
  logic [$clog2(FIFO_DEPTH):0] fifo_wfree;
  logic fifo_ren;
  logic [64:0] fifo_rdata;
  logic fifo_empty;

  AsyncFifo #(
      .WIDTH(65),
      .DEPTH(FIFO_DEPTH)
  ) pixel_fifo (
      .wclk(aclk),
      .wrst(arst),
      .wen(fifo_wen),
      .wdata(fifo_wdata),
      .wfull(),
      .wfree_cnt(fifo_wfree),
      .rclk(pix_clk),
      .rrst(prst),
      .ren(fifo_ren),
      .rdata(fifo_rdata),
      .rempty(fifo_empty)
  );

  // ===============================================================================================
  // pix_clk側: タイミングと出力
  // ===============================================================================================
  logic [$clog2(H_TOTAL)-1:0] hcnt;
  logic [$clog2(V_TOTAL)-1:0] vcnt;
  logic frame_tag;  // 今表示している(これから表示する)フレームの番号. aclk側への要求も兼ねる.

  logic active;
  logic head_ok;  // FIFOの先頭が今のフレームのデータ
  logic [15:0] pixel;

  always_comb begin
    active = (32'(hcnt) < H_ACTIVE) && (32'(vcnt) < V_ACTIVE);
    head_ok = !fifo_empty && (fifo_rdata[64] == frame_tag);
    pixel = fifo_rdata[hcnt[1:0]*16+:16];
    // 古いフレームの語は捨てる. 今のフレームの語は4画素目を出したら取り出す.
    fifo_ren = (!fifo_empty && !head_ok) || (active && head_ok && hcnt[1:0] == 2'd3);
  end

  always_ff @(posedge pix_clk or posedge prst) begin
    if (prst) begin
      // 帰線期間から始める. その間にaclk側が最初のフレームを読み始める.
      hcnt <= '0;
      vcnt <= ($clog2(V_TOTAL))'(V_ACTIVE);
      frame_tag <= 0;
      vga_r <= '0;
      vga_g <= '0;
      vga_b <= '0;
      vga_hsync <= 1;
      vga_vsync <= 1;
      vga_de <= 0;
      underflow <= 0;
    end else begin
      if (32'(hcnt) == H_TOTAL - 1) begin
        hcnt <= '0;
        if (32'(vcnt) == V_TOTAL - 1) vcnt <= '0;
        else vcnt <= vcnt + 1'b1;
        // 帰線期間に入ったら次のフレームを要求する.
        if (32'(vcnt) == V_ACTIVE - 1) frame_tag <= !frame_tag;
      end else begin
        hcnt <= hcnt + 1'b1;
      end

      vga_de <= active;
      vga_hsync <= !(32'(hcnt) >= H_ACTIVE + H_FRONT && 32'(hcnt) < H_ACTIVE + H_FRONT + H_SYNC);
      vga_vsync <= !(32'(vcnt) >= V_ACTIVE + V_FRONT && 32'(vcnt) < V_ACTIVE + V_FRONT + V_SYNC);
      if (active && head_ok) begin
        vga_r <= {pixel[15:11], pixel[15:13]};
        vga_g <= {pixel[10:5], pixel[10:9]};
        vga_b <= {pixel[4:0], pixel[4:2]};
      end else begin
        vga_r <= '0;
        vga_g <= '0;
        vga_b <= '0;
        if (active) underflow <= 1;
      end
    end
  end

  // ===============================================================================================
  // aclk側: フレームの読み出し
  // ===============================================================================================
  (* ASYNC_REG = "TRUE" *) logic [2:0] tag_sync;
  logic fetch_tag;  // 読み出し中のフレームの番号
  logic fetching;
  logic [$clog2(NUM_BURSTS+1)-1:0] burst_cnt;
  logic in_burst;

  assign m_axi_arid = '0;
  assign m_axi_arlen = 8'(BURST_WORDS - 1);
  assign m_axi_arsize = 3'b011;
  assign m_axi_arburst = 2'b01;

  always_ff @(posedge aclk or posedge arst) begin
    if (arst) begin
      tag_sync <= '0;
      // frame_tag(リセット後0)と違う値にしておき,リセット直後から最初のフレームを読む.
      fetch_tag <= 1;
      fetching <= 0;
      burst_cnt <= '0;
      in_burst <= 0;
      m_axi_araddr <= '0;
      m_axi_arvalid <= 0;
      m_axi_rready <= 0;
      fifo_wen <= 0;
      fifo_wdata <= '0;
    end else begin
      tag_sync <= {tag_sync[1:0], frame_tag};
      fifo_wen <= 0;

      // 新しいフレームの要求. 読み出し中なら今のバーストが終わってから切り替える.
      if (tag_sync[2] != fetch_tag && !in_burst) begin
        fetch_tag <= tag_sync[2];
        fetching  <= 1;
        burst_cnt <= '0;
      end else if (fetching && !in_burst) begin
        if (32'(burst_cnt) == NUM_BURSTS) begin
          fetching <= 0;
        end else if (32'(fifo_wfree) >= BURST_WORDS + 32'(fifo_wen)) begin
          // バースト1回分がFIFOに入るときだけ読む.
          m_axi_araddr <= FB_AXI_ADDR + AXI_ADDR_WIDTH'(burst_cnt) * (BURST_WORDS * 8);
          m_axi_arvalid <= 1;
          in_burst <= 1;
        end
      end

      if (m_axi_arvalid && m_axi_arready) begin
        m_axi_arvalid <= 0;
        m_axi_rready  <= 1;
      end

      if (m_axi_rvalid && m_axi_rready) begin
        fifo_wen   <= 1;
        fifo_wdata <= {fetch_tag, m_axi_rdata};
        if (m_axi_rlast) begin
          m_axi_rready <= 0;
          in_burst <= 0;
          burst_cnt <= burst_cnt + 1'b1;
        end
      end
    end
  end

endmodule
