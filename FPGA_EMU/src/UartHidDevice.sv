`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

// [2026-12-19] UARTで送られてくるキーボード/マウスのイベントを,MMIOデバイスと割り込みにする.
//
// コンソールと同じUARTの受信データの中から,次のパケットだけを抜き取る. それ以外の文字はそのまま
// コンソール(uart_device)へ流す. ヘッダの 0xFD..0xFF はUTF-8の文字列には現れないので,
// 端末から打った文字とは混ざらない. パケットの中身は 7bit (0x00..0x7F) だけを使う.
//
//   キーボード   : FF  c1 c0 v          code = {c1, c0} (14bit, Linuxの KEY_* の番号)
//                                       v = 0:離した 1:押した 2:リピート
//   マウス(相対): FE  b dx dy wh        b[2:0] = {中, 右, 左} ボタン.
//                                       dx, dy, wh は 値+64 (-64..63). dyは下向きが正.
//   マウス(絶対): FD  b x1 x0 y1 y0     x = {x1[4:0], x0} (12bit), y も同じ. 画面左上が(0,0).
//
// パケットの途中で 0x80 以上のヘッダ以外の文字が来たり,TIMEOUT_CYCLES の間次の文字が来なかったときは
// そのパケットを捨てる (その文字はコンソールへ流す).
//
// レジスタ (EXTDEV_BASE = 0x1000_3000 からのオフセット. lw/sw でアクセスする):
//   0x00 STATUS  R  : [0] キーボードFIFOが空でない [1] マウスFIFOが空でない
//                     [8] キーボードFIFOあふれ [9] マウスFIFOあふれ
//                     [20:16] キーボードFIFOの個数 [28:24] マウスFIFOの個数
//                W  : [9:8] に1を書くとあふれのフラグを消す
//   0x04 IRQ_EN  RW : [0] キーボード [1] マウス. FIFOが空でない間 irq を出す(レベル).
//   0x08 KBD     R  : 1個取り出す. [31] 有効 [17:16] v [13:0] code. 空なら0.
//   0x0C MOUSE   R  : 1個取り出す. [31] 有効 [30] 絶対座標 [26:24] ボタン
//                     相対: [23:16] wh [15:8] dy [7:0] dx (符号付き8bit)
//                     絶対: [23:12] y [11:0] x
//                     空なら0.
//   0x10 ID      R  : 0x4849_4431 ("HID1")
module UartHidDevice
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    parameter int unsigned FIFO_DEPTH = 16,
    parameter int unsigned TIMEOUT_CYCLES = CLK_HZ / 16
) (
    input logic clock,
    input logic reset,

    // UARTの受信データ (uart_debug / SimUart から)
    input  logic [7:0] in_data,
    input  logic       in_valid,
    output logic       in_ready,
    // パケット以外の文字 (CoreSystem の rx へ)
    output logic [7:0] out_data,
    output logic       out_valid,
    input  logic       out_ready,

    // PS USB host からの1イベント。bit31 はマウス選択。FIFOが空くまで保持する。
    input logic [31:0] usb_data,
    input logic usb_toggle,
    output logic usb_ack,

    // mmio
    input  device_req_t req_in,
    output device_res_t res_out,
    output logic irq
);
  localparam logic [31:0] DEVICE_ID = 32'h4849_4431;
  localparam int unsigned IDX_W = $clog2(FIFO_DEPTH);
  localparam int unsigned CNT_W = $clog2(FIFO_DEPTH + 1);
  localparam int unsigned TIMEOUT_W = $clog2(TIMEOUT_CYCLES + 1);

  // ------------------------------
  // パケットの解析
  // ------------------------------
  typedef enum logic [1:0] {
    PKT_NONE,
    PKT_KBD,
    PKT_MREL,
    PKT_MABS
  } pkt_e;

  pkt_e pkt;
  logic [2:0] pkt_idx;
  logic [6:0] pkt_buf[4];  // 最後の1byteは pkt_buf に入れずに使う
  logic [TIMEOUT_W-1:0] idle_cnt;

  function automatic logic [2:0] payload_len(input pkt_e p);
    case (p)
      PKT_KBD: return 3'd3;
      PKT_MREL: return 3'd4;
      PKT_MABS: return 3'd5;
      default: return 3'd0;
    endcase
  endfunction

  logic is_hdr, consume, byte_fire, pkt_done;
  assign is_hdr = in_data inside {8'hFD, 8'hFE, 8'hFF};
  assign consume = is_hdr || (pkt != PKT_NONE && !in_data[7]);
  assign out_data = in_data;
  assign out_valid = in_valid && !consume;
  assign in_ready = consume || out_ready;
  assign byte_fire = in_valid && in_ready;
  assign pkt_done = byte_fire && !is_hdr && pkt != PKT_NONE && !in_data[7]
                    && pkt_idx == payload_len(pkt) - 3'd1;

  // 完成したイベント
  logic [31:0] kbd_word, mouse_word;
  logic kbd_push, mouse_push;
  logic [6:0] last;
  logic [2:0] btn;
  assign last = in_data[6:0];
  assign btn = pkt_buf[0][2:0];
  always_comb begin
    kbd_push = pkt_done && pkt == PKT_KBD;
    mouse_push = pkt_done && (pkt == PKT_MREL || pkt == PKT_MABS);
    kbd_word = {1'b1, 13'b0, last[1:0], 2'b0, pkt_buf[0], pkt_buf[1]};
    if (pkt == PKT_MABS) begin
      mouse_word = {1'b1, 1'b1, 3'b0, btn, pkt_buf[3][4:0], last, pkt_buf[1][4:0], pkt_buf[2]};
    end else begin
      mouse_word = {
        1'b1,
        1'b0,
        3'b0,
        btn,
        8'({1'b0, last}) - 8'd64,
        8'({1'b0, pkt_buf[2]}) - 8'd64,
        8'({1'b0, pkt_buf[1]}) - 8'd64
      };
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      pkt <= PKT_NONE;
      pkt_idx <= '0;
      pkt_buf <= '{default: '0};
      idle_cnt <= '0;
    end else if (byte_fire) begin
      idle_cnt <= '0;
      if (is_hdr) begin
        case (in_data)
          8'hFF: pkt <= PKT_KBD;
          8'hFE: pkt <= PKT_MREL;
          default: pkt <= PKT_MABS;
        endcase
        pkt_idx <= '0;
      end else if (pkt != PKT_NONE && !in_data[7]) begin
        if (pkt_done) begin
          pkt <= PKT_NONE;
        end else begin
          pkt_buf[pkt_idx[1:0]] <= in_data[6:0];
          pkt_idx <= pkt_idx + 3'd1;
        end
      end else begin
        // パケットの途中に来た 0x80 以上の文字. パケットは捨て,文字はコンソールへ.
        pkt <= PKT_NONE;
      end
    end else if (pkt != PKT_NONE) begin
      if (idle_cnt == TIMEOUT_W'(TIMEOUT_CYCLES)) begin
        pkt <= PKT_NONE;
        idle_cnt <= '0;
      end else begin
        idle_cnt <= idle_cnt + TIMEOUT_W'(1);
      end
    end
  end

  // ------------------------------
  // イベントのFIFO
  // ------------------------------
  logic [31:0] kbd_fifo[FIFO_DEPTH], mouse_fifo[FIFO_DEPTH];
  logic [IDX_W-1:0] kbd_rp, kbd_wp, mouse_rp, mouse_wp;
  logic [CNT_W-1:0] kbd_cnt, mouse_cnt;
  logic kbd_ovf, mouse_ovf;
  logic [1:0] irq_en;

  logic kbd_nonempty, mouse_nonempty;
  assign kbd_nonempty = kbd_cnt != '0;
  assign mouse_nonempty = mouse_cnt != '0;
  assign irq = (irq_en[0] && kbd_nonempty) || (irq_en[1] && mouse_nonempty);

  logic [11:0] offset;
  logic rd, wr, kbd_pop, mouse_pop;
  assign offset = 12'(req_in.paddr);
  assign rd = req_in.valid && !req_in.is_write;
  assign wr = req_in.valid && req_in.is_write;
  assign kbd_pop = rd && offset == 12'h008 && kbd_nonempty;
  assign mouse_pop = rd && offset == 12'h00C && mouse_nonempty;

  logic kbd_wr, mouse_wr;
  // EMIO のデータを先に書き、toggle を反転後、ack が一致するまで PS が保持する。
  // データの取り込みから要求の検出まで2クロックの余裕を設ける。
  (* ASYNC_REG = "TRUE" *) logic [2:0] usb_sync;
  logic [31:0] usb_event;
  logic usb_ready;
  wire usb_valid = !reset && (usb_sync[2] != usb_ack);
  always_ff @(posedge clock) begin
    usb_event <= usb_data;
    usb_sync <= {usb_sync[1:0], usb_toggle};
    if (reset || (usb_valid && usb_ready)) usb_ack <= usb_sync[2];
  end

  // UART パケットの完了と競合した場合は USB 側を 1 サイクル待たせる。
  assign usb_ready = !pkt_done && (usb_event[31] ? mouse_cnt : kbd_cnt) != CNT_W'(FIFO_DEPTH);
  wire usb_fire = usb_valid && usb_ready;
  assign kbd_wr = (kbd_push && kbd_cnt != CNT_W'(FIFO_DEPTH)) || (usb_fire && !usb_event[31]);
  assign mouse_wr = (mouse_push && mouse_cnt != CNT_W'(FIFO_DEPTH)) || (usb_fire && usb_event[31]);

  logic [31:0] status;
  assign status = {
    3'b0, 5'(mouse_cnt), 3'b0, 5'(kbd_cnt), 6'b0, mouse_ovf, kbd_ovf, 6'b0, mouse_nonempty, kbd_nonempty
  };

  always_ff @(posedge clock) begin
    if (reset) begin
      kbd_rp <= '0;
      kbd_wp <= '0;
      kbd_cnt <= '0;
      mouse_rp <= '0;
      mouse_wp <= '0;
      mouse_cnt <= '0;
      kbd_ovf <= 0;
      mouse_ovf <= 0;
      irq_en <= '0;
      res_out <= '0;
    end else begin
      // キーボード
      if (kbd_wr) begin
        kbd_fifo[kbd_wp] <= usb_fire ? {1'b1, usb_event[30:0]} : kbd_word;
        kbd_wp <= kbd_wp + IDX_W'(1);
      end
      if (kbd_pop) kbd_rp <= kbd_rp + IDX_W'(1);
      kbd_cnt <= kbd_cnt + CNT_W'(kbd_wr) - CNT_W'(kbd_pop);

      // マウス
      if (mouse_wr) begin
        mouse_fifo[mouse_wp] <= usb_fire ? {1'b1, usb_event[30:0]} : mouse_word;
        mouse_wp <= mouse_wp + IDX_W'(1);
      end
      if (mouse_pop) mouse_rp <= mouse_rp + IDX_W'(1);
      mouse_cnt <= mouse_cnt + CNT_W'(mouse_wr) - CNT_W'(mouse_pop);

      // あふれ. 書き込みで消すのと同時にあふれたら,あふれを残す.
      if (wr && offset == 12'h000) begin
        if (req_in.data[8]) kbd_ovf <= 0;
        if (req_in.data[9]) mouse_ovf <= 0;
      end
      if (kbd_push && !kbd_wr) kbd_ovf <= 1;
      if (mouse_push && !mouse_wr) mouse_ovf <= 1;

      if (wr && offset == 12'h004) irq_en <= req_in.data[1:0];

      // 読み出しは次のサイクルに返す (uart_device と同じ).
      res_out <= '0;
      if (rd) begin
        res_out.valid <= 1;
        res_out.id <= req_in.id;
        case (offset)
          12'h000: res_out.data <= XLEN'(status);
          12'h004: res_out.data <= XLEN'({30'b0, irq_en});
          12'h008: res_out.data <= kbd_nonempty ? XLEN'(kbd_fifo[kbd_rp]) : '0;
          12'h00C: res_out.data <= mouse_nonempty ? XLEN'(mouse_fifo[mouse_rp]) : '0;
          12'h010: res_out.data <= XLEN'(DEVICE_ID);
          default: res_out.data <= '0;
        endcase
      end
    end
  end

endmodule
