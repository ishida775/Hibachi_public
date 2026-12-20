`timescale 1ns / 1ps
// ストア命令は仮発行のときにシグナルをrenamerに送るので,実行おわっても特に何も返さなくていい
// TODO:割り込み処理

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"
`include "CSR_PROPS.svh"
`include "Renamer_PROPS.svh"

module Renamer
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
  import CSR_PROPS::*;
  import Renamer_PROPS::*;
(


    input logic clock,
    input logic reset,

    input decoded_op_t op_in_cur[NUM_OF_FETCH],
    output vuop_front_t op_out[NUM_OF_FETCH],

    // 実行が終わった命令.アクティブリストのエントリをdoneに更新するためのフィードバック.
    input vuop_result_t feedback_op[NUM_OF_RESULT_FEEDBACKS],

    // [2026-12-07] 分岐マスク方式.
    // ALUの実行結果(result_opと同じサイクル). 分岐の解決に使う.
    input vuop_result_t br_result_in[NUM_OF_ARI_EXE],
    // 分岐の解決/予測ミスの全モジュールへの通知.
    output br_update_t br_update,
    // 予測ミスした分岐の正しい飛び先(フロントエンドのみをflushする).
    output addr_with_valid_t br_redirect,
    // RASの投機スタックポインタの復元.
    output ras_restore_t ras_restore,
    // 分岐予測器の履歴の復元(br_redirectと同じサイクルに有効).
    output ghist_t br_ghist_restore,

    // renamer => btb
    // ジャンプやbranchする場合,その結果はbtbに書き込まれる.
    // ただ,別にbtbが予想した通りのアドレスに飛んだときは更新する必要も無いので,mispredictionの時だけ更新すればいいので配列である必要は無い.
    output misprediction_feedback_to_btb_t misprediction_feedback_to_btb,

    // 分岐やジャンプ命令が毎回あたっていたかをフィードバックする.
    output is_taken_feedback_to_pred_t is_taken_feedback_to_pred[NUM_OF_GRADUATE],
    // コミットしたJAL/JALRをRASに通知する(retiredスタックの更新用).
    output feedback_to_ras_t feedback_to_ras[NUM_OF_GRADUATE],

    // mispredictionや例外で他のユニットの内容を流す時.
    output addr_with_valid_t flush_from_renamer,

    // lsuとの接続.
    Renamer_LSU_if.renamer lsu_port,

    // csruとの接続
    csru_renamer_if.renamer csru_port,

    // dcacheが満タンなら,stのコミットを抑制
    input logic dcache_noroom,

    // tlbの全エントリ無効化(sfence.vma用)
    output logic flush_tlb,

    //  特権モードの読み書き
    input privilege_level_e priv_rval,
    output priv_w_t priv_w,

    // csrレジスタとの接続
    csr_renamer_if.renamer csr_port,

    // int issue queueでlwtの制御用. 
    output logic [AL_IDX_WIDTH-1:0] al_rp_out,

    output logic stall_out,

    input logic stall_in,

    input logic mmio_full,
    output logic active_list_busy,
    // [2026-12-20] デバッグ用 (FPGAでPSから見る). [31:0] 最後にコミットした命令のPC(下位32bit),
    //   [33:32] そのときの特権レベル, [39:34] 最後のトラップの原因, [40] それが割り込みか,
    //   [51:41] トラップの回数(下位11bit), [63:52] 0,
    //   [95:64] 最初のトラップを起こした命令のPC(下位32bit), [159:96] そのときのtval
    output logic [223:0] dbg_status,  // [191:160] AL先頭PC, [223:192] AL状態

    // cacheとやり取りするときに,alをidxとして使ってることが多いので,
    // flushした後に,flush前にcacheにだしたreqに対する返答を受け取っても廃棄できるようにするため.
    output req_gen_t generation,

    // fence_iでcacheの内容をinvalidateする.
    output logic invalidate_l1cache,
    input  logic invalidate_l1cache_done



);

  // このモジュールをflushする.
  // [2026-12-09] コミット判定で決めた全体flush(flush_from_renamer_next)を1段レジスタに入れ,
  // 次のサイクルにrenamer内部と他のモジュールを同時にflushする.
  // (コミット判定 -> flush -> フロントエンド全体 の組合せパスを切るため)
  // flushするサイクルはコミット・コミット待ち命令の実行許可・早期分岐回復を止める.
  logic flush_al;
  logic flush_fl;
  addr_with_valid_t flush_from_renamer_next;
  logic flush_tlb_next;

  always_ff @(posedge clock) begin
    if (reset) begin
      flush_from_renamer <= '{default: 0};
      flush_tlb <= 0;
    end else begin
      flush_from_renamer <= flush_from_renamer_next;
      flush_tlb <= flush_tlb_next;
    end
  end
  assign flush_al = flush_from_renamer.valid;
  assign flush_fl = flush_from_renamer.valid;

  // vaddrをXLEN幅に展開する.
  function automatic logic [XLEN-1:0] vaddr_to_xlen(input logic [VADDR_WIDTH-1:0] addr);
    vaddr_to_xlen = {{(XLEN - VADDR_WIDTH) {addr[VADDR_WIDTH-1]}}, addr};
  endfunction


  // ---------------------------------------
  // stall用.
  // ---------------------------------------
  decoded_op_t op_in[NUM_OF_FETCH];

  // [2026-12-07] このサイクルに予測ミスした分岐の後続をkillするか.
  logic br_kill_now;

  decoded_op_t op_in_pending[NUM_OF_FETCH];
  logic is_pending;
  decoded_op_t op_in_pending_next[NUM_OF_FETCH];
  logic is_pending_next;

  always_comb begin
    is_pending_next = is_pending;
    op_in_pending_next = op_in_pending;


    if (stall_in && !is_pending) begin
      // 新たにstallした場合.
      op_in_pending_next = op_in_cur;
      is_pending_next = 1;
      op_in = '{default: 0};
    end else if (stall_in) begin
      // 継続でstallした場合.
      op_in = '{default: 0};
    end else if (is_pending) begin
      // stall終了時.
      op_in = op_in_pending;
      is_pending_next = 0;
    end else begin
      // 通常時.
      op_in = op_in_cur;
    end

    // [2026-12-07] killするサイクルに来ている命令は全て予測ミスした分岐より後のものなので捨てる.
    if (br_kill_now) begin
      op_in = '{default: 0};
      op_in_pending_next = '{default: 0};
      is_pending_next = 0;
    end
  end


  always_ff @(posedge clock) begin
    if (reset) begin
      op_in_pending <= '{default: 0};
      is_pending <= 0;
    end else if (flush_al) begin
      op_in_pending <= '{default: 0};
      is_pending <= 0;
    end else begin
      op_in_pending <= op_in_pending_next;
      is_pending <= is_pending_next;
    end
  end





  // ------------------------------------------------------------------------------------------------------
  // パラメータ
  // ------------------------------------------------------------------------------------------------------
  localparam int unsigned NUM_OF_AL_BANK = NUM_OF_FETCH;
  localparam int unsigned AL_BANK_IDX_WIDTH = $clog2(NUM_OF_AL_BANK);
  localparam int unsigned AL_BANK_SIZE = ACTIVELIST_SIZE / NUM_OF_AL_BANK;
  localparam int unsigned AL_INBANK_IDX_WIDTH = $clog2(AL_BANK_SIZE);

  localparam int unsigned AL_BANK_IDX_LSB = 0;
  localparam int unsigned AL_BANK_IDX_MSB = AL_BANK_IDX_WIDTH - 1;
  localparam int unsigned AL_INBANK_IDX_LSB = AL_BANK_IDX_MSB + 1;
  localparam int unsigned AL_INBANK_IDX_MSB = AL_INBANK_IDX_LSB + AL_INBANK_IDX_WIDTH - 1;



  // 出力
  vuop_front_t op_out_next[NUM_OF_FETCH];


  // --------------------------------------------------------------------------------------------------------------
  // RAT
  // --------------------------------------------------------------------------------------------------------------
  // RAT[論理レジスタ番号] = 物理レジスタ番号
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rat[NUM_OF_LOGREGS];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rat_next[NUM_OF_LOGREGS];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rat_init[NUM_OF_LOGREGS];
  // RRAT(Retirement RAT)
  // 卒業したところまでのRAT.投機実行のミス時にRRATをRATにコピーする
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rrat[NUM_OF_LOGREGS];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rrat_next[NUM_OF_LOGREGS];


  // -------------------------------------------------------------------------------------------------------
  // Active List 
  // -------------------------------------------------------------------------------------------------------
  // op_inから得られて,active listに保存しておく部分

  // 読み書きがsequentialなNUM_OF_FETCH個のポートで行けるので
  logic al_meta_r_en[NUM_OF_AL_BANK];
  logic [AL_INBANK_IDX_WIDTH-1:0] al_meta_r_idx[NUM_OF_AL_BANK];
  logic [$bits(al_meta_t)-1:0] al_meta_r_data_bit[NUM_OF_AL_BANK];

  logic al_meta_w_en[NUM_OF_AL_BANK];
  logic [AL_INBANK_IDX_WIDTH-1:0] al_meta_w_idx[NUM_OF_AL_BANK];
  logic [$bits(al_meta_t)-1:0] al_meta_w_data_bit[NUM_OF_AL_BANK];

  al_meta_t al_meta_r_data_strc[NUM_OF_AL_BANK];
  al_meta_t al_meta_w_data_strc[NUM_OF_AL_BANK];

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_AL_BANK; i++) begin
      al_meta_r_data_strc[i] = al_meta_r_data_bit[i];
      al_meta_w_data_bit[i]  = al_meta_w_data_strc[i];
    end
  end

  generate
    for (genvar al_bank_idx = 0; al_bank_idx < NUM_OF_AL_BANK; al_bank_idx++) begin : gen_al_meta
      ram_1r1w_bram #(
          .RAM_WIDTH($bits(al_meta_t)),
          .RAM_DEPTH(AL_BANK_SIZE)
      ) al_meta (
          .clock(clock),
          .r_en(al_meta_r_en[al_bank_idx]),
          .r_ram_idx(al_meta_r_idx[al_bank_idx]),
          .r_data(al_meta_r_data_bit[al_bank_idx]),
          .w_en(al_meta_w_en[al_bank_idx]),
          .w_ram_idx(al_meta_w_idx[al_bank_idx]),
          .w_data(al_meta_w_data_bit[al_bank_idx])
      );
    end
  endgenerate



  // // こっちは書き込みのポートがfeedbackの数だけ必要.
  // // readはsequentialにNUM_OF_GRADUATE個

  // 読み出し(グラデュエート時に先頭の命令の結果を読む).
  // 読み出し有効.
  logic al_result_r_en[NUM_OF_GRADUATE];
  // 読み出すアクティブリストのインデックス.
  logic [AL_IDX_WIDTH-1:0] al_result_r_idx[NUM_OF_GRADUATE];

  // 書き込み(feedbackごと).下の分割した配列への書き込みは,ここから作る.
  // 書き込み有効.
  logic al_result_w_en[NUM_OF_RESULT_FEEDBACKS];
  // 書き込むアクティブリストのインデックス.
  logic [AL_IDX_WIDTH-1:0] al_result_w_idx[NUM_OF_RESULT_FEEDBACKS];

  // 読み出した結果(全フィールドを組み立てたもの).
  al_result_t al_result_r_data_strc[NUM_OF_GRADUATE];
  // 書き込む結果(全フィールド).
  al_result_t al_result_w_data_strc[NUM_OF_RESULT_FEEDBACKS];

  // ---------------------------------------------------------------------------------
  // al_resultの格納
  // ---------------------------------------------------------------------------------
  // al_result_tの各フィールドは書き込む実行ユニットが決まっているので,書き込みポートを減らすために分けて持つ.
  //   - 分岐の結果(al_br_result):    ALUのfeedback(NUM_OF_ARI_EXE本)だけが書く.
  //   - ld/stの結果(al_ldst_result): LD,STのfeedback(NUM_OF_LD_EXE+NUM_OF_ST_EXE本)だけが書く.
  //   - 最後に書いたグループ(al_result_src): 全てのfeedbackが書く(2bitだけ).
  //   - rd_val(al_rd_val): デバッグ(コミットログ)用なので,DEBUG_ENのときだけ持つ.
  // 読み出し時は,最後に書いたグループ以外のフィールドを0にする.
  // 各実行ユニットは担当外のフィールドを0で返す(ALU: ld/st関係が0, LSU: 分岐関係が0, DIV/CSR: 両方0)ので,
  // 全フィールドを1つのRAMに書いていた従来と同じ値が読める.

  // 最後に書いたグループ.
  typedef enum logic [1:0] {
    AL_RESULT_SRC_OTHER = 2'd0,  // DIV,CSR,先頭の特殊命令(ECALL等)のdone化. 分岐もld/stも0.
    AL_RESULT_SRC_BR    = 2'd1,  // ALU. 分岐の結果だけが有効.
    AL_RESULT_SRC_LDST  = 2'd2   // LD,ST. ld/stの結果だけが有効.
  } al_result_src_e;

  // 分岐の結果.
  typedef struct packed {
    logic actual_taken;
    logic [VADDR_WIDTH-1:0] actual_taken_addr;
    logic target_address_misalignment;
  } al_br_result_t;

  // ld/stの結果.
  typedef struct packed {
    logic [VADDR_WIDTH-1:0] ldst_target_vaddr;  // ld/st例外のtvalに使う.
    logic [PADDR_WIDTH-1:0] ldst_target_paddr;
    logic is_page_fault_ldst;
    logic is_access_fault_ldst;
    logic target_address_misalignment;
  } al_ldst_result_t;

  // ALUのfeedbackの本数(feedbackのポート0から).
  localparam int unsigned NUM_OF_AL_BR_W_PORT = NUM_OF_ARI_EXE;
  // LD,STのfeedbackの本数.
  localparam int unsigned NUM_OF_AL_LDST_W_PORT = NUM_OF_LD_EXE + NUM_OF_ST_EXE;
  // LD,STのfeedbackの先頭のポート番号(Top.svでのresult_opの並び: ALU, DIV, LD, ST, CSR).
  localparam int unsigned AL_LDST_W_PORT_BASE = FB_LD_BASE;

  // feedbackのポートごとの,書き込むグループ.
  function automatic al_result_src_e al_result_src_of_port(input int unsigned port_idx);
    if (port_idx < NUM_OF_AL_BR_W_PORT) begin
      return AL_RESULT_SRC_BR;
    end else if (port_idx >= AL_LDST_W_PORT_BASE &&
                 port_idx < AL_LDST_W_PORT_BASE + NUM_OF_AL_LDST_W_PORT) begin
      return AL_RESULT_SRC_LDST;
    end else begin
      return AL_RESULT_SRC_OTHER;
    end
  endfunction

  // 最後に書いたグループの配列の書き込み有効/インデックス/データ.
  logic al_result_src_w_en[NUM_OF_RESULT_FEEDBACKS];
  logic [AL_IDX_WIDTH-1:0] al_result_src_w_idx[NUM_OF_RESULT_FEEDBACKS];
  logic [$bits(al_result_src_e)-1:0] al_result_src_w_data[NUM_OF_RESULT_FEEDBACKS];
  // 最後に書いたグループの配列の読み出しデータ.
  logic [$bits(al_result_src_e)-1:0] al_result_src_r_data[NUM_OF_GRADUATE];

  // 分岐の結果の配列の書き込み有効/インデックス/データ.
  logic al_br_w_en[NUM_OF_AL_BR_W_PORT];
  logic [AL_IDX_WIDTH-1:0] al_br_w_idx[NUM_OF_AL_BR_W_PORT];
  logic [$bits(al_br_result_t)-1:0] al_br_w_data[NUM_OF_AL_BR_W_PORT];
  // 分岐の結果の配列の読み出しデータ.
  logic [$bits(al_br_result_t)-1:0] al_br_r_data[NUM_OF_GRADUATE];

  // ld/stの結果の配列の書き込み有効/インデックス/データ.
  logic al_ldst_w_en[NUM_OF_AL_LDST_W_PORT];
  logic [AL_IDX_WIDTH-1:0] al_ldst_w_idx[NUM_OF_AL_LDST_W_PORT];
  logic [$bits(al_ldst_result_t)-1:0] al_ldst_w_data[NUM_OF_AL_LDST_W_PORT];
  // ld/stの結果の配列の読み出しデータ.
  logic [$bits(al_ldst_result_t)-1:0] al_ldst_r_data[NUM_OF_GRADUATE];

  // feedbackごとの書き込みを,各配列の書き込みに振り分ける.
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      al_result_src_w_en[i] = al_result_w_en[i];
      al_result_src_w_idx[i] = al_result_w_idx[i];
      al_result_src_w_data[i] = al_result_src_of_port(i);
    end
    for (int unsigned i = 0; i < NUM_OF_AL_BR_W_PORT; i++) begin
      al_br_w_en[i] = al_result_w_en[i];
      al_br_w_idx[i] = al_result_w_idx[i];
      al_br_w_data[i] = al_br_result_t'{
          actual_taken: al_result_w_data_strc[i].actual_taken,
          actual_taken_addr: al_result_w_data_strc[i].actual_taken_addr,
          target_address_misalignment: al_result_w_data_strc[i].target_address_misalignment
      };
    end
    for (int unsigned i = 0; i < NUM_OF_AL_LDST_W_PORT; i++) begin
      al_ldst_w_en[i] = al_result_w_en[AL_LDST_W_PORT_BASE+i];
      al_ldst_w_idx[i] = al_result_w_idx[AL_LDST_W_PORT_BASE+i];
      al_ldst_w_data[i] = al_ldst_result_t'{
          ldst_target_vaddr: al_result_w_data_strc[AL_LDST_W_PORT_BASE+i].ldst_target_vaddr,
          ldst_target_paddr: al_result_w_data_strc[AL_LDST_W_PORT_BASE+i].ldst_target_paddr,
          is_page_fault_ldst: al_result_w_data_strc[AL_LDST_W_PORT_BASE+i].is_page_fault_ldst,
          is_access_fault_ldst: al_result_w_data_strc[AL_LDST_W_PORT_BASE+i].is_access_fault_ldst,
          target_address_misalignment:
          al_result_w_data_strc[AL_LDST_W_PORT_BASE+i].target_address_misalignment
      };
    end
  end

  LVTRAM #(
      .RAM_WIDTH($bits(al_result_src_e)),
      .RAM_DEPTH(ACTIVELIST_SIZE),
      .NUM_OF_READ_PORT(NUM_OF_GRADUATE),
      .NUM_OF_WRITE_PORT(NUM_OF_RESULT_FEEDBACKS),
      // 2bitしかないので,FPGAではlutramにする.
      .IS_BRAM(0),
      // ASIC向けではリセットしない(結果はfeedbackで書かれてから読まれるので,初期値0に依存しない).
      .ASIC_FF_RF_RESET(0)
  ) al_result_src (
      .clock(clock),
      .reset(reset),
      .r_en(al_result_r_en),
      .r_ram_idx(al_result_r_idx),
      .r_data(al_result_src_r_data),
      .w_en(al_result_src_w_en),
      .w_ram_idx(al_result_src_w_idx),
      .w_data(al_result_src_w_data)
  );

  LVTRAM #(
      .RAM_WIDTH($bits(al_br_result_t)),
      .RAM_DEPTH(ACTIVELIST_SIZE),
      .NUM_OF_READ_PORT(NUM_OF_GRADUATE),
      .NUM_OF_WRITE_PORT(NUM_OF_AL_BR_W_PORT),
      // ASIC向けではリセットしない(結果はfeedbackで書かれてから読まれるので,初期値0に依存しない).
      .ASIC_FF_RF_RESET(0)
  ) al_br_result (
      .clock(clock),
      .reset(reset),
      .r_en(al_result_r_en),
      .r_ram_idx(al_result_r_idx),
      .r_data(al_br_r_data),
      .w_en(al_br_w_en),
      .w_ram_idx(al_br_w_idx),
      .w_data(al_br_w_data)
  );

  LVTRAM #(
      .RAM_WIDTH($bits(al_ldst_result_t)),
      .RAM_DEPTH(ACTIVELIST_SIZE),
      .NUM_OF_READ_PORT(NUM_OF_GRADUATE),
      .NUM_OF_WRITE_PORT(NUM_OF_AL_LDST_W_PORT),
      // ASIC向けではリセットしない(結果はfeedbackで書かれてから読まれるので,初期値0に依存しない).
      .ASIC_FF_RF_RESET(0)
  ) al_ldst_result (
      .clock(clock),
      .reset(reset),
      .r_en(al_result_r_en),
      .r_ram_idx(al_result_r_idx),
      .r_data(al_ldst_r_data),
      .w_en(al_ldst_w_en),
      .w_ram_idx(al_ldst_w_idx),
      .w_data(al_ldst_w_data)
  );

  // rd_valの読み出しデータ(DEBUG_ENなしでは0).
  logic [XLEN-1:0] al_rd_val_r_data[NUM_OF_GRADUATE];
  // [2026-12-08] VERILATOR_COMPILEではなくDEBUG_ENのときだけ持つ.
`ifdef DEBUG_EN
  // rd_valの書き込みデータ.
  logic [XLEN-1:0] al_rd_val_w_data[NUM_OF_RESULT_FEEDBACKS];
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      al_rd_val_w_data[i] = al_result_w_data_strc[i].rd_val;
    end
  end

  LVTRAM #(
      .RAM_WIDTH(XLEN),
      .RAM_DEPTH(ACTIVELIST_SIZE),
      .NUM_OF_READ_PORT(NUM_OF_GRADUATE),
      .NUM_OF_WRITE_PORT(NUM_OF_RESULT_FEEDBACKS),
      .ASIC_FF_RF_RESET(0)
  ) al_rd_val (
      .clock(clock),
      .reset(reset),
      .r_en(al_result_r_en),
      .r_ram_idx(al_result_r_idx),
      .r_data(al_rd_val_r_data),
      .w_en(al_result_w_en),
      .w_ram_idx(al_result_w_idx),
      .w_data(al_rd_val_w_data)
  );
