`timescale 1ns / 1ps
// 算術ユニット
// 乗算ユニット,除算ユニット,その他の演算処理の3つに分けている。

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module ArithmeticUnit
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,

    input  vuop_back_t   op_in_ari [NUM_OF_ARI_ISSUE],
    output vuop_result_t op_out_ari[NUM_OF_ARI_ISSUE],

    input  vuop_back_t   op_in_div [NUM_OF_DIV_ISSUE],
    output vuop_result_t op_out_div[NUM_OF_DIV_ISSUE],

    output feedback_rd_t mul_early_wakeup[NUM_OF_DIV_ISSUE],
    output stall_out_div,

    input logic flush_in,
    // [2026-12-07] 分岐マスクの更新通知.
    input br_update_t br_update
);

  genvar balu_idx;
  generate
    for (balu_idx = 0; balu_idx < NUM_OF_ARI_ISSUE; balu_idx++) begin : gen_alu
      // [2026-12-08] 乗算はALUではなく,除算と同じポートの複数サイクル乗算器で行う.
      ALU basic_alu (
          .clock(clock),
          .reset(reset),
          .flush_in(flush_in),
          .br_update(br_update),
          .op_in(op_in_ari[balu_idx]),
          .op_out(op_out_ari[balu_idx])
      );
    end
  endgenerate

  // [2026-12-08] 除算と乗算は同じ発行ポート(DIV)を共有する.
  // どちらも実行中はstallするので,同時に実行中になることはなく,結果の出力も重ならない.
  // 現状はポートが1つ(NUM_OF_DIV_ISSUE==1)であることを前提にしている(stall_out_divが1本のため).
  genvar dalu_idx;
  generate
    for (dalu_idx = 0; dalu_idx < NUM_OF_DIV_ISSUE; dalu_idx++) begin : gen_dalu
      // 入ってきた命令が乗算か.
      logic is_mul_in;
      // 除算器へ渡す命令(乗算のときは無効).
      vuop_back_t op_in_divider;
      // 乗算器へ渡す命令(除算のときは無効).
      vuop_back_t op_in_multiplier;
      // 除算器の結果.
      vuop_result_t op_out_divider;
      // 乗算器の結果.
      vuop_result_t op_out_multiplier;
      // 除算器のstall.
      logic stall_divider;
      // 乗算器のstall.
      logic stall_multiplier;

      always_comb begin
        is_mul_in = op_in_div[dalu_idx].opcode inside {MUL, MULH, MULHSU, MULHU, MULW};
        op_in_divider = op_in_div[dalu_idx];
        op_in_divider.valid = op_in_div[dalu_idx].valid && !is_mul_in;
        op_in_multiplier = op_in_div[dalu_idx];
        op_in_multiplier.valid = op_in_div[dalu_idx].valid && is_mul_in;
        op_out_div[dalu_idx] = op_out_multiplier.valid ? op_out_multiplier : op_out_divider;
      end

      Divider divider (
          .clock(clock),
          .reset(reset),
          .flush_in(flush_in),
          .br_update(br_update),
          .op_in(op_in_divider),
          .op_out(op_out_divider),
          .stall_out(stall_divider)
      );

      Multiplier multiplier (
          .clock(clock),
          .reset(reset),
          .flush_in(flush_in),
          .br_update(br_update),
          .op_in(op_in_multiplier),
          .op_out(op_out_multiplier),
          .early_wakeup(mul_early_wakeup[dalu_idx]),
          .stall_out(stall_multiplier)
      );

      assign stall_out_div = stall_divider || stall_multiplier;
    end
  endgenerate

endmodule
