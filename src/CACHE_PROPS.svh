// DCache.svとDCacheTable.svの通信に用いる構造体等を定義する.

`include "COMMON_PARAMS.svh"
`include "HART_DEFS.svh"
`include "CSR_PROPS.svh"

`ifndef DCACHE_PROPS_IFDEF
`define DCACHE_PROPS_IFDEF


package CACHE_PROPS;
  import COMMON_PARAMS::*;
  import HART_DEFS::*;
  import CSR_PROPS::*;

  // [2026-12-12] cache_req*_t の addr_db_aligned の幅. vaddrとpaddrの広い方.
  localparam int unsigned CACHE_ADDR_WIDTH = (VADDR_WIDTH > PADDR_WIDTH) ? VADDR_WIDTH : PADDR_WIDTH;

  // --------------------------------------------------------------------------
  // MSHRのステータス
  // --------------------------------------------------------------------------
  // mshrのエントリに対応するinput stackのエントリは,mshrの入っている場所と同じ位置(idx)に存在する.
  // キャッシュライン64Byteを8つのdw単位のバンクに分割したものの状態.
  // dw単位で状態を管理.
  typedef enum logic [2:0] {
    BEFORE_CB_ALLOCATION = 3'b000,  // cbの確保には1サイクルかかるので,それが完了するまでのステータス
    DURING_CB_ALLOCATION = 3'b001,
    BEFORE_WRITE_BACK = 3'b010,  //
    DURING_WRITE_BACK = 3'b011,  //
    BEFORE_REQUEST = 3'b100,  //
    DURING_REQUEST = 3'b101,  // リクエスト中.
    CB_UPDATED = 3'b110,  // リクエストの内容がcbに反映された状態.
    STATE_PER_DW_NONE = 3'b111
  } state_per_db_t;

  // ----------------------------------------------------------------
  // reqのマスクと符号拡張ポリシー
  // ----------------------------------------------------------------
  typedef enum logic [3:0] {
    READ_BYTE = 4'b0000,
    READ_HALF_WORD = 4'b0001,
    READ_WORD = 4'b0010,
    READ_DOUBLE_WORD = 4'b0011,
    READ_QUAD_WORD,
    WRITE_BYTE,
    WRITE_HALF_WORD,
    WRITE_WORD,
    WRITE_DOUBLE_WORD,
    WRITE_QUAD_WORD,
    REQ_POLICY_NONE
  } req_policy_e;



  // ----------------------------------------------------------
  // CBから読み出したものの送り先.
  // ----------------------------------------------------------
  typedef enum logic [2:0] {
    READ_WRITE_BACK = 3'b000,  // CBから読み込んで,write-backの為に下位レイヤに内容を送る
    READ_REQ_FROM_UPPER = 3'b001,  // 上位レイヤからの読み込みリクエスト
    WRITE_UPDATE = 3'b010,         // リクエストに対する下位レイヤからの返答で新しい情報にcbをアップデートする
    WRITE_REQ_FROM_UPPER = 3'b011,  // 上位レイヤからの書き込みリクエスト
    CB_REQ_TYPE_NONE = 3'b100
  } cb_req_type_e;


  // // ---------------------------------------------------------------------
  // // Cacheの入出力
  // // ---------------------------------------------------------------------
  // // CPU <=> L1Cache, L1Cache <=> L2Cache のやり取りの構造体
  // // availqにもcache_req_t の形で入れる.
  // // すべてのリクエストは64bit単位で行う.
  // typedef struct packed {
  //   logic valid;

  //   // Cache_Subsystemに入れるときにつけられる一意な番号.ROBの番号とか.
  //   // キャッシュから更に下位レイヤに送ったreqが戻ってきたときは,cbをアップデートするだけなのでidのようなものは不要.
  //   int unsigned id;
  //   // dcache => l2cache か icache => l2cache かの判断に用いる.
  //   // そのため,dcacheから出ていくreqやicacheから出ていくreq以外には用いない.
  //   // これlogicでよくね?
  //   int unsigned id_sub;


  //   // flushしてもcacheに出したreqは消さないので,
  //   // flush前のread_reqに対するresを受け取らないようにgenerationで管理する.
  //   int unsigned generation;

  //   req_policy_e  req_policy;
  //   cb_req_type_e cb_req_type;

  //   logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
  //   // piptならpaddr_valid==1でpaddrを渡す(この時vaddrは使用しない).viptならpaddr_valid==0
  //   logic paddr_valid;
  //   logic [PADDR_WIDTH-1:0] paddr_db_aligned;
  //   logic [$clog2(DW_SIZE)-1:0] byte_in_db_idx;


  //   // viptならsatpを用いてキャッシュの内部でtlbを探索する.
  //   csr_reg_u satp;
  //   logic [XLEN-1:0] data;
  // } cache_req_t;

  // typedef struct packed {
  //   logic valid;
  //   int unsigned id;
  //   int unsigned id_sub;
  //   int unsigned generation;

  //   // page_faultを起こすようなリクエストの場合.
  //   logic is_page_fault;
  //   // access faultを起こすようなリクエストだった場合
  //   logic is_access_fault;

  //   req_policy_e  req_policy;
  //   cb_req_type_e cb_req_type;

  //   logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
  //   logic [PADDR_WIDTH-1:0] paddr_db_aligned;
  //   logic [$clog2(DW_SIZE)-1:0] byte_in_db_idx;
  //   logic [63:0] data;
  // } cache_res_t;


  typedef struct packed {
    logic valid;

    // Cache_Subsystemに入れるときにつけられる一意な番号.ROBの番号とか.
    // キャッシュから更に下位レイヤに送ったreqが戻ってきたときは,cbをアップデートするだけなのでidのようなものは不要.
    req_id_t id;
    // dcache => l2cache か icache => l2cache かの判断に用いる.
    // そのため,dcacheから出ていくreqやicacheから出ていくreq以外には用いない.
    // 値は0/1のみなので1bit.
    logic id_sub;


    // flushしてもcacheに出したreqは消さないので,
    // flush前のread_reqに対するresを受け取らないようにgenerationで管理する.
    req_gen_t generation;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    // piptならpaddr_valid==1でpaddrを渡す.viptならpaddr_valid==0でvaddrを渡す.
    logic paddr_valid;
    // [2026-12-12] vaddrとpaddrは同時には使わないので1つのフィールドにまとめた.
    // paddr_valid==1ならpaddr(下位PADDR_WIDTHビット),0ならvaddr(下位VADDR_WIDTHビット)が入る.
    logic [CACHE_ADDR_WIDTH-1:0] addr_db_aligned;
    logic [2:0] byte_in_db_idx;

    logic [63:0] data;
    // viptならsatpを用いてキャッシュの内部でtlbを探索する.
    // [2026-12-12] 最下位に置く. Cache(IS_PIPT=1)はキューに入れるときにこの部分を落とす.
    req_satp_t satp;
  } cache_req64_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // 対応するreqのid.
    logic id_sub;  // 対応するreqのid_sub.
    req_gen_t generation;  // 対応するreqのgeneration.

    // page_faultを起こすようなリクエストの場合.
    logic is_page_fault;
    // access faultを起こすようなリクエストだった場合
    logic is_access_fault;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
    logic [PADDR_WIDTH-1:0] paddr_db_aligned;
    logic [2:0] byte_in_db_idx;
    logic [63:0] data;
  } cache_res64_t;




  typedef struct packed {
    logic valid;

    // Cache_Subsystemに入れるときにつけられる一意な番号.ROBの番号とか.
    // キャッシュから更に下位レイヤに送ったreqが戻ってきたときは,cbをアップデートするだけなのでidのようなものは不要.
    req_id_t id;
    // dcache => l2cache か icache => l2cache かの判断に用いる.
    // そのため,dcacheから出ていくreqやicacheから出ていくreq以外には用いない.
    // 値は0/1のみなので1bit.
    logic id_sub;


    // flushしてもcacheに出したreqは消さないので,
    // flush前のread_reqに対するresを受け取らないようにgenerationで管理する.
    req_gen_t generation;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    // piptならpaddr_valid==1でpaddrを渡す.viptならpaddr_valid==0でvaddrを渡す.
    logic paddr_valid;
    // [2026-12-12] vaddrとpaddrは同時には使わないので1つのフィールドにまとめた.
    // paddr_valid==1ならpaddr(下位PADDR_WIDTHビット),0ならvaddr(下位VADDR_WIDTHビット)が入る.
    logic [CACHE_ADDR_WIDTH-1:0] addr_db_aligned;
    logic [3:0] byte_in_db_idx;

    logic [127:0] data;
    // viptならsatpを用いてキャッシュの内部でtlbを探索する.
    // [2026-12-12] 最下位に置く. Cache(IS_PIPT=1)はキューに入れるときにこの部分を落とす.
    req_satp_t satp;
  } cache_req128_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // 対応するreqのid.
    logic id_sub;  // 対応するreqのid_sub.
    req_gen_t generation;  // 対応するreqのgeneration.

    // page_faultを起こすようなリクエストの場合.
    logic is_page_fault;
    // access faultを起こすようなリクエストだった場合
    logic is_access_fault;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
    logic [PADDR_WIDTH-1:0] paddr_db_aligned;
    logic [3:0] byte_in_db_idx;
    logic [127:0] data;
  } cache_res128_t;

  // CPU側のI-cache接続幅はフェッチする命令数に合わせる。
  typedef struct packed {
    logic valid;

    // Cache_Subsystemに入れるときにつけられる一意な番号.ROBの番号とか.
    // キャッシュから更に下位レイヤに送ったreqが戻ってきたときは,cbをアップデートするだけなのでidのようなものは不要.
    req_id_t id;
    // dcache => l2cache か icache => l2cache かの判断に用いる.
    // そのため,dcacheから出ていくreqやicacheから出ていくreq以外には用いない.
    // 値は0/1のみなので1bit.
    logic id_sub;


    // flushしてもcacheに出したreqは消さないので,
    // flush前のread_reqに対するresを受け取らないようにgenerationで管理する.
    req_gen_t generation;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
    // piptならpaddr_valid==1でpaddrを渡す(この時vaddrは使用しない).viptならpaddr_valid==0
    logic paddr_valid;
    logic [PADDR_WIDTH-1:0] paddr_db_aligned;
    logic [$clog2(INSTR_SIZE * NUM_OF_FETCH)-1:0] byte_in_db_idx;


    // viptならsatpを用いてキャッシュの内部でtlbを探索する.
    req_satp_t satp;
    logic [INT_SIZE * NUM_OF_FETCH-1:0] data;
  } icache_req_t;

  typedef struct packed {
    logic valid;
    req_id_t id;  // 対応するreqのid.
    logic id_sub;  // 対応するreqのid_sub.
    req_gen_t generation;  // 対応するreqのgeneration.

    // page_faultを起こすようなリクエストの場合.
    logic is_page_fault;
    // access faultを起こすようなリクエストだった場合
    logic is_access_fault;

    req_policy_e  req_policy;
    cb_req_type_e cb_req_type;

    logic [VADDR_WIDTH-1:0] vaddr_db_aligned;
    logic [PADDR_WIDTH-1:0] paddr_db_aligned;
    logic [$clog2(INSTR_SIZE * NUM_OF_FETCH)-1:0] byte_in_db_idx;
    logic [INT_SIZE * NUM_OF_FETCH-1:0] data;
  } icache_res_t;






endpackage

`endif
