`timescale 1ns / 1ps
// ECDSAアクセラレータ (ecdsa_accel) を mmio デバイスとして CoreSystem につなぐためのラッパー.
//
// ecdsa_accel は「実験共通バス」(req/we/addr/be/wdata/rdata) のターゲットで,
// 読み出しは「req の次のサイクルに rdata に値が出る」という固定レイテンシで,valid/id を返さない.
// 一方 lsu 側は device_res_t の valid を待ち,id でどの ld への応答かを判別する.
// そこで ld のリクエストを受けたサイクルに id を覚えておき,次のサイクルに rdata と合わせて
// valid 付きで返す. st には応答を返さない (uart_device と同じ).
//
// 返す値が演算済みかどうかはここでは気にしない. ソフトウェアが STATUS.DONE を見て判断する.
// ecdsa_accel のレジスタは 32bit 単位なので,ソフトウェアは lw/sw でアクセスすること.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module EcdsaAccelDevice
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
(
    input logic clock,
    input logic reset,

    input  device_req_t req_in,
    output device_res_t res_out
);

  logic [31:0] rdata;

  ecdsa_accel u_ecdsa_accel (
      .clk  (clock),
      .rst_n(!reset),
      .req  (req_in.valid),
      .we   (req_in.is_write),
      .addr (32'(req_in.paddr)),
      .be   (4'hf),
      .wdata(req_in.data[31:0]),
      .rdata(rdata)
  );

  // ld のリクエストを受けたことと,その id を 1 サイクル覚えておく.
  logic    rd_pending;
  req_id_t rd_id;

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_pending <= 0;
      rd_id <= 0;
    end else begin
      rd_pending <= req_in.valid && !req_in.is_write;
      rd_id <= req_in.id;
    end
  end

  // ecdsa_accel は req の次のサイクルに rdata を出すので,覚えておいた valid/id と合わせて返す.
  always_comb begin
    res_out = '{valid: rd_pending, id: rd_id, data: XLEN'(unsigned'(rdata))};
  end

endmodule
