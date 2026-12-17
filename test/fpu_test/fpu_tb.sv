`timescale 1ns / 1ps
// [2026-12-09] FPU と FpConvert の単体テスト.
// gen_vectors.py が作ったベクタ(opcode rm a b c expected flags)を読み,1つずつ実行して比べる.
// 実行: +vec=<ベクタファイル>

`include "COMMON_PARAMS.svh"
`include "HART_DEFS.svh"
`include "FP_FUNCS.svh"

module fpu_tb;
  import COMMON_PARAMS::*;
  import HART_DEFS::*;
  import FP_FUNCS::*;

  // クロックとリセット.
  logic clock = 0, reset = 1;
  // FPUへの入力と出力.
  fp_uop_t fpu_in;
  vuop_result_t fpu_out;
  // FPUのstall.
  logic fpu_stall;
  // FpConvertへの入力と出力.
  vuop_back_t cvt_in;
  vuop_result_t cvt_out;
  // FpConvertのstall.
  logic cvt_stall;
  // 分岐の通知(テストでは使わない).
  br_update_t br_update;

  always #5 clock = !clock;

  FPU fpu (
      .clock(clock),
      .reset(reset),
      .flush_in(1'b0),
      .br_update(br_update),
      .op_in(fpu_in),
      .op_out(fpu_out),
      .stall_out(fpu_stall)
  );

  FpConvert cvt (
      .clock(clock),
      .reset(reset),
      .flush_in(1'b0),
      .br_update(br_update),
      .frm_in(3'd0),
      .op_in(cvt_in),
      .op_out(cvt_out),
      .stall_out(cvt_stall)
  );

  // 整数入力の命令(FpConvertで実行する)か.
  function automatic logic is_cvt_op(input logic [7:0] code);
    return code inside {FCVT_S_W, FCVT_S_WU, FCVT_S_L, FCVT_S_LU, FMV_W_X,
                        FCVT_D_W, FCVT_D_WU, FCVT_D_L, FCVT_D_LU, FMV_D_X};
  endfunction

  initial begin
    // ベクタファイルの名前とハンドル.
    string vec;
    int fd;
    // 読んだ値.
    logic [7:0] code;
    logic [2:0] rm;
    logic [63:0] a, b, c, exp_res;
    logic [4:0] exp_flags;
    // 得られた値.
    logic [63:0] got_res;
    logic [4:0] got_flags;
    // 件数.
    int n, nerr, cycles, maxcyc;
    // 命令ごとの失敗数.
    int err_by_op[int];

    br_update = '0;
    fpu_in = '0;
    cvt_in = '0;
    if (!$value$plusargs("vec=%s", vec)) vec = "vectors.txt";
    fd = $fopen(vec, "r");
    if (fd == 0) $fatal(1, "cannot open %s", vec);
    repeat (3) @(posedge clock);
    reset = 0;
    n = 0;
    nerr = 0;
    maxcyc = 0;
    while ($fscanf(fd, "%h %h %h %h %h %h %h\n", code, rm, a, b, c, exp_res, exp_flags) == 7) begin
      @(negedge clock);
      if (is_cvt_op(code)) begin
        cvt_in = '0;
        cvt_in.valid = 1;
        cvt_in.opcode = opcode_t'(code);
        cvt_in.rd_exist = 1;
        cvt_in.rs1_val = a;
        cvt_in.imm = 64'(rm);
      end else begin
        fpu_in = '0;
        fpu_in.valid = 1;
        fpu_in.opcode = opcode_t'(code);
        fpu_in.rd_exist = 1;
        fpu_in.rm = rm;
        fpu_in.rs1_val = a;
        fpu_in.rs2_val = b;
        fpu_in.rs3_val = c;
      end
      @(negedge clock);
      fpu_in.valid = 0;
      cvt_in.valid = 0;
      cycles = 1;
      while (!fpu_out.valid && !cvt_out.valid) begin
        @(negedge clock);
        cycles++;
        if (cycles > 200) $fatal(1, "timeout op=%02x", code);
      end
      if (cycles > maxcyc) maxcyc = cycles;
      got_res = fpu_out.valid ? fpu_out.rd_val : cvt_out.rd_val;
      got_flags = fpu_out.valid ? fpu_out.fflags : cvt_out.fflags;
      if (got_res !== exp_res || got_flags !== exp_flags) begin
        nerr++;
        err_by_op[code]++;
        if (err_by_op[code] <= 3)
          $display("MISMATCH op=%02x rm=%0d a=%016x b=%016x c=%016x exp=%016x/%02x got=%016x/%02x",
                   code, rm, a, b, c, exp_res, exp_flags, got_res, got_flags);
      end
      n++;
    end
    foreach (err_by_op[k]) $display("op %02x: %0d errors", k, err_by_op[k]);
    $display("DONE vectors=%0d errors=%0d max_latency=%0d", n, nerr, maxcyc);
    $finish;
  end

endmodule