`else
  assign al_rd_val_r_data = '{default: '0};
`endif

  // 読み出したデータを組み立てる.最後に書いたグループ以外のフィールドは0にする.
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      // 最後に書いたグループ.
      automatic al_result_src_e src = al_result_src_e'(al_result_src_r_data[i]);
      // 分岐の結果(ALUが最後に書いた場合だけ有効).
      automatic al_br_result_t br = (src == AL_RESULT_SRC_BR) ? al_br_result_t'(al_br_r_data[i]) : '0;
      // ld/stの結果(LD,STが最後に書いた場合だけ有効).
      automatic al_ldst_result_t ldst = (src == AL_RESULT_SRC_LDST) ? al_ldst_result_t'(al_ldst_r_data[i]) : '0;

      al_result_r_data_strc[i] = '{
          actual_taken: br.actual_taken,
          actual_taken_addr: br.actual_taken_addr,
          ldst_target_vaddr: ldst.ldst_target_vaddr,
          ldst_target_paddr: ldst.ldst_target_paddr,
          is_page_fault_ldst: ldst.is_page_fault_ldst,
          is_access_fault_ldst: ldst.is_access_fault_ldst,
          target_address_misalignment: br.target_address_misalignment | ldst.target_address_misalignment,
          rd_val: al_rd_val_r_data[i]
      };
    end
  end


  // done, amo_ld_done, fencei_sig_made, raw_hazardに関しては,al_metaの更新タイミング(opが入ってきたとき)や
  // al_resultの更新タイミング(feedbackが入ってきたとき)と異なるため,レジスタで保存する. 
  logic al_done[NUM_OF_AL_BANK][AL_BANK_SIZE];
  typedef struct packed {
    logic valid;
    logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx;
    logic [AL_INBANK_IDX_WIDTH-1:0] al_inbank_idx;
  } al_done_update_t;
  // op_inでdoneにするもの
  // al_done_update_t al_done_new_from_op_in[NUM_OF_FETCH];
  // feedback_opからdoneにするもの
  al_done_update_t al_done_new_from_op_feedback[NUM_OF_RESULT_FEEDBACKS];
  // alの先頭がfence_iであるならdoneにアップデートする
  al_done_update_t al_done_new_from_fence_i;

  // 削除
  al_done_update_t al_done_del[NUM_OF_GRADUATE];


  // 
  logic al_amo_ld_done[NUM_OF_AL_BANK][AL_BANK_SIZE];
  typedef struct packed {
    logic valid;
    logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx;
    logic [AL_INBANK_IDX_WIDTH-1:0] al_inbank_idx;
  } al_amo_ld_done_update_t;
  al_amo_ld_done_update_t al_amo_ld_done_new[NUM_OF_RESULT_FEEDBACKS];
  al_amo_ld_done_update_t al_amo_ld_done_del[NUM_OF_GRADUATE];


  // fence_i命令である場合に,cacheをinvalidateするsigを出したかどうか.
  logic al_fencei_sig_made[NUM_OF_AL_BANK][AL_BANK_SIZE];
  typedef struct packed {
    logic valid;
    logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx;
    logic [AL_INBANK_IDX_WIDTH-1:0] al_inbank_idx;
  } al_fencei_sig_made_update_t;
  al_fencei_sig_made_update_t al_fencei_sig_made_new;
  al_fencei_sig_made_update_t al_fencei_sig_made_del[NUM_OF_GRADUATE];

  logic al_raw_hazard[NUM_OF_AL_BANK][AL_BANK_SIZE];
  typedef struct packed {
    logic valid;
    logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx;
    logic [AL_INBANK_IDX_WIDTH-1:0] al_inbank_idx;
  } al_raw_hazard_update_t;
  al_raw_hazard_update_t al_raw_hazard_new;
  al_raw_hazard_update_t al_raw_hazard_del[NUM_OF_GRADUATE];



  // doneかどうかを非同期的に読み出す必要があるので、headsで予め戦闘のものを読み出しておく.
  al_meta_t al_meta_heads[NUM_OF_GRADUATE];
  al_result_t al_result_heads[NUM_OF_GRADUATE];


  logic [VADDR_WIDTH-1:0] al_head_vaddr_debug;
  logic [31:0] al_head_raw_op_debug;
  // (*mark_debug="true"*) committed_ldst_from_al_t committed_instr_debug[NUM_OF_GRADUATE];
  // (*mark_debug="true"*) executable_csr_t executable_csr_debug;
  always_ff @(posedge clock) begin
    if (reset) begin
      al_head_vaddr_debug  <= 0;
      al_head_raw_op_debug <= '0;
      // committed_instr_debug <= '{default: 0};
      // executable_csr_debug  <= 0;
    end else begin
      al_head_vaddr_debug  <= al_meta_heads[0].op_vaddr;
      al_head_raw_op_debug <= al_meta_heads[0].raw_op;
      // committed_instr_debug <= csru_port.committed_instr;
      // executable_csr_debug  <= csru_port.executable_csr;
    end
  end



  // rp,wp
  logic [AL_IDX_WIDTH-1:0] al_rp;
  logic [AL_IDX_WIDTH-1:0] al_wp;
  logic [AL_IDX_WIDTH:0] noei_al;
  logic [AL_IDX_WIDTH-1:0] al_rp_next;
  logic [AL_IDX_WIDTH-1:0] al_wp_next;
  logic [AL_IDX_WIDTH:0] noei_al_next;

  int unsigned num_of_used_al;
  int unsigned num_of_new_al;


  assign lsu_port.al_rp = al_rp;
  assign lsu_port.al_wp = al_wp;

  assign al_rp_out = al_rp;


  // ----------------------------------------------
  // lrsc_lock
  // ----------------------------------------------
  typedef struct packed {
    logic valid;
    logic [PADDR_WIDTH-1:0] paddr;
    logic is_lr_w;
  } lrsc_lock_t;
  // コミットされた部分までのlrscのロック.
  lrsc_lock_t lrsc_lock;
  lrsc_lock_t lrsc_lock_next;

  // -----------------------------------------
  // FreeList
  // -----------------------------------------
  // Renamerに渡す使用可能な物理レジスタ.
  logic [$clog2(NUM_OF_PHYREGS)-1:0] available_prd[NUM_OF_FETCH];

  // available_prdの内,使用したものがrenamerから伝達される.
  logic prd_used[NUM_OF_FETCH];
  // [2026-12-09] 各スロットのrdが浮動小数点のレジスタか(FreeListがFPのタグを提示する).
  logic prd_want_fp[NUM_OF_FETCH];

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      prd_want_fp[i] = HAS_FPU && op_in[i].rd[LOGREG_IDX_WIDTH-1];
    end
  end

  // コミットした命令の論理レジスタに対応するprevious physical registerとphysical register.
  logic committed_rd_valid[NUM_OF_GRADUATE];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] committed_phyreg[NUM_OF_GRADUATE];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] committed_prev_phyreg[NUM_OF_GRADUATE];

  // [2026-12-07] 分岐予測ミス時に空きに戻す物理レジスタ.
  logic [NUM_OF_PHYREGS-1:0] br_kill_prds;


  // invalidate
  logic invalidate_l1cache_next;

  FreeList freelist (
      .clock(clock),
      .reset(reset),
      .available_prd(available_prd),
      .prd_want_fp(prd_want_fp),
      .prd_used(prd_used),
      .committed_rd_valid(committed_rd_valid),
      .committed_phyreg(committed_phyreg),
      .committed_prev_phyreg(committed_prev_phyreg),
      .flush_in(flush_fl),
      .restore_valid(br_kill_now),
      .restore_prds(br_kill_prds)
  );



  // ----------------------------------------------------------------------------
  // debug log
  // ----------------------------------------------------------------------------
`ifdef VERILATOR_COMPILE
  int fp_commitlog;
  int fp_mainlog;
  int fp_addrlog;
  initial begin
`ifdef COMMITLOG_EN
    fp_commitlog = $fopen("./log/commitlog.txt", "w");
    fp_addrlog   = $fopen("./log/addrlog.txt", "w");
`endif
`ifdef MAINLOG_EN
    fp_mainlog = $fopen("./log/mainlog.txt", "w");
