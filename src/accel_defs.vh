// 生成元: tools/gen_defs.py
//==============================================================================
// accel_defs.vh : ECDSA アクセラレータのレジスタの定数
//------------------------------------------------------------------------------
// ECDSA アクセラレータの中のレジスタ (SOC_ACCEL_BASE からのオフセット)。
// 回路は ecdsa_accel.v、C から使う関数は sw/include/ecdsa_accel.h。
// CTRL / STATUS のビットの位置 (下のコメント) は表に入れず、ecdsa_accel.v と ecdsa_accel.h に直接書いてある。
//==============================================================================
`ifndef ACCEL_DEFS_VH
`define ACCEL_DEFS_VH

// ---- レジスタ (MOD, A, B, R は 112bit の値を 4 ワードで表す。+0 が最下位 32bit、+0xC のワードは下位 16bit だけ使う) ----
`define SOC_ACCEL_CTRL_OFS   32'h0000_0000  // [W]  CTRL  : bit0 START (演算開始), bit1 SQR (B の代わりに A を使う)
`define SOC_ACCEL_STATUS_OFS 32'h0000_0004  // [R]  STATUS: bit0 DONE (完了。START で 0 に戻る)
`define SOC_ACCEL_MOD_OFS    32'h0000_0010  // [RW] MOD   : 法 m
`define SOC_ACCEL_A_OFS      32'h0000_0020  // [RW] A     : オペランド a
`define SOC_ACCEL_B_OFS      32'h0000_0030  // [RW] B     : オペランド b
`define SOC_ACCEL_R_OFS      32'h0000_0040  // [R]  R     : 結果 a * b mod m

`endif
