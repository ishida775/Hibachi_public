`timescale 1ns / 1ps
// [2026-12-15] ExtLink.sv の単体テスト.
// I$/D$のリクエストをランダムに出し,FPGA側のモデル(LinkTargetModel)と通信させて結果を照合する.
//   - D$の読み出し: それまでにD$が書いた値(書いていなければ初期値)が返ること.
//   - I$の読み出し: D$が書かない領域を読み,初期値が返ること.
//   - id, id_sub, paddrがリクエストと一致し,ポートごとに出した順に返ること.
//   - (D$/I$の読み出しはExtLinkが32B単位にまとめる. 同じラインの後続はラインバッファから返る.)
//   - MMIO(D$を通さないアクセス): マスク付き書き込みと読み出し(byteオフセット付き)が正しいこと.
//   - 最後にモデル側のメモリがD$とMMIOの書き込みと一致すること.

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module ExtLink_tb
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
#(
    parameter int unsigned W = 16,
    parameter int unsigned LINK_DIV = 4,
    parameter int unsigned NUM_REQS = 4000,
    parameter int unsigned SEED = 1
);

  logic clock = 0;
  logic reset = 1;
  always #1 clock = ~clock;

  mm_req128_t ireq;
  mm_res128_t ires;
  logic iready;
  mm_req64_t dreq;
  mm_res64_t dres;
  logic dready;
  ext_mmio_req_t mreq;
  device_res_t mres;
  logic mfull;

  logic link_clk;
  logic [W-1:0] req_data;
  logic req_valid;
  logic req_first, rsp_first;
  logic req_ready;
  logic [W-1:0] rsp_data;
  logic rsp_valid;

  ExtLink #(
      .LINK_WIDTH(W),
      .CLK_DIV(LINK_DIV)
  ) dut (
      .clock(clock),
      .reset(reset),
      .req_from_icache(ireq),
      .res_to_icache(ires),
      .ready_to_icache(iready),
      .req_from_dcache(dreq),
      .res_to_dcache(dres),
      .ready_to_dcache(dready),
      .req_from_mmio(mreq),
      .res_to_mmio(mres),
      .mmio_full(mfull),
      .link_clk_out(link_clk),
      .link_req_data_out(req_data),
      .link_req_valid_out(req_valid),
      .link_req_first_out(req_first), .link_sample_out(), .link_rsp_first_in(rsp_first),
      .link_req_ready_in(req_ready),
      .link_rsp_data_in(rsp_data),
      .link_rsp_valid_in(rsp_valid)
  );

  LinkTargetModel #(
      .W(W)
  ) fpga (
      .link_clk(link_clk),
      .reset(reset),
      .req_data(req_data),
      .req_valid(req_valid),
      .req_first(req_first), .rsp_first(rsp_first),
      .req_ready(req_ready),
      .rsp_data(rsp_data),
      .rsp_valid(rsp_valid)
  );

  // ---------------------------------------------------------------------------------------------
  // 期待値
  // ---------------------------------------------------------------------------------------------
  localparam bit [31:0] D_BASE = 32'h8000_0000;  // D$が読み書きする領域 (64語)
  localparam bit [31:0] I_BASE = 32'h8010_0000;  // I$が読む領域 (読み出し専用)
  localparam bit [31:0] M_BASE = 32'h8020_0000;  // MMIOが読み書きする領域 (32語)

  function automatic bit [63:0] init_value(input bit [31:0] a);
    return {a ^ 32'hdead_beef, a};
  endfunction

  bit [63:0] shadow[bit [31:0]];

  function automatic bit [63:0] shadow_read(input bit [31:0] a);
    if (shadow.exists(a)) return shadow[a];
    return init_value(a);
  endfunction

  typedef struct {
    bit [15:0]  id;
    bit         id_sub;
    bit [31:0]  paddr;
    bit [127:0] data;
  } exp_t;

  exp_t iexp[$];
  exp_t dexp[$];
  exp_t mexp[$];
  // ExtLinkに渡した順 ({cmd, 8B単位のアドレス}). 同じサイクルではD$が先.
  bit [30:0] sent_log[$];

  int issued;
  // 先頭の転送中に同じ8Bの下位・上位をFIFOに積み、結合後の値を読み戻す。
  localparam bit [31:0] PAIR_ADDR = M_BASE + 32'h108;
  localparam bit [63:0] PAIR_VALUE = 64'h76543210_fedcba98;
  int pair_step;
  bit pair_seen;
  always @(posedge clock) begin
    if (reset) pair_seen <= 0;
    else if (dut.mfifo_pair) pair_seen <= 1;
  end
  int i_done;
  int d_done;
  int m_done;
  int errors;
  bit [15:0] next_id;
  int wb_left = 0;
  bit [31:0] wb_addr;

  // ---------------------------------------------------------------------------------------------
  // リクエストの発行 (readyは「次のサイクルに受け入れ可能」)
  // ---------------------------------------------------------------------------------------------
  always @(posedge clock) begin
    if (reset) begin
      ireq <= '0;
      dreq <= '0;
      mreq <= '0;
      issued = 0;
      pair_step = 0;
      next_id = 0;
    end else if (pair_step < 4) begin
      case (pair_step)
        0: begin
          mreq <= '{valid: 1, id: '0, paddr: PAIR_ADDR-8, is_write: 1,
                    data: ~PAIR_VALUE, wstrb: 8'hff};
          shadow[PAIR_ADDR-8] = ~PAIR_VALUE;
        end
        1: mreq <= '{valid: 1, id: '0, paddr: PAIR_ADDR, is_write: 1,
                      data: {32'h0, PAIR_VALUE[31:0]}, wstrb: 8'h0f};
        2: begin
          mreq <= '{valid: 1, id: '0, paddr: PAIR_ADDR+4, is_write: 1,
                    data: {PAIR_VALUE[63:32], 32'h0}, wstrb: 8'hf0};
          shadow[PAIR_ADDR] = PAIR_VALUE;
        end
        3: begin
          exp_t e;
          e = '{id: next_id, id_sub: 0, paddr: PAIR_ADDR, data: {64'h0, PAIR_VALUE}};
          mexp.push_back(e);
          mreq <= '{valid: 1, id: next_id, paddr: PAIR_ADDR, is_write: 0, data: '0, wstrb: '0};
          next_id++;
        end
      endcase
      pair_step++;
    end else begin
      bit [30:0] ilog;
      bit i_sent;
      bit [30:0] mlog;
      bit m_sent;
      i_sent = 0;
      m_sent = 0;
      ireq <= '0;
      dreq <= '0;
      mreq <= '0;

      if (iready && issued < NUM_REQS && $urandom_range(1, 0) == 0) begin
        exp_t e;
        bit [31:0] a;
        // 8B境界でも16B境界でもよい(連続16Bを読む).
        a = I_BASE + 32'($urandom_range(127, 0)) * 8;
        e.id = next_id;
        e.id_sub = next_id[0];
        e.paddr = a;
        e.data = {init_value(a + 8), init_value(a)};
        iexp.push_back(e);
        ilog = {2'b01, a[31:3]};
        i_sent = 1;
        ireq <= '{
            valid: 1,
            id: next_id,
            id_sub: next_id[0],
            paddr_mig_aligned: PADDR_WIDTH'(a),
            is_write: 0,
            data: '0
        };
        next_id++;
        issued++;
      end

      if (dready && issued < NUM_REQS && (wb_left != 0 || $urandom_range(2, 0) == 0)) begin
        bit [31:0] a;
        a = D_BASE + 32'($urandom_range(63, 0)) * 8;
        // 書き戻しのまね: ラインの先頭から8Bx4を続けて書く (ExtLinkが32B書き込みにまとめる)
        if (wb_left != 0) begin
          a = wb_addr;
          wb_addr = wb_addr + 8;
          wb_left--;
        end else if ($urandom_range(3, 0) == 0) begin
          a = {a[31:5], 5'b0};
          wb_addr = a + 8;
          wb_left = 3;
        end
        if (wb_left != 0 || a[4:3] != 0 && a == wb_addr - 8 || $urandom_range(1, 0) == 0) begin
          bit [63:0] v;
          v = {$urandom(), $urandom()};
          shadow[a] = v;
          sent_log.push_back({2'b10, a[31:3]});
          dreq <= '{
              valid: 1,
              id: next_id,
              id_sub: 0,
              paddr_mig_aligned: PADDR_WIDTH'(a),
              is_write: 1,
              data: v
          };
        end else begin
          exp_t e;
          e.id = next_id;
          e.id_sub = 1;
          e.paddr = a;
          e.data = {64'h0, shadow_read(a)};
          dexp.push_back(e);
          sent_log.push_back({2'b00, a[31:3]});
          dreq <= '{
              valid: 1,
              id: next_id,
              id_sub: 1,
              paddr_mig_aligned: PADDR_WIDTH'(a),
              is_write: 0,
              data: '0
          };
        end
        next_id++;
        issued++;
      end
      if (!mfull && issued < NUM_REQS && $urandom_range(3, 0) == 0) begin
        bit [31:0] a;
        a = M_BASE + 32'($urandom_range(255, 0));  // byte単位
        m_sent = 1;
        if ($urandom_range(1, 0) == 0) begin
          bit [63:0] v;
          bit [7:0] strb;
          bit [63:0] old;
          v = {$urandom(), $urandom()};
          strb = 8'($urandom());
          old = shadow_read({a[31:3], 3'b000});
          for (int b = 0; b < 8; b++) if (strb[b]) old[b*8+:8] = v[b*8+:8];
          shadow[{a[31:3], 3'b000}] = old;
          mlog = {2'b11, a[31:3]};
          mreq <= '{valid: 1, id: '0, paddr: PADDR_WIDTH'(a), is_write: 1, data: v, wstrb: strb};
        end else begin
          exp_t e;
          e.id = next_id;
          e.id_sub = 0;
          e.paddr = a;
          e.data = {64'h0, shadow_read({a[31:3], 3'b000}) >> (a[2:0] * 8)};
          mexp.push_back(e);
          mlog = {2'b00, a[31:3]};
          mreq <= '{valid: 1, id: next_id, paddr: PADDR_WIDTH'(a), is_write: 0, data: '0, wstrb: '0};
        end
        next_id++;
        issued++;
      end
      if (m_sent) sent_log.push_back(mlog);
      if (i_sent) sent_log.push_back(ilog);
    end
  end

  // ---------------------------------------------------------------------------------------------
  // 応答の照合
  // ---------------------------------------------------------------------------------------------
  always @(posedge clock) begin
    if (reset) begin
      i_done = 0;
      d_done = 0;
      m_done = 0;
      errors = 0;
    end else begin
      if (mres.valid) begin
        if (mexp.size() == 0) begin
          $display("[ERROR] unexpected MMIO response");
          errors++;
        end else begin
          exp_t e;
          e = mexp.pop_front();
          if (16'(mres.id) != e.id || mres.data != e.data[63:0]) begin
            $display("[ERROR] MMIO id=%0d data=%h, expected id=%0d paddr=%h data=%h", mres.id,
                     mres.data, e.id, e.paddr, e.data[63:0]);
            errors++;
          end
          m_done++;
        end
      end
      if (int'(dut.mfifo_cnt) > int'(dut.MMIO_FIFO_DEPTH)) begin
        $display("[ERROR] MMIO fifo overflow");
        errors++;
      end
      if (ires.valid) begin
        if (iexp.size() == 0) begin
          $display("[ERROR] unexpected I$ response");
          errors++;
        end else begin
          exp_t e;
          e = iexp.pop_front();
          if (ires.id != e.id || ires.id_sub != e.id_sub || 32'(ires.paddr_mig_aligned) != e.paddr
              || ires.data != e.data) begin
            $display("[ERROR] I$ id=%0d/%0d paddr=%h data=%h, expected id=%0d paddr=%h data=%h",
                     ires.id, ires.id_sub, ires.paddr_mig_aligned, ires.data, e.id, e.paddr,
                     e.data);
            errors++;
          end
          i_done++;
        end
      end
      if (dres.valid) begin
        if (dexp.size() == 0) begin
          $display("[ERROR] unexpected D$ response");
          errors++;
        end else begin
          exp_t e;
          e = dexp.pop_front();
          if (dres.id != e.id || dres.id_sub != e.id_sub || 32'(dres.paddr_mig_aligned) != e.paddr
              || dres.data != e.data[63:0]) begin
            $display("[ERROR] D$ id=%0d paddr=%h data=%h, expected id=%0d paddr=%h data=%h",
                     dres.id, dres.paddr_mig_aligned, dres.data, e.id, e.paddr, e.data[63:0]);
            errors++;
          end
          d_done++;
        end
      end
    end
  end

  // ASICの出力はlink_clkの立ち下がりでのみ変わること(link_clk=1の間は変化しない)の確認.
  logic [W-1:0] req_data_prev;
  logic req_valid_prev;
  logic link_clk_prev;
  int edge_errors = 0;
  always @(posedge clock) begin
    if (!reset && link_clk_prev && link_clk &&
        (req_data != req_data_prev || req_valid != req_valid_prev)) begin
      $display("[ERROR] ASIC output changed while link_clk is high");
      edge_errors++;
    end
    req_data_prev  <= req_data;
    req_valid_prev <= req_valid;
    link_clk_prev  <= link_clk;
  end

  // ---------------------------------------------------------------------------------------------
  // 終了判定
  // ---------------------------------------------------------------------------------------------
  int cycles;
  initial begin
    void'($urandom(SEED));
    repeat (10) @(posedge clock);
    reset = 0;
    cycles = 0;
    while (!(issued == NUM_REQS && iexp.size() == 0 && dexp.size() == 0 && mexp.size() == 0) &&
           cycles < 5_000_000) begin
      @(posedge clock);
      cycles++;
    end
    // 最後の書き込みがモデルに届くのを待つ.
    repeat (400 * LINK_DIV) @(posedge clock);

    if (iexp.size() != 0 || dexp.size() != 0 || mexp.size() != 0) begin
      $display("[ERROR] timeout: pending I$=%0d D$=%0d MMIO=%0d", iexp.size(), dexp.size(),
               mexp.size());
      errors++;
    end
    foreach (shadow[a]) begin
      if (fpga.read_word(a[31:3]) != shadow[a]) begin
        $display("[ERROR] memory mismatch at %h: %h expected %h", a, fpga.read_word(a[31:3]),
                 shadow[a]);
        errors++;
      end
    end

    $display(
        "W=%0d LINK_DIV=%0d: I$ reads=%0d, D$ reads=%0d, MMIO reads=%0d, writes=%0d, cycles=%0d, errors=%0d",
        W, LINK_DIV, i_done, d_done, m_done, fpga.num_writes, cycles, errors);
    // [2026-12-15] D$/I$の読み出しは32B単位にまとめられるので,リンク上の順番は照合しない.
    // (順番の誤りは,D$の読み出し結果(書き込みとの前後)の照合で検出される)
    $display("line reads on the link: %0d, line writes: %0d", fpga.num_line_reads,
             fpga.num_line_writes);
    if (fpga.num_line_writes == 0) begin
      $display("[ERROR] no 32B write was generated");
      errors++;
    end
    if (!pair_seen) begin
      $display("[ERROR] no adjacent framebuffer writes were combined");
      errors++;
    end
    errors += edge_errors;
    if (errors == 0) $display("PASS");
    else $display("FAIL");
    $finish;
  end

endmodule