`endif
  end
  typedef struct packed {
    logic valid;
    logic [38:0] addr;
    opcode_t opcode;
    logic rs1_exist;
    logic rs2_exist;
    logic rd_exist;
    abi_name_e rs1_abi;
    abi_name_e rs2_abi;
    abi_name_e rd_abi;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] physical_rs1;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] physical_rs2;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] physical_rd;
    logic [XLEN-1:0] rd_val;
  } commitlog_t;
  commitlog_t commitlog[NUM_OF_GRADUATE];
  function automatic void dump_decoded_op(input decoded_op_t x);
    $display(
        "{valid:%0d, opcode:%0d, vaddr:0x%0h, paddr:0x%0h, rs1_exist:%0d, rs2_exist:%0d, rd_exist:%0d, rs1:x%0d, rs2:x%0d, rd:x%0d, imm:0x%0h, pred_taken:%0d, btb_hit:%0d, btb_addr:0x%0h, is_page_fault:%0d, is_access_fault:%0d, raw_op:0x%08h}",
        x.valid, x.opcode, x.vaddr, x.paddr, x.rs1_exist, x.rs2_exist, x.rd_exist, x.rs1, x.rs2,
        x.rd, x.imm, x.pred_taken, x.btb_hit, x.btb_addr, x.is_page_fault, x.is_access_fault,
        x.raw_op);
  endfunction
`endif


  // ----------------------------------------------------------------------------------------------------------------------
  // al_meta_heads,al_result_heads を作成
  // ----------------------------------------------------------------------------------------------------------------------
  logic al_heads_valid[NUM_OF_GRADUATE];
  logic al_heads_valid_next[NUM_OF_GRADUATE];
  logic [AL_BANK_IDX_WIDTH-1:0] al_heads_al_bank_idx[NUM_OF_GRADUATE];
  logic [AL_BANK_IDX_WIDTH-1:0] al_heads_al_bank_idx_next[NUM_OF_GRADUATE];
  logic [AL_INBANK_IDX_WIDTH-1:0] al_heads_al_inbank_idx[NUM_OF_GRADUATE];
  logic [AL_INBANK_IDX_WIDTH-1:0] al_heads_al_inbank_idx_next[NUM_OF_GRADUATE];

  always_comb begin
    // 初期化
    al_meta_r_en = '{default: 0};
    al_meta_r_idx = '{default: 0};

    al_result_r_en = '{default: 0};
    al_result_r_idx = '{default: 0};

    al_heads_valid_next = '{default: 0};
    al_heads_al_bank_idx_next = '{default: 0};
    al_heads_al_inbank_idx_next = '{default: 0};


    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      automatic logic [AL_IDX_WIDTH-1:0] al_idx = al_rp_next + AL_IDX_WIDTH'(i);
      automatic logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx = al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB];
      automatic
      logic [AL_INBANK_IDX_WIDTH-1:0]
      al_inbank_idx = al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB];
      if (i < noei_al_next) begin
        // al_meta_headsに置くデータの読み込み.
        al_meta_r_en[al_bank_idx] = 1;
        al_meta_r_idx[al_bank_idx] = al_inbank_idx;

        al_result_r_en[i] = 1;
        al_result_r_idx[i] = al_idx;

        al_heads_valid_next[i] = 1;
        al_heads_al_bank_idx_next[i] = al_bank_idx;
        al_heads_al_inbank_idx_next[i] = al_inbank_idx;
      end
    end
  end

  always_comb begin
    al_meta_heads   = '{default: 0};
    al_result_heads = '{default: 0};
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      if (al_heads_valid[i]) begin
        al_meta_heads[i] = al_meta_r_data_strc[al_heads_al_bank_idx[i]];
        // opcodeがMRET,SRET等のop_inで入ってきたときに最初からdoneにするような命令の場合,
        // al_resultは存在しないので'{default:0}にしておく.
        if(al_meta_heads[i].opcode inside {ILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMA})begin
          al_result_heads[i] = '{default: 0};
        end else begin
          al_result_heads[i] = al_result_r_data_strc[i];
        end
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      al_heads_valid <= '{default: 0};
      al_heads_al_bank_idx <= '{default: 0};
      al_heads_al_inbank_idx <= '{default: 0};
    end else begin
      al_heads_valid <= al_heads_valid_next;
      al_heads_al_bank_idx <= al_heads_al_bank_idx_next;
      al_heads_al_inbank_idx <= al_heads_al_inbank_idx_next;
    end
  end


  // ----------------------------------------------------------------------------------------------------------------------
  // [2026-12-07] 分岐マスク(branch tag)
  // ----------------------------------------------------------------------------------------------------------------------
  // 条件分岐とJALRはrename時にタグを1つ確保する.後続命令はbr_maskに未解決分岐のタグを持つ.
  // ALUで分岐が解決したら(サイクルX),その結果をレジスタに保持し,次のサイクル(K)にbr_updateを全モジュールへ出す.
  //   kill_mask    : 予測ミスした分岐のタグ. このビットを持つ命令は全モジュールで破棄される.
  //   resolve_mask : 解放されるタグ. 全モジュールでbr_maskからこのビットを落とす.
  // タグはKの終わりに解放され,K+1から再割当てできる.
  // Kでは,RAT/フリーリスト/アクティブリスト/RASを分岐直後の状態に戻し,フロントエンドを正しい飛び先から再開させる.

  // 分岐命令(タグを確保する命令)か.
  function automatic logic needs_br_tag(input opcode_t opcode);
    return is_branch_opcode(opcode) || opcode == JALR;
  endfunction

  // タグが使用中か.
  br_mask_t br_active;
  br_mask_t br_active_next;
  // 各タグの分岐より古い未解決分岐のマスク(どちらが古いかの判定に使う).
  br_mask_t br_tag_mask[NUM_OF_BR_TAGS];
  // 分岐のal_idx,pc,予測.
  logic [AL_IDX_WIDTH-1:0] br_al_idx[NUM_OF_BR_TAGS];
  logic [VADDR_WIDTH-1:0] br_pc[NUM_OF_BR_TAGS];
  logic br_pred_taken[NUM_OF_BR_TAGS];
  logic [VADDR_WIDTH-1:0] br_pred_addr[NUM_OF_BR_TAGS];
  // 分岐をrenameした直後(分岐自身のrdを含む)のRAT.
  logic [$clog2(NUM_OF_PHYREGS)-1:0] br_rat_ckpt[NUM_OF_BR_TAGS][NUM_OF_LOGREGS];
  // 分岐をdecodeした直後のRASの状態.
  ras_ckpt_t br_ras_ckpt[NUM_OF_BR_TAGS];
  // 分岐の予測に使った分岐予測器の履歴.
  ghist_t br_ghist[NUM_OF_BR_TAGS];
  // その分岐より後の命令が確保した物理レジスタ.
  logic [NUM_OF_PHYREGS-1:0] br_alloc_since[NUM_OF_BR_TAGS];
  logic [NUM_OF_PHYREGS-1:0] br_alloc_since_next[NUM_OF_BR_TAGS];

  // rename時のタグ確保(スロットごと).
  logic br_alloc_valid[NUM_OF_FETCH];
  logic [BR_TAG_WIDTH-1:0] br_alloc_tag[NUM_OF_FETCH];
  br_mask_t br_op_mask[NUM_OF_FETCH];
  logic [AL_IDX_WIDTH-1:0] br_slot_al_idx[NUM_OF_FETCH];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] rat_after_slot[NUM_OF_FETCH][NUM_OF_LOGREGS];

  // サイクルXで決めた解決結果(Kで使う).
  logic br_kill_r;
  logic [BR_TAG_WIDTH-1:0] br_kill_tag_r;
  logic [VADDR_WIDTH-1:0] br_kill_addr_r;
  ghist_t br_kill_ghist_r;
  ghist_t br_kill_ghist_x;
  br_mask_t br_ok_mask_r;
  logic br_kill_x;
  logic [BR_TAG_WIDTH-1:0] br_kill_tag_x;
  logic [VADDR_WIDTH-1:0] br_kill_addr_x;
  br_mask_t br_ok_mask_x;

  // アクティブリストのエントリが,先行して回復済みの予測ミス分岐か.
  logic al_br_recovered[NUM_OF_AL_BANK][AL_BANK_SIZE];

  // Kでの通知.
  always_comb begin
    automatic br_mask_t kill_onehot = '0;
    automatic br_mask_t younger = '0;
    if (br_kill_r) begin
      kill_onehot[br_kill_tag_r] = 1;
      for (int unsigned u = 0; u < NUM_OF_BR_TAGS; u++) begin
        if (br_active[u] && br_tag_mask[u][br_kill_tag_r]) begin
          younger[u] = 1;
        end
      end
    end
    br_update.kill_mask = kill_onehot;
    br_update.resolve_mask = br_ok_mask_r | kill_onehot | younger;

    // 全体flushが優先.
    br_kill_now = br_kill_r && !flush_al;
    br_redirect = '{valid: br_kill_now, addr: br_kill_addr_r};
    ras_restore = '{valid: br_kill_now, ckpt: br_ras_ckpt[br_kill_tag_r]};
    br_ghist_restore = br_kill_ghist_r;
    br_kill_prds = br_alloc_since[br_kill_tag_r];
  end

  // サイクルX: ALUの結果から分岐を解決する.
  always_comb begin
    br_kill_x = 0;
    br_kill_tag_x = 0;
    br_kill_addr_x = 0;
    br_kill_ghist_x = '0;
    br_ok_mask_x = '0;
    for (int unsigned j = 0; j < NUM_OF_ARI_EXE; j++) begin
      automatic vuop_result_t r = br_result_in[j];
      automatic logic [BR_TAG_WIDTH-1:0] t = r.br_tag;
      // 予測ミスか.
      automatic logic mis = br_pred_taken[t] != r.actual_taken ||
          (r.actual_taken && br_pred_addr[t] != r.actual_taken_addr);
      // 飛び先がmisalignedな場合は例外になるので,従来通りコミット時のflushに任せる.
      automatic logic aligned = !r.actual_taken || r.actual_taken_addr[1:0] == 2'b00;
      if (r.valid && r.is_br && br_active[t] && !br_update.resolve_mask[t] &&
          br_al_idx[t] == r.al_idx && !br_killed(r.br_mask, br_update)) begin
        if (mis && aligned) begin
          // 同サイクルに複数ある場合は古い方を採用する(新しい方は古い方のkillで消える).
          if (!br_kill_x || br_tag_mask[br_kill_tag_x][t]) begin
            br_kill_x = 1;
            br_kill_tag_x = t;
            br_kill_addr_x = r.actual_taken ? r.actual_taken_addr : br_pc[t] + VADDR_WIDTH'(4);
            // 予測時の履歴に,実際の結果を反映する.
            br_kill_ghist_x = r.actual_taken ? ghist_push(br_ghist[t], br_pc[t]) : br_ghist[t];
          end
        end else begin
          br_ok_mask_x[t] = 1;
        end
      end
    end
  end

  // ----------------------------------------------------------------------------------------------------------------------
  // op_in => new_al_ents, op_out_next
  // ----------------------------------------------------------------------------------------------------------------------
  always_comb begin

    // 新たに入ってきた命令の数
    num_of_new_al = 0;
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      lsu_port.new_instr[i] = '{default: 0, opcode: NOP};
      prd_used[i] = 0;
    end

    // new_al_ents = '{default: 0};
    // al_done_new_from_op_in = '{default: 0};

    // al_metaへの書き込み
    al_meta_w_en = '{default: 0};
    al_meta_w_idx = '{default: 0};
    al_meta_w_data_strc = '{default: 0};

    op_out_next = '{default: 0};
    rat_next = rat;

    // [2026-12-07] 分岐タグ.
    br_alloc_valid = '{default: 0};
    br_alloc_tag = '{default: 0};
    br_op_mask = '{default: 0};
    br_slot_al_idx = '{default: 0};
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) rat_after_slot[i] = rat;
    br_active_next = br_active & ~br_update.resolve_mask;

    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      automatic logic [AL_IDX_WIDTH-1:0] al_idx = 0;
      automatic logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx = 0;
      automatic logic [AL_INBANK_IDX_WIDTH-1:0] al_inbank_idx = 0;
      automatic logic [5:0] cause = 0;
      automatic logic [XLEN-1:0] tval = 0;
      automatic pmp_result_t pmp_result = '{default: 0};

      if (op_in[i].valid) begin
        al_idx = al_wp + AL_IDX_WIDTH'(num_of_new_al);
        al_bank_idx = al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB];
        al_inbank_idx = al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB];

        // [2026-12-07] この命令より古い未解決分岐のマスク(同サイクルの前のスロットで確保したものを含む).
        br_op_mask[i] = br_active_next;
        br_slot_al_idx[i] = al_idx;
        if (needs_br_tag(op_in[i].opcode)) begin
          // 空きタグの最小番号を確保. このサイクルに解放されるタグは次のサイクルから使う.
          // stall_outで空きタグがNUM_OF_FETCH個以上あることを保証している.
          for (int t = NUM_OF_BR_TAGS - 1; t >= 0; t--) begin
            if (!br_active[t] && !br_active_next[t]) begin
              br_alloc_tag[i] = BR_TAG_WIDTH'(t);
              br_alloc_valid[i] = 1;
            end
          end
          if (!br_alloc_valid[i]) begin
`ifdef VERILATOR_COMPILE
            $display("[ERROR][Renamer.sv] no free branch tag");
`endif
          end
          br_active_next[br_alloc_tag[i]] = 1;
        end

        // op_in => lsu_port.new_instr
        if (op_in[i].opcode == FENCE) begin
          // TODO: immからsi,so,...の指定
          lsu_port.new_instr[i] = '{
              valid: 1,
              op_addr: op_in[i].vaddr,
              al_idx: al_idx,
              opcode: op_in[i].opcode,
              si: 1,
              so: 1,
              sr: 1,
              sw: 1,
              br_mask: br_op_mask[i]
          };
        end else begin
          lsu_port.new_instr[i] = '{
              valid: 1,
              op_addr: op_in[i].vaddr,
              al_idx: al_idx,
              opcode: op_in[i].opcode,
              br_mask: br_op_mask[i],
              default: 0
          };
        end


        // op_in => al_meta
        // al_nextにop_inを追加する.
        // SRET,MRETは特に処理が無いのでdone==1でいい
        // fenceも前に発行されたst/ldが卒業済なら自動的に役目を終えてるのでdone=1
        al_meta_w_en[al_bank_idx] = 1;
        al_meta_w_idx[al_bank_idx] = al_inbank_idx;
        al_meta_w_data_strc[al_bank_idx] = '{
            op_vaddr: op_in[i].vaddr,
            opcode: op_in[i].opcode,
            has_rd: op_in[i].rd_exist,
            logical_rd: op_in[i].rd,
            physical_rd: op_in[i].rd != 0 ? available_prd[i] : 0,
            previous_physical_rd: rat_next[op_in[i].rd],
            pred_taken: op_in[i].pred_taken,
            pred_taken_addr: op_in[i].btb_addr,
            btb_update_req: op_in[i].btb_update_req,
            ghist: op_in[i].ghist,
            is_page_fault_instr: op_in[i].is_page_fault,
            // いずれの命令にしろ,PMPで指定されている範囲外から取ってきた場合はaccess_faultを出す.
            // TODO: ココらへんのチェックはコミット直前のほうが良い？
            is_access_fault_instr:
            op_in[i].is_access_fault
            ||
            pmp_access_fault
            (
              op_in[i].paddr,
              priv_rval,
              1,
              0,
              0,
              csr_port.pmpcfg_rdata,
              csr_port.pmpaddr_rdata,
              csr_port.mcounteren_rdata
            ),
            raw_op: op_in[i].raw_op,

            logical_rs1: op_in[i].rs1
