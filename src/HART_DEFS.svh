// HartTopで使用される構造体やインターフェイスなどの定義.

`include "COMMON_PARAMS.svh"
`include "CSR_PROPS.svh"

`ifndef COMMON_DEFS_IFDEF
`define COMMON_DEFS_IFDEF

package HART_DEFS;
  import COMMON_PARAMS::*;
  import CSR_PROPS::*;

  // 命令の種類
  typedef enum logic [7:0] {
    //** RV64I Base Instruction Set **//

    // NOP
    NOP = 8'h00,

    // 算術命令
    ADD  = 8'h01,
    SUB  = 8'h02,
    SLL  = 8'h03,
    SLT  = 8'h04,
    OR   = 8'h05,
    AND  = 8'h06,
    XOR  = 8'h07,
    SRL  = 8'h08,
    SRA  = 8'h09,
    SLTU = 8'h0A,
    ADDW = 8'h0B,
    SUBW = 8'h0C,
    SLLW = 8'h0D,
    SRLW = 8'h0E,
    SRAW = 8'h0F,

    // 即値算術命令
    ADDI  = 8'h10,
    SLTI  = 8'h11,
    SLTIU = 8'h12,
    XORI  = 8'h13,
    ORI   = 8'h14,
    ANDI  = 8'h15,
    SLLI  = 8'h16,
    SRLI  = 8'h17,
    SRAI  = 8'h18,
    SRAIW = 8'h19,
    ADDIW = 8'h1A,
    SLLIW = 8'h1B,
    SRLIW = 8'h1C,

    // ロード命令
    LB  = 8'h1D,
    LH  = 8'h1E,
    LW  = 8'h1F,
    LD  = 8'h20,
    LBU = 8'h21,
    LHU = 8'h22,
    LWU = 8'h23,

    // ストア命令
    SB = 8'h24,
    SH = 8'h25,
    SW = 8'h26,
    SD = 8'h27,

    // 分岐命令
    BEQ  = 8'h28,
    BNE  = 8'h29,
    BLT  = 8'h2A,
    BGE  = 8'h2B,
    BLTU = 8'h2C,
    BGEU = 8'h2D,

    // ジャンプ命令
    JAL  = 8'h2E,
    JALR = 8'h2F,

    // 即値部分算術命令
    LUI   = 8'h30,
    AUIPC = 8'h31,

    // メモリ順序命令
    FENCE     = 8'h32,
    FENCE_TSO = 8'h33,
    PAUSE     = 8'h34,

    // 環境命令
    ECALL  = 8'h35,
    EBREAK = 8'h36,

    // RV64 Zifencei Standard Extension
    FENCE_I = 8'h37,

    // RV64 Zicsr Standard Extension
    CSRRW  = 8'h38,
    CSRRS  = 8'h39,
    CSRRC  = 8'h3A,
    CSRRWI = 8'h3B,
    CSRRSI = 8'h3C,
    CSRRCI = 8'h3D,

    // RV64M Standard Extension
    MUL    = 8'h3E,
    MULH   = 8'h3F,
    MULHSU = 8'h40,
    MULHU  = 8'h41,
    DIV    = 8'h42,
    DIVU   = 8'h43,
    REM    = 8'h44,
    REMU   = 8'h45,
    MULW   = 8'h46,
    DIVW   = 8'h47,
    DIVUW  = 8'h48,
    REMW   = 8'h49,
    REMUW  = 8'h4A,

    // RV64A Standard Extension (Atomic)
    LR_W      = 8'h4B,
    SC_W      = 8'h4C,
    AMOSWAP_W = 8'h4D,
    AMOADD_W  = 8'h4E,
    AMOXOR_W  = 8'h4F,
    AMOAND_W  = 8'h50,
    AMOOR_W   = 8'h51,
    AMOMIN_W  = 8'h52,
    AMOMAX_W  = 8'h53,
    AMOMINU_W = 8'h54,
    AMOMAXU_W = 8'h55,
    LR_D      = 8'h56,
    SC_D      = 8'h57,
    AMOSWAP_D = 8'h58,
    AMOADD_D  = 8'h59,
    AMOXOR_D  = 8'h5A,
    AMOAND_D  = 8'h5B,
    AMOOR_D   = 8'h5C,
    AMOMIN_D  = 8'h5D,
    AMOMAX_D  = 8'h5E,
    AMOMINU_D = 8'h5F,
    AMOMAXU_D = 8'h60,

    // トラップ復帰命令(特権命令)
    MRET = 8'h61,
    SRET = 8'h62,

    // 割り込み管理命令(特権命令)
    WFI = 8'h63,

    // スーパバイザメモリ管理命令(特権命令)
    SFENCE_VMA = 8'h64,

    // デコーダで不正な命令を検知した時用.
    ILLEGAL_INSTR = 8'h65,

    // [2026-12-09] RV64F Standard Extension (単精度)
    FADD_S    = 8'h66,
    FSUB_S    = 8'h67,
    FMUL_S    = 8'h68,
    FDIV_S    = 8'h69,
    FSQRT_S   = 8'h6A,
    FSGNJ_S   = 8'h6B,
    FSGNJN_S  = 8'h6C,
    FSGNJX_S  = 8'h6D,
    FMIN_S    = 8'h6E,
    FMAX_S    = 8'h6F,
    FCVT_W_S  = 8'h70,
    FCVT_WU_S = 8'h71,
    FCVT_L_S  = 8'h72,
    FCVT_LU_S = 8'h73,
    FMV_X_W   = 8'h74,
    FEQ_S     = 8'h75,
    FLT_S     = 8'h76,
    FLE_S     = 8'h77,
    FCLASS_S  = 8'h78,
    FCVT_S_W  = 8'h79,
    FCVT_S_WU = 8'h7A,
    FCVT_S_L  = 8'h7B,
    FCVT_S_LU = 8'h7C,
    FMV_W_X   = 8'h7D,
    FMADD_S   = 8'h7E,
    FMSUB_S   = 8'h7F,
    FNMSUB_S  = 8'h80,
    FNMADD_S  = 8'h81,
    // [2026-12-09] RV64D Standard Extension (倍精度)
    FADD_D    = 8'h82,
    FSUB_D    = 8'h83,
    FMUL_D    = 8'h84,
    FDIV_D    = 8'h85,
    FSQRT_D   = 8'h86,
    FSGNJ_D   = 8'h87,
    FSGNJN_D  = 8'h88,
    FSGNJX_D  = 8'h89,
    FMIN_D    = 8'h8A,
    FMAX_D    = 8'h8B,
    FCVT_W_D  = 8'h8C,
    FCVT_WU_D = 8'h8D,
    FCVT_L_D  = 8'h8E,
    FCVT_LU_D = 8'h8F,
    FMV_X_D   = 8'h90,
    FEQ_D     = 8'h91,
    FLT_D     = 8'h92,
    FLE_D     = 8'h93,
    FCLASS_D  = 8'h94,
    FCVT_D_W  = 8'h95,
    FCVT_D_WU = 8'h96,
    FCVT_D_L  = 8'h97,
    FCVT_D_LU = 8'h98,
    FMV_D_X   = 8'h99,
    FMADD_D   = 8'h9A,
    FMSUB_D   = 8'h9B,
    FNMSUB_D  = 8'h9C,
    FNMADD_D  = 8'h9D,
    // 単精度と倍精度の変換.
    FCVT_S_D  = 8'h9E,
    FCVT_D_S  = 8'h9F
  } opcode_t;


  // 特権モード.
  typedef enum logic [1:0] {
    U_MODE = 2'b00,
    S_MODE = 2'b01,
    M_MODE = 2'b11
  } privilege_level_e;

  // ロード命令かストア命令か
  typedef enum logic {
    LOAD,
    STORE
  } ldst_type_e;

  typedef enum logic [1:0] {
    BYTE,
    HALF_WORD,
    WORD,
    DOUBLE_WORD
  } data_size_t;


  typedef enum logic [2:0] {
    ARITH_OPCODE,
    DIV_OPCODE,
    LD_OPCODE,
    STAMO_OPCODE,
    CSR_OPCODE,
    NONE_OPCODE,
    // [2026-12-09] 浮動小数点のissue queue(FIQ)で発行する命令(FP演算, FP->整数).
    FP_OPCODE
  } opcode_type_e;

  //-------------------------------------
  // [2026-12-07] 分岐マスク
  //-------------------------------------
  // 命令が持つ分岐マスク. ビットiが1なら,タグiの分岐より若い(=その分岐が予測ミスなら消える)命令.
  typedef logic [NUM_OF_BR_TAGS-1:0] br_mask_t;

  // Renamer => 全モジュール. 毎サイクル配られる分岐解決の通知.
  // kill_mask   : (命令のbr_mask & kill_mask) != 0 の命令をこのサイクルで消す.
  // resolve_mask: このサイクルで解放されるタグ. 各命令はbr_maskからこのビットを落とす.
  //               (正しく解決した分岐,予測ミスした分岐,それより若い分岐のタグを含む)
  typedef struct packed {
    br_mask_t kill_mask;
    br_mask_t resolve_mask;
  } br_update_t;

  // brの持つマスクが,このサイクルでkillされるか.
  function automatic logic br_killed(input br_mask_t mask, input br_update_t upd);
    return (mask & upd.kill_mask) != '0;
  endfunction

  // このサイクルで解放されたタグをマスクから落とす.
  function automatic br_mask_t br_clear(input br_mask_t mask, input br_update_t upd);
    return mask & ~upd.resolve_mask;
  endfunction

  // RASのチェックポイント. 分岐の直後のspeculativeスタックの位置と先頭の値.
  // 予測ミスで回復するときに,spec_ptrとspec_stack[sp]をこの値に戻す.
  typedef struct packed {
    logic [$clog2(RAS_ENTRIES)-1:0] sp;
    logic [$clog2(RAS_ENTRIES+1)-1:0] cnt;
    logic [VADDR_WIDTH-1:0] top;
  } ras_ckpt_t;

  // Renamer => RAS. 予測ミスからの回復.
  typedef struct packed {
    logic valid;
    ras_ckpt_t ckpt;
  } ras_restore_t;

  // [2026-12-07] 分岐予測器のパス履歴.
  // takenになった分岐/ジャンプのアドレスだけを積む. not takenの分岐は履歴を変えない.
  // フェッチ段で飛ぶと決めた時点で更新し,予測に使った値を命令と一緒にコミットまで運ぶ.
  typedef logic [PRED_GHIST_BITS-1:0] ghist_t;

  // pcの命令がtakenになったときの履歴の更新.
  function automatic ghist_t ghist_push(input ghist_t h, input logic [VADDR_WIDTH-1:0] pc);
    return {h[PRED_GHIST_BITS-3:0], pc[3:2] ^ pc[5:4] ^ pc[7:6]};
  endfunction

  // フロントエンドの向き直しに合わせた履歴の書き戻し(IFQ/Decoder/早期回復).
  typedef struct packed {
    logic valid;
    ghist_t ghist;
  } ghist_restore_t;

  //-------------------------------------
  // 流されるデータの形式
  //-------------------------------------

  // Decoder ~ Renamer で仕様するuop
  typedef struct packed {
    logic valid;
    opcode_t opcode;
    logic [VADDR_WIDTH-1:0] vaddr;
    logic [PADDR_WIDTH-1:0] paddr;  // pmpの確認用.
    logic rs1_exist;  // rs1が存在するか.リネーミングするかを判別するのに使う.
    logic rs2_exist;
    logic rd_exist;
    // [2026-12-09] 論理レジスタ番号. F/D拡張ありなら {is_fp, 番号} の6bit.
    logic [LOGREG_IDX_WIDTH-1:0] rs1;
    logic [LOGREG_IDX_WIDTH-1:0] rs2;
    logic [LOGREG_IDX_WIDTH-1:0] rd;
    logic rs3_exist;  // [2026-12-09] FMA系の3つ目のオペランドがあるか.
    logic [LOGREG_IDX_WIDTH-1:0] rs3;  // [2026-12-09] FMA系の3つ目のオペランド(常にFPレジスタ).
    logic [XLEN-1:0] imm;
    logic pred_taken;
    logic btb_hit;
    logic [VADDR_WIDTH-1:0] btb_addr;
    // デコーダがfetch段の予測(pred_taken/btb_addr)を書き換えて飛び先を確定させた場合に1.
    // 直接分岐(JAL/条件分岐)のみ.コミット時にBTBへ飛び先を学習させるのに使う.
    logic btb_update_req;
    logic is_page_fault;
    logic is_access_fault;
    logic [31:0] raw_op;
    // [2026-12-07] この命令の直後(この命令までのRAS操作を反映した)RASの状態.
    // 分岐タグを受け取る命令(条件分岐,JALR)だけが使う.
    ras_ckpt_t ras_ckpt;
    // [2026-12-07] この命令の予測に使った分岐予測器の履歴.
    ghist_t ghist;
  } decoded_op_t;

  // Renamer ~ レジスタファイル で仕様するuop
  typedef struct packed {
    logic valid;
    opcode_t opcode;
    logic [VADDR_WIDTH-1:0] op_addr;
    // rs1,rs2が
    logic rs1_exist;
    logic rs2_exist;
    logic rd_exist;
    // 現在のrs1,rs2の値が物理レジスタで有効か.
    // OoO実行だと順序が崩れるので,rs1,rs2が有効になったあとに実行しないと駄目.
    // DistoributorがReservationStationにいれるときにBusyTableを確認して,その中に入っている
    // つまり他の命令のrdとして使用中なら0(invalid)にする.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs1;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs2;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;
    logic rs3_exist;  // [2026-12-09] FMA系の3つ目のオペランドがあるか.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs3;  // [2026-12-09] FMA系の3つ目のオペランドの物理レジスタ.
    logic [XLEN-1:0] imm;
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
    // [2026-12-07] 分岐マスク.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
    logic is_br;  // 分岐タグを持つ命令(条件分岐,JALR)なら1.
    logic [BR_TAG_WIDTH-1:0] br_tag;  // is_brのときの自分のタグ.
  } vuop_front_t;

  // [2026-12-09] 物理レジスタのタグが浮動小数点(FPRF)のものか(MSBが1).
  function automatic logic is_fp_tag(input logic [$clog2(NUM_OF_PHYREGS)-1:0] tag);
    return HAS_FPU && (32'(tag) >= NUM_OF_INT_PHYREGS);
  endfunction

  // レジスタファイル以降のuop
  // vuop_front_tにレジスタの内容(XLEN bit)が入ってる.
  typedef struct packed {
    logic valid;
    opcode_t opcode;
    logic [VADDR_WIDTH-1:0] op_addr;
    // rs1,rs2が
    logic rs1_exist;
    logic rs2_exist;
    logic rd_exist;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs1;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs2;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;
    logic [XLEN-1:0] rs1_val;  // レジスタから取り出したrs1の値.
    logic [XLEN-1:0] rs2_val;
    logic [XLEN-1:0] imm;
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
    logic actual_taken;  // 実際に飛ぶときに1
    logic [VADDR_WIDTH-1:0] actual_taken_addr;  // 実際に飛ぶときの飛び先.
    // [2026-12-07] 分岐マスク.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
    logic is_br;  // 分岐タグを持つ命令(条件分岐,JALR)なら1.
    logic [BR_TAG_WIDTH-1:0] br_tag;  // is_brのときの自分のタグ.
  } vuop_back_t;

  typedef struct packed {
    logic valid;
    opcode_t opcode;
    logic [VADDR_WIDTH-1:0] op_addr;
    logic rd_exist;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;
    logic [XLEN-1:0] rd_val;
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
    logic actual_taken;  // 実際に飛ぶときに1
    logic [VADDR_WIDTH-1:0] actual_taken_addr;  // 実際に飛ぶときの飛び先.
    // lrが読み込んだデータのあるpadrが必要.(これらにはdw_alignedのものを用いる)
    // あと,misalignedもalに入れる時に判別する.(これが必要なので,dwalignedで無いpaddrが必要.)
    // あと,pmpの判断も行う.
    // あと,pagefault時のアドレス格納にも使う.
    logic [PADDR_WIDTH-1:0] ldst_target_paddr;
    // [2026-12-15] ld/stの仮想アドレス. ld/st例外のtval(stval/mtval)に使う.
    //   (以前はtvalにldst_target_paddrを使っていたが,ページフォルト時はpaddrが無いので下位12bitしか入らなかった)
    logic [VADDR_WIDTH-1:0] ldst_target_vaddr;
    // ldst用.
    logic is_page_fault;
    logic is_access_fault;
    // [2026-12-07] 分岐マスク.
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
    logic is_br;  // 分岐タグを持つ命令(条件分岐,JALR)なら1.
    logic [BR_TAG_WIDTH-1:0] br_tag;  // is_brのときの自分のタグ.
    // [2026-12-09] 浮動小数点演算の例外フラグ(NV,DZ,OF,UF,NX). コミット時にfflagsへORする. FP以外は0.
    logic [4:0] fflags;
  } vuop_result_t;

  // [2026-12-09] FPRF => FPU の命令(レジスタの値と,解決済みの丸めモードを持つ).
  typedef struct packed {
    logic valid;
    opcode_t opcode;
    logic [VADDR_WIDTH-1:0] op_addr;
    logic rd_exist;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;  // 書き込み先(FPの命令はFPのタグ, FP->整数の命令は整数のタグ).
    logic [2:0] rm;  // 丸めモード(DYNはfrmに置き換え済み).
    logic [XLEN-1:0] rs1_val;
    logic [XLEN-1:0] rs2_val;
    logic [XLEN-1:0] rs3_val;  // FMA系の3つ目のオペランド.
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
    br_mask_t br_mask;  // この命令より古い未解決分岐のタグ.
  } fp_uop_t;


  // btb,predictor => ifq
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] first_instr_addr;
    int unsigned first_instr_id;
    logic [NUM_OF_FETCH-1:0] pred_taken;
    logic [NUM_OF_FETCH-1:0] btb_hit;
    logic [NUM_OF_FETCH-1:0][VADDR_WIDTH-1:0] btb_addr;
  } pred_btb_result_t;

  // ifq => Decoder の引数.
  typedef struct packed {
    logic                   valid;
    logic [VADDR_WIDTH-1:0] vaddr;
    logic [PADDR_WIDTH-1:0] paddr;
    logic [31:0]            data;
    logic                   pred_taken;       // 予測子でtakenなら1
    logic                   btb_hit;          // btbでヒットしたら1
    logic                   is_page_fault;
    logic                   is_access_fault;
    logic [VADDR_WIDTH-1:0] btb_addr;
    ghist_t                 ghist;            // [2026-12-07] この命令の予測に使った履歴.
  } ifq_decoder_t;

  // --------------------------------------------
  // フィードバック
  // --------------------------------------------

  // typedef struct packed {
  //   logic valid;
  //   logic [VADDR_WIDTH-1:0] vaddr;
  //   int unsigned first_instr_id;
  // } pc_t;

  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] vaddr;
    req_id_t fetch_id;  // フェッチごとの通し番号(REQ_ID_WIDTHでwrap). icacheへのreqのidに使う.
  } program_counter_t;

  // flushするときに,どこからfetchし直すかをstage1に伝えたり,
  // st1=> st2でpcの受け渡しをするときに使ったりする.
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] addr;
  } addr_with_valid_t;

  // [2026-12-07] マイクロBTB(uBTB).
  // uBTBで飛んだフェッチグループの情報. pcと同じタイミングでIFQまで運び,正しい予測と比べる.
  typedef struct packed {
    logic taken;  // uBTBで飛んだか.
    logic [$clog2(NUM_OF_FETCH)-1:0] slot;  // 飛んだ命令のスロット.
    logic [VADDR_WIDTH-1:0] target;  // 飛び先.
  } ubtb_pred_t;
  // IFQからuBTBへの学習. フェッチグループごとに,正しい予測(予測器+BTB)の結果を送る.
  typedef struct packed {
    logic valid;
    logic taken;  // このグループで飛ぶ命令があったか.
    logic [VADDR_WIDTH-1:0] group_vaddr;  // フェッチグループの先頭(4*NUM_OF_FETCHバイト境界).
    logic [$clog2(NUM_OF_FETCH)-1:0] slot;
    logic [VADDR_WIDTH-1:0] target;
  } ubtb_update_t;

  // Renamer => BTB
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] op_addr;
    logic [VADDR_WIDTH-1:0] dest_addr;  // 飛ぶ先のアドレス
  } misprediction_feedback_to_btb_t;

  // Renamer => BTB
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] op_addr;
    logic taken;  //飛んだか.
    ghist_t ghist;  // [2026-12-07] この命令の予測に使った履歴. 学習で同じエントリを引くのに使う.
  } is_taken_feedback_to_pred_t;

  // Renamer => RAS
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] op_addr;
    logic is_call;
    logic is_ret;
  } feedback_to_ras_t;

  // Decoder => RAS
  // デコード段での投機的なRAS操作.popとpushが同時の場合はpopしてからpushする.
  typedef struct packed {
    logic push;  // 1ならpushする(call).
    logic pop;  // 1ならpopする(return).
    logic [VADDR_WIDTH-1:0] push_addr;  // pushする戻り先アドレス(callのPC+4).
  } ras_spec_op_t;

  // RAS => Decoder
  typedef struct packed {
    logic valid;  // スタックが空でなければ1.
    logic [VADDR_WIDTH-1:0] addr;  // スタック先頭の戻り先アドレス. returnの予測先に使う.
  } ras_top_t;


  // 有効になったrdを返すフィードバック.
  // 各種のキューとBusyTableに利用可能になったレジスタを伝えるのに使用する.
  typedef struct packed {
    logic                              valid;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;
  } feedback_rd_t;


  // // active listの新しいエントリをLSUに通知する
  // typedef struct packed {
  //   logic valid;
  //   logic [VADDR_WIDTH-1:0] op_addr;
  //   logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
  //   opcode_t opcode;
  //   // fence用
  //   logic si;
  //   logic so;
  //   logic sr;
  //   logic sw;
  // } new_ldst_to_al_t;

  // // active listのコミットをLSUに通知する.
  // typedef struct packed {
  //   logic valid;
  //   logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
  // } committed_ldst_from_al_t;


  typedef struct packed {
    logic valid;
    logic [AL_IDX_WIDTH-1:0] al_idx;
  } executable_csr_t;

  // Renamerから,LSUで発見されたint issue queueの投機失敗を通知し,ld_wait_tableを更新する.
  typedef struct packed {
    logic valid;
    logic [VADDR_WIDTH-1:0] vaddr;
  } update_lwt_t;

  typedef struct packed {
    logic valid;
    logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
  } committed_ldst_from_al_t;


  // ---------------------------
  // DCacheへの入力
  // ---------------------------
  // Stage7 => Dcache でdcacheにデータをリクエストする形式.
  // typedef struct packed {
  //   logic valid;
  //   opcode_t opcode;
  //   logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
  //   logic [PADDR_WIDTH-1:0] target_paddr;  // ロード対象,ストア対象のアドレス
  //   logic [XLEN-1:0] data_w;
  //   logic [15:0] asid;  // dcacheに入れた直後にasidが更新される可能性があるので,ここで渡しておくべき.
  // } dcache_in_t;

  // // dcacheから戻ってくるデータの形式.
  // typedef struct packed {
  //   logic valid;
  //   logic [$clog2(ACTIVELIST_SIZE)-1:0] al_idx;
  //   logic [XLEN-1:0] rdata;
  // } dcache_out_t;


  // ICacheへの入力.


  // PMA
  typedef enum logic [1:0] {
    PMA_MMIO,
    PMA_MEMORY,
    PMA_NONE
  } pma_type_e;

  // mmioで使用するdeviceの名前
  // [2026-12-19] DN_EXTDEVを足して9個になったので4bitにした.
  typedef enum logic [3:0] {
    DN_BOOTLOADER,
    DN_CLINT,
    DN_PLIC,
    DN_UART,
    DN_ACCEL,  // ECDSAアクセラレータ (ecdsa_accel)
    DN_EXTDEV, // [2026-12-19] CoreSystemの外につなぐMMIOデバイス (FPGA: UartHidDevice). 32bit単位.
    DN_FB,     // [2026-12-15] ASIC: フレームバッファ. D$を通さずに外部リンクへ出す.
    DN_DRAM,
    DN_NONE
  } device_name_e;

  // ----------------------------------------------------------------------
  // tlbの入出力
  // ----------------------------------------------------------------------
  // キャッシュ/TLBへのリクエストに付けるsatp.
  // リクエスト発行時点のsatpで変換するためにリクエストごとに持たせるが,
  // CSRのsatp(64bit)をそのまま持つと幅が大きいので必要な部分だけに縮める.
  typedef struct packed {
    logic [3:0] MODE;  // アドレス変換のモード(Bare/Sv39など).
    logic [15:0] ASID;  // アドレス空間ID. TLBのタグ比較に使う.
    logic [PADDR_WIDTH-PAGE_OFFSET_WIDTH-1:0] PPN;  // ルートページテーブルの物理ページ番号(PADDR_WIDTHに収まる分だけ).
  } req_satp_t;

  // CSRのsatpからリクエスト用のsatpを作る.
  // PPNのうちPADDR_WIDTHに収まらない上位bitは捨てる(DRAM外を指すルートページテーブルは使えない).
  function automatic req_satp_t to_req_satp(input csr_reg_u satp);
    return '{
        MODE: satp.as_satp.MODE,
        ASID: satp.as_satp.ASID,
        PPN: satp.as_satp.PPN[PADDR_WIDTH-PAGE_OFFSET_WIDTH-1:0]
    };
  endfunction

  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;  // リクエスト元の識別(0/1).
    req_gen_t generation;  // flush前のリクエストを識別するための世代.
    req_satp_t satp;  // 変換に使うsatp.
    logic [VADDR_WIDTH-1:0] vaddr;
  } tlb_req_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;  // リクエスト元の識別(0/1).
    req_gen_t generation;  // flush前のリクエストを識別するための世代.
    logic [PADDR_WIDTH-1:0] paddr;
    logic [VADDR_WIDTH-1:0] vaddr;
    // logic [15:0] asid;
    req_satp_t satp;  // 変換に使ったsatp.
    pma_type_e pma_type;
    logic is_page_fault;
    // pteのAccessedビットとDirtyビット.
    logic pte_a;
    logic pte_d;
  } tlb_res_t;


  // csrへの書き込み
  typedef struct packed {
    logic en;
    csr_reg_u data;
  } csr_w_t;

  typedef struct packed {
    logic en;
    privilege_level_e val;
  } priv_w_t;


  // メインメモリとのやり取り
  // 64bit単位
  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;

    // MIGとのやり取りの単位である128bitごとにalignされた物理アドレス.
    logic [PADDR_WIDTH-1:0] paddr_mig_aligned;

    logic is_write;
    logic [63:0] data;
  } mm_req64_t;

  // resで戻ってくるのはreadのreqを出した場合のみ.
  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;

    logic [PADDR_WIDTH-1:0] paddr_mig_aligned;

    logic [63:0] data;
  } mm_res64_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;

    // MIGとのやり取りの単位である128bitごとにalignされた物理アドレス.
    logic [PADDR_WIDTH-1:0] paddr_mig_aligned;

    logic is_write;
    logic [127:0] data;
  } mm_req128_t;

  // resで戻ってくるのはreadのreqを出した場合のみ.
  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic id_sub;

    logic [PADDR_WIDTH-1:0] paddr_mig_aligned;

    logic [127:0] data;
  } mm_res128_t;

  // ------------------------------------------
  // mmioデバイスとの接続
  // ------------------------------------------
  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic [PADDR_WIDTH-1:0] paddr;
    logic is_write;
    logic [XLEN-1:0] data;
  } device_req_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic [XLEN-1:0] data;
  } device_res_t;

  // [2026-12-15] ASIC: D$を通さずに外部リンク(ExtLink)へ出すアクセス. フレームバッファ(DN_FB)用.
  typedef struct packed {
    logic valid;
    req_id_t id;  // ldの識別番号. 応答はdevice_res_tで返る.
    logic [PADDR_WIDTH-1:0] paddr;
    logic is_write;
    logic [63:0] data;  // 8B境界にそろえたデータ (stのみ)
    logic [7:0] wstrb;  // 書き込むbyte (stのみ)
  } ext_mmio_req_t;

  // -------------------------------------------
  // bootloaderとの接続
  // -------------------------------------------
  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic [PADDR_WIDTH-1:0] paddr;
  } bootloader_req_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // リクエストの識別番号.
    logic [32*NUM_OF_FETCH-1:0] data;
  } bootloader_res_t;


  // レジスタのabi名
  typedef enum logic [4:0] {
    zero,
    ra,
    sp,
    gp,
    tp,
    t0,
    t1,
    t2,
    s0,
    s1,
    a0,
    a1,
    a2,
    a3,
    a4,
    a5,
    a6,
    a7,
    s2,
    s3,
    s4,
    s5,
    s6,
    s7,
    s8,
    s9,
    s10,
    s11,
    t3,
    t4,
    t5,
    t6
  } abi_name_e;


  // ---------------------------------------------------------------
  // axi用のポート
  // ---------------------------------------------------------------
  typedef struct packed {
    // Write address channel: AW
    logic        awuser;
    logic [5:0]  awid;
    logic [48:0] awaddr;
    logic [7:0]  awlen;
    logic [2:0]  awsize;
    logic [1:0]  awburst;
    logic        awlock;
    logic [3:0]  awcache;
    logic [2:0]  awprot;
    logic [3:0]  awqos;
    logic        awvalid;

    // Write data channel: W
    logic [63:0] wdata;
    logic [7:0]  wstrb;
    logic        wlast;
    logic        wvalid;

    // Write response channel: B
    logic bready;

    // Read address channel: AR
    logic        aruser;
    logic [5:0]  arid;
    logic [48:0] araddr;
    logic [7:0]  arlen;
    logic [2:0]  arsize;
    logic [1:0]  arburst;
    logic        arlock;
    logic [3:0]  arcache;
    logic [2:0]  arprot;
    logic [3:0]  arqos;
    logic        arvalid;

    // Read data channel: R
    logic rready;

  } axi_req64_t;

  typedef struct packed {
    // Write address channel: AW
    logic awready;

    // Write data channel: W
    logic wready;

    // Write response channel: B
    logic [5:0] bid;
    logic [1:0] bresp;
    logic       bvalid;

    // Read address channel: AR
    logic arready;

    // Read data channel: R
    logic [5:0]  rid;
    logic [63:0] rdata;
    logic [1:0]  rresp;
    logic        rlast;
    logic        rvalid;
  } axi_res64_t;

  typedef struct packed {
    // Write address channel: AW
    logic        awuser;
    logic [5:0]  awid;
    logic [48:0] awaddr;
    logic [7:0]  awlen;
    logic [2:0]  awsize;
    logic [1:0]  awburst;
    logic        awlock;
    logic [3:0]  awcache;
    logic [2:0]  awprot;
    logic [3:0]  awqos;
    logic        awvalid;

    // Write data channel: W
    logic [127:0] wdata;
    logic [15:0]  wstrb;
    logic         wlast;
    logic         wvalid;

    // Write response channel: B
    logic bready;

    // Read address channel: AR
    logic        aruser;
    logic [5:0]  arid;
    logic [48:0] araddr;
    logic [7:0]  arlen;
    logic [2:0]  arsize;
    logic [1:0]  arburst;
    logic        arlock;
    logic [3:0]  arcache;
    logic [2:0]  arprot;
    logic [3:0]  arqos;
    logic        arvalid;

    // Read data channel: R
    logic rready;

  } axi_req128_t;


  typedef struct packed {
    // Write address channel: AW
    logic awready;

    // Write data channel: W
    logic wready;

    // Write response channel: B
    logic [5:0] bid;
    logic [1:0] bresp;
    logic       bvalid;

    // Read address channel: AR
    logic arready;

    // Read data channel: R
    logic [5:0]   rid;
    logic [127:0] rdata;
    logic [1:0]   rresp;
    logic         rlast;
    logic         rvalid;

  } axi_res128_t;


endpackage


`endif
