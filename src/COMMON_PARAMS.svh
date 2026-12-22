// 各種パラメータの設定.

`ifndef COMMON_PARAMS_IFDEF
`define COMMON_PARAMS_IFDEF

// -----------------------------------
// コンパイル対象の切り替え
// -----------------------------------
// ビルド時に ASIC_COMPILE と FPGA_COMPILE のどちらか一方を指定する。
// シミュレーション時は VERILATOR_COMPILE も指定する。
// Verible が非選択分岐の `error を未定義マクロと判定するため、展開を遅らせる。
`define HIBACHI_CONFIG_ERROR(msg) `error msg
`ifdef ASIC_COMPILE
`ifdef FPGA_COMPILE
`HIBACHI_CONFIG_ERROR("ASIC_COMPILE and FPGA_COMPILE are mutually exclusive")
`endif
`elsif FPGA_COMPILE
`else
`HIBACHI_CONFIG_ERROR("Define either ASIC_COMPILE or FPGA_COMPILE")
`endif
`undef HIBACHI_CONFIG_ERROR

// FPGA_COMPILE はシミュレーションでも定義される.
// 実機だけで有効にするコードは, さらに`ifndef VERILATOR_COMPILEで囲む.

// -----------------------------------
// 機能の切り替え
// -----------------------------------
// load wait table (IntIssueQueue.sv). 一度メモリ順序違反を起こしたロードを, ALの先頭に来るまで
// 発行させない. 既定では無効 (CoreMark で無効の方が IPC が 1.25 -> 1.44 と高かった).
// 使うときはこの行を有効にするか, ビルド時に -DUSE_LWT を付ける.
// `define USE_LWT



// -----------------------------------
// デバッグ用パラメータ
// -----------------------------------

// [2026-12-08] デバッグ専用の信号・フィールド(ROBのrd_val,ld/stのvaddr,al_metaのrs2/物理レジスタ番号など)を持つ.
// 機能には影響しない. 未定義なら持たず,面積を減らす. Verilatorでも,-DDEBUG_EN(make DEBUG=1)を付けたときだけ有効.
// `ifndef DEBUG_EN
// `define DEBUG_EN
// `endif

// // // // コメントアウトするとログを取らなくなる.
// // // コミットログ.
// `ifndef COMMITLOG_EN
// `define COMMITLOG_EN
// `endif

// // // // // メインログ(詳細なコミットログ).
// `ifndef MAINLOG_EN
// `define MAINLOG_EN
// `endif

// `ifndef PCGENLOG_EN
// `define PCGENLOG_EN
// `endif

// // cacheのwrite_back
// `ifndef CACHE_WB_EN
// `define CACHE_WB_EN
// `endif

// // cacheのinvalidate
// `ifndef CACHE_INV_EN
// `define CACHE_INV_EN
// `endif

// cacheのres_out
// `ifndef CACHE_RES_OUT_EN
// `define CACHE_RES_OUT_EN
// `endif

// // cacheのreq_in
// `ifndef CACHE_REQ_IN_EN
// `define CACHE_REQ_IN_EN
// `endif

// // cacheのreq_in
// `ifndef LSU_LOG
// `define LSU_LOG
// `endif

// // ifq
// `ifndef IFQ_EN
// `define IFQ_EN
// `endif

// // decoder
// `ifndef DECODERLOG_EN
// `define DECODERLOG_EN
// `endif

// // pw
// `ifndef PW_EN
// `define PW_EN
// `endif

// mainmermoy
// `ifndef MMLOG_EN
// `define MMLOG_EN
// `endif


// uart device
// `ifndef UARTLOG_EN
// `define UARTLOG_EN
// `endif

// CSR RF 
// `ifndef CSRRFLOG_EN
// `define CSRRFLOG_EN
// `endif

