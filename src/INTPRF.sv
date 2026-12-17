`timescale 1ns / 1ps
// INT Physical Register Files
// p0だけは書きこみされても常に0.
//
// opを5個同時に処理しなければ行けないので,分散メモリ.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module INTPRF
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,

    input vuop_front_t op_in_ari[NUM_OF_ARI_ISSUE],
    input vuop_front_t op_in_div_cur[NUM_OF_DIV_ISSUE],
    input vuop_front_t op_in_ld_cur[NUM_OF_LD_ISSUE],
    input vuop_front_t op_in_st_amo_cur[NUM_OF_ST_AMO_ISSUE],
    input vuop_front_t op_in_csr_cur[NUM_OF_CSR_ISSUE],

    output vuop_back_t op_out_ari[NUM_OF_ARI_ISSUE],
    output vuop_back_t op_out_div[NUM_OF_DIV_ISSUE],
    output vuop_back_t op_out_ld[NUM_OF_LD_ISSUE],
    output vuop_back_t op_out_st_amo[NUM_OF_ST_AMO_ISSUE],
    output vuop_back_t op_out_csr[NUM_OF_CSR_ISSUE],

    // 結果のフィードバック.これで更新する.
    input vuop_result_t op_feedback[NUM_OF_RESULT_FEEDBACKS],

    // ALU結果のバイパス.
    // IIQはALU命令を発行した直後に後続を発行する(早期wakeup)ため,
    // 後続がPRFを読む時点ではまだ結果が書き込まれていない.
    // bypass_ari_now : ALUの出力レジスタ(発行から3サイクル目). 1サイクル後に発行された後続が使う.
    // bypass_ari_prev: その1段後(result_op2,PRF書き込みと同じサイクル). 2サイクル後に発行された後続が使う.
    input vuop_result_t bypass_ari_now [NUM_OF_ARI_EXE],
    input vuop_result_t bypass_ari_prev[NUM_OF_ARI_EXE],

    input logic stall_in_from_ldst,
    input logic stall_in_from_csr,
    input logic stall_in_from_div,

    output logic stall_out_ldst,
    output logic stall_out_csr,
    output logic stall_out_div,

    // [2026-12-09] F/D拡張: FSW/FSDのストアデータ(rs2がFPのタグ)はFPRFから読む.
    // FPRFの読み出しポートを,st/amoのrs2の読み出しと同じタイミング・番号で動かす.
    output logic st_rs2_r_en[NUM_OF_ST_AMO_ISSUE],
    output logic [$clog2(NUM_OF_PHYREGS)-1:0] st_rs2_r_idx[NUM_OF_ST_AMO_ISSUE],
    input logic [XLEN-1:0] st_rs2_fp_val[NUM_OF_ST_AMO_ISSUE],

    input logic flush_in,

    // [2026-12-07] 分岐マスクの更新通知.
    input br_update_t br_update


);
  // [2026-12-07] 分岐マスクの適用.
  // このサイクルでkillされる命令を無効にし,解放されたタグをマスクから落とす.
  function automatic vuop_front_t br_filter(input vuop_front_t op, input br_update_t upd);
    // 戻り値. 適用後の命令.
    vuop_front_t r = op;
    if (br_killed(op.br_mask, upd)) r.valid = 0;
    r.br_mask = br_clear(op.br_mask, upd);
    return r;
  endfunction

  // ALU命令は保留バッファを持たないので,取り込む前にここで適用する.
  vuop_front_t op_in_ari_f[NUM_OF_ARI_ISSUE];
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_ARI_ISSUE; i++) begin
      op_in_ari_f[i] = br_filter(op_in_ari[i], br_update);
    end
  end

  // ---------------------------------------
  // stall_in_ldst用.
  // ---------------------------------------
  vuop_front_t op_in_ld[NUM_OF_LD_ISSUE];
  vuop_front_t op_in_st_amo[NUM_OF_ST_AMO_ISSUE];

  vuop_front_t op_in_ld_pending[NUM_OF_LD_ISSUE];
  vuop_front_t op_in_st_amo_pending[NUM_OF_ST_AMO_ISSUE];
  logic is_ldst_pending;

  vuop_front_t op_in_ld_pending_next[NUM_OF_LD_ISSUE];
  vuop_front_t op_in_st_amo_pending_next[NUM_OF_ST_AMO_ISSUE];
  logic is_ldst_pending_next;

  always_comb begin
    is_ldst_pending_next = is_ldst_pending;
    op_in_ld_pending_next = op_in_ld_pending;
    op_in_st_amo_pending_next = op_in_st_amo_pending;

    if (flush_in) begin
      op_in_ld             = '{default: 0};
      op_in_st_amo         = '{default: 0};
      is_ldst_pending_next = 0;
    end else if (stall_in_from_ldst && !is_ldst_pending) begin
      // 新たにstallした場合.
      op_in_ld_pending_next     = op_in_ld_cur;
      op_in_st_amo_pending_next = op_in_st_amo_cur;
      is_ldst_pending_next      = 1;

      op_in_ld                  = '{default: 0};
      op_in_st_amo              = '{default: 0};
    end else if (stall_in_from_ldst) begin
      // 継続でstallした場合.
      op_in_ld = '{default: 0};
      op_in_st_amo = '{default: 0};
    end else if (is_ldst_pending) begin
      // stall終了時.
      op_in_ld             = op_in_ld_pending;
      op_in_st_amo         = op_in_st_amo_pending;
      is_ldst_pending_next = 0;
    end else begin
      // 通常時.
      op_in_ld = op_in_ld_cur;
      op_in_st_amo = op_in_st_amo_cur;

    end

    // [2026-12-07] 分岐マスクの適用(出力と保留バッファの両方).
    for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) begin
      op_in_ld[i] = br_filter(op_in_ld[i], br_update);
      op_in_ld_pending_next[i] = br_filter(op_in_ld_pending_next[i], br_update);
    end
    for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) begin
      op_in_st_amo[i] = br_filter(op_in_st_amo[i], br_update);
      op_in_st_amo_pending_next[i] = br_filter(op_in_st_amo_pending_next[i], br_update);
    end
  end

  always_comb begin
    stall_out_ldst = stall_in_from_ldst;
  end


  // ---------------------------------------
  // stall_in_csr用.
  // ---------------------------------------
  vuop_front_t op_in_csr[NUM_OF_CSR_ISSUE];

  vuop_front_t op_in_csr_pending[NUM_OF_CSR_ISSUE];
  logic is_csr_pending;

  vuop_front_t op_in_csr_pending_next[NUM_OF_CSR_ISSUE];
  logic is_csr_pending_next;

  always_comb begin
    is_csr_pending_next = is_csr_pending;
    op_in_csr_pending_next = op_in_csr_pending;

    if (flush_in) begin
      op_in_csr           = '{default: 0};
      is_csr_pending_next = 0;
    end else if (stall_in_from_csr && !is_csr_pending) begin
      // 新たにstallした場合.
      op_in_csr_pending_next = op_in_csr_cur;
      is_csr_pending_next    = 1;

      op_in_csr              = '{default: 0};
    end else if (stall_in_from_csr) begin
      // 継続でstallした場合.
      op_in_csr = '{default: 0};
    end else if (is_csr_pending) begin
      // stall終了時.
      op_in_csr           = op_in_csr_pending;
      is_csr_pending_next = 0;
    end else begin
      // 通常時.
      op_in_csr = op_in_csr_cur;

    end

    // [2026-12-07] 分岐マスクの適用.
    for (int unsigned i = 0; i < NUM_OF_CSR_ISSUE; i++) begin
      op_in_csr[i] = br_filter(op_in_csr[i], br_update);
      op_in_csr_pending_next[i] = br_filter(op_in_csr_pending_next[i], br_update);
    end
  end

  always_comb begin
    stall_out_csr = stall_in_from_csr;
  end

  // -------------------------------------------------
  // stall_in_div
  // -------------------------------------------------
  vuop_front_t op_in_div[NUM_OF_DIV_ISSUE];

  vuop_front_t op_in_div_pending[NUM_OF_DIV_ISSUE];
  logic is_div_pending;

  vuop_front_t op_in_div_pending_next[NUM_OF_DIV_ISSUE];
  logic is_div_pending_next;

  always_comb begin
    is_div_pending_next = is_div_pending;
    op_in_div_pending_next = op_in_div_pending;

    if (flush_in) begin
      op_in_div           = '{default: 0};
      is_div_pending_next = 0;
    end else if (stall_in_from_div && !is_div_pending) begin
      // 新たにstallした場合.
      op_in_div_pending_next = op_in_div_cur;
      is_div_pending_next    = 1;
      op_in_div              = '{default: 0};
    end else if (stall_in_from_div) begin
      // 継続でstallした場合.
      op_in_div = '{default: 0};
    end else if (is_div_pending) begin
      // stall終了時.
      op_in_div           = op_in_div_pending;
      is_div_pending_next = 0;
    end else begin
      // 通常時.
      op_in_div = op_in_div_cur;

    end

    // [2026-12-07] 分岐マスクの適用.
    for (int unsigned i = 0; i < NUM_OF_DIV_ISSUE; i++) begin
      op_in_div[i] = br_filter(op_in_div[i], br_update);
      op_in_div_pending_next[i] = br_filter(op_in_div_pending_next[i], br_update);
    end
  end

  always_comb begin
    stall_out_div = stall_in_from_div;
  end



  // --------------------------------------------------
  //パラメータ
  // --------------------------------------------------
  // [2026-12-08] 面積削減のため,DIV(MUL含む)とCSRは専用の読み出しポートを持たず,ALUスロットのポートを借りる.
  // IIQが「ALU + DIV + CSR の発行数 <= NUM_OF_ARI_ISSUE」を保証し,ALU命令はスロット0から詰めて来るので,
  // DIVは後ろのスロット,CSRはその手前の空きスロットのポートを使えば衝突しない.
  // また,DIV/CSRはstallで保留されても読み直さず(ALUのポートが空いている保証が無いため),
  // 到着したサイクルに読んだ値を保持しておく.
  localparam int unsigned NUM_OF_PHYREG_READ_PORT = NUM_OF_ARI_ISSUE * 2 + NUM_OF_LD_ISSUE + NUM_OF_ST_AMO_ISSUE * 2;
  localparam int unsigned NUM_OF_PHYREG_WRITE_PORT = NUM_OF_RESULT_FEEDBACKS;
  // ldの読み出しポートの先頭番号.
  localparam int unsigned LD_PORT_BASE = NUM_OF_ARI_ISSUE * 2;
  // st/amoの読み出しポートの先頭番号.
  localparam int unsigned ST_AMO_PORT_BASE = NUM_OF_ARI_ISSUE * 2 + NUM_OF_LD_ISSUE;
  // ALUスロット番号のビット幅.
  localparam int unsigned ARI_SLOT_WIDTH = (NUM_OF_ARI_ISSUE > 1) ? $clog2(NUM_OF_ARI_ISSUE) : 1;

  // DIV/CSRのポート共有は,それぞれ1つずつ,かつALUスロットが足りることを前提にしている.
`ifdef VERILATOR_COMPILE
  initial begin
    if (NUM_OF_DIV_ISSUE != 1 || NUM_OF_CSR_ISSUE != 1 || NUM_OF_ARI_ISSUE < 1) begin
      $error("[INTPRF.sv] read port sharing assumes NUM_OF_DIV_ISSUE==1 and NUM_OF_CSR_ISSUE==1");
    end
  end
