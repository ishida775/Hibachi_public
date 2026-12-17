`timescale 1ns / 1ps
// [2026-12-09] 浮動小数点演算命令のissue queue(FIQ).
// FP_OPCODEの命令(浮動小数点演算と浮動小数点->整数)だけを受け取り,プログラム順(in-order)に1つずつ発行する.
// FPUは1命令ずつ処理する複数サイクルの演算器なので,FPUが空いていて,発行済みの命令がFPRFの段に無いときだけ発行する.
//
// 浮動小数点のロード/ストア,整数->浮動小数点の変換,CSR命令はIntIssueQueueから発行される.
// オペランドのレジスタはすべて浮動小数点のレジスタなので,ビジーテーブルは浮動小数点のレジスタの分だけ持つ.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"

module FpIssueQueue
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // 分岐マスクの更新通知.
    input br_update_t br_update,

    // Renamerからの命令(FP_OPCODE以外は無視する).
    input vuop_front_t op_in[NUM_OF_FETCH],
    // 実行結果の通知(rdのビジーを解除する).
    input feedback_rd_t feedback[NUM_OF_RESULT_FEEDBACKS],
    // ldの早期wakeup(FLW/FLD). タイミングが合わないので使わない(下のコメント参照).
    input feedback_rd_t ld_early_wakeup[NUM_OF_LD_EXE],

    // FPUが次のサイクルに命令を受け取れないときに1.
    input logic fpu_stall_in,

    // 発行した命令(FPRFへ).
    output vuop_front_t op_out,
    // 空きが足りないときに1(Renamerを止める).
    output logic stall_out
);

  // FIQのインデックスのビット幅.
  localparam int unsigned FIQ_IDX_WIDTH = $clog2(FIQ_SIZE);

  // FIQの本体(リングバッファ).
  vuop_front_t fiq[FIQ_SIZE];
  vuop_front_t fiq_next[FIQ_SIZE];
  // 先頭(次に発行する命令)の位置.
  // FPの物理レジスタ番号(NUM_OF_INT_PHYREGS+i)からFPRF内の番号iを得る.
  function automatic logic [INT_PHYREGS_IDX_WIDTH-1:0] fp_ridx(input logic [PHYREGS_IDX_WIDTH-1:0] t);
    return INT_PHYREGS_IDX_WIDTH'(t - PHYREGS_IDX_WIDTH'(NUM_OF_INT_PHYREGS));
  endfunction
  logic [FIQ_IDX_WIDTH-1:0] rp, rp_next;
  // 入っている命令の数.
  logic [FIQ_IDX_WIDTH:0] count, count_next;

  // 浮動小数点のレジスタのビジーテーブル(タグの下位ビットで引く). 1なら値がまだ無い.
  logic bt[NUM_OF_INT_PHYREGS];
  logic bt_next[NUM_OF_INT_PHYREGS];

  // 1サイクル前/2サイクル前に発行したか(その命令はFPRFの段にいるか,FPUへ入るところ).
  logic issued_q1, issued_q2;
  // このサイクルに発行するか.
  logic issue;
  // 次のサイクルの出力.
  vuop_front_t op_out_next;

  // 浮動小数点のタグのオペランドが準備できているか.
  function automatic logic src_ready(input logic exist, input logic [$clog2(NUM_OF_PHYREGS)-1:0] tag,
                                     input logic b[NUM_OF_INT_PHYREGS]);
    return !exist || !is_fp_tag(tag) || !b[fp_ridx(tag)];
  endfunction

  always_comb begin
    // killされた命令のうち最も古いものの位置(先頭からの距離). killされた命令は常に後ろ側に連続している.
    automatic int unsigned keep = 32'(count);
    // 先頭の命令.
    automatic vuop_front_t head;
    // 追加する位置.
    automatic logic [FIQ_IDX_WIDTH-1:0] wp;

    fiq_next = fiq;
    rp_next = rp;
    count_next = count;
    bt_next = bt;
    op_out_next = '0;
    issue = 0;

    // ------------------------------------------------------------
    // ビジーテーブル
    // ------------------------------------------------------------
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      if (op_in[i].valid && !br_killed(op_in[i].br_mask, br_update) && op_in[i].rd_exist &&
          is_fp_tag(op_in[i].rd)) begin
        bt_next[fp_ridx(op_in[i].rd)] = 1;
      end
    end
    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      if (feedback[i].valid && is_fp_tag(feedback[i].rd)) begin
        bt_next[fp_ridx(feedback[i].rd)] = 0;
      end
    end
    // ldの早期wakeup(ld_early_wakeup)は使わない. FIQはbt_nextで同じサイクルに発行し,次のサイクルにFPRFを読むので,
    // 早期wakeupで解除するとFPRFへの書き込み(result_op2)より1サイクル早く読んでしまう.
    // result_op(feedback)で解除すれば,FPRFを読むサイクルに書き込みが行われ,RAMのバイパスで間に合う.

    // ------------------------------------------------------------
    // 分岐予測ミスでkillされた命令を後ろから取り除く
    // ------------------------------------------------------------
    for (int unsigned k = 0; k < FIQ_SIZE; k++) begin
      if (k < 32'(count) && keep == 32'(count) &&
          br_killed(fiq[FIQ_IDX_WIDTH'(rp + FIQ_IDX_WIDTH'(k))].br_mask, br_update)) begin
        keep = k;
      end
    end
    count_next = (FIQ_IDX_WIDTH + 1)'(keep);

    // ------------------------------------------------------------
    // 発行(先頭の1命令)
    // ------------------------------------------------------------
    head = fiq[rp];
    if (count_next != 0 && !issued_q1 && !issued_q2 && !fpu_stall_in &&
        src_ready(head.rs1_exist, head.rs1, bt_next) && src_ready(head.rs2_exist, head.rs2, bt_next) &&
        src_ready(head.rs3_exist, head.rs3, bt_next)) begin
      issue = 1;
      op_out_next = head;
      op_out_next.br_mask = br_clear(head.br_mask, br_update);
      rp_next = rp + 1'b1;
      count_next = count_next - 1'b1;
    end

    // ------------------------------------------------------------
    // 追加
    // ------------------------------------------------------------
    // 残っている命令の後ろに追加する.
    wp = FIQ_IDX_WIDTH'(rp + FIQ_IDX_WIDTH'(keep));
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      if (op_in[i].valid && !br_killed(op_in[i].br_mask, br_update) &&
          get_opcode_type(op_in[i].opcode) == FP_OPCODE) begin
        fiq_next[wp] = op_in[i];
        fiq_next[wp].br_mask = br_clear(op_in[i].br_mask, br_update);
        wp = wp + 1'b1;
        count_next = count_next + 1'b1;
      end
    end

    // 保持している命令の分岐マスクを更新.
    for (int unsigned k = 0; k < FIQ_SIZE; k++) begin
      fiq_next[k].br_mask = br_clear(fiq_next[k].br_mask, br_update);
    end
  end

  // 追加される命令は1サイクルにNUM_OF_FETCH個まで. Renamerは止めた次のサイクルから命令を出さなくなるので,
  // このサイクルに届く分と,次のサイクルに届く分(2*NUM_OF_FETCH)の空きが無ければ止める.
  always_comb begin
    stall_out = (32'(count) > FIQ_SIZE - 2 * NUM_OF_FETCH);
  end

  always_ff @(posedge clock) begin
    if (reset || flush_in) begin
      fiq <= '{default: '0};
      rp <= '0;
      count <= '0;
      bt <= '{default: 0};
      op_out <= '0;
      issued_q1 <= 0;
      issued_q2 <= 0;
    end else begin
      fiq <= fiq_next;
      rp <= rp_next;
      count <= count_next;
      bt <= bt_next;
      op_out <= op_out_next;
      issued_q1 <= issue;
      issued_q2 <= issued_q1;
    end
  end

endmodule
