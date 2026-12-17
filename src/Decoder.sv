`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"

module Decoder
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
#(
) (
    input logic clock,
    input logic reset,

    // Fetcher から送られてきた内容.
    input ifq_decoder_t fetched_content_cur[NUM_OF_FETCH],

    // 出力.
    output decoded_op_t decoded_op[NUM_OF_FETCH],

    // 分岐予測で飛んでいたアドレスが間違えていた場合など,
    // Decoderより前のステージの内容をflushしてpcを新しい値に設定する.
    output addr_with_valid_t mispred_mod,
    // [2026-12-07] mispred_modで向きを変えるときの分岐予測器の新しい履歴.
    output ghist_t ghist_redirect,

    // RAS(Return Address Stack)
    input  ras_top_t     ras_top,
    output ras_spec_op_t ras_op,
    // [2026-12-07] 分岐マスク方式でのRASチェックポイント作成用.
    input  ras_ckpt_t    ras_state,
    input  logic [VADDR_WIDTH-1:0] ras_second,

    input  logic stall_in,
    output logic stall_out,
    input  logic flush_in
);


  // ---------------------------------------
  // stall用.
  // ---------------------------------------
  ifq_decoder_t fetched_content[NUM_OF_FETCH];

  ifq_decoder_t fetched_content_pending[NUM_OF_FETCH];
  logic is_pending;
  ifq_decoder_t fetched_content_pending_next[NUM_OF_FETCH];
  logic is_pending_next;

  always_comb begin
    is_pending_next = is_pending;
    fetched_content_pending_next = fetched_content_pending;

    if (flush_in) begin
      fetched_content = '{default: 0};
      is_pending_next = 0;
    end else if (stall_in && !is_pending) begin
      // 新たにstallした場合.
      fetched_content_pending_next = fetched_content_cur;
      is_pending_next = 1;
      fetched_content = '{default: 0};
    end else if (stall_in) begin
      // 継続でstallした場合.
      fetched_content = '{default: 0};
    end else if (is_pending) begin
      // stall終了時.
      fetched_content = fetched_content_pending;
      is_pending_next = 0;
    end else begin
      // 通常時.
      fetched_content = fetched_content_cur;
    end
  end

  always_comb begin
    stall_out = stall_in;
  end

  // ------------------------
  // 出力
  // ------------------------
  decoded_op_t decoded_op_next[NUM_OF_FETCH];


  // instrを各要素に分解するための変数.
  logic [6:0] opcode[NUM_OF_FETCH];
  logic [2:0] funct3[NUM_OF_FETCH];
  logic [6:0] funct7[NUM_OF_FETCH];
  logic [4:0] rs1[NUM_OF_FETCH];
  logic [4:0] rs2[NUM_OF_FETCH];
  logic [4:0] rd[NUM_OF_FETCH];
  logic [XLEN-1:0] imm_i[NUM_OF_FETCH];  // I-type命令用即値
  logic [XLEN-1:0] imm_iu[NUM_OF_FETCH];
  logic [XLEN-1:0] imm_s[NUM_OF_FETCH];  // S-type命令用即値
  logic [XLEN-1:0] imm_b[NUM_OF_FETCH];  // B-type命令用即値
  logic [XLEN-1:0] imm_u[NUM_OF_FETCH];  // U-type命令用即値
  logic [XLEN-1:0] imm_j[NUM_OF_FETCH];  // J-type命令用即値
  logic [VADDR_WIDTH-1:0] vaddr[NUM_OF_FETCH];
  logic [PADDR_WIDTH-1:0] paddr[NUM_OF_FETCH];
  logic pred_taken[NUM_OF_FETCH];
  logic btb_hit[NUM_OF_FETCH];
  logic [VADDR_WIDTH-1:0] btb_addr[NUM_OF_FETCH];

  // 1なら,このフェッチグループで飛び先不明のJALRを既にデコードしたことを表す.
  // それより後ろのスロットは誤ったパスの可能性があるので,RASを操作しない.
  logic ras_blocked;
  // [2026-12-07] RAS操作を行ったスロット(無ければNUM_OF_FETCH).
  int ras_op_slot;



  // ---------------------------------------
  // [2026-12-09] F/D拡張の命令のデコード
  // ---------------------------------------
  // F/D拡張の命令のデコード結果.
  typedef struct packed {
    logic valid;  // F/D拡張の命令として正しいエンコードか.
    opcode_t opcode;  // 内部の命令(FLW/FLD/FSW/FSDはLWU/LD/SW/SD).
    logic rs1_exist;  // rs1を使うか.
    logic rs2_exist;  // rs2を使うか.
    logic rs3_exist;  // rs3を使うか(FMA系).
    logic rd_exist;  // rdを書くか.
    logic rs1_fp;  // rs1がFPレジスタか.
    logic rs2_fp;  // rs2がFPレジスタか.
    logic rd_fp;  // rdがFPレジスタか.
    logic uses_rm;  // funct3が丸めモードか(予約値5,6は不正命令).
  } fp_dec_t;

  // F/D拡張の命令(LOAD-FP, STORE-FP, FMA系, OP-FP)をデコードする.
  function automatic fp_dec_t decode_fp(input logic [31:0] x);
    // 結果.
    fp_dec_t d;
    // 命令の各フィールド.
    logic [6:0] op;
    logic [4:0] f5;
    logic [1:0] fmt;
    logic [4:0] r2;
    logic [2:0] f3;
    // 単精度/倍精度の命令ブロックの先頭(opcode_tの値)と,ブロック内のオフセット.
    logic [7:0] base;
    logic [7:0] off;
    op = x[6:0];
    f5 = x[31:27];
    fmt = x[26:25];
    r2 = x[24:20];
    f3 = x[14:12];
    d = '0;
    d.opcode = ILLEGAL_INSTR;
    base = (fmt == 2'b00) ? 8'(FADD_S) : 8'(FADD_D);
    off = '0;
    case (op)
      7'b0000111: begin  // LOAD-FP
        d.valid = f3 inside {3'b010, 3'b011};
        d.opcode = (f3 == 3'b010) ? LWU : LD;
        d.rs1_exist = 1;
        d.rd_exist = 1;
        d.rd_fp = 1;
      end
      7'b0100111: begin  // STORE-FP
        d.valid = f3 inside {3'b010, 3'b011};
        d.opcode = (f3 == 3'b010) ? SW : SD;
        d.rs1_exist = 1;
        d.rs2_exist = 1;
        d.rs2_fp = 1;
      end
      7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111: begin  // FMADD, FMSUB, FNMSUB, FNMADD
        d.valid = fmt inside {2'b00, 2'b01};
        off = 8'd24 + 8'(op[3:2]);
        d.rs1_exist = 1;
        d.rs2_exist = 1;
        d.rs3_exist = 1;
        d.rd_exist = 1;
        d.rs1_fp = 1;
        d.rs2_fp = 1;
        d.rd_fp = 1;
        d.uses_rm = 1;
      end
      7'b1010011: begin  // OP-FP
        d.valid = fmt inside {2'b00, 2'b01};
        d.rs1_exist = 1;
        d.rd_exist = 1;
        d.rs1_fp = 1;
        d.rd_fp = 1;
        case (f5)
          5'b00000, 5'b00001, 5'b00010, 5'b00011: begin  // FADD, FSUB, FMUL, FDIV
            off = 8'(f5[1:0]);
            d.rs2_exist = 1;
            d.rs2_fp = 1;
            d.uses_rm = 1;
          end
          5'b01011: begin  // FSQRT
            off = 8'd4;
            d.valid = d.valid && r2 == 0;
            d.uses_rm = 1;
          end
          5'b00100: begin  // FSGNJ, FSGNJN, FSGNJX
            off = 8'd5 + 8'(f3);
            d.valid = d.valid && f3 inside {3'b000, 3'b001, 3'b010};
            d.rs2_exist = 1;
            d.rs2_fp = 1;
          end
          5'b00101: begin  // FMIN, FMAX
            off = 8'd8 + 8'(f3);
            d.valid = d.valid && f3 inside {3'b000, 3'b001};
            d.rs2_exist = 1;
            d.rs2_fp = 1;
          end
          5'b01000: begin  // FCVT.S.D, FCVT.D.S
            d.valid = (fmt == 2'b00 && r2 == 5'd1) || (fmt == 2'b01 && r2 == 5'd0);
            d.uses_rm = 1;
          end
          5'b10100: begin  // FLE, FLT, FEQ (rdは整数)
            off = (f3 == 3'b000) ? 8'd17 : (f3 == 3'b001) ? 8'd16 : 8'd15;
            d.valid = d.valid && f3 inside {3'b000, 3'b001, 3'b010};
            d.rs2_exist = 1;
            d.rs2_fp = 1;
            d.rd_fp = 0;
          end
          5'b11000: begin  // FCVT.W/WU/L/LU.fmt (rdは整数)
            off = 8'd10 + 8'(r2[1:0]);
            d.valid = d.valid && r2 inside {[5'd0 : 5'd3]};
            d.rd_fp = 0;
            d.uses_rm = 1;
          end
          5'b11010: begin  // FCVT.fmt.W/WU/L/LU (rs1は整数)
            off = 8'd19 + 8'(r2[1:0]);
            d.valid = d.valid && r2 inside {[5'd0 : 5'd3]};
            d.rs1_fp = 0;
            d.uses_rm = 1;
          end
          5'b11100: begin  // FMV.X.W/D (funct3=0), FCLASS (funct3=1). rdは整数.
            off = (f3 == 3'b000) ? 8'd14 : 8'd18;
            d.valid = d.valid && r2 == 0 && f3 inside {3'b000, 3'b001};
            d.rd_fp = 0;
          end
          5'b11110: begin  // FMV.W.X/D.X (rs1は整数)
            off = 8'd23;
            d.valid = d.valid && r2 == 0 && f3 == 3'b000;
            d.rs1_fp = 0;
          end
          default: d.valid = 0;
        endcase
        if (f5 == 5'b01000) begin
          d.opcode = (fmt == 2'b00) ? FCVT_S_D : FCVT_D_S;
        end else begin
          d.opcode = opcode_t'(base + off);
        end
      end
      default: d.valid = 0;
    endcase
    if (op inside {7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111}) begin
      d.opcode = opcode_t'(base + off);
    end
    // 丸めモードの予約値(5,6)は不正命令. DYN(7)のときのfrmの確認はコミット時に行う.
    if (d.uses_rm && f3 inside {3'b101, 3'b110}) begin
      d.valid = 0;
    end
    return d;
  endfunction

  // instrを各要素に分解する.
  always_comb begin
    for (int i = 0; i < NUM_OF_FETCH; i++) begin
      automatic logic [31:0] fdata = fetched_content[i].data;
      vaddr[i] = fetched_content[i].vaddr;
      paddr[i] = fetched_content[i].paddr;
      opcode[i] = fdata[6:0];
      funct3[i] = fdata[14:12];
      funct7[i] = fdata[31:25];
      rs1[i] = fdata[19:15];
      rs2[i] = fdata[24:20];
      rd[i] = fdata[11:7];
      imm_i[i] = XLEN'($signed(fdata[31:20]));
      imm_iu[i] = XLEN'($unsigned(fdata[31:20]));
      imm_s[i] = XLEN'($signed({fdata[31:25], fdata[11:7]}));
      imm_b[i] = XLEN'($signed({fdata[31], fdata[7], fdata[30:25], fdata[11:8], 1'b0}));
      imm_u[i] = XLEN'($signed({fdata[31:12], 12'b0}));
      imm_j[i] = XLEN'($signed({fdata[31], fdata[19:12], fdata[20], fdata[30:21], 1'b0}));
      pred_taken[i] = fetched_content[i].pred_taken;
      btb_hit[i] = fetched_content[i].btb_hit;
      btb_addr[i] = fetched_content[i].btb_addr;
    end
  end


  always_comb begin
    // 初期化.どの位置でもrs1,rs2,rdの位置は共通.
    for (int i = 0; i < NUM_OF_FETCH; i++) begin
      // if (fetched_content[i].data == 0 && fetched_content[i].is_page_fault) begin
      //   $display("[LOG][Decoder.sv] data == 0 and pf");
      // end
      decoded_op_next[i] = '{
          valid       : 0,
          vaddr: vaddr[i],
          paddr: paddr[i],
          opcode      : NOP,
          rs1: LOGREG_IDX_WIDTH'(rs1[i]),
          rs2: LOGREG_IDX_WIDTH'(rs2[i]),
          rd: LOGREG_IDX_WIDTH'(rd[i]),
          pred_taken: pred_taken[i],
          btb_hit: btb_hit[i],
          btb_addr: btb_addr[i],
          raw_op: fetched_content[i].data,
          ghist: fetched_content[i].ghist,
          is_page_fault: fetched_content[i].is_page_fault,
          is_access_fault: fetched_content[i].is_access_fault,
          default: 0
      };
    end
    mispred_mod = '{valid: 0, addr: 0};
    ghist_redirect = '0;
    ras_op = '{default: 0};
    ras_blocked = 0;
    ras_op_slot = NUM_OF_FETCH;

    // フェッチした内容に基づいてデコードしていく.
    for (int i = 0; i < NUM_OF_FETCH; i++) begin
      if (fetched_content[i].valid) begin
        decoded_op_next[i].valid = 1;
        casez ({
          opcode[i], funct3[i], funct7[i]
        })
          // 即値ロード命令.
          17'b0110111_???_???????: begin
            decoded_op_next[i].opcode = LUI;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_u[i];
          end
          17'b0010111_???_???????: begin
            decoded_op_next[i].opcode = AUIPC;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_u[i];
          end

          // ジャンプ系命令.
          17'b1101111_???_???????: begin
            decoded_op_next[i].opcode = JAL;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_j[i];
          end
          17'b1100111_000_???????: begin
            decoded_op_next[i].opcode = JALR;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end

          // 分岐命令.
          17'b1100011_000_???????: begin
            decoded_op_next[i].opcode = BEQ;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end
          17'b1100011_001_???????: begin
            decoded_op_next[i].opcode = BNE;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end
          17'b1100011_100_???????: begin
            decoded_op_next[i].opcode = BLT;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end
          17'b1100011_101_???????: begin
            decoded_op_next[i].opcode = BGE;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end
          17'b1100011_110_???????: begin
            decoded_op_next[i].opcode = BLTU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end
          17'b1100011_111_???????: begin
            decoded_op_next[i].opcode = BGEU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_b[i];
          end

          // ロード系命令.
          17'b0000011_000_???????: begin
            decoded_op_next[i].opcode = LB;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_001_???????: begin
            decoded_op_next[i].opcode = LH;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_010_???????: begin
            decoded_op_next[i].opcode = LW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_011_???????: begin
            decoded_op_next[i].opcode = LD;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_100_???????: begin
            decoded_op_next[i].opcode = LBU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_101_???????: begin
            decoded_op_next[i].opcode = LHU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0000011_110_???????: begin
            decoded_op_next[i].opcode = LWU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end

          // ストア系命令
          17'b0100011_000_???????: begin
            decoded_op_next[i].opcode = SB;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_s[i];
          end
          17'b0100011_001_???????: begin
            decoded_op_next[i].opcode = SH;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_s[i];
          end
          17'b0100011_010_???????: begin
            decoded_op_next[i].opcode = SW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_s[i];
          end
          17'b0100011_011_???????: begin
            decoded_op_next[i].opcode = SD;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_s[i];
          end

          // 算術命令
          17'b0010011_000_???????: begin
            decoded_op_next[i].opcode = ADDI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0010011_010_???????: begin
            decoded_op_next[i].opcode = SLTI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0010011_011_???????: begin
            decoded_op_next[i].opcode = SLTIU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0010011_100_???????: begin
            decoded_op_next[i].opcode = XORI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0010011_110_???????: begin
            decoded_op_next[i].opcode = ORI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0010011_111_???????: begin
            decoded_op_next[i].opcode = ANDI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          // SLLI、SRLI,SRAIは一応I-typeだがshamtの値が64bitでのみ下位6bitとなり,
          // 通常のimm_iをshmatとして指定をするとSRAIで不都合が起こるのでSRAIに合わせる形でビットマスクをする.
          17'b0010011_001_000000?: begin
            decoded_op_next[i].opcode = SLLI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b111111;
          end
          17'b0010011_101_000000?: begin
            decoded_op_next[i].opcode = SRLI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b111111;
          end
          17'b0010011_101_010000?: begin
            decoded_op_next[i].opcode = SRAI;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b111111;
          end

          // 算術命令(非即値)
          17'b0110011_000_0000000: begin
            decoded_op_next[i].opcode = ADD;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_000_0100000: begin
            decoded_op_next[i].opcode = SUB;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_001_0000000: begin
            decoded_op_next[i].opcode = SLL;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_010_0000000: begin
            decoded_op_next[i].opcode = SLT;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_011_0000000: begin
            decoded_op_next[i].opcode = SLTU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_100_0000000: begin
            decoded_op_next[i].opcode = XOR;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_101_0000000: begin
            decoded_op_next[i].opcode = SRL;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_101_0100000: begin
            decoded_op_next[i].opcode = SRA;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_110_0000000: begin
            decoded_op_next[i].opcode = OR;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_111_0000000: begin
            decoded_op_next[i].opcode = AND;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          // https://stackoverflow.com/questions/56717361/what-is-meant-by-fence-tso-in-the-risc-v-isa?utm_source=chatgpt.com
          // によるとfence.tsoはfence rw rwを少し条件をゆるくしたものなのでfence.tsoのかわりにfence rw rwをやれば十分
          // あとpause1はhintなのでnopでいい。
          // pauseのようなhint命令はfence w,∅　と同じ意味であり,これはsuccが存在しないので,何も意味していない。
          // 実際の操作の時にpred,succが空なら何もしないようにしておけばpauseの実装はOK.
          // 以上から,FENCE, FENCE.TSO, PAUSEの実装はFENCE実装だけしてれば良い。
          17'b0001111_000_???????: begin
            decoded_op_next[i].opcode = FENCE;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = imm_i[i];
          end

          // ECALL,EBREAK,MRET,SRET,WFI,FENCE_VMA
          17'b1110011_000_???????: begin
            casez (imm_i[i][11:0])
              12'b000000000000: begin
                decoded_op_next[i].opcode = ECALL;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = 'b0;
              end
              12'b000000000001: begin
                decoded_op_next[i].opcode = EBREAK;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = 'b0;
              end
              12'b0001000_00010: begin
                decoded_op_next[i].opcode = SRET;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = imm_i[i];
              end
              12'b0011000_00010: begin
                decoded_op_next[i].opcode = MRET;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = imm_i[i];
              end
              12'b0001000_00101: begin
                // WFIをNOPとして実装する.
                decoded_op_next[i].opcode = WFI;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = imm_i[i];
              end
              12'b0001001?????: begin
                decoded_op_next[i].opcode = SFENCE_VMA;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = imm_i[i];
              end
              default: begin
                decoded_op_next[i].opcode = ILLEGAL_INSTR;
                decoded_op_next[i].rs1_exist = 0;
                decoded_op_next[i].rs2_exist = 0;
                decoded_op_next[i].rd_exist = 0;
                decoded_op_next[i].imm = 0;
              end
            endcase
          end


          17'b0011011_000_???????: begin
            decoded_op_next[i].opcode = ADDIW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b0011011_001_0000000: begin
            decoded_op_next[i].opcode = SLLIW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b11111;
          end
          17'b0011011_101_0000000: begin
            decoded_op_next[i].opcode = SRLIW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b11111;
          end
          17'b0011011_101_0100000: begin
            decoded_op_next[i].opcode = SRAIW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i] & 'b11111;
          end
          17'b0111011_000_0000000: begin
            decoded_op_next[i].opcode = ADDW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0111011_000_0100000: begin
            decoded_op_next[i].opcode = SUBW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0111011_001_0000000: begin
            decoded_op_next[i].opcode = SLLW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0111011_101_0000000: begin
            decoded_op_next[i].opcode = SRLW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0111011_101_0100000: begin
            decoded_op_next[i].opcode = SRAW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          // RV64 Zifencei 標準拡張
          17'b0001111_001_???????: begin
            decoded_op_next[i].opcode = FENCE_I;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = 'b0;
          end

          // RV64 Zicsr 標準拡張
          17'b1110011_001_???????: begin
            decoded_op_next[i].opcode = CSRRW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b1110011_010_???????: begin
            decoded_op_next[i].opcode = CSRRS;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end
          17'b1110011_011_???????: begin
            decoded_op_next[i].opcode = CSRRC;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = imm_i[i];
          end

          // https://five-embeddev.com/riscv-user-isa-manual/Priv-v1.12/csr.html
          17'b1110011_101_???????: begin
            decoded_op_next[i].opcode = CSRRWI;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = {47'b0, rs1[i], imm_i[i][11:0]};  //  47+5+12 
          end
          17'b1110011_110_???????: begin
            decoded_op_next[i].opcode = CSRRSI;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = {47'b0, rs1[i], imm_i[i][11:0]};  //  47+5+12 
          end
          17'b1110011_111_???????: begin
            decoded_op_next[i].opcode = CSRRCI;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = {47'b0, rs1[i], imm_i[i][11:0]};  //  47+5+12 
          end

          // ---------------------------------------------------------------------
          // M拡張
          // ----------------------------------------------------------------------
          17'b0110011_000_0000001: begin
            decoded_op_next[i].opcode = MUL;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_001_0000001: begin
            decoded_op_next[i].opcode = MULH;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0110011_010_0000001: begin
            decoded_op_next[i].opcode = MULHSU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_011_0000001: begin
            decoded_op_next[i].opcode = MULHU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_100_0000001: begin
            decoded_op_next[i].opcode = DIV;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end
          17'b0110011_101_0000001: begin
            decoded_op_next[i].opcode = DIVU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0110011_110_0000001: begin
            decoded_op_next[i].opcode = REM;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0110011_111_0000001: begin
            decoded_op_next[i].opcode = REMU;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0111011_000_0000001: begin
            decoded_op_next[i].opcode = MULW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0111011_100_0000001: begin
            decoded_op_next[i].opcode = DIVW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          17'b0111011_101_0000001: begin
            decoded_op_next[i].opcode = DIVUW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          17'b0111011_110_0000001: begin
            decoded_op_next[i].opcode = REMW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          17'b0111011_111_0000001: begin
            decoded_op_next[i].opcode = REMUW;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          // ----------------------------------------------------------------------
          // A拡張
          // ----------------------------------------------------------------------

          17'b0101111_010_00010??: begin
            decoded_op_next[i].opcode = LR_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_00011??: begin
            decoded_op_next[i].opcode = SC_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_00001??: begin
            decoded_op_next[i].opcode = AMOSWAP_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_00000??: begin
            decoded_op_next[i].opcode = AMOADD_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_00100??: begin
            decoded_op_next[i].opcode = AMOXOR_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_01100??: begin
            decoded_op_next[i].opcode = AMOAND_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_01000??: begin
            decoded_op_next[i].opcode = AMOOR_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          17'b0101111_010_10000??: begin
            decoded_op_next[i].opcode = AMOMIN_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_10100??: begin
            decoded_op_next[i].opcode = AMOMAX_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_11000??: begin
            decoded_op_next[i].opcode = AMOMINU_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_010_11100??: begin
            decoded_op_next[i].opcode = AMOMAXU_W;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_00010??: begin
            decoded_op_next[i].opcode = LR_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_00011??: begin
            decoded_op_next[i].opcode = SC_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          17'b0101111_011_00001??: begin
            decoded_op_next[i].opcode = AMOSWAP_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_00000??: begin
            decoded_op_next[i].opcode = AMOADD_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_00100??: begin
            decoded_op_next[i].opcode = AMOXOR_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_01100??: begin
            decoded_op_next[i].opcode = AMOAND_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_01000??: begin
            decoded_op_next[i].opcode = AMOOR_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_10000??: begin
            decoded_op_next[i].opcode = AMOMIN_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_10100??: begin
            decoded_op_next[i].opcode = AMOMAX_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_11000??: begin
            decoded_op_next[i].opcode = AMOMINU_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end

          17'b0101111_011_11100??: begin
            decoded_op_next[i].opcode = AMOMAXU_D;
            decoded_op_next[i].rs1_exist = 1;
            decoded_op_next[i].rs2_exist = 1;
            decoded_op_next[i].rd_exist = 1;
            decoded_op_next[i].imm = 'b0;
          end


          // [2026-12-09] F/D拡張(LOAD-FP, STORE-FP, FMA系, OP-FP).
          // mstatus.FSがOffの場合の不正命令はコミット時に判定する.
          17'b0000111_???_???????, 17'b0100111_???_???????, 17'b100??11_???_???????,
          17'b1010011_???_???????: begin
            // デコード結果.
            automatic fp_dec_t fpd = decode_fp(fetched_content[i].data);
            if (HAS_FPU && fpd.valid) begin
              decoded_op_next[i].opcode = fpd.opcode;
              decoded_op_next[i].rs1_exist = fpd.rs1_exist;
              decoded_op_next[i].rs2_exist = fpd.rs2_exist;
              decoded_op_next[i].rs3_exist = fpd.rs3_exist;
              decoded_op_next[i].rd_exist = fpd.rd_exist;
              decoded_op_next[i].rs1 = LOGREG_IDX_WIDTH'({fpd.rs1_fp, rs1[i]});
              decoded_op_next[i].rs2 = LOGREG_IDX_WIDTH'({fpd.rs2_fp, rs2[i]});
              decoded_op_next[i].rs3 = LOGREG_IDX_WIDTH'({1'b1, fetched_content[i].data[31:27]});
              decoded_op_next[i].rd = LOGREG_IDX_WIDTH'({fpd.rd_fp, rd[i]});
              if (opcode[i] == 7'b0000111) begin
                decoded_op_next[i].imm = imm_i[i];
              end else if (opcode[i] == 7'b0100111) begin
                decoded_op_next[i].imm = imm_s[i];
              end else begin
                // 丸めモード(funct3)をimm[2:0]に入れる.
                decoded_op_next[i].imm = XLEN'(funct3[i]);
              end
            end else begin
              decoded_op_next[i].opcode = ILLEGAL_INSTR;
              decoded_op_next[i].rs1_exist = 0;
              decoded_op_next[i].rs2_exist = 0;
              decoded_op_next[i].rd_exist = 0;
              decoded_op_next[i].imm = {{32{1'b0}}, fetched_content[i].data};
            end
          end

          default: begin
            decoded_op_next[i].opcode = ILLEGAL_INSTR;
            decoded_op_next[i].rs1_exist = 0;
            decoded_op_next[i].rs2_exist = 0;
            decoded_op_next[i].rd_exist = 0;
            decoded_op_next[i].imm = {{32{1'b0}}, fetched_content[i].data};
          end
        endcase

        // predictor,btbが両方ヒットしたが、間違いであったことがデコーダで判明するのは次のパターンがある
        //・実は非分岐命令,非ジャンプ命令だった
        //・分岐命令で,btbで予測した飛び先は誤りだった
        // また,これに加えて 
        // ・分岐命令でpredictorがtakenとしたが,btbがヒットしなかった.
        // [2026-12-06 RAS/JAL対応] さらに以下を追加.
        // ・JALの飛び先は即値から確定するので,fetch段の予測と異なればここで修正する.
        // ・JALRのreturn(rs1がx1/x5)はRASの先頭で飛び先を予測する.
        // ・JAL/JALRのcall(rdがx1/x5)はRASに戻り先をpushする.
        // ・飛び先を修正した場合はdecoded_opのpred_taken/btb_addrも修正後の値に書き換える.
        //   (書き換えないと,正しいパスをフェッチしていてもコミット時に予測ミス扱いで全体flushされてしまう)

        if (!is_branch_opcode(
                decoded_op_next[i].opcode
            ) && !is_jmp_opcode(
                decoded_op_next[i].opcode
            ) && pred_taken[i] && btb_hit[i]) begin
          //・predでもbtbでもヒットして,飛んでしまったが,実は非分岐命令,非ジャンプ命令だった
          mispred_mod = '{valid: 1, addr: vaddr[i] + VADDR_WIDTH'(4)};
          // 飛ばない命令なので,履歴は予測時のまま.
          ghist_redirect = fetched_content[i].ghist;
          decoded_op_next[i].pred_taken = 0;
          break;
        end else if (!is_branch_opcode(
                decoded_op_next[i].opcode
            ) && !is_jmp_opcode(
                decoded_op_next[i].opcode
            ) && pred_taken[i]) begin
          //・非分岐命令をpredictorがtakenとしたが,btbがミスしたので逐次フェッチしている.
          //  フェッチは正しいので,コミット時に予測ミスと判定されないようにpred_takenだけ落とす.
          decoded_op_next[i].pred_taken = 0;
        end else if (is_branch_opcode(
                decoded_op_next[i].opcode
            ) && pred_taken[i] && btb_hit[i] &&
                btb_addr[i] != vaddr[i] + imm_b[i][VADDR_WIDTH-1:0]) begin
          //・分岐命令で,btbで予測した飛び先は誤りだった
          mispred_mod = '{valid: 1, addr: vaddr[i] + imm_b[i][VADDR_WIDTH-1:0]};
          ghist_redirect = ghist_push(fetched_content[i].ghist, vaddr[i]);
          decoded_op_next[i].btb_addr = vaddr[i] + imm_b[i][VADDR_WIDTH-1:0];
          decoded_op_next[i].btb_update_req = 1;
          break;
        end else if (is_branch_opcode(
                decoded_op_next[i].opcode
            ) && pred_taken[i] && !btb_hit[i]) begin
          // ・分岐命令でpredictorがtakenとしたが,btbがヒットしなかった,そのため,decoderで実際の飛び先を計算した.
          mispred_mod = '{valid: 1, addr: vaddr[i] + imm_b[i][VADDR_WIDTH-1:0]};
          ghist_redirect = ghist_push(fetched_content[i].ghist, vaddr[i]);
          decoded_op_next[i].btb_addr = vaddr[i] + imm_b[i][VADDR_WIDTH-1:0];
          decoded_op_next[i].btb_update_req = 1;
          break;
        end else if (decoded_op_next[i].opcode == JAL && !ras_blocked && !fetched_content[i].is_page_fault &&
                     !fetched_content[i].is_access_fault) begin
          // ・JAL: 飛び先は vaddr + imm_j で確定.
          if (ras_is_call(JAL, fetched_content[i].data)) begin
            ras_op = '{push: 1, pop: 0, push_addr: vaddr[i] + VADDR_WIDTH'(4)};
            ras_op_slot = i;
          end
          if (!(pred_taken[i] && btb_hit[i] && btb_addr[i] == vaddr[i] + imm_j[i][VADDR_WIDTH-1:0])) begin
            mispred_mod = '{valid: 1, addr: vaddr[i] + imm_j[i][VADDR_WIDTH-1:0]};
            ghist_redirect = ghist_push(fetched_content[i].ghist, vaddr[i]);
            decoded_op_next[i].pred_taken = 1;
            decoded_op_next[i].btb_addr = vaddr[i] + imm_j[i][VADDR_WIDTH-1:0];
            decoded_op_next[i].btb_update_req = 1;
          end
          // JALは必ずtakenなので,これ以降のスロットは誤ったパス.
          break;
        end else if (decoded_op_next[i].opcode == JALR && !ras_blocked && !fetched_content[i].is_page_fault &&
                     !fetched_content[i].is_access_fault) begin
          // ・JALR: returnならRASの先頭で予測する.callならRASにpushする.
          ras_op = '{
              push: ras_is_call(JALR, fetched_content[i].data),
              pop: ras_is_ret(JALR, fetched_content[i].data),
              push_addr: vaddr[i] + VADDR_WIDTH'(4)
          };
          ras_op_slot = i;
          if (ras_is_ret(JALR, fetched_content[i].data) && ras_top.valid) begin
            if (!(pred_taken[i] && btb_hit[i] && btb_addr[i] == ras_top.addr)) begin
              mispred_mod = '{valid: 1, addr: ras_top.addr};
              ghist_redirect = ghist_push(fetched_content[i].ghist, vaddr[i]);
              decoded_op_next[i].pred_taken = 1;
              decoded_op_next[i].btb_addr = ras_top.addr;
            end
            break;
          end
          if (pred_taken[i] && btb_hit[i]) begin
            // fetch段で既に飛んでいる(後続のスロットはIFQで無効化済み).
            break;
          end
          // 飛び先が不明なJALRは従来通りコミット時に判定する.
          // 後続のスロットは逐次パスとしてデコードを続けるが,RAS操作は行わない.
          ras_blocked = 1;
        end

      end
    end

    // [2026-12-07] 各スロットの命令をデコードした直後のRASの状態(分岐予測ミス時の復元用).
    // RAS操作は1サイクルに高々1回なので,操作したスロット以降は操作後の状態になる.
    begin
      automatic ras_ckpt_t post = ras_state;
      if (ras_op.pop && ras_state.cnt != 0) begin
        post.sp = ras_state.sp - 1'b1;
        post.cnt = ras_state.cnt - 1'b1;
        post.top = ras_second;
      end
      if (ras_op.push) begin
        post.sp = post.sp + 1'b1;
        if (post.cnt != ($bits(post.cnt))'(RAS_ENTRIES)) begin
          post.cnt = post.cnt + 1'b1;
        end
        post.top = ras_op.push_addr;
      end
      for (int i = 0; i < NUM_OF_FETCH; i++) begin
        decoded_op_next[i].ras_ckpt = (i >= ras_op_slot) ? post : ras_state;
      end
    end
  end

`ifdef VERILATOR_COMPILE
  int fp;
  initial begin
    fp = $fopen("./log/decoderlog.txt", "w");
  end