// Simulation-only reports use real arithmetic and file I/O.
`ifndef SYNTHESIS
// IPCや,どのくらいの時間の間stallが,どこの場所で発生しているかなどのログ
`ifndef PRINT_IPC
`define PRINT_IPC
`endif

// 卒業した命令のうち,どのmispredictionがどれくらい発生しているかのログ.
//`ifndef PRINT_FLUSH_RATION
//`define PRINT_FLUSH_RATION
//`endif
`endif

package COMMON_PARAMS;

`ifdef FPGA_COMPILE
  // KV260 PL0: RPLL / 25 (Vivado の ACT_FREQMHZ = 39.999599)
  localparam int unsigned CLK_HZ = 39_999_599;
`else
  localparam int unsigned CLK_HZ = 200_000_000;
`endif

  // --------------------------------
  // 基礎設定
  // --------------------------------
  // 1サイクルでフェッチする命令の数.
`ifdef ASIC_COMPILE
  localparam int unsigned NUM_OF_FETCH = 4;
`else
  localparam int unsigned NUM_OF_FETCH = 2;
`endif
  localparam int unsigned NUM_OF_INSTR_IN_FETCH = NUM_OF_FETCH;

  // SV39
  localparam int unsigned VADDR_WIDTH = 39;
  // Sv39の仕様上の物理アドレス幅(PTEのPPNが44bit + page offset 12bit).
  // PMPのアドレス比較など、仕様どおりの幅で計算したい箇所で用いる.
  localparam int unsigned SV39_PADDR_WIDTH = 56;

  // 実装する物理アドレス空間の設定.
  // RISC-Vでは実装が持つ物理アドレスのbit数を仕様上限(56bit)より小さくしてよいので,
  // DRAMの終端アドレスが収まる最小の幅をコア内部の物理アドレス幅とする.
  // DRAMのサイズを変えたいときはDRAM_SIZEを変えれば,PADDR_WIDTHやPMAも追従する.
  // DRAMの先頭物理アドレス.
  localparam longint unsigned DRAM_BASE = 64'h0000_0000_8000_0000;
  // DRAMのサイズ(byte). 現在は最大1GiB.
  localparam longint unsigned DRAM_SIZE = 64'h0000_0000_4000_0000;
  // DRAMの終端(この値自身は含まない)の物理アドレス.
  localparam longint unsigned PADDR_TOP = DRAM_BASE + DRAM_SIZE;
  // コア内部で扱う物理アドレスの幅. PADDR_TOP-1を表現できる最小のbit数.
  localparam int unsigned PADDR_WIDTH = $clog2(PADDR_TOP);

  // [2026-12-15] ASIC用の外部メモリリンク(ExtLink.sv)の設定. ASIC_COMPILEを定義したときのみ使う.
  // リンクのデータ幅(bit). 8, 16, 32のいずれか.
  //   8: Basys3 (PMOD), 16: Nexys A7 (PMOD), 32: Nexys Video (FMC LPC) を想定.
`ifdef EXT_LINK_WIDTH_OVERRIDE
  // シミュレーションでの比較用 (例: -DEXT_LINK_WIDTH_OVERRIDE=32)
  localparam int unsigned EXT_LINK_WIDTH = `EXT_LINK_WIDTH_OVERRIDE;
`else
  localparam int unsigned EXT_LINK_WIDTH = 16;
