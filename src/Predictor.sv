`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

// Small TAGE with a speculative path history.
// Predictions keep the original synchronous, one-cycle interface to PCBypass.
// [2026-12-07] 履歴をコミット済みの方向履歴から,フェッチ段で更新する投機的なパス履歴に変えた.
//  - 履歴はtakenになった分岐/ジャンプのアドレスだけを積む(ghist_push).
//  - 予測に使った履歴(pred_ghist)は命令と一緒にコミットまで運ばれ,学習はその値で同じエントリを引く.
//  - フロントエンドが向きを変えるたびに,その原因の命令の履歴から正しい値を作り直す(ghist_restore).
//    full flush(flush_full)ではコミット済みの履歴(retired_history)に戻す.
module Predictor
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    parameter int unsigned BASE_ENTRIES = COMMON_PARAMS::PRED_BASE_ENTRIES,
    parameter int unsigned TAGGED_ENTRIES = COMMON_PARAMS::PRED_TAGGED_ENTRIES,
    // Four slots * (valid + 11-bit tag + 3-bit counter + useful) = 64 bits.
    parameter int unsigned TAG_WIDTH = 11
) (
    input logic clock,
    input logic reset,
    input program_counter_t pc_in_cur[NUM_OF_FETCH],
    output logic [NUM_OF_FETCH-1:0] pred_taken,
    // [2026-12-07] pred_takenを出したときの問い合わせに使った履歴(pred_takenと同じサイクルに出る).
    output ghist_t pred_ghist,
    // IFQ/Decoder/早期回復による向き直し. pcgenへのflushと同じ優先順位で選んだもの.
    input ghist_restore_t ghist_restore,
    // Renamerからの全体flush. コミット済みの履歴に戻す(ghist_restoreより優先).
    input logic flush_full,
    // [2026-12-07] マイクロBTBで飛んだ命令のアドレス. このサイクルに問い合わせたグループで飛んだので,
    // 次のグループの問い合わせ用に履歴に積む(ghist_restoreより優先度は低い).
    input addr_with_valid_t ubtb_push,
    input is_taken_feedback_to_pred_t feedback[NUM_OF_GRADUATE],
    input logic stall_in,
    input logic flush_in
);
  localparam int BANK_BITS = $clog2(NUM_OF_FETCH);
  localparam int BANK_WIDTH = (BANK_BITS == 0) ? 1 : BANK_BITS;
  localparam int BASE_BITS = $clog2(BASE_ENTRIES);
  localparam int INDEX_BITS = $clog2(TAGGED_ENTRIES);
  localparam int TABLES = 4;
  localparam int HISTORY_BITS = PRED_GHIST_BITS;
  localparam int INIT_ENTRIES = (BASE_ENTRIES > TAGGED_ENTRIES) ? BASE_ENTRIES : TAGGED_ENTRIES;
  localparam int INIT_BITS = $clog2(INIT_ENTRIES);

  // Prediction and training have independent synchronous read copies.
  // Both copies receive every write, including initialization and forwarding.
  // This lets training make progress during uninterrupted instruction fetch.
  typedef struct packed {
    logic valid;
    logic [TAG_WIDTH-1:0] tag;
    logic [2:0] ctr;
    logic useful;
  } entry_t;
  typedef struct packed {
    logic valid;
    logic taken;
    logic [BANK_WIDTH-1:0] slot;  // 行の中のどのスロットのエントリか.
    logic [BASE_BITS-1:0] base_idx;
    logic [TABLES-1:0][INDEX_BITS-1:0] idx;
    logic [TABLES-1:0][TAG_WIDTH-1:0] tag;
  } training_t;

  localparam int TRAINQ_SIZE = 8;
  localparam int TRAINQ_IDX_WIDTH = $clog2(TRAINQ_SIZE);

  // スロット(グループ内の位置). 同じグループのスロットは衝突しない.
  function automatic logic [BANK_WIDTH-1:0] bank_of(input logic [VADDR_WIDTH-1:0] pc);
    return BANK_WIDTH'((pc >> 2) & (VADDR_WIDTH'(NUM_OF_FETCH) - VADDR_WIDTH'(1)));
  endfunction
  function automatic logic [BASE_BITS-1:0] base_index(input logic [VADDR_WIDTH-1:0] pc);
    return BASE_BITS'(pc >> (2 + BANK_BITS));
  endfunction
  // 各テーブルが使う履歴の長さ(bit). 最長のテーブルが履歴全体を使い,短い方へ半分ずつにする.
  // [2026-12-07] 履歴のビット数をPRED_GHIST_BITSで変えられるようにした(32bitなら従来通り4,8,16,32).
  function automatic int hist_len(input int t);
    return HISTORY_BITS >> (TABLES - 1 - t);
  endfunction
  function automatic logic [INDEX_BITS-1:0] table_index(
      input logic [VADDR_WIDTH-1:0] pc, input logic [HISTORY_BITS-1:0] hist, input int t);
    logic [INDEX_BITS-1:0] folded;
    folded = INDEX_BITS'(pc >> (2 + BANK_BITS));
    for (int h = 0; h < HISTORY_BITS; h++) if (h < hist_len(t)) folded[h%INDEX_BITS] ^= hist[h];
    return folded;
  endfunction
  function automatic logic [TAG_WIDTH-1:0] table_tag(
      input logic [VADDR_WIDTH-1:0] pc, input logic [HISTORY_BITS-1:0] hist, input int t);
    logic [TAG_WIDTH-1:0] folded;
    folded = TAG_WIDTH'((pc >> (2 + BANK_BITS + INDEX_BITS)) ^ (pc >> (2 + BANK_BITS)));
    for (int h = 0; h < HISTORY_BITS; h++) begin
      if (h < hist_len(t)) begin
        folded[h%TAG_WIDTH] ^= hist[h];
        folded[((h%(TAG_WIDTH-1))+1)%TAG_WIDTH] ^= hist[h];
      end
    end
    return folded;
  endfunction
  function automatic logic [2:0] train_ctr(input logic [2:0] ctr, input logic taken);
    if (taken) return (ctr == 7) ? ctr : ctr + 3'd1;
    return (ctr == 0) ? ctr : ctr - 3'd1;
  endfunction

  program_counter_t pc_in[NUM_OF_FETCH];
  program_counter_t pending_pc[NUM_OF_FETCH];
  logic pending;
  // history: 問い合わせに使う投機的な履歴.
  // retired_history: コミットした分岐/ジャンプだけで作った履歴(full flushの戻り先).
  logic [HISTORY_BITS-1:0] history, history_next;
  logic [HISTORY_BITS-1:0] retired_history, retired_history_next;
  // 問い合わせに使った履歴(pred_takenと揃えて出力する).
  logic [HISTORY_BITS-1:0] query_hist_q;
  logic initialized;
  logic [INIT_BITS-1:0] init_idx;

  // 学習要求のキュー.
  training_t train_queue[TRAINQ_SIZE];
  logic [TRAINQ_IDX_WIDTH-1:0] trainq_rp, trainq_wp;
  logic [TRAINQ_IDX_WIDTH:0] trainq_num;
  // このサイクルに来た学習要求(古い順).
  training_t training[NUM_OF_GRADUATE];
  // このサイクルに読み出しポートを学習に使うか. 使ったものはtraining_qとして次のサイクルに書き戻す.
  logic train_issue;
  training_t training_q;

  // RAM(1行にNUM_OF_FETCHスロット分).
  logic [BASE_BITS-1:0] base_ridx, base_train_ridx;
  logic [NUM_OF_FETCH-1:0][1:0] base_rdata, base_train_rdata;
  logic base_we;
  logic [BASE_BITS-1:0] base_widx;
  logic [NUM_OF_FETCH-1:0][1:0] base_wdata;
  logic [INDEX_BITS-1:0] tagged_ridx[TABLES], tagged_train_ridx[TABLES];
  entry_t [NUM_OF_FETCH-1:0] tagged_rdata[TABLES], tagged_train_rdata[TABLES];
  logic tagged_we[TABLES];
  logic [INDEX_BITS-1:0] tagged_widx[TABLES];
  entry_t [NUM_OF_FETCH-1:0] tagged_wdata[TABLES];

  // 予測の問い合わせ.
  logic query_any;  // このサイクルに予測で読み出しポートを使うか.
  logic [VADDR_WIDTH-1:0] query_pc;  // 問い合わせるグループのアドレス(有効なスロットのどれか).
  logic [TABLES-1:0][TAG_WIDTH-1:0] query_tag, query_tag_q;
  logic [BANK_WIDTH-1:0] slot_bank_q[NUM_OF_FETCH];
  logic [NUM_OF_FETCH-1:0] query_valid_q;

  ram_1r1w_bram #(
      .RAM_WIDTH(NUM_OF_FETCH * 2),
      .RAM_DEPTH(BASE_ENTRIES)
  ) base_ram (
      .clock(clock),
      .r_en(initialized && query_any),
      .r_ram_idx(base_ridx),
      .r_data(base_rdata),
      .w_en(base_we),
      .w_ram_idx(base_widx),
      .w_mask('1),
      .w_data(base_wdata)
  );
  ram_1r1w_bram #(
      .RAM_WIDTH(NUM_OF_FETCH * 2), .RAM_DEPTH(BASE_ENTRIES)
  ) base_train_ram (
      .clock(clock), .r_en(train_issue), .r_ram_idx(base_train_ridx),
      .r_data(base_train_rdata), .w_en(base_we), .w_ram_idx(base_widx),
      .w_mask('1), .w_data(base_wdata)
  );
  for (genvar t = 0; t < TABLES; t++) begin : g_table
    ram_1r1w_bram #(
        .RAM_WIDTH(NUM_OF_FETCH * $bits(entry_t)),
        .RAM_DEPTH(TAGGED_ENTRIES)
    ) tagged_ram (
        .clock(clock),
        .r_en(initialized && query_any),
        .r_ram_idx(tagged_ridx[t]),
        .r_data(tagged_rdata[t]),
        .w_en(tagged_we[t]),
        .w_ram_idx(tagged_widx[t]),
        .w_mask('1),
        .w_data(tagged_wdata[t])
    );
    ram_1r1w_bram #(
        .RAM_WIDTH(NUM_OF_FETCH * $bits(entry_t)), .RAM_DEPTH(TAGGED_ENTRIES)
    ) tagged_train_ram (
        .clock(clock), .r_en(train_issue), .r_ram_idx(tagged_train_ridx[t]),
        .r_data(tagged_train_rdata[t]), .w_en(tagged_we[t]),
        .w_ram_idx(tagged_widx[t]), .w_mask('1), .w_data(tagged_wdata[t])
    );
  end

  always_comb begin
    pc_in = pc_in_cur;
    if (flush_in || stall_in) pc_in = '{default: '0};
    else if (pending) pc_in = pending_pc;

    query_any = 0;
    query_pc  = '0;
    for (int s = NUM_OF_FETCH - 1; s >= 0; s--) begin
      if (pc_in[s].valid) begin
        query_any = 1;
        query_pc  = pc_in[s].vaddr;
      end
    end
    for (int t = 0; t < TABLES; t++) query_tag[t] = table_tag(query_pc, history, t);

    // Each port reads its own row; prediction never postpones queued training.
    train_issue = initialized && trainq_num != 0;
    base_ridx = base_index(query_pc);
    base_train_ridx = train_queue[trainq_rp].base_idx;
    for (int t = 0; t < TABLES; t++) begin
      tagged_ridx[t] = table_index(query_pc, history, t);
      tagged_train_ridx[t] = train_queue[trainq_rp].idx[t];
    end

    // [2026-12-07] 学習の索引には,予測時に使った履歴(feedback.ghist)を使う.
    // コミット済みの履歴は,takenになった分岐/ジャンプだけをプログラム順に積む.
    retired_history_next = retired_history;
    training = '{default: '0};
    for (int s = 0; s < NUM_OF_GRADUATE; s++) begin
      if (feedback[s].valid) begin
        training[s].valid = 1;
        training[s].taken = feedback[s].taken;
        training[s].slot = bank_of(feedback[s].op_addr);
        training[s].base_idx = base_index(feedback[s].op_addr);
        for (int t = 0; t < TABLES; t++) begin
          training[s].idx[t] = table_index(feedback[s].op_addr, feedback[s].ghist, t);
          training[s].tag[t] = table_tag(feedback[s].op_addr, feedback[s].ghist, t);
        end
        if (feedback[s].taken)
          retired_history_next = ghist_push(retired_history_next, feedback[s].op_addr);
      end
    end
    // 投機的な履歴. full flush > 向き直し の順.
    history_next = history;
    if (flush_full) history_next = retired_history_next;
    else if (ghist_restore.valid) history_next = ghist_restore.ghist;
    else if (ubtb_push.valid) history_next = ghist_push(history, ubtb_push.addr);
  end

  assign pred_ghist = query_hist_q;

  always_comb begin
    pred_taken = '0;
    for (int s = 0; s < NUM_OF_FETCH; s++) begin
      if (query_valid_q[s] && initialized) begin
        pred_taken[s] = base_rdata[slot_bank_q[s]][1];
        // Ascending overwrite selects the longest matching history.
        for (int t = 0; t < TABLES; t++) begin
          if (tagged_rdata[t][slot_bank_q[s]].valid &&
              tagged_rdata[t][slot_bank_q[s]].tag == query_tag_q[t])
            pred_taken[s] = tagged_rdata[t][slot_bank_q[s]].ctr[2];
        end
      end
    end
  end

  // 学習の書き戻し. 読んだ行のうち,学習したスロットのエントリだけを変えて行全体を書く.
  always_comb begin
    automatic int provider = -1;
    automatic logic [BANK_WIDTH-1:0] b = training_q.slot;
    automatic logic prediction = base_train_rdata[b][1];
    automatic logic alternate = base_train_rdata[b][1];
    automatic logic allocated = 0;
    base_we = 0;
    base_widx = '0;
    base_wdata = base_train_rdata;
    for (int t = 0; t < TABLES; t++) begin
      tagged_we[t] = 0;
      tagged_widx[t] = '0;
      tagged_wdata[t] = tagged_train_rdata[t];
    end
    // Sequential scrub preserves RAM inference instead of resetting all bits.
    if (!initialized && !reset) begin
      base_we = int'(init_idx) < BASE_ENTRIES;
      base_widx = BASE_BITS'(init_idx);
      base_wdata = '{default: 2'b01};  // weakly not taken
      for (int t = 0; t < TABLES; t++) begin
        tagged_we[t] = int'(init_idx) < TAGGED_ENTRIES;
        tagged_widx[t] = INDEX_BITS'(init_idx);
        tagged_wdata[t] = '0;
      end
    end else if (initialized && !reset && training_q.valid) begin
      for (int t = 0; t < TABLES; t++) begin
        tagged_widx[t] = training_q.idx[t];
        if (tagged_train_rdata[t][b].valid && tagged_train_rdata[t][b].tag == training_q.tag[t]) begin
          provider   = t;
          alternate  = prediction;
          prediction = tagged_train_rdata[t][b].ctr[2];
        end
      end
      base_we   = 1;
      base_widx = training_q.base_idx;
      if (training_q.taken) base_wdata[b] = (base_train_rdata[b] == 3) ? 2'd3 : base_train_rdata[b] + 2'd1;
      else base_wdata[b] = (base_train_rdata[b] == 0) ? 2'd0 : base_train_rdata[b] - 2'd1;

      for (int t = 0; t < TABLES; t++) begin
        if (t == provider) begin
          tagged_we[t] = 1;
          tagged_wdata[t][b].ctr = train_ctr(tagged_train_rdata[t][b].ctr, training_q.taken);
          if (prediction != alternate) tagged_wdata[t][b].useful = prediction == training_q.taken;
        end
        // Allocate one longer-history entry on a training misprediction.
        if (t > provider && prediction != training_q.taken && !allocated &&
            (!tagged_train_rdata[t][b].valid || !tagged_train_rdata[t][b].useful)) begin
          tagged_we[t] = 1;
          tagged_wdata[t][b] = '{
              valid: 1,
              tag: training_q.tag[t],
              ctr: training_q.taken ? 3'd4 : 3'd3,
              useful: 0
          };
          allocated = 1;
        end
      end
      // Allocation pressure ages useful bits without a full-table reset port.
      if (prediction != training_q.taken && !allocated) begin
        for (int t = 0; t < TABLES; t++) begin
          if (t > provider) begin
            tagged_we[t] = 1;
            tagged_wdata[t][b].useful = 0;
          end
        end
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      initialized <= 0;
      init_idx <= '0;
      history <= '0;
      retired_history <= '0;
      query_hist_q <= '0;
      train_queue <= '{default: '0};
      trainq_rp <= '0;
      trainq_wp <= '0;
      trainq_num <= '0;
      training_q <= '0;
      query_tag_q <= '0;
      slot_bank_q <= '{default: '0};
      query_valid_q <= '0;
      pending <= 0;
      pending_pc <= '{default: '0};
    end else begin
      if (!initialized) begin
        if (int'(init_idx) == INIT_ENTRIES - 1) initialized <= 1;
        else init_idx <= init_idx + 1'b1;
      end
      history <= history_next;
      retired_history <= retired_history_next;
      query_hist_q <= history;

      // 学習キュー. 先頭を読み出したら外し,新しい要求は空きがある分だけ古い順に積む.
      training_q <= train_issue ? train_queue[trainq_rp] : '0;
      begin
        automatic logic [TRAINQ_IDX_WIDTH-1:0] wp = trainq_wp;
        automatic
        logic [TRAINQ_IDX_WIDTH:0]
        num = trainq_num - (TRAINQ_IDX_WIDTH + 1)'(train_issue);
        for (int s = 0; s < NUM_OF_GRADUATE; s++) begin
          if (initialized && training[s].valid && int'(num) < TRAINQ_SIZE) begin
            train_queue[wp] <= training[s];
            wp  = wp + 1'b1;
            num = num + 1'b1;
          end
        end
        trainq_wp  <= wp;
        trainq_num <= num;
        if (train_issue) trainq_rp <= trainq_rp + 1'b1;
      end

      query_tag_q <= query_tag;
      for (int s = 0; s < NUM_OF_FETCH; s++) begin
        slot_bank_q[s]   <= bank_of(pc_in[s].vaddr);
        query_valid_q[s] <= pc_in[s].valid && initialized;
      end
      if (flush_in) begin
        pending <= 0;
        pending_pc <= '{default: '0};
      end else if (stall_in && !pending) begin
        pending <= 1;
        pending_pc <= pc_in_cur;
      end else if (!stall_in) pending <= 0;
    end
  end

`ifdef VERILATOR_COMPILE
  initial begin
    assert (NUM_OF_FETCH > 0 && (NUM_OF_FETCH & (NUM_OF_FETCH - 1)) == 0);
    assert (BASE_ENTRIES >= 2 && (BASE_ENTRIES & (BASE_ENTRIES - 1)) == 0);
    assert (TAGGED_ENTRIES >= 2 && (TAGGED_ENTRIES & (TAGGED_ENTRIES - 1)) == 0);
    assert (TAG_WIDTH >= 2);
  end
`endif  // VERILATOR_COMPILE
endmodule