`endif

  always_ff @(posedge clock) begin
    if (reset) begin
      fetched_content_pending <= '{default: 0};
      is_pending <= 0;

      // 出力
      decoded_op <= '{default: 0};
    end else if (flush_in) begin
      fetched_content_pending <= '{default: 0};
      is_pending <= 0;

      // 出力
      decoded_op <= '{default: 0};

      for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
        if (decoded_op[i].valid) begin
`ifdef VERILATOR_COMPILE
`ifdef DECODERLOG_EN
          $fdisplay(
              fp,
              "[DECODED] i=%0d op=%0d vaddr=%016h paddr=%016h raw=%08h rs1(%0d)=%0d rs2(%0d)=%0d rd(%0d)=%0d imm=%016h pred=%0d hit=%0d btb=%016h pf=%0d af=%0d",
              i, decoded_op[i].opcode, decoded_op[i].vaddr, decoded_op[i].paddr,
              decoded_op[i].raw_op, decoded_op[i].rs1_exist, decoded_op[i].rs1,
              decoded_op[i].rs2_exist, decoded_op[i].rs2, decoded_op[i].rd_exist, decoded_op[i].rd,
              decoded_op[i].imm, decoded_op[i].pred_taken, decoded_op[i].btb_hit,
              decoded_op[i].btb_addr, decoded_op[i].is_page_fault, decoded_op[i].is_access_fault);
`endif
`endif
        end
      end
    end else begin
      fetched_content_pending <= fetched_content_pending_next;
      is_pending <= is_pending_next;

      // 出力
      decoded_op <= decoded_op_next;

      for (int unsigned i = 0; i < NUM_OF_FETCH; i++) begin
        if (decoded_op[i].valid) begin
`ifdef VERILATOR_COMPILE
`ifdef DECODERLOG_EN
          $fdisplay(
              fp,
              "[DECODED] i=%0d op=%0d vaddr=%016h paddr=%016h raw=%08h rs1(%0d)=%0d rs2(%0d)=%0d rd(%0d)=%0d imm=%016h pred=%0d hit=%0d btb=%016h pf=%0d af=%0d",
              i, decoded_op[i].opcode, decoded_op[i].vaddr, decoded_op[i].paddr,
              decoded_op[i].raw_op, decoded_op[i].rs1_exist, decoded_op[i].rs1,
              decoded_op[i].rs2_exist, decoded_op[i].rs2, decoded_op[i].rd_exist, decoded_op[i].rd,
              decoded_op[i].imm, decoded_op[i].pred_taken, decoded_op[i].btb_hit,
              decoded_op[i].btb_addr, decoded_op[i].is_page_fault, decoded_op[i].is_access_fault);
`endif
`endif
        end
      end

    end
  end

endmodule