`endif
  // リンクのクロック = コアのクロック / EXT_LINK_CLK_DIV. 2以上の偶数.
  // [2026-12-15] 4->2. 応答待ちを短くするため. 実機では入出力のタイミングが厳しくなる.
  localparam int unsigned EXT_LINK_CLK_DIV = 2;
  // 応答待ちにできる読み出しリクエストの最大数.
  localparam int unsigned EXT_LINK_MAX_OUTSTANDING = 16;  // 受け付けた読み出しの数(ラインバッファから返すものを含む)

  // 64bitまでの幅のアドレス(PTEから作ったSv39の56bit物理アドレスや,Bareモードでのアドレスなど)を,
  // コア内部の物理アドレス幅に変換する. 呼び出し側でゼロ拡張して渡す.
  // PADDR_WIDTHで表現できない(上位bitが立っている)アドレスは,どのデバイスも割り当てられていない
  // アドレス0に置き換える. これによりPMA_NONEとなり,上位bitを切り捨てて別のアドレスに化けることなくaccess faultになる.
  function automatic logic [PADDR_WIDTH-1:0] to_paddr(input logic [63:0] addr);
    if ((addr >> PADDR_WIDTH) != '0) begin
      return '0;
    end
    return addr[PADDR_WIDTH-1:0];
  endfunction

  // --------------------------------
  // キャッシュ/TLB/メモリへのリクエストに付けるタグの幅
  // --------------------------------
  // リクエストのid(LDQ/STQ番号,fetch_id,TMB番号,MSHR番号など)の幅.
  // fetch_idのような単調増加カウンタはこの幅でwrapする.
  localparam int unsigned REQ_ID_WIDTH = 16;
  // リクエストのid型.
  typedef logic [REQ_ID_WIDTH-1:0] req_id_t;

  // flush前のリクエストに対する応答を捨てるためのgenerationの幅.
  // Renamerが持つ大域generationカウンタもこの幅でwrapする.
  localparam int unsigned REQ_GEN_WIDTH = 16;
  // generation型.
  typedef logic [REQ_GEN_WIDTH-1:0] req_gen_t;

  // ページサイズは4KiB
  localparam int unsigned PAGESIZE = 4096;
  localparam int unsigned PAGE_OFFSET_WIDTH = $clog2(PAGESIZE);

  // Double-wordのサイズ.64bit=8Byte
  localparam int unsigned DW_SIZE = 8;

  // 型のサイズ
  localparam int unsigned INT_SIZE = 32;

  // DW単位に含まれる命令の数
  localparam int unsigned INSTR_SIZE = 4;
  localparam int unsigned NUM_OF_INSTR_IN_DW = 2;
  localparam int unsigned NUM_OF_DW_IN_FETCH = NUM_OF_INSTR_IN_FETCH / NUM_OF_INSTR_IN_DW;

  // レジスタ長
  localparam int unsigned XLEN = 64;
  localparam int unsigned WORD_SIZE = 32;
  localparam int unsigned DWORD_SIZE = 64;

  // 論理レジスタの数.
  localparam int unsigned NUM_OF_LOGREGS = 32;
  // 論理レジスタの数.
  localparam int unsigned NUM_OF_LOGREGS = 32;
  // 論理レジスタ番号のビット幅.
  localparam int unsigned LOGREG_IDX_WIDTH = $clog2(NUM_OF_LOGREGS);

  // ----------------------------------------
  // 性能パラメータ
  // ----------------------------------------

  // IFQのサイズ.一つのエントリでNUM_OF_FETCH個の命令を保持する.
  // よって,IFQに保持できる命令の数 = IFQ_SIZE * NUM_OF_FETCH
  localparam int unsigned IFQ_SIZE = 4;

  // 分岐先予測器のエントリ数。2の累乗を指定する。
  localparam int unsigned BTB_ENTRIES = 512;
  // [2026-12-07] マイクロBTB(uBTB)のエントリ数. st1で組み合わせ回路で引き,taken分岐の1サイクルの空きを無くす.
`ifdef ASIC_COMPILE
  localparam int unsigned UBTB_ENTRIES = 64;
