`timescale 1ns / 1ps

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

// Return Address Stack.
//
// デコード段で投機的に更新するspeculativeスタックと,コミット時に更新するretiredスタックを持つ.
// これら2つはRATとRRATのような関係で,Renamerからflushされた際は
// speculativeスタックをretiredスタック(そのサイクルのコミット分を反映したもの)で上書きする.
//
// - デコーダは毎サイクル高々1回のRAS操作を行う(ジャンプ命令は必ずtakenなので,
//   1フェッチグループ内で最初のJAL/JALRより後ろの命令は誤ったパスになるため).
// - コミットは1サイクルにNUM_OF_GRADUATE個まで反映する.
// - 循環バッファなので,溢れた場合は最も古いエントリが上書きされる.
module RAS
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    parameter int unsigned ENTRIES = COMMON_PARAMS::RAS_ENTRIES
) (
    input logic clock,
    input logic reset,

    // Decoder => RAS
    input  ras_spec_op_t spec_op,
    // RAS => Decoder (スタックの先頭)
    output ras_top_t     top,

    // Renamer => RAS (コミットしたJAL/JALR)
    input feedback_to_ras_t commit_fb[NUM_OF_GRADUATE],

    // Renamerからのflush. speculativeスタックをretiredスタックに戻す.
    input logic flush_in,

    // [2026-12-07] 分岐マスク方式.
    // 現在のspeculativeスタックの状態(Decoderがスロットごとのチェックポイントを作るのに使う).
    output ras_ckpt_t state,
    // 先頭の1つ下の要素(pop後の先頭).
    output logic [VADDR_WIDTH-1:0] second,
    // 予測ミスした分岐のデコード直後の状態に戻す.
    input ras_restore_t restore
);

  // スタックのインデックス(sp)のビット幅.
  localparam int unsigned IDX_WIDTH = $clog2(ENTRIES);
  // 有効要素数(cnt)のビット幅. 0〜ENTRIESを表すので+1する.
  localparam int unsigned CNT_WIDTH = $clog2(ENTRIES + 1);

  // スタックの位置情報. 循環バッファなので,spは溢れると折り返し,最も古い要素を上書きする.
  typedef struct packed {
    logic [IDX_WIDTH-1:0] sp;  // 先頭(最後にpushした)要素のインデックス.
    logic [CNT_WIDTH-1:0] cnt;  // 有効な要素数.ENTRIESで飽和する.
  } ras_ptr_t;

  // speculativeスタック本体. デコード段で見つけたcallの戻り先(callのPC+4)を積む.
  logic [VADDR_WIDTH-1:0] spec_stack[ENTRIES];
  // speculativeスタックの位置情報. topはspec_stack[spec_ptr.sp].
  ras_ptr_t spec_ptr;
  // retiredスタック本体. コミットしたcallの戻り先だけを積む. flush時の復元元.
  logic [VADDR_WIDTH-1:0] retired_stack[ENTRIES];
  // retiredスタックの位置情報.
  ras_ptr_t retired_ptr;

  // 次のサイクルのspec_stack. always_combで作りalways_ffで反映する.
  logic [VADDR_WIDTH-1:0] spec_stack_next[ENTRIES];
  // 次のサイクルのspec_ptr.
  ras_ptr_t spec_ptr_next;
  // 次のサイクルのretired_stack. このサイクルのコミット分を反映済みで,flush時はこれをspecにコピーする.
  logic [VADDR_WIDTH-1:0] retired_stack_next[ENTRIES];
  // 次のサイクルのretired_ptr.
  ras_ptr_t retired_ptr_next;

  // popを1回分適用した位置情報を返す. 空(cnt==0)ならそのまま.
  // p: 適用前の位置情報.
  function automatic ras_ptr_t apply_pop(ras_ptr_t p);
    // 戻り値. pop後の位置情報.
    ras_ptr_t r = p;
    if (p.cnt != 0) begin
      r.sp  = p.sp - IDX_WIDTH'(1);
      r.cnt = p.cnt - CNT_WIDTH'(1);
    end
    return r;
  endfunction

  // pushを1回分適用した位置情報を返す. 書き込むデータは呼び出し側で r.sp の位置に書く.
  // p: 適用前の位置情報.
  function automatic ras_ptr_t apply_push(ras_ptr_t p);
    // 戻り値. push後の位置情報. cntはENTRIESで飽和する.
    ras_ptr_t r = p;
    r.sp = p.sp + IDX_WIDTH'(1);
    if (p.cnt != CNT_WIDTH'(ENTRIES)) begin
      r.cnt = p.cnt + CNT_WIDTH'(1);
    end
    return r;
  endfunction

  // 先頭の出力.
  always_comb begin
    top = '{valid: spec_ptr.cnt != 0, addr: spec_stack[spec_ptr.sp]};
    // [2026-12-07]
    state = '{sp: spec_ptr.sp, cnt: spec_ptr.cnt, top: spec_stack[spec_ptr.sp]};
    second = spec_stack[spec_ptr.sp-IDX_WIDTH'(1)];
  end

  // retiredスタックの更新.
  always_comb begin
    retired_stack_next = retired_stack;
    retired_ptr_next   = retired_ptr;
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      if (commit_fb[i].valid) begin
        if (commit_fb[i].is_ret) begin
          retired_ptr_next = apply_pop(retired_ptr_next);
        end
        if (commit_fb[i].is_call) begin
          retired_ptr_next = apply_push(retired_ptr_next);
          retired_stack_next[retired_ptr_next.sp] = commit_fb[i].op_addr + VADDR_WIDTH'(4);
        end
      end
    end
  end

  // speculativeスタックの更新.
  always_comb begin
    spec_stack_next = spec_stack;
    spec_ptr_next   = spec_ptr;
    if (flush_in) begin
      // flush時はコミット済みの状態に戻す.
      spec_stack_next = retired_stack_next;
      spec_ptr_next   = retired_ptr_next;
    end else if (restore.valid) begin
      // [2026-12-07] 分岐予測ミス. 先頭の要素だけを復元する(それより下が誤ったパスで上書きされていた場合は諦める).
      // このサイクルのspec_opは誤ったパスのものなので無視する.
      spec_ptr_next = '{sp: restore.ckpt.sp, cnt: restore.ckpt.cnt};
      spec_stack_next[restore.ckpt.sp] = restore.ckpt.top;
    end else begin
      if (spec_op.pop) begin
        spec_ptr_next = apply_pop(spec_ptr_next);
      end
      if (spec_op.push) begin
        spec_ptr_next = apply_push(spec_ptr_next);
        spec_stack_next[spec_ptr_next.sp] = spec_op.push_addr;
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      spec_stack    <= '{default: 0};
      spec_ptr      <= '{default: 0};
      retired_stack <= '{default: 0};
      retired_ptr   <= '{default: 0};
    end else begin
      spec_stack    <= spec_stack_next;
      spec_ptr      <= spec_ptr_next;
      retired_stack <= retired_stack_next;
      retired_ptr   <= retired_ptr_next;
    end
  end

endmodule
