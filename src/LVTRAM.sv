

`timescale 1ns / 1ps
// LVTRAM
// 読み込みポート,書き込みポートの数を自由に設定できるRAM
// ただし,bram(sram,lutram)は読み込みポート数*書き込みポート数だけ必要.
// https://msyksphinz.hatenablog.com/entry/2023/12/07/040000
//
// 同じクロックでramの同じアドレスに対して書き込みと読み込みを同時に行う時,
// 書き込みから読み込みにデータをバイパスすることを保証する.
// 複数回書き込みが行われた場合は最もwrite_port_idxの大きいものを返す.
// vivadoではRW_ADDR_COLLISIONをyesにすればそれは保証されるが,sramへの移植も考えてバイパス回路を実装する.
//
// ASIC向け(ASIC_COMPILE)でRAM_DEPTHがASIC_FF_RF_MAX_DEPTH以下の場合は,
// 1R1Wのramを複製するLVT方式ではなく,FFを1組だけ持つ多ポートのレジスタファイル(g_ff_rf)で実装する.
// ASICではSRAMマクロの複製よりもFF+MUXのほうが小さいため.
// それ以外(FPGA向け,またはASIC向けでも深い配列)は従来のLVT方式(g_lvt)で実装する.
// どちらの実装でも次の振る舞いは同じ.
//   - 読み出しはr_enを立てた次のサイクルにr_dataに出る.r_enが0の間は直前に読んだ値を保持する.
//   - 同じサイクルの書き込みは読み出しにバイパスされる.
//   - 同じアドレスへの同時書き込みは,最もwrite_port_idxの大きいものが残る.
// ただしg_ff_rfでASIC_FF_RF_RESET=0の場合,リセット後に一度も書いていないアドレスの値は不定になる.
//
// TODO: interfaceでつなげるべきだったなこれ.
// というか全体的に読みにくすぎる.write_portとかread_portとか.
//
// マスクは無い.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module LVTRAM #(
    parameter int unsigned RAM_WIDTH = 100,
    parameter int unsigned RAM_DEPTH = 64,
    // RAM_WIDTH_BYTEはマスク用なのでバイト単位で切り上げ.
    // parameter int unsigned RAM_WIDTH_BYTE = (RAM_WIDTH+7) / 8,
    parameter int unsigned RAM_IDX_WIDTH = $clog2(RAM_DEPTH),

    parameter int unsigned NUM_OF_READ_PORT  = 4,
    parameter int unsigned NUM_OF_WRITE_PORT = 7,

    // tohostの確認の為.
    parameter int unsigned IS_DCACHE = 0,

    // lutramかbramか.
    parameter logic IS_BRAM = 1,

    // ASIC向けで,FFのレジスタファイルとして実装する最大の深さ.これより深い配列はLVT方式(SRAMの複製)のまま.
    parameter int unsigned ASIC_FF_RF_MAX_DEPTH = 64,

    // ASIC向けのFFレジスタファイルで,リセット時に中身を0にするか.
    // 1: FPGAのBRAMの初期値0と同じ振る舞いにする(初期値0に依存する配列向け).
    // 0: リセットしない(中身は不定).リセット用のゲートが無くなり面積が減る.書く前に読まない配列にだけ使う.
    parameter bit ASIC_FF_RF_RESET = 1
) (
    input logic clock,
    input logic reset,


    input logic r_en[NUM_OF_READ_PORT],
    input logic [RAM_IDX_WIDTH-1:0] r_ram_idx[NUM_OF_READ_PORT],
    output logic [RAM_WIDTH-1:0] r_data[NUM_OF_READ_PORT],

    input logic w_en[NUM_OF_WRITE_PORT],
    input logic [RAM_IDX_WIDTH-1:0] w_ram_idx[NUM_OF_WRITE_PORT],
    input logic [RAM_WIDTH-1:0] w_data[NUM_OF_WRITE_PORT]
);

  // FFのレジスタファイルで実装するか(1ならg_ff_rf,0ならg_lvt).
`ifdef ASIC_COMPILE
  localparam bit USE_FF_RF = (RAM_DEPTH <= ASIC_FF_RF_MAX_DEPTH);
