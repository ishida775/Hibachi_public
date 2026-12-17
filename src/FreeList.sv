`timescale 1ns / 1ps

// 使ってない物理レジスタを管理するフリーリスト.
//
// 初期状態では論理レジスタx4は物理レジスタp4に対応する(x?はp?に対応する)
//
// x0はrenamerの方で判別してfreelistに入力しない.
//
// alからはコミットした命令のprdがfreelistに返される.
// freelistから取り出されるのは、renamerで物理アドレスに変換する時.
//
// flushしたら時にどのようにしてin flightの命令から、貸し出した物理アドレスを取り戻すのか。
// ratとrratみたいな感じのものを作るのが良いのかも知れない。これをrfl(retirement free list)と呼称する。
// rflは、命令の変換時にflから出ていった物理レジスタを削除しない。
// つまり,flは名前変換のときにrdのためのレジスタを貸して,コミットの時に,previou physical registerを返してもらうが,
// rflは名前変換でレジスタを貸さず,コミットの時にその命令のrdのレジスタを貸して(削除して),previous physical registerを返してもらう.
//

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module FreeList
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,


    // Renamerに渡す使用可能な物理レジスタ.
    output logic [$clog2(NUM_OF_PHYREGS)-1:0] available_prd[NUM_OF_FETCH],

    // [2026-12-09] 各スロットが浮動小数点のレジスタ(タグ64..127)を欲しいか. available_prdはこれに従って選ぶ.
    input logic prd_want_fp[NUM_OF_FETCH],

    // available_prdの内,使用したものがrenamerから伝達される.
    input logic prd_used[NUM_OF_FETCH],

    // コミットした命令の持っているprevious physical registerとphysical register
    input logic committed_rd_valid[NUM_OF_GRADUATE],
    input logic [$clog2(NUM_OF_PHYREGS)-1:0] committed_phyreg[NUM_OF_GRADUATE],
    input logic [$clog2(NUM_OF_PHYREGS)-1:0] committed_prev_phyreg[NUM_OF_GRADUATE],

    // mispredictionや例外発生時
    input logic flush_in,

    // [2026-12-07] 分岐マスク方式での部分回復.
    // 予測ミスした分岐より後に割り当てた物理レジスタ(restore_prds)を空きに戻す.
    input logic restore_valid,
    input logic [NUM_OF_PHYREGS-1:0] restore_prds
);


  localparam int unsigned FL_SIZE = NUM_OF_PHYREGS;
  // [2026-12-09] 空きを探す範囲(整数/浮動小数点のそれぞれ)の大きさとビット幅.
  localparam int unsigned FL_IDX_WIDTH = $clog2(NUM_OF_INT_PHYREGS);
  localparam int unsigned SELECT_LEAF_COUNT = 1 << FL_IDX_WIDTH;
  // 浮動小数点のレジスタの数(F/D拡張なしなら0).
  localparam int unsigned NUM_OF_FP_PHYREGS = NUM_OF_PHYREGS - NUM_OF_INT_PHYREGS;

  // 各部分木で最小番号の空きを選び、番号順の長い加算チェーンを避ける。
  // 空きがない場合は、予約済みのp0を返す。
  function automatic logic [FL_IDX_WIDTH-1:0] first_available(
      input logic [SELECT_LEAF_COUNT-1:0] candidates);

    // 自分の部分技に空き物理レジスタが存在するか
    logic [2*SELECT_LEAF_COUNT-1:0] valid_tree;
    // 自分の部分木に存在する空き物理レジスタの中で最も若い番号.
    logic [2*SELECT_LEAF_COUNT-1:0][FL_IDX_WIDTH-1:0] index_tree;
    valid_tree = '0;
    index_tree = '0;

    for (int i = 0; i < SELECT_LEAF_COUNT; i++) begin
      valid_tree[SELECT_LEAF_COUNT+i] = candidates[i];
      index_tree[SELECT_LEAF_COUNT+i] = FL_IDX_WIDTH'(i);
    end

    for (int node = SELECT_LEAF_COUNT - 1; node > 0; node--) begin
      valid_tree[node] = valid_tree[2*node] || valid_tree[2*node+1];
      index_tree[node] = valid_tree[2*node] ? index_tree[2*node] : index_tree[2*node+1];
    end
    return valid_tree[1] ? index_tree[1] : '0;
  endfunction

  // 現在使用可能なものを1,不可能なものを0とする
  logic fl[FL_SIZE];
  logic fl_next[FL_SIZE];

  logic rfl[FL_SIZE];
  logic rfl_next[FL_SIZE];


  // always_ffの中のforの中でノンブロッキング代入できないからfl_initをalways_combで作成.
  logic fl_init[FL_SIZE];


  // 初期化用のfl_initの作成
  // 初期状態で論理レジスタに割り当てた分を除き、p32以降を空きにする。
  // [2026-12-09] 浮動小数点のレジスタは,f_iがp(NUM_OF_INT_PHYREGS+i)に対応する.
  always_comb begin
    for (int unsigned i = 0; i < FL_SIZE; i++) begin
      if (i < NUM_OF_INT_LOGREGS) begin
        fl_init[i] = 0;
      end else if (i >= NUM_OF_INT_PHYREGS && i < NUM_OF_INT_PHYREGS + NUM_OF_INT_LOGREGS) begin
        fl_init[i] = 0;
      end else begin
        fl_init[i] = 1;
      end
    end
  end

  // 小さい番号からNUM_OF_FETCH個を提示し、選んだ候補を次の探索から除く。
  // [2026-12-09] 整数と浮動小数点で別々に探し,各スロットは自分の種類の候補を前から順に受け取る.
  always_comb begin
    // 整数の空きの候補(p0は使わない).
    automatic logic [SELECT_LEAF_COUNT-1:0] candidates = '0;
    // 浮動小数点の空きの候補(番号はNUM_OF_INT_PHYREGSを引いたもの).
    automatic logic [SELECT_LEAF_COUNT-1:0] candidates_fp = '0;
    // 整数/浮動小数点の候補の一覧.
    automatic logic [FL_IDX_WIDTH-1:0] int_cand[NUM_OF_FETCH];
    automatic logic [FL_IDX_WIDTH-1:0] fp_cand[NUM_OF_FETCH];
    // 前のスロットが受け取った整数/浮動小数点の候補の数.
    automatic int unsigned n_int = 0;
    automatic int unsigned n_fp = 0;
    available_prd = '{default: 0};
    for (int unsigned i = 1; i < NUM_OF_INT_PHYREGS; i++) begin
      candidates[i] = fl[i];
    end
    for (int unsigned i = 0; i < NUM_OF_FP_PHYREGS; i++) begin
      candidates_fp[i] = fl[NUM_OF_INT_PHYREGS+i];
    end
    for (int unsigned slot = 0; slot < NUM_OF_FETCH; slot++) begin
      int_cand[slot] = first_available(candidates);
      candidates[int_cand[slot]] = 0;
      fp_cand[slot] = first_available(candidates_fp);
      candidates_fp[fp_cand[slot]] = 0;
    end
    for (int unsigned slot = 0; slot < NUM_OF_FETCH; slot++) begin
      if (HAS_FPU && prd_want_fp[slot]) begin
        available_prd[slot] = ($clog2(NUM_OF_PHYREGS))'(NUM_OF_INT_PHYREGS + 32'(fp_cand[n_fp]));
        n_fp++;
      end else begin
        available_prd[slot] = ($clog2(NUM_OF_PHYREGS))'(int_cand[n_int]);
        n_int++;
      end
    end
  end


  always_comb begin
    fl_next  = fl;

    rfl_next = rfl;

    // 提示した物理レジスタのうち、使用したものを空きから除く。
    begin
      for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
        if (prd_used[i]) begin
          fl_next[available_prd[i]] = 0;
          // if (available_prd[i] == 15) begin
          //   $display("p15 allocated");
          // end
        end
      end
    end

    // [2026-12-07] 分岐予測ミスでkillされた命令が使っていた物理レジスタを返却.
    if (restore_valid) begin
      // p0は空きに戻さない(初期状態から常に使用中).
      for (int unsigned i = 1; i < FL_SIZE; i++) begin
        if (restore_prds[i]) begin
          fl_next[i] = 1;
        end
      end
    end

    // コミットされた命令でfl,rflを更新.
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      if (committed_rd_valid[i]) begin
        //flの更新.
        fl_next[committed_prev_phyreg[i]] = 1;
        // rflの更新
        rfl_next[committed_prev_phyreg[i]] = 1;
        rfl_next[committed_phyreg[i]] = 0;
      end
    end

  end

  always_ff @(posedge clock) begin
    if (reset) begin
      fl  <= fl_init;
      rfl <= fl_init;
    end else if (flush_in) begin
      fl  <= rfl_next;
      rfl <= rfl_next;
    end else begin
      fl  <= fl_next;
      rfl <= rfl_next;
    end
  end



endmodule