`ifdef DEBUG_EN
            ,
            has_rs1: op_in[i].rs1_exist,
            has_rs2: op_in[i].rs2_exist,
            logical_rs2: op_in[i].rs2,
            physical_rs1: rat_next[op_in[i].rs1],
            physical_rs2: rat_next[op_in[i].rs2]
`endif
        };


        // op_out_nextの作成. 
        // if (op_in[i].opcode inside {ILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMA}) begin
        //   // ILLEGAL_INSTR, ECALL, EBREAK では,もとからdoneにはしておき,exceptionを出す. 
        //   // MRET, SRET, WFI, FENCE, FENCE_VMA では もとよりdoneにはしておくが,exceptionは出さない.
        //   // exceptionの判定はコミット時に行う.
        //   al_done_new_from_op_in[num_of_new_al] = '{
        //       valid: 1,
        //       al_bank_idx: al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
        //       al_inbank_idx: al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
        //   };
        //   // 出力
        //   op_out_next[i] = '{valid: 0, opcode: NOP, default: 0};
        // end else 
        if (op_in[i].opcode == FENCE_I || op_in[i].opcode inside {ILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMA}) begin
          // ILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMA はopの出力をしない.
          // doneはfeedback_resultの更新のときに立てる.
          // FENCE_Iもopの出力もしない.
          // alの先頭になったらcacheをinvalidateする.
          // al_done_new_from_op_in[num_of_new_al] = '{default: 0};
          // 出力
          op_out_next[i] = '{valid: 0, opcode: NOP, default: 0};
        end else begin
          // その他通常の命令.
          // al_done_new_from_op_in[num_of_new_al] = '{default: 0};
          // 出力.
          op_out_next[i] = '{
              valid: 1,
              opcode: op_in[i].opcode,
              op_addr: op_in[i].vaddr,
              rs1_exist: op_in[i].rs1_exist,
              rs2_exist: op_in[i].rs2_exist,
              rd_exist: op_in[i].rd_exist,
              rs1: rat_next[op_in[i].rs1],
              rs2: rat_next[op_in[i].rs2],
              rd: op_in[i].rd_exist && op_in[i].rd != 0 ? available_prd[i] : 0,
              rs3_exist: op_in[i].rs3_exist,
              rs3: rat_next[op_in[i].rs3],
              imm: op_in[i].imm,
              al_idx: al_idx,
              br_mask: br_op_mask[i],
              is_br: br_alloc_valid[i],
              br_tag: br_alloc_tag[i]
          };
        end



        // ratの更新をここでしておくと後続の命令のrsを変換できる.
        if (op_in[i].rd_exist && op_in[i].rd != 0) begin
          rat_next[op_in[i].rd] = available_prd[i];
          prd_used[i] = 1;
        end else begin
          prd_used[i] = 0;
        end
        // [2026-12-07] 分岐のチェックポイント用(分岐自身のrdのrename後).
        rat_after_slot[i] = rat_next;


        num_of_new_al++;

      end
    end
  end


  // --------------------------------------------------------------------------------------------------------
  // 処理が終了した命令のフィードバックによるアクティブリスト更新処理.
  // ---------------------------------------------------------------------------------------------------------
  always_comb begin
    automatic logic has_set_done_to_special_instr = 0;


    // al_done, al_amo_ld_doneの更新
    al_done_new_from_op_feedback = '{default: 0};
    al_amo_ld_done_new = '{default: 0};

    al_result_w_en = '{default: 0};
    al_result_w_idx = '{default: 0};
    al_result_w_data_strc = '{default: 0};



    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      automatic logic [AL_IDX_WIDTH-1:0] al_idx = feedback_op[i].al_idx;
      automatic logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx = al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB];
      automatic
      logic [AL_INBANK_IDX_WIDTH-1:0]
      al_inbank_idx = al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB];

      automatic logic target_address_misalignment = 0;

      if (feedback_op[i].valid) begin

        // amo命令のロードが帰ってきた場合,phyregのrdの更新などは行うが,doneにはしない.
        // なぜなら,amo命令のストア部分が仮実行したときにdoneにするべきだから.
        if (is_amo_opcode(feedback_op[i].opcode)) begin

          //　amo命令でld命令がすでにdoneしていたならamo命令自体をdoneにできる.
          // al_done_new_from_op_feedback[i] = '{
          //     valid: 1,
          //     al_bank_idx: al_bank_idx,
          //     al_inbank_idx: al_inbank_idx
          // };
          // amo命令で,ls命令がfeedbackされた場合,ld_doneをたてる
          // (このあとにamoのst命令部が実行される)


          if (al_amo_ld_done[al_bank_idx][al_inbank_idx]) begin
            // amo命令のldがすでに実行済の場合,amoのst部がdoneにする
            al_done_new_from_op_feedback[i] = '{
                valid: 1,
                al_bank_idx: al_bank_idx,
                al_inbank_idx: al_inbank_idx
            };
          end else begin
            // amoのld命令.
            al_amo_ld_done_new[i] = '{
                valid: 1,
                al_bank_idx: al_bank_idx,
                al_inbank_idx: al_inbank_idx
            };

            al_result_w_en[i] = 1;
            al_result_w_idx[i] = al_idx;
            al_result_w_data_strc[i] = '{
                actual_taken: feedback_op[i].actual_taken,
                actual_taken_addr: feedback_op[i].actual_taken_addr,
                ldst_target_vaddr: feedback_op[i].ldst_target_vaddr,
                ldst_target_paddr: feedback_op[i].ldst_target_paddr,
                is_page_fault_ldst: feedback_op[i].is_page_fault,
                is_access_fault_ldst: feedback_op[i].is_access_fault,
                target_address_misalignment: target_address_misalignment,  // TODO
                rd_val: feedback_op[i].rd_val
            };


          end



        end else begin

          // jmp,branchの飛び先のmisalignment
          if ((is_jmp_opcode(
                  feedback_op[i].opcode
              ) || is_branch_opcode(
                  feedback_op[i].opcode
              )) && feedback_op[i].actual_taken &&
                  feedback_op[i].actual_taken_addr[1:0] != 2'b00) begin
            target_address_misalignment = 1;
          end else if (is_ld_opcode(
                  feedback_op[i].opcode
              ) || is_st_opcode(
                  feedback_op[i].opcode
              ) || is_amo_opcode(
                  feedback_op[i].opcode
              )) begin
            case (get_data_size_from_opcode(
                feedback_op[i].opcode
            ))
              1: begin
                // misalignmentは存在しない.
              end
              2: begin
                if (feedback_op[i].ldst_target_paddr[0] != 0) begin
                  target_address_misalignment = 1;
                end
              end
              4: begin
                if (feedback_op[i].ldst_target_paddr[1:0] != 0) begin
                  target_address_misalignment = 1;
                end
              end
              8: begin
                if (feedback_op[i].ldst_target_paddr[2:0] != 0) begin
                  target_address_misalignment = 1;
                end
              end
              default: begin
`ifdef VERILATOR_COMPILE
                $display("[LOG][%s,%-d]", `__FILE__, `__LINE__);
`endif
              end
            endcase
          end


          // al_resultに書き込みを行う.
          // ただし,amo命令のst命令は書き込みを行わずにdoneだけ更新する.
          // if (!is_amo_opcode(feedback_op[i].opcode)) begin
          al_result_w_en[i] = 1;
          al_result_w_idx[i] = al_idx;
          al_result_w_data_strc[i] = '{
              actual_taken: feedback_op[i].actual_taken,
              actual_taken_addr: feedback_op[i].actual_taken_addr,
              ldst_target_vaddr: feedback_op[i].ldst_target_vaddr,
              ldst_target_paddr: feedback_op[i].ldst_target_paddr,
              is_page_fault_ldst: feedback_op[i].is_page_fault,
              is_access_fault_ldst: feedback_op[i].is_access_fault,
              target_address_misalignment: target_address_misalignment,
              rd_val: feedback_op[i].rd_val
          };
          // if (feedback_op[i].is_access_fault) begin
          //   dump_vuop_result(feedback_op[i]);
          // end

          // doneを立てる.
          al_done_new_from_op_feedback[i] = '{
              valid: 1,
              al_bank_idx: al_bank_idx,
              al_inbank_idx: al_inbank_idx
          };

        end

      end else begin
        // feedbackがなかった場合,代わりに先頭に存在するILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMAをdoneにする
        // doneにするのとal_resultの更新は必ずセットで行わなければならない.
        // もともとILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMAはop_inが入ってきた時点でdoneにしていたが,それだと
        // al_resultが前のやつのまま残ってしまうので,ここでal_resultの更新とセットでdoneも更新することにする.
        // 更新するのは先頭の一つのみ.これらの命令はどうせcommit時にflushするので.
        if(!has_set_done_to_special_instr && noei_al > 0 &&
            al_meta_heads[0].opcode inside {ILLEGAL_INSTR, ECALL, EBREAK, MRET, SRET, WFI, FENCE, SFENCE_VMA})begin
          al_bank_idx = al_heads_al_bank_idx[0];
          al_inbank_idx = al_heads_al_inbank_idx[0];

          al_result_w_en[i] = 1;
          al_result_w_idx[i] = {al_inbank_idx, al_bank_idx};
          al_result_w_data_strc[i] = '{
              actual_taken: 0,
              actual_taken_addr: 0,
              ldst_target_vaddr: 0,
              ldst_target_paddr: 0,
              is_page_fault_ldst: 0,
              is_access_fault_ldst: 0,
              target_address_misalignment: 0,
              rd_val: 0
          };

          al_done_new_from_op_feedback[i] = '{
              valid: 1,
              al_bank_idx: al_bank_idx,
              al_inbank_idx: al_inbank_idx
          };

          has_set_done_to_special_instr = 1;

        end
      end
    end
  end

  // -----------------------------------------------------------
  // LSUでのrawハザード検知でのアクティブリスト更新処理
  // -----------------------------------------------------------
  // 本当はrenamerから全体に対してflushの命令を送るのではなく,ld以降の命令のみをやり直せばいいのだが,
  // 実装が面倒なので,そのldの命令より前の命令がコミット終了するまで待ってからflushしてやり直す.
  always_comb begin
    al_raw_hazard_new = '{default: 0};
    if (lsu_port.ld_speculative_feedback_valid) begin
      al_raw_hazard_new = '{
          valid: 1,
          al_bank_idx: lsu_port.ld_speculative_feedback_al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
          al_inbank_idx:
          lsu_port.ld_speculative_feedback_al_idx[
          AL_INBANK_IDX_MSB
          :
          AL_INBANK_IDX_LSB
          ]
      };
      // $display("[LOG][Renamer.sv] speculative");
    end
  end




  // ---------------------------------------------------------------------------------------------------------
  // FENCE_Iが先頭ならdoneにする
  // ---------------------------------------------------------------------------------------------------------
  always_comb begin
    al_done_new_from_fence_i = '{default: 0};
    if (noei_al > 0 && al_meta_heads[0].opcode == FENCE_I && invalidate_l1cache_done) begin
      al_done_new_from_fence_i = '{
          valid: 1,
          al_bank_idx: al_rp[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
          al_inbank_idx: al_rp[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
      };
`ifdef VERILATOR_COMPILE
      $display("[LOG][%s,%-d] FENCE_I is done. invalidate_l1cache_done:%0d", `__FILE__, `__LINE__,
               invalidate_l1cache_done);
`endif
    end
  end

`ifdef VERILATOR_COMPILE
  always_comb begin
    if (invalidate_l1cache) begin
      $display("[LOG][%s,%-d] invalidate_l1cache is set. noei_al:%0d", `__FILE__, `__LINE__,
               noei_al);
    end
  end
`endif


  // ---------------------------------------------------------------------------------------------------------
  // アクティブリストからの卒業処理
  // ---------------------------------------------------------------------------------------------------------

  exception_info_t exception_info[NUM_OF_GRADUATE];

  typedef enum logic [3:0] {
    INTERRUPT_IN_S_MODE,
    INTERRUPT_IN_M_MODE,
    EXCEPTION_IN_S_MODE,
    EXCEPTION_IN_M_MODE,
    RAW_HAZARD_IN_MEM_ADDR,
    COMMIT_FENCE_I,
    COMMIT_MISPREDICTION,
    COMMIT_CSR_WITH_FLUSH,
    COMMIT_CSR_WITHOUT_FLUSH,
    COMMIT_SRET,
    COMMIT_MRET,
    COMMIT_SFENCE_VMA,
    COMMIT_NORMAL,
    // [2026-12-07] 予測ミスだが,分岐マスク方式で既に回復済みの分岐. flushせずにコミットする.
    COMMIT_MISPRED_RECOVERED,
    COMMIT_TYPE_NONE
  } commit_type_e;
  commit_type_e commit_type[NUM_OF_GRADUATE];

`ifdef VERILATOR_COMPILE
`ifdef TRAPLOG_EN
  // [2026-12-15] 例外・割り込みを標準出力に出す(sim/ext_system用). 多すぎる場合は最初の2000回のみ.
  int unsigned traplog_cnt = 0;
  always_ff @(posedge clock) begin
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      if (commit_type[i] inside {INTERRUPT_IN_S_MODE, INTERRUPT_IN_M_MODE,
                                 EXCEPTION_IN_S_MODE, EXCEPTION_IN_M_MODE}) begin
        if (traplog_cnt < 2000) begin
          $display("[TRAP] %s pc=0x%010h cause=%0d tval=0x%016h priv=%0d", commit_type[i].name(),
                   al_meta_heads[i].op_vaddr, exception_info[i].cause, exception_info[i].tval,
                   priv_rval);
        end
        traplog_cnt++;
      end
    end
  end
`endif
`ifdef COMMITLOG_EN
  // [2026-12-12] 例外・割り込みをコミットログに出す(原因,PC,tval,そのときの特権レベル).
  always_ff @(posedge clock) begin
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      if (commit_type[i] inside {INTERRUPT_IN_S_MODE, INTERRUPT_IN_M_MODE,
                                 EXCEPTION_IN_S_MODE, EXCEPTION_IN_M_MODE}) begin
        $fdisplay(fp_commitlog, "TRAP %s pc=0x%010h cause=%0d tval=0x%016h priv=%0d mip=0x%0h mie=0x%0h",
                  commit_type[i].name(), al_meta_heads[i].op_vaddr, exception_info[i].cause,
                  exception_info[i].tval, priv_rval, csr_port.mip_rdata, csr_port.mie_rdata);
      end
    end
  end
`endif
`endif

`ifdef PRINT_FLUSH_RATION
  typedef enum logic [3:0] {
    FLUSH_INTERRUPT_S,
    FLUSH_INTERRUPT_M,
    FLUSH_EXCEPTION_S,
    FLUSH_EXCEPTION_M,
    FLUSH_RAW_HAZARD_IN_MEM_ADDR,
    FLUSH_FENCE_I,
    FLUSH_MISPREDICTION,
    FLUSH_CSR,
    FLUSH_MRET,
    FLUSH_SRET,
    FLUSH_SFENCE_VMA,
    FLUSH_REASON_NONE
  } flush_reason_e;

  localparam int unsigned NUM_OF_FLUSH_REASONS = 11;
  flush_reason_e flush_reason;
`endif

  // headsの中にコミットされていない命令があるかと,
  // コミットされていな命令がある場合,そのうち最もidxが小さいもの.
  logic not_committed_instr_exist_in_heads;
  int unsigned not_committed_first_instr_idx_in_heads;



  // コミットの種類を判別.
  // 実際の処理は後続のalways_combブロックで行う.
  always_comb begin

    automatic int unsigned st_commit_counter = 0;

    not_committed_instr_exist_in_heads = 0;
    not_committed_first_instr_idx_in_heads = 0;

    commit_type = '{default: COMMIT_TYPE_NONE};

    exception_info = '{default: 0};


    // [2026-12-09] 全体flushするサイクルは,ALに残っている命令(flushの原因より後のもの)をコミットしない.
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin


      // st命令の場合は,commit可能かを確認する.st命令で無いならst_commitableは1.
      // NUM_OF_ST_EXEを超える量のコミット,あるいはdcache_noroomである場合,あるいはuartのtx_fifoが満タンの場合
      // においてはst命令をコミットできない
      automatic
      logic
      st_commitable = !is_st_opcode(
          al_meta_heads[i].opcode
      ) || (st_commit_counter < NUM_OF_ST_EXE && !dcache_noroom && !mmio_full);

      automatic logic [AL_IDX_WIDTH-1:0] al_idx = al_rp + AL_IDX_WIDTH'(i);
      automatic logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx = al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB];
      automatic
      logic [AL_INBANK_IDX_WIDTH-1:0]
      al_inbank_idx = al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB];

      if (flush_al) begin
        break;
      end


      // mretとかsfence_vmaとかはもとからal_doneになっているため,前のal_resultの内容を上書きせず,
      // そのまま使用してしまう可能性がある.
      // それらの命令に対しては,renamerより前で発生するexceptionに限定して検知する,
      // 例えばillegal instr,instruction page fault,instrucntion access faultなどである.
      // exception_info[i] = check_exception(
      //   al_meta_heads[i],
      //   al_result_heads[i],
      //   priv_rval,
      //   csr_port.mstatus_rdata,
      //   csr_port.mcounteren_rdata,
      //   csr_port.scounteren_rdata,
      //   csr_port.pmpcfg_rdata,
      //   csr_port.pmpaddr_rdata
      // );
      // if (al_result_heads[i].is_access_fault_ldst) begin
      //   $display("access fault detected. al_idx:%d generation:%h", al_idx, generation);
      //   //   dump_al_meta(al_meta_heads[i]);
      //   //   dump_al_result(al_result_heads[i]);
      // end


      if (noei_al > (AL_IDX_WIDTH+1)'(i) && al_done[al_bank_idx][al_inbank_idx] && st_commitable) begin
        // mretとかsfence_vmaとかはもとからal_doneになっているため,前のal_resultの内容を上書きせず,
        // そのまま使用してしまう可能性がある.
        // それらの命令に対しては,renamerより前で発生するexceptionに限定して検知する,
        // 例えばillegal instr,instruction page fault,instrucntion access faultなどである.
        exception_info[i] = check_exception(
          al_meta_heads[i],
          al_result_heads[i],
          priv_rval,
          csr_port.frm_rdata,
          csr_port.mstatus_rdata,
          csr_port.mcounteren_rdata,
          csr_port.scounteren_rdata,
          csr_port.pmpcfg_rdata,
          csr_port.pmpaddr_rdata
        );
        if (!is_ld_opcode(
                al_meta_heads[i].opcode
            ) && !is_st_opcode(
                al_meta_heads[i].opcode
            ) && ((csr_port.mstatus_rdata.as_mstatus.SIE && priv_rval == S_MODE) ||
                  priv_rval == U_MODE) &&
                ((csr_port.mideleg_rdata & csr_port.sie_rdata & csr_port.sip_rdata) != 0)) begin
          // ① s_modeでの割り込み.
          commit_type[i] = INTERRUPT_IN_S_MODE;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (!is_ld_opcode(
                al_meta_heads[i].opcode
            ) && !is_st_opcode(
                al_meta_heads[i].opcode
            ) && ((priv_rval == M_MODE && csr_port.mstatus_rdata.as_mstatus.MIE) ||
                  priv_rval inside {U_MODE, S_MODE}) &&
                ((~csr_port.mideleg_rdata) & csr_port.mie_rdata & csr_port.mip_rdata) != 0) begin
          // ② m_modeでの割り込み
          commit_type[i] = INTERRUPT_IN_M_MODE;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if(exception_info[i].valid && csr_port.medeleg_rdata.as_uint[exception_info[i].cause] &&
               (priv_rval == U_MODE || priv_rval ==S_MODE))begin
          // ③ s_modeでの例外処理
          commit_type[i] = EXCEPTION_IN_S_MODE;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (exception_info[i].valid) begin
          // ④ m_modeでの例外処理
          commit_type[i] = EXCEPTION_IN_M_MODE;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (al_raw_hazard[al_bank_idx][al_inbank_idx]) begin
          // ⑤ LSUでメモリ間でのrawハザードが検出された場合
          commit_type[i] = RAW_HAZARD_IN_MEM_ADDR;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          // $display(
          //     "[LOG][%s,%-d] RAW hazard in mem addr is detected. al_bank_idx:%0d, al_inbank_idx:%0d",
          //     `__FILE__, `__LINE__, al_bank_idx, al_inbank_idx);
          break;

        end else if (al_meta_heads[i].opcode == FENCE_I) begin
          // ⑥ FENCE_I命令をコミットする場合.
          commit_type[i] = COMMIT_FENCE_I;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (is_csr_opcode(al_meta_heads[i].opcode)) begin
          // ⑧ csrのコミット
          // csrが読み込みだけを行う場合や,flushが不要なcsrをいじる場合は,flushしなくても良い.
          if (!does_csr_need_flush(
                  csr_name_e'(al_meta_heads[i].raw_op[31:20]),
                  !((al_meta_heads[i].opcode inside {CSRRS, CSRRC, CSRRSI, CSRRCI}) &&
                    al_meta_heads[i].logical_rs1 == 0)
              )) begin
            // csrが読み込みだけを行う場合は,flushしなくても良い.
            commit_type[i] = COMMIT_CSR_WITHOUT_FLUSH;
          end else begin
            // それ以外のcsr命令はflushする.
            commit_type[i] = COMMIT_CSR_WITH_FLUSH;
            // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
            break;
          end

        end else if (al_meta_heads[i].opcode == MRET) begin
          // ⑨ mretのコミット
          commit_type[i] = COMMIT_MRET;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (al_meta_heads[i].opcode == SRET) begin
          // ⑩ sretのコミット
          commit_type[i] = COMMIT_SRET;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (al_meta_heads[i].opcode == SFENCE_VMA) begin
          // ⑪ sfence_vmaのコミット
          commit_type[i] = COMMIT_SFENCE_VMA;
          // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
          break;

        end else if (al_meta_heads[i].pred_taken != al_result_heads[i].actual_taken ||
                (al_meta_heads[i].pred_taken == 1 && al_result_heads[i].actual_taken == 1 &&
                 al_meta_heads[i].pred_taken_addr != al_result_heads[i].actual_taken_addr)) begin
          // ⑦ mispredictionな飛び先を持つ命令をコミットする場合
          // もとはこれをcommit_sretとかの前においていたが,sretがmis_predと判定されたときに(予測子は下位アドレスに基づいているだけなのでされうる),
          // commit_mispredictionとなってはいけない,つまりcommit_sretとなるように,commit_mispredictionは最後のほうに置く.
          if (al_br_recovered[al_bank_idx][al_inbank_idx]) begin
            // [2026-12-07] 実行時に後続をkillして正しい経路から再開済みなので,flushは不要.
            commit_type[i] = COMMIT_MISPRED_RECOVERED;
          end else begin
            commit_type[i] = COMMIT_MISPREDICTION;
            // この命令以降はflushするので,not_committed_instr_exist_in_headsが立たないようにbreakする
            break;
          end

        end else begin
          // ⑫ 通常のコミット
          commit_type[i] = COMMIT_NORMAL;
          if (is_st_opcode(al_meta_heads[i].opcode) || is_amo_opcode(al_meta_heads[i].opcode)) begin
            st_commit_counter++;
          end
        end

      end else begin
        // ⑬コミットを行わない場合
        // これはコミットを行わない最初の命令
        commit_type[i] = COMMIT_TYPE_NONE;

        not_committed_instr_exist_in_heads = 1;
        not_committed_first_instr_idx_in_heads = i;

        // これはコミットをしない最初の命令なので,当然後続の命令もコミットしない.
        break;

      end
    end
  end

`ifdef PRINT_FLUSH_RATION
  // flushを実際に生成するcommit_typeだけをログ用の発生源に変換する.
  // commit_typeはflushを起こす命令でbreakするため,1サイクルに該当する要因は最大1個.
  always_comb begin
    flush_reason = FLUSH_REASON_NONE;
    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      case (commit_type[i])
        INTERRUPT_IN_S_MODE:    flush_reason = FLUSH_INTERRUPT_S;
        INTERRUPT_IN_M_MODE:    flush_reason = FLUSH_INTERRUPT_M;
        EXCEPTION_IN_S_MODE:    flush_reason = FLUSH_EXCEPTION_S;
        EXCEPTION_IN_M_MODE:    flush_reason = FLUSH_EXCEPTION_M;
        RAW_HAZARD_IN_MEM_ADDR: flush_reason = FLUSH_RAW_HAZARD_IN_MEM_ADDR;
        COMMIT_FENCE_I:         flush_reason = FLUSH_FENCE_I;
        COMMIT_MISPREDICTION:   flush_reason = FLUSH_MISPREDICTION;
        COMMIT_CSR_WITH_FLUSH:  flush_reason = FLUSH_CSR;
        COMMIT_MRET:            flush_reason = FLUSH_MRET;
        COMMIT_SRET:            flush_reason = FLUSH_SRET;
        COMMIT_SFENCE_VMA:      flush_reason = FLUSH_SFENCE_VMA;
        default: begin
        end
      endcase
    end
  end
`endif



  // コミットしない最初の命令から,各moduleに送る信号を作成する
  always_comb begin


    automatic
    logic [AL_IDX_WIDTH-1:0]
    al_idx = al_rp + AL_IDX_WIDTH'(not_committed_first_instr_idx_in_heads);
    automatic logic [AL_BANK_IDX_WIDTH-1:0] al_bank_idx = al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB];
    automatic
    logic [AL_INBANK_IDX_WIDTH-1:0]
    al_inbank_idx = al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB];

    csru_port.executable_csr = '{default: 0};
    lsu_port.sc_mmio_executable = '{default: 0};
    invalidate_l1cache_next = 0;
    al_fencei_sig_made_new = '{default: 0};

    if (not_committed_instr_exist_in_heads) begin
      // この命令をコミットしない場合,それがcsrならcsrがalの先頭に来ている(=発行可能)という意味である
      if (is_csr_opcode(al_meta_heads[not_committed_first_instr_idx_in_heads].opcode)) begin
        csru_port.executable_csr = '{valid: 1, al_idx: al_idx};
      end

      // scとmmioの実行可能性を伝える.
      lsu_port.sc_mmio_executable = '{
          has_lock: lrsc_lock_next.valid,
          lock_paddr: lrsc_lock_next.paddr,
          is_lr_w: lrsc_lock_next.is_lr_w
      };

      // fence_iが先頭でかつ,それが初めての場合はinvalidate_l1cacheをだしてl1cacheをinvalidateする.
      if (al_meta_heads[not_committed_first_instr_idx_in_heads].opcode == FENCE_I && al_fencei_sig_made[al_bank_idx][al_inbank_idx] == 0) begin
        invalidate_l1cache_next = 1;
        al_fencei_sig_made_new = '{
            valid: 1,
            al_bank_idx: al_bank_idx,
            al_inbank_idx: al_inbank_idx
        };
      end
    end
  end




  // commit_typeに基づいて,実際にコミットの処理を行う
  always_comb begin

    // デバッグ用
    automatic abi_name_e rs1_abi = zero;
    automatic abi_name_e rs2_abi = zero;
    automatic abi_name_e rd_abi = zero;

    // => LSU
    lsu_port.committed_instr      = '{default: 0};

    // => csru
    csru_port.committed_instr     = '{default: 0};

    // feedback, flush
    misprediction_feedback_to_btb = '{default: 0};
    is_taken_feedback_to_pred     = '{default: 0};
    feedback_to_ras               = '{default: 0};
    flush_from_renamer_next       = '{default: 0};

    // => csr_regs
    csr_port.mstatus_w            = '{default: 0};
    csr_port.sstatus_w            = '{default: 0};
    csr_port.mepc_w               = '{default: 0};
    csr_port.mcause_w             = '{default: 0};
    csr_port.mtval_w              = '{default: 0};
    csr_port.sepc_w               = '{default: 0};
    csr_port.scause_w             = '{default: 0};
    csr_port.stval_w              = '{default: 0};

    // 特権レベル変更.
    priv_w                        = '{en: 0, val: M_MODE};

    // => Free list
    committed_rd_valid            = '{default: 0};
    committed_phyreg              = '{default: 0};
    committed_prev_phyreg         = '{default: 0};

    // lrsc
    lrsc_lock_next                = lrsc_lock;

    // rrat
    rrat_next                     = rrat;

    // al
    num_of_used_al                = 0;
    al_done_del                   = '{default: 0};
    al_amo_ld_done_del            = '{default: 0};
    al_fencei_sig_made_del        = '{default: 0};
    al_raw_hazard_del             = '{default: 0};

    // 各種flush
    flush_tlb_next                = 0;


    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      automatic logic [5:0] extracted_cause = 0;
      automatic logic [AL_IDX_WIDTH-1:0] al_idx = al_rp + AL_IDX_WIDTH'(i);


      case (commit_type[i])
        INTERRUPT_IN_S_MODE: begin
          // causeの値を探索.
          for (int unsigned j = 0; j < XLEN; j++) begin
            if (csr_port.mideleg_rdata[j] & csr_port.sie_rdata[j] & csr_port.sip_rdata[j]) begin
              extracted_cause = 6'(j);
            end
          end
          // num_of_entries_in_alが0より大きくないとコードが実行されないので,
          // al_next[al_rp_next]は割り込み処理を行う場合でも必ず存在する.よってal_next[].addrを用いる.
          csr_port.sepc_w.en = 1;
          csr_port.sepc_w.data = vaddr_to_xlen(al_meta_heads[i].op_vaddr);

          // scause
          csr_port.scause_w.en = 1;
          csr_port.scause_w.data.as_scause.INTERRUPT = 1;
          csr_port.scause_w.data.as_scause.EXCEPTION_CODE = 63'(extracted_cause);

          // stval
          csr_port.stval_w.en = 1;
          csr_port.stval_w.data.as_stval.STVAL = 0;

          // sstatus
          // 一部を更新するだけなので,前の値を読み出して必要な部分だけ更新したデータを書き込む.
          csr_port.sstatus_w.en = 1;
          csr_port.sstatus_w.data.as_uint = csr_port.sstatus_rdata.as_uint;
          // 割り込み,例外発生前の特権モード
          csr_port.sstatus_w.data.as_sstatus.SPP = priv_rval[0];
          csr_port.sstatus_w.data.as_sstatus.SPIE = csr_port.sstatus_rdata.as_sstatus.SIE;
          csr_port.sstatus_w.data.as_sstatus.SIE = 0;  // Supervisorレベルの割り込みを禁止.

          // 次のpcを指定.
          flush_from_renamer_next = '{
              valid: 1,
              addr:
              VADDR_WIDTH
              '(
              {
              csr_port.stvec_rdata.as_stvec.BASE
              ,
              2'b00
              } + (
              (csr_port.stvec_rdata.as_stvec.MODE == 1) ? (4 * extracted_cause) : 0
              )
              )
          };

          // 特権レベルの変更
          priv_w = '{en: 1, val: S_MODE};

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog,
                    "%010h: Interruption handling in S-MODE Cause:%2d stvec:%016h, current_priv:%b",
                    al_meta_heads[i].op_vaddr, extracted_cause, {
                    csr_port.stvec_rdata.as_stvec.BASE, 2'b00}, priv_rval);
          $fflush(fp_mainlog);
`endif



        end

        INTERRUPT_IN_M_MODE: begin
          // causeの値を探索.
          for (int unsigned j = 0; j < XLEN; j++) begin
            if (~csr_port.mideleg_rdata[j] & csr_port.mie_rdata[j] & csr_port.mip_rdata[j]) begin
              extracted_cause = 6'(j);
            end
          end

          // num_of_entries_in_alが0より大きくないとコードが実行されないので,
          // al_next[al_rp_next]は割り込み処理を行う場合でも必ず存在する.よってal_next[].addrを用いる.
          csr_port.mepc_w.en = 1;
          csr_port.mepc_w.data = vaddr_to_xlen(al_meta_heads[i].op_vaddr);

          // mcause
          csr_port.mcause_w.en = 1;
          csr_port.mcause_w.data.as_mcause.INTERRUPT = 1;
          csr_port.mcause_w.data.as_mcause.EXCEPTION_CODE = 63'(extracted_cause);

          // mtval
          csr_port.mtval_w.en = 1;
          csr_port.mtval_w.data.as_mtval.MTVAL = 0;

          // mstatus
          // 一部を更新するだけなので,前の値を読み出して必要な部分だけ更新したデータを書き込む.
          csr_port.mstatus_w.en = 1;
          csr_port.mstatus_w.data.as_uint = csr_port.mstatus_rdata.as_uint;
          // 割り込み,例外発生前の特権モード
          csr_port.mstatus_w.data.as_mstatus.MPP = priv_rval;
          csr_port.mstatus_w.data.as_mstatus.MPIE = csr_port.mstatus_rdata.as_mstatus.MIE;
          csr_port.mstatus_w.data.as_mstatus.MIE = 0;

          // 次のpcを指定.
          flush_from_renamer_next = '{
              valid: 1,
              addr:
              VADDR_WIDTH
              '(
              {
              csr_port.mtvec_rdata.as_mtvec.BASE
              ,
              2'b00
              } + (
              (csr_port.mtvec_rdata.as_mtvec.MODE == 1) ? (4 * extracted_cause) : 0
              )
              )
          };


          // 特権レベルをM_MODEに変更.
          priv_w = '{en: 1, val: M_MODE};

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog,
                    "%010h: Interruption handling in M-MODE Cause:%2d mtvec:%016h, current_priv:%b",
                    al_meta_heads[i].op_vaddr, exception_info[i].cause, exception_info[i].tval,
                    priv_rval);
          $fflush(fp_mainlog);
`endif



        end

        EXCEPTION_IN_S_MODE: begin
          // 戻り先のpcの保管.
          csr_port.sepc_w.en = 1;
          csr_port.sepc_w.data.as_sepc.SEPC = vaddr_to_xlen(al_meta_heads[i].op_vaddr);

          // scause
          csr_port.scause_w.en = 1;
          csr_port.scause_w.data.as_scause.INTERRUPT = 0;
          csr_port.scause_w.data.as_scause.EXCEPTION_CODE = 63'(exception_info[i].cause);

          // stval
          csr_port.stval_w.en = 1;
          csr_port.stval_w.data.as_stval.STVAL = exception_info[i].tval;

          // sstatus
          // 一部を更新するだけなので,前の値を読み出して必要な部分だけ更新したデータを書き込む.
          csr_port.sstatus_w.en = 1;
          csr_port.sstatus_w.data.as_uint = csr_port.sstatus_rdata.as_uint;
          // 割り込み,例外発生前の特権モード
          csr_port.sstatus_w.data.as_sstatus.SPP = priv_rval[0];
          csr_port.sstatus_w.data.as_sstatus.SPIE = csr_port.sstatus_rdata.as_sstatus.SIE;
          csr_port.sstatus_w.data.as_sstatus.SIE = 0;  // Supervisorレベルの割り込みを禁止.

          // 次のpcを指定.
          flush_from_renamer_next = '{
              valid: 1,
              addr: VADDR_WIDTH'({csr_port.stvec_rdata.as_stvec.BASE, 2'b00})
          };


          // 特権レベルの変更
          priv_w = '{en: 1, val: S_MODE};

