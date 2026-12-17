`timescale 1ns / 1ps
// UART MMIO registers and FIFOs. Byte transfers occur on valid && ready.
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module uart_device
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,

    // mmioのld/st処理
    input  device_req_t req_in,
    output device_res_t res_out,

    input logic [7:0] rx_data,
    input logic rx_valid,
    output logic rx_ready,
    output logic [7:0] tx_data,
    output logic tx_valid,
    input logic tx_ready,
    output logic irq,

    // ホストが停止している間は送信 FIFO に蓄積する。
    // よって,fifoが満タンなら,renamerでst命令のコミットを抑制する必要がある.
    output logic tx_fifo_full
);


  // ------------------------------
  // パラメータ
  // ------------------------------
  localparam int unsigned THR_FIFO_SIZE = 16;
  localparam int unsigned THR_FIFO_IDX_WIDTH = $clog2(THR_FIFO_SIZE);

  localparam int unsigned RHR_FIFO_SIZE = 16;
  localparam int unsigned RHR_FIFO_IDX_WIDTH = $clog2(RHR_FIFO_SIZE);

  // Interrupt Enable Register
  // 割り込みが有効かどうか(deviceが割り込みを行うか)を管理するレジスタ.
  typedef struct packed {
    logic [5:0] padding;
    logic tx_interrupt_en;
    logic rx_interrupt_en;
  } ier_t;
  ier_t IER;

  // FIFO Control Register
  typedef struct packed {
    logic [4:0] padding;
    logic [1:0] fifo_clear;
    logic fifo_enable;
  } fcr_t;
  fcr_t FCR;

  // Interrupt Status Register
  logic [7:0] ISR;
  // Line Control Register
  // データサイズやボーレートの初期値設定.
  // とりあえずは,データサイズ8bitに固定.
  typedef struct packed {
    logic devisor_latch_enable;
    logic [4:0] padding;
    logic [1:0] data_size;
  } lcr_t;
  lcr_t LCR;

  // Line Status Register
  // 送受信ができるかとか.
  typedef struct packed {
    logic [1:0] padding0;
    logic have_thr_fifo_room;
    logic [3:0] padding1;
    logic rhr_ready;
  } lsr_t;
  lsr_t LSR;

  // cpuから来たデータをためておくfifo.
  // 空の場合 wp == rp, 満タンの場合 wp+1 == rp
  logic [7:0] thr_fifo[THR_FIFO_SIZE];
  logic [THR_FIFO_IDX_WIDTH-1:0] thr_fifo_rp;
  logic [THR_FIFO_IDX_WIDTH-1:0] thr_fifo_wp;


  assign tx_fifo_full = thr_fifo_wp + THR_FIFO_IDX_WIDTH'(1) == thr_fifo_rp;


  // cpuが読み込むデータをためておくfifo
  logic [7:0] rhr_fifo[RHR_FIFO_SIZE];
  logic [RHR_FIFO_IDX_WIDTH-1:0] rhr_fifo_rp;
  logic [RHR_FIFO_IDX_WIDTH-1:0] rhr_fifo_wp;

  // thr_fifoがemptyの時に,isrへのアクセスがあるか,thr_fifoへの書き込みがあるまではirqを出す.
  logic accessed_to_isr;
  logic accessed_to_isr_next;

  assign rx_ready = rhr_fifo_wp + RHR_FIFO_IDX_WIDTH'(1) != rhr_fifo_rp;
  assign tx_valid = thr_fifo_rp != thr_fifo_wp;
  assign tx_data = thr_fifo[thr_fifo_rp];

  // 割り込み
  always_comb begin
    irq = 0;


    // TX側の割り込み.
    // CPU => device で,文字を出力する.
    // thr_fifoがemptyの時に,isrへのアクセスがあるか,thr_fifoへの書き込みがあるまではirqを出す.
    if (IER.tx_interrupt_en && thr_fifo_rp == thr_fifo_wp && !accessed_to_isr) begin
      irq = 1;
    end

    // RX側の割り込み.
    // device => CPU で文字を入力する.
    // rhr_fifoに読み込める状態のデータがある間は割り込みのclaimを出す.

    if (IER.rx_interrupt_en && rhr_fifo_rp != rhr_fifo_wp) begin
      // $display("[LOG][uart_device.sv] rhr_fifo is not empty");
      irq = 1;
      // if (counter_next == 0) begin
      //   $display("rhr_fifo_rp:%d, rhr_fifo_wp:%d, fifo[%d]:%d", rhr_fifo_rp, rhr_fifo_wp,
      //            rhr_fifo_rp, rhr_fifo[rhr_fifo_rp]);
      // end

    end else if (!IER.rx_interrupt_en && rhr_fifo_rp != rhr_fifo_wp) begin
      // $display("[LOG][uart_device.sv] rhr_fifo is not empty,but not enabled");
    end
  end

  // LSR
  always_comb begin
    LSR = 0;
    if (thr_fifo_wp + THR_FIFO_IDX_WIDTH'(1) != thr_fifo_rp) begin
      LSR.have_thr_fifo_room = 1;
    end else begin
      LSR.have_thr_fifo_room = 0;
    end

    if (rhr_fifo_wp != rhr_fifo_rp) begin
      LSR.rhr_ready = 1;
    end else begin
      LSR.rhr_ready = 0;
    end
  end


  // FOR DEBUG
  // always_ff @(posedge clock) begin
  //   if (req_in.valid) begin
  //     $fdisplay(fp, "[LOG][DEV] req_in valid=%0d id=%0d paddr=0x%0h is_write=%0d data=0x%0h",
  //               req_in.valid, req_in.id, req_in.paddr, req_in.is_write, req_in.data);
  //   end
  //   if (res_out.valid) begin
  //     $fdisplay(fp, "[LOG][DEV] res_out valid=%0d id=%0d data=0x%0h", res_out.valid, res_out.id,
  //               res_out.data);
  //   end
  // end


  always_ff @(posedge clock) begin
    if (reset) begin
      // 各種レジスタ.
      IER <= 0;
      FCR <= 0;
      ISR <= 0;
      LCR <= 0;

      // thr_fifo
      thr_fifo <= '{default: 0};
      thr_fifo_rp <= 0;
      thr_fifo_wp <= 0;

      // rhr_fifo
      rhr_fifo <= '{default: 0};
      rhr_fifo_rp <= 0;
      rhr_fifo_wp <= 0;

      // accessed_to_isr
      accessed_to_isr <= 0;

      res_out <= '0;
    end else begin
      if (tx_valid && tx_ready) begin
        if (thr_fifo_rp + THR_FIFO_IDX_WIDTH'(1) == thr_fifo_wp) accessed_to_isr <= 0;
        thr_fifo_rp <= thr_fifo_rp + 1'b1;
      end
      if (rx_valid && rx_ready) begin
        rhr_fifo[rhr_fifo_wp] <= rx_data;
        rhr_fifo_wp <= rhr_fifo_wp + 1'b1;
      end

      // 0x1000_0000がuart0の位置なので,それをベースに考える
      res_out <= '{default: 0};
      if (req_in.valid) begin
        if (req_in.is_write) begin
          // write命令の場合,res_outは不要.
          if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0000))) begin
            thr_fifo[thr_fifo_wp] <= 8'(req_in.data);
            thr_fifo_wp <= thr_fifo_wp + THR_FIFO_IDX_WIDTH'(1);
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0001))) begin
            IER <= 8'(req_in.data);
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0002))) begin
            FCR <= 8'(req_in.data);
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0003))) begin
            LCR <= 8'(req_in.data);
          end else if (req_in.paddr inside {PADDR_WIDTH'(unsigned'(32'h1000_0004)),
                                            PADDR_WIDTH'(unsigned'(32'h1000_0007))}) begin
            // [2026-12-12] MCR,SCRへの書き込みは無視する(OpenSBIのuart8250ドライバが初期化で書く).
          end else begin
`ifdef VERILATOR_COMPILE
            $display("[ERROR] [uart_device.sv] invalid req");
