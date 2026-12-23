
`timescale 1ns / 1ps
// 整数レジスタのissue queue

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"

module IntIssueQueue
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
#(
    parameter int unsigned LWT_CLEAR_BITS = USE_EXT_LINK ? 8 : 11,
    parameter bit OLDEST_FIRST = USE_EXT_LINK
) (
    input logic clock,
    input logic reset,

    input vuop_front_t op_in[NUM_OF_FETCH],

    // 算術命令のop_out
    output vuop_front_t op_out_ari[NUM_OF_ARI_ISSUE],
    output vuop_front_t op_out_div[NUM_OF_DIV_ISSUE],
    output vuop_front_t op_out_ld[NUM_OF_LD_ISSUE],
    output vuop_front_t op_out_st_amo[NUM_OF_ST_AMO_ISSUE],
    output vuop_front_t op_out_csr[NUM_OF_CSR_ISSUE],

    // 結果のフィードバック. rs1,rs2のreadyを更新する
    input feedback_rd_t feedback[NUM_OF_RESULT_FEEDBACKS],
    // [2026-12-07] LSUからのldの早期wakeup(dcache応答のサイクル).
    input feedback_rd_t ld_early_wakeup[NUM_OF_LD_EXE],
    // 乗算器の最終反復で通知する.
    input feedback_rd_t mul_early_wakeup[NUM_OF_DIV_ISSUE],

    // rawハザード発見時にlusから来るフィードバック.
    // ld wait tableの更新用.
    input logic ld_speculative_feedback_valid,
    input logic [AL_IDX_WIDTH-1:0] ld_speculative_feedback_al_idx,

    // renamerからal_rpを受け取る. 
    // lwtでin_orderになっているものは,このal_rpとal_idxが一致したときに発行可能となる. 
    input logic [AL_IDX_WIDTH-1:0] al_rp,

    // 制御信号
    input logic flush_in,
    // [2026-12-07] 分岐マスクの更新通知.
    input br_update_t br_update,

    // 次の命令を受ける空きが無い(=満タン)か.
    output logic stall_out,

    // stallが1の場合,次のサイクル立ち上がりでop_outを出さないようにする.
    input logic stall_in_from_ldst,
    input logic stall_in_from_csr,
    input logic stall_in_from_div

    // FORDEBUG
    // [2026-12-08] 中では使っていない. DEBUG_ENのときだけポートを持つ.
`ifdef DEBUG_EN
    ,
    input req_gen_t generation
