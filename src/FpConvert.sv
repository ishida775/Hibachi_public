`timescale 1ns / 1ps
// [2026-12-09] 整数->浮動小数点の変換器(F/D拡張).
// 整数レジスタを読む命令なので,IntIssueQueueから除算と同じ発行ポート(DIV)で発行される.
// 結果は浮動小数点の物理レジスタ(タグのMSB=1)へ書かれる.
//
// 扱う命令: FCVT.S.W/WU/L/LU, FCVT.D.W/WU/L/LU, FMV.W.X, FMV.D.X
// 丸めモードはimm[2:0]に入っている(DYN(7)のときはfrmを使う).
//
// レイテンシ: 受け取り(1) + 正規化(1) + 丸め(1) + 出力(1).

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "FP_FUNCS.svh"

module FpConvert
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import FP_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // 分岐マスクの更新通知. 実行中の命令がkillされたら中断する.
    input br_update_t br_update,
    // CSRのfrm(動的丸めモード).
    input logic [2:0] frm_in,
    input vuop_back_t op_in,
    output vuop_result_t op_out,
    // 次のサイクルで命令を受け取れないときに1.
    output logic stall_out
);

  // ----------------------------------------------------------
  // 状態
  // ----------------------------------------------------------
  typedef enum logic [1:0] {
    CVT_IDLE,   // 命令待ち.
    CVT_NORM,   // 絶対値を正規化する.
    CVT_ROUND,  // 丸める.
    CVT_DONE    // 結果を出力する.
  } cvt_state_e;

  // 現在の状態.
  cvt_state_e state;
  // 次の状態.
  cvt_state_e state_next;

  // 結果の出力に必要な命令の情報.
  typedef struct packed {
    opcode_t opcode;  // 命令の種類.
    logic [VADDR_WIDTH-1:0] op_addr;  // 命令のアドレス.
    logic rd_exist;  // rdを持つか.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;  // 書き込み先(浮動小数点のタグ).
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;  // active listの番号.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
  } cvt_op_info_t;

  // 実行中の命令の情報.
  cvt_op_info_t op_info, op_info_next;
  // 丸めモード(DYNは解決済み).
  logic [2:0] rm, rm_next;
  // 変換先が単精度か.
  logic is_s, is_s_next;
  // 入力の符号.
  logic sign, sign_next;
  // 入力の絶対値.
  logic [XLEN-1:0] mag, mag_next;
  // 正規化後の指数.
  logic signed [FP_EXP_WIDTH-1:0] r_exp, r_exp_next;
  // 正規化後の仮数(MSB=1).
  logic [65:0] r_sig, r_sig_next;
  // 結果.
  logic [XLEN-1:0] res, res_next;
  // 例外フラグ.
  logic [4:0] flags, flags_next;

  always_comb begin
    // 入力の値(32bitの命令では下位32bitを拡張済み).
    automatic logic [XLEN-1:0] v;
    // 入力が符号付きか.
    automatic logic sgn;
    // 先頭の0の数.
    automatic logic [6:0] lz;
    // 丸めの結果.
    automatic fp_rounded_t rr;

    state_next = state;
    op_info_next = op_info;
    rm_next = rm;
    is_s_next = is_s;
    sign_next = sign;
    mag_next = mag;
    r_exp_next = r_exp;
    r_sig_next = r_sig;
    res_next = res;
    flags_next = flags;

    op_out = '{
        valid: 0,
        opcode: op_info.opcode,
        op_addr: op_info.op_addr,
        rd_exist: op_info.rd_exist,
        rd: op_info.rd,
        rd_val: res,
        al_idx: op_info.al_idx,
        actual_taken: 0,
        actual_taken_addr: 0,
        ldst_target_vaddr: 0,
        ldst_target_paddr: 0,
        is_page_fault: 0,
        is_access_fault: 0,
        br_mask: op_info.br_mask,
        is_br: 0,
        br_tag: 0,
        fflags: flags
    };

    rr = fp_round_pack(is_s, sign, r_exp, r_sig, rm);

    case (state)
      CVT_IDLE: begin
        if (op_in.valid && !br_killed(op_in.br_mask, br_update)) begin
          op_info_next = '{
              opcode: op_in.opcode,
              op_addr: op_in.op_addr,
              rd_exist: op_in.rd_exist,
              rd: op_in.rd,
              al_idx: op_in.al_idx,
              br_mask: op_in.br_mask
          };
          rm_next = (op_in.imm[2:0] == RM_DYN) ? frm_in : op_in.imm[2:0];
          is_s_next = op_in.opcode inside {FCVT_S_W, FCVT_S_WU, FCVT_S_L, FCVT_S_LU, FMV_W_X};
          flags_next = '0;
          case (op_in.opcode)
            FCVT_S_W, FCVT_D_W: begin
              v = {{32{op_in.rs1_val[31]}}, op_in.rs1_val[31:0]};
              sgn = 1;
            end
            FCVT_S_WU, FCVT_D_WU: begin
              v = {32'd0, op_in.rs1_val[31:0]};
              sgn = 0;
            end
            FCVT_S_L, FCVT_D_L: begin
              v = op_in.rs1_val;
              sgn = 1;
            end
            default: begin  // FCVT_S_LU, FCVT_D_LU, FMV
              v = op_in.rs1_val;
              sgn = 0;
            end
          endcase
          sign_next = sgn && v[XLEN-1];
          mag_next = (sgn && v[XLEN-1]) ? -v : v;
          if (op_in.opcode == FMV_W_X) begin
            res_next = {32'hFFFF_FFFF, op_in.rs1_val[31:0]};
            state_next = CVT_DONE;
          end else if (op_in.opcode == FMV_D_X) begin
            res_next = op_in.rs1_val;
            state_next = CVT_DONE;
          end else begin
            state_next = CVT_NORM;
          end
        end
      end

      CVT_NORM: begin
        if (mag == 0) begin
          res_next = fp_zero(is_s, 0);
          state_next = CVT_DONE;
        end else begin
          lz = fp_lzc66({mag, 2'b0});
          r_exp_next = FP_EXP_WIDTH'(63) - FP_EXP_WIDTH'(lz);
          r_sig_next = {mag << lz, 2'b0};
          state_next = CVT_ROUND;
        end
      end

      CVT_ROUND: begin
        res_next = rr.bits;
        flags_next = rr.fflags;
        state_next = CVT_DONE;
      end

      CVT_DONE: begin
        op_out.valid = 1;
        state_next = CVT_IDLE;
      end

      default: state_next = CVT_IDLE;
    endcase

    // 実行中の命令が分岐予測ミスでkillされた場合は中断する.
    if (state != CVT_IDLE && br_killed(op_info.br_mask, br_update)) begin
      state_next = CVT_IDLE;
      op_out.valid = 0;
    end
    // 保持している命令のマスクから,このサイクルで解放されたタグを落とす.
    op_info_next.br_mask = br_clear(op_info_next.br_mask, br_update);

    if (flush_in) begin
      state_next = CVT_IDLE;
      op_out.valid = 0;
    end
  end

  // [2026-12-09] state_nextではなくFFの状態と現在の入力から判定する.
  // IDLEなら,このサイクルに命令が来ていれば次は実行中. DONEは必ず次にIDLEへ戻る.
  // (killやflushでIDLEへ戻る場合も止めるので,変更前より保守的.)
  always_comb begin
    stall_out = (state == CVT_IDLE) ? op_in.valid : (state != CVT_DONE);
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= CVT_IDLE;
      op_info <= '0;
      rm <= '0;
      is_s <= 0;
      sign <= 0;
      mag <= '0;
      r_exp <= '0;
      r_sig <= '0;
      res <= '0;
      flags <= '0;
    end else begin
      state <= state_next;
      op_info <= op_info_next;
      rm <= rm_next;
      is_s <= is_s_next;
      sign <= sign_next;
      mag <= mag_next;
      r_exp <= r_exp_next;
      r_sig <= r_sig_next;
      res <= res_next;
      flags <= flags_next;
    end
  end

endmodule
