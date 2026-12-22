`timescale 1ns / 1ps
// [2026-12-15] ASIC用の外部メモリリンク.
//
// キャッシュとメインメモリの間(mm_req/mm_res)を,外部のFPGAとの狭い片方向リンクに変換する.
// FPGA側はリンクの要求をDRAM(MIGやPSのDDR)へのアクセスに変換して応答する.
// soc_top が共通 CPU のキャッシュとフレームバッファ要求を接続する。
//
// ---------------------------------------------------------------------------------------------
// soc_top 内部の信号。ピンへの変換と予約枠の管理は ASIC/src/soc_top.sv を参照。
// link_clk の立ち上がり相当の sample_en で ready と応答を取り込む。
// req_valid && req_ready で 1 ビート送信し、rsp_valid で 1 ビート受信する。
// 各パケットの先頭ビートで first を立てる。要求は立ち下がりで更新する。
//
// パケット (ビット列を下位から順にWbitずつ送る)
//   要求ヘッダ 32bit: [31:30] cmd, [29] ext, [28:0] 物理アドレス[31:3]
//       cmd 2'b00: 読み出し. ext=0: 8B (MMIO) 応答 64bit
//                            ext=1: 32B (D$/I$のライン. アドレスは32B境界) 応答 256bit
//           2'b01: 読み出し 16B (I$の16B境界でない読み出しのみ)  応答 128bit (アドレスから連続16B)
//           2'b10: 書き込み. ext=0: 8B   ヘッダの後に書き込みデータ64bit. 応答なし.
//                            ext=1: 32B (D$の書き戻し1ライン. アドレスは32B境界)
//                                   ヘッダの後に書き込みデータ256bit(下位のアドレスから). 応答なし.
//           2'b11: マスク付き書き込み 8B (フレームバッファなどD$を通さないst)
//                  ヘッダの後に書き込みデータ64bit, その後にbyteマスク32bit(下位8bitが有効). 応答なし.
//   応答: データのみ.
//
//   ビート数      W=8   W=16   W=32
//   読み要求        4      2      1
//   書き要求       12      6      3
//   マスク書き要求 16      8      4
//   32B書き要求    36     18      9
//   8B読み応答      8      4      2
//   16B読み応答    16      8      4
//   32B読み応答    32     16      8
//
// [2026-12-15] D$を通さないアクセス(MMIO, LSUのDN_FB)
//   - stは部分書き込みならcmd 11, 8B全体ならcmd 10, ldはcmd 00(8B読み出し)で送る. ldの応答はpaddr[2:0]だけ右シフトしてLSUへ返す.
//   - mmio_fullの間,LSUはldを出さず,Renamerはstをコミットしない.
//
// 順序
//   - FPGAは要求を受け取った順に処理し,読み出しの応答も同じ順で返すこと.
//     書き込みは,それ以降の要求から見えるようにしてから次を処理すること.
//   - ASICは応答の順番から,どのリクエストへの応答かを判断する(IDは送らない).
//   - I$とD$の要求は,キャッシュから届いた順に送る(古い方を優先).
//     fence.iの前に出たD$の書き戻しを,後から来たI$の読み出しが追い越さないため.
//
// リセット
//   - リセット中はlink_clk=0, req_valid=0.
//     FPGA側は,cpu_rstnがアサートされたら受信途中のパケットと未処理の要求を破棄すること.
// ---------------------------------------------------------------------------------------------

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module ExtLink
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    parameter int unsigned LINK_WIDTH = EXT_LINK_WIDTH,
    parameter int unsigned CLK_DIV = EXT_LINK_CLK_DIV,
    parameter int unsigned MAX_OUTSTANDING = EXT_LINK_MAX_OUTSTANDING,
    // キャッシュからのリクエストを溜めるバッファの段数(I$,D$それぞれ).
    // 1ライン分(D$は8Bx4, I$は16Bx2)の要求を4ライン分溜められるように16.
    parameter int unsigned REQ_FIFO_DEPTH = 16,
    // D$を通さないアクセスのバッファの段数.
    parameter int unsigned MMIO_FIFO_DEPTH = 8
) (
    input logic clock,
    input logic reset,

    // キャッシュ側 (mm_icache_if / mm_dcache_if の0番に相当)
    input  mm_req128_t req_from_icache,
    output mm_res128_t res_to_icache,
    output logic       ready_to_icache,

    input  mm_req64_t req_from_dcache,
    output mm_res64_t res_to_dcache,
    output logic      ready_to_dcache,

    // D$を通さないアクセス (LSUのDN_FB)
    input  ext_mmio_req_t req_from_mmio,
    output device_res_t   res_to_mmio,
    output logic          mmio_full,

    // リンク側
    output logic                  link_clk_out,
    output logic [LINK_WIDTH-1:0] link_req_data_out,
    output logic                  link_req_valid_out,
    output logic                  link_req_first_out,
    output logic                  link_sample_out,
    input  logic                  link_req_ready_in,
    input  logic [LINK_WIDTH-1:0] link_rsp_data_in,
    input  logic                  link_rsp_first_in,
    input  logic                  link_rsp_valid_in
);

  // ---------------------------------------------------------------------------------------------
  // パラメータ
  // ---------------------------------------------------------------------------------------------
  localparam int unsigned HDR_BITS = 32;
  localparam int unsigned REQ_MAX_BITS = HDR_BITS + 256;  // 最大は32B書き込み
  localparam int unsigned RSP_MAX_BITS = 256;

  localparam int unsigned REQ_RD_BEATS = HDR_BITS / LINK_WIDTH;
  localparam int unsigned REQ_WR_BEATS = (HDR_BITS + 64) / LINK_WIDTH;
  localparam int unsigned REQ_MWR_BEATS = (HDR_BITS + 64 + 32) / LINK_WIDTH;
  localparam int unsigned REQ_WR32_BEATS = (HDR_BITS + 256) / LINK_WIDTH;
  // 32B書き込みにまとめるため,ラインの先頭の書き込みが来てから残りを待つ最大サイクル数.
  localparam int unsigned WR_MERGE_WAIT = 8;
  localparam int unsigned RSP_8_BEATS = 64 / LINK_WIDTH;
  localparam int unsigned RSP_16_BEATS = 128 / LINK_WIDTH;
  localparam int unsigned RSP_32_BEATS = 256 / LINK_WIDTH;
  // ビート数のカウンタの幅. 最大はW=8の32B応答の32ビート.
  localparam int unsigned BEAT_CNT_WIDTH = $clog2(RSP_32_BEATS + 1);

  // 読み出しの種類(応答の長さ)
  localparam logic [1:0] RK_8 = 2'd0;
  localparam logic [1:0] RK_16 = 2'd1;
  localparam logic [1:0] RK_32 = 2'd2;

  localparam logic [1:0] CMD_RD_D = 2'b00;
  localparam logic [1:0] CMD_RD_I = 2'b01;
  localparam logic [1:0] CMD_WR_D = 2'b10;
  localparam logic [1:0] CMD_WR_M = 2'b11;

  localparam int unsigned CLK_CNT_WIDTH = (CLK_DIV > 2) ? $clog2(CLK_DIV) : 1;

  localparam int unsigned REQ_FIFO_IDX_WIDTH = (REQ_FIFO_DEPTH > 1) ? $clog2(REQ_FIFO_DEPTH) : 1;
  localparam int unsigned OST_IDX_WIDTH = (MAX_OUTSTANDING > 1) ? $clog2(MAX_OUTSTANDING) : 1;
  localparam int unsigned MFIFO_IDX_WIDTH = (MMIO_FIFO_DEPTH > 1) ? $clog2(MMIO_FIFO_DEPTH) : 1;
  // 到着順の番号の幅. バッファ内の要求数の2倍を表せれば,差の符号で前後が分かる.
  localparam int unsigned SEQ_WIDTH = $clog2(2 * REQ_FIFO_DEPTH + MMIO_FIFO_DEPTH) + 2;

`ifdef VERILATOR_COMPILE
  initial begin
    if (!(LINK_WIDTH == 8 || LINK_WIDTH == 16 || LINK_WIDTH == 32)) begin
      $error("[ExtLink.sv] LINK_WIDTH must be 8, 16 or 32 (%0d)", LINK_WIDTH);
    end
    if (CLK_DIV < 2 || (CLK_DIV % 2) != 0) begin
      $error("[ExtLink.sv] CLK_DIV must be an even number >= 2 (%0d)", CLK_DIV);
    end
    if (MMIO_FIFO_DEPTH < 4) begin
      $error("[ExtLink.sv] MMIO_FIFO_DEPTH must be >= 4 (%0d)", MMIO_FIFO_DEPTH);
    end
    if (PADDR_WIDTH > 32) begin
      $error("[ExtLink.sv] PADDR_WIDTH must be <= 32 (%0d)", PADDR_WIDTH);
    end
  end