`endif
);

  // ----------------------------------------------------------------------
  // パラメータ
  // ----------------------------------------------------------------------

  // COMMON_PARAMS.svhで定義されているIIQ_SIZEを使用する.
  // 収容数はIIQ_SIZE * NUM_OF_BANK
  localparam int unsigned IIQ_IDX_WIDTH = $clog2(IIQ_SIZE);

  // st/ld命令でwar違反をしたldを一時的にiiqにとどめておくためにテーブルで管理する.
  localparam int unsigned NUM_OF_LWT_SETS = USE_EXT_LINK ? 1024 : 64;
  localparam int unsigned LWT_SET_IDX_WIDTH = $clog2(NUM_OF_LWT_SETS);
  // opは4byte単位なので下2bitは切り捨て
  localparam int unsigned LWT_IDX_LSB = 2;
  localparam int unsigned LWT_IDX_MSB = LWT_IDX_LSB + LWT_SET_IDX_WIDTH - 1;


  localparam int unsigned NUM_OF_BANK = NUM_OF_FETCH;
  localparam int unsigned BANK_IDX_WIDTH = $clog2(NUM_OF_BANK);


  // ----------------------------------------------------------------------------------------
  // iiq
  // ----------------------------------------------------------------------------------------
  // Integer Issue Queue


  typedef struct packed {
    logic [VADDR_WIDTH-1:0] op_addr;
    opcode_t opcode;
    logic rd_exist;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;
    logic [XLEN-1:0] imm;
    // [2026-12-07] 分岐タグ(発行後に必要なだけなのでdata側).
    logic is_br;
    logic [BR_TAG_WIDTH-1:0] br_tag;
  } iiq_data_t;


  typedef struct packed {
    logic valid;
    opcode_type_e op_type;
    logic rs1_exist;
    logic rs2_exist;
    // logic rs1_ready;
    // logic rs2_ready;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs1;
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rs2;
    // 以下2つは早期wakeup用. 発行と同じサイクルにrdのbusyを解除するので,dataではなくmetaに持つ.
    logic rd_exist;  // rdを持つ命令なら1.
    logic [$clog2(NUM_OF_PHYREGS)-1:0] rd;  // 書き込み先の物理レジスタ番号.
    logic [AL_IDX_WIDTH-1:0] al_idx;
    logic [LWT_SET_IDX_WIDTH-1:0] lwt_idx;
    // [2026-12-07] この命令より古い未解決分岐のマスク. 毎サイクル更新するのでmeta側(FF).
    br_mask_t br_mask;
  } iiq_meta_t;


  logic iiq_data_r_en[NUM_OF_BANK];
  logic [IIQ_IDX_WIDTH-1:0] iiq_data_r_idx[NUM_OF_BANK];
  logic [$bits(iiq_data_t)-1:0] iiq_data_r_data_bit[NUM_OF_BANK];

  logic iiq_data_w_en[NUM_OF_BANK];
  logic [IIQ_IDX_WIDTH-1:0] iiq_data_w_idx[NUM_OF_BANK];
  logic [$bits(iiq_data_t)-1:0] iiq_data_w_data_bit[NUM_OF_BANK];

  // 入出力はbit列なので構造体に変換したものをこのモジュールでは操作する.
  iiq_data_t iiq_data_r_data_strc[NUM_OF_BANK];
  iiq_data_t iiq_data_w_data_strc[NUM_OF_BANK];

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_BANK; i++) begin
      iiq_data_r_data_strc[i] = iiq_data_r_data_bit[i];
      iiq_data_w_data_bit[i]  = iiq_data_w_data_strc[i];
    end
  end

  genvar iiq_data_bank_idx;
  generate
    for (iiq_data_bank_idx = 0; iiq_data_bank_idx < NUM_OF_BANK; iiq_data_bank_idx++) begin
      ram_1r1w_bram #(
          .RAM_WIDTH($bits(iiq_data_t)),
          .RAM_DEPTH(IIQ_SIZE)
      ) iiq_data_ram (
          .clock(clock),
          .r_en(iiq_data_r_en[iiq_data_bank_idx]),
          .r_ram_idx(iiq_data_r_idx[iiq_data_bank_idx]),
          .r_data(iiq_data_r_data_bit[iiq_data_bank_idx]),
          .w_en(iiq_data_w_en[iiq_data_bank_idx]),
          .w_ram_idx(iiq_data_w_idx[iiq_data_bank_idx]),
          .w_mask('1),
          .w_data(iiq_data_w_data_bit[iiq_data_bank_idx])
      );
    end
  endgenerate

  iiq_meta_t iiq_meta[NUM_OF_BANK][IIQ_SIZE];
  iiq_meta_t iiq_meta_next[NUM_OF_BANK][IIQ_SIZE];


  // 読み出したデータ.
  // op_iiq_dataはalways_ffで読み取るが,
  // op_iiq_metaはiiq_meta_nextからop_iiq_meta_nextを作ってそれをalways_ffでop_iiq_meta<= op_iiq_meta_nextとする
  // iiq_data_t op_iiq_data[NUM_OF_BANK];
  iiq_meta_t op_iiq_meta[NUM_OF_BANK];
  iiq_meta_t op_iiq_meta_next[NUM_OF_BANK];


  logic iiq_issue_valid[NUM_OF_BANK];
  logic [IIQ_IDX_WIDTH-1:0] iiq_issue_rp[NUM_OF_BANK];
  logic iiq_issue_valid_next[NUM_OF_BANK];
  logic [IIQ_IDX_WIDTH-1:0] iiq_issue_rp_next[NUM_OF_BANK];
  // ラウンドロビン用にbank_idxをどこから始めるかを記録しておく.
  logic [BANK_IDX_WIDTH-1:0] iiq_issue_bank_idx;

  // --------------------------------------------------------------
  // iiqの空きエントリ
  // --------------------------------------------------------------
  // [2026-12-07] 分岐マスク方式で途中のエントリがkillされて空くようになったため,
  // 循環freelistをやめ,iiq_metaのvalidが0の最小インデックスを割り当てる方式に変更.
  logic [IIQ_IDX_WIDTH-1:0] alloc_idx[NUM_OF_BANK];
  logic [IIQ_IDX_WIDTH:0] noei_freelist[NUM_OF_BANK];
  always_comb begin
    for (int unsigned b = 0; b < NUM_OF_BANK; b++) begin
      alloc_idx[b] = 0;
      noei_freelist[b] = 0;
      for (int i = IIQ_SIZE - 1; i >= 0; i--) begin
        if (!iiq_meta[b][i].valid) begin
          alloc_idx[b] = IIQ_IDX_WIDTH'(i);
          noei_freelist[b] = noei_freelist[b] + 1;
        end
      end
    end
  end


  // --------------------------------------------------------------------------------
  // busy table
  // --------------------------------------------------------------------------------
  // 現在まだ結果がレジスタファイルに反映されていない物理レジスタ一覧.
  // 逆に0なら既に準備ができているので,rsとして使用できる.
  logic bt[NUM_OF_PHYREGS];
  logic bt_next[NUM_OF_PHYREGS];
  // 現在stall中の実行器は優先度を下げる。他に候補がなければ解除に備えて選ぶ.
  function automatic logic unit_busy(input iiq_meta_t ent);
    case (ent.op_type)
      DIV_OPCODE: return stall_in_from_div;
      LD_OPCODE, STAMO_OPCODE: return stall_in_from_ldst;
      CSR_OPCODE: return stall_in_from_csr;
      default: return 0;
    endcase
  endfunction

  // bt_nextに,このサイクルで発行したALU命令のrdの早期wakeupを反映したもの.
  // ALUはレイテンシ1固定でstallしないため,発行した時点で結果が出るサイクルが確定する.
  // 後続命令は次のサイクルに発行でき,不足する値はINTPRFのバイパスで受け取る.
  // このサイクルの発行判定(rs_ready_to_issue)には使わず,次サイクル用の候補探索とbtの更新にのみ使う.
  logic bt_wake[NUM_OF_PHYREGS];


  // -----------------------------------------------------------
  // load_wait_table
  // -----------------------------------------------------------
  // これが1になっているld命令は,投機的に発行せず,バッファの先頭に来るまで待つ.
  // なぜならこれが1な時点で一回ミスをしているということだから.
  // あと,lwtは定期的にリセットする.
  // とりあえずダイレクトマップで作ったけど,本当は4wayとかで作ったほうがいいかも.
  // ただ,別に予測ミスってもin order で発行されるだけだしそこまでのペナルティじゃないからこのままダイレクトマップでもいいかも.
  // op_addrの下位ビットでインデックスを決定する.
  // [2026-12-22] 既定では使わない (USE_LWT を定義したときだけ有効). CoreMark では
  // 先頭まで待たせる損失が順序違反の flush の削減より大きく, 無効の方が IPC が約15%高かった.
  logic lwt[NUM_OF_LWT_SETS];

  // 今回のサイクルでlwtをアップデートするか.
  logic update_lwt;
  logic update_lwt_next;

  // 2**LWT_CLEAR_BITS サイクルごとにロードの待機履歴をクリアする。
  logic [LWT_CLEAR_BITS-1:0] lwt_counter;

  // ----------------------------------------------------------------------------
  // pc_talbe
  // ----------------------------------------------------------------------------
  // ld_speculative_al_idxからpcを特定するためにal_idxに対応するpcを用意しておく.
  // opが入ってきたときに登録され,lsuで実行されるのは必ず上書き登録されるので,flushは不要.
  logic pt_r_en[1];
  logic [AL_IDX_WIDTH-1:0] pt_r_ram_idx[1];
  logic [VADDR_WIDTH-1:0] pt_r_data[1];

  logic pt_w_en[NUM_OF_FETCH];
  logic [AL_IDX_WIDTH-1:0] pt_w_ram_idx[NUM_OF_FETCH];
  logic [VADDR_WIDTH-1:0] pt_w_data[NUM_OF_FETCH];


  LVTRAM #(
      .RAM_WIDTH(VADDR_WIDTH),
      .RAM_DEPTH(ACTIVELIST_SIZE),
      .NUM_OF_READ_PORT(1),
      .NUM_OF_WRITE_PORT(NUM_OF_FETCH),
      // ASIC向けではリセットしない(pcはディスパッチ時に書かれてから読まれるので,初期値0に依存しない).
      .ASIC_FF_RF_RESET(0)
  ) pc_table (
      .clock(clock),
      .reset(reset),
      .r_en(pt_r_en),
      .r_ram_idx(pt_r_ram_idx),
      .r_data(pt_r_data),
      .w_en(pt_w_en),
      .w_ram_idx(pt_w_ram_idx),
      .w_data(pt_w_data)
  );



  // LSUとバンクを揃えるため、ロード・ストア・AMOの割り当てを先に確保する。
  logic [BANK_IDX_WIDTH-1:0] dispatch_bank[NUM_OF_FETCH];
  logic dispatch_valid[NUM_OF_FETCH];
  always_comb begin
    logic [NUM_OF_BANK-1:0] reserved;
    logic [BANK_IDX_WIDTH-1:0] rank[NUM_OF_BANK];
    int unsigned slot;
    reserved = '0;
    for (int i = 0; i < NUM_OF_FETCH; i++) begin
      dispatch_valid[i] = op_in[i].valid && !br_killed(op_in[i].br_mask, br_update);
      dispatch_bank[i] = op_in[i].al_idx[BANK_IDX_WIDTH-1:0];
      if (dispatch_valid[i] && get_opcode_type(op_in[i].opcode) inside {LD_OPCODE, STAMO_OPCODE})
        reserved[dispatch_bank[i]] = 1;
    end

    // 未予約バンクを空きの多い順に順位付け。同数ならバンク番号の小さい方を優先。
    for (int b = 0; b < NUM_OF_BANK; b++) begin
      rank[b] = '0;
      for (int j = 0; j < NUM_OF_BANK; j++) begin
        if (!reserved[j] && (noei_freelist[j] > noei_freelist[b] ||
            (noei_freelist[j] == noei_freelist[b] && j < b))) rank[b]++;
      end
    end

    slot = 0;
    for (int i = 0; i < NUM_OF_FETCH; i++) begin
      if (dispatch_valid[i] && !reserved[dispatch_bank[i]]) begin
        for (int b = 0; b < NUM_OF_BANK; b++) begin
          if (!reserved[b] && rank[b] == BANK_IDX_WIDTH'(slot)) dispatch_bank[i] = BANK_IDX_WIDTH'(b);
        end
        slot++;
      end
    end
  end

  always_comb begin

    // iiq_meta,bt
    iiq_meta_next = iiq_meta;
    bt_next = bt;

    // [2026-12-07] 分岐マスクの適用. killされたエントリを無効化し,解決済みタグを落とす.
    for (int unsigned b = 0; b < NUM_OF_BANK; b++) begin
      for (int unsigned j = 0; j < IIQ_SIZE; j++) begin
        if (br_killed(iiq_meta[b][j].br_mask, br_update)) begin
          iiq_meta_next[b][j].valid = 0;
        end
        iiq_meta_next[b][j].br_mask = br_clear(iiq_meta[b][j].br_mask, br_update);
      end
    end


    // -------------------------------------------------------------------------------
    // 新しく入ってきた命令をiiqに入れる.
    // -------------------------------------------------------------------------------
    // op_in => iiq_next, bt_next
    iiq_data_w_en = '{default: 0};
    iiq_data_w_idx = '{default: 0};
    iiq_data_w_data_strc = '{default: 0};
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      automatic logic [BANK_IDX_WIDTH-1:0] bank_idx = dispatch_bank[i];
      if (dispatch_valid[i]) begin
        // iiq_dataへの書き込み.
        iiq_data_w_en[bank_idx] = 1;
        iiq_data_w_idx[bank_idx] = alloc_idx[bank_idx];
        iiq_data_w_data_strc[bank_idx] = '{
            op_addr: op_in[i].op_addr,
            opcode: op_in[i].opcode,
            rd_exist: op_in[i].rd_exist,
            rd: op_in[i].rd,
            imm: op_in[i].imm,
            is_br: op_in[i].is_br,
            br_tag: op_in[i].br_tag
        };
        // iiq_metaへの書き込み.
        iiq_meta_next[bank_idx][alloc_idx[bank_idx]] = '{
            valid: 1,
            op_type: get_opcode_type(op_in[i].opcode),
            rs1_exist: op_in[i].rs1_exist,
            rs2_exist: op_in[i].rs2_exist,
            rs1: op_in[i].rs1,
            rs2: op_in[i].rs2,
            rd_exist: op_in[i].rd_exist,
            rd: op_in[i].rd,
            al_idx: op_in[i].al_idx,
            lwt_idx: op_in[i].op_addr[LWT_IDX_MSB:LWT_IDX_LSB],
            br_mask: br_clear(op_in[i].br_mask, br_update)
        };

      end
      // btの更新.
      if (dispatch_valid[i] && op_in[i].rd_exist && op_in[i].rd != 0) begin
        bt_next[op_in[i].rd] = 1;
      end
    end

    // ----------------------------------------------------------------------------------------------
    // feedback => bt_next
    // ----------------------------------------------------------------------------------------------

    // feedback => bt_next
    for (int unsigned fb_idx = 0; fb_idx < NUM_OF_RESULT_FEEDBACKS; fb_idx++) begin
      if (feedback[fb_idx].valid) begin
        bt_next[feedback[fb_idx].rd] = 0;
      end
    end

    // ldの早期wakeup. 結果は次のサイクルにresult_opとして出て,その次のサイクルにPRFへ書き込まれる.
    // ここで解除すると後続の発行は次のサイクル,PRFの読み出しはその次のサイクルで,
    // PRFの同サイクル書き込みバイパスに間に合う.
    for (int unsigned i = 0; i < NUM_OF_LD_EXE; i++) begin
      if (ld_early_wakeup[i].valid) begin
        bt_next[ld_early_wakeup[i].rd] = 0;
      end
    end

    // MULもldと同様,次サイクルに結果が届く.
    foreach (mul_early_wakeup[i]) begin
      if (mul_early_wakeup[i].valid) bt_next[mul_early_wakeup[i].rd] = 0;
    end
    // ALUの早期wakeupは下の発行処理で追加する.
    bt_wake = bt_next;


    // ---------------------------------------------------------------------
    // iiq_meta_next => data_to_read
    // ---------------------------------------------------------------------
    // 各種実行ユニットへ分類して出力する.
    begin
      automatic int unsigned ari_counter = 0;
      // [2026-12-08] ALUのレジスタ読み出しポートを使う命令(ALU,DIV/MUL,CSR)の発行数.
      // DIVとCSRは専用の読み出しポートを持たず,空いているALUスロットのポートを借りるので,
      // 合計がNUM_OF_ARI_ISSUEを超えないようにする.
      automatic int unsigned ari_port_counter = 0;
      automatic int unsigned div_counter = 0;
      automatic int unsigned ld_counter = 0;
      automatic int unsigned stamo_counter = 0;
      automatic int unsigned csr_counter = 0;

      iiq_data_r_en = '{default: 0};
      iiq_data_r_idx = '{default: 0};
      op_iiq_meta_next = '{default: 0};

      for (int unsigned i = 0; i < NUM_OF_BANK; i++) begin
        // ラウンドロビンでbank_idxの開始を決める.
        automatic
        logic [BANK_IDX_WIDTH-1:0]
        bank_idx = BANK_IDX_WIDTH'(iiq_issue_bank_idx + BANK_IDX_WIDTH'(i));
        automatic iiq_meta_t iiq_ent = iiq_meta_next[bank_idx][iiq_issue_rp[bank_idx]];

        // rs1,rs2がそれぞれデータがint prfに来ているか.
        // 前サイクルでなるべくrpがrs1,rs2ともにreadyとなっているものを探すように努力するが,
        // だからといってrpがrs1,rs2ともにreadyなものを指定できない場合もある(すべてのエントリがreadyでないなど)
        // そのため,ここでもreadyかを確認する.
        automatic
        logic
        rs_ready_to_issue = (!iiq_ent.rs1_exist || !bt_next[iiq_ent.rs1]) &&
                            (!iiq_ent.rs2_exist || !bt_next[iiq_ent.rs2]);


        // 次の命令が各種命令ごとに実行可能か.
        automatic
        logic
        ari_issue_ava = iiq_ent.op_type != ARITH_OPCODE ||
                        (ari_counter < NUM_OF_ARI_ISSUE && ari_port_counter < NUM_OF_ARI_ISSUE);
        automatic
        logic
        div_issue_ava = iiq_ent.op_type != DIV_OPCODE || (div_counter < NUM_OF_DIV_ISSUE && !stall_in_from_div &&
                                                          ari_port_counter < NUM_OF_ARI_ISSUE);
        automatic
        logic
        ld_issue_ava = iiq_ent.op_type != LD_OPCODE || (ld_counter < NUM_OF_LD_ISSUE && !stall_in_from_ldst);
        automatic
        logic
        stamo_issue_ava = iiq_ent.op_type != STAMO_OPCODE || (stamo_counter < NUM_OF_ST_AMO_ISSUE && !stall_in_from_ldst);
        automatic
        logic
        csr_issue_ava = iiq_ent.op_type != CSR_OPCODE || (csr_counter < NUM_OF_CSR_ISSUE && !stall_in_from_csr &&
                                                          ari_port_counter < NUM_OF_ARI_ISSUE);

        // [2026-12-07] 発行候補が前サイクルの選択後にkillされている場合があるのでvalidも確認する.
        if (iiq_issue_valid[bank_idx] && iiq_ent.valid && rs_ready_to_issue && 
            ari_issue_ava && div_issue_ava && ld_issue_ava && stamo_issue_ava && csr_issue_ava) begin
          // iiq_dataの読み取り.
          iiq_data_r_en[bank_idx] = 1;
          iiq_data_r_idx[bank_idx] = iiq_issue_rp[bank_idx];

          // [2026-12-07] マスク適用後の内容を使う.
          op_iiq_meta_next[bank_idx] = iiq_ent;
          // iiq_metaのこのエントリの部分を無効化.
          iiq_meta_next[bank_idx][iiq_issue_rp[bank_idx]].valid = 0;

          // ALU命令の早期wakeup.
          if (iiq_ent.op_type == ARITH_OPCODE && iiq_ent.rd_exist && iiq_ent.rd != 0) begin
            bt_wake[iiq_ent.rd] = 0;
          end

          case (iiq_ent.op_type)
            ARITH_OPCODE: begin
              ari_counter = ari_counter + 1;
              ari_port_counter = ari_port_counter + 1;
            end
            DIV_OPCODE: begin
              div_counter = div_counter + 1;
              ari_port_counter = ari_port_counter + 1;
            end
            LD_OPCODE: begin
              ld_counter = ld_counter + 1;
            end
            STAMO_OPCODE: begin
              stamo_counter = stamo_counter + 1;
            end
            CSR_OPCODE: begin
              csr_counter = csr_counter + 1;
              ari_port_counter = ari_port_counter + 1;
            end
            default: begin
`ifdef VERILATOR_COMPILE
              $display("[ERROR][IntIssueQueue.sv] invalid opcode");
