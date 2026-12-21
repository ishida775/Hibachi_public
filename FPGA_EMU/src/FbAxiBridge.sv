`timescale 1ns / 1ps

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
// [2026-12-19] フレームバッファ(DN_FB)へのアクセスを,PSのDDRへのAXIアクセスに変換する(KV260).
//
//   LSU --req_to_fb--> FbAxiBridge --AXI(S_AXI_HP2_FPD)--> PS DDR <--DPDMA-- PSのDisplayPort
//
// - フレームバッファはD$を通さない(MemoryLayout.svhでMMIO扱い)ので,書いた内容はそのままDDRに届き,
//   PSのDisplayPort(DPDMA)が読んで表示する.
// - 要求はFIFOに積み,1つずつ順に処理する(AWとWを同時に出してBを待つ / ARを出してRを待つ).
//   書き込みはBが返ってから次に進むので,後のldは必ず前のstの結果を読む.
// - stのdataは8B境界にそろえてあり,wstrbで書くbyteを選ぶ.
//   ldは8B単位で読み,paddr[2:0]だけ右シフトして返す(ExtLinkと同じ規約).
// - fullは,LSUがfullを見てから要求が届くまでに,コミット済みのstが最大2つ,ldが1つ来うるので余裕を残す.

module FbAxiBridge
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    // PSから見たDDR上のアドレス = CPUの物理アドレス - DRAM_BASE + AXI_BASE_ADDR.
    // AXI_memory_arbiter_bufのAXI_BASE_ADDRと合わせること.
    parameter longint unsigned AXI_BASE_ADDR = 64'h1000_0000,
    parameter int unsigned FIFO_DEPTH = 8
) (
    input logic clock,
    input logic reset,

    input  ext_mmio_req_t req_in,
    output device_res_t   res_out,
    output logic          full,

    output axi_req64_t req_to_dram,
    input  axi_res64_t res_from_dram
);
  localparam int unsigned IDX_WIDTH = $clog2(FIFO_DEPTH);

  typedef enum logic [1:0] {
    S_IDLE,
    S_WRITE,  // AW/Wのハンドシェイク待ちとBの待ち.
    S_READ    // ARのハンドシェイク待ちとRの待ち.
  } state_t;

  ext_mmio_req_t fifo[FIFO_DEPTH];
  logic [IDX_WIDTH-1:0] wp, rp;
  logic [IDX_WIDTH:0] cnt;
  logic pop;

  state_t state;
  ext_mmio_req_t cur;  // 処理中の要求.
  logic aw_done, w_done, ar_done;

  function automatic logic [48:0] axi_addr(input logic [PADDR_WIDTH-1:0] paddr);
    return 49'({paddr[PADDR_WIDTH-1:3], 3'b000}) - 49'(DRAM_BASE) + 49'(AXI_BASE_ADDR);
  endfunction

  assign full = cnt > (IDX_WIDTH + 1)'(FIFO_DEPTH - 4);

  always_comb begin
    req_to_dram = '{default: 0};
    pop = 0;

    // 共通の属性. 1beat(8B), INCR.
    req_to_dram.awaddr = axi_addr(cur.paddr);
    req_to_dram.awsize = 3'b011;
    req_to_dram.awburst = 2'b01;
    req_to_dram.awprot = 3'b001;
    req_to_dram.wdata = cur.data;
    req_to_dram.wstrb = cur.wstrb;
    req_to_dram.wlast = 1;
    req_to_dram.araddr = axi_addr(cur.paddr);
    req_to_dram.arsize = 3'b011;
    req_to_dram.arburst = 2'b01;

    case (state)
      S_IDLE:  pop = cnt != 0;
      S_WRITE: begin
        req_to_dram.awvalid = !aw_done;
        req_to_dram.wvalid  = !w_done;
        req_to_dram.bready  = 1;
      end
      S_READ: begin
        req_to_dram.arvalid = !ar_done;
        req_to_dram.rready  = 1;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      wp <= '0;
      rp <= '0;
      cnt <= '0;
      state <= S_IDLE;
      cur <= '{default: 0};
      aw_done <= 0;
      w_done <= 0;
      ar_done <= 0;
      res_out <= '{default: 0};
    end else begin
      res_out <= '{default: 0};

      if (req_in.valid) begin
        fifo[wp] <= req_in;
        wp <= wp + 1'b1;
      end
      if (pop) rp <= rp + 1'b1;
      cnt <= cnt + (IDX_WIDTH + 1)'(req_in.valid) - (IDX_WIDTH + 1)'(pop);

      case (state)
        S_IDLE: begin
          if (pop) begin
            cur <= fifo[rp];
            aw_done <= 0;
            w_done <= 0;
            ar_done <= 0;
            state <= fifo[rp].is_write ? S_WRITE : S_READ;
          end
        end
        S_WRITE: begin
          if (res_from_dram.awready) aw_done <= 1;
          if (res_from_dram.wready) w_done <= 1;
          // BはAWとWを受け付けた後にしか返らない.
          if (res_from_dram.bvalid) state <= S_IDLE;
        end
        S_READ: begin
          if (res_from_dram.arready) ar_done <= 1;
          if (res_from_dram.rvalid) begin
            res_out <= '{
                valid: 1,
                id: cur.id,
                data: XLEN'(res_from_dram.rdata >> {cur.paddr[2:0], 3'b000})
            };
            state <= S_IDLE;
          end
        end
        default: state <= S_IDLE;
      endcase
    end
  end

`ifdef VERILATOR_COMPILE
  always_ff @(posedge clock) begin
    if (!reset && req_in.valid && cnt == (IDX_WIDTH + 1)'(FIFO_DEPTH) && !pop)
      $fatal(1, "[FbAxiBridge.sv] FIFO overflow");
  end
`endif
endmodule
