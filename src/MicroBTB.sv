`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

// -----------------------------------------------------------------------------------------------
// [2026-12-07] マイクロBTB(uBTB).
// 変更前は,taken分岐の飛び先がst3(IFQ)で分かってからpcgenを向け直していたため,
// 予測が当たっていてもtaken分岐1つにつき1サイクル(fall-throughのフェッチグループ1つ)が無駄になっていた.
// uBTBはpcgenの出力(st1のpc)を組み合わせ回路で引き,次のサイクルのpcを直接飛び先にする.
//  - フェッチグループ単位の全連想(UBTB_ENTRIESエントリ,FF). 各エントリは飛んだスロット,飛び先,2bitカウンタを持つ.
//  - uBTBが変えるのは次のpcだけで,グループ内の命令の有効/無効はIFQが従来通り正しい予測で決める.
//  - IFQは,uBTBの結果(pred_out)と正しい予測(予測器+BTB)を比べ,違えば従来通りflushで直す.
//  - 学習はIFQから毎グループ受け取る(update). 飛んだらエントリを登録/強化し,飛ばなければカウンタを下げる.
//  - st2の各モジュール(予測器など)がこのサイクルにこのグループを処理する(stall,pending,flushでない)ときだけ使う.
//    そうすれば,予測器の履歴を同じサイクルに積める(push_pc).
// -----------------------------------------------------------------------------------------------
module MicroBTB
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,

    // pcgenの出力(st1).
    input program_counter_t pc_in_cur[NUM_OF_FETCH],
    // st2のstall/flush(予測器,BTB,PCBypassと同じもの).
    input logic stall_in,
    input logic flush_in,

    // pcgenへ: 次のpcを飛び先にする(組み合わせ回路).
    output addr_with_valid_t redirect,
    // 予測器へ: 履歴に積む命令のアドレス(組み合わせ回路).
    output addr_with_valid_t push_pc,
    // IFQへ: PCBypassの出力と同じサイクルに出る.
    output ubtb_pred_t pred_out,

    // IFQからの学習.
    input ubtb_update_t update
);
  localparam int unsigned GROUP_LSB = $clog2(4 * NUM_OF_FETCH);
  localparam int unsigned TAG_WIDTH = VADDR_WIDTH - GROUP_LSB;
  localparam int unsigned IDX_WIDTH = $clog2(UBTB_ENTRIES);
  localparam int unsigned SLOT_WIDTH = $clog2(NUM_OF_FETCH);

  typedef struct packed {
    logic valid;
    logic [TAG_WIDTH-1:0] tag;
    logic [SLOT_WIDTH-1:0] slot;
    logic [VADDR_WIDTH-1:0] target;
    logic [1:0] ctr;  // 2以上なら飛ぶ.
  } ubtb_entry_t;
  ubtb_entry_t entries[UBTB_ENTRIES];
  ubtb_entry_t entries_next[UBTB_ENTRIES];
  logic [IDX_WIDTH-1:0] victim_rr, victim_rr_next;

  // st2のpending(PCBypassなどと同じ論理).
  logic is_pending;

  // ---------------------------------------------------------------------------------
  // 予測
  // ---------------------------------------------------------------------------------
  ubtb_pred_t pred;
  always_comb begin
    automatic logic [TAG_WIDTH-1:0] tag = pc_in_cur[0].vaddr[VADDR_WIDTH-1:GROUP_LSB];
    pred = '{default: 0};
    redirect = '{default: 0};
    push_pc = '{default: 0};
    for (int unsigned e = 0; e < UBTB_ENTRIES; e++) begin
      if (entries[e].valid && entries[e].tag == tag && entries[e].ctr[1] && pc_in_cur[entries[e].slot].valid) begin
        pred = '{taken: 1, slot: entries[e].slot, target: entries[e].target};
      end
    end
    if (!(flush_in || stall_in || is_pending) && pred.taken) begin
      redirect = '{valid: 1, addr: pred.target};
      push_pc  = '{valid: 1, addr: pc_in_cur[pred.slot].vaddr};
    end
  end

  // ---------------------------------------------------------------------------------
  // 学習
  // ---------------------------------------------------------------------------------
  always_comb begin
    automatic logic [TAG_WIDTH-1:0] tag = update.group_vaddr[VADDR_WIDTH-1:GROUP_LSB];
    automatic logic match = 0;
    automatic logic [IDX_WIDTH-1:0] match_idx = 0;
    automatic logic free_found = 0;
    automatic logic [IDX_WIDTH-1:0] free_idx = 0;
    automatic logic [IDX_WIDTH-1:0] w_idx = 0;
    entries_next   = entries;
    victim_rr_next = victim_rr;
    for (int unsigned e = 0; e < UBTB_ENTRIES; e++) begin
      if (entries[e].valid && entries[e].tag == tag) begin
        match = 1;
        match_idx = IDX_WIDTH'(e);
      end
      if (!entries[e].valid && !free_found) begin
        free_found = 1;
        free_idx   = IDX_WIDTH'(e);
      end
    end
    if (update.valid) begin
      if (update.taken) begin
        if (match && entries[match_idx].slot == update.slot && entries[match_idx].target == update.target) begin
          if (entries[match_idx].ctr != 2'd3)
            entries_next[match_idx].ctr = entries[match_idx].ctr + 2'd1;
        end else begin
          // 新規登録,または飛び先/スロットの置き換え. 次からすぐ飛ぶようにctr=2にする.
          w_idx = match ? match_idx : (free_found ? free_idx : victim_rr);
          entries_next[w_idx] = '{
              valid: 1,
              tag: tag,
              slot: update.slot,
              target: update.target,
              ctr: 2'd2
          };
          if (!match && !free_found) victim_rr_next = victim_rr + IDX_WIDTH'(1);
        end
      end else if (match) begin
        if (entries[match_idx].ctr != 2'd0)
          entries_next[match_idx].ctr = entries[match_idx].ctr - 2'd1;
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      entries <= '{default: 0};
      victim_rr <= '0;
      is_pending <= 0;
      pred_out <= '{default: 0};
    end else begin
      entries   <= entries_next;
      victim_rr <= victim_rr_next;
      if (flush_in) begin
        is_pending <= 0;
        pred_out   <= '{default: 0};
      end else begin
        if (stall_in && !is_pending) is_pending <= 1;
        else if (!stall_in) is_pending <= 0;
        // このサイクルにst2が処理したグループ(=次のサイクルのPCBypassの出力)に対する予測.
        pred_out <= redirect.valid ? pred : '{default: 0};
      end
    end
  end
endmodule
