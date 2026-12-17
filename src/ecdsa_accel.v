//==============================================================================
// ecdsa_accel.v : ECDSA アクセラレータ (112bit 剰余乗算)  (実験共通バスのターゲット)
//------------------------------------------------------------------------------
// 構成
//   MOD, A, B (レジスタ) ──→ 剰余乗算器 modmul ──→ R (= modmul の result)
//   法 (MOD) は回路に埋め込まず、ソフトウェアが書き込む。曲線のパラメータはチップの外から
//   与えられるので、どの曲線 (112bit 以下) でも、mod p でも mod n でも同じ回路で計算できる。
//
// レジスタ (SOC_ACCEL_BASE からのオフセット。値は accel_defs.vh で一元管理)
//   0x000 CTRL   [W]  bit0: START (1 を書くと演算開始)
//                     bit1: SQR   (1 なら B の代わりに A を使う: R = A * A mod MOD)
//   0x004 STATUS [R]  bit0: DONE  (直前の演算が完了した。START で 0 に戻る)
//   0x010-0x01C MOD [RW] 法 m
//   0x020-0x02C A   [RW] オペランド a
//   0x030-0x03C B   [RW] オペランド b
//   0x040-0x04C R   [R]  結果 a * b mod m
//   MOD, A, B, R は 112bit の値を 4 ワードで表す (+0 が最下位 32bit。+C のワードは下位 16bit だけ使う)
//
// 使い方 (ソフトウェア)
//   0. MOD に法を書く (最初に 1 回。法を変えるときだけ書き直す)
//   1. A, B にオペランドを STORE 命令で書く
//   2. CTRL に START を書く
//   3. STATUS の DONE が 1 になるまで LOAD 命令でポーリングする
//   4. R を LOAD 命令で読む
//   ※ START を書いてから DONE が 1 になるまでは、MOD, A, B, CTRL に書き込まないこと
//==============================================================================
`timescale 1ns / 1ps
`default_nettype none
`include "accel_defs.vh"

module ecdsa_accel (
    input  wire        clk,
    input  wire        rst_n,
    // 実験共通バス (ターゲット側)。どのレジスタも 1 ワード単位で読み書きする (be は使わない)
    input  wire        req,
    input  wire        we,
    input  wire [31:0] addr,
    input  wire [3:0]  be,
    input  wire [31:0] wdata,
    output reg  [31:0] rdata
);

    //--------------------------------------------------------------------------
    // アドレスデコード (4 KiB の領域内のオフセットで判定)
    //   MOD, A, B, R は 4 ワードずつ。オフセットの bit 3〜2 がワード番号 w になる
    //--------------------------------------------------------------------------
    localparam [31:0] CTRL_OFS   = `SOC_ACCEL_CTRL_OFS;
    localparam [31:0] STATUS_OFS = `SOC_ACCEL_STATUS_OFS;
    localparam [31:0] MOD_OFS    = `SOC_ACCEL_MOD_OFS;
    localparam [31:0] A_OFS      = `SOC_ACCEL_A_OFS;
    localparam [31:0] B_OFS      = `SOC_ACCEL_B_OFS;
    localparam [31:0] R_OFS      = `SOC_ACCEL_R_OFS;

    wire [11:0] ofs        = addr[11:0];
    wire [1:0]  w          = ofs[3:2];
    wire        sel_ctrl   = (ofs[11:2] == CTRL_OFS[11:2]);
    wire        sel_status = (ofs[11:2] == STATUS_OFS[11:2]);
    wire        sel_mod    = (ofs[11:4] == MOD_OFS[11:4]);
    wire        sel_a      = (ofs[11:4] == A_OFS[11:4]);
    wire        sel_b      = (ofs[11:4] == B_OFS[11:4]);
    wire        sel_r      = (ofs[11:4] == R_OFS[11:4]);

    //--------------------------------------------------------------------------
    // MOD, A, B のレジスタ (CPU から 1 ワードずつ書く)
    //   ワード 3 は下位 16bit だけ使うので、上位 16bit には 0 を書いておく
    //--------------------------------------------------------------------------
    reg  [31:0] mod_w [0:3];
    reg  [31:0] a_w   [0:3];
    reg  [31:0] b_w   [0:3];
    wire [31:0] wword = (w == 2'd3) ? {16'd0, wdata[15:0]} : wdata;
    integer     i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < 4; i = i + 1) begin
                mod_w[i] <= 32'd0;
                a_w[i]   <= 32'd0;
                b_w[i]   <= 32'd0;
            end
        end else if (req && we) begin
            if (sel_mod) mod_w[w] <= wword;
            if (sel_a)   a_w[w]   <= wword;
            if (sel_b)   b_w[w]   <= wword;
        end
    end

    // 4 ワードをつないで 112bit の値にする
    wire [111:0] mod_m = {mod_w[3][15:0], mod_w[2], mod_w[1], mod_w[0]};
    wire [111:0] op_a  = {a_w[3][15:0],   a_w[2],   a_w[1],   a_w[0]};
    wire [111:0] op_b  = {b_w[3][15:0],   b_w[2],   b_w[1],   b_w[0]};

    //--------------------------------------------------------------------------
    // START / DONE と剰余乗算器
    //   DONE は START を書いたサイクルの終わりで 0 にする。START を書いた次の命令ですぐ
    //   STATUS を読んでも、前の演算の DONE = 1 が見えないようにするため。
    //--------------------------------------------------------------------------
    wire         start_wr = req && we && sel_ctrl && wdata[0];   // CTRL に START を書いた
    reg          mm_start;              // その次のサイクルに 1 サイクルだけ 1 (剰余乗算器の start)
    reg          sqr;                   // 二乗 (B の代わりに A を使う)
    reg          done_flag;
    wire [111:0] mm_result;
    wire         mm_done;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mm_start  <= 1'b0;
            sqr       <= 1'b0;
            done_flag <= 1'b0;
        end else begin
            mm_start <= start_wr;
            if (start_wr) begin
                sqr       <= wdata[1];
                done_flag <= 1'b0;
            end else if (mm_done)
                done_flag <= 1'b1;
        end
    end

    modmul u_modmul (
        .clk    (clk),
        .rst_n  (rst_n),
        .start  (mm_start),
        .a      (op_a),
        .b      (sqr ? op_a : op_b),
        .m      (mod_m),
        .result (mm_result),
        .done   (mm_done)
    );

    // R の w 番目のワード
    wire [127:0] r_128  = {16'd0, mm_result};
    wire [31:0]  r_word = r_128[32*w +: 32];

    //--------------------------------------------------------------------------
    // バスからの読み出し (読んだ値は次のサイクルに rdata に出す)
    //--------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            rdata <= 32'd0;
        else if (req && !we) begin
            if      (sel_status) rdata <= {31'd0, done_flag};
            else if (sel_mod)    rdata <= mod_w[w];
            else if (sel_a)      rdata <= a_w[w];
            else if (sel_b)      rdata <= b_w[w];
            else if (sel_r)      rdata <= r_word;
            else                 rdata <= 32'd0;
        end
    end

endmodule

`default_nettype wire