`endif
          end

          // case (req_in.paddr)
          //   PADDR_WIDTH'(unsigned'(32'h1000_0000)): begin
          //     thr_fifo[thr_fifo_wp] <= 8'(req_in.data);
          //     thr_fifo_wp <= THR_FIFO_IDX_WIDTH'(thr_fifo_wp + 1);
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0001)): begin
          //     IER <= 8'(req_in.data);
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0002)): begin
          //     FCR <= 8'(req_in.data);
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0003)): begin
          //     LCR <= 8'(req_in.data);
          //   end
          //   default: $display("[ERROR] [uart_device.sv] invalid req");
          // endcase
        end else begin
          // read命令の場合,res_outを返す
          //res_out <= '{valid: 1, id: req_in.id, data: 0};
          res_out.valid <= 1;
          res_out.id <= req_in.id;
          res_out.data <= 0;
          if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0000))) begin
            res_out.data <= XLEN'(unsigned'(rhr_fifo[rhr_fifo_rp]));
            // [2026-12-12] 空のときに読んでも読み出し位置を進めない(進めると空なのにrhr_readyが立ち続ける).
            if (rhr_fifo_rp != rhr_fifo_wp) begin
              rhr_fifo_rp <= rhr_fifo_rp + RHR_FIFO_IDX_WIDTH'(1);
            end
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0001))) begin
            res_out.data <= XLEN'(unsigned'(IER));
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0002))) begin
            // isrの読み込みを行った場合,accessed_to_isrを立てる.
            res_out.data <= XLEN'(unsigned'(ISR));
            accessed_to_isr <= 1;
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0003))) begin
            res_out.data <= XLEN'(unsigned'(LCR));
          end else if (req_in.paddr == PADDR_WIDTH'(unsigned'(32'h1000_0005))) begin
            res_out.data <= XLEN'(unsigned'(LSR));
          end else if (req_in.paddr inside {PADDR_WIDTH'(unsigned'(32'h1000_0004)),
                                            PADDR_WIDTH'(unsigned'(32'h1000_0006)),
                                            PADDR_WIDTH'(unsigned'(32'h1000_0007))}) begin
            // [2026-12-12] MCR,MSR,SCRは0を返す.
          end else begin
`ifdef VERILATOR_COMPILE
            $display("[ERROR] [uart_device.sv] invalid req");
`endif
          end

          // case (req_in.paddr)
          //   PADDR_WIDTH'(unsigned'(32'h1000_0000)): begin
          //     res_out.data <= XLEN'(unsigned'(rhr_fifo[rhr_fifo_rp]));
          //     rhr_fifo_rp  <= RHR_FIFO_IDX_WIDTH'(rhr_fifo_rp + 1);
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0001)): begin
          //     res_out.data <= XLEN'(unsigned'(IER));
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0002)): begin
          //     // isrの読み込みを行った場合,accessed_to_isrを立てる.
          //     res_out.data <= XLEN'(unsigned'(ISR));
          //     accessed_to_isr <= 1;
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0003)): begin
          //     res_out.data <= XLEN'(unsigned'(LCR));
          //   end
          //   PADDR_WIDTH'(unsigned'(32'h1000_0005)): begin
          //     res_out.data <= XLEN'(unsigned'(LSR));
          //   end
          //   default: $display("[ERROR] [uart_device.sv] invalid req");
          // endcase
        end
      end


    end

  end


endmodule
