`timescale 1ns / 1ps
// MMU Memory Management Unit
// Sv39 を用いてアドレスを変換する.
// 
// TODO: 今はpwが1で固定なので,あとでarbiterを追加してpwを複数回せるようにする.


`include "HART_DEFS.svh"
`include "CSR_PROPS.svh"
`include "COMMON_PARAMS.svh"
`include "CACHE_PROPS.svh"


module MMU
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import CSR_PROPS::*;
  import CACHE_PROPS::*;
#(
) (
    input logic clock,
    input logic reset,

    // ITLB用
    itlb_if.host itlb_port,

    // DTLB用
    dtlb_if.host dtlb_port,

    // pw <=> dキャッシュ のやり取り.
    output cache_req64_t req_to_dcache,

    // NUM_OF_LD_EXEが
    input cache_res64_t res_from_dcache_tmp[NUM_OF_LD_EXE],
    input logic dcache_noroom,

    input req_gen_t generation,

    output logic [12:0] dbg_mmu,
    input logic dbg_commit,
    input logic flush_tlb
);


  // -------------------------------------------------
  // リクエストポートのパラメータ.
  // -------------------------------------------------
  // L2TLBは持たず,L1 ITLB/L1 DTLBのミスはarbiterで調停して直接PageWalkerに送る.
  localparam int unsigned NUM_OF_REQ_FROM_ITLB = 1;
  localparam int unsigned NUM_OF_REQ_FROM_DTLB = 1;

  // ------------------------------------------------
  // itlb <=> pw
  // ------------------------------------------------
  tlb_req_t req_from_itlb_to_pw;  // ITLBのミスによるpwへのreq.
  tlb_res_t res_from_pw_to_itlb;  // pwからITLBへのres.

  // ------------------------------------------------
  // dtlb <=> pw
  // ------------------------------------------------
  tlb_req_t req_from_dtlb_to_pw;  // DTLBのミスによるpwへのreq.
  tlb_res_t res_from_pw_to_dtlb;  // pwからDTLBへのres.

  // ----------------------------------------
  // arbiter <=> pw
  // ----------------------------------------
  tlb_req_t req_to_pw;  // ITLB/DTLBのreqのうちpwに渡すもの.
  tlb_res_t res_from_pw;  // pwからのres(id_subでITLB/DTLBに振り分ける).

  // ---------------------------------------------
  // stall信号
  // ---------------------------------------------
  // pwが次のサイクルにreqを受け付けられないとき1.
  logic stall_req_to_pw;
  // ITLB/DTLBに,次のサイクルにreq_outを出させないとき1.
  logic stall_req_from_itlb;
  logic stall_req_from_dtlb;
  // 次のサイクルにreq_outを出してよいL1TLB. 0ならITLB,1ならDTLB. 毎サイクル交互に切り替える.
  logic pw_grant_dtlb;

  // TLBのstall_req_outは「次のサイクルにreq_outを出さない」という意味なので,
  // 同じサイクルにreqを出せるのは許可した1つのL1TLBだけにし,pwへのreqが衝突しないようにする.
  always_comb begin
    stall_req_from_itlb = stall_req_to_pw || pw_grant_dtlb;
    stall_req_from_dtlb = stall_req_to_pw || !pw_grant_dtlb;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      pw_grant_dtlb <= 0;
    end else begin
      pw_grant_dtlb <= !pw_grant_dtlb;
    end
  end


  // ------------------------------------------------------------
  // sub_idの設定
  // -------------------------------------------------------------
  tlb_req_t req_to_itlb_from_icache[NUM_OF_REQ_TO_ITLB];
  tlb_req_t req_to_dtlb_from_dcache[NUM_OF_REQ_TO_DTLB];
  always_comb begin
    // itlbがid_sub==0,dtlbがid_sub==1を用いる.

    for (int unsigned i = 0; i < NUM_OF_REQ_TO_ITLB; i++) begin
      req_to_itlb_from_icache[i] = itlb_port.req[i];
      req_to_itlb_from_icache[i].id_sub = 0;
    end

    for (int unsigned i = 0; i < NUM_OF_REQ_TO_DTLB; i++) begin
      req_to_dtlb_from_dcache[i] = dtlb_port.req[i];
      req_to_dtlb_from_dcache[i].id_sub = 1;
    end
  end


  // L1 ITLB
  TLB #(
      .NUM_OF_WAYS(NUM_OF_ITLB_WAYS),
      .NUM_OF_SET(NUM_OF_ITLB_SETS),
      .NUM_OF_PORT(NUM_OF_REQ_TO_ITLB),
      .PB_BANK_SIZE(ITLB_PB_BANK_SIZE),
      .RES_PORT_FOR_SUBID({NUM_OF_REQ_TO_ITLB{1'b0}}),
      .TLB_ID(0)
  ) l1itlb (
      .clock(clock),
      .reset(reset),
      .req_in(req_to_itlb_from_icache),
      .res_out(itlb_port.res),
      .req_out(req_from_itlb_to_pw),
      .res_in(res_from_pw_to_itlb),
      .stall_req_out(stall_req_from_itlb),
      .flush_tlb(flush_tlb),
      .dbg_stall_reason(),
      .stall_req_in(itlb_port.stall_req_to_itlb)
  );

  logic [1:0] dbg_dtlb_reason;
  logic [3:0] dbg_walk;
  // L1 DTLB
  TLB #(
      .NUM_OF_WAYS(NUM_OF_DTLB_WAYS),
      .NUM_OF_SET(NUM_OF_DTLB_SETS),
      .NUM_OF_PORT(NUM_OF_REQ_TO_DTLB),
      .PB_BANK_SIZE(DTLB_PB_BANK_SIZE),
      .RES_PORT_FOR_SUBID({NUM_OF_REQ_TO_DTLB{1'b1}}),
      .TLB_ID(1)
  ) l1dtlb (
      .clock(clock),
      .reset(reset),
      .req_in(req_to_dtlb_from_dcache),
      .res_out(dtlb_port.res),
      .req_out(req_from_dtlb_to_pw),
      .res_in(res_from_pw_to_dtlb),
      .stall_req_out(stall_req_from_dtlb),
      .flush_tlb(flush_tlb),
      .dbg_stall_reason(dbg_dtlb_reason),
      .stall_req_in(dtlb_port.stall_req_to_dtlb)
  );


  // PW
  // genvar pw_idx;
  // cache_res_t res_from_dcache[NUM_OF_PW];
  // generate
  //   for (pw_idx = 0; pw_idx < NUM_OF_PW; pw_idx++) begin : gen_pw
  //     PageWalker #(
  //         .PW_IDX(pw_idx)
  //     ) pw (
  //         .clock(clock),
  //         .reset(reset),
  //         .req_from_tlb(req_from_l2tlb_to_pw[pw_idx]),
  //         .res_to_tlb(res_from_pw_to_l2tlb[pw_idx]),
  //         .req_to_dcache(req_to_dcache[pw_idx]),
  //         .res_from_dcache(res_from_dcache[pw_idx]),
  //         .dcache_noroom(dcache_noroom),
  //         .generation(generation),
  //         .stall_out(stall_req_to_pw[pw_idx])
  //     );
  //   end
  // endgenerate

  cache_res64_t res_from_dcache;
  PageWalker #() pw (
      .clock(clock),
      .reset(reset),
      .req_from_tlb(req_to_pw),
      .res_to_tlb(res_from_pw),
      .req_to_dcache(req_to_dcache),
      .res_from_dcache(res_from_dcache),
      .dcache_noroom(dcache_noroom),
      .generation(generation),
      .dbg_walk(dbg_walk),
      .stall_out(stall_req_to_pw)
  );

  // AL の進捗が止まった期間に一度でも通った要求・応答を保持する。
  // 全命令の合計であり、特定の AL エントリのトレースではない。
  logic [4:0] dbg_seen;
  logic dbg_req, dbg_res;
  always_comb begin
    dbg_req = 0;
    dbg_res = 0;
    for (int i = 0; i < NUM_OF_REQ_TO_DTLB; i++) begin
      dbg_req |= dtlb_port.req[i].valid;
    end
    for (int i = 0; i < NUM_OF_RES_FROM_DTLB; i++) begin
      dbg_res |= dtlb_port.res[i].valid;
    end
  end
  always_ff @(posedge clock) begin
    if (reset || dbg_commit) dbg_seen <= '0;
    else dbg_seen <= dbg_seen | {res_from_dcache.valid, req_to_dcache.valid,
                                 req_from_dtlb_to_pw.valid, dbg_res, dbg_req};
  end
  assign dbg_mmu = {dbg_seen, dbg_walk, dbg_dtlb_reason, flush_tlb, dtlb_port.stall_req_to_dtlb};

  // itlb,dtlb => pw
  // 同じサイクルにreqを出すのは高々1つなので,validな方を渡す.
  // TLBのreq_outのid_subは0固定なので,ITLBは0,DTLBは1をつけてresの振り分けに使う.
  always_comb begin
    req_to_pw = '{default: 0};
    if (req_from_itlb_to_pw.valid) begin
      req_to_pw = req_from_itlb_to_pw;
      req_to_pw.id_sub = 0;
    end else if (req_from_dtlb_to_pw.valid) begin
      req_to_pw = req_from_dtlb_to_pw;
      req_to_pw.id_sub = 1;
    end
  end

  // pw => itlb,dtlb
  always_comb begin
    res_from_pw_to_itlb = res_from_pw;
    res_from_pw_to_itlb.valid = res_from_pw.valid && (res_from_pw.id_sub == 0);
    res_from_pw_to_dtlb = res_from_pw;
    res_from_pw_to_dtlb.valid = res_from_pw.valid && (res_from_pw.id_sub == 1);
  end

  // PW <= DCACHE
  always_comb begin
    // 初期化
    res_from_dcache = '{default: 0, req_policy: REQ_POLICY_NONE, cb_req_type: CB_REQ_TYPE_NONE};
    // DCACHEからの返答(res_from_dcache_tmp)をres_from_dcacheに分配する.
    // すでにpwへのレスポンスだけにフィルタリングして返される.
    // 同時にひとつしかpwへリクエスト送らないのでOK.
    for (int unsigned i = 0; i < NUM_OF_LD_EXE; i++) begin
      if (res_from_dcache_tmp[i].valid) begin
        res_from_dcache = res_from_dcache_tmp[i];
      end
    end
  end

  // FOR DEBUG
  logic itlb_stall_out_prev;
  logic dtlb_stall_out_prev;
  always_ff @(posedge clock) begin


    // for (int unsigned i = 0; i < 3; i++) begin
    //   automatic tlb_req_t r;
    //   r = itlb_port.req[i];

    //   if (r.valid && r.vaddr < 39'h8000_0000) begin
    //     $display(
    //         "[LOG][MMU.sv] itlb_port_req[%0d] valid=%0b id=%0d sub=%0b gen=%0d satp=%h vaddr=%h",
    //         i, r.valid, r.id, r.id_sub, r.generation, r.satp, r.vaddr);
    //   end
    // end

    // for (int unsigned i = 0; i < 3; i++) begin
    //   automatic tlb_req_t r;
    //   r = dtlb_port.req[i];

    //   if (r.valid && r.vaddr == 39'h1400) begin
    //     $display(
    //         "[LOG][MMU.sv] dtlb_port_req[%0d]  valid=%0b id=%0d sub=%0b gen=%0d satp=%h vaddr=%h",
    //         i, r.valid, r.id, r.id_sub, r.generation, r.satp, r.vaddr);
    //   end
    // end

    // for (int unsigned i = 0; i < 3; i++) begin
    //   automatic tlb_res_t r = itlb_port.res[i];
    //   if (r.valid && r.vaddr < 39'h8000_0000) begin
    //     $display(
    //         "[LOG][MMU.sv] itlb_port_res[%0d] valid=%0b id=%0d sub=%0b gen=%0d vaddr=%h paddr=%h satp=%h pma=%0d pf=%0b a=%0b d=%0b",
    //         i, r.valid, r.id, r.id_sub, r.generation, r.vaddr, r.paddr, r.satp, r.pma_type,
    //         r.is_page_fault, r.pte_a, r.pte_d);
    //   end
    // end

    // for (int unsigned i = 0; i < 3; i++) begin
    //   automatic tlb_res_t r = dtlb_port.res[i];
    //   if (r.valid && r.vaddr == 39'h1400) begin
    //     $display(
    //         "[LOG][MMU.sv] dtlb_port_res[%0d] valid=%0b id=%0d sub=%0b gen=%0d vaddr=%h paddr=%h satp=%h pma=%0d pf=%0b a=%0b d=%0b",
    //         i, r.valid, r.id, r.id_sub, r.generation, r.vaddr, r.paddr, r.satp, r.pma_type,
    //         r.is_page_fault, r.pte_a, r.pte_d);
    //   end
    // end

    // begin
    //   automatic tlb_req_t r;
    //   r = req_from_itlb_to_l2tlb;
    //   if (r.valid) begin
    //     $display(
    //         "[LOG][MMU.sv] req_from_itlb_to_l2tlb valid=%0b id=%0d sub=%0b gen=%0d satp=%h vaddr=%h",
    //         r.valid, r.id, r.id_sub, r.generation, r.satp, r.vaddr);
    //   end
    // end
    // begin
    //   automatic tlb_res_t r;
    //   r = res_from_l2tlb_to_itlb;
    //   if (r.valid && r.vaddr == 39'h1400) begin
    //     $display(
    //         "[LOG][MMU.sv] res_from_l2tlb_to_itlb valid=%0b id=%0d sub=%0b gen=%0d vaddr=%h paddr=%h satp=%h pma=%0d pf=%0b a=%0b d=%0b",
    //         r.valid, r.id, r.id_sub, r.generation, r.vaddr, r.paddr, r.satp, r.pma_type,
    //         r.is_page_fault, r.pte_a, r.pte_d);
    //   end
    // end


    // if (itlb_stall_out_prev == 0 && itlb_port.stall_req_to_itlb == 1) begin
    //   $display("itlb_stall on");
    // end
    // if (itlb_stall_out_prev == 1 && itlb_port.stall_req_to_itlb == 0) begin
    //   $display("itlb_stall off");
    // end
    // itlb_stall_out_prev <= itlb_port.stall_req_to_itlb;

    // if (dtlb_stall_out_prev == 0 && dtlb_port.stall_req_to_dtlb == 1) begin
    //   $display("dtlb_stall on");
    // end
    // if (dtlb_stall_out_prev == 1 && dtlb_port.stall_req_to_dtlb == 0) begin
    //   $display("dtlb_stall off");
    // end
    // dtlb_stall_out_prev <= dtlb_port.stall_req_to_dtlb;
    // $display("[MMU] req_valid itlb=%0b dtlb=%0b  stall_to_itlb=%0b stall_to_dtlb=%0b",
    //          itlb_port.req[0].valid, dtlb_port.req[0].valid, itlb_port.stall_req_to_itlb,
    //          dtlb_port.stall_req_to_dtlb);
  end


endmodule
