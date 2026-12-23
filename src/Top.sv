`timescale 1ns / 1ps
// 共通 CPU コア。プラットフォーム固有のメモリと周辺回路は外側で接続する。

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "CSR_PROPS.svh"
`include "CACHE_PROPS.svh"
`include "MemoryLayout.svh"

module Top
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import CSR_PROPS::*;
  import CACHE_PROPS::*;
(
    input HART_DEFS::cache_test_t cache_test,
    output logic [1:0][31:0] test_rdata,
    // 主記憶アクセス。各キャッシュが要求を送り、主記憶側から応答を受け取る。
    mm_icache_if.client mm_icache_port,  // 命令キャッシュ用
    mm_dcache_if.client mm_dcache_port,  // データキャッシュ用

    // 外部周辺機器との MMIO。PLIC のレジスタアクセスはコア内部で処理する。
    output HART_DEFS::device_req_t mmio_req_out,  // UART などへの読み書き要求
    input HART_DEFS::device_res_t mmio_res_in,  // 周辺機器からの応答
    input logic mmio_full_in,  // 1 でストアのコミットを抑止（CoreSystem では UART 送信 FIFO が満杯）
    input logic [15:0] external_irq_in,  // PLIC への割り込み要求。ビット番号が割り込み源 ID（UART は 10）

    // フレームバッファ用の専用経路。LSU から DCache を通さずにアクセスする。
    output HART_DEFS::ext_mmio_req_t req_to_fb,  // フレームバッファへの読み書き要求
    input HART_DEFS::device_res_t res_from_fb,  // 読み出し応答
    input logic fb_full,  // 1 でフレームバッファのロード発行とストアのコミットを抑止

    output HART_DEFS::debug_t debug_out,
    input logic clock_in,  // CPU クロック
    input logic reset_in  // CPU リセット（High で有効）

);

  // --------------------------------------------------------------------------
  // デバッグログ
  // --------------------------------------------------------------------------
`ifdef VERILATOR_COMPILE
`ifdef PRINT_IPC
  int ipc_log;
  int ipc_log_status;

  initial begin
    ipc_log_status = $system("mkdir -p ./log");
    ipc_log = $fopen("./log/ipc_log.txt", "w");
    if (ipc_log == 0) begin
      $display("[ERROR][Top.sv] failed to open ./log/ipc_log.txt");
    end
  end
`endif
`endif  // VERILATOR_COMPILE




  // ----------------------------------------------------------------------------------
  // cpu,clock,cpu_resetの設定
  // ----------------------------------------------------------------------------------
  logic cpu_clock;
  (* MARK_DEBUG = "true" *) logic cpu_reset;

  assign cpu_clock = clock_in;
  assign cpu_reset = reset_in;

  // --------------------------------------------------------------------------------
  // op,pcなどの流れ
  // -----------------------------------------------------------------------
  // stage1 => stage2
  // pc_t pc_from_st1_to_st2;

  program_counter_t pc_from_st1_to_st2[NUM_OF_FETCH];

  // stage2 => stage3
  logic [NUM_OF_FETCH-1:0] pred_taken;
  logic [NUM_OF_FETCH-1:0] btb_hit_valid;
  logic [NUM_OF_FETCH-1:0][VADDR_WIDTH-1:0] btb_hit_addr;
  // pc_t pc_from_st2_to_st3;
  program_counter_t pc_from_st2_to_st3[NUM_OF_FETCH];
  pred_btb_result_t pred_btb_result;

  // stage3 => stage4
  ifq_decoder_t raw_op[NUM_OF_FETCH];

  // stage4 => stage5
  decoded_op_t decoded_op[NUM_OF_FETCH];

  // stage5 => stage6
  vuop_front_t renamed_op[NUM_OF_FETCH];

  // Stage6 => Stage7
  vuop_front_t issued_op_ari[NUM_OF_ARI_ISSUE];
  vuop_front_t issued_op_div[NUM_OF_DIV_ISSUE];
  vuop_front_t issued_op_ld[NUM_OF_LD_ISSUE];
  vuop_front_t issued_op_st_amo[NUM_OF_ST_AMO_ISSUE];
  vuop_front_t issued_op_csr[NUM_OF_CSR_ISSUE];

  // stage7 => stage8
  vuop_back_t op_rs_ready_ari[NUM_OF_ARI_ISSUE];
  vuop_back_t op_rs_ready_div[NUM_OF_DIV_ISSUE];
  vuop_back_t op_rs_ready_ld[NUM_OF_LD_ISSUE];
  vuop_back_t op_rs_ready_st_amo[NUM_OF_ST_AMO_ISSUE];
  vuop_back_t op_rs_ready_csr[NUM_OF_CSR_ISSUE];

  // stage8 => 
  vuop_result_t result_op_ari[NUM_OF_ARI_EXE];
  vuop_result_t result_op_div[NUM_OF_DIV_EXE];
  vuop_result_t result_op_ld[NUM_OF_LD_EXE];
  vuop_result_t result_op_st[NUM_OF_ST_EXE];
  vuop_result_t result_op_mmio;
  vuop_result_t result_op_csr[NUM_OF_CSR_EXE];
  vuop_result_t result_op[NUM_OF_RESULT_FEEDBACKS];
  // [2026-12-12] 結果のポートを共有するとき(SHARE_MISC_RESULT_PORT),CSRの結果を通せるか.
  // DIV > CSR の優先順位. 通せなければCSRは結果を保持して待つ.
  logic misc_ready_csr;

  // Decoder -> decoded_op -> Renamer -> (Renamer_LSU_if.new_instr) -> LSU -> Top.result_op(_ld) -> Top.result_op -> (Renamer) -> flush → IFQ/Decoder …
  // のループを断ち切るために,result_op2 <= result_op をalways_ffで更新する.
  vuop_result_t result_op2[NUM_OF_RESULT_FEEDBACKS];

  // result_op2 => Int Issue Queue
  feedback_rd_t result_feedback_rd[NUM_OF_RESULT_FEEDBACKS];
  // LSU => Int Issue Queue (ldの早期wakeup)
  feedback_rd_t mul_early_wakeup[NUM_OF_DIV_ISSUE];
  feedback_rd_t ld_early_wakeup[NUM_OF_LD_EXE];


  // flush命令の発生元. 詳細はflushの節を参照. 使用箇所より前で宣言する(Design Compiler対応).
  addr_with_valid_t flush_from_ifq;
  addr_with_valid_t flush_from_decoder;
  addr_with_valid_t flush_from_renamer;

  logic flush_prev;
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      flush_prev <= 0;
    end else begin
      flush_prev <= flush_from_renamer.valid;
    end
  end


  // -----------------------------------------------------------------------
  // feedback, internal connect
  // -----------------------------------------------------------------------
  // フィードバックや各モジュール間の情報伝達

  // renamerやcacheへのリクエスト送信時に参照.
  privilege_level_e priv_rval;

  // renamer => predictor 
  is_taken_feedback_to_pred_t is_taken_feedback_to_pred[NUM_OF_GRADUATE];

  // renamer => btb
  misprediction_feedback_to_btb_t misprediction_feedback_to_btb;

  // renamer => ras: コミットしたJAL/JALRの情報. RASのretiredスタックを更新する.
  feedback_to_ras_t feedback_to_ras[NUM_OF_GRADUATE];
  // decoder => ras: デコード段でのpush/pop要求. RASのspeculativeスタックを更新する.
  ras_spec_op_t ras_spec_op;
  // ras => decoder: speculativeスタックの先頭. returnの飛び先予測に使う.
  ras_top_t ras_top;


  // LSU => Renamer, Int Issue Queue
  logic ld_speculative_feedback_valid;
  logic [AL_IDX_WIDTH-1:0] ld_speculative_feedback_al_idx;

  // Renamer => INt issue queue
  // csr,lwtが有効なld命令などをin_orderに発行するため.
  logic [AL_IDX_WIDTH-1:0] al_rp;

  // Renamer <=> CSR
  csr_renamer_if csr_renamer_port ();

  // Renamer <=> csru
  csru_renamer_if csru_renamer_port ();

  // Renamer <=> LSU
  Renamer_LSU_if renamer_lsu_port ();

  // Renamer <=> Priv
  priv_w_t priv_w;

  // 


  // CSRUnit <=> CSR
  csr_csru_if csr_csru_port ();


  // -----------------------------------------------------------
  // CLINT, PLIC
  // -----------------------------------------------------------

  // LSU <=> CSR
  csr_reg_u satp;

  // PLIC <=> CSR
  csr_plic_if csr_plic_port ();

  // CLINT <=> CSR
  csr_clint_if csr_clint_port ();

  // clint <=> LSU
  device_req_t req_to_clint;
  device_res_t res_from_clint;

  // One LSU device port serves local PLIC registers and external peripherals.
  device_req_t device_req, plic_req;
  device_res_t device_res, plic_res;
  always_comb begin
    plic_req = '0;
    mmio_req_out = '0;
    if (device_req.valid) begin
      if (!cache_test.active && MemoryLayout::get_device_name(device_req.paddr) == DN_PLIC)
        plic_req = device_req;
      else mmio_req_out = device_req;
    end
    device_res = plic_res.valid ? plic_res : mmio_res_in;
  end

  // Cache, TLB, メインメモリ, bootloader
  // ------------------------------------------------------------
  // DCache
  cache_req64_t req_to_dcache[NUM_OF_REQ_TO_DCACHE];
  cache_res64_t res_from_dcache[NUM_OF_RES_FROM_DCACHE];

  // dcacheは,mmuのやり取りとlsuのやり取りに分解.
  // DCache <=> MMU
  cache_req64_t req_to_dcache_from_mmu;
  // 正直そんなにmmuのリクエストがdcacheから帰ってくる頻度は高くないので,res_to_lsu_from_dcacheに合わせる
  cache_res64_t res_to_mmu_from_dcache[NUM_OF_LD_EXE];

  // DCache <=> LSU
  cache_req64_t req_to_dcache_from_lsu[NUM_OF_LD_EXE+NUM_OF_ST_EXE];
  cache_res64_t res_to_lsu_from_dcache[NUM_OF_LD_EXE];
  logic stall_out_from_dcache;

  always_comb begin
    // sub_idが0ならlsuからのreq, sub_idが1ならmmuからのreq

    // req_to_dcache_from_mmu, req_to_dcache_from_lsu => req_to_dcache
    for (int unsigned i = 0; i < NUM_OF_LD_EXE + NUM_OF_ST_EXE; i++) begin
      req_to_dcache[i] = req_to_dcache_from_lsu[i];
      req_to_dcache[i].id_sub = 0;
    end
    // pwが今は一つだけなので
    // req_to_dcache[NUM_OF_LD_EXE+NUM_OF_ST_EXE] = req_to_dcache_from_mmu;
    for (int unsigned i = 0; i < NUM_OF_PW; i++) begin
      req_to_dcache[NUM_OF_LD_EXE+NUM_OF_ST_EXE+i] = req_to_dcache_from_mmu;
      req_to_dcache[NUM_OF_LD_EXE+NUM_OF_ST_EXE+i].id_sub = 1;
    end

    // res_from_dcache => res_to_lsu_from_dcache, res_to_mmu_from_dcache
    res_to_lsu_from_dcache = '{default: 0};
    res_to_mmu_from_dcache = '{default: 0};
    begin
      automatic int unsigned res_to_lsu_counter = 0;
      automatic int unsigned res_to_mmu_counter = 0;
      for (int unsigned i = 0; i < NUM_OF_LD_EXE; i++) begin
        if (res_from_dcache[i].valid) begin
          case (res_from_dcache[i].id_sub)
            0: begin
              res_to_lsu_from_dcache[res_to_lsu_counter] = res_from_dcache[i];
              res_to_lsu_counter++;
            end
            1: begin
              res_to_mmu_from_dcache[res_to_mmu_counter] = res_from_dcache[i];
              res_to_mmu_counter++;
            end
            default: ;
          endcase
        end
      end
    end
  end



  // ICache
  icache_req_t req_to_icache[NUM_OF_REQ_TO_ICACHE];
  icache_res_t res_from_icache[NUM_OF_RES_FROM_ICACHE];
  logic stall_out_from_icache;

  // Boot loader
  bootloader_req_t req_to_bootloader;
  bootloader_res_t res_from_bootloader;


  // TLB
  dtlb_if #(
      .NUM_OF_REQ(NUM_OF_REQ_TO_DTLB),
      .NUM_OF_RES(NUM_OF_RES_FROM_DTLB)
  ) dtlb_port ();

  // NUM_OF_REQ_TO_ITLBが1でなく2になる理由がわからん.
  itlb_if #(
      .NUM_OF_REQ(NUM_OF_REQ_TO_ITLB),
      .NUM_OF_RES(NUM_OF_RES_FROM_ITLB)
  ) itlb_port ();

  BootLoader bl (
      .clock  (cpu_clock),
      .reset  (cpu_reset),
      .req_in (req_to_bootloader),
      .res_out(res_from_bootloader)
  );

  // ----------------------------------------------------------------------
  // stall
  // ----------------------------------------------------------------------


  // st2
  logic stall_out_from_pcbypass;
  logic stall_from_st2_to_st1;
  assign stall_from_st2_to_st1 = stall_out_from_pcbypass || stall_out_from_icache;
  // st3
  logic stall_from_st3_to_st2;
  logic stall_from_st4_to_st3;
  logic stall_from_st5_to_st4;
  logic stall_from_st6_to_st5;
  // stage8でari,ldst,csrのunitに分かれるが,ari,csrは詰まることが無いのでstallしなくていい.
  logic stall_from_st7_to_st6_ldst;
  logic stall_from_st7_to_st6_csr;
  logic stall_from_st7_to_st6_div;

  logic stall_from_st8_to_st7_ldst;
  logic stall_from_st8_to_st7_div;
  assign stall_from_st8_to_st7_ldst = 0;

  logic stall_from_st8_to_st7_csr;

  logic stall_append_to_al;

  csr_reg_u mcycle;
  csr_reg_u minstret;

`ifdef VERILATOR_COMPILE
`ifdef PRINT_IPC

  localparam logic [XLEN-1:0] PRINT_IPC_INTERVAL = XLEN'(10_000_000);

  // -------------------------------------------------------------------=
  // stallしている時間の割合(Debug)
  // -------------------------------------------------------------------=
  // 各stage自身が生成したstall
  logic stall_out_from_pcbypass_local;
  logic stall_out_from_icache_local;
  logic stall_from_st2_to_st1_local;
  logic stall_from_st3_to_st2_local;
  logic stall_from_st4_to_st3_local;
  logic stall_from_st5_to_st4_local;
  logic stall_from_st6_to_st5_local;
  logic stall_from_st7_to_st6_ldst_local;
  logic stall_from_st7_to_st6_csr_local;
  logic stall_from_st7_to_st6_div_local;
  logic stall_from_st8_to_st7_ldst_local;
  logic stall_from_st8_to_st7_div_local;
  logic stall_from_st8_to_st7_csr_local;
  logic stall_append_to_al_local;
  logic stall_out_from_dcache_local;


  always_comb begin
    stall_out_from_pcbypass_local = stall_out_from_pcbypass && !stall_from_st3_to_st2;
    stall_out_from_icache_local = stall_out_from_icache && !stall_from_st3_to_st2;

    stall_from_st2_to_st1_local =
        (stall_out_from_pcbypass || stall_out_from_icache) && !stall_from_st3_to_st2;

    stall_from_st3_to_st2_local = stall_from_st3_to_st2 && !stall_from_st4_to_st3;

    stall_from_st4_to_st3_local =
        stall_from_st4_to_st3 && !(stall_from_st5_to_st4 || stall_append_to_al);

    stall_from_st5_to_st4_local =
        stall_from_st5_to_st4 && !(stall_from_st6_to_st5 || stall_append_to_al);

    stall_from_st6_to_st5_local =
        stall_from_st6_to_st5 &&
        !(stall_from_st7_to_st6_ldst ||
          stall_from_st7_to_st6_csr  ||
          stall_from_st7_to_st6_div);

    stall_from_st7_to_st6_ldst_local = stall_from_st7_to_st6_ldst && !stall_from_st8_to_st7_ldst;

    stall_from_st7_to_st6_csr_local = stall_from_st7_to_st6_csr && !stall_from_st8_to_st7_csr;

    stall_from_st7_to_st6_div_local = stall_from_st7_to_st6_div && !stall_from_st8_to_st7_div;

    stall_from_st8_to_st7_ldst_local = stall_from_st8_to_st7_ldst;
    stall_from_st8_to_st7_div_local = stall_from_st8_to_st7_div;
    stall_from_st8_to_st7_csr_local = stall_from_st8_to_st7_csr;

    stall_append_to_al_local = stall_append_to_al;

    stall_out_from_dcache_local = stall_out_from_dcache;
    stall_out_from_icache_local = stall_out_from_icache;
  end

  logic [XLEN-1:0] stall_out_from_pcbypass_local_counter;
  logic [XLEN-1:0] stall_out_from_icache_local_counter;
  logic [XLEN-1:0] stall_from_st2_to_st1_local_counter;
  logic [XLEN-1:0] stall_from_st3_to_st2_local_counter;
  logic [XLEN-1:0] stall_from_st4_to_st3_local_counter;
  logic [XLEN-1:0] stall_from_st5_to_st4_local_counter;
  logic [XLEN-1:0] stall_from_st6_to_st5_local_counter;
  logic [XLEN-1:0] stall_from_st7_to_st6_ldst_local_counter;
  logic [XLEN-1:0] stall_from_st7_to_st6_csr_local_counter;
  logic [XLEN-1:0] stall_from_st7_to_st6_div_local_counter;
  logic [XLEN-1:0] stall_from_st8_to_st7_ldst_local_counter;
  logic [XLEN-1:0] stall_from_st8_to_st7_div_local_counter;
  logic [XLEN-1:0] stall_from_st8_to_st7_csr_local_counter;
  logic [XLEN-1:0] stall_append_to_al_local_counter;
  logic [XLEN-1:0] stall_out_from_dcache_local_counter;
  logic [XLEN-1:0] flush_from_ifq_counter;
  logic [XLEN-1:0] flush_from_decoder_counter;
  logic [XLEN-1:0] flush_from_renamer_counter;
  logic [XLEN-1:0] minstret_prev;
  logic [XLEN-1:0] mcycle_at_last_ipc_report;
  logic [XLEN-1:0] minstret_at_last_ipc_report;
  logic [XLEN-1:0] retire_width_counter[NUM_OF_GRADUATE+1];

  task automatic display_ratio_real(input string name, input logic [XLEN-1:0] counter);
    real ratio;
    begin
      if (mcycle - mcycle_at_last_ipc_report != 0) begin
        ratio = $itor(counter) / $itor(mcycle - mcycle_at_last_ipc_report);
      end else begin
        ratio = 0.0;
      end
      $fdisplay(ipc_log, "  %-32s count=%0d ratio=%0f", name, counter, ratio);
    end
  endtask

  real ipc_real;

  always_comb begin
    if (mcycle - mcycle_at_last_ipc_report != 0) begin
      ipc_real = $itor(minstret - minstret_at_last_ipc_report) /
          $itor(mcycle - mcycle_at_last_ipc_report);
    end else begin
      ipc_real = 0.0;
    end
  end

  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      stall_out_from_pcbypass_local_counter    <= '0;
      stall_out_from_icache_local_counter      <= '0;
      stall_from_st2_to_st1_local_counter      <= '0;
      stall_from_st3_to_st2_local_counter      <= '0;
      stall_from_st4_to_st3_local_counter      <= '0;
      stall_from_st5_to_st4_local_counter      <= '0;
      stall_from_st6_to_st5_local_counter      <= '0;
      stall_from_st7_to_st6_ldst_local_counter <= '0;
      stall_from_st7_to_st6_csr_local_counter  <= '0;
      stall_from_st7_to_st6_div_local_counter  <= '0;
      stall_from_st8_to_st7_ldst_local_counter <= '0;
      stall_from_st8_to_st7_div_local_counter  <= '0;
      stall_from_st8_to_st7_csr_local_counter  <= '0;
      stall_append_to_al_local_counter         <= '0;
      stall_out_from_dcache_local_counter      <= '0;
      flush_from_ifq_counter                   <= '0;
      flush_from_decoder_counter               <= '0;
      flush_from_renamer_counter               <= '0;
      minstret_prev                            <= '0;
      mcycle_at_last_ipc_report                <= '0;
      minstret_at_last_ipc_report              <= '0;
      retire_width_counter                     <= '{default: '0};

    end else begin
      automatic logic [XLEN-1:0] retired_now = minstret - minstret_prev;
      automatic int unsigned retired_now_int = int'(retired_now);
      automatic int unsigned retire_width_idx = 0;

      minstret_prev <= minstret;
      if ((mcycle != 0) && ((mcycle % PRINT_IPC_INTERVAL) == 0)) begin
        $fdisplay(ipc_log, "============================================================");
        $fdisplay(ipc_log, "[INTERVAL_STALL_COUNTER] mcycle=%0d (+%0d) minstret=%0d (+%0d) ipc=%0f",
                  mcycle, mcycle - mcycle_at_last_ipc_report, minstret,
                  minstret - minstret_at_last_ipc_report, ipc_real);
        $fdisplay(ipc_log, "------------------------------------------------------------");

        display_ratio_real("st2_pcbypass_local", stall_out_from_pcbypass_local_counter);
        display_ratio_real("st2_icache_local", stall_out_from_icache_local_counter);
        display_ratio_real("st2_to_st1_local", stall_from_st2_to_st1_local_counter);
        display_ratio_real("st3_to_st2_local", stall_from_st3_to_st2_local_counter);
        display_ratio_real("st4_to_st3_local", stall_from_st4_to_st3_local_counter);
        display_ratio_real("st5_to_st4_local", stall_from_st5_to_st4_local_counter);
        display_ratio_real("st6_to_st5_local", stall_from_st6_to_st5_local_counter);
        display_ratio_real("st7_to_st6_ldst_local", stall_from_st7_to_st6_ldst_local_counter);
        display_ratio_real("st7_to_st6_csr_local", stall_from_st7_to_st6_csr_local_counter);
        display_ratio_real("st7_to_st6_div_local", stall_from_st7_to_st6_div_local_counter);
        display_ratio_real("st8_to_st7_ldst_local", stall_from_st8_to_st7_ldst_local_counter);
        display_ratio_real("st8_to_st7_div_local", stall_from_st8_to_st7_div_local_counter);
        display_ratio_real("st8_to_st7_csr_local", stall_from_st8_to_st7_csr_local_counter);
        display_ratio_real("append_to_al_local", stall_append_to_al_local_counter);
        display_ratio_real("dcache_local", stall_out_from_dcache_local_counter);
        display_ratio_real("icache_local_total", stall_out_from_icache_local_counter);
        display_ratio_real("flush_ifq", flush_from_ifq_counter);
        display_ratio_real("flush_decoder", flush_from_decoder_counter);
        display_ratio_real("flush_renamer", flush_from_renamer_counter);

        $fdisplay(ipc_log, "------------------------------------------------------------");
        for (int unsigned i = 0; i <= NUM_OF_GRADUATE; i++) begin
          display_ratio_real($sformatf("retire_width_%0d", i), retire_width_counter[i]);
        end

        // interval間の停止率を見たいので,internal単位でカウンタをリセットする.
        stall_out_from_pcbypass_local_counter    <= '0;
        stall_out_from_icache_local_counter      <= '0;
        stall_from_st2_to_st1_local_counter      <= '0;
        stall_from_st3_to_st2_local_counter      <= '0;
        stall_from_st4_to_st3_local_counter      <= '0;
        stall_from_st5_to_st4_local_counter      <= '0;
        stall_from_st6_to_st5_local_counter      <= '0;
        stall_from_st7_to_st6_ldst_local_counter <= '0;
        stall_from_st7_to_st6_csr_local_counter  <= '0;
        stall_from_st7_to_st6_div_local_counter  <= '0;
        stall_from_st8_to_st7_ldst_local_counter <= '0;
        stall_from_st8_to_st7_div_local_counter  <= '0;
        stall_from_st8_to_st7_csr_local_counter  <= '0;
        stall_append_to_al_local_counter         <= '0;
        stall_out_from_dcache_local_counter      <= '0;
        flush_from_ifq_counter                   <= '0;
        flush_from_decoder_counter               <= '0;
        flush_from_renamer_counter               <= '0;
        retire_width_counter                     <= '{default: '0};
        mcycle_at_last_ipc_report                <= mcycle;
        minstret_at_last_ipc_report              <= minstret;
        $fflush(ipc_log);
      end else begin
        retire_width_idx = (retired_now_int > NUM_OF_GRADUATE) ? NUM_OF_GRADUATE : retired_now_int;
        retire_width_counter[retire_width_idx] <= retire_width_counter[retire_width_idx] + 1;

        stall_out_from_pcbypass_local_counter <=
            stall_out_from_pcbypass_local_counter + XLEN'(stall_out_from_pcbypass_local);
        stall_out_from_icache_local_counter <=
            stall_out_from_icache_local_counter + XLEN'(stall_out_from_icache_local);
        stall_from_st2_to_st1_local_counter <=
            stall_from_st2_to_st1_local_counter + XLEN'(stall_from_st2_to_st1_local);
        stall_from_st3_to_st2_local_counter <=
            stall_from_st3_to_st2_local_counter + XLEN'(stall_from_st3_to_st2_local);
        stall_from_st4_to_st3_local_counter <=
            stall_from_st4_to_st3_local_counter + XLEN'(stall_from_st4_to_st3_local);
        stall_from_st5_to_st4_local_counter <=
            stall_from_st5_to_st4_local_counter + XLEN'(stall_from_st5_to_st4_local);
        stall_from_st6_to_st5_local_counter <=
            stall_from_st6_to_st5_local_counter + XLEN'(stall_from_st6_to_st5_local);
        stall_from_st7_to_st6_ldst_local_counter <=
            stall_from_st7_to_st6_ldst_local_counter + XLEN'(stall_from_st7_to_st6_ldst_local);
        stall_from_st7_to_st6_csr_local_counter <=
            stall_from_st7_to_st6_csr_local_counter + XLEN'(stall_from_st7_to_st6_csr_local);
        stall_from_st7_to_st6_div_local_counter <=
            stall_from_st7_to_st6_div_local_counter + XLEN'(stall_from_st7_to_st6_div_local);
        stall_from_st8_to_st7_ldst_local_counter <=
            stall_from_st8_to_st7_ldst_local_counter + XLEN'(stall_from_st8_to_st7_ldst_local);
        stall_from_st8_to_st7_div_local_counter <=
            stall_from_st8_to_st7_div_local_counter + XLEN'(stall_from_st8_to_st7_div_local);
        stall_from_st8_to_st7_csr_local_counter <=
            stall_from_st8_to_st7_csr_local_counter + XLEN'(stall_from_st8_to_st7_csr_local);
        stall_append_to_al_local_counter <=
            stall_append_to_al_local_counter + XLEN'(stall_append_to_al_local);
        stall_out_from_dcache_local_counter <=
            stall_out_from_dcache_local_counter + XLEN'(stall_out_from_dcache_local);
        flush_from_ifq_counter <= flush_from_ifq_counter + XLEN'(flush_from_ifq.valid);
        flush_from_decoder_counter <= flush_from_decoder_counter + XLEN'(flush_from_decoder.valid);
        flush_from_renamer_counter <= flush_from_renamer_counter + XLEN'(flush_from_renamer.valid);
      end
    end
  end

`endif
`endif  // VERILATOR_COMPILE
  // ----------------------------------------------------------------------
  // flush
  // ----------------------------------------------------------------------
  // flush命令の発生元(flush_from_ifq, flush_from_decoder, flush_from_renamer)は,
  // 使用箇所より前で宣言している(Design Compiler対応).

  // [2026-12-07] 分岐マスク方式.
  // 実行段で判明した分岐予測ミスによるフロントエンドの再開(バックエンドはbr_updateで部分的に消す).
  addr_with_valid_t br_redirect;
  // 分岐の解決/killの全モジュールへの通知.
  br_update_t br_update;
  // RASの復元.
  ras_restore_t ras_restore;
  ras_ckpt_t ras_state;
  logic [VADDR_WIDTH-1:0] ras_second;

  // [2026-12-07] 分岐予測器の投機的な履歴.
  // pred_ghist: 予測に使った履歴. ifq/decoder/renamerの*_ghist: それぞれが向きを変えるときの新しい履歴.
  ghist_t pred_ghist;
  ghist_t ifq_ghist_redirect;
  ghist_t decoder_ghist_redirect;
  ghist_t br_ghist_restore;
  // pcgenへのflushと同じ優先順位で選ぶ(全体flushは予測器の中でコミット済みの履歴に戻す).
  ghist_restore_t ghist_restore;
  always_comb begin
    ghist_restore = '{default: 0};
    if (flush_from_ifq.valid) ghist_restore = '{valid: 1, ghist: ifq_ghist_redirect};
    if (flush_from_decoder.valid) ghist_restore = '{valid: 1, ghist: decoder_ghist_redirect};
    if (br_redirect.valid) ghist_restore = '{valid: 1, ghist: br_ghist_restore};
  end

  // 各モジュールのflush_inに上のをつなげる.
  // => st1
  addr_with_valid_t flush_to_pcgen;
  always_comb begin
    // 古いpcに対するflushのほうが優先される.
    flush_to_pcgen = '{default: 0};
    if (flush_from_ifq.valid) begin
      flush_to_pcgen = flush_from_ifq;
    end
    if (flush_from_decoder.valid) begin
      flush_to_pcgen = flush_from_decoder;
    end
    // [2026-12-07] 実行段での分岐予測ミス. decoder/ifqより古い命令に対するものなので優先.
    if (br_redirect.valid) begin
      flush_to_pcgen = br_redirect;
    end
    if (flush_from_renamer.valid) begin
      flush_to_pcgen = flush_from_renamer;
    end
  end
  // => st2
  logic flush_to_st2;
  assign flush_to_st2 = flush_from_ifq.valid || flush_from_decoder.valid || flush_from_renamer.valid || br_redirect.valid;
  // => st3
  logic flush_to_st3;
  assign flush_to_st3 = flush_from_decoder.valid || flush_from_renamer.valid || br_redirect.valid;
  // => st4
  logic flush_to_st4;
  assign flush_to_st4 = flush_from_renamer.valid || br_redirect.valid;
  // => st6
  logic flush_to_st6;
  assign flush_to_st6 = flush_from_renamer.valid;
  // => st7
  logic flush_to_st7;
  assign flush_to_st7 = flush_from_renamer.valid;
  // => st8
  logic flush_to_st8;
  assign flush_to_st8 = flush_from_renamer.valid;
  // => st9
  logic flush_to_st9;
  assign flush_to_st9 = flush_from_renamer.valid;

  // renamer => tlb
  // sfence.vma用.
  logic flush_tlb;

  // cacheに入ってしまったread_reqはflushできないので,
  // flush後にflush前に出したread_reqを受け取ってしまわないように
  // flush時にrenamerでgenerationをカウントアップ.
  // flushごとに増える大域的な世代. flush前のreqに対するresを捨てるのに使う.
  req_gen_t generation;

  // fence_iのための信号.

  logic fence_i_exe;
  logic fence_i_done;
  logic fence_i_done_next;

  logic invalidate_icache;
  logic invalidate_icache_done_sig;
  //  logic invalidate_icache_done_next;

  logic invalidate_dcache;
  logic invalidate_dcache_done_sig;
  //  logic invalidate_dcache_done_next;

  logic invalidate_l2cache;
  logic invalidate_l2cache_done;
  logic invalidate_l2cache_done_next;



  // -----------------------------------------------------------------------
  // Stage1
  // -----------------------------------------------------------------------
  // [2026-12-07] マイクロBTB. st1のpcで引き,takenなら次のpcを飛び先にする.
  addr_with_valid_t ubtb_redirect;
  addr_with_valid_t ubtb_push;
  ubtb_pred_t ubtb_pred;
  ubtb_update_t ubtb_update;

  pcgen pcgen (
      .test_active(cache_test.active),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_out(pc_from_st1_to_st2),
      .flush_in(flush_to_pcgen),
      .stall_in(stall_from_st2_to_st1),
      .ubtb_redirect(ubtb_redirect)
  );

  MicroBTB ubtb (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_in_cur(pc_from_st1_to_st2),
      .stall_in(stall_from_st3_to_st2),
      .flush_in(flush_to_st2),
      .redirect(ubtb_redirect),
      .push_pc(ubtb_push),
      .pred_out(ubtb_pred),
      .update(ubtb_update)
  );



  // ------------------------------------------------------------------------
  // Stage2 
  // ------------------------------------------------------------------------

  // Icacheの入力を調整.
  logic data_print_en_ira_fake;
  logic [255:0] data_print_ira_fake;
  Icache_req_arbiter #(
      .cache_req_t(icache_req_t)
  ) irb (
      .test_active(cache_test.active),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_in_cur(pc_from_st1_to_st2),
      .req_to_icache(req_to_icache),
      .req_to_bootloader(req_to_bootloader),
      .generation(generation),
      .priv_rval(priv_rval),
      .satp(satp),
      .stall_in(stall_from_st3_to_st2),
      .data_print_en(data_print_en_ira_fake),
      .data_print(data_print_ira_fake)
  );


  // predictor,btb,pcbypassは常に同じpcに対して動作しているので,stall_outはpcbypassにまとめる.
  // 同様にして,pcgenから来たpcがvalidかもpcbypassが判断する.
  Predictor predictor (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_in_cur(pc_from_st1_to_st2),
      .pred_taken(pred_taken),
      .pred_ghist(pred_ghist),
      .ghist_restore(ghist_restore),
      .flush_full(flush_from_renamer.valid),
      .ubtb_push(ubtb_push),
      .feedback(is_taken_feedback_to_pred),
      .stall_in(stall_from_st3_to_st2),
      .flush_in(flush_to_st2)
  );

  BTB btb (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_in_cur(pc_from_st1_to_st2),
      .hit(btb_hit_valid),
      .addr_out(btb_hit_addr),
      .feedback(misprediction_feedback_to_btb),
      .stall_in(stall_from_st3_to_st2),
      .flush_in(flush_to_st2)
  );

  PCBypass pcbypass (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .pc_in_cur(pc_from_st1_to_st2),
      .pc_out(pc_from_st2_to_st3),
      .stall_in(stall_from_st3_to_st2),
      .stall_out(stall_out_from_pcbypass),
      .flush_in(flush_to_st2)
  );


  // -------------------------------------------------------------------------
  // Stage3 
  // ------------------------------------------------------------------------
  IFQ #(
      .cache_res_t(icache_res_t)
  ) ifqueue (
      .clock(cpu_clock),
      .reset(cpu_reset),

      // 予測子とかからの入力
      .pc_in(pc_from_st2_to_st3),
      .pred_taken(pred_taken),
      .btb_hit(btb_hit_valid),
      .btb_addr(btb_hit_addr),
      .pred_ghist(pred_ghist),
      .ubtb_pred(ubtb_pred),
      .ubtb_update(ubtb_update),

      // icacheからの入力.
      .icache_result(res_from_icache),

      .ifq_out(raw_op),
      .stall_in(stall_from_st4_to_st3),
      .stall_out(stall_from_st3_to_st2),
      .flush_in(flush_to_st3),
      .flush_out(flush_from_ifq),
      .ghist_redirect(ifq_ghist_redirect),
      .generation(generation)
  );

  // --------------------------------------------------------------------------
  // Stage4
  // --------------------------------------------------------------------------
  Decoder decoder (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .fetched_content_cur(raw_op),
      .decoded_op(decoded_op),
      .mispred_mod(flush_from_decoder),
      .ghist_redirect(decoder_ghist_redirect),
      .ras_top(ras_top),
      .ras_op(ras_spec_op),
      .ras_state(ras_state),
      .ras_second(ras_second),
      .stall_in(stall_from_st5_to_st4 || stall_append_to_al),
      .stall_out(stall_from_st4_to_st3),
      .flush_in(flush_to_st4)
  );

  // デコード段で更新するRAS. Renamerからのflush時はコミット済みの状態に戻す.
  RAS ras (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .spec_op(ras_spec_op),
      .top(ras_top),
      .commit_fb(feedback_to_ras),
      .flush_in(flush_from_renamer.valid),
      .state(ras_state),
      .second(ras_second),
      .restore(ras_restore)
  );

  // 同じPCを繰り返すループと、コミットが停止した状態を区別する。
  renamer_debug_t renamer_debug;
  assign debug_out.active_list_busy = renamer_debug.active_list_busy;
  assign debug_out.status[223:0] = renamer_debug.status;

  logic dbg_fence_block;
  logic [15:0] dbg_commit_cycles;
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) dbg_commit_cycles <= '0;
    else if (renamer_debug.status[216])  /* AL の先頭でコミット判定が成立 */
      dbg_commit_cycles <= dbg_commit_cycles + 1'b1;
  end
  logic [12:0] dbg_mmu;
  assign debug_out.status[287:256] = {
    dbg_mmu, res_to_lsu_from_dcache[0].valid, dbg_fence_block, stall_append_to_al, dbg_commit_cycles
  };

  // AL が空のままの停止を追う。最後の全体 flush 以降の ICache ポート0を観測。
  // flush の次サイクルから valid を数える。旧世代の遅延応答も含み得る。
  logic [31:0] dbg_redirect, dbg_first_req, dbg_last_req, dbg_last_res;
  logic [15:0] dbg_req_count, dbg_res_count;
  logic dbg_seen_req;
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset || flush_from_renamer.valid) begin
      dbg_redirect  <= cpu_reset ? '0 : 32'(flush_from_renamer.addr);
      dbg_seen_req  <= 0;
      dbg_first_req <= '0;
      dbg_last_req  <= '0;
      dbg_last_res  <= '0;
      dbg_req_count <= '0;
      dbg_res_count <= '0;
    end else begin
      if (req_to_icache[0].valid) begin
        if (!dbg_seen_req) dbg_first_req <= 32'(req_to_icache[0].vaddr_db_aligned);
        dbg_seen_req  <= 1;
        dbg_last_req  <= 32'(req_to_icache[0].vaddr_db_aligned);
        dbg_req_count <= dbg_req_count + 1'b1;
      end
      if (res_from_icache[0].valid) begin
        dbg_last_res  <= 32'(res_from_icache[0].paddr_db_aligned);
        dbg_res_count <= dbg_res_count + 1'b1;
      end
    end
  end
  assign debug_out.status[543:288] = {
    8'hF1,
    13'd0,
    mm_icache_port.ready,
    itlb_port.stall_req_to_itlb,
    stall_from_st6_to_st5,
    stall_from_st5_to_st4,
    stall_from_st4_to_st3,
    stall_from_st3_to_st2,
    stall_out_from_pcbypass,
    stall_out_from_icache,
    dbg_seen_req,
    priv_rval,
    dbg_res_count,
    dbg_req_count,
    dbg_last_res,
    dbg_last_req,
    dbg_first_req,
    dbg_redirect,
    csr_renamer_port.mepc_rdata.as_uint[31:0],
    csr_renamer_port.mtvec_rdata.as_uint[31:0]
  };

  logic stall_append_to_al_prev;
  logic stall_from_st5_to_st4_prev;
  decoded_op_t decoded_op_prev[NUM_OF_FETCH];
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      stall_append_to_al_prev <= 0;
      stall_from_st5_to_st4_prev <= 0;
      decoded_op_prev <= '{default: 0};
    end else begin

      stall_append_to_al_prev <= stall_append_to_al;
      stall_from_st5_to_st4_prev <= stall_from_st5_to_st4;
      decoded_op_prev <= decoded_op;

    end
  end

  // --------------------------------------------------------------------------
  // Stage5
  // --------------------------------------------------------------------------
  Renamer renamer (

      .clock      (cpu_clock),
      .reset      (cpu_reset),
      .op_in_cur  (decoded_op),
      .op_out     (renamed_op),
      .feedback_op(result_op2),

      // [2026-12-07] 分岐マスク方式.
      .br_result_in(result_op_ari),
      .br_update(br_update),
      .br_redirect(br_redirect),
      .ras_restore(ras_restore),
      .br_ghist_restore(br_ghist_restore),

      // 
      .dcache_noroom                (stall_out_from_dcache),
      // pred,btb
      .misprediction_feedback_to_btb(misprediction_feedback_to_btb),
      .is_taken_feedback_to_pred    (is_taken_feedback_to_pred),
      .feedback_to_ras              (feedback_to_ras),

      // 特権モードの読み書き
      .priv_rval(priv_rval),
      .priv_w   (priv_w),

      .al_rp_out(al_rp),

      .flush_tlb(flush_tlb),

      // LSUとの接続.
      .lsu_port(renamer_lsu_port),

      // csruとの接続
      .csru_port(csru_renamer_port),

      // CSRとの接続
      .csr_port(csr_renamer_port),

      .flush_from_renamer(flush_from_renamer),
      .stall_in(stall_from_st6_to_st5 || stall_append_to_al),
      .stall_out(stall_from_st5_to_st4),
      // [2026-12-15] fbへのstもコミット時に出るので,ExtLinkが一杯ならコミットを止める.
      .mmio_full(mmio_full_in || fb_full),

      .debug_out(renamer_debug),

      .generation(generation),
      .invalidate_l1cache(fence_i_exe),
      .invalidate_l1cache_done(fence_i_done)
  );

  // --------------------------------------------------------------------------
  // Stage6
  // --------------------------------------------------------------------------
  IntIssueQueue intissuequeue (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .op_in(renamed_op),
      .feedback(result_feedback_rd),
      .mul_early_wakeup,
      .ld_early_wakeup(ld_early_wakeup),
      .ld_speculative_feedback_valid(ld_speculative_feedback_valid),
      .ld_speculative_feedback_al_idx(ld_speculative_feedback_al_idx),
      .op_out_ari(issued_op_ari),
      .op_out_div(issued_op_div),
      .op_out_ld(issued_op_ld),
      .op_out_st_amo(issued_op_st_amo),
      .op_out_csr(issued_op_csr),
      .al_rp(al_rp),
      .flush_in(flush_to_st6),
      .br_update(br_update),
      .stall_out(stall_from_st6_to_st5),
      .stall_in_from_ldst(stall_from_st7_to_st6_ldst),
      .stall_in_from_csr(stall_from_st7_to_st6_csr),
      .stall_in_from_div(stall_from_st7_to_st6_div)

      // FORDEBUG
`ifdef DEBUG_EN,
      .generation(generation)
