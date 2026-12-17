`timescale 1ns / 1ps
// [2026-12-09] 浮動小数点演算器(F/D拡張).
// 面積を抑えるため,演算器は1つで,1命令ずつ複数サイクルかけて処理する(実行中はstall_outを出す).
// FIQ(FpIssueQueue)から発行され,FPRFでレジスタを読んだ命令を受け取る.
//
// 扱う命令(整数->浮動小数点の変換とFMV.W.X/D.Xは,整数側のDIVポートのFpConvertで行う):
//   FMA系  : FADD, FSUB, FMUL, FMADD, FMSUB, FNMSUB, FNMADD
//            乗算(14bitずつ4サイクル) -> 桁合わせ -> 加算 -> 正規化 -> 丸め.
//            FADD/FSUBは a*1.0 ± b として同じ経路で計算する.
//   除算/平方根: 1サイクルに1bitずつ求める(56回).
//   その他 : FSGNJ*, FMIN/FMAX, FEQ/FLT/FLE, FCLASS, FMV.X.W/D, FCVT(浮動小数点->整数, S<->D).
//
// レイテンシ(受け取りから結果まで): その他 2〜3, FMA系 約9, 除算/平方根 約59.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "FP_FUNCS.svh"

module FPU
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import FP_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // 分岐マスクの更新通知. 実行中の命令がkillされたら中断する.
    input br_update_t br_update,
    input fp_uop_t op_in,
    output vuop_result_t op_out,
    // 次のサイクルで命令を受け取れないときに1.
    output logic stall_out,
    // [2026-12-12] 結果を受け取れるか(結果のポートを共有するとき,他のユニットが使っていれば0).
    // 0ならFPU_DONEのまま結果を保持する.
    input logic out_ready
);

  // ----------------------------------------------------------
  // パラメータ
  // ----------------------------------------------------------
  // 乗算で1サイクルに処理する乗数のビット数.
  localparam int unsigned MUL_CHUNK = 14;
  // 乗算の繰り返し回数(53bitを4回で).
  localparam int unsigned MUL_STEPS = 4;
  // FMAの桁合わせの窓の幅(積106bit + 加数53bit + 余裕).
  localparam int unsigned FMA_W = 164;
  // 除算/平方根で求めるビット数.
  localparam int unsigned DS_BITS = 56;

  // ----------------------------------------------------------
  // 状態
  // ----------------------------------------------------------
  typedef enum logic [3:0] {
    FPU_IDLE,      // 命令待ち.
    FPU_SIMPLE,    // その他の命令の計算.
    FPU_FMA_SPEC,  // FMA系の特殊値の判定.
    FPU_FMA_MUL,   // 仮数の乗算.
    FPU_FMA_ALIGN, // 桁合わせ.
    FPU_FMA_ADD,   // 加算.
    FPU_FMA_NORM,  // 正規化.
    FPU_DS_SPEC,   // 除算/平方根の特殊値の判定と初期化.
    FPU_DS_ITER,   // 除算/平方根の繰り返し.
    FPU_DS_POST,   // 除算/平方根の正規化.
    FPU_ROUND,     // 丸め.
    FPU_DONE       // 結果を出力する.
  } fpu_state_e;

  // 現在の状態.
  fpu_state_e state;
  // 次の状態.
  fpu_state_e state_next;

  // 結果の出力に必要な命令の情報.
  typedef struct packed {
    opcode_t opcode;  // 命令の種類.
    logic [VADDR_WIDTH-1:0] op_addr;  // 命令のアドレス.
    logic rd_exist;  // rdを持つか.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;  // 書き込み先.
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;  // active listの番号.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
  } fpu_op_info_t;

  // 実行中の命令の情報.
  fpu_op_info_t op_info, op_info_next;
  // 丸めモード.
  logic [2:0] rm, rm_next;
  // 演算の形式が単精度か(丸めの形式もこれに従う).
  logic is_s, is_s_next;
  // 入力の生の値(符号操作やFMVで使う).
  logic [XLEN-1:0] raw_a, raw_a_next, raw_b, raw_b_next;
  // 展開した入力. FMA系では a*b+c の a,b,c(符号の反転は適用済み).
  fp_unpacked_t ua, ua_next, ub, ub_next, uc, uc_next;
  // FMA系で加数cがあるか(FMULでは無い).
  logic has_c, has_c_next;
  // 積の符号(FNMADD/FNMSUBの反転を含む).
  logic psign, psign_next;

  // 乗算: 被乗数,未処理の乗数,上位の部分和,下位に押し出したビット,回数.
  logic [52:0] mul_rest, mul_rest_next;
  logic [67:0] mul_acc, mul_acc_next;
  logic [55:0] mul_lo, mul_lo_next;
  logic [2:0] step, step_next;

  // 桁合わせ後の積と加数(窓の最下位の指数はwin_lsb).
  logic [FMA_W-1:0] pw, pw_next, cw, cw_next;
  logic signed [FP_EXP_WIDTH-1:0] win_lsb, win_lsb_next;
  // 加算結果の絶対値と符号.
  logic [FMA_W:0] sum_mag, sum_mag_next;
  logic sum_sign, sum_sign_next;

  // 除算/平方根: 部分剰余,商/根,平方根の被開平数(上位から2bitずつ取り出す),回数.
  logic [59:0] ds_rem, ds_rem_next;
  logic [55:0] ds_q, ds_q_next;
  logic [111:0] ds_x, ds_x_next;
  logic [5:0] ds_cnt, ds_cnt_next;
  // 平方根か.
  logic is_sqrt, is_sqrt_next;

  // 丸めへの入力.
  logic r_sign, r_sign_next;
  logic signed [FP_EXP_WIDTH-1:0] r_exp, r_exp_next;
  logic [65:0] r_sig, r_sig_next;

  // 結果と例外フラグ.
  logic [XLEN-1:0] res, res_next;
  logic [4:0] flags, flags_next;

  // ----------------------------------------------------------
  // 補助関数
  // ----------------------------------------------------------
  // 命令がFMA系か.
  function automatic logic is_fma_op(input opcode_t o);
    return o inside {FADD_S, FSUB_S, FMUL_S, FMADD_S, FMSUB_S, FNMSUB_S, FNMADD_S,
                     FADD_D, FSUB_D, FMUL_D, FMADD_D, FMSUB_D, FNMSUB_D, FNMADD_D};
  endfunction

  // 1.0の展開値.
  function automatic fp_unpacked_t fp_one();
    fp_unpacked_t u;
    u = '0;
    u.sig = 53'h10_0000_0000_0000;
    return u;
  endfunction

  // 値を窓へ置く. shamt>=0なら左シフト,負なら右シフトして,捨てたビットをbit0へORする.
  function automatic logic [FMA_W-1:0] place(input logic [105:0] v,
                                             input logic signed [FP_EXP_WIDTH-1:0] shamt);
    // 結果.
    logic [FMA_W-1:0] w;
    // 右シフト量.
    logic signed [FP_EXP_WIDTH-1:0] rs;
    if (shamt >= 0) begin
      w = FMA_W'(v) << shamt;
    end else begin
      rs = -shamt;
      if (rs >= 106) begin
        w = FMA_W'(v != 0);
      end else begin
        w = FMA_W'(v) >> rs;
        w[0] = w[0] | ((v & ((106'd1 << rs) - 106'd1)) != 0);
      end
    end
    return w;
  endfunction

  // 大きさの比較 |u| < |v| (どちらもNaNでない).
  function automatic logic mag_lt(input fp_unpacked_t u, input fp_unpacked_t v);
    if (u.is_inf) return 0;
    if (v.is_inf) return 1;
    if (v.is_zero) return 0;
    if (u.is_zero) return 1;
    if (u.exp != v.exp) return u.exp < v.exp;
    return u.sig < v.sig;
  endfunction

  // u < v (どちらもNaNでない).
  function automatic logic fp_lt(input fp_unpacked_t u, input fp_unpacked_t v);
    if (u.is_zero && v.is_zero) return 0;
    if (u.sign != v.sign) return u.sign;
    return u.sign ? mag_lt(v, u) : mag_lt(u, v);
  endfunction

  // u == v (どちらもNaNでない).
  function automatic logic fp_eq(input fp_unpacked_t u, input fp_unpacked_t v);
    if (u.is_zero && v.is_zero) return 1;
    return (u.sign == v.sign) && (u.is_zero == v.is_zero) && (u.is_inf == v.is_inf) &&
           (u.is_inf || u.is_zero || (u.exp == v.exp && u.sig == v.sig));
  endfunction

  // fclassの結果.
  function automatic logic [9:0] fp_class(input fp_unpacked_t u);
    if (u.is_nan) return u.is_snan ? 10'h100 : 10'h200;
    if (u.is_inf) return u.sign ? 10'h001 : 10'h080;
    if (u.is_zero) return u.sign ? 10'h008 : 10'h010;
    if (u.is_sub) return u.sign ? 10'h004 : 10'h020;
    return u.sign ? 10'h002 : 10'h040;
  endfunction

  // 浮動小数点->整数. is64:64bit, sgn:符号付き. {結果(64bit), NV, NX}を返す.
  function automatic logic [65:0] fp_to_int(input fp_unpacked_t u, input logic [2:0] rmode,
                                            input logic is64, input logic sgn);
    // 整数部,丸めビット,sticky.
    logic [63:0] ip;
    logic rnd, stk;
    // シフト用の作業領域.
    logic [180:0] y;
    // 丸め後の絶対値.
    logic [64:0] mag;
    // 範囲外か.
    logic ovf;
    // 結果.
    logic [63:0] v;
    // 最大値/最小値(64bitへ拡張済み).
    logic [63:0] vmax, vmin;
    vmax = sgn ? (is64 ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF) : 64'hFFFF_FFFF_FFFF_FFFF;
    vmin = sgn ? (is64 ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000) : 64'h0;
    if (u.is_nan) return {vmax, 1'b1, 1'b0};
    if (u.is_inf) return {u.sign ? vmin : vmax, 1'b1, 1'b0};
    if (u.is_zero) return {64'd0, 1'b0, 1'b0};
    if (u.exp > 63) return {u.sign ? vmin : vmax, 1'b1, 1'b0};
    if (u.exp < -1) begin
      ip = 0;
      rnd = 0;
      stk = 1;
    end else begin
      y = {64'd0, u.sig, 64'd0} << (u.exp + 1);
      ip = y[180:117];
      rnd = y[116];
      stk = (y[115:0] != 0);
    end
    mag = {1'b0, ip} + 65'(fp_round_inc(rmode, u.sign, ip[0], rnd, stk));
    if (sgn) begin
      ovf = u.sign ? (mag > (is64 ? 65'h1_0000_0000_0000_0000 >> 1 : 65'h8000_0000))
                   : (mag > (is64 ? 65'h7FFF_FFFF_FFFF_FFFF : 65'h7FFF_FFFF));
    end else begin
      ovf = u.sign ? (mag != 0) : (mag > (is64 ? 65'hFFFF_FFFF_FFFF_FFFF : 65'hFFFF_FFFF));
    end
    if (ovf) return {u.sign ? vmin : vmax, 1'b1, 1'b0};
    v = u.sign ? -mag[63:0] : mag[63:0];
    if (!is64) v = {{32{v[31]}}, v[31:0]};
    return {v, 1'b0, rnd || stk};
  endfunction

  // ----------------------------------------------------------
  // 本体
  // ----------------------------------------------------------
  always_comb begin
    // FMA系の命令の種類による入力の割り当て.
    automatic fp_unpacked_t a_u, b_u, c_u;
    // 単精度か.
    automatic logic s_in;
    // 乗算の部分積.
    automatic logic [67:0] mul_sum;
    // 積の値(106bit)と,積の指数.
    automatic logic [105:0] prod;
    automatic logic signed [FP_EXP_WIDTH-1:0] ep, hi_e;
    // 加算.
    automatic logic [FMA_W+1:0] diff;
    // 正規化.
    automatic logic [8:0] lz;
    automatic logic [FMA_W:0] norm;
    // 除算/平方根の作業.
    automatic logic [59:0] trial;
    automatic logic signed [FP_EXP_WIDTH-1:0] e2;
    automatic logic [53:0] radicand;
    // 丸め結果.
    automatic fp_rounded_t rr;
    // 比較やmin/maxの作業.
    automatic logic lt, eq, a_nan, b_nan, any_snan;
    // FP->整数の結果.
    automatic logic [65:0] ti;
    // NaN-boxingを取った入力.
    automatic logic [31:0] xs, ys;

    state_next = state;
    op_info_next = op_info;
    rm_next = rm;
    is_s_next = is_s;
    raw_a_next = raw_a;
    raw_b_next = raw_b;
    ua_next = ua;
    ub_next = ub;
    uc_next = uc;
    has_c_next = has_c;
    psign_next = psign;
    mul_rest_next = mul_rest;
    mul_acc_next = mul_acc;
    mul_lo_next = mul_lo;
    step_next = step;
    pw_next = pw;
    cw_next = cw;
    win_lsb_next = win_lsb;
    sum_mag_next = sum_mag;
    sum_sign_next = sum_sign;
    ds_rem_next = ds_rem;
    ds_q_next = ds_q;
    ds_x_next = ds_x;
    ds_cnt_next = ds_cnt;
    is_sqrt_next = is_sqrt;
    r_sign_next = r_sign;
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

    rr = fp_round_pack(is_s, r_sign, r_exp, r_sig, rm);

    case (state)
      FPU_IDLE: begin
        if (op_in.valid && !br_killed(op_in.br_mask, br_update)) begin
          op_info_next = '{
              opcode: op_in.opcode,
              op_addr: op_in.op_addr,
              rd_exist: op_in.rd_exist,
              rd: op_in.rd,
              al_idx: op_in.al_idx,
              br_mask: op_in.br_mask
          };
          rm_next = op_in.rm;
          s_in = fp_is_s_op(op_in.opcode) || (op_in.opcode == FCVT_D_S);
          is_s_next = s_in;
          raw_a_next = op_in.rs1_val;
          raw_b_next = op_in.rs2_val;
          a_u = fp_unpack(s_in, op_in.rs1_val);
          b_u = fp_unpack(s_in, op_in.rs2_val);
          c_u = fp_unpack(s_in, op_in.rs3_val);
          flags_next = '0;
          res_next = '0;
          if (is_fma_op(op_in.opcode)) begin
            // a*b(+c)の形にそろえる.
            case (op_in.opcode)
              FADD_S, FADD_D, FSUB_S, FSUB_D: begin
                ua_next = a_u;
                ub_next = fp_one();
                uc_next = b_u;
                uc_next.sign = b_u.sign ^ (op_in.opcode inside {FSUB_S, FSUB_D});
                has_c_next = 1;
                psign_next = a_u.sign;
              end
              FMUL_S, FMUL_D: begin
                ua_next = a_u;
                ub_next = b_u;
                uc_next = '0;
                has_c_next = 0;
                psign_next = a_u.sign ^ b_u.sign;
              end
              default: begin  // FMADD, FMSUB, FNMSUB, FNMADD
                ua_next = a_u;
                ub_next = b_u;
                uc_next = c_u;
                uc_next.sign = c_u.sign ^ (op_in.opcode inside {FMSUB_S, FMSUB_D, FNMADD_S, FNMADD_D});
                has_c_next = 1;
                psign_next = a_u.sign ^ b_u.sign ^ (op_in.opcode inside {FNMSUB_S, FNMSUB_D, FNMADD_S, FNMADD_D});
              end
            endcase
            state_next = FPU_FMA_SPEC;
          end else if (op_in.opcode inside {FDIV_S, FDIV_D, FSQRT_S, FSQRT_D}) begin
            ua_next = a_u;
            ub_next = b_u;
            is_sqrt_next = op_in.opcode inside {FSQRT_S, FSQRT_D};
            state_next = FPU_DS_SPEC;
          end else begin
            // FCVT.S.D は倍精度の入力を単精度へ丸める.
            if (op_in.opcode == FCVT_S_D) begin
              a_u = fp_unpack(0, op_in.rs1_val);
              is_s_next = 1;
            end
            if (op_in.opcode == FCVT_D_S) begin
              is_s_next = 0;
            end
            ua_next = a_u;
            ub_next = b_u;
            state_next = FPU_SIMPLE;
          end
        end
      end

      // ------------------------------------------------------------
      // その他の命令
      // ------------------------------------------------------------
      FPU_SIMPLE: begin
        a_nan = ua.is_nan;
        b_nan = ub.is_nan;
        any_snan = ua.is_snan || ub.is_snan;
        lt = fp_lt(ua, ub);
        eq = fp_eq(ua, ub);
        xs = fp_unbox_s(raw_a);
        ys = fp_unbox_s(raw_b);
        state_next = FPU_DONE;
        case (op_info.opcode)
          FSGNJ_S:  res_next = {32'hFFFF_FFFF, ys[31], xs[30:0]};
          FSGNJN_S: res_next = {32'hFFFF_FFFF, !ys[31], xs[30:0]};
          FSGNJX_S: res_next = {32'hFFFF_FFFF, xs[31] ^ ys[31], xs[30:0]};
          FSGNJ_D:  res_next = {raw_b[63], raw_a[62:0]};
          FSGNJN_D: res_next = {!raw_b[63], raw_a[62:0]};
          FSGNJX_D: res_next = {raw_a[63] ^ raw_b[63], raw_a[62:0]};
          FMIN_S, FMAX_S, FMIN_D, FMAX_D: begin
            flags_next[FFLAG_NV] = any_snan;
            if (a_nan && b_nan) begin
              // 両方NaNなら標準NaN.
              res_next = fp_cnan(is_s);
            end else if (a_nan) begin
              res_next = is_s ? {32'hFFFF_FFFF, ys} : raw_b;
            end else if (b_nan) begin
              res_next = is_s ? {32'hFFFF_FFFF, xs} : raw_a;
            end else if ((op_info.opcode inside {FMIN_S, FMIN_D}) ?
                         (lt || (eq && ua.sign)) :            // min: a<b, または±0でaが負.
                         ((!lt && !eq) || (eq && !ua.sign))) begin  // max: a>b, または±0でaが正.
              res_next = is_s ? {32'hFFFF_FFFF, xs} : raw_a;
            end else begin
              res_next = is_s ? {32'hFFFF_FFFF, ys} : raw_b;
            end
          end
          FEQ_S, FEQ_D: begin
            flags_next[FFLAG_NV] = any_snan;
            res_next = (a_nan || b_nan) ? 64'd0 : 64'(eq);
          end
          FLT_S, FLT_D: begin
            flags_next[FFLAG_NV] = a_nan || b_nan;
            res_next = (a_nan || b_nan) ? 64'd0 : 64'(lt);
          end
          FLE_S, FLE_D: begin
            flags_next[FFLAG_NV] = a_nan || b_nan;
            res_next = (a_nan || b_nan) ? 64'd0 : 64'(lt || eq);
          end
          FCLASS_S, FCLASS_D: res_next = 64'(fp_class(ua));
          FMV_X_W: res_next = {{32{raw_a[31]}}, raw_a[31:0]};
          FMV_X_D: res_next = raw_a;
          FCVT_W_S, FCVT_W_D, FCVT_WU_S, FCVT_WU_D, FCVT_L_S, FCVT_L_D, FCVT_LU_S, FCVT_LU_D: begin
            ti = fp_to_int(ua, rm, op_info.opcode inside {FCVT_L_S, FCVT_L_D, FCVT_LU_S, FCVT_LU_D},
                           op_info.opcode inside {FCVT_W_S, FCVT_W_D, FCVT_L_S, FCVT_L_D});
            res_next = ti[65:2];
            flags_next[FFLAG_NV] = ti[1];
            flags_next[FFLAG_NX] = ti[0];
          end
          FCVT_S_D, FCVT_D_S: begin
            // 変換先の形式(is_s)で丸める.
            if (ua.is_nan) begin
              res_next = fp_cnan(is_s);
              flags_next[FFLAG_NV] = ua.is_snan;
            end else if (ua.is_inf) begin
              res_next = fp_inf(is_s, ua.sign);
            end else if (ua.is_zero) begin
              res_next = fp_zero(is_s, ua.sign);
            end else begin
              r_sign_next = ua.sign;
              r_exp_next = ua.exp;
              r_sig_next = {ua.sig, 13'd0};
              state_next = FPU_ROUND;
            end
          end
          default: res_next = '0;
        endcase
      end

      // ------------------------------------------------------------
      // FMA系
      // ------------------------------------------------------------
      FPU_FMA_SPEC: begin
        state_next = FPU_DONE;
        if (ua.is_nan || ub.is_nan || (has_c && uc.is_nan)) begin
          res_next = fp_cnan(is_s);
          flags_next[FFLAG_NV] = ua.is_snan || ub.is_snan || (has_c && uc.is_snan) ||
                                 (ua.is_inf && ub.is_zero) || (ua.is_zero && ub.is_inf);
        end else if ((ua.is_inf && ub.is_zero) || (ua.is_zero && ub.is_inf)) begin
          res_next = fp_cnan(is_s);
          flags_next[FFLAG_NV] = 1;
        end else if (ua.is_inf || ub.is_inf) begin
          if (has_c && uc.is_inf && uc.sign != psign) begin
            res_next = fp_cnan(is_s);
            flags_next[FFLAG_NV] = 1;
          end else begin
            res_next = fp_inf(is_s, psign);
          end
        end else if (has_c && uc.is_inf) begin
          res_next = fp_inf(is_s, uc.sign);
        end else if (ua.is_zero || ub.is_zero) begin
          // 積が0.
          if (!has_c) begin
            res_next = fp_zero(is_s, psign);
          end else if (uc.is_zero) begin
            res_next = fp_zero(is_s, (psign == uc.sign) ? psign : (rm == RM_RDN));
          end else begin
            // 結果はcそのもの(丸めは誤差なし).
            r_sign_next = uc.sign;
            r_exp_next = uc.exp;
            r_sig_next = {uc.sig, 13'd0};
            state_next = FPU_ROUND;
          end
        end else begin
          // 通常の計算. 乗算の準備.
          mul_rest_next = ub.sig;
          mul_acc_next = '0;
          mul_lo_next = '0;
          step_next = '0;
          state_next = FPU_FMA_MUL;
        end
      end

      FPU_FMA_MUL: begin
        // 乗数を下位から14bitずつ処理し,部分和を右へシフトしながら下位をmul_loへ押し出す.
        mul_sum = mul_acc + 68'(ua.sig) * 68'(mul_rest[MUL_CHUNK-1:0]);
        mul_lo_next = {mul_sum[MUL_CHUNK-1:0], mul_lo[55:MUL_CHUNK]};
        mul_acc_next = mul_sum >> MUL_CHUNK;
        mul_rest_next = mul_rest >> MUL_CHUNK;
        step_next = step + 1;
        if (step == 3'(MUL_STEPS - 1)) begin
          state_next = FPU_FMA_ALIGN;
        end
      end

      FPU_FMA_ALIGN: begin
        // 積 = prod * 2^(ep-104), 加数 = c.sig * 2^(c.exp-52).
        prod = {mul_acc[49:0], mul_lo};
        ep = ua.exp + ub.exp;
        hi_e = (has_c && !uc.is_zero && uc.exp > ep + 1) ? uc.exp : ep + 1;
        win_lsb_next = hi_e - FP_EXP_WIDTH'(FMA_W - 1);
        pw_next = place(prod, (ep - FP_EXP_WIDTH'(104)) - (hi_e - FP_EXP_WIDTH'(FMA_W - 1)));
        if (has_c && !uc.is_zero) begin
          cw_next = place({53'd0, uc.sig}, (uc.exp - FP_EXP_WIDTH'(52)) - (hi_e - FP_EXP_WIDTH'(FMA_W - 1)));
        end else begin
          cw_next = '0;
        end
        state_next = FPU_FMA_ADD;
      end

      FPU_FMA_ADD: begin
        if (psign == uc.sign || cw == 0) begin
          sum_mag_next = {1'b0, pw} + {1'b0, cw};
          sum_sign_next = psign;
        end else begin
          diff = {2'b0, pw} - {2'b0, cw};
          if (diff[FMA_W+1]) begin
            sum_mag_next = {1'b0, cw} - {1'b0, pw};
            sum_sign_next = uc.sign;
          end else begin
            sum_mag_next = diff[FMA_W:0];
            sum_sign_next = psign;
          end
        end
        state_next = FPU_FMA_NORM;
      end

      FPU_FMA_NORM: begin
        if (sum_mag == 0) begin
          // 完全に打ち消し合った.
          res_next = fp_zero(is_s, rm == RM_RDN);
          state_next = FPU_DONE;
        end else begin
          lz = '0;
          for (int i = 0; i <= FMA_W; i++) begin
            if (sum_mag[i]) lz = 9'(FMA_W - i);
          end
          norm = sum_mag << lz;
          r_sign_next = sum_sign;
          // 窓のbit FMA_W の指数は win_lsb + FMA_W.
          r_exp_next = win_lsb + FP_EXP_WIDTH'(FMA_W) - FP_EXP_WIDTH'(lz);
          r_sig_next = norm[FMA_W -: 66];
          r_sig_next[0] = r_sig_next[0] | (norm[FMA_W-66:0] != 0);
          state_next = FPU_ROUND;
        end
      end

      // ------------------------------------------------------------
      // 除算/平方根
      // ------------------------------------------------------------
      FPU_DS_SPEC: begin
        state_next = FPU_DONE;
        if (!is_sqrt) begin
          if (ua.is_nan || ub.is_nan) begin
            res_next = fp_cnan(is_s);
            flags_next[FFLAG_NV] = ua.is_snan || ub.is_snan;
          end else if ((ua.is_inf && ub.is_inf) || (ua.is_zero && ub.is_zero)) begin
            res_next = fp_cnan(is_s);
            flags_next[FFLAG_NV] = 1;
          end else if (ua.is_inf) begin
            res_next = fp_inf(is_s, ua.sign ^ ub.sign);
          end else if (ub.is_inf) begin
            res_next = fp_zero(is_s, ua.sign ^ ub.sign);
          end else if (ub.is_zero) begin
            res_next = fp_inf(is_s, ua.sign ^ ub.sign);
            flags_next[FFLAG_DZ] = 1;
          end else if (ua.is_zero) begin
            res_next = fp_zero(is_s, ua.sign ^ ub.sign);
          end else begin
            ds_rem_next = 60'(ua.sig);
            ds_q_next = '0;
            ds_cnt_next = '0;
            state_next = FPU_DS_ITER;
          end
        end else begin
          if (ua.is_nan) begin
            res_next = fp_cnan(is_s);
            flags_next[FFLAG_NV] = ua.is_snan;
          end else if (ua.is_zero) begin
            res_next = fp_zero(is_s, ua.sign);
          end else if (ua.sign) begin
            res_next = fp_cnan(is_s);
            flags_next[FFLAG_NV] = 1;
          end else if (ua.is_inf) begin
            res_next = fp_inf(is_s, 0);
          end else begin
            // 指数を偶数にそろえる(奇数なら仮数を2倍).
            radicand = ua.exp[0] ? {ua.sig, 1'b0} : {1'b0, ua.sig};
            ds_x_next = {radicand, 58'd0};
            ds_rem_next = '0;
            ds_q_next = '0;
            ds_cnt_next = '0;
            state_next = FPU_DS_ITER;
          end
        end
      end

      FPU_DS_ITER: begin
        if (!is_sqrt) begin
          // 引き戻し法の除算. 商のbitは 2^0 から順に求まる.
          if (ds_rem >= 60'(ub.sig)) begin
            ds_q_next = {ds_q[54:0], 1'b1};
            ds_rem_next = (ds_rem - 60'(ub.sig)) << 1;
          end else begin
            ds_q_next = {ds_q[54:0], 1'b0};
            ds_rem_next = ds_rem << 1;
          end
        end else begin
          // 1桁ずつの平方根. 被開平数を上位から2bitずつ取り込む.
          ds_rem_next = {ds_rem[57:0], ds_x[111:110]};
          ds_x_next = ds_x << 2;
          trial = {2'b0, ds_q, 2'b01};
          if ({ds_rem[57:0], ds_x[111:110]} >= trial) begin
            ds_rem_next = {ds_rem[57:0], ds_x[111:110]} - trial;
            ds_q_next = {ds_q[54:0], 1'b1};
          end else begin
            ds_q_next = {ds_q[54:0], 1'b0};
          end
        end
        ds_cnt_next = ds_cnt + 1;
        if (ds_cnt == 6'(DS_BITS - 1)) begin
          state_next = FPU_DS_POST;
        end
      end

      FPU_DS_POST: begin
        if (!is_sqrt) begin
          // 商は ds_q * 2^(ea-eb-55). 先頭が0なら1つ左へ.
          r_sign_next = ua.sign ^ ub.sign;
          if (ds_q[55]) begin
            r_exp_next = ua.exp - ub.exp;
            r_sig_next = {ds_q, 10'd0};
          end else begin
            r_exp_next = ua.exp - ub.exp - 1;
            r_sig_next = {ds_q[54:0], 11'd0};
          end
        end else begin
          // 根は ds_q * 2^(e2-55), e2 = floor(exp/2).
          e2 = ua.exp >>> 1;
          r_sign_next = 0;
          r_exp_next = e2;
          r_sig_next = {ds_q, 10'd0};
        end
        r_sig_next[0] = r_sig_next[0] | (ds_rem != 0);
        state_next = FPU_ROUND;
      end

      FPU_ROUND: begin
        res_next = rr.bits;
        flags_next = flags | rr.fflags;
        state_next = FPU_DONE;
      end

      FPU_DONE: begin
        op_out.valid = 1;
        // [2026-12-12] 結果が受け取られなければDONEのまま保持する.
        state_next = out_ready ? FPU_IDLE : FPU_DONE;
      end

      default: state_next = FPU_IDLE;
    endcase

    // 実行中の命令が分岐予測ミスでkillされた場合は中断する.
    if (state != FPU_IDLE && br_killed(op_info.br_mask, br_update)) begin
      state_next = FPU_IDLE;
      op_out.valid = 0;
    end
    // 保持している命令のマスクから,このサイクルで解放されたタグを落とす.
    op_info_next.br_mask = br_clear(op_info_next.br_mask, br_update);

    if (flush_in) begin
      state_next = FPU_IDLE;
      op_out.valid = 0;
    end
  end

  // [2026-12-09] state_nextではなくFFの状態と現在の入力から判定する.
  // IDLEなら,このサイクルに命令が来ていれば次は実行中. DONEは必ず次にIDLEへ戻る.
  // (killやflushでIDLEへ戻る場合も止めるので,変更前より保守的.)
  always_comb begin
    // [2026-12-12] DONEでも結果を出せない(out_ready==0)ならIDLEへ戻らないので止める.
    stall_out = (state == FPU_IDLE) ? op_in.valid : (state != FPU_DONE || !out_ready);
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= FPU_IDLE;
      op_info <= '0;
      rm <= '0;
      is_s <= 0;
      raw_a <= '0;
      raw_b <= '0;
      ua <= '0;
      ub <= '0;
      uc <= '0;
      has_c <= 0;
      psign <= 0;
      mul_rest <= '0;
      mul_acc <= '0;
      mul_lo <= '0;
      step <= '0;
      pw <= '0;
      cw <= '0;
      win_lsb <= '0;
      sum_mag <= '0;
      sum_sign <= 0;
      ds_rem <= '0;
      ds_q <= '0;
      ds_x <= '0;
      ds_cnt <= '0;
      is_sqrt <= 0;
      r_sign <= 0;
      r_exp <= '0;
      r_sig <= '0;
      res <= '0;
      flags <= '0;
    end else begin
      state <= state_next;
      op_info <= op_info_next;
      rm <= rm_next;
      is_s <= is_s_next;
      raw_a <= raw_a_next;
      raw_b <= raw_b_next;
      ua <= ua_next;
      ub <= ub_next;
      uc <= uc_next;
      has_c <= has_c_next;
      psign <= psign_next;
      mul_rest <= mul_rest_next;
      mul_acc <= mul_acc_next;
      mul_lo <= mul_lo_next;
      step <= step_next;
      pw <= pw_next;
      cw <= cw_next;
      win_lsb <= win_lsb_next;
      sum_mag <= sum_mag_next;
      sum_sign <= sum_sign_next;
      ds_rem <= ds_rem_next;
      ds_q <= ds_q_next;
      ds_x <= ds_x_next;
      ds_cnt <= ds_cnt_next;
      is_sqrt <= is_sqrt_next;
      r_sign <= r_sign_next;
      r_exp <= r_exp_next;
      r_sig <= r_sig_next;
      res <= res_next;
      flags <= flags_next;
    end
  end

endmodule