`ifdef MAINLOG_EN
          $fdisplay(
              fp_mainlog,
              "%010h: Exception handling in S-MODE Cause:%2d stvec:%016h raw_op:%016h current_priv:%b",
              al_meta_heads[i].op_vaddr, exception_info[i].cause, exception_info[i].tval,
              al_meta_heads[i].raw_op, priv_rval);
          $fflush(fp_mainlog);
`endif





        end

        EXCEPTION_IN_M_MODE: begin

          // mepc
          csr_port.mepc_w.en = 1;
          csr_port.mepc_w.data.as_mepc.MEPC = vaddr_to_xlen(al_meta_heads[i].op_vaddr);

          // mcause
          csr_port.mcause_w.en = 1;
          csr_port.mcause_w.data.as_mcause.INTERRUPT = 0;
          csr_port.mcause_w.data.as_mcause.EXCEPTION_CODE = 63'(exception_info[i].cause);

          // mtval
          csr_port.mtval_w.en = 1;
          csr_port.mtval_w.data.as_mtval.MTVAL = exception_info[i].tval;

          // mstatus
          csr_port.mstatus_w.en = 1;
          csr_port.mstatus_w.data.as_uint = csr_port.mstatus_rdata.as_uint;
          csr_port.mstatus_w.data.as_mstatus.MPP = priv_rval;  // Machine Previous Priv
          csr_port.mstatus_w.data.as_mstatus.MPIE = csr_port.mstatus_rdata.as_mstatus.MIE;   // 割り込み,例外発生前のMIEがMPIE
          csr_port.mstatus_w.data.as_mstatus.MIE = 0;  // Machine Interrupt Enable

          // 次のpcを指定
          flush_from_renamer_next = '{
              valid: 1,
              addr: VADDR_WIDTH'({csr_port.mtvec_rdata.as_mtvec.BASE, 2'b00})
          };

          // 特権レベルの変更
          priv_w = '{en: 1, val: M_MODE};


`ifdef MAINLOG_EN
          $fdisplay(
              fp_mainlog,
              "%010h: Exception handling in M-MODE Cause:%2d mtvec:%016h raw_op:%016h current_priv:%b",
              al_meta_heads[i].op_vaddr, extracted_cause, {
              csr_port.stvec_rdata.as_mtvec.BASE, 2'b00}, al_meta_heads[i].raw_op, priv_rval);
          $fflush(fp_mainlog);
`endif



        end

        RAW_HAZARD_IN_MEM_ADDR: begin
          // この命令は卒業せずにやり直すが,int issue queueがlwtで実行を止めるので同じことの繰り返しでは無い.
          flush_from_renamer_next = '{valid: 1, addr: al_meta_heads[i].op_vaddr};
        end

        COMMIT_FENCE_I: begin
          flush_from_renamer_next = '{valid: 1, addr: al_meta_heads[i].op_vaddr + 4};

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:FENCE_I", al_meta_heads[i].op_vaddr);
          $fflush(fp_mainlog);