`endif
            end
          endcase
        end
      end


      if (OLDEST_FIRST) begin
        // 各バンクで発行可能な最古の命令を選ぶ。実行ポートの調停は従来どおり。
        // ALは2のべき乗なので、先頭からの距離はポインタ幅で折り返す。
        for (int b = 0; b < NUM_OF_BANK; b++) begin
          typedef struct packed {
            logic blocked;
            logic busy;
            logic [AL_IDX_WIDTH-1:0] distance;
            logic [IIQ_IDX_WIDTH-1:0] idx;
          } candidate_t;
          automatic candidate_t tree[1:2*IIQ_SIZE-1];
          for (int i = 0; i < IIQ_SIZE; i++) begin
            automatic iiq_meta_t ent = iiq_meta_next[b][i];
            automatic logic at_head = ent.al_idx == al_rp;
            automatic logic ready = ent.valid &&
                (!ent.rs1_exist || !bt_wake[ent.rs1]) &&
                (!ent.rs2_exist || !bt_wake[ent.rs2]) &&
                (ent.op_type != CSR_OPCODE || at_head) &&
                (ent.op_type != LD_OPCODE || !lwt[ent.lwt_idx] || at_head);
            tree[IIQ_SIZE+i] = '{blocked: !ready, busy: unit_busy(ent), distance: ent.al_idx - al_rp, idx: IIQ_IDX_WIDTH'(i)};
          end
          // 比較段数をlog2(IIQ_SIZE)に抑える。
          for (int i = IIQ_SIZE - 1; i > 0; i--) begin
            tree[i] = tree[2*i] < tree[2*i+1] ? tree[2*i] : tree[2*i+1];
          end
          iiq_issue_valid_next[b] = !tree[1].blocked;
          iiq_issue_rp_next[b] = tree[1].idx;
        end
      end else begin
        automatic iiq_meta_t iiq_ent;
        automatic logic csr_issue_avail = 0;
        automatic logic ld_issue_avail = 0;

        // ラウンドロビンでは前回の候補の次から探す。
        iiq_issue_valid_next = '{default: 0};
        iiq_issue_rp_next = iiq_issue_rp;

        for (int unsigned bank_idx = 0; bank_idx < NUM_OF_BANK; bank_idx++) begin
          automatic logic [IIQ_IDX_WIDTH-1:0] fallback = 0;
          // 今は各バンクIIQ_SIZE個,つまりバンク全体を探索してるが,重かったらここ変更しても良い.
          for (int unsigned i = 0; i < IIQ_SIZE; i++) begin
            iiq_issue_rp_next[bank_idx] = iiq_issue_rp_next[bank_idx] + IIQ_IDX_WIDTH'(1);
            iiq_ent = iiq_meta_next[bank_idx][iiq_issue_rp_next[bank_idx]];
            // csr場合の発行可能かの条件.
            csr_issue_avail = iiq_ent.op_type != CSR_OPCODE || (iiq_ent.al_idx == al_rp);
            // ldの場合の発行可能かの条件
            ld_issue_avail = iiq_ent.op_type != LD_OPCODE || (!lwt[iiq_ent.lwt_idx] || al_rp == iiq_ent.al_idx);
            // 発行可能であれば,そこでrpの更新を終了する.
            if(iiq_ent.valid && (!iiq_ent.rs1_exist || !bt_wake[iiq_ent.rs1]) && (!iiq_ent.rs2_exist || !bt_wake[iiq_ent.rs2])
              && csr_issue_avail && ld_issue_avail)begin
              if (!iiq_issue_valid_next[bank_idx] || !unit_busy(iiq_ent))
                fallback = iiq_issue_rp_next[bank_idx];
              iiq_issue_valid_next[bank_idx] = 1;
              if (!unit_busy(iiq_ent)) break;
            end
          end
          if (iiq_issue_valid_next[bank_idx]) iiq_issue_rp_next[bank_idx] = fallback;
        end
      end

    end


  end

  // -------------------------------------------------------------------------
  // pc_talbeの更新.
  // -------------------------------------------------------------------------
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      if (op_in[i].valid) begin
        pt_w_en[i] = 1;
        pt_w_ram_idx[i] = op_in[i].al_idx;
        pt_w_data[i] = op_in[i].op_addr;
      end else begin
        pt_w_en[i] = 0;
        pt_w_ram_idx[i] = 0;
        pt_w_data[i] = 0;
      end
    end
  end

  // -------------------------------------------------------------------------
  // lwtの更新
  // -------------------------------------------------------------------------
  always_comb begin
    // 次サイクルにlwt_nextを更新するための用意.
    // 複数サイクルかけるのは,lwtを更新する前に,それに対応するpaddrを同期ramから取り出すのに1サイクルかかるから.
    if (ld_speculative_feedback_valid) begin
      pt_r_en[0] = 1;
      pt_r_ram_idx[0] = ld_speculative_feedback_al_idx;
      update_lwt_next = 1;
    end else begin
      pt_r_en[0] = 0;
      pt_r_ram_idx[0] = 0;
      update_lwt_next = 0;
    end
  end
  always_comb begin

  end

  // ----------------------------------------------------------------------------
  // stall
  // ----------------------------------------------------------------------------
  always_comb begin
    stall_out = 0;
    for (int unsigned bank_idx = 0; bank_idx < NUM_OF_BANK; bank_idx++) begin
      if (noei_freelist[bank_idx] < 2) begin
        stall_out = 1;
      end
    end
  end

  // ------------------------------------------------------------------------------------------------
  // op_iiq_data, op_iiq_meta から op_out の作成
  // ------------------------------------------------------------------------------------------------
  always_comb begin
    // 算術命令はALUスロット0から詰める.
    // [2026-12-08] INTPRFはDIV/CSRに後ろ側のALUスロットの読み出しポートを貸すので,前から詰める必要がある.
    automatic int unsigned ari_counter = 0;
    automatic int unsigned div_counter = 0;
    automatic int unsigned ld_counter = 0;
    automatic int unsigned stamo_counter = 0;
    automatic int unsigned csr_counter = 0;
    op_out_ari = '{default: 0};
    op_out_div = '{default: 0};
    op_out_ld = '{default: 0};
    op_out_st_amo = '{default: 0};
    op_out_csr = '{default: 0};
    for (int unsigned bank_idx = 0; bank_idx < NUM_OF_BANK; bank_idx++) begin
      automatic vuop_front_t op = '{default: 0, opcode: NOP};
      // [2026-12-07] 発行済みでもこのサイクルにkillされるものは出さない.
      if (op_iiq_meta[bank_idx].valid && !br_killed(op_iiq_meta[bank_idx].br_mask, br_update)) begin
        op = '{
            valid: 1,
            opcode: iiq_data_r_data_strc[bank_idx].opcode,
            op_addr: iiq_data_r_data_strc[bank_idx].op_addr,
            rs1_exist: op_iiq_meta[bank_idx].rs1_exist,
            rs2_exist: op_iiq_meta[bank_idx].rs2_exist,
            rd_exist: iiq_data_r_data_strc[bank_idx].rd_exist,
            rs1: op_iiq_meta[bank_idx].rs1,
            rs2: op_iiq_meta[bank_idx].rs2,
            rd: iiq_data_r_data_strc[bank_idx].rd,
            imm: iiq_data_r_data_strc[bank_idx].imm,
            al_idx: op_iiq_meta[bank_idx].al_idx,
            br_mask: br_clear(op_iiq_meta[bank_idx].br_mask, br_update),
            is_br: iiq_data_r_data_strc[bank_idx].is_br,
            br_tag: iiq_data_r_data_strc[bank_idx].br_tag
        };
        if (op_iiq_meta[bank_idx].op_type == ARITH_OPCODE) begin
          if (ari_counter < NUM_OF_ARI_ISSUE) begin
            op_out_ari[ari_counter] = op;
            ari_counter++;
          end

        end else if (op_iiq_meta[bank_idx].op_type == DIV_OPCODE) begin
          if (div_counter < NUM_OF_DIV_ISSUE) begin
            op_out_div[div_counter] = op;
            div_counter++;
          end
        end else if (op_iiq_meta[bank_idx].op_type == LD_OPCODE) begin
          if (ld_counter < NUM_OF_LD_ISSUE) begin
            op_out_ld[ld_counter] = op;
            ld_counter++;
          end

        end else if (op_iiq_meta[bank_idx].op_type == STAMO_OPCODE) begin
          if (stamo_counter < NUM_OF_ST_AMO_ISSUE) begin
            op_out_st_amo[stamo_counter] = op;
            stamo_counter++;
          end

        end else if (op_iiq_meta[bank_idx].op_type == CSR_OPCODE) begin
          if (csr_counter < NUM_OF_CSR_ISSUE) begin
            op_out_csr[csr_counter] = op;
            csr_counter++;
          end
        end
      end
    end
  end


  always_ff @(posedge clock) begin
    if (reset) begin

      // lwt 
      update_lwt <= 0;
      lwt_counter <= 0;
      lwt <= '{default: 0};

      // bt
      bt <= '{default: 0};

      // iiq
      for (int unsigned i = 0; i < NUM_OF_BANK; i++) begin
        for (int unsigned j = 0; j < IIQ_SIZE; j++) begin
          iiq_meta[i][j] <= '0;
        end
      end


      // op_iiq
      op_iiq_meta <= '{default: '0};


      // iiq_issue
      iiq_issue_valid <= '{default: 0};
      iiq_issue_rp <= '{default: 0};
      iiq_issue_bank_idx <= 0;

    end else if (flush_in) begin
      // lwt 
      update_lwt <= 0;
      // flushではlwtをリセットしない.
      // lwt_counter <= 0;
      // lwt <= '{default: 0};

      // bt
      bt <= '{default: 0};

      // iiq
      for (int unsigned i = 0; i < NUM_OF_BANK; i++) begin
        for (int unsigned j = 0; j < IIQ_SIZE; j++) begin
          iiq_meta[i][j] <= '0;
        end
      end

      // op_iiq
      op_iiq_meta <= '{default: '0};


      // iiq_issue
      iiq_issue_valid <= '{default: 0};
      iiq_issue_rp <= '{default: 0};
      iiq_issue_bank_idx <= 0;


    end else begin


      // lwt
      update_lwt  <= update_lwt_next;
      lwt_counter <= lwt_counter + 1;
      if (lwt_counter == 0) begin
        lwt <= '{default: 0};
      end else begin
        // [2026-12-22] lwt は USE_LWT (COMMON_PARAMS.svh) を定義したときだけ使う.
        // 定義しないときは lwt が常に 0 で, ロードは常に投機的に発行する.
`ifdef USE_LWT
        if (update_lwt) begin
          lwt[pt_r_data[0][LWT_IDX_MSB:LWT_IDX_LSB]] <= 1;
        end