`endif  // VERILATOR_COMPILE

  // DIV i が読み出しに使うALUスロット(後ろから).
  function automatic int unsigned div_slot(input int unsigned i);
    return NUM_OF_ARI_ISSUE - 1 - i;
  endfunction


  // ------------------------------------------------------
  // PHYREG
  // ------------------------------------------------------
  logic phyreg_r_en[NUM_OF_PHYREG_READ_PORT];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] phyreg_r_ram_idx[NUM_OF_PHYREG_READ_PORT];
  logic [XLEN-1:0] phyreg_r_data[NUM_OF_PHYREG_READ_PORT];

  logic phyreg_w_en[NUM_OF_PHYREG_WRITE_PORT];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] phyreg_w_ram_idx[NUM_OF_PHYREG_WRITE_PORT];
  logic [XLEN-1:0] phyreg_w_data[NUM_OF_PHYREG_WRITE_PORT];
  logic [XLEN/8-1:0] phyreg_w_mask[NUM_OF_PHYREG_WRITE_PORT];



  // [2026-12-09] RAMには整数のレジスタ(タグの下位ビット)だけを持つ.
  // RAMに渡す読み出し/書き込みの番号.
  logic [INT_PHYREGS_IDX_WIDTH-1:0] phyreg_r_ram_idx_int[NUM_OF_PHYREG_READ_PORT];
  logic [INT_PHYREGS_IDX_WIDTH-1:0] phyreg_w_ram_idx_int[NUM_OF_PHYREG_WRITE_PORT];
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_PHYREG_READ_PORT; i++) begin
      phyreg_r_ram_idx_int[i] = phyreg_r_ram_idx[i][INT_PHYREGS_IDX_WIDTH-1:0];
    end
    for (int unsigned i = 0; i < NUM_OF_PHYREG_WRITE_PORT; i++) begin
      phyreg_w_ram_idx_int[i] = phyreg_w_ram_idx[i][INT_PHYREGS_IDX_WIDTH-1:0];
    end
    for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) begin
      st_rs2_r_en[i] = phyreg_r_en[ST_AMO_PORT_BASE+i*2+1];
      st_rs2_r_idx[i] = phyreg_r_ram_idx[ST_AMO_PORT_BASE+i*2+1];
    end
  end

  LVTRAM #(
      .RAM_WIDTH(XLEN),
      .RAM_DEPTH(NUM_OF_INT_PHYREGS),
      .NUM_OF_READ_PORT(NUM_OF_PHYREG_READ_PORT),
      .NUM_OF_WRITE_PORT(NUM_OF_PHYREG_WRITE_PORT),
      // ASIC向けではリセットしない(p0は読み出し側で0にするので,初期値0に依存しない).
      .ASIC_FF_RF_RESET(0)
  ) phyreg (
      .clock(clock),
      .reset(reset),
      .r_en(phyreg_r_en),
      .r_ram_idx(phyreg_r_ram_idx_int),
      .r_data(phyreg_r_data),
      .w_en(phyreg_w_en),
      .w_ram_idx(phyreg_w_ram_idx_int),
      .w_data(phyreg_w_data)
  );

  // -----------------------------------------------------
  // op_in_prev
  // -----------------------------------------------------
  vuop_front_t op_in_ari_prev[NUM_OF_ARI_ISSUE];
  vuop_front_t op_in_div_prev[NUM_OF_DIV_ISSUE];
  vuop_front_t op_in_ld_prev[NUM_OF_LD_ISSUE];
  vuop_front_t op_in_st_amo_prev[NUM_OF_ST_AMO_ISSUE];
  vuop_front_t op_in_csr_prev[NUM_OF_CSR_ISSUE];

  // [2026-12-08] 読み出しポート共有のための状態.
  // 前サイクルに到着したDIV命令が保留(pending)に入ったか. 1なら,このサイクルの読み出し結果を保存する.
  logic div_capture_q[NUM_OF_DIV_ISSUE];
  // op_in_div_prevが保留から再開した命令か. 1なら保存しておいた値を使う.
  logic div_prev_from_pending[NUM_OF_DIV_ISSUE];
  // 保留中のDIV命令のrs1の値(到着時に読んだもの).
  logic [XLEN-1:0] div_saved_rs1_val[NUM_OF_DIV_ISSUE];
  // 保留中のDIV命令のrs2の値(到着時に読んだもの).
  logic [XLEN-1:0] div_saved_rs2_val[NUM_OF_DIV_ISSUE];
  // 前サイクルに到着したCSR命令が保留に入ったか.
  logic csr_capture_q[NUM_OF_CSR_ISSUE];
  // op_in_csr_prevが保留から再開した命令か.
  logic csr_prev_from_pending[NUM_OF_CSR_ISSUE];
  // 保留中のCSR命令のrs1の値(到着時に読んだもの).
  logic [XLEN-1:0] csr_saved_rs1_val[NUM_OF_CSR_ISSUE];
  // このサイクルに到着したCSR命令が読み出しに使うALUスロット.
  logic [ARI_SLOT_WIDTH-1:0] csr_slot[NUM_OF_CSR_ISSUE];
  // 前サイクルに到着したCSR命令が読み出しに使ったALUスロット(読み出し結果はこのサイクルに出る).
  logic [ARI_SLOT_WIDTH-1:0] csr_slot_q[NUM_OF_CSR_ISSUE];


  // op_in_ari, op_in_div_cur, op_in_ld, op_in_st_amo, op_in_csr_cur
  // => phyreg_r_en, phyreg_r_ram_idx
  always_comb begin
    // 到着したDIV命令の数(CSRが使うスロットを決めるのに使う).
    automatic int unsigned num_div_arrival = 0;
    for (int unsigned i = 0; i < NUM_OF_ARI_ISSUE; i++) begin
      phyreg_r_en[i*2] = 1;
      phyreg_r_ram_idx[i*2] = op_in_ari[i].rs1;
      phyreg_r_en[i*2+1] = 1;
      phyreg_r_ram_idx[i*2+1] = op_in_ari[i].rs2;
    end
    // DIVは到着したサイクルに,後ろのALUスロットのポートで読む(保留からの再開時は読まない).
    for (int unsigned i = 0; i < NUM_OF_DIV_ISSUE; i++) begin
      if (op_in_div_cur[i].valid) begin
        phyreg_r_ram_idx[div_slot(i)*2] = op_in_div_cur[i].rs1;
        phyreg_r_ram_idx[div_slot(i)*2+1] = op_in_div_cur[i].rs2;
        num_div_arrival++;
      end
    end
    // CSRはDIVが使っていない,その手前のALUスロットのrs1側のポートで読む.
    for (int unsigned i = 0; i < NUM_OF_CSR_ISSUE; i++) begin
      csr_slot[i] = ARI_SLOT_WIDTH'(NUM_OF_ARI_ISSUE - 1 - num_div_arrival - i);
      if (op_in_csr_cur[i].valid) begin
        phyreg_r_ram_idx[csr_slot[i]*2] = op_in_csr_cur[i].rs1;
      end
    end
    for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) begin
      phyreg_r_en[LD_PORT_BASE+i] = 1;
      phyreg_r_ram_idx[LD_PORT_BASE+i] = op_in_ld[i].rs1;
    end
    for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) begin
      phyreg_r_en[ST_AMO_PORT_BASE+i*2] = 1;
      phyreg_r_ram_idx[ST_AMO_PORT_BASE+i*2] = op_in_st_amo[i].rs1;
      phyreg_r_en[ST_AMO_PORT_BASE+i*2+1] = 1;
      phyreg_r_ram_idx[ST_AMO_PORT_BASE+i*2+1] = op_in_st_amo[i].rs2;
    end
  end

  // ALU結果のバイパス. 新しい方(bypass_ari_now)を優先する. p0は常に0なので転送しない.
  // exist  : そのオペランドを使う命令なら1.
  // rs     : オペランドの物理レジスタ番号.
  // prf_val: PRFから読み出した値. 一致する転送元が無ければこれを返す.
  // now    : ALUの出力レジスタ(result_op_ari).
  // prev   : nowの1段後(result_op2のALU分).
  function automatic logic [XLEN-1:0] forward_val(
      input logic exist, input logic [$clog2(NUM_OF_PHYREGS)-1:0] rs,
      input logic [XLEN-1:0] prf_val, input vuop_result_t now[NUM_OF_ARI_EXE],
      input vuop_result_t prev[NUM_OF_ARI_EXE]);
    // 戻り値. 転送後のオペランドの値.
    // p0は書き込まれないので常に0を返す(PRFの初期値0に依存しないため).
    logic [XLEN-1:0] val = (rs == 0) ? '0 : prf_val;
    if (exist && rs != 0) begin
      for (int unsigned i = 0; i < NUM_OF_ARI_EXE; i++) begin
        if (prev[i].valid && prev[i].rd_exist && prev[i].rd == rs) begin
          val = prev[i].rd_val;
        end
      end
      for (int unsigned i = 0; i < NUM_OF_ARI_EXE; i++) begin
        if (now[i].valid && now[i].rd_exist && now[i].rd == rs) begin
          val = now[i].rd_val;
        end
      end
    end
    return val;
  endfunction

  // phyreg_r_data
  // => op_out
  always_comb begin
    // => op_out_ari
    for (int unsigned i = 0; i < NUM_OF_ARI_ISSUE; i++) begin
      op_out_ari[i] = '{
          valid: op_in_ari_prev[i].valid && !br_killed(op_in_ari_prev[i].br_mask, br_update),
          opcode: op_in_ari_prev[i].opcode,
          op_addr: op_in_ari_prev[i].op_addr,
          rs1_exist: op_in_ari_prev[i].rs1_exist,
          rs2_exist: op_in_ari_prev[i].rs2_exist,
          rd_exist: op_in_ari_prev[i].rd_exist,
          rs1: op_in_ari_prev[i].rs1,
          rs2: op_in_ari_prev[i].rs2,
          rd: op_in_ari_prev[i].rd,
          rs1_val: forward_val(op_in_ari_prev[i].rs1_exist, op_in_ari_prev[i].rs1, phyreg_r_data[i*2], bypass_ari_now, bypass_ari_prev),
          rs2_val: forward_val(op_in_ari_prev[i].rs2_exist, op_in_ari_prev[i].rs2, phyreg_r_data[i*2+1], bypass_ari_now, bypass_ari_prev),
          imm: op_in_ari_prev[i].imm,
          al_idx: op_in_ari_prev[i].al_idx,
          actual_taken: 0,
          actual_taken_addr: 0,
          br_mask: br_clear(op_in_ari_prev[i].br_mask, br_update),
          is_br: op_in_ari_prev[i].is_br,
          br_tag: op_in_ari_prev[i].br_tag
      };
    end
    for (int unsigned i = 0; i < NUM_OF_DIV_ISSUE; i++) begin
      op_out_div[i] = '{
          valid: op_in_div_prev[i].valid && !br_killed(op_in_div_prev[i].br_mask, br_update),
          opcode: op_in_div_prev[i].opcode,
          op_addr: op_in_div_prev[i].op_addr,
          rs1_exist: op_in_div_prev[i].rs1_exist,
          rs2_exist: op_in_div_prev[i].rs2_exist,
          rd_exist: op_in_div_prev[i].rd_exist,
          rs1: op_in_div_prev[i].rs1,
          rs2: op_in_div_prev[i].rs2,
          rd: op_in_div_prev[i].rd,
          rs1_val: div_prev_from_pending[i] ? div_saved_rs1_val[i] :
                   forward_val(op_in_div_prev[i].rs1_exist, op_in_div_prev[i].rs1, phyreg_r_data[div_slot(i)*2], bypass_ari_now, bypass_ari_prev),
          rs2_val: div_prev_from_pending[i] ? div_saved_rs2_val[i] :
                   forward_val(op_in_div_prev[i].rs2_exist, op_in_div_prev[i].rs2, phyreg_r_data[div_slot(i)*2+1], bypass_ari_now, bypass_ari_prev),
          imm: op_in_div_prev[i].imm,
          al_idx: op_in_div_prev[i].al_idx,
          actual_taken: 0,
          actual_taken_addr: 0,
          br_mask: br_clear(op_in_div_prev[i].br_mask, br_update),
          is_br: op_in_div_prev[i].is_br,
          br_tag: op_in_div_prev[i].br_tag
      };
    end
    // => op_out_ld
    for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) begin
      op_out_ld[i] = '{
          valid: op_in_ld_prev[i].valid && !br_killed(op_in_ld_prev[i].br_mask, br_update),
          opcode: op_in_ld_prev[i].opcode,
          op_addr: op_in_ld_prev[i].op_addr,
          rs1_exist: op_in_ld_prev[i].rs1_exist,
          rs2_exist: op_in_ld_prev[i].rs2_exist,
          rd_exist: op_in_ld_prev[i].rd_exist,
          rs1: op_in_ld_prev[i].rs1,
          rs2: op_in_ld_prev[i].rs2,
          rd: op_in_ld_prev[i].rd,
          rs1_val: forward_val(op_in_ld_prev[i].rs1_exist, op_in_ld_prev[i].rs1, phyreg_r_data[LD_PORT_BASE+i], bypass_ari_now, bypass_ari_prev),
          rs2_val: 0,
          imm: op_in_ld_prev[i].imm,
          al_idx: op_in_ld_prev[i].al_idx,
          actual_taken: 0,
          actual_taken_addr: 0,
          br_mask: br_clear(op_in_ld_prev[i].br_mask, br_update),
          is_br: op_in_ld_prev[i].is_br,
          br_tag: op_in_ld_prev[i].br_tag
      };
    end
    // => op_st_amo
    for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) begin
      op_out_st_amo[i] = '{
          valid: op_in_st_amo_prev[i].valid && !br_killed(op_in_st_amo_prev[i].br_mask, br_update),
          opcode: op_in_st_amo_prev[i].opcode,
          op_addr: op_in_st_amo_prev[i].op_addr,
          rs1_exist: op_in_st_amo_prev[i].rs1_exist,
          rs2_exist: op_in_st_amo_prev[i].rs2_exist,
          rd_exist: op_in_st_amo_prev[i].rd_exist,
          rs1: op_in_st_amo_prev[i].rs1,
          rs2: op_in_st_amo_prev[i].rs2,
          rd: op_in_st_amo_prev[i].rd,
          rs1_val: forward_val(op_in_st_amo_prev[i].rs1_exist, op_in_st_amo_prev[i].rs1, phyreg_r_data[ST_AMO_PORT_BASE+i*2], bypass_ari_now, bypass_ari_prev),
          // [2026-12-09] rs2がFPのタグ(FSW/FSD)ならFPRFの値を使う.
          rs2_val: is_fp_tag(op_in_st_amo_prev[i].rs2) ? st_rs2_fp_val[i] :
                   forward_val(op_in_st_amo_prev[i].rs2_exist, op_in_st_amo_prev[i].rs2, phyreg_r_data[ST_AMO_PORT_BASE+i*2+1], bypass_ari_now, bypass_ari_prev),
          imm: op_in_st_amo_prev[i].imm,
          al_idx: op_in_st_amo_prev[i].al_idx,
          actual_taken: 0,
          actual_taken_addr: 0,
          br_mask: br_clear(op_in_st_amo_prev[i].br_mask, br_update),
          is_br: op_in_st_amo_prev[i].is_br,
          br_tag: op_in_st_amo_prev[i].br_tag
      };
    end

    // => op_out_csr
    for (int unsigned i = 0; i < NUM_OF_CSR_ISSUE; i++) begin
      op_out_csr[i] = '{
          valid: op_in_csr_prev[i].valid && !br_killed(op_in_csr_prev[i].br_mask, br_update),
          opcode: op_in_csr_prev[i].opcode,
          op_addr: op_in_csr_prev[i].op_addr,
          rs1_exist: op_in_csr_prev[i].rs1_exist,
          rs2_exist: op_in_csr_prev[i].rs2_exist,
          rd_exist: op_in_csr_prev[i].rd_exist,
          rs1: op_in_csr_prev[i].rs1,
          rs2: op_in_csr_prev[i].rs2,
          rd: op_in_csr_prev[i].rd,
          rs1_val: csr_prev_from_pending[i] ? csr_saved_rs1_val[i] :
                   forward_val(op_in_csr_prev[i].rs1_exist, op_in_csr_prev[i].rs1, phyreg_r_data[csr_slot_q[i]*2], bypass_ari_now, bypass_ari_prev),
          rs2_val: 0,
          imm: op_in_csr_prev[i].imm,
          al_idx: op_in_csr_prev[i].al_idx,
          actual_taken: 0,
          actual_taken_addr: 0,
          br_mask: br_clear(op_in_csr_prev[i].br_mask, br_update),
          is_br: op_in_csr_prev[i].is_br,
          br_tag: op_in_csr_prev[i].br_tag
      };
    end
  end

  // -------------------------------------------------
  // [2026-12-08] 保留に入ったDIV/CSR命令のオペランドの保存
  // -------------------------------------------------
  // 到着したサイクルに保留に入った命令は,次のサイクルに出る読み出し結果(+バイパス)を保存し,
  // 再開時はPRFを読み直さずにその値を使う.
  always_ff @(posedge clock) begin
    if (reset || flush_in) begin
      div_capture_q <= '{default: 0};
      div_prev_from_pending <= '{default: 0};
      csr_capture_q <= '{default: 0};
      csr_prev_from_pending <= '{default: 0};
      csr_slot_q <= '{default: 0};
    end else begin
      for (int unsigned i = 0; i < NUM_OF_DIV_ISSUE; i++) begin
        // 到着した命令が保留に入る(新たにstallした)サイクル.
        div_capture_q[i] <= stall_in_from_div && !is_div_pending;
        // 保留から再開するサイクル.
        div_prev_from_pending[i] <= !stall_in_from_div && is_div_pending;
        if (div_capture_q[i]) begin
          div_saved_rs1_val[i] <= forward_val(op_in_div_pending[i].rs1_exist, op_in_div_pending[i].rs1,
                                              phyreg_r_data[div_slot(i)*2], bypass_ari_now, bypass_ari_prev);
          div_saved_rs2_val[i] <= forward_val(op_in_div_pending[i].rs2_exist, op_in_div_pending[i].rs2,
                                              phyreg_r_data[div_slot(i)*2+1], bypass_ari_now, bypass_ari_prev);
        end
      end
      for (int unsigned i = 0; i < NUM_OF_CSR_ISSUE; i++) begin
        csr_capture_q[i] <= stall_in_from_csr && !is_csr_pending;
        csr_prev_from_pending[i] <= !stall_in_from_csr && is_csr_pending;
        csr_slot_q[i] <= csr_slot[i];
        if (csr_capture_q[i]) begin
          csr_saved_rs1_val[i] <= forward_val(op_in_csr_pending[i].rs1_exist, op_in_csr_pending[i].rs1,
                                              phyreg_r_data[csr_slot_q[i]*2], bypass_ari_now, bypass_ari_prev);
        end
      end
    end
  end

  // -------------------------------------------------
  // feedback
  // -------------------------------------------------
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      // [2026-12-09] FPのタグへの結果はFPRFへ書くので,ここでは書かない.
      if (op_feedback[i].valid && op_feedback[i].rd_exist && op_feedback[i].rd != 0 &&
          !is_fp_tag(op_feedback[i].rd)) begin
        phyreg_w_en[i] = 1;
        phyreg_w_ram_idx[i] = op_feedback[i].rd;
        phyreg_w_data[i] = op_feedback[i].rd_val;
      end else begin
        phyreg_w_en[i] = 0;
        phyreg_w_ram_idx[i] = 0;
        phyreg_w_data[i] = 0;
      end
    end
  end


always_ff @(posedge clock) begin
  if (reset) begin
    // stall
    is_div_pending  <= 0;
    is_ldst_pending <= 0;
    is_csr_pending  <= 0;

    // pending命令保存
    op_in_div_pending    <= '{default: 0};
    op_in_ld_pending     <= '{default: 0};
    op_in_st_amo_pending <= '{default: 0};
    op_in_csr_pending    <= '{default: 0};

    // _prevのリセット
    op_in_ari_prev    <= '{default: 0};
    op_in_div_prev    <= '{default: 0};
    op_in_ld_prev     <= '{default: 0};
    op_in_st_amo_prev <= '{default: 0};
    op_in_csr_prev    <= '{default: 0};

  end else if (flush_in) begin
    // stall用
    is_div_pending  <= 0;
    is_ldst_pending <= 0;
    is_csr_pending  <= 0;

    // pending命令削除
    op_in_div_pending    <= '{default: 0};
    op_in_ld_pending     <= '{default: 0};
    op_in_st_amo_pending <= '{default: 0};
    op_in_csr_pending    <= '{default: 0};

    // 物理レジスタの内容はflushでも削除しない

    // prevを無効化
    op_in_ari_prev    <= '{default: 0};
    op_in_div_prev    <= '{default: 0};
    op_in_ld_prev     <= '{default: 0};
    op_in_st_amo_prev <= '{default: 0};
    op_in_csr_prev    <= '{default: 0};

  end else begin
    // stall状態更新
    is_div_pending  <= is_div_pending_next;
    is_ldst_pending <= is_ldst_pending_next;
    is_csr_pending  <= is_csr_pending_next;

    // pending命令更新
    op_in_div_pending    <= op_in_div_pending_next;
    op_in_ld_pending     <= op_in_ld_pending_next;
    op_in_st_amo_pending <= op_in_st_amo_pending_next;
    op_in_csr_pending    <= op_in_csr_pending_next;

    // prevの保存
    op_in_ari_prev    <= op_in_ari_f;
    op_in_div_prev    <= op_in_div;
    op_in_ld_prev     <= op_in_ld;
    op_in_st_amo_prev <= op_in_st_amo;
    op_in_csr_prev    <= op_in_csr;
  end
end


  // // FOR DEBUG
  // always_ff @(posedge clock) begin
  //   if (reset) begin

  //   end else begin
  //     for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) begin
  //       if (op_in_ld[i].valid && op_in_ld[i].op_addr == 39'h80001018) begin
  //         $display("[LOG][INTPRF.sv] 80001018 op_ld_in rs1_phyreg:%h  rs2_phyreg:%h rd_phyreg:%h",
  //                  op_in_ld[i].rs1, op_out_ld[i].rs2, op_out_ld[i].rd);
  //       end
  //     end
  //     for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) begin
  //       if (op_out_ld[i].valid && op_out_ld[i].op_addr == 39'h80001018) begin
  //         $display("[LOG][INTPRF.sv] 80001018 op_ld_out rs1_val:%h  rs2_val:%h",
  //                  op_out_ld[i].rs1_val, op_out_ld[i].rs2_val);
  //       end
  //     end
  //     for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
  //       if (op_feedback[i].valid && op_feedback[i].rd_exist && op_feedback[i].rd == 15) begin
  //         $display("[LOG][INTPRF.sv] write to p15 feedback op_vaddr:%h rd_val:%h",
  //                  op_feedback[i].op_addr, op_feedback[i].rd_val);
  //       end
  //     end
  //   end
  // end

endmodule
