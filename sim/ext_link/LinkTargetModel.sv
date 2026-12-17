`timescale 1ns / 1ps
// [2026-12-15] ExtLink(ASIC側)の相手となるFPGA側の動作モデル(シミュレーション専用).
// プロトコルはsrc/ExtLink.svの先頭のコメントを参照.
// link_clkの立ち上がりで入力をサンプルし,出力を変える.
// req_readyと応答のビートの間隔,処理の遅延はランダムに揺らす.

module LinkTargetModel #(
    parameter int unsigned W = 16,
    // 1要求あたりの処理遅延(link_clkのサイクル数)の最大値.
    parameter int unsigned MAX_DELAY = 8,
    parameter int unsigned CMD_QUEUE_DEPTH = 8
) (
    input logic link_clk,
    input logic reset,

    input  logic [W-1:0] req_data,
    input  logic         req_valid,
    input logic req_first,
    output logic rsp_first,
    output logic         req_ready,
    output logic [W-1:0] rsp_data,
    output logic         rsp_valid
);

  typedef struct {
    bit [1:0]  cmd;
    bit        ext;
    bit [28:0] waddr;  // 8B単位のアドレス
    bit [63:0] data;
    bit [255:0] data32;
    bit [7:0]  mask;
    int        delay;
  } cmd_t;

  // 8B単位のメモリ. 書かれていない場所は初期値の関数で決まる.
  bit [63:0] mem[bit [28:0]];

  function automatic bit [63:0] init_value(input bit [28:0] waddr);
    bit [31:0] a;
    a = {waddr, 3'b000};
    return {a ^ 32'hdead_beef, a};
  endfunction

  function automatic bit [63:0] read_word(input bit [28:0] waddr);
    if (mem.exists(waddr)) return mem[waddr];
    return init_value(waddr);
  endfunction

  bit [287:0] rx_buf;
  int rx_bits;
  cmd_t q[$];

  // 送信中の応答
  bit [255:0] tx_buf;
  int tx_beats_left;
  bit first_pending;
  bit [255:0] tx_pending[$];
  int tx_pending_beats[$];

  int num_reads;
  int num_writes;
  int num_line_reads;
  int num_line_writes;
  // 受け取った要求の記録 ({cmd, 8B単位のアドレス}). テストベンチが順番の確認に使う.
  bit [30:0] rx_log[$];

  always @(posedge link_clk or posedge reset) begin
    if (reset) begin
      req_ready <= 0;
      rsp_valid <= 0;
        rsp_first <= 0;
      rsp_data <= '0;
      rx_buf = '0;
      rx_bits = 0;
      q.delete();
      tx_pending.delete();
      tx_pending_beats.delete();
      tx_beats_left = 0;
      num_reads = 0;
      num_writes = 0;
      num_line_reads = 0;
      num_line_writes = 0;
    end else begin
      // ---- 要求の受信 ----
      if (req_valid && req_ready) begin
        if (req_first != (rx_bits == 0)) $fatal(1, "Invalid request boundary");
        rx_buf[rx_bits+:W] = req_data;
        rx_bits += W;
        if ((rx_bits == 32 && rx_buf[31] == 0) || (rx_bits == 96 && rx_buf[31:29] == 3'b100) ||
            (rx_bits == 128 && rx_buf[31:30] == 2'b11) || rx_bits == 288) begin
          cmd_t c;
          c.cmd = rx_buf[31:30];
          c.ext = rx_buf[29];
          c.waddr = rx_buf[28:0];
          c.data = rx_buf[95:32];
          c.mask = rx_buf[103:96];
          c.data32 = rx_buf[287:32];
          c.delay = $urandom_range(MAX_DELAY, 0);
          if (c.cmd == 2'b11 && rx_buf[127:104] != 0) begin
            $error("[LinkTargetModel] reserved mask bits are set");
          end
          if (rx_buf[29] != 0 && rx_buf[30] == 1'b1) begin  // cmd 01, 11 には ext は無い
            $error("[LinkTargetModel] reserved header bit is set");
          end
          if (rx_buf[29] && rx_buf[1:0] != 0) begin
            $error("[LinkTargetModel] 32B read is not aligned");
          end
          q.push_back(c);
          rx_log.push_back({c.cmd, c.waddr});
          if (c.cmd == 2'b00 && c.ext) num_line_reads++;
          if (c.cmd == 2'b10 && c.ext) num_line_writes++;
          rx_buf = '0;
          rx_bits = 0;
        end
      end
      req_ready <= (q.size() < CMD_QUEUE_DEPTH) && ($urandom_range(3, 0) != 0);

      // ---- 要求の処理 (受け取った順) ----
      if (q.size() != 0) begin
        if (q[0].delay > 0) begin
          q[0].delay--;
        end else begin
          cmd_t c;
          c = q.pop_front();
          case (c.cmd)
            2'b00: begin
              if (c.ext) begin
                tx_pending.push_back({read_word(c.waddr + 3), read_word(c.waddr + 2),
                                      read_word(c.waddr + 1), read_word(c.waddr)});
                tx_pending_beats.push_back(256 / W);
              end else begin
                tx_pending.push_back({192'h0, read_word(c.waddr)});
                tx_pending_beats.push_back(64 / W);
              end
              num_reads++;
            end
            2'b01: begin
              tx_pending.push_back({128'h0, read_word(c.waddr + 1), read_word(c.waddr)});
              tx_pending_beats.push_back(128 / W);
              num_reads++;
            end
            2'b10: begin
              if (c.ext) begin
                for (int k = 0; k < 4; k++) mem[c.waddr+k] = c.data32[k*64+:64];
              end else begin
                mem[c.waddr] = c.data;
              end
              num_writes++;
            end
            2'b11: begin
              bit [63:0] v;
              v = read_word(c.waddr);
              for (int b = 0; b < 8; b++) begin
                if (c.mask[b]) v[b*8+:8] = c.data[b*8+:8];
              end
              mem[c.waddr] = v;
              num_writes++;
            end
            default: ;
          endcase
        end
      end

      // ---- 応答の送信 ----
      if (tx_beats_left == 0 && tx_pending.size() != 0) begin
        tx_buf = tx_pending.pop_front();
        tx_beats_left = tx_pending_beats.pop_front();
        first_pending = 1;
      end
      if (tx_beats_left != 0 && $urandom_range(3, 0) != 0) begin
        rsp_valid <= 1;
        rsp_first <= first_pending;
        first_pending = 0;
        rsp_data <= tx_buf[W-1:0];
        tx_buf = tx_buf >> W;
        tx_beats_left--;
      end else begin
        rsp_valid <= 0;
        rsp_first <= 0;
        rsp_data <= '0;
      end
    end
  end

endmodule
