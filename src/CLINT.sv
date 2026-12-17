`timescale 1ns / 1ps
// CLINT (Core Local Interrupt)

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "CSR_PROPS.svh"

module CLINT
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import CSR_PROPS::*;
(
    input logic clock,
    input logic reset,

    // [2026-12-12] mmioレジスタ(LSUから). OpenSBIのaclint-mswi/aclint-mtimerドライバが使う.
    //   0x0200_0000 msip     (bit0のみ. mip.MSIPになる)
    //   0x0200_4000 mtimecmp (64bit)
    //   0x0200_bff8 mtime    (64bit. csrのtimeレジスタそのもの)
    // device_req_tにはアクセス幅が無いので,64bitのレジスタはアドレスの bit2 が1なら上位32bit,
    // 0なら64bit全体のアクセスとみなす (RV64のOpenSBIは64bitでアクセスする).
    // 読み出しは1サイクル後にres_outで返す. 値は右詰め.
    input  device_req_t req_in,
    output device_res_t res_out,

    // csr
    csr_clint_if.clint csr_port
);

  localparam logic [15:0] MSIP_OFFSET = 16'h0000;
  localparam logic [15:0] MTIMECMP_OFFSET = 16'h4000;
  localparam logic [15:0] MTIME_OFFSET = 16'hbff8;

  // csrのtimeレジスタの他に,clint mmio レジスタとしてmtimeを持っているが,
  // 実際にはcsrのtimeレジスタのエイリアスで構わない.
  logic [63:0] mtime;

  // mtimecmpは,csrレジスタとして実装されるstimecmpとはことなり,clintのレジスタとして実装される.
  logic [63:0] mtimecmp;
  logic msip;

  // 要求のオフセット(8byte境界)と,上位32bitへのアクセスか.
  logic [15:0] req_offset;
  logic req_hi;
  assign req_offset = {req_in.paddr[15:3], 3'b0};
  assign req_hi = req_in.paddr[2];

  // 64bitレジスタへの書き込み後の値.
  function automatic logic [63:0] write64(input logic [63:0] old, input logic hi,
                                          input logic [63:0] data);
    return hi ? {data[31:0], old[31:0]} : data;
  endfunction

  always_comb begin
    // 初期化
    mtime = csr_port.time_rdata;

    // タイマ割り込み(M_MODE,S_MODE)
    csr_port.mip_mtip = mtime >= mtimecmp;
    csr_port.mip_msip = msip;
    if (csr_port.menvcfg_rdata.as_menvcfg.STCE &&  mtime >= csr_port.stimecmp_rdata.as_stimecmp.STIMECMP) begin
      // $display("[LOG] stime interrupt\n");
      csr_port.mip_stip = 1;
    end else begin
      csr_port.mip_stip = 0;
    end


    // タイマのカウントアップ. mmioからmtimeに書き込んだときはその値にする.
    if (req_in.valid && req_in.is_write && req_offset == MTIME_OFFSET) begin
      csr_port.time_w = '{en: 1, data: write64(mtime, req_hi, req_in.data)};
    end else if (!csr_port.mcountinhibit_rdata.as_mcountinhibit.TM) begin
      csr_port.time_w = '{en: 1, data: csr_port.time_rdata + 1};
    end else begin
      csr_port.time_w = '{en: 0, default: 0};
    end


  end


  always_ff @(posedge clock) begin
    if (reset) begin
      mtimecmp <= 64'hffff_ffff_ffff_ffff;
      msip <= 0;
      res_out <= '{default: 0};
    end else begin
      res_out <= '{default: 0};
      if (req_in.valid) begin
        if (req_in.is_write) begin
          case (req_offset)
            MSIP_OFFSET: if (!req_hi) msip <= req_in.data[0];
            MTIMECMP_OFFSET: mtimecmp <= write64(mtimecmp, req_hi, req_in.data);
            default: ;
          endcase
        end else begin
          res_out.valid <= 1;
          res_out.id <= req_in.id;
          case (req_offset)
            MSIP_OFFSET: res_out.data <= req_hi ? '0 : XLEN'(msip);
            MTIMECMP_OFFSET: res_out.data <= req_hi ? XLEN'(mtimecmp[63:32]) : mtimecmp;
            MTIME_OFFSET: res_out.data <= req_hi ? XLEN'(mtime[63:32]) : mtime;
            default: res_out.data <= '0;
          endcase
        end
      end
    end
  end

endmodule