`else
  localparam int unsigned UBTB_ENTRIES = 16;
`endif
  // RAS(Return Address Stack)のエントリ数.2の累乗を指定する.
  // デコード段で投機的に更新するスタックと,コミット時に更新するスタックの2本を持つ.
  localparam int unsigned RAS_ENTRIES = 16;
  localparam int unsigned PRED_BASE_ENTRIES = 512;
  localparam int unsigned PRED_TAGGED_ENTRIES = 256;
  // [2026-12-07] 分岐予測器のパス履歴のビット数. takenになった分岐/ジャンプ1つにつき2bitずつ押し出す.
  localparam int unsigned PRED_GHIST_BITS = 64;

  // [2026-12-07 分岐マスク] 同時に実行中にできる未解決分岐(条件分岐とJALR)の数.
  // 分岐はrename時にタグを1つ受け取り,後続の命令は「自分より古い未解決分岐」のビットマスクを持つ.
  // 予測ミスが判明したら,そのビットを持つ命令だけを各モジュールで消す.
  // タグが足りなければrenameを止める.
`ifdef ASIC_COMPILE
  localparam int unsigned NUM_OF_BR_TAGS = 32;
`else
  localparam int unsigned NUM_OF_BR_TAGS = 8;
`endif
  localparam int unsigned BR_TAG_WIDTH = $clog2(NUM_OF_BR_TAGS);

  // Active Listのサイズ(=最大in flight数)
  // ASICの外部リンク経由のメモリ待ちを独立命令で隠す。FPGA版の容量は維持する。
`ifdef ASIC_COMPILE
  localparam bit USE_EXT_LINK = 1;