`else
  localparam bit USE_FF_RF = 0;
`endif

  generate
    if (USE_FF_RF) begin : g_ff_rf
      // --------------------------------------------------------
      // FFによる多ポートレジスタファイル(ASIC向け)
      // --------------------------------------------------------
      // 記憶素子は1組だけ持ち,書き込みポートは行ごとの選択MUX,読み出しポートは行を選ぶMUXで増やす.

      // RAM本体(FF).
      logic [RAM_WIDTH-1:0] ram[RAM_DEPTH];
      // このサイクルの書き込みを反映したRAMの値.ramのFFの入力であり,読み出し(バイパス込み)もここから行う.
      logic [RAM_WIDTH-1:0] ram_next[RAM_DEPTH];
      // 読み出しデータを保持するレジスタ.r_enが0の間は値を保持する.
      logic [RAM_WIDTH-1:0] r_data_q[NUM_OF_READ_PORT];

      // 書き込み: 行ごとに,どの書き込みポートが自分に書くかを判定してデータを選ぶ.
      always_comb begin
        for (int unsigned row = 0; row < RAM_DEPTH; row++) begin
          // 各書き込みポートがこの行に書くか.
          automatic logic [NUM_OF_WRITE_PORT-1:0] hit;
          // 優先度を反映したhit.同じ行に複数書き込みがある場合,最もwrite_port_idxの大きいものだけが立つ.
          automatic logic [NUM_OF_WRITE_PORT-1:0] hit_pri;
          // より大きいwrite_port_idxのポートが既にこの行に書いているか.
          automatic logic hit_by_later_port;
          // この行に書き込むデータ(hit_priが1本だけ立つので,AND-ORで選べる).
          automatic logic [RAM_WIDTH-1:0] w_data_sel;
          // 書き込みが無い場合に残す値.ASIC_FF_RF_RESETが1ならリセット中は0にする(FPGAのBRAMの初期値0に合わせる).
          automatic logic [RAM_WIDTH-1:0] keep_data;

          for (
              int unsigned write_port_idx = 0;
              write_port_idx < NUM_OF_WRITE_PORT;
              write_port_idx++
          ) begin
            hit[write_port_idx] = w_en[write_port_idx] &&
                (w_ram_idx[write_port_idx] == RAM_IDX_WIDTH'(row));
          end

          hit_by_later_port = 0;
          for (int write_port_idx = NUM_OF_WRITE_PORT - 1; write_port_idx >= 0; write_port_idx--) begin
            hit_pri[write_port_idx] = hit[write_port_idx] && !hit_by_later_port;
            hit_by_later_port = hit_by_later_port | hit[write_port_idx];
          end

          w_data_sel = '0;
          for (
              int unsigned write_port_idx = 0;
              write_port_idx < NUM_OF_WRITE_PORT;
              write_port_idx++
          ) begin
            w_data_sel = w_data_sel | ({RAM_WIDTH{hit_pri[write_port_idx]}} & w_data[write_port_idx]);
          end

          keep_data = (ASIC_FF_RF_RESET && reset) ? '0 : ram[row];
          ram_next[row] = (|hit) ? w_data_sel : keep_data;
        end
      end

      // 読み出し: 書き込みを反映した値を,r_enのときだけレジスタに取り込む.
      always_ff @(posedge clock) begin
        ram <= ram_next;

        for (int unsigned read_port_idx = 0; read_port_idx < NUM_OF_READ_PORT; read_port_idx++) begin
          if (r_en[read_port_idx]) begin
            r_data_q[read_port_idx] <= ram_next[r_ram_idx[read_port_idx]];
          end else if (ASIC_FF_RF_RESET && reset) begin
            r_data_q[read_port_idx] <= '0;
          end
        end
      end

      always_comb begin
        for (int unsigned read_port_idx = 0; read_port_idx < NUM_OF_READ_PORT; read_port_idx++) begin
          r_data[read_port_idx] = r_data_q[read_port_idx];
        end
      end

    end else begin : g_lvt
      // --------------------------------------------------------
      // LVT方式(FPGA向け,またはASIC向けの深い配列)
      // --------------------------------------------------------

      localparam int unsigned NUM_OF_BANKS = NUM_OF_READ_PORT * NUM_OF_WRITE_PORT;

      // 同じデータを保存しているバンクをまとめたクラスタ(Same Data Cluster)に含まれるバンクの数.
      // これはNUM_OF_READ_PORTと等しい.
      // 1つのクラスタにはNUM_OF_READ_PORT個のバンクが含まれる.
      localparam int unsigned NUM_OF_BANK_IN_SD_CLUSTER = NUM_OF_READ_PORT;
      localparam int unsigned NUM_OF_SD_CLUSTER = NUM_OF_WRITE_PORT;

      localparam int unsigned SD_CLUSTER_IDX_WIDTH = (NUM_OF_SD_CLUSTER == 1) ? 1 : $clog2(
          NUM_OF_SD_CLUSTER
      );
      localparam int unsigned  BANK_IN_SD_CLUSTER_IDX_WIDTH = (NUM_OF_BANK_IN_SD_CLUSTER == 1) ? 1 : $clog2(
          NUM_OF_BANK_IN_SD_CLUSTER
      );


      // --------------------------------------------------------
      // RAM本体
      // --------------------------------------------------------
      // 1R+1Wのramを並べる.
      // (* ram_style = "block" *)
      // logic [RAM_WIDTH-1:0] ram[NUM_OF_SD_CLUSTER][NUM_OF_BANK_IN_SD_CLUSTER][RAM_DEPTH];

      // r_data_multiway[read_port_idx][write_port_idx]
      logic [RAM_WIDTH-1:0] r_data_multiway[NUM_OF_BANK_IN_SD_CLUSTER][NUM_OF_SD_CLUSTER];

      for (
          genvar ram_read_port_idx = 0;
          ram_read_port_idx < NUM_OF_BANK_IN_SD_CLUSTER;
          ram_read_port_idx++
      ) begin : g_read_port_idx
        for (
            genvar ram_write_port_idx = 0;
            ram_write_port_idx < NUM_OF_SD_CLUSTER;
            ram_write_port_idx++
        ) begin : g_write_port_idx
          if (IS_BRAM) begin : g_bram
            // bram
            ram_1r1w_bram #(
                .RAM_WIDTH(RAM_WIDTH),
                .RAM_DEPTH(RAM_DEPTH)
            ) dualport_ram (
                .clock(clock),
                .r_en(r_en[ram_read_port_idx]),
                .r_ram_idx(r_ram_idx[ram_read_port_idx]),
                .r_data(r_data_multiway[ram_read_port_idx][ram_write_port_idx]),
                .w_en(w_en[ram_write_port_idx]),
                .w_ram_idx(w_ram_idx[ram_write_port_idx]),
                .w_mask('1),
                .w_data(w_data[ram_write_port_idx])
            );
          end else begin : g_lutram
            // lut
            ram_1r1w_lutram #(
                .RAM_WIDTH(RAM_WIDTH),
                .RAM_DEPTH(RAM_DEPTH)
            ) dualport_ram (
                .clock(clock),
                .r_en(r_en[ram_read_port_idx]),
                .r_ram_idx(r_ram_idx[ram_read_port_idx]),
                .r_data(r_data_multiway[ram_read_port_idx][ram_write_port_idx]),
                .w_en(w_en[ram_write_port_idx]),
                .w_ram_idx(w_ram_idx[ram_write_port_idx]),
                .w_data(w_data[ram_write_port_idx])
            );
          end
        end
      end

      // ------------------------------------------------------
      // LVT (Live Value Table)
      // ------------------------------------------------------
      // ram_idxに対応するデータがどのnr1w_blockに存在するかを記録するテーブル.
      // 4R+4Wが必要なのでlutramではなくffで実装.
      logic [SD_CLUSTER_IDX_WIDTH-1:0] lvt[RAM_DEPTH];

      typedef struct packed {
        logic valid;
        logic [RAM_IDX_WIDTH-1:0] ram_idx;
        logic [SD_CLUSTER_IDX_WIDTH-1:0] cluster_idx;
      } lvt_update_t;

      lvt_update_t lvt_update[NUM_OF_WRITE_PORT];

      // Capture the selected bank together with each enabled RAM read.
      // Looking up the live LVT while idle would change a held output on writes.
      logic [SD_CLUSTER_IDX_WIDTH-1:0] read_cluster_idx[NUM_OF_READ_PORT];

      // read_raw_data, lvt => r_data
      always_comb begin
        for (int unsigned read_port_idx = 0; read_port_idx < NUM_OF_READ_PORT; read_port_idx++) begin
          r_data[read_port_idx] = r_data_multiway[read_port_idx][read_cluster_idx[read_port_idx]];
        end
      end

      // lvtのアップデート
      always_comb begin
        // lvt_next = lvt;
        // for (
        //     int unsigned write_port_idx = 0; write_port_idx < NUM_OF_WRITE_PORT; write_port_idx++
        // ) begin
        //   if (w_en[write_port_idx]) begin
        //     lvt_next[w_ram_idx[write_port_idx]] = SD_CLUSTER_IDX_WIDTH'(write_port_idx);
        //   end
        // end

        lvt_update = '{default: 0};
        for (
            int unsigned write_port_idx = 0; write_port_idx < NUM_OF_WRITE_PORT; write_port_idx++
        ) begin
          if (w_en[write_port_idx]) begin
            lvt_update[write_port_idx] = '{
                valid: 1,
                ram_idx: w_ram_idx[write_port_idx],
                cluster_idx: SD_CLUSTER_IDX_WIDTH'(write_port_idx)
            };
          end
        end

      end


      always_ff @(posedge clock) begin
        if (reset) begin
          lvt <= '{default: 0};
          read_cluster_idx <= '{default: 0};
        end else begin

          // 更新.
          for (
              int unsigned write_port_idx = 0; write_port_idx < NUM_OF_WRITE_PORT; write_port_idx++
          ) begin
            if (lvt_update[write_port_idx].valid) begin
              lvt[lvt_update[write_port_idx].ram_idx] <= lvt_update[write_port_idx].cluster_idx;
            end
          end
          for (int unsigned r = 0; r < NUM_OF_READ_PORT; r++) begin
            if (r_en[r]) begin
              read_cluster_idx[r] <= lvt[r_ram_idx[r]];
              // Same-cycle writes bypass the LVT, with the highest port winning.
              for (int unsigned w = 0; w < NUM_OF_WRITE_PORT; w++) begin
                if (w_en[w] && w_ram_idx[w] == r_ram_idx[r]) begin
                  read_cluster_idx[r] <= SD_CLUSTER_IDX_WIDTH'(w);
                end
              end
            end
          end


        end
      end
    end
  endgenerate



endmodule