`endif
        end

        COMMIT_MISPREDICTION: begin
          // btbの更新用
          // 予測が失敗して,かつ実際にはtakenだった場合のみbtbは更新される.
          misprediction_feedback_to_btb = '{
              valid: al_result_heads[i].actual_taken ? 1 : 0,
              op_addr: al_meta_heads[i].op_vaddr,
              dest_addr: al_result_heads[i].actual_taken_addr
          };

          // predictorの更新用.
          is_taken_feedback_to_pred[i] = '{
              valid: 1,
              op_addr: al_meta_heads[i].op_vaddr,
              taken: al_result_heads[i].actual_taken,
              ghist: al_meta_heads[i].ghist
          };

          // この命令までは卒業したのでアクティブリストに入っている後続の命令は消していい.
          flush_from_renamer_next = '{
              valid: 1,
              addr:
              al_result_heads[i].actual_taken
              ?
              al_result_heads[i].actual_taken_addr
              :
              al_meta_heads[i].op_vaddr
              +
              VADDR_WIDTH
              '(
              $unsigned(4)
              )
          };

        end

        COMMIT_MISPRED_RECOVERED: begin
          // [2026-12-07] btb,predictorの更新のみ行う. 書き込みポートは1つなので通常コミットの学習より優先する.
          if (al_result_heads[i].actual_taken) begin
            misprediction_feedback_to_btb = '{
                valid: 1,
                op_addr: al_meta_heads[i].op_vaddr,
                dest_addr: al_result_heads[i].actual_taken_addr
            };
          end
          is_taken_feedback_to_pred[i] = '{
              valid: 1,
              op_addr: al_meta_heads[i].op_vaddr,
              taken: al_result_heads[i].actual_taken,
              ghist: al_meta_heads[i].ghist
          };
        end

        COMMIT_CSR_WITH_FLUSH, COMMIT_CSR_WITHOUT_FLUSH: begin
          if (commit_type[i] == COMMIT_CSR_WITH_FLUSH) begin
            flush_from_renamer_next = '{
                valid: 1,
                addr: al_meta_heads[i].op_vaddr + VADDR_WIDTH'($unsigned(4))
            };
          end

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:%s commit CSR rd:%h, rd_val:%016h",
                    al_meta_heads[i].op_vaddr, al_meta_heads[i].opcode.name(),
                    al_meta_heads[i].physical_rd, al_result_heads[i].rd_val);
          $fflush(fp_mainlog);
`endif


        end

        COMMIT_MRET: begin
          priv_w.en = 1;
          priv_w.val = HART_DEFS::privilege_level_e'(csr_port.mstatus_rdata.as_mstatus.MPP);

          // mstatus
          csr_port.mstatus_w.en = 1;
          csr_port.mstatus_w.data = csr_port.mstatus_rdata;
          csr_port.mstatus_w.data.as_mstatus.MIE = csr_port.mstatus_rdata.as_mstatus.MPIE;
          csr_port.mstatus_w.data.as_mstatus.MPIE = 1;
          csr_port.mstatus_w.data.as_mstatus.MPP = 2'b00;

          // mepcに保存した値から再開させる.
          flush_from_renamer_next = '{valid: 1, addr: VADDR_WIDTH'(csr_port.mepc_rdata.as_mepc.MEPC)};

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:MRET commit", al_meta_heads[i].op_vaddr);
          $fflush(fp_mainlog);
`endif



        end

        COMMIT_SRET: begin
          //元の特権モードに戻る.
          priv_w.en = 1;
          // SPPはu-mode,s-modeのみなので
          priv_w.val = HART_DEFS::privilege_level_e'({1'b0, csr_port.sstatus_rdata.as_sstatus.SPP});

          // sstatus
          csr_port.sstatus_w.en = 1;
          csr_port.sstatus_w.data = csr_port.sstatus_rdata;
          csr_port.sstatus_w.data.as_mstatus.SIE = csr_port.sstatus_rdata.as_mstatus.SPIE;
          csr_port.sstatus_w.data.as_mstatus.SPIE = 1;
          csr_port.sstatus_w.data.as_mstatus.SPP = 1'b0;

          // sepcに保存した値から再開.
          flush_from_renamer_next = '{valid: 1, addr: VADDR_WIDTH'(csr_port.sepc_rdata.as_sepc.SEPC)};


`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:SRET commit ", al_meta_heads[i].op_vaddr);
          $fflush(fp_mainlog);
`endif



        end

        COMMIT_SFENCE_VMA: begin
          flush_tlb_next = 1;
          flush_from_renamer_next = '{
              valid: 1,
              addr: VADDR_WIDTH'(al_meta_heads[i].op_vaddr + VADDR_WIDTH'(4))
          };

`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:SFENCE_VMA commit", al_meta_heads[i].op_vaddr);
          $fflush(fp_mainlog);
`endif


        end

        COMMIT_NORMAL: begin
          // predictorの更新用.
          if (is_branch_opcode(
                  al_meta_heads[i].opcode
              ) || is_jmp_opcode(
                  al_meta_heads[i].opcode
              )) begin
            is_taken_feedback_to_pred[i] = '{
                valid: 1,
                op_addr: al_meta_heads[i].op_vaddr,
                taken: al_result_heads[i].actual_taken,
                ghist: al_meta_heads[i].ghist
            };
          end

          // デコーダが飛び先を補正した直接分岐(JAL/条件分岐)は,予測ミスにならずにコミットされるので,
          // ここでBTBに飛び先を学習させる.書き込みポートは1つなので,1サイクルに1件まで.
          if (al_meta_heads[i].btb_update_req && al_result_heads[i].actual_taken &&
              !misprediction_feedback_to_btb.valid) begin
            misprediction_feedback_to_btb = '{
                valid: 1,
                op_addr: al_meta_heads[i].op_vaddr,
                dest_addr: al_result_heads[i].actual_taken_addr
            };
          end


`ifdef MAINLOG_EN
          $fdisplay(fp_mainlog, "%010h: Opcode:%s normal commit", al_meta_heads[i].op_vaddr,
                    al_meta_heads[i].opcode.name());
          $fflush(fp_mainlog);
`endif

        end

        COMMIT_TYPE_NONE: begin

        end

        default: begin
`ifdef VERILATOR_COMPILE
          $display("[ERROR][Renamer.sv] Invalid commit type");
`endif

        end

      endcase




      // コミット処理.
      case (commit_type[i])
        INTERRUPT_IN_S_MODE, INTERRUPT_IN_M_MODE, EXCEPTION_IN_S_MODE,EXCEPTION_IN_M_MODE,RAW_HAZARD_IN_MEM_ADDR, COMMIT_TYPE_NONE:begin
          // コミット処理を行わない.
        end

        COMMIT_FENCE_I, COMMIT_MISPREDICTION, COMMIT_CSR_WITH_FLUSH, COMMIT_CSR_WITHOUT_FLUSH, COMMIT_SRET, COMMIT_MRET, COMMIT_SFENCE_VMA, COMMIT_NORMAL, COMMIT_MISPRED_RECOVERED:begin
          // コミット処理を行う.

          // flへの物理レジスタ返却,rratの更新.
          // x0がrdなら返却不要.
          if (al_meta_heads[i].has_rd && al_meta_heads[i].physical_rd != 0) begin
            committed_rd_valid[i] = 1;
            committed_phyreg[i] = al_meta_heads[i].physical_rd;
            committed_prev_phyreg[i] = al_meta_heads[i].previous_physical_rd;
            rrat_next[al_meta_heads[i].logical_rd] = al_meta_heads[i].physical_rd;
          end else begin
            committed_rd_valid[i] = 0;
            committed_phyreg[i] = 0;
            committed_prev_phyreg[i] = 0;
          end

          // lrsc_lockに登録.
          if ((is_ld_opcode(
                  al_meta_heads[i].opcode
              ) || is_st_opcode(
                  al_meta_heads[i].opcode
              ) || is_amo_opcode(
                  al_meta_heads[i].opcode
              )) && to_dw_aligned_paddr(
                  al_result_heads[i].ldst_target_paddr
              ) == lrsc_lock_next.paddr) begin
            //アドレスがlrsc_lockと一致していた場合は無効化.
            lrsc_lock_next = '{default: 0};
          end
          if (al_meta_heads[i].opcode inside {LR_W, LR_D}) begin
            lrsc_lock_next = '{
                valid: 1,
                paddr: al_result_heads[i].ldst_target_paddr,
                is_lr_w: al_meta_heads[i].opcode == LR_W ? 1 : 0
            };
          end

          // RASのretiredスタックの更新用.
          if (is_jmp_opcode(al_meta_heads[i].opcode)) begin
            feedback_to_ras[i] = '{
                valid: 1,
                op_addr: al_meta_heads[i].op_vaddr,
                is_call: ras_is_call(al_meta_heads[i].opcode, al_meta_heads[i].raw_op),
                is_ret: ras_is_ret(al_meta_heads[i].opcode, al_meta_heads[i].raw_op)
            };
          end

          // al_rpから使用したエントリ数を記録.
          num_of_used_al++;

          // lsuに卒業した命令の通知.
          lsu_port.committed_instr[i] = '{valid: 1, al_idx: al_idx};
          csru_port.committed_instr[i] = '{valid: 1, al_idx: al_idx};

          // al_done,al_amo_ld_doneの削除
          al_done_del[i] = '{
              valid: 1,
              al_bank_idx: al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
              al_inbank_idx: al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
          };
          al_amo_ld_done_del[i] = '{
              valid: 1,
              al_bank_idx: al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
              al_inbank_idx: al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
          };
          al_fencei_sig_made_del[i] = '{
              valid: 1,
              al_bank_idx: al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
              al_inbank_idx: al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
          };
          al_raw_hazard_del[i] = '{
              valid: 1,
              al_bank_idx: al_idx[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB],
              al_inbank_idx: al_idx[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]
          };

`ifdef VERILATOR_COMPILE
`ifdef COMMITLOG_EN
          begin
            rs1_abi = abi_name_e'(al_meta_heads[i].logical_rs1);
            rd_abi  = abi_name_e'(al_meta_heads[i].logical_rd);
`ifdef DEBUG_EN
            rs2_abi = abi_name_e'(al_meta_heads[i].logical_rs2);
            $fdisplay(fp_commitlog, "0x%010h: %10s  rs1:%4s  rs2:%4s  rd:%4s  rd_val=0x%016h",
                      al_meta_heads[i].op_vaddr, al_meta_heads[i].opcode.name(),
                      al_meta_heads[i].has_rs1 ? rs1_abi.name() : "_",
                      al_meta_heads[i].has_rs1 ? rs2_abi.name() : "_",
                      al_meta_heads[i].has_rd ? rd_abi.name() : "_", al_result_heads[i].rd_val);
`else
            // [2026-12-08] DEBUG_ENなしではrs2とrd_valを持たないので,rs1/rdだけを出す.
            $fdisplay(fp_commitlog, "0x%010h: %10s  rs1:%4s  rs2:%4s  rd:%4s  rd_val=(DEBUG_ENなし)",
                      al_meta_heads[i].op_vaddr, al_meta_heads[i].opcode.name(),
                      rs1_abi.name(), "?",
                      al_meta_heads[i].has_rd ? rd_abi.name() : "_");
`endif
            $fflush(fp_commitlog);
          end
`endif
`endif


        end

        default: begin
