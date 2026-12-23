`timescale 1ns / 1ps
// 乗算器(複数サイクル)
// [2026-12-08] 面積削減のため,65x65bitの1サイクル乗算器をやめて,
// 1サイクルに乗数をCHUNK_LENビットずつ処理する逐次乗算器にした.
// 除算器と同じ発行ポートを使い,インターフェース(stall_outなど)もDividerと揃えている.
//
// 計算方法:
//   被乗数a(65bit符号付き)に,乗数bの下位からCHUNK_LENビットずつ(符号なし)を掛けて足し込み,
//   部分積の和を右にシフトしながら下位ビットをloへ押し出す.
//   bの符号ビット(bit64)の重みは-2^64なので,上位を求めるときだけ最後にaを引いて補正する.
//   積は2^128を法として正しければよい(上位64bit,下位64bitのみ使う)ので,この補正で十分.
//
// レイテンシ: 受け取り(1) + 繰り返し(MULは1〜4, MULH系は4, MULWは1〜2) + 出力(1).

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"

module Multiplier
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // 分岐マスクの更新通知. 実行中の命令がkillされたら中断する.
    input br_update_t br_update,
    input vuop_back_t op_in,
    output vuop_result_t op_out,
    output feedback_rd_t early_wakeup,

    // 次のサイクルで命令を受け取れないときに1.
    output logic stall_out
);

  // ----------------------------------------------------------
  // パラメータ
  // ----------------------------------------------------------
  // 1サイクルで処理する乗数のビット数.
  localparam int unsigned CHUNK_LEN = 16;
  // 64bitの乗数を処理し終えるまでの繰り返し回数.
  localparam int unsigned NUM_OF_STEPS = XLEN / CHUNK_LEN;
  // 32bit(MULW)の乗数を処理し終えるまでの繰り返し回数.
  localparam int unsigned NUM_OF_STEPS_W = 32 / CHUNK_LEN;
  // 部分積の和(上位側)のビット幅. 65bit符号付き x (CHUNK_LEN+1)bit + 桁上がり分.
  localparam int unsigned ACC_LEN = XLEN + 1 + CHUNK_LEN + 2;
  // 繰り返し回数を数えるカウンタのビット幅.
  localparam int unsigned STEP_WIDTH = $clog2(NUM_OF_STEPS);

  // ----------------------------------------------------------
  // 状態
  // ----------------------------------------------------------
  typedef enum logic [1:0] {
    MUL_IDLE,  // 命令待ち.
    MUL_RUN,   // 部分積を足し込んでいる.
    MUL_DONE   // 結果を出力する.
  } mul_state_e;

  // 現在の状態.
  mul_state_e mul_state;
  // 次の状態.
  mul_state_e mul_state_next;

  // 結果の出力に必要な命令の情報だけを保持する(オペランドの値は持たない).
  typedef struct packed {
    opcode_t opcode;  // 命令の種類(MUL, MULH, MULHSU, MULHU, MULW).
    logic [VADDR_WIDTH-1:0] op_addr;  // 命令のアドレス.
    logic rd_exist;  // rdを持つか.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;  // 書き込み先の物理レジスタ.
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;  // active listの番号.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
  } mul_op_info_t;

  // 実行中の命令の情報.
  mul_op_info_t op_info;
  // 次のサイクルの実行中の命令の情報.
  mul_op_info_t op_info_next;

  // 被乗数(65bit符号付き).
  logic signed [XLEN:0] a;
  // 次のサイクルの被乗数.
  logic signed [XLEN:0] a_next;

  // 乗数のうち,まだ処理していないビット(下位から処理し,毎サイクル右へシフトする).
  logic [XLEN-1:0] b_rest;
  // 次のサイクルの未処理の乗数.
  logic [XLEN-1:0] b_rest_next;

  // 乗数が負(MULHのrs2が負)か. 1なら上位を求めるときにaを引いて補正する.
  logic b_negative;
  // 次のサイクルのb_negative.
  logic b_negative_next;

  // 部分積の和のうち,まだloへ押し出していない上位側(符号付き).
  logic signed [ACC_LEN-1:0] acc_hi;
  // 次のサイクルのacc_hi.
  logic signed [ACC_LEN-1:0] acc_hi_next;

  // 積の下位側. 毎サイクルCHUNK_LENビットずつ上から押し込まれる.
  logic [XLEN-1:0] lo;
  // 次のサイクルのlo.
  logic [XLEN-1:0] lo_next;

  // 何回目の繰り返しか.
  logic [STEP_WIDTH-1:0] step;
  // 次のサイクルのstep.
  logic [STEP_WIDTH-1:0] step_next;

  always_comb begin
    // このサイクルで処理する乗数のビット(符号なし).
    automatic logic [CHUNK_LEN-1:0] chunk;
    // 被乗数とchunkの積(符号付き).
    automatic logic signed [ACC_LEN-1:0] partial;
    // 部分積を足し込んだ値.
    automatic logic signed [ACC_LEN-1:0] sum;
    // この命令で必要な繰り返しの最後の番号.
    automatic logic [STEP_WIDTH-1:0] last_step;
    // 補正後の積の上位64bit.
    automatic logic [XLEN-1:0] hi;

    chunk = b_rest[CHUNK_LEN-1:0];
    partial = ACC_LEN'(a * $signed({1'b0, chunk}));
    sum = acc_hi + partial;
    last_step = (op_info.opcode == MULW) ? STEP_WIDTH'(NUM_OF_STEPS_W - 1) :
                                           STEP_WIDTH'(NUM_OF_STEPS - 1);
    hi = acc_hi[XLEN-1:0] - (b_negative ? a[XLEN-1:0] : '0);

    mul_state_next = mul_state;
    op_info_next = op_info;
    a_next = a;
    b_rest_next = b_rest;
    b_negative_next = b_negative;
    acc_hi_next = acc_hi;
    lo_next = lo;
    step_next = step;

    op_out = '{
        valid: 0,
        opcode: op_info.opcode,
        op_addr: op_info.op_addr,
        rd_exist: op_info.rd_exist,
        rd: op_info.rd,
        rd_val: 0,
        al_idx: op_info.al_idx,
        actual_taken: 0,
        actual_taken_addr: 0,
        ldst_target_vaddr: 0,
        ldst_target_paddr: 0,
        is_page_fault : 0,
        is_access_fault: 0,
        br_mask: op_info.br_mask,
        is_br: 0,
        br_tag: 0
    };

    case (mul_state)
      MUL_IDLE: begin
        if (op_in.valid && !br_killed(op_in.br_mask, br_update)) begin
          op_info_next = '{
              opcode: op_in.opcode,
              op_addr: op_in.op_addr,
              rd_exist: op_in.rd_exist,
              rd: op_in.rd,
              al_idx: op_in.al_idx,
              br_mask: op_in.br_mask
          };
          // 被乗数の拡張. 乗数は下位64bitを符号なしとして処理し,符号はb_negativeで補正する.
          case (op_in.opcode)
            MULH, MULHSU: a_next = $signed({op_in.rs1_val[XLEN-1], op_in.rs1_val});
            default:      a_next = $signed({1'b0, op_in.rs1_val});  // MUL, MULHU, MULW(下位のみ使う)
          endcase
          // MULWでは上位32bitを終了判定にも使わない.
          b_rest_next = op_in.opcode == MULW ? XLEN'(op_in.rs2_val[31:0]) : op_in.rs2_val;
          b_negative_next = (op_in.opcode == MULH) && op_in.rs2_val[XLEN-1];
          acc_hi_next = '0;
          lo_next = '0;
          step_next = '0;
          mul_state_next = MUL_RUN;
        end
      end

      MUL_RUN: begin
        acc_hi_next = sum >>> CHUNK_LEN;
        lo_next = {sum[CHUNK_LEN-1:0], lo[XLEN-1:CHUNK_LEN]};
        b_rest_next = b_rest >> CHUNK_LEN;
        // 残りの部分積がゼロなら,最終stepを保持してDONEで桁を揃える.
        if (step == last_step ||
            ((op_info.opcode inside {MUL, MULW}) && b_rest[XLEN-1:CHUNK_LEN] == '0)) begin
          mul_state_next = MUL_DONE;
        end else begin
          step_next = step + STEP_WIDTH'(1);
        end
      end

      MUL_DONE: begin
        op_out.valid = 1;
        case (op_info.opcode)
          MUL, MULW: begin
            // {acc_hi,lo}の境界を処理済みの16bit桁数だけ移動する.
            unique case (step)
              0: op_out.rd_val = {acc_hi[47:0], lo[63:48]};
              1: op_out.rd_val = {acc_hi[31:0], lo[63:32]};
              2: op_out.rd_val = {acc_hi[15:0], lo[63:16]};
              3: op_out.rd_val = lo;
            endcase
            if (op_info.opcode == MULW)
              op_out.rd_val = XLEN'($signed(op_out.rd_val[31:0]));
          end
          default: op_out.rd_val = hi;  // MULH, MULHSU, MULHU
        endcase
        mul_state_next = MUL_IDLE;
      end

      default: begin
        mul_state_next = MUL_IDLE;
      end
    endcase

    // 実行中の命令が分岐予測ミスでkillされた場合は中断する.
    if (mul_state != MUL_IDLE && br_killed(op_info.br_mask, br_update)) begin
      mul_state_next = MUL_IDLE;
      op_out.valid = 0;
    end
    // 保持している命令のマスクから,このサイクルで解放されたタグを落とす.
    op_info_next.br_mask = br_clear(op_info_next.br_mask, br_update);

    // flush_inが入る場合,強制的に中断する.
    if (flush_in) begin
      mul_state_next = MUL_IDLE;
      op_out.valid = 0;
    end

    // kill/flushを反映した後で,結果出力の1サイクル前に通知する.
    early_wakeup = '{valid: !reset && mul_state_next == MUL_DONE &&
                            op_info.rd_exist && op_info.rd != 0, rd: op_info.rd};
  end

  // 次のサイクルで命令を受け取れないときにstallする.
  // [2026-12-09] mul_state_nextではなくFFの状態と現在の入力から判定する.
  // IDLEなら,このサイクルに命令が来ていれば次は実行中. DONEは必ず次にIDLEへ戻る.
  // (killやflushでIDLEへ戻る場合も止めるので,変更前より保守的.)
  always_comb begin
    stall_out = (mul_state == MUL_IDLE) ? op_in.valid : (mul_state != MUL_DONE);
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      mul_state <= MUL_IDLE;
      op_info <= '0;
      a <= '0;
      b_rest <= '0;
      b_negative <= 0;
      acc_hi <= '0;
      lo <= '0;
      step <= '0;
    end else begin
      mul_state <= mul_state_next;
      op_info <= op_info_next;
      a <= a_next;
      b_rest <= b_rest_next;
      b_negative <= b_negative_next;
      acc_hi <= acc_hi_next;
      lo <= lo_next;
      step <= step_next;
    end
  end

endmodule