`endif  // VERILATOR_COMPILE

  // ---------------------------------------------------------------------------------------------
  // リンクのクロック生成
  // ---------------------------------------------------------------------------------------------
  // clk_cnt = 0 .. CLK_DIV/2-1 の間 link_clk=1, それ以降 0.
  // 立ち上がり: clk_cnt が CLK_DIV-1 -> 0 になるエッジ. このエッジで入力をサンプルする.
  // 立ち下がり: clk_cnt が CLK_DIV/2-1 -> CLK_DIV/2 になるエッジ. このエッジで出力(状態)を更新する.
  logic [CLK_CNT_WIDTH-1:0] clk_cnt;
  logic [CLK_CNT_WIDTH-1:0] clk_cnt_next;
  logic sample_en;
  logic update_en;
  assign link_sample_out = sample_en;

  always_comb begin
    clk_cnt_next = (clk_cnt == CLK_CNT_WIDTH'(CLK_DIV - 1)) ? '0 : clk_cnt + 1'b1;
    sample_en = (clk_cnt == CLK_CNT_WIDTH'(CLK_DIV - 1));
    update_en = (clk_cnt == CLK_CNT_WIDTH'(CLK_DIV / 2 - 1));
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      clk_cnt <= CLK_CNT_WIDTH'(CLK_DIV / 2);  // 最初はlink_clk=0から始める.
      link_clk_out <= 0;
    end else begin
      clk_cnt <= clk_cnt_next;
      link_clk_out <= (clk_cnt_next < CLK_CNT_WIDTH'(CLK_DIV / 2));
    end
  end

  // 立ち上がりでサンプルした入力.
  logic s_req_ready;
  logic s_rsp_valid, s_rsp_first;
  logic [LINK_WIDTH-1:0] s_rsp_data;

  always_ff @(posedge clock) begin
    if (reset) begin
      s_req_ready <= 0;
      s_rsp_first <= 0;
      s_rsp_valid <= 0;
      s_rsp_data  <= '0;
    end else if (sample_en) begin
      s_req_ready <= link_req_ready_in;
      s_rsp_first <= link_rsp_first_in;
      s_rsp_valid <= link_rsp_valid_in;
      s_rsp_data  <= link_rsp_data_in;
    end
  end

  // ---------------------------------------------------------------------------------------------
  // キャッシュからのリクエストのバッファ (I$, D$ それぞれ)
  // ---------------------------------------------------------------------------------------------
  typedef logic [SEQ_WIDTH-1:0] seq_t;

  typedef struct packed {
    seq_t seq;
    req_id_t id;
    logic id_sub;
    logic [PADDR_WIDTH-1:0] paddr;
  } ireq_t;

  typedef struct packed {
    seq_t seq;
    req_id_t id;
    logic id_sub;
    logic [PADDR_WIDTH-1:0] paddr;
    logic is_write;
    logic [63:0] data;
  } dreq_t;

  typedef struct packed {
    seq_t seq;
    req_id_t id;
    logic [PADDR_WIDTH-1:0] paddr;
    logic is_write;
    logic [63:0] data;
    logic [7:0] wstrb;
  } mreq_t;

  mreq_t mfifo[MMIO_FIFO_DEPTH];
  logic [MFIFO_IDX_WIDTH-1:0] mfifo_wp, mfifo_rp;
  logic [MFIFO_IDX_WIDTH:0] mfifo_cnt;
  logic mfifo_push, mfifo_pop, mfifo_pair;

  function automatic logic [MFIFO_IDX_WIDTH-1:0] mfifo_inc(input logic [MFIFO_IDX_WIDTH-1:0] p);
    return (p == MFIFO_IDX_WIDTH'(MMIO_FIFO_DEPTH - 1)) ? '0 : p + 1'b1;
  endfunction

  ireq_t ififo[REQ_FIFO_DEPTH];
  dreq_t dfifo[REQ_FIFO_DEPTH];
  logic [REQ_FIFO_IDX_WIDTH-1:0] ififo_wp, ififo_rp, dfifo_wp, dfifo_rp;
  logic [REQ_FIFO_IDX_WIDTH:0] ififo_cnt, dfifo_cnt;
  logic [REQ_FIFO_IDX_WIDTH:0] ififo_cnt_next, dfifo_cnt_next;

  logic ififo_push, dfifo_push;
  logic ififo_pop;
  logic [2:0] dfifo_pop;  // 取り出す数 (32B書き込みでは4)

  // 到着順の番号. 同じサイクルに複数来た場合は D$, MMIO, I$ の順とする.
  seq_t arrival_seq;

  function automatic logic [REQ_FIFO_IDX_WIDTH-1:0] req_fifo_inc(
      input logic [REQ_FIFO_IDX_WIDTH-1:0] p);
    return (p == REQ_FIFO_IDX_WIDTH'(REQ_FIFO_DEPTH - 1)) ? '0 : p + 1'b1;
  endfunction

  always_comb begin
    // I$は書き込みを出さない. 出してきた場合は捨てる.
    ififo_push = req_from_icache.valid && !req_from_icache.is_write;
    dfifo_push = req_from_dcache.valid;
    mfifo_push = req_from_mmio.valid;

    ififo_cnt_next = ififo_cnt + (REQ_FIFO_IDX_WIDTH + 1)'(ififo_push) - (REQ_FIFO_IDX_WIDTH + 1)'(ififo_pop);
    dfifo_cnt_next = dfifo_cnt + (REQ_FIFO_IDX_WIDTH + 1)'(dfifo_push) - (REQ_FIFO_IDX_WIDTH + 1)'(dfifo_pop);

    // 次のサイクルでリクエストを受け入れられるか.
    ready_to_icache = ififo_cnt_next < (REQ_FIFO_IDX_WIDTH + 1)'(REQ_FIFO_DEPTH);
    ready_to_dcache = dfifo_cnt_next < (REQ_FIFO_IDX_WIDTH + 1)'(REQ_FIFO_DEPTH);
    // LSUはmmio_fullを見てから要求が届くまでに,コミット済みのstが最大2つ,ldが1つ来うるので余裕を残す.
    mmio_full = mfifo_cnt > (MFIFO_IDX_WIDTH + 1)'(MMIO_FIFO_DEPTH - 4);
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      arrival_seq <= '0;
      ififo_wp <= '0;
      ififo_rp <= '0;
      ififo_cnt <= '0;
      dfifo_wp <= '0;
      dfifo_rp <= '0;
      dfifo_cnt <= '0;
      mfifo_wp <= '0;
      mfifo_rp <= '0;
      mfifo_cnt <= '0;
    end else begin
      if (ififo_push) begin
        ififo[ififo_wp] <= '{
            seq: arrival_seq + seq_t'(dfifo_push) + seq_t'(mfifo_push),
            id: req_from_icache.id,
            id_sub: req_from_icache.id_sub,
            paddr: req_from_icache.paddr_mig_aligned
        };
        ififo_wp <= req_fifo_inc(ififo_wp);
      end
      if (dfifo_push) begin
        dfifo[dfifo_wp] <= '{
            seq: arrival_seq,
            id: req_from_dcache.id,
            id_sub: req_from_dcache.id_sub,
            paddr: req_from_dcache.paddr_mig_aligned,
            is_write: req_from_dcache.is_write,
            data: req_from_dcache.data
        };
        dfifo_wp <= req_fifo_inc(dfifo_wp);
      end
      if (mfifo_push) begin
        mfifo[mfifo_wp] <= '{
            seq: arrival_seq + seq_t'(dfifo_push),
            id: req_from_mmio.id,
            paddr: req_from_mmio.paddr,
            is_write: req_from_mmio.is_write,
            data: req_from_mmio.data,
            wstrb: req_from_mmio.wstrb
        };
        mfifo_wp <= mfifo_inc(mfifo_wp);
      end
      if (ififo_pop) ififo_rp <= req_fifo_inc(ififo_rp);
      if (dfifo_pop != 0)
        dfifo_rp <= REQ_FIFO_IDX_WIDTH'((32'(dfifo_rp) + 32'(dfifo_pop)) % REQ_FIFO_DEPTH);
      if (mfifo_pop) mfifo_rp <= mfifo_pair ? mfifo_inc(mfifo_inc(mfifo_rp)) : mfifo_inc(mfifo_rp);
      ififo_cnt <= ififo_cnt_next;
      dfifo_cnt <= dfifo_cnt_next;
      mfifo_cnt <= mfifo_cnt + (MFIFO_IDX_WIDTH + 1)'(mfifo_push)
                 - (MFIFO_IDX_WIDTH + 1)'(mfifo_pop) - (MFIFO_IDX_WIDTH + 1)'(mfifo_pair);
      arrival_seq <= arrival_seq + seq_t'(ififo_push) + seq_t'(dfifo_push) + seq_t'(mfifo_push);
    end
  end

  // ---------------------------------------------------------------------------------------------
  // 応答待ちの読み出しリクエストの記録 (受け付けた順)
  // ---------------------------------------------------------------------------------------------
  // [2026-12-15] D$とI$の読み出しは,1ライン(32B)をまとめて読む(cmd 00 + ヘッダbit29).
  // キャッシュはラインを埋めるとき8B(D$)/16B(I$)の要求を続けて出すので,
  //   - 最初の要求(leader)だけリンクで32Bを読み,
  //   - 同じラインへの後続の要求(follower)はリンクに出さず,leaderの応答で埋めたラインバッファから返す.
  // 応答は受け付けた順(ostの順)に返すので,followerを返す時点でleaderのデータは必ずラインバッファにある.
  // 書き込み(D$, MMIO)が来たら,同じラインを持つ追跡(trk)を無効にし,それ以降の読み出しはleaderになる.
  typedef enum logic [1:0] {
    DEST_D = 2'd0,
    DEST_I = 2'd1,
    DEST_M = 2'd2
  } dest_e;

  // [2026-12-15] 次のラインの先読み(prefetch).
  //   D$/I$のleaderでラインXを読んだら,続けてX+1(同じ4KBページ内のときだけ)も読み,先読みバッファに置く.
  //   その後X+1が要求されたら,リンクに出さず先読みバッファから返し,それをラインバッファに移す(promote).
  //   promoteしたら,さらにX+2を先読みする. 連続したラインへのアクセスで,リンクの往復を待たずに済む.
  //   先読みはリンクが空いているときだけ出す. 書き込みが来たら,同じラインの先読みは無効にする.
  typedef enum logic [1:0] {
    E_LEAD = 2'd0,  // リンクで読み,応答を返し,ラインバッファに入れる
    E_FOL = 2'd1,  // ラインバッファから返す
    E_PROMO = 2'd2,  // 先読みバッファから返し,ラインバッファに移す
    E_PF = 2'd3     // 先読み: リンクで読み,先読みバッファに入れる(応答は返さない)
  } etype_e;

  typedef struct packed {
    dest_e dest;
    etype_e etype;
    logic [1:0] kind;  // リンクで読んだ大きさ (E_LEAD, E_PFのみ)
    req_id_t id;
    logic id_sub;
    logic [PADDR_WIDTH-1:0] paddr;
  } ost_t;

  ost_t ost[MAX_OUTSTANDING];
  logic [OST_IDX_WIDTH-1:0] ost_wp, ost_rp;
  logic [OST_IDX_WIDTH:0] ost_cnt;

  function automatic logic [OST_IDX_WIDTH-1:0] ost_inc(input logic [OST_IDX_WIDTH-1:0] p);
    return (p == OST_IDX_WIDTH'(MAX_OUTSTANDING - 1)) ? '0 : p + 1'b1;
  endfunction

  // リンクで応答待ちの読み出しの大きさ(送った順). 受信したビート数の判定に使う.
  logic [1:0] lost[MAX_OUTSTANDING];
  logic [OST_IDX_WIDTH-1:0] lost_wp, lost_rp;
  logic [OST_IDX_WIDTH:0] lost_cnt;

  // 受信し終わった応答 (下位に詰めたデータ). ostの先頭がleaderになるまで待つ.
  // ostの先頭にfollowerが並んでいる間(1サイクルに1つ返す)に,次の応答が届いても溢れない深さ.
  localparam int unsigned DONE_DEPTH = 4;
  logic [RSP_MAX_BITS-1:0] done_q[DONE_DEPTH];
  logic [1:0] done_wp, done_rp;
  logic [2:0] done_cnt;

  // ライン(32B)の追跡とラインバッファ. [0]: D$, [1]: I$
  // trk_*, pf_*, pend_* は要求を受け付けた時点での状態(ostに積んだ順に,バッファが後でそうなる).
  logic trk_valid[2];
  logic [PADDR_WIDTH-1:5] trk_line[2];
  logic [255:0] line_buf[2];
  // 先読み: pf_* は先読みを出した(またはバッファにある)ライン, pend_* はこれから先読みを出すライン.
  logic pf_valid[2];
  logic [PADDR_WIDTH-1:5] pf_line[2];
  logic pend_valid[2];
  logic [PADDR_WIDTH-1:5] pend_line[2];
  logic [255:0] pf_buf[2];

  // 同じ4KBページ内の次のライン(なければvalid=0)
  function automatic logic next_line_ok(input logic [PADDR_WIDTH-1:5] l);
    return l[11:5] != 7'h7f;
  endfunction

  function automatic logic [BEAT_CNT_WIDTH-1:0] rsp_beats_of(input logic [1:0] k);
    case (k)
      RK_8: return BEAT_CNT_WIDTH'(RSP_8_BEATS);
      RK_16: return BEAT_CNT_WIDTH'(RSP_16_BEATS);
      default: return BEAT_CNT_WIDTH'(RSP_32_BEATS);
    endcase
  endfunction

  // ---------------------------------------------------------------------------------------------
  // 送信側 / 受信側の状態
  // ---------------------------------------------------------------------------------------------
  // 送信中のパケット. 下位Wbitが今出しているビート.
  logic [REQ_MAX_BITS-1:0] req_shift;
  logic [BEAT_CNT_WIDTH-1:0] req_beats_left;

  // 受信中のパケット. 上位から詰めていく.
  logic [RSP_MAX_BITS-1:0] rsp_shift;
  logic [BEAT_CNT_WIDTH-1:0] rsp_beats;

  function automatic logic [31:0] make_hdr(input logic [1:0] cmd, input logic ext,
                                           input logic [PADDR_WIDTH-1:0] paddr);
    logic [31:0] a;
    a = 32'(paddr);
    return {cmd, ext, a[31:3]};
  endfunction

  // 更新内容
  logic req_valid_next;
  logic [REQ_MAX_BITS-1:0] req_shift_next;
  logic [BEAT_CNT_WIDTH-1:0] req_beats_left_next;
  logic ost_push;
  ost_t ost_push_data;
  logic lost_push;
  logic [1:0] lost_push_kind;
  logic lost_pop;
  logic [RSP_MAX_BITS-1:0] rsp_shift_next;
  logic [BEAT_CNT_WIDTH-1:0] rsp_beats_next;
  logic done_push;
  logic [RSP_MAX_BITS-1:0] done_push_data;
  // 追跡の次の状態
  logic trk_valid_n[2];
  logic [PADDR_WIDTH-1:5] trk_line_n[2];
  logic pf_valid_n[2];
  logic [PADDR_WIDTH-1:5] pf_line_n[2];
  logic pend_valid_n[2];
  logic [PADDR_WIDTH-1:5] pend_line_n[2];
  logic [PADDR_WIDTH-1:5] wr_line;
  logic pf_issue;  // このサイクルに先読みを出した (監視用)
  logic pf_issue_k;  // 先読みを出すのは 0: D$, 1: I$

  // ---- D$の書き戻し(1ライン=8Bx4)を32B書き込みにまとめる ----
  // dfifoの先頭から4つが,同じラインのオフセット0,1,2,3への書き込みならまとめる.
  // まとめると4つ目までの書き込みが,その間に届いた他のFIFO(I$, MMIO)の要求を追い越す.
  // 追い越されるものに同じラインへのアクセスがあるときはまとめない(順番を守るため).
  // 先頭がラインの先頭への書き込みで,残りがまだ届いていないときは最大WR_MERGE_WAITサイクル待つ.
  logic wr_merge_ok;
  logic wr_merge_wait;
  logic [$clog2(WR_MERGE_WAIT+1)-1:0] wr_wait_cnt;

  function automatic logic [REQ_FIFO_IDX_WIDTH-1:0] dfifo_idx(input int unsigned k);
    return REQ_FIFO_IDX_WIDTH'((32'(dfifo_rp) + k) % REQ_FIFO_DEPTH);
  endfunction

  always_comb begin
    automatic dreq_t h = dfifo[dfifo_rp];
    automatic logic match_all = 1;
    automatic int unsigned present = 0;
    automatic seq_t last_seq = h.seq;
    automatic seq_t d;
    wr_merge_ok   = 0;
    wr_merge_wait = 0;
    if (dfifo_cnt != 0 && h.is_write && h.paddr[4:3] == 2'd0) begin
      for (int unsigned k = 1; k < 4; k++) begin
        automatic dreq_t e = dfifo[dfifo_idx(k)];
        if (32'(dfifo_cnt) > k) begin
          present++;
          if (!(e.is_write && e.paddr[PADDR_WIDTH-1:5] == h.paddr[PADDR_WIDTH-1:5] &&
                32'(e.paddr[4:3]) == k)) begin
            match_all = 0;
          end
          last_seq = e.seq;
        end
      end
      if (match_all && present == 3) begin
        wr_merge_ok = 1;
        // 4つ目より古く,同じラインへのアクセスが他のFIFOにあればまとめない.
        for (int unsigned k = 0; k < REQ_FIFO_DEPTH; k++) begin
          d = ififo[k].seq - last_seq;
          if (32'((32'(k) + REQ_FIFO_DEPTH - 32'(ififo_rp)) % REQ_FIFO_DEPTH) < 32'(ififo_cnt) &&
              d[SEQ_WIDTH-1] && ififo[k].paddr[PADDR_WIDTH-1:5] == h.paddr[PADDR_WIDTH-1:5]) begin
            wr_merge_ok = 0;
          end
        end
        for (int unsigned k = 0; k < MMIO_FIFO_DEPTH; k++) begin
          d = mfifo[k].seq - last_seq;
          if (32'((32'(k) + MMIO_FIFO_DEPTH - 32'(mfifo_rp)) % MMIO_FIFO_DEPTH) < 32'(mfifo_cnt) &&
              d[SEQ_WIDTH-1] && mfifo[k].paddr[PADDR_WIDTH-1:5] == h.paddr[PADDR_WIDTH-1:5]) begin
            wr_merge_ok = 0;
          end
        end
      end else if (match_all && wr_wait_cnt < ($clog2(WR_MERGE_WAIT + 1))'(WR_MERGE_WAIT)) begin
        wr_merge_wait = 1;
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset || dfifo_pop != 0) wr_wait_cnt <= '0;
    else if (wr_merge_wait) wr_wait_cnt <= wr_wait_cnt + 1'b1;
  end

  always_comb begin
    automatic mreq_t second;
    automatic logic [63:0] mmio_data;
    automatic logic busy;
    automatic logic ost_full;
    automatic dest_e pick;
    automatic logic pick_valid;
    automatic seq_t pick_seq;
    automatic seq_t diff;
    automatic logic [BEAT_CNT_WIDTH-1:0] need;
    automatic
    logic
    link_slot;  // このサイクルにリンクで新しいパケットを始められる

    second = mfifo[mfifo_inc(mfifo_rp)];
    mmio_data = mfifo[mfifo_rp].data;
    busy = link_req_valid_out;
    ost_full = 0;
    pick = DEST_D;
    pick_valid = 0;
    pick_seq = '0;
    diff = '0;
    need = '0;
    link_slot = 0;
    req_valid_next = link_req_valid_out;
    req_shift_next = req_shift;
    req_beats_left_next = req_beats_left;
    ififo_pop = 0;
    dfifo_pop = 0;
    mfifo_pop = 0;
    mfifo_pair = 0;
    ost_push = 0;
    ost_push_data = '0;
    lost_push = 0;
    lost_push_kind = RK_8;
    lost_pop = 0;
    rsp_shift_next = rsp_shift;
    rsp_beats_next = rsp_beats;
    done_push = 0;
    done_push_data = '0;
    trk_valid_n = trk_valid;
    trk_line_n = trk_line;
    pf_valid_n = pf_valid;
    pf_line_n = pf_line;
    pend_valid_n = pend_valid;
    pend_line_n = pend_line;
    wr_line = '0;
    pf_issue = 0;
    pf_issue_k = 0;

    if (update_en) begin
      // ---- 受信 ----
      // 応答待ちが無いのに来たビートはプロトコル違反なので捨てる.
      need = rsp_beats_of(lost[lost_rp]);
      if (s_rsp_valid && lost_cnt != 0) begin
        rsp_shift_next = {s_rsp_data, rsp_shift[RSP_MAX_BITS-1:LINK_WIDTH]};
        rsp_beats_next = s_rsp_first ? BEAT_CNT_WIDTH'(1) : rsp_beats + 1'b1;
        if (rsp_beats_next == need) begin
          done_push = 1;
          done_push_data = rsp_shift_next >> (RSP_MAX_BITS - 32'(need) * LINK_WIDTH);
          lost_pop = 1;
          rsp_beats_next = '0;
        end
      end

      // ---- 送信 ----
      if (link_req_valid_out && s_req_ready) begin
        // 直前の立ち上がりで1ビート送れた.
        if (req_beats_left == 1) begin
          busy = 0;
          req_valid_next = 0;
        end else begin
          req_shift_next = req_shift >> LINK_WIDTH;
          req_beats_left_next = req_beats_left - 1'b1;
        end
      end
      link_slot = !busy;
    end

    // ---- 次の要求の取り出し (毎サイクル. リンクを使う要求はlink_slotのときだけ) ----
    ost_full = (ost_cnt == (OST_IDX_WIDTH + 1)'(MAX_OUTSTANDING));
    // 複数にあるときは一番古いもの. 古い方が出せないときは待つ(追い越させない).
    if (dfifo_cnt != 0) begin
      pick = DEST_D;
      pick_valid = 1;
      pick_seq = dfifo[dfifo_rp].seq;
    end
    diff = mfifo[mfifo_rp].seq - pick_seq;
    if (mfifo_cnt != 0 && (!pick_valid || diff[SEQ_WIDTH-1])) begin
      pick = DEST_M;
      pick_valid = 1;
      pick_seq = mfifo[mfifo_rp].seq;
    end
    diff = ififo[ififo_rp].seq - pick_seq;
    if (ififo_cnt != 0 && (!pick_valid || diff[SEQ_WIDTH-1])) begin
      pick = DEST_I;
      pick_valid = 1;
      pick_seq = ififo[ififo_rp].seq;
    end

    if (pick_valid) begin
      if (pick == DEST_D) begin
        automatic dreq_t r = dfifo[dfifo_rp];
        if (r.is_write) begin
          if (link_slot && wr_merge_ok) begin
            // 32B書き込み (cmd 10 + ext)
            dfifo_pop = 3'd4;
            req_valid_next = 1;
            req_shift_next = {
              dfifo[dfifo_idx(3)].data,
              dfifo[dfifo_idx(2)].data,
              dfifo[dfifo_idx(1)].data,
              r.data,
              make_hdr(CMD_WR_D, 1'b1, r.paddr)
            };
            req_beats_left_next = BEAT_CNT_WIDTH'(REQ_WR32_BEATS);
            wr_line = r.paddr[PADDR_WIDTH-1:5];
            for (int unsigned k = 0; k < 2; k++) begin
              if (trk_line[k] == wr_line) trk_valid_n[k] = 0;
              if (pf_line[k] == wr_line) pf_valid_n[k] = 0;
              if (pend_line[k] == wr_line) pend_valid_n[k] = 0;
            end
          end else if (link_slot && !wr_merge_wait) begin
            dfifo_pop = 3'd1;
            req_valid_next = 1;
            req_shift_next = REQ_MAX_BITS'({r.data, make_hdr(CMD_WR_D, 1'b0, r.paddr)});
            req_beats_left_next = BEAT_CNT_WIDTH'(REQ_WR_BEATS);
            wr_line = r.paddr[PADDR_WIDTH-1:5];
            for (int unsigned k = 0; k < 2; k++) begin
              if (trk_line[k] == wr_line) trk_valid_n[k] = 0;
              if (pf_line[k] == wr_line) pf_valid_n[k] = 0;
              if (pend_line[k] == wr_line) pend_valid_n[k] = 0;
            end
          end
        end else if (!ost_full) begin
          automatic logic [PADDR_WIDTH-1:5] x = r.paddr[PADDR_WIDTH-1:5];
          if (trk_valid[0] && trk_line[0] == x) begin
            // follower
            dfifo_pop = 3'd1;
            ost_push = 1;
            ost_push_data = '{
                dest: DEST_D,
                etype: E_FOL,
                kind: RK_32,
                id: r.id,
                id_sub: r.id_sub,
                paddr: r.paddr
            };
          end else if (pf_valid[0] && pf_line[0] == x) begin
            // 先読み済み: promote
            dfifo_pop = 3'd1;
            ost_push = 1;
            ost_push_data = '{
                dest: DEST_D,
                etype: E_PROMO,
                kind: RK_32,
                id: r.id,
                id_sub: r.id_sub,
                paddr: r.paddr
            };
            trk_valid_n[0] = 1;
            trk_line_n[0] = x;
            pf_valid_n[0] = 0;
            pend_valid_n[0] = next_line_ok(x);
            pend_line_n[0] = x + 1'b1;
          end else if (link_slot) begin
            // leader: 32Bを読む
            dfifo_pop = 3'd1;
            req_valid_next = 1;
            req_shift_next = REQ_MAX_BITS'(make_hdr(CMD_RD_D, 1'b1, {x, 5'b0}));
            req_beats_left_next = BEAT_CNT_WIDTH'(REQ_RD_BEATS);
            ost_push = 1;
            ost_push_data = '{
                dest: DEST_D,
                etype: E_LEAD,
                kind: RK_32,
                id: r.id,
                id_sub: r.id_sub,
                paddr: r.paddr
            };
            lost_push = 1;
            lost_push_kind = RK_32;
            trk_valid_n[0] = 1;
            trk_line_n[0] = x;
            pend_valid_n[0] = next_line_ok(x);
            pend_line_n[0] = x + 1'b1;
          end
        end
      end else if (pick == DEST_M) begin
        automatic mreq_t r = mfifo[mfifo_rp];
        if (r.is_write) begin
          if (link_slot) begin
            // fbconの連続した32bitストアを1つの8B転送にまとめる。
            // 到着番号が連続する場合に限り、他の要求を追い越さない。
            mfifo_pop = 1;
            req_valid_next = 1;
            if (mfifo_cnt >= 2 && second.is_write && second.seq == r.seq + seq_t'(1) &&
                second.paddr[PADDR_WIDTH-1:3] == r.paddr[PADDR_WIDTH-1:3] &&
                r.wstrb == 8'h0f && second.wstrb == 8'hf0) begin
              mfifo_pair = 1;
              mmio_data  = {second.data[63:32], r.data[31:0]};
            end
            if (mfifo_pair || &r.wstrb) begin
              req_shift_next = REQ_MAX_BITS'({mmio_data, make_hdr(CMD_WR_D, 1'b0, r.paddr)});
              req_beats_left_next = BEAT_CNT_WIDTH'(REQ_WR_BEATS);
            end else begin
              req_shift_next = REQ_MAX_BITS'({
                24'b0, r.wstrb, r.data, make_hdr(CMD_WR_M, 1'b0, r.paddr)
              });
              req_beats_left_next = BEAT_CNT_WIDTH'(REQ_MWR_BEATS);
            end
            wr_line = r.paddr[PADDR_WIDTH-1:5];
            for (int unsigned k = 0; k < 2; k++) begin
              if (trk_line[k] == wr_line) trk_valid_n[k] = 0;
              if (pf_line[k] == wr_line) pf_valid_n[k] = 0;
              if (pend_line[k] == wr_line) pend_valid_n[k] = 0;
            end
          end
        end else if (link_slot && !ost_full) begin
          mfifo_pop = 1;
          req_valid_next = 1;
          req_shift_next = REQ_MAX_BITS'(make_hdr(CMD_RD_D, 1'b0, r.paddr));
          req_beats_left_next = BEAT_CNT_WIDTH'(REQ_RD_BEATS);
          ost_push = 1;
          ost_push_data = '{
              dest: DEST_M,
              etype: E_LEAD,
              kind: RK_8,
              id: r.id,
              id_sub: 0,
              paddr: r.paddr
          };
          lost_push = 1;
          lost_push_kind = RK_8;
        end
      end else if (!ost_full) begin
        automatic ireq_t r = ififo[ififo_rp];
        automatic logic [PADDR_WIDTH-1:5] x = r.paddr[PADDR_WIDTH-1:5];
        if (r.paddr[3] == 0 && trk_valid[1] && trk_line[1] == x) begin
          // follower
          ififo_pop = 1;
          ost_push = 1;
          ost_push_data = '{
              dest: DEST_I,
              etype: E_FOL,
              kind: RK_32,
              id: r.id,
              id_sub: r.id_sub,
              paddr: r.paddr
          };
        end else if (r.paddr[3] == 0 && pf_valid[1] && pf_line[1] == x) begin
          // 先読み済み: promote
          ififo_pop = 1;
          ost_push = 1;
          ost_push_data = '{
              dest: DEST_I,
              etype: E_PROMO,
              kind: RK_32,
              id: r.id,
              id_sub: r.id_sub,
              paddr: r.paddr
          };
          trk_valid_n[1] = 1;
          trk_line_n[1] = x;
          pf_valid_n[1] = 0;
          pend_valid_n[1] = next_line_ok(x);
          pend_line_n[1] = x + 1'b1;
        end else if (link_slot) begin
          ififo_pop = 1;
          req_valid_next = 1;
          ost_push = 1;
          lost_push = 1;
          req_beats_left_next = BEAT_CNT_WIDTH'(REQ_RD_BEATS);
          if (r.paddr[3] == 0) begin
            // leader: 32Bを読む
            req_shift_next = REQ_MAX_BITS'(make_hdr(CMD_RD_D, 1'b1, {x, 5'b0}));
            ost_push_data = '{
                dest: DEST_I,
                etype: E_LEAD,
                kind: RK_32,
                id: r.id,
                id_sub: r.id_sub,
                paddr: r.paddr
            };
            lost_push_kind = RK_32;
            trk_valid_n[1] = 1;
            trk_line_n[1] = x;
            pend_valid_n[1] = next_line_ok(x);
            pend_line_n[1] = x + 1'b1;
          end else begin
            // 16B境界でない16B(ラインをまたぎうる): 従来どおり16Bを読む
            req_shift_next = REQ_MAX_BITS'(make_hdr(CMD_RD_I, 1'b0, r.paddr));
            ost_push_data = '{
                dest: DEST_I,
                etype: E_LEAD,
                kind: RK_16,
                id: r.id,
                id_sub: r.id_sub,
                paddr: r.paddr
            };
            lost_push_kind = RK_16;
          end
        end
      end
    end

    // ---- 先読みを出す: リンクとostが空いていて,このサイクルに要求を積んでいないとき ----
    if (link_slot && !req_valid_next && !ost_push && !ost_full) begin
      for (int k = 1; k >= 0; k--) begin  // D$(0)を優先
        // 既に同じラインを先読みしてあれば出さない
        if (pend_valid_n[k] && pf_valid_n[k] && pf_line_n[k] == pend_line_n[k]) pend_valid_n[k] = 0;
        if (pend_valid_n[k]) begin
          pf_issue_k = k[0];
        end
      end
      if (pend_valid_n[0] || pend_valid_n[1]) begin
        automatic logic [PADDR_WIDTH-1:5] y = pend_line_n[pf_issue_k];
        req_valid_next = 1;
        req_shift_next = REQ_MAX_BITS'(make_hdr(CMD_RD_D, 1'b1, {y, 5'b0}));
        req_beats_left_next = BEAT_CNT_WIDTH'(REQ_RD_BEATS);
        ost_push = 1;
        ost_push_data = '{
            dest: pf_issue_k ? DEST_I : DEST_D,
            etype: E_PF,
            kind: RK_32,
            id: '0,
            id_sub: 0,
            paddr: {y, 5'b0}
        };
        lost_push = 1;
        lost_push_kind = RK_32;
        pf_valid_n[pf_issue_k] = 1;
        pf_line_n[pf_issue_k] = y;
        pend_valid_n[pf_issue_k] = 0;
        pf_issue = 1;
      end
    end
  end

  // ---- キャッシュ/LSUへの応答 (ostの先頭から順に,1サイクルに1つ) ----
  logic ost_pop;
  logic done_pop;
  logic line_buf_we;
  logic line_buf_sel;
  logic [255:0] line_buf_wdata;
  logic pf_buf_we;
  logic ost_resp;  // キャッシュ/LSUへ応答を返す (先読みでは返さない)
  ost_t ost_head;
  logic [255:0] serve_data;

  always_comb begin
    ost_head = ost[ost_rp];
    ost_pop = 0;
    done_pop = 0;
    line_buf_we = 0;
    line_buf_sel = (ost_head.dest == DEST_I);
    line_buf_wdata = done_q[done_rp];
    pf_buf_we = 0;
    ost_resp = 0;
    serve_data = '0;
    if (ost_cnt != 0) begin
      case (ost_head.etype)
        E_FOL: begin
          ost_pop = 1;
          ost_resp = 1;
          serve_data = line_buf[line_buf_sel];
        end
        E_PROMO: begin
          ost_pop = 1;
          ost_resp = 1;
          serve_data = pf_buf[line_buf_sel];
          line_buf_we = 1;
          line_buf_wdata = pf_buf[line_buf_sel];
        end
        E_PF: begin
          if (done_cnt != 0) begin
            ost_pop   = 1;
            done_pop  = 1;
            pf_buf_we = 1;
          end
        end
        default: begin
          if (done_cnt != 0) begin
            ost_pop = 1;
            ost_resp = 1;
            done_pop = 1;
            serve_data = done_q[done_rp];
            line_buf_we = (ost_head.kind == RK_32);
          end
        end
      endcase
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      link_req_valid_out <= 0;
      link_req_first_out <= 0;
      req_shift <= '0;
      req_beats_left <= '0;
      rsp_shift <= '0;
      rsp_beats <= '0;
      ost_wp <= '0;
      ost_rp <= '0;
      ost_cnt <= '0;
      lost_wp <= '0;
      lost_rp <= '0;
      lost_cnt <= '0;
      done_wp <= '0;
      done_rp <= '0;
      done_cnt <= '0;
      trk_valid <= '{default: 0};
      pf_valid <= '{default: 0};
      pend_valid <= '{default: 0};
      res_to_icache <= '0;
      res_to_dcache <= '0;
      res_to_mmio <= '0;
    end else begin
      link_req_valid_out <= req_valid_next;
      if (update_en && (!link_req_valid_out || s_req_ready))
        link_req_first_out <= req_valid_next && (!link_req_valid_out || req_beats_left == 1);
      req_shift <= req_shift_next;
      req_beats_left <= req_beats_left_next;
      rsp_shift <= rsp_shift_next;
      rsp_beats <= rsp_beats_next;

      if (ost_push) begin
        ost[ost_wp] <= ost_push_data;
        ost_wp <= ost_inc(ost_wp);
      end
      if (ost_pop) ost_rp <= ost_inc(ost_rp);
      ost_cnt <= ost_cnt + (OST_IDX_WIDTH + 1)'(ost_push) - (OST_IDX_WIDTH + 1)'(ost_pop);

      if (lost_push) begin
        lost[lost_wp] <= lost_push_kind;
        lost_wp <= ost_inc(lost_wp);
      end
      if (lost_pop) lost_rp <= ost_inc(lost_rp);
      lost_cnt <= lost_cnt + (OST_IDX_WIDTH + 1)'(lost_push) - (OST_IDX_WIDTH + 1)'(lost_pop);

      if (done_push) begin
        done_q[done_wp] <= done_push_data;
        done_wp <= done_wp + 1'b1;
      end
      if (done_pop) done_rp <= done_rp + 1'b1;
      done_cnt <= done_cnt + 3'(done_push) - 3'(done_pop);

      trk_valid <= trk_valid_n;
      trk_line <= trk_line_n;
      pf_valid <= pf_valid_n;
      pf_line <= pf_line_n;
      pend_valid <= pend_valid_n;
      pend_line <= pend_line_n;
      if (line_buf_we) line_buf[line_buf_sel] <= line_buf_wdata;
      if (pf_buf_we) pf_buf[line_buf_sel] <= done_q[done_rp];

      // キャッシュへの応答は1サイクルだけvalidにする.
      res_to_icache <= '0;
      res_to_dcache <= '0;
      res_to_mmio   <= '0;
      if (ost_resp) begin
        case (ost_head.dest)
          DEST_M: begin
            // paddr[2:0]のbyteが最下位に来るようにする(plic等の応答と同じ形).
            res_to_mmio <= '{
                valid: 1,
                id: ost_head.id,
                data: serve_data[63:0] >> (ost_head.paddr[2:0] * 8)
            };
          end
          DEST_I: begin
            res_to_icache <= '{
                valid: 1,
                id: ost_head.id,
                id_sub: ost_head.id_sub,
                paddr_mig_aligned: ost_head.paddr,
                data:
                (
                ost_head.kind == RK_32
                ) ?
                serve_data[ost_head.paddr[4]*128+:128]
                :
                serve_data[127:0]
            };
          end
          default: begin
            res_to_dcache <= '{
                valid: 1,
                id: ost_head.id,
                id_sub: ost_head.id_sub,
                paddr_mig_aligned: ost_head.paddr,
                data: serve_data[ost_head.paddr[4:3]*64+:64]
            };
          end
        endcase
      end
    end
  end

`ifdef VERILATOR_COMPILE
  always_ff @(posedge clock) begin
    if (!reset && done_push && done_cnt == 3'(DONE_DEPTH) && !done_pop) begin
      $display("[ERROR][ExtLink.sv] done queue overflow");
    end
  end
`endif

`ifdef VERILATOR_COMPILE
  always @(posedge clock)
    if (!reset && update_en && s_rsp_valid && (lost_cnt == 0 || s_rsp_first != (rsp_beats == 0)))
      $fatal(1, "Invalid response boundary");
`endif
  assign link_req_data_out = req_shift[LINK_WIDTH-1:0];

`ifdef VERILATOR_COMPILE
  // I$の書き込みはリンクでは送らない(捨てる). 来た場合に気付けるように表示する.
  always_ff @(posedge clock) begin
    if (!reset && req_from_icache.valid && req_from_icache.is_write) begin
      $display("[WARNING][ExtLink.sv] I$ write request is dropped (paddr=%h)",
               req_from_icache.paddr_mig_aligned);
    end
  end
`endif

endmodule
