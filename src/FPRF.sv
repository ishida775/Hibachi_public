`timescale 1ns / 1ps
// [2026-12-09] 浮動小数点の物理レジスタファイル(FPRF).
// タグのMSBが1(浮動小数点)の物理レジスタを,タグの下位ビットで持つ.
//
// 読み出し:
//   - FIQから発行された命令のrs1,rs2,rs3(NUM_OF_FPRF_FPU_READ_PORT ポート). 読んだ値と丸めモード(DYNはfrmに置き換え)をFPUへ渡す.
//     [2026-12-12] ポートが3未満なら,必要なオペランドだけを複数サイクル(ラウンド)に分けて読み,
//     全部そろったサイクルにFPUへ渡す. 読んでいる間は busy_out でFIQの発行を止める.
//     発行後に遅れて読んでも値は変わらない(その物理レジスタはこの命令のコミットまで解放されない).
//   - FSW/FSDのストアデータ(1ポート). INTPRFのst/amoのrs2と同じタイミング・番号で読む.
// 書き込み(INTPRFと同じくresult_op2で書く):
//   - DIVのポート(FpConvert: 整数->浮動小数点), LDのポート(FLW/FLD), FPUのポート.
//   - FLWはLWUとして実行されるので,上位32bitを1にしてNaN-boxingする.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "FP_FUNCS.svh"

module FPRF
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import FP_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // 分岐マスクの更新通知.
    input br_update_t br_update,
    // CSRのfrm(動的丸めモード).
    input logic [2:0] frm_in,

    // FIQから発行された命令.
    input vuop_front_t op_in,
    // FPUへ渡す命令.
    output fp_uop_t op_out,

    // FSW/FSDのストアデータの読み出し(INTPRFから).
    input logic st_rs2_r_en[NUM_OF_ST_AMO_ISSUE],
    input logic [$clog2(NUM_OF_PHYREGS)-1:0] st_rs2_r_idx[NUM_OF_ST_AMO_ISSUE],
    output logic [XLEN-1:0] st_rs2_fp_val[NUM_OF_ST_AMO_ISSUE],

    // [2026-12-12] オペランドを読んでいる途中(FIQは次の命令を発行しない).
    output logic busy_out,

    // 実行結果(result_op2).
    input vuop_result_t op_feedback[NUM_OF_RESULT_FEEDBACKS]
);

  // FPU用の読み出しポートの数.
  localparam int unsigned FPU_RP = NUM_OF_FPRF_FPU_READ_PORT;
  // 読み出しポートの数(FPU用 + ストア用).
  localparam int unsigned NUM_OF_FPRF_READ_PORT = FPU_RP + NUM_OF_ST_AMO_ISSUE;
  // 書き込みポートの数(DIV, LD, FPU). [2026-12-12] 結果のポートを共有するときはDIV(=FPU), LD.
  localparam int unsigned NUM_OF_FPRF_WRITE_PORT = SHARE_MISC_RESULT_PORT
      ? NUM_OF_DIV_EXE + NUM_OF_LD_EXE : NUM_OF_DIV_EXE + NUM_OF_LD_EXE + NUM_OF_FPU_EXE;

  // 書き込みポートiが受け持つフィードバックの番号.
  function automatic int unsigned fb_of_write_port(input int unsigned i);
    if (i < NUM_OF_DIV_EXE) return FB_DIV_BASE + i;
    if (i < NUM_OF_DIV_EXE + NUM_OF_LD_EXE) return FB_LD_BASE + (i - NUM_OF_DIV_EXE);
    return FB_FPU_BASE + (i - NUM_OF_DIV_EXE - NUM_OF_LD_EXE);
  endfunction

  // RAMの読み出し有効/番号/データ.
  // FPの物理レジスタ番号(NUM_OF_INT_PHYREGS+i)からFPRF内の番号iを得る.
  function automatic logic [INT_PHYREGS_IDX_WIDTH-1:0] fp_ridx(input logic [PHYREGS_IDX_WIDTH-1:0] t);
    return INT_PHYREGS_IDX_WIDTH'(t - PHYREGS_IDX_WIDTH'(NUM_OF_INT_PHYREGS));
  endfunction
  logic r_en[NUM_OF_FPRF_READ_PORT];
  logic [INT_PHYREGS_IDX_WIDTH-1:0] r_idx[NUM_OF_FPRF_READ_PORT];
  logic [XLEN-1:0] r_data[NUM_OF_FPRF_READ_PORT];
  // RAMの書き込み有効/番号/データ.
  logic w_en[NUM_OF_FPRF_WRITE_PORT];
  logic [INT_PHYREGS_IDX_WIDTH-1:0] w_idx[NUM_OF_FPRF_WRITE_PORT];
  logic [XLEN-1:0] w_data[NUM_OF_FPRF_WRITE_PORT];

  LVTRAM #(
      .RAM_WIDTH(XLEN),
      .RAM_DEPTH(NUM_OF_INT_PHYREGS),
      .NUM_OF_READ_PORT(NUM_OF_FPRF_READ_PORT),
      .NUM_OF_WRITE_PORT(NUM_OF_FPRF_WRITE_PORT),
      // ASIC向けではリセットしない(INTPRFと同じ).
      .ASIC_FF_RF_RESET(0)
  ) fpreg (
      .clock(clock),
      .reset(reset),
      .r_en(r_en),
      .r_ram_idx(r_idx),
      .r_data(r_data),
      .w_en(w_en),
      .w_ram_idx(w_idx),
      .w_data(w_data)
  );

  // ------------------------------------------------------------
  // [2026-12-12] オペランドの読み出し(ラウンド単位).
  //   ラウンドrでは,オペランド r*FPU_RP 〜 r*FPU_RP+FPU_RP-1 (0:rs1, 1:rs2, 2:rs3) を読む.
  //   RAMの読み出しは1サイクルかかるので,ラウンドrのデータはその次のサイクルに r_data に出る.
  // ------------------------------------------------------------
  // 読んでいる命令があるか(この命令のデータが r_data に出るサイクルに1).
  logic busy;
  // 読んでいる命令.
  vuop_front_t op_hold;
  // r_data に出ているデータのラウンド.
  logic [1:0] rnd;
  // 前のラウンドで読んだオペランドの値.
  logic [XLEN-1:0] val_q[3];

  // 命令が使うオペランドの数.
  function automatic int unsigned num_operands(input vuop_front_t op);
    if (op.rs3_exist) return 3;
    if (op.rs2_exist) return 2;
    return 1;
  endfunction

  // 命令のラウンド数.
  function automatic logic [1:0] num_rounds(input vuop_front_t op);
    return 2'((num_operands(op) + FPU_RP - 1) / FPU_RP);
  endfunction

  // オペランドkの物理レジスタ番号.
  function automatic logic [INT_PHYREGS_IDX_WIDTH-1:0] operand_idx(input vuop_front_t op,
                                                                  input int unsigned k);
    case (k)
      0: return fp_ridx(op.rs1);
      1: return fp_ridx(op.rs2);
      default: return fp_ridx(op.rs3);
    endcase
  endfunction

  // 今のサイクルのデータが最後のラウンドか.
  logic last_round;
  // 次のサイクルにr_dataへ出るラウンドを読むか, それはどの命令のどのラウンドか.
  logic read_next;
  vuop_front_t read_op;
  logic [1:0] read_rnd;

  always_comb begin
    last_round = busy && (rnd == num_rounds(op_hold) - 2'd1);
    // 新しい命令はラウンド0から,読んでいる命令は次のラウンドを読む.
    // (読んでいる間はFIQが発行しないので,両方が同時に起きることは無い.)
    if (busy && !last_round) begin
      read_next = 1;
      read_op = op_hold;
      read_rnd = rnd + 2'd1;
    end else begin
      read_next = op_in.valid;
      read_op = op_in;
      read_rnd = 0;
    end
    busy_out = busy;
  end

  // 読み出し.
  always_comb begin
    for (int unsigned j = 0; j < FPU_RP; j++) begin
      r_en[j] = 1;
      r_idx[j] = operand_idx(read_op, 32'(read_rnd) * FPU_RP + j);
    end
    for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) begin
      r_en[FPU_RP+i] = st_rs2_r_en[i];
      r_idx[FPU_RP+i] = fp_ridx(st_rs2_r_idx[i]);
      st_rs2_fp_val[i] = r_data[FPU_RP+i];
    end
  end

  // 書き込み.
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_FPRF_WRITE_PORT; i++) begin
      // このポートが受け持つフィードバック.
      automatic vuop_result_t fb = op_feedback[fb_of_write_port(i)];
      w_en[i] = fb.valid && fb.rd_exist && is_fp_tag(fb.rd);
      w_idx[i] = fp_ridx(fb.rd);
      // FLW(LWUとして実行)は上位32bitを1にする.
      w_data[i] = (fb.opcode == LWU) ? {32'hFFFF_FFFF, fb.rd_val[31:0]} : fb.rd_val;
    end
  end

  // FPUへの出力. 最後のラウンドのデータが出たサイクルに,前のラウンドの値と合わせて渡す.
  always_comb begin
    // 命令の丸めモード.
    automatic logic [2:0] rm = op_hold.imm[2:0];
    // オペランドの値.
    automatic logic [XLEN-1:0] v[3];
    for (int unsigned k = 0; k < 3; k++) begin
      if (k / FPU_RP == 32'(rnd)) begin
        v[k] = r_data[k%FPU_RP];
      end else begin
        v[k] = val_q[k];
      end
    end
    op_out = '{
        valid: last_round && op_hold.valid && !br_killed(op_hold.br_mask, br_update),
        opcode: op_hold.opcode,
        op_addr: op_hold.op_addr,
        rd_exist: op_hold.rd_exist,
        rd: op_hold.rd,
        rm: (rm == RM_DYN) ? frm_in : rm,
        rs1_val: v[0],
        rs2_val: v[1],
        rs3_val: v[2],
        al_idx: op_hold.al_idx,
        br_mask: br_clear(op_hold.br_mask, br_update)
    };
  end

  always_ff @(posedge clock) begin
    if (reset || flush_in) begin
      busy <= 0;
      op_hold <= '0;
      rnd <= 0;
    end else begin
      // 今のサイクルのデータを保存する(最後のラウンドのデータはそのままFPUへ渡すので不要).
      if (busy && !last_round) begin
        for (int unsigned k = 0; k < 3; k++) begin
          if (k / FPU_RP == 32'(rnd)) begin
            val_q[k] <= r_data[k%FPU_RP];
          end
        end
      end
      if (busy && !last_round) begin
        // 次のラウンド. 分岐予測ミスでkillされた命令はvalidを落として最後まで読む(FPUへは渡らない).
        rnd <= read_rnd;
        op_hold.valid <= op_hold.valid && !br_killed(op_hold.br_mask, br_update);
        op_hold.br_mask <= br_clear(op_hold.br_mask, br_update);
      end else begin
        // 新しい命令(無ければbusyを落とす).
        busy <= op_in.valid;
        rnd <= 0;
        op_hold <= op_in;
        op_hold.valid <= op_in.valid && !br_killed(op_in.br_mask, br_update);
        op_hold.br_mask <= br_clear(op_in.br_mask, br_update);
      end
    end
  end

endmodule
