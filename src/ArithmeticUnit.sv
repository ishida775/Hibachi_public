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

    output stall_out_div,

    input logic flush_in,
    // [2026-12-07] 分岐マスクの更新通知.
    input br_update_t br_update,
    // [2026-12-09] 動的丸めモード(FpConvertでrm=DYNのときに使う).
    input logic [2:0] frm_in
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
      // [2026-12-09] 入ってきた命令が整数->浮動小数点の変換か.
      logic is_cvt_in;
      // 変換器へ渡す命令(変換のとき以外は無効).
      vuop_back_t op_in_fpconvert;
      // 変換器の結果.
      vuop_result_t op_out_fpconvert;
      // 変換器のstall.
      logic stall_fpconvert;

      always_comb begin
        is_mul_in = op_in_div[dalu_idx].opcode inside {MUL, MULH, MULHSU, MULHU, MULW};
        is_cvt_in = HAS_FPU && op_in_div[dalu_idx].opcode inside {FCVT_S_W, FCVT_S_WU, FCVT_S_L, FCVT_S_LU,
            FMV_W_X, FCVT_D_W, FCVT_D_WU, FCVT_D_L, FCVT_D_LU, FMV_D_X};
        op_in_divider = op_in_div[dalu_idx];
        op_in_divider.valid = op_in_div[dalu_idx].valid && !is_mul_in && !is_cvt_in;
        op_in_multiplier = op_in_div[dalu_idx];
        op_in_multiplier.valid = op_in_div[dalu_idx].valid && is_mul_in;
        op_in_fpconvert = op_in_div[dalu_idx];
        op_in_fpconvert.valid = op_in_div[dalu_idx].valid && is_cvt_in;
        op_out_div[dalu_idx] = op_out_multiplier.valid ? op_out_multiplier :
                               op_out_fpconvert.valid ? op_out_fpconvert : op_out_divider;
      end

      if (HAS_FPU) begin : gen_fpconvert
        FpConvert fpconvert (
            .clock(clock),
            .reset(reset),
            .flush_in(flush_in),
            .br_update(br_update),
            .frm_in(frm_in),
            .op_in(op_in_fpconvert),
            .op_out(op_out_fpconvert),
            .stall_out(stall_fpconvert)
        );
      end else begin : gen_no_fpconvert
        assign op_out_fpconvert = '0;
        assign stall_fpconvert = 0;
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
          .stall_out(stall_multiplier)
      );

      assign stall_out_div = stall_divider || stall_multiplier || stall_fpconvert;
    end
  endgenerate

endmodule