`endif
  );

  // --------------------------------------------------------------------------
  // Stage7
  // --------------------------------------------------------------------------
  INTPRF intprf (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .op_in_ari(issued_op_ari),
      .op_in_div_cur(issued_op_div),
      .op_in_ld_cur(issued_op_ld),
      .op_in_st_amo_cur(issued_op_st_amo),
      .op_in_csr_cur(issued_op_csr),
      .op_out_ari(op_rs_ready_ari),
      .op_out_div(op_rs_ready_div),
      .op_out_ld(op_rs_ready_ld),
      .op_out_st_amo(op_rs_ready_st_amo),
      .op_out_csr(op_rs_ready_csr),
      .op_feedback(result_op2),
      .bypass_ari_now(result_op_ari),
      .bypass_ari_prev(result_op2[0:NUM_OF_ARI_EXE-1]),
      .stall_in_from_ldst(stall_from_st8_to_st7_ldst),
      .stall_in_from_csr(stall_from_st8_to_st7_csr),
      .stall_in_from_div(stall_from_st8_to_st7_div),
      .stall_out_ldst(stall_from_st7_to_st6_ldst),
      .stall_out_csr(stall_from_st7_to_st6_csr),
      .stall_out_div(stall_from_st7_to_st6_div),
      .flush_in(flush_to_st7),
      .br_update(br_update)
  );

  // --------------------------------------------------------------------------
  // Stage8
  // --------------------------------------------------------------------------
  ArithmeticUnit au (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .op_in_ari(op_rs_ready_ari),
      .op_out_ari(result_op_ari),
      .op_in_div(op_rs_ready_div),
      .op_out_div(result_op_div),
      .mul_early_wakeup,
      .flush_in(flush_to_st8),
      .br_update(br_update),
      .stall_out_div(stall_from_st8_to_st7_div)
  );

  LSU lsu (
      .test_active(cache_test.active),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .op_ld_in(op_rs_ready_ld),
      .op_st_amo_in(op_rs_ready_st_amo),
      .op_ld_out(result_op_ld),
      .op_st_out(result_op_st),
      .ld_early_wakeup(ld_early_wakeup),

      // .op_mmio_out(result_op_mmio),

      // alとの接続.
      .renamer_port(renamer_lsu_port),

      // Int Issue Queueとの接続
      .ld_speculative_feedback_valid (ld_speculative_feedback_valid),
      .ld_speculative_feedback_al_idx(ld_speculative_feedback_al_idx),

      // DTLB
      .tlb_port(dtlb_port),

      // DCache
      .req_to_dcache  (req_to_dcache_from_lsu),
      .res_from_dcache(res_to_lsu_from_dcache),
      .dcache_noroom  (stall_out_from_dcache),

      // clint
      .req_to_clint  (req_to_clint),
      .res_from_clint(res_from_clint),

      // PLIC と外部 MMIO
      .device_req_out(device_req),
      .device_res_in (device_res),

      // フレームバッファ
      .req_to_fb  (req_to_fb),
      .res_from_fb(res_from_fb),
      .fb_full    (fb_full),

      // CSR
      .satp(satp),

      // priv
      .priv_rval(priv_rval),

      //.stall_out(stall_from_st8_to_st7_ldst),
      .flush_in (flush_to_st8),
      .br_update(br_update),

      .generation(generation),

      .dbg_fence_block,
      .dbg_lsu(debug_out.status[255:224]),
      .stall_append_to_al(stall_append_to_al)

  );

  CSRUnit csru (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .op_in(op_rs_ready_csr),
      .op_out(result_op_csr),
      .renamer_port(csru_renamer_port),
      .flush_in(flush_to_st8),
      .csr_port(csr_csru_port),
      .stall_out(stall_from_st8_to_st7_csr),
      .out_ready(misc_ready_csr)
  );



  // result_op_ari, result_op_ld, result_op_csr
  // => result_op
  always_comb begin
    result_op = '{default: 0};
    misc_ready_csr = 1;
    for (int unsigned i = 0; i < NUM_OF_ARI_EXE; i++) begin
      result_op[i] = result_op_ari[i];
    end
    for (int unsigned i = 0; i < NUM_OF_DIV_EXE; i++) begin
      result_op[FB_DIV_BASE+i] = result_op_div[i];
    end
    for (int unsigned i = 0; i < NUM_OF_LD_EXE; i++) begin
      result_op[FB_LD_BASE+i] = result_op_ld[i];
    end
    for (int unsigned i = 0; i < NUM_OF_ST_EXE; i++) begin
      result_op[FB_ST_BASE+i] = result_op_st[i];
    end
    if (SHARE_MISC_RESULT_PORT) begin
      // [2026-12-12] DIV, CSR で1本を共有する. DIVが最優先(DIVは待たない).
      misc_ready_csr = !result_op_div[0].valid;
      if (!result_op_div[0].valid && result_op_csr[0].valid) begin
        result_op[FB_DIV_BASE] = result_op_csr[0];
      end
    end else begin
      for (int unsigned i = 0; i < NUM_OF_CSR_EXE; i++) begin
        result_op[FB_CSR_BASE+i] = result_op_csr[i];
      end
    end
  end

  // -------------------------------------------------------------------------
  // Stage9
  // ------------------------------------------------------------------------
  // Decoder -> decoded_op -> Renamer -> (Renamer_LSU_if.new_instr) -> LSU -> Top.result_op(_ld) -> Top.result_op -> (Renamer) -> flush → IFQ/Decoder …
  // のループを断ち切るために,result_op2 <= result_op をalways_ffで更新する.
  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      result_op2 <= '{default: '0};
    end else if (flush_to_st9) begin
      result_op2 <= '{default: '0};
    end else begin
      // [2026-12-07] このサイクルにkillされる命令の結果は取り込まない.
      for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
        result_op2[i] <= result_op[i];
        result_op2[i].br_mask <= br_clear(result_op[i].br_mask, br_update);
        if (br_killed(result_op[i].br_mask, br_update)) begin
          result_op2[i].valid <= 0;
        end
      end
    end
  end

  // result_op => feedback_rd
  // [2026-12-07] result_op2ではなくresult_opでIIQのbusyを解除する(1サイクル早める).
  // 後続はこの次のサイクルに発行され,PRFを読むのはさらに次のサイクルなので,
  // result_op2によるPRF書き込み(同サイクル書き込みはRAM側でバイパスされる)に間に合う.
  // ALU命令はIIQで発行時に早期wakeupしているので,ここでの解除は冗長だが害は無い.
  always_comb begin
    for (int unsigned i = 0; i < NUM_OF_RESULT_FEEDBACKS; i++) begin
      if (result_op[i].valid && result_op[i].rd_exist) begin
        result_feedback_rd[i] = '{valid: 1, rd: result_op[i].rd};
      end else begin
        result_feedback_rd[i] = '{default: 0};
      end
    end
  end

  // --------------------------------------------------------------------------
  // MMU
  // --------------------------------------------------------------------------
  MMU mmu (
      .dbg_mmu(dbg_mmu),
      .dbg_commit(renamer_debug.status[216]),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .itlb_port(itlb_port),
      .dtlb_port(dtlb_port),
      .req_to_dcache(req_to_dcache_from_mmu),
      .res_from_dcache_tmp(res_to_mmu_from_dcache),
      .dcache_noroom(stall_out_from_dcache),
      .generation(generation),
      .flush_tlb(flush_tlb)
  );

  // --------------------------------------------------------------------------
  // Cache
  // --------------------------------------------------------------------------
  logic data_print_en_cache_subsystem_fake;
  logic [255:0] data_print_cache_subsystem_fake;
  CacheSubsystem #(
      .icache_req_t(icache_req_t),
      .icache_res_t(icache_res_t)
  ) cachesubsystem (
      .cache_test,
      .test_rdata,
      .clock(cpu_clock),
      .reset(cpu_reset),

      .req_to_icache  (req_to_icache),
      .res_from_icache(res_from_icache),
      .req_to_dcache  (req_to_dcache),
      .res_from_dcache(res_from_dcache),

      .itlb_port(itlb_port),

      .mm_icache_port(mm_icache_port),
      .mm_dcache_port(mm_dcache_port),

      .stall_req_to_icache(stall_out_from_icache),
      .dbg_icache(debug_out.status[639:544]),
      .stall_req_to_dcache(stall_out_from_dcache),

      .invalidate_icache(invalidate_icache),
      .invalidate_icache_done(invalidate_icache_done_sig),
      .invalidate_dcache(invalidate_dcache),
      .invalidate_dcache_done(invalidate_dcache_done_sig),
      .invalidate_l2cache(invalidate_l2cache),
      .invalidate_l2cache_done(invalidate_l2cache_done_next),

      .data_print_en(data_print_en_cache_subsystem_fake),
      .data_print(data_print_cache_subsystem_fake)
  );


  // --------------------------------------------------------------------------
  // CSRレジスタ
  // --------------------------------------------------------------------------
  CSRRF csrrf (
      .test_active(cache_test.active),
      .clock(cpu_clock),
      .reset(cpu_reset),
      .renamer_port(csr_renamer_port),
      .csru_port(csr_csru_port),
      .satp_out(satp),
      .plic_port(csr_plic_port),
      .clint_port(csr_clint_port),
      .mcycle(mcycle),
      .minstret(minstret)
  );

  // -------------------------------------------------------------------------
  // PLIC, CLINT
  // --------------------------------------------------------------------------
  PLIC plic (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .req_in(plic_req),
      .res_out(plic_res),
      .external_irq_in(external_irq_in),
      .csr_port(csr_plic_port)
  );

  CLINT clint (
      .clock(cpu_clock),
      .reset(cpu_reset),
      // [2026-12-12] mmio(msip/mtimecmp/mtime)をLSUから読み書きできるようにした.
      .req_in(req_to_clint),
      .res_out(res_from_clint),
      .csr_port(csr_clint_port)
  );


  // --------------------------------------------------------------------------
  // priv
  // --------------------------------------------------------------------------
  Priv priv (
      .clock(cpu_clock),
      .reset(cpu_reset),
      .priv_rval(priv_rval),
      .priv_w(priv_w)
  );


  // --------------------------------------------
  // FENCE_I用
  // ----------------------------------------------
  // circular回避のための_next

  logic fencei_ic_done_seen, fencei_ic_done_seen_next;
  logic fencei_dc_done_seen, fencei_dc_done_seen_next;

  always_comb begin
    invalidate_dcache = fence_i_exe;
    invalidate_icache = fence_i_exe;
  end

  // invalidateが終了したかを見る.
  always_comb begin
    fencei_ic_done_seen_next = fencei_ic_done_seen;
    fencei_dc_done_seen_next = fencei_dc_done_seen;
    fence_i_done_next = 0;

    if (invalidate_icache_done_sig) begin
      fencei_ic_done_seen_next = 1;
    end

    if (invalidate_dcache_done_sig) begin
      fencei_dc_done_seen_next = 1;
    end

    if (fencei_ic_done_seen_next && fencei_dc_done_seen_next) begin
      // 両方ともinvalidateが終了したとき,そのサイクルだけfence_i_doneの信号を送る.
      fencei_ic_done_seen_next = 0;
      fencei_dc_done_seen_next = 0;
      fence_i_done_next = 1;
    end
  end

  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      fencei_dc_done_seen <= 0;
      fencei_ic_done_seen <= 0;
      fence_i_done <= 0;
    end else begin
      fencei_dc_done_seen <= fencei_dc_done_seen_next;
      fencei_ic_done_seen <= fencei_ic_done_seen_next;
      fence_i_done <= fence_i_done_next;
    end
  end


  // --------------------------------------------------------------------------
  // [2026-12-22] 性能カウンタ (シミュレーション専用. -DPERF_MON で有効).
  // どこで IPC を失っているかを段ごとに数え,シミュレーション終了時 (final) に表示する.
  // 数える範囲はリセット解除後ずっと.
  // --------------------------------------------------------------------------
`ifdef VERILATOR_COMPILE
`ifdef PERF_MON
  localparam int unsigned PM_NF = NUM_OF_FETCH;
  longint unsigned pm_cycles, pm_retired;
  // フロントエンド: デコーダに渡した命令数の分布 (デコーダが止まっていないサイクルのみ).
  longint unsigned pm_fe_hist[PM_NF+1];
  longint unsigned pm_fe_backpressure;  // デコーダが後段に止められている
  longint unsigned pm_fe_empty_icache;  // 0命令かつ I$ が要求を受けられない (ミス待ち)
  longint unsigned pm_fe_empty_redirect;  // 0命令かつ直近 PM_REDIRECT_WIN サイクル以内に向きを変えた
  longint unsigned pm_fe_empty_other;
  // リネーム: 1サイクルにリネームした命令数の分布と,止まった理由 (重複あり).
  longint unsigned pm_rn_hist[PM_NF+1];
  longint unsigned pm_rn_stall, pm_rn_stall_al, pm_rn_stall_brtag, pm_rn_stall_iiq, pm_rn_stall_lsq;
  // 発行.
  longint unsigned pm_iss_ari, pm_iss_ld, pm_iss_st, pm_iss_div, pm_iss_csr;
  longint unsigned pm_iss_hist[NUM_OF_ARI_ISSUE+NUM_OF_LD_ISSUE+NUM_OF_ST_AMO_ISSUE+1];
  // コミット.
  longint unsigned pm_cm_hist[NUM_OF_GRADUATE+1];
  longint unsigned pm_cm0_al_empty;  // AL が空 (フロントエンドが命令を届けられていない)
  longint unsigned pm_cm0_head[6];  // 0命令コミットのとき,先頭の種類 (opcode_type_e の順) で未完了
  longint unsigned pm_cm0_head_done[6];  // 先頭は完了しているがコミットできない (種類別)
  longint unsigned
      pm_raw_flush,
      pm_mispred_flush;  // コミット時の全体 flush (メモリ順序違反 / 未回復の予測ミス)
  longint unsigned pm_lsq_ld, pm_lsq_st, pm_lsq_fence;  // LSQ満杯の内訳
  longint unsigned pm_al_occ_sum;
  // 分岐と全体 flush.
  longint unsigned
      pm_br_commit, pm_br_taken, pm_br_mispred, pm_redir_dec, pm_redir_ifq, pm_flush_full;
  // メモリ (メインメモリへの要求の拍数. I$ は 16B, D$ は 8B 単位).
  longint unsigned pm_ic_rd, pm_dc_rd, pm_dc_wr, pm_ic_stall, pm_dc_noroom;

  // ロードの発行から結果 (result_op_ld) までのサイクル数. 再発行されたロードは最後の発行から数える.
  localparam int unsigned PM_LAT_BINS = 34;  // 0..32, 33 = 33以上
  longint unsigned pm_ld_lat[PM_LAT_BINS];
  longint unsigned pm_ld_lat_sum, pm_ld_done, pm_ld_replay;
  longint unsigned pm_ld_issue_cycle[ACTIVELIST_SIZE];

  localparam int unsigned PM_REDIRECT_WIN = 8;
  int unsigned pm_since_redirect;
  logic [XLEN-1:0] pm_prev_minstret;
  always_ff @(posedge cpu_clock) pm_prev_minstret <= cpu_reset ? '0 : minstret.as_uint;

  always_ff @(posedge cpu_clock) begin
    if (cpu_reset) begin
      pm_cycles <= 0;
      pm_retired <= 0;
      pm_fe_hist <= '{default: 0};
      pm_rn_hist <= '{default: 0};
      pm_iss_hist <= '{default: 0};
      pm_cm_hist <= '{default: 0};
      pm_cm0_head <= '{default: 0};
      pm_fe_backpressure <= 0;
      pm_fe_empty_icache <= 0;
      pm_fe_empty_redirect <= 0;
      pm_fe_empty_other <= 0;
      pm_rn_stall <= 0;
      pm_rn_stall_al <= 0;
      pm_rn_stall_brtag <= 0;
      pm_rn_stall_iiq <= 0;
      pm_rn_stall_lsq <= 0;
      pm_iss_ari <= 0;
      pm_iss_ld <= 0;
      pm_iss_st <= 0;
      pm_iss_div <= 0;
      pm_iss_csr <= 0;
      pm_cm0_al_empty <= 0;
      pm_cm0_head_done <= '{default: 0};
      pm_al_occ_sum <= 0;
      pm_raw_flush <= 0;
      pm_mispred_flush <= 0;
      pm_lsq_ld <= 0;
      pm_lsq_st <= 0;
      pm_lsq_fence <= 0;
      pm_br_commit <= 0;
      pm_br_taken <= 0;
      pm_br_mispred <= 0;
      pm_redir_dec <= 0;
      pm_redir_ifq <= 0;
      pm_flush_full <= 0;
      pm_ic_rd <= 0;
      pm_dc_rd <= 0;
      pm_dc_wr <= 0;
      pm_ic_stall <= 0;
      pm_dc_noroom <= 0;
      pm_since_redirect <= PM_REDIRECT_WIN;
      pm_ld_lat <= '{default: 0};
      pm_ld_lat_sum <= 0;
      pm_ld_done <= 0;
      pm_ld_replay <= 0;
    end else begin : pm_count
      automatic int unsigned n_fe = 0, n_rn = 0, n_iss = 0, n_cm = 0, n_brc = 0, n_brt = 0;
      automatic int unsigned free_tags = 0;
      automatic
      logic
      redirect = flush_from_ifq.valid || flush_from_decoder.valid ||
          br_redirect.valid || flush_from_renamer.valid;
      for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++)
      if (issued_op_ld[i].valid) pm_ld_issue_cycle[issued_op_ld[i].al_idx] <= pm_cycles;
      for (int unsigned i = 0; i < NUM_OF_LD_EXE; i++)
      if (result_op_ld[i].valid) begin
        automatic longint unsigned lat = pm_cycles - pm_ld_issue_cycle[result_op_ld[i].al_idx];
        automatic int unsigned bin = lat >= PM_LAT_BINS - 1 ? PM_LAT_BINS - 1 : int'(lat);
        pm_ld_lat[bin] <= pm_ld_lat[bin] + 1;
        pm_ld_lat_sum <= pm_ld_lat_sum + lat;
        pm_ld_done <= pm_ld_done + 1;
      end
      pm_ld_replay <= pm_ld_replay + longint'(ld_speculative_feedback_valid);
      for (int unsigned i = 0; i < PM_NF; i++) begin
        n_fe += 32'(raw_op[i].valid);
        n_rn += 32'(renamed_op[i].valid);
      end
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        n_brc += 32'(is_taken_feedback_to_pred[i].valid);
        n_brt += 32'(is_taken_feedback_to_pred[i].valid && is_taken_feedback_to_pred[i].taken);
      end
      for (int unsigned u = 0; u < NUM_OF_BR_TAGS; u++) free_tags += 32'(!renamer.br_active[u]);
      // コミット数は Renamer の commit_type から同じサイクルで数える (minstret は1サイクル遅れる).
      // commit_type_e: 4 = RAW_HAZARD_IN_MEM_ADDR, 6 = COMMIT_MISPREDICTION, 14 = COMMIT_TYPE_NONE.
      for (int unsigned i = 0; i < NUM_OF_GRADUATE; i++) begin
        if (int'(renamer.commit_type[i]) != 14) n_cm++;
        if (int'(renamer.commit_type[i]) == 4) pm_raw_flush <= pm_raw_flush + 1;
        if (int'(renamer.commit_type[i]) == 6) pm_mispred_flush <= pm_mispred_flush + 1;
      end

      pm_cycles <= pm_cycles + 1;
      pm_retired <= pm_retired + longint'(32'(minstret.as_uint - pm_prev_minstret));
      pm_since_redirect <= redirect ? 0 :
          (pm_since_redirect < PM_REDIRECT_WIN ? pm_since_redirect + 1 : pm_since_redirect);

      // フロントエンド
      if (stall_from_st4_to_st3) pm_fe_backpressure <= pm_fe_backpressure + 1;
      else begin
        pm_fe_hist[n_fe] <= pm_fe_hist[n_fe] + 1;
        if (n_fe == 0) begin
          if (stall_out_from_icache) pm_fe_empty_icache <= pm_fe_empty_icache + 1;
          else if (redirect || pm_since_redirect < PM_REDIRECT_WIN)
            pm_fe_empty_redirect <= pm_fe_empty_redirect + 1;
          else pm_fe_empty_other <= pm_fe_empty_other + 1;
        end
      end

      // リネーム
      pm_rn_hist[n_rn] <= pm_rn_hist[n_rn] + 1;
      if (stall_from_st5_to_st4 || stall_append_to_al) begin
        pm_rn_stall <= pm_rn_stall + 1;
        if (ACTIVELIST_SIZE - 32'(renamer.noei_al) < 2 * NUM_OF_FETCH)
          pm_rn_stall_al <= pm_rn_stall_al + 1;
        if (free_tags < 2 * NUM_OF_FETCH) pm_rn_stall_brtag <= pm_rn_stall_brtag + 1;
        if (stall_from_st6_to_st5) pm_rn_stall_iiq <= pm_rn_stall_iiq + 1;
        if (stall_append_to_al) begin
          automatic logic ld_full = 0, st_full = 0;
          pm_rn_stall_lsq <= pm_rn_stall_lsq + 1;
          for (int unsigned b = 0; b < NUM_OF_FETCH; b++) begin
            ld_full |= lsu.ld_free_counter[b] == 0;
            st_full |= lsu.st_free_counter[b] == 0;
          end
          if (ld_full) pm_lsq_ld <= pm_lsq_ld + 1;
          if (st_full) pm_lsq_st <= pm_lsq_st + 1;
          if (FENCEQ_SIZE - 32'(lsu.noei_fenceq) <= NUM_OF_FETCH) pm_lsq_fence <= pm_lsq_fence + 1;
        end
      end

      // 発行
      begin
        automatic int unsigned a = 0, l = 0, s = 0;
        for (int unsigned i = 0; i < NUM_OF_ARI_ISSUE; i++) a += 32'(issued_op_ari[i].valid);
        for (int unsigned i = 0; i < NUM_OF_LD_ISSUE; i++) l += 32'(issued_op_ld[i].valid);
        for (int unsigned i = 0; i < NUM_OF_ST_AMO_ISSUE; i++) s += 32'(issued_op_st_amo[i].valid);
        n_iss = a + l + s;
        pm_iss_ari <= pm_iss_ari + longint'(a);
        pm_iss_ld <= pm_iss_ld + longint'(l);
        pm_iss_st <= pm_iss_st + longint'(s);
        pm_iss_div <= pm_iss_div + longint'(issued_op_div[0].valid);
        pm_iss_csr <= pm_iss_csr + longint'(issued_op_csr[0].valid);
        pm_iss_hist[n_iss] <= pm_iss_hist[n_iss] + 1;
      end

      // コミット
      pm_cm_hist[n_cm > NUM_OF_GRADUATE ? NUM_OF_GRADUATE : n_cm] <=
          pm_cm_hist[n_cm > NUM_OF_GRADUATE ? NUM_OF_GRADUATE : n_cm] + 1;
      pm_al_occ_sum <= pm_al_occ_sum + longint'(renamer.noei_al);
      if (n_cm == 0) begin
        if (renamer.noei_al == 0) pm_cm0_al_empty <= pm_cm0_al_empty + 1;
        else begin
          automatic
          int unsigned
          t = int'(COMMON_FUNCS::get_opcode_type(
              renamer.al_meta_heads[0].opcode
          ));
          if (renamer.dbg_head_done) pm_cm0_head_done[t] <= pm_cm0_head_done[t] + 1;
          else pm_cm0_head[t] <= pm_cm0_head[t] + 1;
        end
      end

      // 分岐
      pm_br_commit <= pm_br_commit + longint'(n_brc);
      pm_br_taken <= pm_br_taken + longint'(n_brt);
      pm_br_mispred <= pm_br_mispred + longint'(br_redirect.valid);
      pm_redir_dec <= pm_redir_dec + longint'(flush_from_decoder.valid);
      pm_redir_ifq <= pm_redir_ifq + longint'(flush_from_ifq.valid);
      pm_flush_full <= pm_flush_full + longint'(flush_from_renamer.valid);

      // メモリ
      pm_ic_rd <= pm_ic_rd + longint'(mm_icache_port.req[0].valid && !mm_icache_port.req[0].is_write);
      pm_dc_rd <= pm_dc_rd + longint'(mm_dcache_port.req[0].valid && !mm_dcache_port.req[0].is_write);
      pm_dc_wr <= pm_dc_wr + longint'(mm_dcache_port.req[0].valid && mm_dcache_port.req[0].is_write);
      pm_ic_stall <= pm_ic_stall + longint'(stall_out_from_icache);
      pm_dc_noroom <= pm_dc_noroom + longint'(stall_out_from_dcache);
    end
  end
  function automatic string pm_pct(longint unsigned n, longint unsigned d);
    return $sformatf("%12d (%5.1f%%)", n, d == 0 ? 0.0 : 100.0 * $itor(n) / $itor(d));
  endfunction

  final begin
    automatic longint unsigned c = pm_cycles;
    $display("==================== PERF_MON ====================");
    $display("cycles=%0d retired=%0d IPC=%.3f  AL平均占有=%.1f/%0d", c, pm_retired,
             c == 0 ? 0.0 : $itor(pm_retired) / $itor(c), c == 0 ? 0.0 : $itor(pm_al_occ_sum)
             / $itor(c), ACTIVELIST_SIZE);
    $display("-- frontend (デコーダへの供給. 分母は全サイクル)");
    $display("  backpressure(後段が詰まり)  %s", pm_pct(pm_fe_backpressure, c));
    for (int unsigned i = 0; i <= PM_NF; i++)
    $display("  supply=%0d                    %s", i, pm_pct(pm_fe_hist[i], c));
    $display("    supply=0 の内訳: I$待ち %s / redirect直後 %s / その他 %s", pm_pct(
             pm_fe_empty_icache, c), pm_pct(pm_fe_empty_redirect, c), pm_pct(pm_fe_empty_other, c));
    $display("-- rename");
    for (int unsigned i = 0; i <= PM_NF; i++)
    $display("  renamed=%0d                   %s", i, pm_pct(pm_rn_hist[i], c));
    $display("  stall                        %s", pm_pct(pm_rn_stall, c));
    $display("    AL満杯 %s / 分岐タグ %s / IIQ満杯 %s / LSQ満杯 %s", pm_pct(
             pm_rn_stall_al, c), pm_pct(pm_rn_stall_brtag, c), pm_pct(pm_rn_stall_iiq, c), pm_pct(
             pm_rn_stall_lsq, c));
    $display("    LSQ満杯の内訳: LDQ %s / STQ %s / FENCEQ %s", pm_pct(pm_lsq_ld, c), pm_pct(
             pm_lsq_st, c), pm_pct(pm_lsq_fence, c));
    $display("-- issue (ari/ld/st の合計の分布)");
    for (int unsigned i = 0; i < $size(pm_iss_hist); i++)
    $display("  issued=%0d                    %s", i, pm_pct(pm_iss_hist[i], c));
    $display("  ari=%0d (%.2f/cyc, %0d本) ld=%0d (%.2f/cyc) st=%0d (%.2f/cyc) div=%0d csr=%0d",
             pm_iss_ari, $itor(pm_iss_ari) / $itor(c), NUM_OF_ARI_ISSUE, pm_iss_ld, $itor(pm_iss_ld)
             / $itor(c), pm_iss_st, $itor(pm_iss_st) / $itor(c), pm_iss_div, pm_iss_csr);
    $display(
        "-- load latency (発行→結果, 完了 %0d 件, 平均 %.2f cycle, 投機発行のやり直し %0d 件)",
        pm_ld_done, pm_ld_done == 0 ? 0.0 : $itor(pm_ld_lat_sum) / $itor(pm_ld_done), pm_ld_replay);
    for (int unsigned i = 0; i < PM_LAT_BINS; i++)
    if (pm_ld_lat[i] != 0)
      $display(
          "  lat=%0d%s %s", i, i == PM_LAT_BINS - 1 ? "+" : "", pm_pct(pm_ld_lat[i], pm_ld_done)
      );
    $display("-- commit");
    for (int unsigned i = 0; i <= NUM_OF_GRADUATE; i++)
    $display("  committed=%0d                 %s", i, pm_pct(pm_cm_hist[i], c));
    $display("    committed=0 の内訳: AL空 %s", pm_pct(pm_cm0_al_empty, c));
    $display("      先頭完了済: ALU %s / DIV,MUL %s / LD %s / ST,AMO %s / CSR %s", pm_pct(
             pm_cm0_head_done[ARITH_OPCODE], c), pm_pct(pm_cm0_head_done[DIV_OPCODE], c), pm_pct(
             pm_cm0_head_done[LD_OPCODE], c), pm_pct(pm_cm0_head_done[STAMO_OPCODE], c), pm_pct(
             pm_cm0_head_done[CSR_OPCODE], c));
    $display("      先頭未完了: ALU %s / DIV,MUL %s / LD %s / ST,AMO %s / CSR %s", pm_pct(
             pm_cm0_head[ARITH_OPCODE], c), pm_pct(pm_cm0_head[DIV_OPCODE], c), pm_pct(
             pm_cm0_head[LD_OPCODE], c), pm_pct(pm_cm0_head[STAMO_OPCODE], c), pm_pct(
             pm_cm0_head[CSR_OPCODE], c));
    $display("-- branch");
    $display(
        "  条件分岐コミット=%0d (taken=%0d)  実行段ミス予測=%0d (%.2f%% / %.2f MPKI)",
        pm_br_commit, pm_br_taken, pm_br_mispred, pm_br_commit == 0 ? 0.0 : 100.0 * $itor
        (pm_br_mispred) / $itor(pm_br_commit), pm_retired == 0 ? 0.0 : 1000.0 * $itor
        (pm_br_mispred) / $itor(pm_retired));
    $display(
        "  decoder修正=%0d ifq修正=%0d 全体flush=%0d (メモリ順序違反=%0d, 未回復の予測ミス=%0d)",
        pm_redir_dec, pm_redir_ifq, pm_flush_full, pm_raw_flush, pm_mispred_flush);
    $display("-- memory (メインメモリへの要求拍数)");
    $display("  I$ read=%0d (~%0d lines)  D$ read=%0d (~%0d lines)  D$ write=%0d", pm_ic_rd,
             pm_ic_rd * 16 / longint'(ICACHE_CL_SIZE), pm_dc_rd,
             pm_dc_rd * 8 / longint'(DCACHE_CL_SIZE), pm_dc_wr);
    $display("  I$ stall %s / D$ noroom %s", pm_pct(pm_ic_stall, c), pm_pct(pm_dc_noroom, c));
    $display("==================================================");
  end
`endif
`endif

endmodule
