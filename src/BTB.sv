`timescale 1ns / 1ps
// Branch Target Buffer
// 39bitの[10:2]をインデックスとして,[20:11]をタグとして用いる.(下2桁はalignされる)
// 38      20      11 10                  2  1  0
// -----------------------------------------------
// |      |   tag    |     index            |    |
// -----------------------------------------------
// あくまで予想であるため,外れてもよい。そのためタグを短くして節約する.
// とりあえずダイレクトマップで行く.後でセットアソシエイティブに変えるかも.
//
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module BTB
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input clock,
    input reset,

    input program_counter_t pc_in_cur[NUM_OF_FETCH],

    output logic [NUM_OF_FETCH-1:0] hit,
    output logic [NUM_OF_FETCH-1:0][VADDR_WIDTH-1:0] addr_out,

    input misprediction_feedback_to_btb_t feedback,

    input logic stall_in,
    input logic flush_in
);

  // ---------------------------------------------------
  // stall用
  // ---------------------------------------------------
  program_counter_t pc_in[NUM_OF_FETCH];

  program_counter_t pc_in_pending[NUM_OF_FETCH];
  logic is_pending;
  program_counter_t pc_in_pending_next[NUM_OF_FETCH];
  logic is_pending_next;

  always_comb begin
    is_pending_next = is_pending;
    pc_in_pending_next = pc_in_pending;

    if (flush_in) begin
      pc_in = '{default: 0};
    end else if (stall_in && !is_pending) begin
      // 新たにstallした場合.
      pc_in_pending_next = pc_in_cur;
      is_pending_next = 1;
      pc_in = '{default: 0};
    end else if (stall_in) begin
      // 継続でstallした場合.
      pc_in = '{default: 0};
    end else if (is_pending) begin
      // stall終了時.
      pc_in = pc_in_pending;
      is_pending_next = 0;
    end else begin
      // 通常時.
      pc_in = pc_in_cur;
    end
  end

  // --------------------------------------------------
  // パラメータ
  // --------------------------------------------------
  localparam int unsigned NUM_OF_BTB_ENTRIES = BTB_ENTRIES;
  localparam int unsigned TAG_WIDTH = 10;

  // BTB
  localparam int unsigned BTB_IDX_WIDTH = $clog2(NUM_OF_BTB_ENTRIES);
  localparam int unsigned BTB_IDX_LSB = 2;
  localparam int unsigned BTB_IDX_MSB = BTB_IDX_LSB + BTB_IDX_WIDTH - 1;


  localparam int unsigned TAG_LSB = BTB_IDX_MSB + 1;
  localparam int unsigned TAG_MSB = TAG_LSB + TAG_WIDTH - 1;


  // BTB用パラメータ.
  localparam int unsigned NUM_OF_BTB_READ_PORT = NUM_OF_FETCH;
  // mispredictionの時しかbtbを更新しないため.
  localparam int unsigned NUM_OF_BTB_WRITE_PORT = 1;

  // バンク.フェッチグループは4*NUM_OF_FETCHバイトに揃っていて,スロットiのpcのインデックスの下位ビットは常にiになる.
  // そこでインデックスの下位ビットでバンクを分け,スロットiはバンクiだけを読む.
  // 読み出しポートごとに表全体を複製する(LVTRAM)必要が無くなり,記憶容量が1/NUM_OF_FETCHになる.
  // バンクの数.
  localparam int unsigned NUM_OF_BTB_BANKS = NUM_OF_FETCH;
  // バンク番号のビット幅.
  localparam int unsigned BTB_BANK_IDX_WIDTH = $clog2(NUM_OF_BTB_BANKS);
  // 1バンクのエントリ数.
  localparam int unsigned NUM_OF_BTB_ENTRIES_IN_BANK = NUM_OF_BTB_ENTRIES / NUM_OF_BTB_BANKS;
  // バンク内のインデックスのビット幅.
  localparam int unsigned BTB_INBANK_IDX_WIDTH = BTB_IDX_WIDTH - BTB_BANK_IDX_WIDTH;

  // インデックスからバンク番号を取り出す.
  function automatic int unsigned btb_bank_of(input logic [BTB_IDX_WIDTH-1:0] idx);
    if (BTB_BANK_IDX_WIDTH == 0) return 0;
    return int'(idx) % NUM_OF_BTB_BANKS;
  endfunction
  // インデックスからバンク内のインデックスを取り出す.
  function automatic logic [BTB_INBANK_IDX_WIDTH-1:0] btb_inbank_idx_of(
      input logic [BTB_IDX_WIDTH-1:0] idx);
    return BTB_INBANK_IDX_WIDTH'(idx >> BTB_BANK_IDX_WIDTH);
  endfunction

  // --------------------------------------------------
  // btb本体
  // --------------------------------------------------
  typedef struct packed {
    logic valid;
    logic [TAG_WIDTH-1:0] tag;
    logic [VADDR_WIDTH-1:0] target_addr;
  } btb_t;
  btb_t btb_table[NUM_OF_BTB_ENTRIES];

  // 
  logic btb_r_en[NUM_OF_BTB_READ_PORT];
  logic [BTB_IDX_WIDTH-1:0] btb_r_ram_idx[NUM_OF_BTB_READ_PORT];
  logic [$bits(btb_t)-1:0] btb_r_bit_data[NUM_OF_BTB_READ_PORT];

  logic btb_w_en[NUM_OF_BTB_WRITE_PORT];
  logic [BTB_IDX_WIDTH-1:0] btb_w_ram_idx[NUM_OF_BTB_WRITE_PORT];
  logic [$bits(btb_t)-1:0] btb_w_bit_data[NUM_OF_BTB_WRITE_PORT];

  // lvtramの入力系がbit列なので構造体を扱う場合は変換が必要.
  // ビット列のbtb_r_bit_dataに対して,こちらは構造体の形になっている.
  btb_t btb_r_data[NUM_OF_BTB_READ_PORT];
  btb_t btb_w_data[NUM_OF_BTB_WRITE_PORT];

  // 構造体とビット列の変換
  always_comb begin
    for (int unsigned port_idx = 0; port_idx < NUM_OF_BTB_READ_PORT; port_idx++) begin
      btb_r_data[port_idx] = btb_t'(btb_r_bit_data[port_idx]);
    end
    for (int unsigned port_idx = 0; port_idx < NUM_OF_BTB_WRITE_PORT; port_idx++) begin
      btb_w_bit_data[port_idx] = btb_w_data[port_idx];
    end
  end

  // バンクごとの1R1Wのram.読み出しはスロット(=バンク)ごと,書き込みは書き込みポート0のバンクにだけ行う.
  for (genvar bank_idx = 0; bank_idx < NUM_OF_BTB_BANKS; bank_idx++) begin : g_btb_bank
    // このバンクへの書き込み有効.
    logic bank_w_en;
    assign bank_w_en = btb_w_en[0] && (btb_bank_of(btb_w_ram_idx[0]) == bank_idx);

    ram_1r1w_bram #(
        .RAM_WIDTH($bits(btb_t)),
        .RAM_DEPTH(NUM_OF_BTB_ENTRIES_IN_BANK)
    ) btb_bank (
        .clock(clock),
        .r_en(btb_r_en[bank_idx]),
        .r_ram_idx(btb_inbank_idx_of(btb_r_ram_idx[bank_idx])),
        .r_data(btb_r_bit_data[bank_idx]),
        .w_en(bank_w_en),
        .w_ram_idx(btb_inbank_idx_of(btb_w_ram_idx[0])),
        .w_mask('1),
        .w_data(btb_w_bit_data[0])
    );
  end



  program_counter_t pc_in_prev[NUM_OF_FETCH];

  // addr_inの入力.
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      btb_r_en[i] = 1;
      btb_r_ram_idx[i] = pc_in[i].vaddr[BTB_IDX_MSB:BTB_IDX_LSB];
    end
  end

  // 読み出した内容のタグを照会して出力.
  always_comb begin
    hit = '{default: 0};
    addr_out = '{default: 0};
    for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
      // スロットiはバンクiしか読まないので,pcのバンクがiでない場合(stall,flush中にpcが0になった場合だけ)は当たりにしない.
      if (btb_r_data[i].valid && pc_in_prev[i].vaddr[TAG_MSB:TAG_LSB] == btb_r_data[i].tag &&
          btb_bank_of(
              pc_in_prev[i].vaddr[BTB_IDX_MSB:BTB_IDX_LSB]
          ) == i) begin
        hit[i] = 1;
        addr_out[i] = btb_r_data[i].target_addr;
      end
    end
  end

  // 更新.
  always_comb begin
    btb_w_en = '{default: 0};
    btb_w_ram_idx = '{default: 0};
    btb_w_data = '{default: 0};
    if (feedback.valid) begin
      btb_w_en[0] = 1;
      btb_w_ram_idx[0] = feedback.op_addr[BTB_IDX_MSB:BTB_IDX_LSB];
      btb_w_data[0] = '{
          valid: 1,
          tag: feedback.op_addr[TAG_MSB:TAG_LSB],
          target_addr: feedback.dest_addr
      };
    end
  end


  always_ff @(posedge clock) begin
    if (reset) begin
      // pending
      is_pending <= 0;
      pc_in_pending <= '{default: 0};

      pc_in_prev <= '{default: 0};

    end else if (flush_in) begin
      // pending
      is_pending <= 0;
      pc_in_pending <= '{default: 0};

      pc_in_prev <= '{default: 0};

    end else begin
      //pending
      is_pending <= is_pending_next;
      pc_in_pending <= pc_in_pending_next;

      pc_in_prev <= pc_in;
    end
  end


endmodule
