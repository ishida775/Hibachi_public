//==============================================================================
// modmul.v : 112bit 剰余乗算器  result = a * b mod m
//------------------------------------------------------------------------------
// アクセラレータ (ecdsa_accel.v) とは、下のインタフェースでつながっている。
//
// ■ インタフェース仕様
//   start  : 1 サイクルだけ 1 にすると計算を開始する
//   a, b   : 入力 (0 <= a, b < m)
//   m      : 法 (奇数, m < 2^112)。チップの外から与えられる曲線のパラメータ (p や n) が入る
//            (a, b, m は start のサイクルから done のサイクルまで値が保持されている)
//   done   : 計算が終わったサイクルに 1 サイクルだけ 1 になる
//   result : a * b mod m (0 <= result < m)。done のサイクル以降、次の start まで保持する
//   計算にかかるサイクル数 (start のサイクルから done のサイクルまで) は決めていない
//
// ■ 作り
//   Verilog の * と % で書いている。start のサイクルに a * b mod m を result に取り込み、
//   次のサイクルに done を出す (start から done まで 1 サイクル)。
//==============================================================================
`timescale 1ns / 1ps
`default_nettype none
module modmul (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          start,
    input  wire  [111:0] a,
    input  wire  [111:0] b,
    input  wire  [111:0] m,
    output logic [111:0] result,
    output logic         done
);

  // ===========================================================================
  // パラメータ
  // ===========================================================================
  // OPLAND_WIDTH : 入力 a, b, m のビット幅 (112)。P, N, result の幅に使う。
  localparam int unsigned OPLAND_WIDTH = 112;

  // DIGIT        : radix-8 の 1 桁のビット数 (3)。S の 8 倍 (<< 3) と x のシフト量に使う。
  localparam int unsigned DIGIT = 3;

  // NUM_DIGITS   : 112bit の b を Booth 符号化したときの桁数 (38)。MM のステップ数。
  localparam int unsigned NUM_DIGITS = (OPLAND_WIDTH + 1 + DIGIT - 1) / DIGIT;

  // XW           : 乗数レジスタ x の幅 (114 = 38 * 3)。MM では次の桁の窓 x[113:110] と
  //                次の次の桁の窓 x[110:107] を読む。GEN では x[113] を上から読む。
  localparam int unsigned XW = NUM_DIGITS * DIGIT;

  // VW           : 奇数倍 (3v, 5v, 7v) の幅 (115)。7M < 2^115。P3..N7 と sel_mul8 に使う。
  //                Y3 (3a < 2^114) は VW-1 bit。
  localparam int unsigned VW = OPLAND_WIDTH + 3;

  // W            : 1 ステップの値 (Ss, Sc, A, B, X, Qv, CSA) の幅 (117)。|T| < 2^116 を表せる。
  localparam int unsigned W = OPLAND_WIDTH + 5;

  // HL, HH       : 共有加算器で分ける下位・上位の幅 (59, 58)。HL + HH = W。
  //                共有加算器の幅は HL (上位は 0 を 1bit 足して計算する)。
  localparam int unsigned HL = 59;
  localparam int unsigned HH = W - HL;

  // EW           : 推定値 E と、その計算に使う項 (XT, DY1, QMC) の幅 (15)。mod 2^15 で計算する。
  localparam int unsigned EW = 15;

  // SL           : Ss, Sc から E' に使うビットの下端 (97)。S/2^97 = S[111:97]。
  localparam int unsigned SL = 97;

  // GEN_BITS     : 低速版で 1bit ずつ処理する b のビット数 (112)。GEN の cnt の初期値に使う。
  localparam int unsigned GEN_BITS = OPLAND_WIDTH;

  // ---------------------------------------------------------------------------
  // 法 P, N とその倍数・しきい値 (すべて定数)
  // ---------------------------------------------------------------------------
  // P          : secp112r1 の p = (2^128 - 3) / 76439。参照 : m_fast、Qv、F2L/F2H。
  // N          : secp112r1 のベースポイントの位数 n。参照 : m_is_n、Qv、F2L/F2H。
  localparam logic [OPLAND_WIDTH-1:0] P = 112'hdb7c_2abf62e3_5e668076_bead208b;
  localparam logic [OPLAND_WIDTH-1:0] N = 112'hdb7c_2abf62e3_5e7628df_ac6561c5;

  // P3..N7 : 3P, 5P, 7P, 3N, 5N, 7N。2M, 4M, 6M, 8M はシフトで作る。参照 : Qv (sel_mul8)。
  localparam logic [VW-1:0] P3 = VW'(P) * 3;
  localparam logic [VW-1:0] P5 = VW'(P) * 5;
  localparam logic [VW-1:0] P7 = VW'(P) * 7;
  localparam logic [VW-1:0] N3 = VW'(N) * 3;
  localparam logic [VW-1:0] N5 = VW'(N) * 5;
  localparam logic [VW-1:0] N7 = VW'(N) * 7;

  // THP, THN : q のしきい値 (k = 1..8 が添字 0..7)。E >= THP[k-1] なら q >= k、E <= THN[k-1] なら q <= -k。
  //            THP[k-1] = ceil(((2k-1)M - 3U) / 2U)、THN[k-1] = ceil((-(2k-1)M - 3U) / 2U) - 1。
  //            P と N は上位 50bit 以上が同じなので、どちらから計算しても同じ値になる。
  //            参照 : 比較 (dp, dn) の定数 -THP, -THN-1、IDLE の q0。
  localparam logic signed [EW-1:0] THP[8] = '{
      15'sd218, 15'sd657, 15'sd1096, 15'sd1535, 15'sd1974, 15'sd2413, 15'sd2852, 15'sd3291
  };
  localparam logic signed [EW-1:0] THN[8] = '{
      -15'sd221, -15'sd660, -15'sd1099, -15'sd1538, -15'sd1977, -15'sd2416, -15'sd2855, -15'sd3294
  };

  // QM : round(k * M / 2^100) (k = 1..8 が添字 0..7)。P と N で同じ値。mod 2^15 で使う。
  //      E' の q の項 -q*M/2^100 は、q > 0 なら -QM[|q|-1]、q < 0 なら +QM[|q|-1]。参照 : qmc。
  localparam logic [EW-1:0] QM[8] = '{
      15'd3512, 15'd7024, 15'd10535, 15'd14047, 15'd17559, 15'd21071, 15'd24582, 15'd28094
  };

  // ===========================================================================
  // 状態
  // ===========================================================================
  typedef enum logic [2:0] {
    IDLE,  // start 待ち。start で 3a の下位、最初の 2 桁、最初の q を求め、行き先を決める
    MM,    // 高速版 : 38 ステップの剰余乗算 (1 サイクル目に 3a の上位も求める)
    F1L,   // 高速版 : S = Ss + Sc の下位 59bit
    F1H,   // 高速版 : S = Ss + Sc の上位 58bit (S の符号が分かる)
    F2L,   // 高速版 : S + (S < 0 ? M : 0) の下位 59bit を result に
    F2H,   // 高速版 : 同じく上位を result に入れ、done を出す
    GEN    // 低速版 : 1bit 8 サイクルで R = 2R + b_i*a mod m を 112 回
  } state_t;

  // state : 現在の状態。制御 (always_ff) で更新し、共有加算器などの入力選択でも参照する。
  state_t state;

  // m_is_n : 法が N か。参照 : m_fast、IDLE で use_n に取り込む。
  // m_fast : 法が P か N か (高速版で計算できるか)。参照 : IDLE で行き先を決める。
  logic m_is_n, m_fast;
  assign m_is_n = (m == N);
  assign m_fast = (m == P) || m_is_n;

  // use_n : 高速版の法が N か (0 なら P)。start で決め、done まで変わらない。
  //         更新 : IDLE(start)。参照 : Qv の定数の選択、F2L/F2H で足す値。
  logic use_n;

  // ===========================================================================
  // データパス用レジスタ
  // ===========================================================================
  // Ss, Sc : 高速版の部分剰余 S をキャリーセーブで持つ 2 本のベクトル。Ss + Sc ≡ S (mod 2^W)。
  //          F1L/F1H で Ss = S (2 進) にする。低速版では Ss, Sc を R と作業用に使う。
  //          更新 : IDLE(start) で 0、MM、F1L、F1H、GEN。参照 : 1 ステップ、E'、共有加算器。
  logic [W-1:0] Ss, Sc;

  // Y3 : 3a。IDLE で下位 59bit、MM の 1 サイクル目で上位を共有加算器で作る。a, 2a, 4a は配線。
  //      参照 : X のセレクタ (2 サイクル目以降)。
  logic [VW-2:0] Y3;

  // creg : 共有加算器の下位の桁上げ (次のサイクルの上位の計算に使う)。
  //        更新 : IDLE, F1L, F2L, GEN (下位の計算)。参照 : MM の 1 サイクル目, F1H, F2H, GEN (上位)。
  logic creg;

  // x : 乗数 b の、まだ使っていない桁 (上詰め)。
  //     高速版 : 次の桁の窓は x[113:110]、次の次の桁の窓は x[110:107]。MM で 3bit 左シフト。
  //     低速版 : 今のビットは x[113]。GEN で 1 ビット処理するごとに 1bit 左シフト。
  logic [XW-1:0] x;

  // dneg, dk : 今のステップの Booth 桁 d。dneg = 1 なら負、dk は |d| の one-hot (1~4)。
  //            更新 : IDLE(start), MM。参照 : X のセレクタ、A の bit0 (+1)。
  logic dneg;
  logic [3:0] dk;

  // XT  : 今の桁の d*a/2^100 の近似 (EW bit, 2 の補数)。E' の項。
  // DY1 : 次の桁の d_next*a/2^103 の近似 (EW bit)。E' の項。
  //       どちらも 1 サイクル前に作る。更新 : IDLE(start), MM。参照 : E' の圧縮 (u1, v1, u2, v2)。
  logic [EW-1:0] XT, DY1;

  // qk, qpos, qneg : 今のステップの商 q。qk は |q| の one-hot (qk[k-1] = 1 なら |q| = k)、
  //                  qpos = (q > 0)、qneg = (q < 0)。1 サイクル前に求めておく (商の先読み)。
  //                  更新 : IDLE(start) で最初の q、MM で次の q。参照 : Qv のセレクタ、c1 の bit0、qmc。
  logic [7:0] qk;
  logic qpos, qneg;

  // cnt : 残り回数のカウンタ。MM は 37 から、GEN は 111 から数え下げ、0 で次の状態へ進む。
  //       MM では cnt == 37 (1 サイクル目) で 3a の上位を計算する。
  logic [6:0] cnt;

  // gph : 低速版の 1bit 内の段階 (0~7)。更新・参照 : GEN と共有加算器の入力選択。
  //   0, 1 : Sc = 2Ss + b_i*a (下位, 上位)
  //   2, 3 : Ss = Sc - m      (下位, 上位)
  //   4    : Ss < 0 なら Ss = Sc   (R = 2R + b_i*a から m を 1 回引いたもの)
  //   5, 6 : Sc = Ss - m      (下位, 上位)
  //   7    : Sc >= 0 なら Ss = Sc  (もう 1 回引いたもの)。b の次のビットへ
  logic [2:0] gph;

  // ===========================================================================
  // Booth 桁の解読 (radix-8)
  //   booth_dec(w) : 4bit の窓 w = {上 3bit, その下の 1bit} から -4*w[3] + 2*w[2] + w[1] + w[0]
  //                  を求め、{符号, |値| の one-hot} を返す。
  //                  使う場所 : IDLE (最初の 2 桁)、MM (次の桁と次の次の桁)。
  // ===========================================================================
  function automatic logic [4:0] booth_dec(input logic [3:0] w);
    unique case (w)
      4'b0000, 4'b1111: return 5'b0_0000;  //  0
      4'b0001, 4'b0010: return 5'b0_0001;  // +1
      4'b0011, 4'b0100: return 5'b0_0010;  // +2
      4'b0101, 4'b0110: return 5'b0_0100;  // +3
      4'b0111:          return 5'b0_1000;  // +4
      4'b1000:          return 5'b1_1000;  // -4
      4'b1001, 4'b1010: return 5'b1_0100;  // -3
      4'b1011, 4'b1100: return 5'b1_0010;  // -2
      4'b1101, 4'b1110: return 5'b1_0001;  // -1
    endcase
  endfunction

  // ===========================================================================
  // 倍数の選択 (W bit。neg = 1 なら 1 の補数にし、+1 は CSA の空いた bit0 で足す)
  //   sel_mul4 : k (one-hot, 1~4) * v。v3 = 3v。使う場所 : X (d * a)。
  //   sel_mul8 : k (one-hot, 1~8) * v。v3, v5, v7 = 3v, 5v, 7v。使う場所 : Qv (q * M, 定数)。
  // ===========================================================================
  function automatic logic [W-1:0] sel_mul4(input logic [3:0] k, input logic neg,
                                            input logic [OPLAND_WIDTH-1:0] v1,
                                            input logic [VW-2:0] v3);
    logic [W-1:0] mag;  // k * v (符号反転前)
    mag = ({W{k[0]}} & W'(v1)) | ({W{k[1]}} & (W'(v1) << 1))
        | ({W{k[2]}} & W'(v3)) | ({W{k[3]}} & (W'(v1) << 2));
    return mag ^ {W{neg}};
  endfunction

  function automatic logic [W-1:0] sel_mul8(input logic [7:0] k, input logic neg,
                                            input logic [OPLAND_WIDTH-1:0] v1,
                                            input logic [VW-1:0] v3, input logic [VW-1:0] v5,
                                            input logic [VW-1:0] v7);
    logic [W-1:0] mag;  // k * v (符号反転前)
    mag = ({W{k[0]}} & W'(v1)) | ({W{k[1]}} & (W'(v1) << 1))
        | ({W{k[2]}} & W'(v3)) | ({W{k[3]}} & (W'(v1) << 2))
        | ({W{k[4]}} & W'(v5)) | ({W{k[5]}} & (W'(v3) << 1))
        | ({W{k[6]}} & W'(v7)) | ({W{k[7]}} & (W'(v1) << 3));
    return mag ^ {W{neg}};
  endfunction

  // ===========================================================================
  // E' の項の近似 (小さな乗算。どれもレジスタに入れる前に計算するのでクリティカルパスに入らない)
  //   top_mul(dig, v) : floor(|d| * v / 8) を EW bit で返す (d < 0 なら 1 の補数)。
  //     XT  = top_mul(d, a[111:97])  ≈ d * a / 2^100
  //     DY1 = top_mul(d, a[111:100]) ≈ d * a / 2^103
  //   使う場所 : xt_n, dy_n, IDLE の q0。
  // ===========================================================================
  function automatic logic [EW-1:0] top_mul(input logic [4:0] dig, input logic [EW-1:0] v);
    logic [EW+2:0] mag;  // |d| * v (EW+3 bit)
    mag = ({(EW + 3) {dig[0]}} & (EW + 3)'(v)) | ({(EW + 3) {dig[1]}} & ((EW + 3)'(v) << 1))
        | ({(EW + 3) {dig[2]}} & ((EW + 3)'(v) + ((EW + 3)'(v) << 1)))
        | ({(EW + 3) {dig[3]}} & ((EW + 3)'(v) << 2));
    return mag[EW+2:3] ^ {EW{dig[4]}};
  endfunction

  // ===========================================================================
  // 次の桁の解読と、E' の項の次の値
  // ===========================================================================
  // d0_dig, d1_dig : b の最初の 2 桁 ({00, b} の窓 [113:110] と [110:107])。参照 : IDLE(start)。
  logic [4:0] d0_dig, d1_dig;
  assign d0_dig = booth_dec({2'b00, b[OPLAND_WIDTH-1:OPLAND_WIDTH-2]});
  assign d1_dig = booth_dec(b[OPLAND_WIDTH-2:OPLAND_WIDTH-5]);

  // nxt_dig, nxt2_dig : MM で x から解読した次の桁と次の次の桁。参照 : MM で dneg, dk と XT, DY1。
  logic [4:0] nxt_dig, nxt2_dig;
  assign nxt_dig  = booth_dec(x[XW-1:XW-4]);
  assign nxt2_dig = booth_dec(x[XW-4:XW-7]);

  // xt_n, dy_n : XT, DY1 の次の値。IDLE では最初の 2 桁、MM では次の桁と次の次の桁から作る。
  //              参照 : IDLE(start), MM で XT, DY1 に取り込む。
  logic [EW-1:0] xt_n, dy_n;
  assign xt_n = top_mul((state == IDLE) ? d0_dig : nxt_dig, a[OPLAND_WIDTH-1:SL]);
  assign dy_n = top_mul((state == IDLE) ? d1_dig : nxt2_dig, EW'(a[OPLAND_WIDTH-1:SL+3]));

  // ---------------------------------------------------------------------------
  // 最初のステップの q (IDLE で求める)
  //   S = 0 なので E = d0*a/U (d0 = 0, 1, 2 なので E < 2 * 439 < THP[2]、q0 は 0, 1, 2)。
  // ---------------------------------------------------------------------------
  // e0 : 最初のステップの推定値 ≈ d0*a/2^103。参照 : q0 の比較。
  logic [EW-1:0] e0;
  assign e0 = top_mul(d0_dig, EW'(a[OPLAND_WIDTH-1:SL+3]));

  // q0_1, q0_2 : 最初の q が 1 以上か、2 以上か。参照 : IDLE(start) で qk, qpos に取り込む。
  logic q0_1, q0_2;
  assign q0_1 = ($signed(e0) >= THP[0]);
  assign q0_2 = ($signed(e0) >= THP[1]);

  // ===========================================================================
  // 高速版 1 ステップの組合せ回路 (MM で使う)
  // ===========================================================================
  // ---- 広い経路 : S_next = 8S + d*a - q*M (q はレジスタ) ----
  // X : d * a (W bit, d < 0 なら 1 の補数。+1 は A の bit0)。参照 : 1 段目 CSA。
  // A, B : 8*Ss (bit0 に d < 0 の +1) と 8*Sc。参照 : 1 段目 CSA。
  logic [W-1:0] X, A, B;

  // Qv : -q * M (W bit。M は use_n で P か N。q > 0 なら |q|M の 1 の補数で、+1 は c1 の bit0)。
  //      参照 : 2 段目 CSA。
  logic [W-1:0] Qv;

  // s1, c1, maj1 : 1 段目 CSA (A + B + X) の和、桁上げ (bit0 に qpos)、多数決。参照 : 2 段目 CSA。
  // s2, c2, maj2 : 2 段目 CSA (s1 + c1 + Qv) の和、桁上げ、多数決。s2 + c2 ≡ S_next (mod 2^W)。
  //                参照 : MM で Ss, Sc に取り込む。
  logic [W-1:0] s1, c1, maj1, s2, c2, maj2;

  // ---- 小さなループ : 次の q ----
  // u1, v1, u2, v2 : レジスタから始まる 4 項 S[111:97] の 2 本、XT、DY1 を 2 段の 3:2 圧縮で
  //                  2 本 (u2, v2) にしたもの (mod 2^EW)。q を待たずに求まる。参照 : es, ec。
  logic [EW-1:0] u1, v1, u2, v2;

  // qmc : E' の q の項 -q*M/2^100 (EW bit)。q のレジスタで定数 ±QM を選ぶ。参照 : es, ec。
  logic [EW-1:0] qmc;

  // es, ec : E' = u2 + v2 + qmc を 3:2 圧縮した 2 本 (mod 2^EW)。参照 : dp, dn。
  logic [EW-1:0] es, ec;

  // dp, dn : 各しきい値との差。dp[k-1] = E' - THP[k-1]、dn[k-1] = E' - THN[k-1] - 1 (mod 2^EW)。
  //          最上位ビットが符号。参照 : gp, gn。
  logic [EW-1:0] dp[8];
  logic [EW-1:0] dn[8];

  // gp, gn : 次の q の温度計符号。gp[k-1] = (E' >= THP[k-1]) は q >= k、gn[k-1] は q <= -k。
  //          参照 : qk_n, qpos_n, qneg_n。
  logic [7:0] gp, gn;

  // qk_n, qpos_n, qneg_n : 次の q (one-hot と符号)。参照 : MM で qk, qpos, qneg に取り込む。
  logic [7:0] qk_n;
  logic qpos_n, qneg_n;

  always_comb begin
    // ---- 広い経路 ----
    X = sel_mul4(dk, dneg, a, Y3);
    A = {Ss[W-DIGIT-1:0], 2'b00, dneg};
    B = {Sc[W-DIGIT-1:0], 3'b000};
    Qv = use_n ? sel_mul8(qk, qpos, N, N3, N5, N7) : sel_mul8(qk, qpos, P, P3, P5, P7);

    s1 = A ^ B ^ X;
    maj1 = (A & B) | (A & X) | (B & X);
    c1 = {maj1[W-2:0], qpos};
    s2 = s1 ^ c1 ^ Qv;
    maj2 = (s1 & c1) | (s1 & Qv) | (c1 & Qv);
    c2 = {maj2[W-2:0], 1'b0};

    // ---- 小さなループ ----
    // q を待たない 4 項を 2 本にまとめる
    u1 = Ss[SL+EW-1:SL] ^ Sc[SL+EW-1:SL] ^ XT;
    v1 = {((Ss[SL+EW-2:SL] & Sc[SL+EW-2:SL]) | (Ss[SL+EW-2:SL] & XT[EW-2:0])
         | (Sc[SL+EW-2:SL] & XT[EW-2:0])), 1'b0};
    u2 = u1 ^ v1 ^ DY1;
    v2 = {((u1[EW-2:0] & v1[EW-2:0]) | (u1[EW-2:0] & DY1[EW-2:0]) | (v1[EW-2:0] & DY1[EW-2:0])),
          1'b0};

    // q の項 (定数の選択)
    qmc = '0;
    for (int k = 0; k < 8; k++) begin
      qmc = qmc | ({EW{qk[k] & qpos}} & EW'(-QM[k])) | ({EW{qk[k] & qneg}} & QM[k]);
    end

    // E' = u2 + v2 + qmc を 2 本にし、各しきい値との差の符号を求める
    es = u2 ^ v2 ^ qmc;
    ec = {((u2[EW-2:0] & v2[EW-2:0]) | (u2[EW-2:0] & qmc[EW-2:0]) | (v2[EW-2:0] & qmc[EW-2:0])),
          1'b0};
    for (int k = 0; k < 8; k++) begin
      dp[k] = es + ec + EW'(-THP[k]);
      dn[k] = es + ec + EW'(-THN[k] - 15'sd1);
      gp[k] = ~dp[k][EW-1];  // E' - THP >= 0
      gn[k] = dn[k][EW-1];  // E' - THN - 1 < 0
    end
    for (int k = 0; k < 7; k++) qk_n[k] = (gp[k] & ~gp[k+1]) | (gn[k] & ~gn[k+1]);
    qk_n[7] = gp[7] | gn[7];
    qpos_n  = gp[0];
    qneg_n  = gn[0];
  end

  // ===========================================================================
  // 共有加算器 (HL = 59bit) : add_y = add_a + add_b + add_ci (add_y[HL] は桁上げ)
  //   IDLE            : 3a の下位          (a + 2a)
  //   MM (cnt == 37)  : 3a の上位          (+ creg)
  //   F1L, F1H        : S = Ss + Sc の下位, 上位
  //   F2L, F2H        : S + (S < 0 ? M : 0) の下位, 上位
  //   GEN             : gph の表のとおり (m を引くときは ~m + 1)
  // ===========================================================================
  // op_a, op_b : 加算する 2 つの W bit の値 (下位・上位の選択前)。
  // op_ci      : 下位の計算の桁上げ入力 (m を引くときの +1)。
  // hi         : 上位 (bit116:59) を計算するサイクルか。
  // 参照 : add_a, add_b, add_ci。
  logic [W-1:0] op_a, op_b;
  logic op_ci, hi;

  // add_a, add_b, add_ci, add_y : 共有加算器の入力と出力。
  //   参照 : IDLE/MM (Y3), F1L/F1H (Ss), F2L/F2H (result), GEN (Ss, Sc)。
  logic [HL-1:0] add_a, add_b;
  logic add_ci;
  logic [HL:0] add_y;

  // mfast : 高速版の法 M (use_n で P か N)。参照 : F2L, F2H。
  logic [OPLAND_WIDTH-1:0] mfast;
  assign mfast = use_n ? N : P;

  always_comb begin
    op_a  = '0;
    op_b  = '0;
    op_ci = 1'b0;
    hi    = 1'b0;
    unique case (state)
      IDLE: begin
        op_a = W'(a);
        op_b = W'(a) << 1;
      end
      MM: begin
        op_a = W'(a);
        op_b = W'(a) << 1;
        hi   = 1'b1;
      end
      F1L, F1H: begin
        op_a = Ss;
        op_b = Sc;
        hi   = (state == F1H);
      end
      F2L, F2H: begin
        op_a = Ss;
        op_b = Ss[W-1] ? W'(mfast) : '0;
        hi   = (state == F2H);
      end
      GEN: begin
        hi = gph[0] ^ (gph >= 3'd5);  // 1, 3, 6 が上位
        if (gph <= 3'd1) begin
          op_a = Ss << 1;
          op_b = x[XW-1] ? W'(a) : '0;
        end else if (gph <= 3'd3) begin
          op_a  = Sc;
          op_b  = ~W'(m);
          op_ci = 1'b1;
        end else begin
          op_a  = Ss;
          op_b  = ~W'(m);
          op_ci = 1'b1;
        end
      end
      default: ;
    endcase
    if (hi) begin
      add_a  = HL'(op_a[W-1:HL]);
      add_b  = HL'(op_b[W-1:HL]);
      add_ci = creg;
    end else begin
      add_a  = op_a[HL-1:0];
      add_b  = op_b[HL-1:0];
      add_ci = op_ci;
    end
    add_y = (HL + 1)'(add_a) + (HL + 1)'(add_b) + (HL + 1)'(add_ci);
  end

  // ---------------------------------------------------------------------------
  // 制御
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state  <= IDLE;
      result <= '0;
      done   <= 1'b0;
      use_n  <= 1'b0;
      Ss     <= '0;
      Sc     <= '0;
      Y3     <= '0;
      creg   <= 1'b0;
      x      <= '0;
      dneg   <= 1'b0;
      dk     <= '0;
      XT     <= '0;
      DY1    <= '0;
      qk     <= '0;
      qpos   <= 1'b0;
      qneg   <= 1'b0;
      cnt    <= '0;
      gph    <= '0;
    end else begin
      done <= 1'b0;

      unique case (state)
        IDLE: begin
          if (start) begin
            Ss    <= '0;
            Sc    <= '0;
            gph   <= '0;
            use_n <= m_is_n;
            if (m_fast) begin
              // 高速版の準備 : 3a の下位、最初の桁、E' の項、最初の q
              Y3[HL-1:0] <= add_y[HL-1:0];
              creg       <= add_y[HL];
              {dneg, dk} <= d0_dig;
              XT         <= xt_n;
              DY1        <= dy_n;
              qk         <= {6'b0, q0_2, q0_1 & ~q0_2};
              qpos       <= q0_1;
              qneg       <= 1'b0;
              x          <= {b[OPLAND_WIDTH-2:0], 3'b000};  // = {00, b} << 3
              cnt        <= 7'(NUM_DIGITS - 1);
              state      <= MM;
            end else begin
              // 低速版の準備 : b を x に上詰めで入れる (今のビットは x[113])
              x     <= {b, 2'b00};
              cnt   <= 7'(GEN_BITS - 1);
              state <= GEN;
            end
          end
        end

        MM: begin
          if (cnt == 7'(NUM_DIGITS - 1)) Y3[VW-2:HL] <= add_y[VW-2-HL:0];  // 3a の上位
          Ss         <= s2;
          Sc         <= c2;
          {dneg, dk} <= nxt_dig;
          XT         <= xt_n;
          DY1        <= dy_n;
          qk         <= qk_n;
          qpos       <= qpos_n;
          qneg       <= qneg_n;
          x          <= x << DIGIT;
          if (cnt == 0) state <= F1L;
          else cnt <= cnt - 1'b1;
        end

        F1L: begin
          Ss[HL-1:0] <= add_y[HL-1:0];
          creg       <= add_y[HL];
          state      <= F1H;
        end

        F1H: begin
          Ss[W-1:HL] <= add_y[HH-1:0];  // Ss = S (2 進)
          state      <= F2L;
        end

        F2L: begin
          result[HL-1:0] <= add_y[HL-1:0];
          creg           <= add_y[HL];
          state          <= F2H;
        end

        F2H: begin
          result[OPLAND_WIDTH-1:HL] <= add_y[OPLAND_WIDTH-HL-1:0];  // 0 <= S < M
          done                      <= 1'b1;
          state                     <= IDLE;
        end

        GEN: begin
          unique case (gph)
            3'd0: begin
              Sc[HL-1:0] <= add_y[HL-1:0];
              creg       <= add_y[HL];
            end
            3'd1: Sc[W-1:HL] <= add_y[HH-1:0];  // Sc = 2R + b_i*a
            3'd2: begin
              Ss[HL-1:0] <= add_y[HL-1:0];
              creg       <= add_y[HL];
            end
            3'd3: Ss[W-1:HL] <= add_y[HH-1:0];  // Ss = Sc - m
            3'd4: if (Ss[W-1]) Ss <= Sc;  // 負なら引く前の値に戻す
            3'd5: begin
              Sc[HL-1:0] <= add_y[HL-1:0];
              creg       <= add_y[HL];
            end
            3'd6: Sc[W-1:HL] <= add_y[HH-1:0];  // Sc = Ss - m
            3'd7: begin
              if (!Sc[W-1]) Ss <= Sc;  // 負でなければ引いた値にする
              x <= x << 1;
              if (cnt == 0) begin
                result <= Sc[W-1] ? Ss[OPLAND_WIDTH-1:0] : Sc[OPLAND_WIDTH-1:0];
                done   <= 1'b1;
                state  <= IDLE;
              end else begin
                cnt <= cnt - 1'b1;
              end
            end
            default: ;
          endcase
          gph <= gph + 1'b1;  // 7 の次は 0 (3bit で巡回)
        end

        default: state <= IDLE;
      endcase
    end
  end

endmodule
`default_nettype wire