`endif
      end

      // bt
      bt <= bt_wake;

      // iiq_metaの更新
      iiq_meta <= iiq_meta_next;

      // op_iiq_meta
      op_iiq_meta <= op_iiq_meta_next;



      // iiq_issue
      iiq_issue_valid <= iiq_issue_valid_next;
      iiq_issue_rp <= iiq_issue_rp_next;
      iiq_issue_bank_idx <= iiq_issue_bank_idx + 1;

    end
  end




  // FORDEBG

`ifdef VERILATOR_COMPILE
  task automatic dump_uop(input string tag, input int unsigned lane, input vuop_front_t u);
    // opcode_t の文字列化が無いなら hex で出す（必要なら関数を追加）
    $display(
        "[%0t] %s[%0d] pc=%h opcode=%h rs1e=%0d rs2e=%0d rde=%0d rs1=%0d rs2=%0d rd=%0d imm=%h al=%0d",
        $time, tag, lane, u.op_addr, u.opcode, u.rs1_exist, u.rs2_exist, u.rd_exist, u.rs1, u.rs2,
        u.rd, u.imm, u.al_idx);
  endtask

  task automatic dump_iiq_meta_entry(input int unsigned bank_idx, input int unsigned iiq_idx,
                                     input iiq_meta_t m);
    $display(
        "[%0t]  meta b=%0d i=%0d v=%0d type=%s rs1e=%0d rs1=%0d rs2e=%0d rs2=%0d al=%0d lwt=%0d",
        $time, bank_idx, iiq_idx, m.valid, m.op_type.name(), m.rs1_exist, m.rs1, m.rs2_exist,
        m.rs2, m.al_idx, m.lwt_idx);
  endtask

  task automatic dump_vuop_front(input vuop_front_t op);
    $display(
        "[LOG] v=%0d pc=%h opcode=%h rs1e=%0d rs2e=%0d rde=%0d rs1=%0d rs2=%0d rd=%0d imm=%h al=%0d",
        op.valid, op.op_addr, op.opcode, op.rs1_exist, op.rs2_exist, op.rd_exist, op.rs1, op.rs2,
        op.rd, op.imm, op.al_idx);
  endtask
`endif  // VERILATOR_COMPILE




endmodule
