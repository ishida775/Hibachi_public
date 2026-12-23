`timescale 1ns / 1ps
// はじめはL2Cacheも実装していたが,リソースの制約から削除した
// 
//

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"
`include "CACHE_PROPS.svh"
`include "CSR_PROPS.svh"
`include "MemoryLayout.svh"


module CacheSubsystem
  import HART_DEFS::*;
  import CSR_PROPS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
  import CACHE_PROPS::*;
  import MemoryLayout::*;
#(
    parameter type icache_req_t = CACHE_PROPS::icache_req_t,
    parameter type icache_res_t = CACHE_PROPS::icache_res_t
) (
    input logic clock,
    input logic reset,
    input HART_DEFS::cache_test_t cache_test,
    output logic [1:0][31:0] test_rdata,

    // instruction cache subsystem用
    input  icache_req_t req_to_icache  [  NUM_OF_REQ_TO_ICACHE],
    output icache_res_t res_from_icache[NUM_OF_RES_FROM_ICACHE],

    // data cache subsystem 用
    input  cache_req64_t req_to_dcache  [  NUM_OF_REQ_TO_DCACHE],
    output cache_res64_t res_from_dcache[NUM_OF_RES_FROM_DCACHE],

    // tlbとの接続
    itlb_if.client itlb_port,

    // MainMemoryとの接続.
    mm_icache_if.client mm_icache_port,
    mm_dcache_if.client mm_dcache_port,

    // stall
    output logic stall_req_to_icache,
    output logic [95:0] dbg_icache,
    output logic stall_req_to_dcache,

    // icache,dcacheを書き戻ししてinvalidate
    // icacheは書き戻ししないので衝突は無い.
    input  logic invalidate_icache,
    output logic invalidate_icache_done,

    input  logic invalidate_dcache,
    output logic invalidate_dcache_done,

    input  logic invalidate_l2cache,
    output logic invalidate_l2cache_done,

    output logic data_print_en,
    output logic [255:0] data_print
);



  // icache, dcache, l2cache のresやreqの数は互いに相互依存している.
  // 例えば,l2cacheのcbに対するread_reqの数は,icacheとdcacheのres_inの数の最小値である.
  // 逆に言えば,icacheのres_inの数やdcacheのres_inの数は,l2cacheのcb_read_reqの数以上である.
  // 基本的にreqはavailqが緩衝バッファとしての役割を果たすが,resはそのようなものが無いからである.
  // いや,isがあるか.

  // ------------------------------------------------
  // Cacheのreq_inとreq_outのパラメータ
  // ------------------------------------------------
  // NUM_OF_REQ_TO_ICACHE,NUM_OF_REQ_TO_DCACHEは外部から与えられる.
  localparam int unsigned NUM_OF_ICACHE_REQ_IN = NUM_OF_REQ_TO_ICACHE;  // 3
  localparam int unsigned NUM_OF_DCACHE_REQ_IN = NUM_OF_REQ_TO_DCACHE;  // 3

  // ------------------------------------------------
  // cacheのres_inとres_outのパラメータ
  // ------------------------------------------------
  // 最後の*2はdramからの返却とbootloaderからの返却が有るからそれを考慮して.
  // localparam int unsigned NUM_OF_L2CACHE_RES_IN = NUM_OF_MM_PORT_CONNECTED_TO_L2CACHE;
  // // TODO: あとで1に変える.
  // localparam int unsigned NUM_OF_L2CACHE_RES_OUT = 1;
  // localparam int unsigned NUM_OF_ICACHE_RES_IN = NUM_OF_L2CACHE_RES_OUT;
  // localparam int unsigned NUM_OF_DCACHE_RES_IN = NUM_OF_L2CACHE_RES_OUT;
  // 今は2でとりあえず.
  localparam int unsigned NUM_OF_ICACHE_REQ_OUT = NUM_OF_REQ_FROM_ICACHE_TO_MM;
  localparam int unsigned NUM_OF_DCACHE_REQ_OUT = NUM_OF_REQ_FROM_DCACHE_TO_MM;
  localparam int unsigned NUM_OF_ICACHE_RES_IN = NUM_OF_ICACHE_REQ_OUT;
  localparam int unsigned NUM_OF_DCACHE_RES_IN = NUM_OF_DCACHE_REQ_OUT;
  localparam int unsigned NUM_OF_ICACHE_RES_OUT = NUM_OF_RES_FROM_ICACHE;
  localparam int unsigned NUM_OF_DCACHE_RES_OUT = NUM_OF_RES_FROM_DCACHE;




  // ---------------------------------------------------
  // icache
  // ---------------------------------------------------
  // viptであるので,tlbをcacheに入れる前に通す必要が無い.

  cache_req128_t req_from_icache[NUM_OF_ICACHE_REQ_OUT];
  cache_res128_t res_to_icache[NUM_OF_ICACHE_RES_IN];
  logic stall_req_to_itlb;


  // ----------------------------------------------------
  // dcache
  // -----------------------------------------------------

  cache_req64_t req_from_dcache[NUM_OF_DCACHE_REQ_OUT];
  cache_res64_t res_to_dcache[NUM_OF_DCACHE_RES_IN];
  logic stall_req_to_dtlb;



  // --------------------
  // stall 割当
  // --------------------
  logic stall_req_from_icache;
  logic stall_req_from_dcache;

  // stallの配線.
  always_comb begin
    stall_req_from_icache = !mm_icache_port.ready;
    stall_req_from_dcache = !mm_dcache_port.ready;
  end


  // ------------------------------------------------------------------------------
  // icache, dcache => mm
  // ------------------------------------------------------------------------------
  always_comb begin
    mm_icache_port.req = '{default: 0};
    mm_dcache_port.req = '{default: 0};

    for (int unsigned i = 0; i < NUM_OF_ICACHE_REQ_OUT; i++) begin
      if (req_from_icache[i].valid) begin
        if (is_read_policy(req_from_icache[i].cache_op)) begin
          // read req
          mm_icache_port.req[i] = '{
              valid: 1,
              id: req_from_icache[i].id,
              id_sub: 0,
              paddr_mig_aligned: req_from_icache[i].addr_db_aligned,
              is_write: is_write_policy(req_from_icache[i].cache_op),
              data: req_from_icache[i].data
          };
        end else begin
          // writ req
          mm_icache_port.req[i] = '{
              valid: 1,
              id: 0,  // 戻って来ないしidは不要
              id_sub: 0,
              paddr_mig_aligned: req_from_icache[i].addr_db_aligned,
              is_write: 1,
              data: req_from_icache[i].data
          };
        end
      end
    end

    for (int unsigned i = 0; i < NUM_OF_DCACHE_REQ_OUT; i++) begin
      if (req_from_dcache[i].valid) begin
        if (is_read_policy(req_from_dcache[i].cache_op)) begin
          // read req
          mm_dcache_port.req[i] = '{
              valid: 1,
              id: req_from_dcache[i].id,
              id_sub: 0,
              paddr_mig_aligned: req_from_dcache[i].addr_db_aligned,
              is_write: is_write_policy(req_from_dcache[i].cache_op),
              data: req_from_dcache[i].data
          };
        end else begin
          // writ req
          mm_dcache_port.req[i] = '{
              valid: 1,
              id: 0,  // 戻って来ないしidは不要
              id_sub: 0,
              paddr_mig_aligned: req_from_dcache[i].addr_db_aligned,
              is_write: 1,
              data: req_from_dcache[i].data
          };
        end
      end
    end

  end


  // ------------------------------------------------------------------------------ 
  // mm => icache, dcache 
  // ------------------------------------------------------------------------------

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_ICACHE_RES_IN; i++) begin
      res_to_icache[i] = '{default: 0, cache_op: REQ_POLICY_NONE, cb_op: CB_REQ_TYPE_NONE};
    end

    for (int unsigned i = 0; i < NUM_OF_DCACHE_REQ_OUT; i++) begin
      res_to_dcache[i] = '{default: 0, cache_op: REQ_POLICY_NONE, cb_op: CB_REQ_TYPE_NONE};
    end


    for (int unsigned i = 0; i < NUM_OF_ICACHE_RES_IN; i++) begin
      if (mm_icache_port.res[i].valid) begin
        res_to_icache[i] = '{
            valid: 1,
            id: mm_icache_port.res[i].id,
            id_sub: 0,
            generation: 0,
            cache_op: WRITE_QUAD_WORD,
            cb_op: WRITE_UPDATE,
            vaddr_db_aligned: 0,
            paddr_db_aligned: mm_icache_port.res[i].paddr_mig_aligned,
            byte_in_db_idx: 0,
            data: mm_icache_port.res[i].data,
            is_page_fault: 0,
            is_access_fault: 0
        };
      end
    end

    for (int unsigned i = 0; i < NUM_OF_DCACHE_RES_IN; i++) begin
      if (mm_dcache_port.res[i].valid) begin
        res_to_dcache[i] = '{
            valid: 1,
            id: mm_dcache_port.res[i].id,
            id_sub: 0,
            generation: 0,
            cache_op: WRITE_DOUBLE_WORD,
            cb_op: WRITE_UPDATE,
            vaddr_db_aligned: 0,
            paddr_db_aligned: mm_dcache_port.res[i].paddr_mig_aligned,
            byte_in_db_idx: 0,
            data: mm_dcache_port.res[i].data,
            is_page_fault: 0,
            is_access_fault: 0
        };
      end
    end
  end


  // -----------------------------
  // icache
  // ------------------------------
  // CacheとAXIは16バイト単位を維持し、CPU側のフェッチ幅を変換する。
  cache_req128_t icache_core_req[NUM_OF_REQ_TO_ICACHE];
  cache_res128_t icache_core_res[NUM_OF_RES_FROM_ICACHE];
  localparam int unsigned ICACHE_FETCH_BITS = $bits(res_from_icache[0].data);

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_REQ_TO_ICACHE; i++) begin
      icache_core_req[i] = '{
          valid: req_to_icache[i].valid,
          id: req_to_icache[i].id,
          id_sub: req_to_icache[i].id_sub,
          generation: req_to_icache[i].generation,
          cache_op: READ_QUAD_WORD,
          cb_op: req_to_icache[i].cb_op,
          paddr_valid: req_to_icache[i].paddr_valid,
          // [2026-12-12] vaddrとpaddrは1つのフィールド. paddr_validに応じてどちらかを入れる.
          addr_db_aligned:
          req_to_icache[i].paddr_valid
          ?
          CACHE_ADDR_WIDTH'({req_to_icache[i].paddr_db_aligned[PADDR_WIDTH-1:4], 4'b0})
          :
          CACHE_ADDR_WIDTH
          '(
          {req_to_icache[i].vaddr_db_aligned[VADDR_WIDTH-1:4], 4'b0}
          ),
          // 応答まで元のフェッチ位置を保持する。
          byte_in_db_idx:
          ICACHE_FETCH_BITS
          == 64 ?
          {req_to_icache[i].vaddr_db_aligned[3], 3'b0}
          : 4'b0,
          satp: req_to_icache[i].satp,
          data: 128'b0
      };
    end
  end

  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_RES_FROM_ICACHE; i++) begin
      res_from_icache[i] = '{
          valid: icache_core_res[i].valid,
          id: icache_core_res[i].id,
          id_sub: icache_core_res[i].id_sub,
          generation: icache_core_res[i].generation,
          is_page_fault: icache_core_res[i].is_page_fault,
          is_access_fault: icache_core_res[i].is_access_fault,
          cache_op: ICACHE_FETCH_BITS == 64 ? READ_DOUBLE_WORD : READ_QUAD_WORD,
          cb_op: icache_core_res[i].cb_op,
          vaddr_db_aligned:
          icache_core_res[i].vaddr_db_aligned
          +
          VADDR_WIDTH
          '(
          icache_core_res[i].byte_in_db_idx
          ),
          paddr_db_aligned:
          icache_core_res[i].paddr_db_aligned
          +
          PADDR_WIDTH
          '(
          icache_core_res[i].byte_in_db_idx
          ),
          byte_in_db_idx: '0,
          data:
          ICACHE_FETCH_BITS
          '(
          icache_core_res[i].data >> (8 * icache_core_res[i].byte_in_db_idx)
          )
      };
    end
  end

  Cache #(
      .NUM_OF_REQ_IN(NUM_OF_ICACHE_REQ_IN),
      .NUM_OF_RES_OUT(NUM_OF_ICACHE_RES_OUT),
      .NUM_OF_REQ_OUT(NUM_OF_ICACHE_REQ_OUT),
      .NUM_OF_RES_IN(NUM_OF_ICACHE_RES_IN),
      .NUM_OF_CB_READ_REQ(NUM_OF_ICACHE_CB_READ_REQ),
      .NUM_OF_CB_WRITE_REQ(NUM_OF_ICACHE_CB_WRITE_REQ),
      .NUM_OF_WAYS(NUM_OF_ICACHE_WAYS),
      .NUM_OF_SETS(NUM_OF_ICACHE_SETS),
      .CL_SIZE(ICACHE_CL_SIZE),
      .NUM_OF_MSHR(NUM_OF_ICACHE_MSHR),
      .MSHR_REQQ_SIZE(ICACHE_REQQ_SIZE),
      .AQ_SIZE(ICACHE_AQ_SIZE),
      .REQ_TO_TLB(NUM_OF_REQ_TO_ITLB),
      .RES_FROM_TLB(NUM_OF_RES_FROM_ITLB),
      .cache_req_t(cache_req128_t),
      .cache_res_t(cache_res128_t),
      .DATA_BULK_SIZE(16),
      .CACHE_CAT(1),
      // [2026-12-12] icacheは上位から書き込まれないので書き戻しの回路(wbb, dirty)を持たない.
      .HAS_WRITE_BACK(0)
  ) icache (
      .cache_test,
      .test_rdata(test_rdata[0]),
      .clock(clock),
      .reset(reset),
      .req_in(icache_core_req),
      .res_out(icache_core_res),
      .req_out(req_from_icache),
      .res_in(res_to_icache),
      .req_to_tlb(itlb_port.req),
      .tlb_response(itlb_port.res),
      .stall_req_to_tlb(itlb_port.stall_req_to_itlb),
      // icacheから出されるstall信号.
      .stall_req_in(stall_req_to_icache),
      .dbg_cache(dbg_icache),
      // icacheに入力されるstall信号.
      .stall_req_out(stall_req_from_icache),
      .invalidate_all_sig(invalidate_icache),
      .invalidate_all_done_sig(invalidate_icache_done),

      .data_print_en(data_print_en),
      .data_print(data_print)
  );


  // -------------------------------
  // dcache
  // --------------------------------
  // dcacheはdtlbに接続しない(LSUがdtlbに接続する)ため,ダミー
  tlb_req_t req_to_dtlb_dummy[NUM_OF_REQ_TO_DTLB];
  tlb_res_t res_from_dtlb_dummy[NUM_OF_RES_FROM_DTLB];
  logic stall_req_to_dtlb_dummy;

  logic data_print_en_fake;
  logic [255:0] data_print_fake;
  always_comb begin
    // tlbからの返却は全部0にしておく.
    res_from_dtlb_dummy = '{default: 0};
    stall_req_to_dtlb_dummy = 0;
  end


  Cache #(
      .NUM_OF_REQ_IN(NUM_OF_DCACHE_REQ_IN),
      .NUM_OF_RES_OUT(NUM_OF_DCACHE_RES_OUT),
      .NUM_OF_REQ_OUT(NUM_OF_DCACHE_REQ_OUT),
      .NUM_OF_RES_IN(NUM_OF_DCACHE_RES_IN),
      .NUM_OF_CB_READ_REQ(NUM_OF_DCACHE_CB_READ_REQ),  // 本当は2ほしい
      .NUM_OF_CB_WRITE_REQ(NUM_OF_DCACHE_CB_WRITE_REQ),
      .NUM_OF_WAYS(NUM_OF_DCACHE_WAYS),
      .NUM_OF_SETS(NUM_OF_DCACHE_SETS),
      .NUM_OF_MSHR(NUM_OF_DCACHE_MSHR),
      .MSHR_REQQ_SIZE(DCACHE_REQQ_SIZE),
      .AQ_SIZE(DCACHE_AQ_SIZE),
      .CL_SIZE(DCACHE_CL_SIZE),
      .REQ_TO_TLB(NUM_OF_REQ_TO_DTLB),
      .RES_FROM_TLB(NUM_OF_RES_FROM_DTLB),
      .cache_req_t(cache_req64_t),
      .cache_res_t(cache_res64_t),
      .DATA_BULK_SIZE(8),
      .CACHE_CAT(2),
      // [2026-12-12] dcacheはLSUでアドレス変換してからpaddrで来るので,キューにsatpを持たない.
      .IS_PIPT(1)
  ) dcache (
      .cache_test,
      .test_rdata(test_rdata[1]),
      .clock(clock),
      .reset(reset),
      .req_in(req_to_dcache),
      .res_out(res_from_dcache),
      .req_out(req_from_dcache),
      .res_in(res_to_dcache),
      .req_to_tlb(req_to_dtlb_dummy),
      .tlb_response(res_from_dtlb_dummy),
      .stall_req_to_tlb(stall_req_to_dtlb_dummy),
      // dcacheから出されるstall信号.
      .stall_req_in(stall_req_to_dcache),
      .dbg_cache(),
      // dcacheに入力されるstall信号.
      .stall_req_out(stall_req_from_dcache),
      .invalidate_all_sig(invalidate_dcache),
      .invalidate_all_done_sig(invalidate_dcache_done),
      .data_print_en(data_print_en_fake),
      .data_print(data_print_fake)
  );


endmodule