`else
  localparam bit USE_EXT_LINK = 0;
`endif

  localparam int unsigned ACTIVELIST_SIZE = USE_EXT_LINK ? 64 : 16;


  // 物理レジスタの数.
  // arithmetic register と robが別々ではなく,一つの物理レジスタになっているタイプなので,
  // 物理レジスタの数 >= activelistのサイズ + 論理レジスタの数 である必要がある.
  localparam int unsigned NUM_OF_PHYREGS = ACTIVELIST_SIZE + NUM_OF_LOGREGS;


  // アドレス変換を行わない場合(テスト用)
  localparam logic MMU_DISABLED = 0;


  // ページウォーカーの数.
  // TODO: 今の実装だと1固定なので後でMMUを改変.
  localparam int unsigned NUM_OF_PW = 1;

  // -------------------------------------------------------------
  // Active List
  // --------------------------------------------------------------
  // アクティブリストのエントリ数.
  // ROB
  localparam int unsigned AL_IDX_WIDTH = $clog2(ACTIVELIST_SIZE);

  // 1サイクルで卒業する命令の数.基本的には NUM_OF_FETCH に同じ.
  localparam int unsigned NUM_OF_GRADUATE = NUM_OF_FETCH;


  // --------------------------------------------------------------
  // Int Issue Queue
  // --------------------------------------------------------------
  // iiq自体のサイズ.バンク単位なので,収容できる命令の数は IIQ_SIZE * NUM_OF_FETCH になる.
  localparam int unsigned IIQ_SIZE = USE_EXT_LINK ? 16 : 8;
  // 発行数
  // localparam int unsigned NUM_OF_ARI_ISSUE = 1;
  localparam int unsigned NUM_OF_ARI_ISSUE = USE_EXT_LINK ? 3 : 2;
  localparam int unsigned NUM_OF_DIV_ISSUE = 1;

  localparam int unsigned NUM_OF_CSR_ISSUE = 1;

  localparam int unsigned NUM_OF_LD_ISSUE = 1;
  localparam int unsigned NUM_OF_ST_AMO_ISSUE = 1;

  localparam int unsigned NUM_OF_LDST_ISSUE = NUM_OF_LD_ISSUE + NUM_OF_ST_AMO_ISSUE;
  localparam int unsigned NUM_OF_ISSUE = NUM_OF_ARI_ISSUE + NUM_OF_DIV_ISSUE + NUM_OF_CSR_ISSUE + NUM_OF_LDST_ISSUE;

  // ------------------------------------------------------------
  // 各実行ユニットの実行数
  // ------------------------------------------------------------
  localparam int unsigned NUM_OF_ARI_EXE = NUM_OF_ARI_ISSUE;
  localparam int unsigned NUM_OF_DIV_EXE = NUM_OF_DIV_ISSUE;
  localparam int unsigned NUM_OF_CSR_EXE = NUM_OF_CSR_ISSUE;

  // 1サイクルにSTQから何個のst命令を実行するか.
  // 1サイクルにNUM_OF_ST_EXEより多くのst命令を卒業させることはできない.
  // ここの値はNUM_OF_LD_ISSUEやNUM_OF_ST_AMO_ISSUEの値に合わせるのが望ましいが,別にそうしなくても動くは動く.
  // NUM_OF_ST_EXE=NUM_OF_ST_AMO_ISSUEにすることに若干違和感があったのでこうしている.
  // amoの実行はldとstの実行に按分されるので.
  localparam int unsigned NUM_OF_LD_EXE = NUM_OF_LD_ISSUE;
  localparam int unsigned NUM_OF_ST_EXE = 1;

  // ld,stにしろmmioはalの先頭でないと実行されないので,2つ以上が同時に実行されることはない.
  // localparam int unsigned NUM_OF_MMIO_EXE = 1;

  // 実行ユニットの出力ポートの合計が最大のフィードバック数.
  // [2026-12-12] DIV(乗算含む), CSR の結果で1本のフィードバック(=PRFの書き込みポート,
  // IQのwakeup,ALへの完了通知)を共有するか. どちらも1命令ずつ処理する低頻度のユニットなので,
  // 共有してもほとんど性能が落ちない. 同じサイクルに重なったら DIV > CSR の順に通し,
  // CSRは結果を保持して待つ(Top.svのmisc_ready_csr).
  // [2026-12-12] DIV(乗算含む), CSR の結果で1本のフィードバック(=PRFの書き込みポート,
  // IQのwakeup,ALへの完了通知)を共有するか. どちらも1命令ずつ処理する低頻度のユニットなので,
  // 共有してもほとんど性能が落ちない. 同じサイクルに重なったら DIV > CSR の順に通し,
  // CSRは結果を保持して待つ(Top.svのmisc_ready_csr).
  // NUM_OF_DIV_EXE == NUM_OF_CSR_EXE == 1 を前提にする.
  localparam bit SHARE_MISC_RESULT_PORT = 1;
  // フィードバックの並び: ALU, DIV, LD, ST, CSR.
  // SHARE_MISC_RESULT_PORT のときは ALU, DIV(=CSR), LD, ST.
  // フィードバックの並び: ALU, DIV, LD, ST, CSR.
  // SHARE_MISC_RESULT_PORT のときは ALU, DIV(=CSR), LD, ST.
  localparam int unsigned NUM_OF_RESULT_FEEDBACKS = SHARE_MISC_RESULT_PORT
          ? NUM_OF_ARI_EXE + NUM_OF_DIV_EXE + NUM_OF_LD_EXE + NUM_OF_ST_EXE
          : NUM_OF_ARI_EXE + NUM_OF_DIV_EXE + NUM_OF_LD_EXE + NUM_OF_ST_EXE + NUM_OF_CSR_EXE;
          : NUM_OF_ARI_EXE + NUM_OF_DIV_EXE + NUM_OF_LD_EXE + NUM_OF_ST_EXE + NUM_OF_CSR_EXE;
  // 各実行ユニットのフィードバックの先頭番号.
  localparam int unsigned FB_DIV_BASE = NUM_OF_ARI_EXE;
  localparam int unsigned FB_LD_BASE = FB_DIV_BASE + NUM_OF_DIV_EXE;
  localparam int unsigned FB_ST_BASE = FB_LD_BASE + NUM_OF_LD_EXE;
  localparam int unsigned FB_CSR_BASE = SHARE_MISC_RESULT_PORT ? FB_DIV_BASE : FB_ST_BASE + NUM_OF_ST_EXE;

  // --------------------------------------------------------------=
  // LSU
  // --------------------------------------------------------------=
  // 性能調整用パラメータ.
  // 各バンクごとのldq,stqのサイズ.LDQが収容できる命令の数はLDQ_BANK_SIZE * NUM_OF_FETCHになる.
  // STQが収容できる命令の数はSTQ_BANK_SIZE * NUM_OF_ST_FETCHになる.
  localparam int unsigned LDQ_BANK_SIZE = USE_EXT_LINK ? 8 : 4;
  localparam int unsigned STQ_BANK_SIZE = USE_EXT_LINK ? 8 : 4;
  // fenceqだけはバンク化しないので全体のサイズ.8以上にしないと壊れる?
  localparam int unsigned FENCEQ_SIZE = 8;

  // ------------------------------------------------------------------------------------------
  // pmp
  // ------------------------------------------------------------------------------------------
  // pmpcfgの数. pmpaddrはこれの8倍.
  localparam int unsigned NUM_OF_PMPCFG = 1;



  // ------------------------------------------------
  // 各キャッシュのサイズパラメータ
  // ------------------------------------------------
  // TODO* ページサイズとcl,setの関係を注意.ICACHE_CL_SIZE*NUM_OF_ICACHE_SETS <= 4KiB
  // まあdcacheは実質的にviptでなくpiptなのでページサイズ超えても問題は無いかも?
  // ASIC: 4 way * 128 set * 32 B = 16 KiB。way数で容量を決め,既存SRAMの形状を維持する。
  //   [2026-12-22] 32 KiB (8 way) から半分にした. テストモードの I$ 領域 (16 KiB) と一致する.
  // FPGA: 2 way * 128 set * 32 B = 8 KiB。
  localparam int unsigned NUM_OF_ICACHE_WAYS = USE_EXT_LINK ? 4 : 2;
  localparam int unsigned NUM_OF_ICACHE_SETS = 128;
  localparam int unsigned ICACHE_CL_SIZE = 32;
  localparam int unsigned NUM_OF_ICACHE_MSHR = 2;
  localparam int unsigned ICACHE_REQQ_SIZE = 2;
  localparam int unsigned ICACHE_AQ_SIZE = 2;

  localparam int unsigned NUM_OF_DCACHE_WAYS = USE_EXT_LINK ? 4 : 2;
  // ASIC: 4 way * 256 set * 32 B = 32 KiB。FPGA: 2 wayで16 KiB。
  localparam int unsigned NUM_OF_DCACHE_SETS = USE_EXT_LINK ? 256 : 256;
  localparam int unsigned DCACHE_CL_SIZE = 32;
  // [2026-12-15] 2->8. ASIC(外部リンク)で複数のミスを同時に処理するため.
  localparam int unsigned NUM_OF_DCACHE_MSHR = 8;
  // Cacheの空き判定には同時要求数（ASICはロード2＋ストア1）以上の深さが必要。
  localparam int unsigned DCACHE_REQQ_SIZE = USE_EXT_LINK ? 4 : 2;
  localparam int unsigned DCACHE_AQ_SIZE = 4;



  // ---------------------------------
  // DCacheのパラメータ
  // ---------------------------------
  localparam int unsigned NUM_OF_DCACHE_CB_READ_REQ = NUM_OF_LD_EXE;
  localparam int unsigned NUM_OF_DCACHE_CB_WRITE_REQ = NUM_OF_ST_EXE;


  // Dcacheからの返却はnum_of_ld_exeにするのは,入力と大きさを合わせてボトルネックにならないようにするため.
  // なお,st命令からは返却が無いためその分のres用ポートは用意していない.
  // あと,PWをdcacheをつなぐことにしたのでその分reqの数を増やす.
  localparam int unsigned NUM_OF_REQ_TO_DCACHE = NUM_OF_LD_EXE + NUM_OF_ST_EXE + NUM_OF_PW;
  localparam int unsigned NUM_OF_RES_FROM_DCACHE = NUM_OF_LD_EXE;


  // DCacheからメインメモリへのリクエスト.
  // localparam int unsigned NUM_OF_DCACHE_REQ_OUT = 1;
  // localparam int unsigned NUM_OF_DCACHE_RES_IN = 1;

  localparam int unsigned NUM_OF_REQ_FROM_DCACHE_TO_MM = 1;
  localparam int unsigned NUM_OF_RES_FROM_MM_TO_DCACHE = NUM_OF_REQ_FROM_DCACHE_TO_MM;


  // --------------------------------
  // ICacheのパラメータ
  // --------------------------------
  localparam int unsigned NUM_OF_REQ_TO_ICACHE = 1;
  localparam int unsigned NUM_OF_RES_FROM_ICACHE = NUM_OF_REQ_TO_ICACHE;


  localparam int unsigned NUM_OF_ICACHE_CB_READ_REQ = NUM_OF_REQ_TO_ICACHE;
  // キャッシュのアップデート用に書き込みは必要.
  localparam int unsigned NUM_OF_ICACHE_CB_WRITE_REQ = 1;

  // Icacheからメインメモリへのリクエスト.
  // localparam int unsigned NUM_OF_ICACHE_REQ_OUT = 1;
  // localparam int unsigned NUM_OF_ICACHE_RES_IN = NUM_OF_ICACHE_REQ_OUT;

  localparam int unsigned NUM_OF_REQ_FROM_ICACHE_TO_MM = 1;
  localparam int unsigned NUM_OF_RES_FROM_MM_TO_ICACHE = NUM_OF_REQ_FROM_ICACHE_TO_MM;

  // ------------------------------------------------
  // L2Cacheのパラメータ
  // -------------------------------------------------
  // 今l2cache消したので,NUM_OF_MM_PORT_CONNECTED_TO_L2Cache はNUM_OF_REQ_OUT_FROM_ICAHCE+NUM_OF_REQ_OUT_FROM_DCACHE
  // localparam int unsigned NUM_OF_MM_PORT_CONNECTED_TO_L2CACHE = 2;

  // ---------------------------------------------------------------------------------
  // 性能パラメータ
  // ---------------------------------------------------------------------------------

  // ITLB
  localparam int unsigned NUM_OF_ITLB_WAYS = 1;
  localparam int unsigned NUM_OF_ITLB_SETS = 32;
  localparam int unsigned ITLB_PB_BANK_SIZE = 4;

  // DTLB
  localparam int unsigned NUM_OF_DTLB_WAYS = 1;
  localparam int unsigned NUM_OF_DTLB_SETS = 32;
  localparam int unsigned DTLB_PB_BANK_SIZE = 4;


  // L2TLBは面積削減のため削除した(L1TLBのミスは直接PageWalkerへ).


  // --------------------------------------------------------
  // ITLB
  // --------------------------------------------------------
  // localparam int unsigned NUM_OF_REQ_TO_ITLB = NUM_OF_ICACHE_CB_READ_REQ + NUM_OF_ICACHE_CB_WRITE_REQ;
  localparam int unsigned NUM_OF_REQ_TO_ITLB = NUM_OF_ICACHE_CB_READ_REQ + NUM_OF_ICACHE_CB_WRITE_REQ;
  localparam int unsigned NUM_OF_RES_FROM_ITLB = NUM_OF_REQ_TO_ITLB;


  // --------------------------------------------------------
  // DTLB
  // --------------------------------------------------------
  // NUM_OF_REQ_TO_DTLB = 3
  localparam int unsigned NUM_OF_REQ_TO_DTLB = NUM_OF_DCACHE_CB_READ_REQ + NUM_OF_DCACHE_CB_WRITE_REQ;
  localparam int unsigned NUM_OF_RES_FROM_DTLB = NUM_OF_REQ_TO_DTLB;


endpackage

`endif