`ifdef VERILATOR_COMPILE
          $display("[ERROR][Renamer.sv] ");
`endif
        end
      endcase

      // alのflush
      if (flush_from_renamer_next.valid) begin
        break;
      end

      // if (commit_type[i] != COMMIT_NORMAL) begin
      //   break;
      // end


    end
  end

  //--------------------------------------------------------------------------------------------------------------------
  // stall
  //--------------------------------------------------------------------------------------------------------------------
  // [2026-12-09] _next(このサイクルのコミット数や分岐解決を反映した値)ではなく,FFの値から判定する.
  // このサイクルにNUM_OF_FETCH個が入り,コミット/タグ解放が1つも無いという最悪の場合でも,
  // 次のサイクルにNUM_OF_FETCH個を受け取れるか(almost_full)を見る.
  // noei_al_nextはコミット数を通してLSU/dcacheの完了に依存し,stallの長い組合せ経路になっていた.
  // ALが満杯に近いときNUM_OF_FETCH個分早くstallする.
  always_comb begin
    // 空きタグ数. $countonesはツールによって合成非対応なのでループで数える.
    automatic int unsigned num_of_free_br_tag = 0;
    for (int unsigned u = 0; u < $bits(br_active); u++) begin
      num_of_free_br_tag += 32'(!br_active[u]);
    end
    stall_out = ACTIVELIST_SIZE - 32'(noei_al) < 2 * NUM_OF_FETCH || stall_in ||
        // [2026-12-07] 空きタグが足りない場合.
        num_of_free_br_tag < 2 * NUM_OF_FETCH;
  end



  // -------------------------------------------------------------------------------------------------------
  // [2026-12-09] 浮動小数点の例外フラグ(fflags)とmstatus.FS
  // -------------------------------------------------------------------------------------------------------
  // fflagsを返すのはDIVのポート(FpConvert)とFPUのポートだけなので,その2本だけで書く.
  // 他の命令が同じエントリを使い回しても古い値が残るが,コミット時に浮動小数点命令のときだけ使うので問題ない.

  // アクティブリストの各エントリの例外フラグ.
  logic [4:0] al_fflags[ACTIVELIST_SIZE];

  // 例外フラグを持つ命令(F/D拡張の命令. FLW等はLWU等なので含まない)か.
  // 例外フラグを返さない命令(FMVなど)のフラグは0なので,F/D拡張の命令の範囲で判定する.
  function automatic logic has_fflags(input opcode_t opcode);
    return opcode inside {[FADD_S : FCVT_D_S]};
  endfunction

  generate
    if (HAS_FPU) begin : gen_fflags
      always_ff @(posedge clock) begin
        for (int unsigned j = 0; j < NUM_OF_DIV_EXE; j++) begin
          if (feedback_op[FB_DIV_BASE+j].valid) begin
            al_fflags[feedback_op[FB_DIV_BASE+j].al_idx] <= feedback_op[FB_DIV_BASE+j].fflags;
          end
        end
        // [2026-12-12] 結果のポートを共有するときはDIVと同じフィードバックなので上で書いている.
        if (!SHARE_MISC_RESULT_PORT) begin
          for (int unsigned j = 0; j < NUM_OF_FPU_EXE; j++) begin
            if (feedback_op[FB_FPU_BASE+j].valid) begin
              al_fflags[feedback_op[FB_FPU_BASE+j].al_idx] <= feedback_op[FB_FPU_BASE+j].fflags;
            end
          end
        end
      end

      // コミットした命令の例外フラグをfflagsへORし,FPの状態を変えたならmstatus.FSをDirtyにする.
      always_comb begin
        csr_port.fflags_accrue = '0;
        csr_port.fs_set_dirty = 0;
        for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
          // 先頭からi番目のエントリ.
          automatic logic [AL_IDX_WIDTH-1:0] idx = al_rp + AL_IDX_WIDTH'(i);
          if (commit_type[i] inside {COMMIT_FENCE_I, COMMIT_MISPREDICTION, COMMIT_CSR_WITH_FLUSH,
                                     COMMIT_CSR_WITHOUT_FLUSH, COMMIT_SRET, COMMIT_MRET,
                                     COMMIT_SFENCE_VMA, COMMIT_NORMAL, COMMIT_MISPRED_RECOVERED}) begin
            if (has_fflags(al_meta_heads[i].opcode)) begin
              csr_port.fflags_accrue = csr_port.fflags_accrue | al_fflags[idx];
            end
            if (al_meta_heads[i].has_rd && al_meta_heads[i].logical_rd[LOGREG_IDX_WIDTH-1]) begin
              csr_port.fs_set_dirty = 1;
            end
          end
        end
        if (csr_port.fflags_accrue != 0) begin
          csr_port.fs_set_dirty = 1;
        end
      end
    end else begin : gen_no_fflags
      always_comb begin
        csr_port.fflags_accrue = '0;
        csr_port.fs_set_dirty = 0;
      end
    end
  endgenerate

  // 初期化用のrat_initを作成.
  // x0 => p0, x1 => p1
  always_comb begin
    // [2026-12-09] f_i(論理番号32+i) => p(NUM_OF_INT_PHYREGS+i).
    for (int unsigned i = 0; i < NUM_OF_LOGREGS; i++) begin
      if (i < NUM_OF_INT_LOGREGS) begin
        rat_init[i] = ($clog2(NUM_OF_PHYREGS))'(i);
      end else begin
        rat_init[i] = ($clog2(NUM_OF_PHYREGS))'(NUM_OF_INT_PHYREGS + i - NUM_OF_INT_LOGREGS);
      end
    end
  end


  // -------------------------------------------------------------------------------------------------------
  // al_rp_next, al_wp_next等の作成
  // -------------------------------------------------------------------------------------------------------
  always_comb begin
    if (flush_al) begin
      al_rp_next   = 0;
      al_wp_next   = 0;
      noei_al_next = 0;
    end else if (br_kill_now) begin
      // [2026-12-07] 予測ミスした分岐の直後までアクティブリストを切り詰める.
      // (このサイクルのop_inは捨てているのでnum_of_new_al == 0)
      al_rp_next   = al_rp + AL_IDX_WIDTH'(num_of_used_al);
      al_wp_next   = br_al_idx[br_kill_tag_r] + AL_IDX_WIDTH'(1);
      noei_al_next = (AL_IDX_WIDTH+1)'(AL_IDX_WIDTH'(br_al_idx[br_kill_tag_r] - al_rp)) +
                     (AL_IDX_WIDTH+1)'(1) - (AL_IDX_WIDTH+1)'(num_of_used_al);
    end else begin
      al_rp_next   = al_rp + AL_IDX_WIDTH'(num_of_used_al);
      al_wp_next   = al_wp + AL_IDX_WIDTH'(num_of_new_al);
      noei_al_next = noei_al + AL_IDX_WIDTH'(num_of_new_al) - AL_IDX_WIDTH'(num_of_used_al);
    end
  end
  assign active_list_busy = num_of_used_al > 0;

  // [2026-12-20] デバッグ用の状態 (dbg_status).
  logic [31:0] dbg_commit_pc;
  logic [1:0] dbg_priv;
  logic [5:0] dbg_trap_cause;
  logic dbg_trap_intr;
  logic [10:0] dbg_trap_cnt;
  logic [31:0] dbg_first_trap_pc;
  logic [63:0] dbg_first_trap_tval;
  always_ff @(posedge clock) begin
    if (reset) begin
      dbg_first_trap_pc <= '0;
      dbg_first_trap_tval <= '0;
      dbg_commit_pc <= '0;
      dbg_priv <= '0;
      dbg_trap_cause <= '0;
      dbg_trap_intr <= 0;
      dbg_trap_cnt <= '0;
    end else begin
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (commit_type[i] != COMMIT_TYPE_NONE) begin
          dbg_commit_pc <= 32'(al_meta_heads[i].op_vaddr);
          dbg_priv <= priv_rval;
        end
      end
      // 1サイクルに複数のトラップは起きないが,念のため番号の小さい方を使う.
      for (int i = NUM_OF_GRADUATE - 1; i >= 0; i--) begin
        if (commit_type[i] inside {INTERRUPT_IN_S_MODE, INTERRUPT_IN_M_MODE,
                                   EXCEPTION_IN_S_MODE, EXCEPTION_IN_M_MODE}) begin
          dbg_trap_cause <= exception_info[i].cause;
          dbg_trap_intr <= commit_type[i] inside {INTERRUPT_IN_S_MODE, INTERRUPT_IN_M_MODE};
          dbg_trap_cnt <= dbg_trap_cnt + 11'd1;
          if (dbg_trap_cnt == 11'd0) begin
            dbg_first_trap_pc <= 32'(al_meta_heads[i].op_vaddr);
            dbg_first_trap_tval <= 64'(exception_info[i].tval);
          end
        end
      end
    end
  end
  // コミット判定と同じバンクを参照する。空のときは以前の命令を表示しない。
  wire dbg_head_done = al_done[al_rp[AL_BANK_IDX_MSB:AL_BANK_IDX_LSB]]
                               [al_rp[AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]];
  wire [31:0] dbg_head_pc = noei_al != 0 ? 32'(al_meta_heads[0].op_vaddr) : '0;
  wire [31:0] dbg_al = {1'b0, mmio_full, dcache_noroom,
      noei_al != 0 && is_st_opcode(al_meta_heads[0].opcode),
      noei_al != 0 && is_ld_opcode(al_meta_heads[0].opcode),
      noei_al != 0 && dbg_head_done, noei_al != 0, commit_type[0] != COMMIT_TYPE_NONE,
      8'(noei_al), 8'(al_wp), 8'(al_rp)};
  assign dbg_status = {dbg_al, dbg_head_pc, dbg_first_trap_tval, dbg_first_trap_pc, 12'd0, dbg_trap_cnt, dbg_trap_intr, dbg_trap_cause, dbg_priv, dbg_commit_pc};

  // -------------------------------------------------------------------------------------------------------
  // active list, rat
  // -------------------------------------------------------------------------------------------------------
  always_ff @(posedge clock) begin
    if (reset) begin
      // rat,rrat
      rat <= rat_init;
      rrat <= rat_init;

      al_rp <= 0;
      al_wp <= 0;
      noei_al <= 0;


      for (int unsigned i = 0; i < NUM_OF_AL_BANK; i++) begin
        al_done[i] <= '{default: 0};
        al_amo_ld_done[i] <= '{default: 0};
        al_fencei_sig_made[i] <= '{default: 0};
        al_raw_hazard[i] <= '{default: 0};
        al_br_recovered[i] <= '{default: 0};
      end

    end else if (flush_al) begin
      // rat
      rat <= rrat_next;
      rrat <= rrat_next;

      al_rp <= 0;
      al_wp <= 0;
      noei_al <= 0;

      for (int unsigned i = 0; i < NUM_OF_AL_BANK; i++) begin
        al_done[i] <= '{default: 0};
        al_amo_ld_done[i] <= '{default: 0};
        al_fencei_sig_made[i] <= '{default: 0};
        al_raw_hazard[i] <= '{default: 0};
        al_br_recovered[i] <= '{default: 0};
      end

    end else begin
      // rat
      // [2026-12-07] 予測ミスした分岐の直後のRATに戻す.
      if (br_kill_now) begin
        rat <= br_rat_ckpt[br_kill_tag_r];
      end else begin
        rat <= rat_next;
      end
      rrat <= rrat_next;


      // al
      al_rp <= al_rp_next;
      al_wp <= al_wp_next;
      noei_al <= noei_al_next;


      // al_done
      // al_doneを立てる
      // for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      //   if (al_done_new_from_op_in[i].valid) begin
      //     al_done[al_done_new_from_op_in[i].al_bank_idx][al_done_new_from_op_in[i].al_inbank_idx] <= 1;
      //   end
      // end
      for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
        if (al_done_new_from_op_feedback[i].valid) begin
          al_done[al_done_new_from_op_feedback[i].al_bank_idx][al_done_new_from_op_feedback[i].al_inbank_idx] <= 1;
        end
      end
      if (al_done_new_from_fence_i.valid) begin
        al_done[al_done_new_from_fence_i.al_bank_idx][al_done_new_from_fence_i.al_inbank_idx] <= 1;
      end

      // al_doneを削除
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (al_done_del[i].valid) begin
          al_done[al_done_del[i].al_bank_idx][al_done_del[i].al_inbank_idx] <= 0;
        end
      end

      // al_amo_ld_done
      for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
        if (al_amo_ld_done_new[i].valid) begin
          al_amo_ld_done[al_amo_ld_done_new[i].al_bank_idx][al_amo_ld_done_new[i].al_inbank_idx] <= 1;
        end
      end
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (al_amo_ld_done_del[i].valid) begin
          al_amo_ld_done[al_amo_ld_done_del[i].al_bank_idx][al_amo_ld_done_del[i].al_inbank_idx] <= 0;
        end
      end


      // al_fencei_sig_made
      // al_fencei_sig_madeを立てる
      if (al_fencei_sig_made_new.valid) begin
        al_fencei_sig_made[al_fencei_sig_made_new.al_bank_idx][al_fencei_sig_made_new.al_inbank_idx] <= 1;
      end

      // al_fencei_sig_madeを削除
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (al_fencei_sig_made_del[i].valid) begin
          al_fencei_sig_made[al_fencei_sig_made_del[i].al_bank_idx][al_fencei_sig_made_del[i].al_inbank_idx] <= 0;
        end
      end

      // al_raw_hazard
      if (al_raw_hazard_new.valid) begin
        al_raw_hazard[al_raw_hazard_new.al_bank_idx][al_raw_hazard_new.al_inbank_idx] <= 1;
      end
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (al_raw_hazard_del[i].valid) begin
          al_raw_hazard[al_raw_hazard_del[i].al_bank_idx][al_raw_hazard_del[i].al_inbank_idx] <= 0;
        end
      end

      // [2026-12-07] al_br_recovered
      if (br_kill_now) begin
        al_br_recovered[br_al_idx[br_kill_tag_r][AL_BANK_IDX_MSB:AL_BANK_IDX_LSB]][br_al_idx[br_kill_tag_r][AL_INBANK_IDX_MSB:AL_INBANK_IDX_LSB]] <= 1;
      end

      // [2026-12-07] 新たに確保したエントリのフラグを消す.
      // 分岐マスク方式では,killされたエントリがコミットされずに再利用されるため,
      // 前の命令のフラグが残っている可能性がある.
      for (int unsigned b = 0; b < NUM_OF_AL_BANK; b++) begin
        if (al_meta_w_en[b]) begin
          al_done[b][al_meta_w_idx[b]] <= 0;
          al_amo_ld_done[b][al_meta_w_idx[b]] <= 0;
          al_fencei_sig_made[b][al_meta_w_idx[b]] <= 0;
          al_raw_hazard[b][al_meta_w_idx[b]] <= 0;
          al_br_recovered[b][al_meta_w_idx[b]] <= 0;
        end
      end


    end
  end

  // --------------------------------------------------------------------------------------------------
  // [2026-12-07] 分岐タグの状態更新.
  // --------------------------------------------------------------------------------------------------
  always_comb begin
    br_alloc_since_next = br_alloc_since;
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      if (op_in[i].valid) begin
        if (br_alloc_valid[i]) begin
          br_alloc_since_next[br_alloc_tag[i]] = '0;
        end
        if (prd_used[i]) begin
          for (int unsigned u = 0; u < NUM_OF_BR_TAGS; u++) begin
            if (br_op_mask[i][u]) begin
              br_alloc_since_next[u][available_prd[i]] = 1;
            end
          end
        end
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset || flush_al) begin
      br_active <= '0;
      br_kill_r <= 0;
      br_kill_tag_r <= 0;
      br_kill_addr_r <= 0;
      br_kill_ghist_r <= '0;
      br_ok_mask_r <= '0;
    end else begin
      br_active <= br_active_next;
      br_kill_r <= br_kill_x;
      br_kill_tag_r <= br_kill_tag_x;
      br_kill_addr_r <= br_kill_addr_x;
      br_kill_ghist_r <= br_kill_ghist_x;
      br_ok_mask_r <= br_ok_mask_x;
      for (int unsigned u = 0; u < NUM_OF_BR_TAGS; u++) begin
        br_tag_mask[u] <= br_tag_mask[u] & ~br_update.resolve_mask;
      end
      br_alloc_since <= br_alloc_since_next;
      for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
        if (br_alloc_valid[i]) begin
          br_tag_mask[br_alloc_tag[i]] <= br_op_mask[i];
          br_al_idx[br_alloc_tag[i]] <= br_slot_al_idx[i];
          br_pc[br_alloc_tag[i]] <= op_in[i].vaddr;
          br_pred_taken[br_alloc_tag[i]] <= op_in[i].pred_taken;
          br_pred_addr[br_alloc_tag[i]] <= op_in[i].btb_addr;
          br_rat_ckpt[br_alloc_tag[i]] <= rat_after_slot[i];
          br_ras_ckpt[br_alloc_tag[i]] <= op_in[i].ras_ckpt;
          br_ghist[br_alloc_tag[i]] <= op_in[i].ghist;
        end
      end
    end
  end

`ifdef VERILATOR_COMPILE
  // 早期回復の回数(PRINT_FLUSH_RATIONのログ用).
  longint unsigned br_early_kill_count;
  always_ff @(posedge clock) begin
    if (reset) br_early_kill_count <= 0;
    else if (br_kill_now) br_early_kill_count <= br_early_kill_count + 1;
  end
`endif

  // --------------------------------------------------------------------------------------------------
  // minstret, generation
  // --------------------------------------------------------------------------------------------------
  always_ff @(posedge clock) begin
    if (reset) begin
      lrsc_lock <= '{default: 0};

      // invalidate_l1_cache
      invalidate_l1cache <= 0;

      // generationの更新
      generation <= 0;

      //　op_outの出力
      op_out <= '{default: 0};
    end else if (flush_al) begin
      //lrsc
      lrsc_lock <= lrsc_lock_next;

      // invalidate_l1_cache
      invalidate_l1cache <= 0;

      // generationの更新
      generation <= generation + 1;

      //　op_outの出力
      op_out <= '{default: 0};
    end else begin
      // lrsc
      lrsc_lock <= lrsc_lock_next;

      // invalidate_l1_cache
      invalidate_l1cache <= invalidate_l1cache_next;

      // generationの更新
      generation <= generation;

      //　op_outの出力
      op_out <= op_out_next;
    end
  end

  // minstretの初期化はcsrrfで行うため問題ない
  always_comb begin
    csr_port.minstret_w = '{en: 1, data: csr_port.minstret_rdata + XLEN'(num_of_used_al)};
  end

`ifdef VERILATOR_COMPILE
`ifdef PRINT_FLUSH_RATION
  // --------------------------------------------------------------------------
  // 10M卒業命令ごとのflush発生源ログ
  // --------------------------------------------------------------------------
  localparam logic [XLEN-1:0] FLUSH_RATIO_INTERVAL = XLEN'(1_000_000);

  int flush_ratio_log;
  int flush_ratio_log_status;
  logic [XLEN-1:0] flush_ratio_retired_counter;
  logic [XLEN-1:0] flush_reason_counter[NUM_OF_FLUSH_REASONS];
  logic [XLEN-1:0] flush_ratio_interval_index;
  longint unsigned br_early_kill_count_at_print = 0;

  function automatic string flush_reason_name(input flush_reason_e reason);
    case (reason)
      FLUSH_INTERRUPT_S:            return "interrupt_s_mode";
      FLUSH_INTERRUPT_M:            return "interrupt_m_mode";
      FLUSH_EXCEPTION_S:            return "exception_s_mode";
      FLUSH_EXCEPTION_M:            return "exception_m_mode";
      FLUSH_RAW_HAZARD_IN_MEM_ADDR: return "raw_hazard_in_mem_addr";
      FLUSH_FENCE_I:                return "fence_i";
      FLUSH_MISPREDICTION:          return "misprediction";
      FLUSH_CSR:                    return "csr_with_flush";
      FLUSH_MRET:                   return "mret";
      FLUSH_SRET:                   return "sret";
      FLUSH_SFENCE_VMA:             return "sfence_vma";
      default:                      return "none";
    endcase
  endfunction

  initial begin
    flush_ratio_log_status = $system("mkdir -p ./log");
    flush_ratio_log = $fopen("./log/flush_ratio_log.txt", "w");
    if (flush_ratio_log == 0) begin
      $display("[ERROR][Renamer.sv] failed to open ./log/flush_ratio_log.txt");
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      flush_ratio_retired_counter <= '0;
      flush_reason_counter <= '{default: '0};
      flush_ratio_interval_index <= '0;
    end else begin
      automatic
      logic [XLEN-1:0]
      retired_after_this_cycle = flush_ratio_retired_counter + XLEN'(num_of_used_al);
      automatic
      logic
      flush_happened = flush_from_renamer_next.valid && (flush_reason != FLUSH_REASON_NONE);

      if (retired_after_this_cycle >= FLUSH_RATIO_INTERVAL) begin
        automatic logic [XLEN-1:0] total_flushes = '0;

        $fdisplay(flush_ratio_log, "============================================================");
        $fdisplay(flush_ratio_log, "[FLUSH_RATIO] interval=%0d retired_in_interval=%0d",
                  flush_ratio_interval_index + 1, retired_after_this_cycle);
        for (int unsigned i = 0; i < NUM_OF_FLUSH_REASONS; i++) begin
          automatic
          logic [XLEN-1:0]
          count =
              flush_reason_counter[i] + XLEN'(flush_happened && (flush_reason == flush_reason_e'(i)));
          $fdisplay(flush_ratio_log, "  %-32s count=%0d", flush_reason_name(flush_reason_e'(i)),
                    count);
          total_flushes += count;
        end
        $fdisplay(flush_ratio_log, "  %-32s count=%0d", "total", total_flushes);
        // [2026-12-07] 分岐マスク方式で実行時に回復した予測ミス(全体flushではない).
        $fdisplay(flush_ratio_log, "  %-32s count=%0d", "branch_early_recovery",
                  br_early_kill_count + longint'(br_kill_now) - br_early_kill_count_at_print);
        br_early_kill_count_at_print <= br_early_kill_count + longint'(br_kill_now);
        $fflush(flush_ratio_log);

        // 最大卒業幅の都合で区間は10M命令を数命令だけ越える場合がある.
        // 表示した区間に当該サイクルのflushを含め,次区間は0から数え直す.
        flush_ratio_retired_counter <= '0;
        flush_reason_counter <= '{default: '0};
        flush_ratio_interval_index <= flush_ratio_interval_index + 1;
      end else begin
        flush_ratio_retired_counter <= retired_after_this_cycle;
        if (flush_happened) begin
          flush_reason_counter[flush_reason] <= flush_reason_counter[flush_reason] + 1;
        end
      end
    end
  end
`endif
`endif  // VERILATOR_COMPILE



  // ------------------------------------------------------------
  // debug dump
  // ------------------------------------------------------------
`ifdef VERILATOR_COMPILE
  task automatic dump_al_meta_one(input int unsigned idx, input al_meta_t x);
    $display(
        "  al_meta_heads[%0d] {op_vaddr:0x%0h, opcode:%s, has_rd:%0d, logical_rd:%0d, physical_rd:%0d, prev_physical_rd:%0d, pred_taken:%0d, pred_taken_addr:0x%0h, is_page_fault_instr:%0d, is_access_fault_instr:%0d, raw_op:0x%08h}",
        idx, x.op_vaddr, x.opcode.name(), x.has_rd, x.logical_rd, x.physical_rd,
        x.previous_physical_rd, x.pred_taken, x.pred_taken_addr, x.is_page_fault_instr,
        x.is_access_fault_instr, x.raw_op);
  endtask

  task automatic dump_al_result_one(input int unsigned idx, input al_result_t x);
    $display(
        "  al_result_heads[%0d] {actual_taken:%0d, actual_taken_addr:0x%0h, ldst_target_paddr:0x%0h, is_page_fault_ldst:%0d, is_access_fault_ldst:%0d, target_address_misalignment:%0d}",
        idx, x.actual_taken, x.actual_taken_addr, x.ldst_target_paddr,
        x.is_page_fault_ldst, x.is_access_fault_ldst, x.target_address_misalignment);
`ifdef DEBUG_EN
    $display("    ldst_target_vaddr:0x%0h", x.ldst_target_vaddr);
`endif
  endtask

  task automatic dump_al_all();
    $display("============================================================");
    $display("[AL DUMP] time=%0t", $time);
    $display("  al_rp=%0d  al_wp=%0d  noei_al=%0d", al_rp, al_wp, noei_al);
    $display("  al_rp_next=%0d  al_wp_next=%0d  noei_al_next=%0d", al_rp_next, al_wp_next,
             noei_al_next);
    $display("  al_heads_valid=%p", al_heads_valid);
    $display("  al_heads_al_bank_idx=%p", al_heads_al_bank_idx);

    for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
      $display("------------------------------------------------------------");
      $display("head[%0d]: valid=%0d bank_idx=%0d", i, al_heads_valid[i], al_heads_al_bank_idx[i]);
      dump_al_meta_one(i, al_meta_heads[i]);
      dump_al_result_one(i, al_result_heads[i]);
    end

    $display("------------------------------------------------------------");
    for (int unsigned bank = 0; bank < NUM_OF_AL_BANK; bank++) begin
      $display("bank[%0d] done=%p", bank, al_done[bank]);
      $display("bank[%0d] amo_ld_done=%p", bank, al_amo_ld_done[bank]);
      $display("bank[%0d] fencei_sig_made=%p", bank, al_fencei_sig_made[bank]);
      $display("bank[%0d] raw_hazard=%p", bank, al_raw_hazard[bank]);
    end
    $display("============================================================");
  endtask

  int unsigned debug_counter;
  always_ff @(posedge clock) begin
    if (reset) begin
      debug_counter <= 0;
    end else begin
      debug_counter <= debug_counter + 1;

      // debug_counter が 1000000 に到達するサイクルで表示したいなら 999999 を見る
      // if (debug_counter == 1299999) begin
      //   $display("debug_counter=%0d", debug_counter + 1);
      //   dump_al_all();
      // end
    end
  end


  // always_ff @(posedge clock) begin
  //   if (reset) begin
  //     // 何もしない
  //   end else begin
  //     for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
  //       if (op_in[i].valid && op_in[i].vaddr == 39'h3ffffff148) begin
  //         $display("\n[LOG][Renamer.sv] hit op_in[%0d] at time=%0t", i, $time);
  //         dump_decoded_op(op_in[i]);
  //       end
  //     end
  //   end
  // end


  // 一つでも命令がコミットした場合はledをオンにする.
  // `ifdef VIVADO_COMPILE
  //   always_ff @(posedge clock) begin
  //     if (reset) begin
  //       white_led <= 0;
  //     end else begin
  //       if (num_of_used_al) begin
  //         white_led <= 1;
  //       end
  //     end
  //   end
  // `endif


  // (* mark_debug="true" *) logic dbg_flush_valid;
  // (* mark_debug="true" *) logic [38:0] dbg_flush_addr;
  // (* mark_debug="true" *) logic [3:0] dbg_commit_type0;
  // (* mark_debug="true" *) logic dbg_exception_valid0;
  // (* mark_debug="true" *) logic [3:0] dbg_exception_cause0;
  // (* mark_debug="true" *) logic [38:0] dbg_al_op_vaddr0;
  // (* mark_debug="true" *) opcode_t dbg_al_opcode0;
  // (* mark_debug="true" *) logic [63:0] dbg_mtvec;
  // (* mark_debug="true" *) logic [63:0] dbg_stvec;
  // (* mark_debug="true" *) logic [63:0] dbg_mepc;
  // (* mark_debug="true" *) logic [63:0] dbg_sepc;

  // assign dbg_flush_valid      = flush_from_renamer.valid;
  // assign dbg_flush_addr       = flush_from_renamer.addr;
  // assign dbg_commit_type0     = commit_type[0];
  // assign dbg_exception_valid0 = exception_info[0].valid;
  // assign dbg_exception_cause0 = exception_info[0].cause[3:0];
  // assign dbg_al_op_vaddr0     = al_meta_heads[0].op_vaddr;
  // assign dbg_al_opcode0       = al_meta_heads[0].opcode;
  // assign dbg_mtvec            = csr_port.mtvec_rdata.as_uint;
  // assign dbg_stvec            = csr_port.stvec_rdata.as_uint;
  // assign dbg_mepc             = csr_port.mepc_rdata.as_uint;
  // assign dbg_sepc             = csr_port.sepc_rdata.as_uint;


  task automatic dump_vuop_result(input vuop_result_t r);
    begin
      $display("========== VUOP_RESULT DUMP ==========");

      $display("  valid              = %0b", r.valid);
      $display("  opcode             = %0d / 0x%0h", r.opcode, r.opcode);
      $display("  op_addr            = 0x%0h", r.op_addr);

      $display("  rd_exist           = %0b", r.rd_exist);
      $display("  rd                 = %0d", r.rd);
      $display("  rd_val             = 0x%0h", r.rd_val);

      $display("  al_idx             = %0d", r.al_idx);

      $display("  actual_taken       = %0b", r.actual_taken);
      $display("  actual_taken_addr  = 0x%0h", r.actual_taken_addr);

      $display("  ldst_target_paddr  = 0x%0h", r.ldst_target_paddr);
`ifdef DEBUG_EN
      $display("  ldst_target_vaddr  = 0x%0h", r.ldst_target_vaddr);
`endif

      $display("  is_page_fault      = %0b", r.is_page_fault);
      $display("  is_access_fault    = %0b", r.is_access_fault);

      $display("======================================");
    end
  endtask
`endif  // VERILATOR_COMPILE

  // ------------------------------------------------------------
  // realtime renamer dump
  // 100 cycleごとに ./log/realtime_renamer.log を上書き作成する
  // ------------------------------------------------------------
  // `ifdef VERILATOR_COMPILE

  //   localparam int unsigned REALTIME_RENAMER_DUMP_PERIOD = 1000;

  //   longint unsigned realtime_renamer_cycle;
  //   int realtime_renamer_fp;

  //   task automatic realtime_renamer_dump_al_meta(input int unsigned fp, input int unsigned head_i,
  //                                                input al_meta_t x);
  //     $fdisplay(fp, "    META: op_vaddr=0x%010h opcode=%s raw_op=0x%08h", x.op_vaddr,
  //               x.opcode.name(), x.raw_op);
  //     $fdisplay(fp, "          has_rd=%0d logical_rd=%0d physical_rd=%0d prev_physical_rd=%0d",
  //               x.has_rd, x.logical_rd, x.physical_rd, x.previous_physical_rd);
  //     $fdisplay(fp, "          has_rs1=%0d logical_rs1=%0d physical_rs1=%0d", x.has_rs1,
  //               x.logical_rs1, x.physical_rs1);
  //     $fdisplay(fp, "          has_rs2=%0d logical_rs2=%0d physical_rs2=%0d", x.has_rs2,
  //               x.logical_rs2, x.physical_rs2);
  //     $fdisplay(fp, "          pred_taken=%0d pred_taken_addr=0x%010h instr_pf=%0d instr_af=%0d",
  //               x.pred_taken, x.pred_taken_addr, x.is_page_fault_instr, x.is_access_fault_instr);
  //   endtask

  //   task automatic realtime_renamer_dump_al_result(input int unsigned fp, input int unsigned head_i,
  //                                                  input al_result_t x);
  //     $fdisplay(fp, "    RESULT: actual_taken=%0d actual_taken_addr=0x%010h rd_val=0x%016h",
  //               x.actual_taken, x.actual_taken_addr, x.rd_val);
  //     $fdisplay(fp, "            ldst_vaddr=0x%010h ldst_paddr=0x%010h", x.ldst_target_vaddr,
  //               x.ldst_target_paddr);
  //     $fdisplay(fp, "            ldst_pf=%0d ldst_af=%0d misalign=%0d", x.is_page_fault_ldst,
  //               x.is_access_fault_ldst, x.target_address_misalignment);
  //   endtask

  //   task automatic realtime_renamer_dump_file(input longint unsigned cyc);
  //     realtime_renamer_fp = $fopen("./log/realtime_renamer.log", "w");

  //     if (realtime_renamer_fp == 0) begin
  //       $display("[REALTIME_RENAMER_DUMP][ERROR] cannot open ./log/realtime_renamer.log");
  //     end else begin
  //       $fdisplay(realtime_renamer_fp,
  //                 "============================================================");
  //       $fdisplay(realtime_renamer_fp, "[REALTIME_RENAMER_DUMP] time=%0t cycle=%0d generation=0x%08h",
  //                 $time, cyc, generation);
  //       $fdisplay(realtime_renamer_fp,
  //                 "------------------------------------------------------------");

  //       $fdisplay(realtime_renamer_fp, "rp/wp/noei: al_rp=%0d al_wp=%0d noei_al=%0d", al_rp, al_wp,
  //                 noei_al);
  //       $fdisplay(realtime_renamer_fp, "next      : al_rp_next=%0d al_wp_next=%0d noei_al_next=%0d",
  //                 al_rp_next, al_wp_next, noei_al_next);
  //       $fdisplay(realtime_renamer_fp, "new/used  : num_of_new_al=%0d num_of_used_al=%0d",
  //                 num_of_new_al, num_of_used_al);

  //       $fdisplay(
  //           realtime_renamer_fp,
  //           "stall/flush: stall_in=%0d stall_out=%0d flush_al=%0d flush_from_renamer.valid=%0d addr=0x%010h",
  //           stall_in, stall_out, flush_al, flush_from_renamer.valid, flush_from_renamer.addr);

  //       $fdisplay(
  //           realtime_renamer_fp,
  //           "cache/tlb: invalidate_l1cache=%0d invalidate_l1cache_next=%0d invalidate_l1cache_done=%0d flush_tlb=%0d",
  //           invalidate_l1cache, invalidate_l1cache_next, invalidate_l1cache_done, flush_tlb);

  //       $fdisplay(realtime_renamer_fp, "pending: is_pending=%0d is_pending_next=%0d", is_pending,
  //                 is_pending_next);

  //       $fdisplay(realtime_renamer_fp, "");
  //       $fdisplay(realtime_renamer_fp, "==================== AL HEADS ====================");

  //       for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
  //         automatic logic [AL_IDX_WIDTH-1:0] head_al_idx;
  //         automatic logic [AL_BANK_IDX_WIDTH-1:0] head_bank;
  //         automatic logic [AL_INBANK_IDX_WIDTH-1:0] head_inbank;

  //         head_bank   = al_heads_al_bank_idx[i];
  //         head_inbank = al_heads_al_inbank_idx[i];
  //         head_al_idx = {head_inbank, head_bank};

  //         $fdisplay(realtime_renamer_fp,
  //                   "------------------------------------------------------------");
  //         $fdisplay(realtime_renamer_fp,
  //                   "HEAD[%0d]: valid=%0d al_idx=%0d bank=%0d inbank=%0d commit_type=%s", i,
  //                   al_heads_valid[i], head_al_idx, head_bank, head_inbank, commit_type[i].name());

  //         $fdisplay(realtime_renamer_fp,
  //                   "         done=%0d amo_ld_done=%0d fencei_sig_made=%0d raw_hazard=%0d",
  //                   al_done[head_bank][head_inbank], al_amo_ld_done[head_bank][head_inbank],
  //                   al_fencei_sig_made[head_bank][head_inbank],
  //                   al_raw_hazard[head_bank][head_inbank]);

  //         realtime_renamer_dump_al_meta(realtime_renamer_fp, i, al_meta_heads[i]);
  //         realtime_renamer_dump_al_result(realtime_renamer_fp, i, al_result_heads[i]);

  //         $fdisplay(realtime_renamer_fp, "    exception_info: valid=%0d cause=%0d tval=0x%016h",
  //                   exception_info[i].valid, exception_info[i].cause, exception_info[i].tval);
  //       end

  //       $fdisplay(realtime_renamer_fp, "");
  //       $fdisplay(realtime_renamer_fp, "==================== AL STATUS ARRAYS ====================");

  //       for (int unsigned bank = 0; bank < NUM_OF_AL_BANK; bank++) begin
  //         $fwrite(realtime_renamer_fp, "bank[%0d] al_done             : ", bank);
  //         for (int unsigned idx = 0; idx < AL_BANK_SIZE; idx++) begin
  //           $fwrite(realtime_renamer_fp, "%0d", al_done[bank][idx]);
  //         end
  //         $fdisplay(realtime_renamer_fp, "");

  //         $fwrite(realtime_renamer_fp, "bank[%0d] al_amo_ld_done      : ", bank);
  //         for (int unsigned idx = 0; idx < AL_BANK_SIZE; idx++) begin
  //           $fwrite(realtime_renamer_fp, "%0d", al_amo_ld_done[bank][idx]);
  //         end
  //         $fdisplay(realtime_renamer_fp, "");

  //         $fwrite(realtime_renamer_fp, "bank[%0d] al_fencei_sig_made  : ", bank);
  //         for (int unsigned idx = 0; idx < AL_BANK_SIZE; idx++) begin
  //           $fwrite(realtime_renamer_fp, "%0d", al_fencei_sig_made[bank][idx]);
  //         end
  //         $fdisplay(realtime_renamer_fp, "");

  //         $fwrite(realtime_renamer_fp, "bank[%0d] al_raw_hazard       : ", bank);
  //         for (int unsigned idx = 0; idx < AL_BANK_SIZE; idx++) begin
  //           $fwrite(realtime_renamer_fp, "%0d", al_raw_hazard[bank][idx]);
  //         end
  //         $fdisplay(realtime_renamer_fp, "");
  //       end

  //       $fdisplay(realtime_renamer_fp, "");
  //       $fdisplay(realtime_renamer_fp, "==================== AL UPDATE SIGNALS ====================");

  //       for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
  //         $fdisplay(
  //             realtime_renamer_fp,
  //             "feedback[%0d]: valid=%0d opcode=%s al_idx=%0d op_addr=0x%010h rd=%0d rd_val=0x%016h",
  //             i, feedback_op[i].valid, feedback_op[i].opcode.name(), feedback_op[i].al_idx,
  //             feedback_op[i].op_addr, feedback_op[i].rd, feedback_op[i].rd_val);

  //         $fdisplay(
  //             realtime_renamer_fp, "  al_done_new_from_feedback: valid=%0d bank=%0d inbank=%0d",
  //             al_done_new_from_op_feedback[i].valid, al_done_new_from_op_feedback[i].al_bank_idx,
  //             al_done_new_from_op_feedback[i].al_inbank_idx);

  //         $fdisplay(realtime_renamer_fp, "  al_result_w: en=%0d idx=%0d", al_result_w_en[i],
  //                   al_result_w_idx[i]);
  //       end

  //       $fdisplay(realtime_renamer_fp, "fence_i_done_update: valid=%0d bank=%0d inbank=%0d",
  //                 al_done_new_from_fence_i.valid, al_done_new_from_fence_i.al_bank_idx,
  //                 al_done_new_from_fence_i.al_inbank_idx);

  //       $fdisplay(realtime_renamer_fp, "fencei_sig_made_new: valid=%0d bank=%0d inbank=%0d",
  //                 al_fencei_sig_made_new.valid, al_fencei_sig_made_new.al_bank_idx,
  //                 al_fencei_sig_made_new.al_inbank_idx);

  //       $fdisplay(realtime_renamer_fp, "raw_hazard_new: valid=%0d bank=%0d inbank=%0d",
  //                 al_raw_hazard_new.valid, al_raw_hazard_new.al_bank_idx,
  //                 al_raw_hazard_new.al_inbank_idx);

  //       $fdisplay(realtime_renamer_fp, "");
  //       $fdisplay(realtime_renamer_fp, "==================== DELETE SIGNALS ====================");

  //       for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
  //         $fdisplay(
  //             realtime_renamer_fp,
  //             "del[%0d]: done(valid=%0d bank=%0d inbank=%0d) amo(valid=%0d bank=%0d inbank=%0d) fencei(valid=%0d bank=%0d inbank=%0d) raw(valid=%0d bank=%0d inbank=%0d)",
  //             i, al_done_del[i].valid, al_done_del[i].al_bank_idx, al_done_del[i].al_inbank_idx,
  //             al_amo_ld_done_del[i].valid, al_amo_ld_done_del[i].al_bank_idx,
  //             al_amo_ld_done_del[i].al_inbank_idx, al_fencei_sig_made_del[i].valid,
  //             al_fencei_sig_made_del[i].al_bank_idx, al_fencei_sig_made_del[i].al_inbank_idx,
  //             al_raw_hazard_del[i].valid, al_raw_hazard_del[i].al_bank_idx,
  //             al_raw_hazard_del[i].al_inbank_idx);
  //       end

  //       $fdisplay(realtime_renamer_fp,
  //                 "============================================================");
  //       $fflush(realtime_renamer_fp);
  //       $fclose(realtime_renamer_fp);
  //     end
  //   endtask

  //   always @(posedge clock) begin
  //     if (reset) begin
  //       realtime_renamer_cycle <= 0;
  //     end else begin
  //       realtime_renamer_cycle <= realtime_renamer_cycle + 1;

  //       if (((realtime_renamer_cycle + 1) % 64'(REALTIME_RENAMER_DUMP_PERIOD)) == 0) begin
  //         realtime_renamer_dump_file(realtime_renamer_cycle + 1);
  //       end
  //     end
  //   end

  // `endif

endmodule
