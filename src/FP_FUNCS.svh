// [2026-12-09] 浮動小数点(F/D拡張)の共通関数.
// 単精度(S)と倍精度(D)を同じ内部表現で扱う.
//
// 内部表現(有限の非ゼロ値):
//   値 = sig * 2^(exp - 52). sigは53bitでbit52が1(非正規化数も正規化して持つ).
//   単精度は仮数を上位に詰めて53bitにする.
// 丸め前の値:
//   値 = sig66 * 2^(exp - 65). sig66はbit65が1. 丸めに使う下位のビットとsticky(bit0にOR)を含む.
//
// RISC-Vの仕様に合わせた点:
//   - NaNの結果は常にcanonical NaN.
//   - アンダーフローは丸め後に判定する(tininess after rounding).
//   - 単精度の値はNaN-boxingされている. boxされていない入力はcanonical NaNとみなす.

`ifndef FP_FUNCS_IFDEF
`define FP_FUNCS_IFDEF

`include "COMMON_PARAMS.svh"

package FP_FUNCS;
  import COMMON_PARAMS::*;

  // 例外フラグのビット位置(fflags).
  localparam int unsigned FFLAG_NV = 4;  // 無効演算.
  localparam int unsigned FFLAG_DZ = 3;  // ゼロ除算.
  localparam int unsigned FFLAG_OF = 2;  // オーバーフロー.
  localparam int unsigned FFLAG_UF = 1;  // アンダーフロー.
  localparam int unsigned FFLAG_NX = 0;  // 不正確.

  // 丸めモード.
  localparam logic [2:0] RM_RNE = 3'd0;  // 最近接偶数.
  localparam logic [2:0] RM_RTZ = 3'd1;  // 0方向.
  localparam logic [2:0] RM_RDN = 3'd2;  // -∞方向.
  localparam logic [2:0] RM_RUP = 3'd3;  // +∞方向.
  localparam logic [2:0] RM_RMM = 3'd4;  // 最近接(0から遠い方).
  localparam logic [2:0] RM_DYN = 3'd7;  // frmを使う(命令のrmフィールドのみ).

  // 内部の指数のビット幅(符号付き). 非正規化数の正規化や積・商の指数を収める.
  localparam int unsigned FP_EXP_WIDTH = 14;

  // canonical NaN(単精度はNaN-boxing済み).
  localparam logic [63:0] CNAN_S = 64'hFFFF_FFFF_7FC0_0000;
  localparam logic [63:0] CNAN_D = 64'h7FF8_0000_0000_0000;

  // 展開した浮動小数点数.
  typedef struct packed {
    logic is_zero;  // ±0.
    logic is_inf;  // ±∞.
    logic is_nan;  // NaN(quiet/signaling).
    logic is_snan;  // signaling NaN.
    logic is_sub;  // 元が非正規化数(fclass用).
    logic sign;  // 符号.
    logic signed [FP_EXP_WIDTH-1:0] exp;  // 指数(バイアスなし).
    logic [52:0] sig;  // 仮数(bit52が1).
  } fp_unpacked_t;

  // 丸めて詰めた結果.
  typedef struct packed {
    logic [63:0] bits;  // 結果(単精度はNaN-boxing済み).
    logic [4:0] fflags;  // 例外フラグ.
  } fp_rounded_t;

  // 先頭から連続する0の数(0入力なら幅).
  function automatic logic [6:0] fp_lzc66(input logic [65:0] x);
    logic [6:0] n;
    n = 7'd66;
    for (int i = 0; i < 66; i++) begin
      if (x[i]) n = 7'(65 - i);
    end
    return n;
  endfunction

  // canonical NaN.
  function automatic logic [63:0] fp_cnan(input logic is_s);
    return is_s ? CNAN_S : CNAN_D;
  endfunction

  // ±∞.
  function automatic logic [63:0] fp_inf(input logic is_s, input logic sign);
    return is_s ? {32'hFFFF_FFFF, sign, 8'hFF, 23'd0} : {sign, 11'h7FF, 52'd0};
  endfunction

  // ±0.
  function automatic logic [63:0] fp_zero(input logic is_s, input logic sign);
    return is_s ? {32'hFFFF_FFFF, sign, 31'd0} : {sign, 63'd0};
  endfunction

  // 単精度の値を取り出す(boxされていなければcanonical NaN).
  function automatic logic [31:0] fp_unbox_s(input logic [63:0] x);
    return (x[63:32] == 32'hFFFF_FFFF) ? x[31:0] : 32'h7FC0_0000;
  endfunction

  // 展開.
  function automatic fp_unpacked_t fp_unpack(input logic is_s, input logic [63:0] x);
    fp_unpacked_t u;
    // 指数部(バイアス付き).
    logic [10:0] e;
    // 仮数部(隠れビットなし, 上詰め52bit).
    logic [51:0] m;
    // 指数部が全て1か.
    logic e_max;
    // 正規化前の仮数(53bit).
    logic [52:0] raw;
    // 非正規化数の先頭の0の数.
    logic [6:0] lz;
    // 単精度の値.
    logic [31:0] f;
    u = '0;
    if (is_s) begin
      f = fp_unbox_s(x);
      u.sign = f[31];
      e = {3'd0, f[30:23]};
      m = {f[22:0], 29'd0};
      e_max = (f[30:23] == 8'hFF);
    end else begin
      u.sign = x[63];
      e = x[62:52];
      m = x[51:0];
      e_max = (x[62:52] == 11'h7FF);
    end
    if (e_max) begin
      u.is_inf = (m == 0);
      u.is_nan = (m != 0);
      u.is_snan = (m != 0) && !m[51];
    end else if (e == 0) begin
      if (m == 0) begin
        u.is_zero = 1;
      end else begin
        u.is_sub = 1;
        raw = {1'b0, m};
        lz = fp_lzc66({raw, 13'd0});
        u.sig = raw << lz;
        u.exp = (is_s ? -FP_EXP_WIDTH'(126) : -FP_EXP_WIDTH'(1022)) - FP_EXP_WIDTH'(lz);
      end
    end else begin
      u.sig = {1'b1, m};
      u.exp = FP_EXP_WIDTH'($signed({1'b0, e})) - (is_s ? FP_EXP_WIDTH'(127) : FP_EXP_WIDTH'(1023));
    end
    return u;
  endfunction

  // 丸めで1を足すか. lsb:残す最下位, rnd:その1つ下, stk:さらに下のOR.
  function automatic logic fp_round_inc(input logic [2:0] rm, input logic sign, input logic lsb,
                                        input logic rnd, input logic stk);
    case (rm)
      RM_RTZ: return 0;
      RM_RDN: return sign && (rnd || stk);
      RM_RUP: return !sign && (rnd || stk);
      RM_RMM: return rnd;
      default: return rnd && (stk || lsb);  // RNE
    endcase
  endfunction

  // 丸めて詰める. 値 = (-1)^sign * sig66 * 2^(exp-65), sig66[65]は1.
  function automatic fp_rounded_t fp_round_pack(input logic is_s, input logic sign,
                                                input logic signed [FP_EXP_WIDTH-1:0] exp,
                                                input logic [65:0] sig66, input logic [2:0] rm);
    fp_rounded_t r;
    // 正規数の最小/最大の指数とバイアス.
    logic signed [FP_EXP_WIDTH-1:0] emin, emax, bias;
    // 非正規化のための右シフト量.
    logic signed [FP_EXP_WIDTH-1:0] sh;
    // シフト後の仮数.
    logic [65:0] sig_d;
    // シフトで捨てたビットのOR.
    logic sh_stk;
    // 丸め後の指数.
    logic signed [FP_EXP_WIDTH-1:0] e_eff;
    // 残す仮数(最大53bit, 右詰め)と丸め後(1bit広い).
    logic [52:0] mant;
    logic [53:0] mant_r;
    // 丸めビットとsticky.
    logic rnd, stk;
    // 丸めで足すか.
    logic inc;
    // 範囲無制限で丸めたときに2^eminへ繰り上がるか(アンダーフロー判定用).
    logic full_carry;
    // 範囲無制限での丸めのビット.
    logic rnd_f, stk_f, all_ones_f;
    // 小さすぎる(tiny)か.
    logic tiny;
    // 不正確か.
    logic inexact;
    // 結果が正規数か.
    logic normal;
    // バイアス付き指数.
    logic [10:0] bexp;
    // 最大値に丸めるか(オーバーフロー時).
    logic to_inf;

    r = '0;
    emin = is_s ? -FP_EXP_WIDTH'(126) : -FP_EXP_WIDTH'(1022);
    emax = is_s ? FP_EXP_WIDTH'(127) : FP_EXP_WIDTH'(1023);
    bias = emax;

    // 非正規化数の範囲なら,指数がeminになるまで右シフトする.
    sh_stk = 0;
    if (exp < emin) begin
      sh = emin - exp;
      if (sh > 66) begin
        sig_d = '0;
        sh_stk = (sig66 != 0);
      end else begin
        sig_d = sig66 >> sh;
        sh_stk = ((sig66 & ((66'd1 << sh) - 66'd1)) != 0);
      end
      e_eff = emin;
    end else begin
      sig_d = sig66;
      e_eff = exp;
    end

    // 精度(S:24bit, D:53bit)で切り出す.
    if (is_s) begin
      mant = {29'd0, sig_d[65:42]};
      rnd = sig_d[41];
      stk = (sig_d[40:0] != 0) || sh_stk;
      rnd_f = sig66[41];
      stk_f = (sig66[40:0] != 0);
      all_ones_f = (sig66[65:42] == '1);
    end else begin
      mant = sig_d[65:13];
      rnd = sig_d[12];
      stk = (sig_d[11:0] != 0) || sh_stk;
      rnd_f = sig66[12];
      stk_f = (sig66[11:0] != 0);
      all_ones_f = (sig66[65:13] == '1);
    end

    inexact = rnd || stk;
    inc = fp_round_inc(rm, sign, mant[0], rnd, stk);
    mant_r = {1'b0, mant} + 54'(inc);

    // 繰り上がりで桁が増えたら右へ1つずらす.
    if (is_s ? mant_r[24] : mant_r[53]) begin
      mant_r = mant_r >> 1;
      e_eff = e_eff + 1;
    end
    normal = is_s ? mant_r[23] : mant_r[52];

    // 丸め後のアンダーフロー判定.
    full_carry = all_ones_f && fp_round_inc(rm, sign, 1'b1, rnd_f, stk_f);
    tiny = (exp < emin - 1) || ((exp == emin - 1) && !full_carry);
    r.fflags[FFLAG_NX] = inexact;
    r.fflags[FFLAG_UF] = tiny && inexact;

    if (normal && e_eff > emax) begin
      // オーバーフロー.
      r.fflags[FFLAG_OF] = 1;
      r.fflags[FFLAG_NX] = 1;
      to_inf = (rm == RM_RNE) || (rm == RM_RMM) || (rm == RM_RUP && !sign) || (rm == RM_RDN && sign) ||
               (rm > RM_RMM);
      if (to_inf) begin
        r.bits = fp_inf(is_s, sign);
      end else begin
        r.bits = is_s ? {32'hFFFF_FFFF, sign, 8'hFE, 23'h7F_FFFF} : {sign, 11'h7FE, 52'hF_FFFF_FFFF_FFFF};
      end
    end else begin
      bexp = normal ? 11'(e_eff + bias) : 11'd0;
      if (is_s) begin
        r.bits = {32'hFFFF_FFFF, sign, bexp[7:0], mant_r[22:0]};
      end else begin
        r.bits = {sign, bexp, mant_r[51:0]};
      end
    end
    return r;
  endfunction

  // 命令が単精度の演算か(FCVTは変換先/変換元で別に扱う).
  function automatic logic fp_is_s_op(input logic [7:0] opcode_raw);
    // HART_DEFSのopcode_tで,単精度の命令は8'h66〜8'h81.
    return (opcode_raw >= 8'h66) && (opcode_raw <= 8'h81);
  endfunction

endpackage

`endif
