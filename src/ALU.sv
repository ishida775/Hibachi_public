`timescale 1ns / 1ps
// ALU
// デコーダーでimmを,ビットを並び替え無くても,拡張すればすぐに使えるように32bitで統一して整えられている.
//

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "COMMON_FUNCS.svh"

module ALU
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import COMMON_FUNCS::*;
(
    input logic clock,
    input logic reset,
    input logic flush_in,
    // [2026-12-07] 分岐マスクの更新通知.
    input br_update_t br_update,
    input vuop_back_t op_in,
    output vuop_result_t op_out
);
  import HART_DEFS::*;
  import COMMON_PARAMS::*;


  vuop_result_t op_out_next;

  always_comb begin
    automatic logic [31:0] rs1_val_32 = 0;
    automatic logic [31:0] rs2_val_32 = 0;
    automatic logic [31:0] rd_val_32 = 0;
    automatic logic [127:0] rd_val_128 = 0;

    automatic logic rs1_signed = 0;
    automatic logic [XLEN-1:0] rs1_unsigned = 0;


    op_out_next = '{
        fflags: 0,  // [2026-12-09] 浮動小数点の例外フラグ(FP以外は0).
        // [2026-12-07] このサイクルでkillされる命令は取り込まない.
        valid: op_in.valid && !br_killed(op_in.br_mask, br_update),
        opcode: op_in.opcode,
        op_addr: op_in.op_addr,
        rd_exist: op_in.rd_exist,
        rd: op_in.rd,
        rd_val: 0,
        al_idx: op_in.al_idx,
        actual_taken: 0,
        actual_taken_addr: 0,
        ldst_target_vaddr: 0,
        ldst_target_paddr: 0,
        is_page_fault : 0,
        is_access_fault: 0,
        // このサイクルで解放されたタグは落としてから保持する.
        br_mask: br_clear(op_in.br_mask, br_update),
        is_br: op_in.is_br,
        br_tag: op_in.br_tag
    };


    case (op_in.opcode)
      LUI: begin
        // Decoderでimmはシフト済
        op_out_next.rd_val = XLEN'($signed(op_in.imm));

      end
      AUIPC: begin
        op_out_next.rd_val = XLEN'(signed'(op_in.op_addr)) + XLEN'($signed(op_in.imm));
      end

      // ジャンプ命令
      JAL: begin
        op_out_next.rd_val = XLEN'(signed'(op_in.op_addr)) + XLEN'($unsigned(4));

        op_out_next.actual_taken = 1;
        op_out_next.actual_taken_addr =
            VADDR_WIDTH'(XLEN'(unsigned'(op_in.op_addr)) + XLEN'($signed(op_in.imm)));
      end

      JALR: begin
        op_out_next.rd_val = XLEN'(signed'(op_in.op_addr)) + XLEN'($unsigned(4));

        op_out_next.actual_taken = 1;
        // TODO: 丸め込みが必要？？？
        op_out_next.actual_taken_addr =
            VADDR_WIDTH'(op_in.rs1_val + XLEN'($signed(op_in.imm))) & ~VADDR_WIDTH'(1);
      end

      // 分岐命令
      BEQ: begin
        if (op_in.rs1_val == op_in.rs2_val) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end
      BNE: begin
        if (op_in.rs1_val != op_in.rs2_val) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end
      BLT: begin
        if ($signed(op_in.rs1_val) < $signed(op_in.rs2_val)) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end
      BGE: begin
        if ($signed(op_in.rs1_val) >= $signed(op_in.rs2_val)) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end
      BLTU: begin
        if ($unsigned(op_in.rs1_val) < $unsigned(op_in.rs2_val)) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end
      BGEU: begin
        if ($unsigned(op_in.rs1_val) >= $unsigned(op_in.rs2_val)) begin
          op_out_next.actual_taken_addr =
              VADDR_WIDTH'(op_in.op_addr + VADDR_WIDTH'($signed(op_in.imm)));
          op_out_next.actual_taken = 1;
        end else begin
          op_out_next.actual_taken = 0;
        end
      end

      // 即値算術命令
      ADDI: begin
        op_out_next.rd_val = op_in.rs1_val + XLEN'($signed(op_in.imm));

      end
      SLTI: begin
        op_out_next.rd_val = $signed(op_in.rs1_val) < XLEN'($signed(op_in.imm)) ? 1 : 0;

      end
      SLTIU: begin
        op_out_next.rd_val = $unsigned(op_in.rs1_val) < XLEN'($signed(op_in.imm)) ? 1 : 0;

      end
      XORI: begin
        op_out_next.rd_val = op_in.rs1_val ^ XLEN'($signed(op_in.imm));

      end
      ORI: begin
        op_out_next.rd_val = op_in.rs1_val | XLEN'($signed(op_in.imm));

      end
      ANDI: begin
        op_out_next.rd_val = op_in.rs1_val & XLEN'($signed(op_in.imm));

      end
      // RV64ではI型の即値の下位6bitを用いる.RV32では下位5bit
      SLLI: begin
        op_out_next.rd_val = op_in.rs1_val << $unsigned(op_in.imm[5:0]);

      end
      SRLI: begin
        op_out_next.rd_val = op_in.rs1_val >> $unsigned(op_in.imm[5:0]);

      end
      SRAI: begin
        op_out_next.rd_val = $signed(op_in.rs1_val) >>> $unsigned(op_in.imm[5:0]);
      end

      ADDIW: begin
        op_out_next.rd_val = XLEN'($signed(32'(32'(op_in.rs1_val) + 32'($signed(op_in.imm)))));
      end
      // Shift Left Logical Immidiate Word
      // slliw, srliw,sraiwはshmatが下位5bit
      SLLIW: begin
        op_out_next.rd_val = XLEN'($signed(32'(32'(op_in.rs1_val) << $unsigned(op_in.imm[4:0]))));
      end
      // Shift Right Logical Immidiate Word
      SRLIW: begin
        op_out_next.rd_val = XLEN'($signed(32'(32'(op_in.rs1_val) >> $unsigned(op_in.imm[4:0]))));
      end

      // Shift Right Arithmetric Immidiate Word
      SRAIW: begin
        op_out_next.rd_val =
            XLEN'($signed(32'($signed(32'(op_in.rs1_val)) >>> $unsigned(op_in.imm[4:0]))));
      end

      // 算術命令
      ADD: begin
        op_out_next.rd_val = op_in.rs1_val + op_in.rs2_val;

      end
      SUB: begin
        op_out_next.rd_val = op_in.rs1_val - op_in.rs2_val;
      end

      SLL: begin
        op_out_next.rd_val = op_in.rs1_val << $unsigned(op_in.rs2_val[5:0]);
      end

      SLT: begin
        op_out_next.rd_val = $signed(op_in.rs1_val) < $signed(op_in.rs2_val) ? 1 : 0;
      end

      OR: begin
        op_out_next.rd_val = op_in.rs1_val | op_in.rs2_val;
      end

      AND: begin
        op_out_next.rd_val = op_in.rs1_val & op_in.rs2_val;
      end

      XOR: begin
        op_out_next.rd_val = op_in.rs1_val ^ op_in.rs2_val;
      end

      // 論理右シフト.
      SRL: begin
        op_out_next.rd_val = $unsigned(op_in.rs1_val) >> $unsigned(op_in.rs2_val[5:0]);
      end

      // 算術右シフト
      SRA: begin
        op_out_next.rd_val = $signed(op_in.rs1_val) >>> $unsigned(op_in.rs2_val[5:0]);
      end

      SLTU: begin
        op_out_next.rd_val = $unsigned(op_in.rs1_val) < $unsigned(op_in.rs2_val) ? 1 : 0;
      end

      ADDW: begin
        op_out_next.rd_val = XLEN'($signed(32'(32'(op_in.rs1_val) + 32'(op_in.rs2_val))));
      end

      SUBW: begin
        op_out_next.rd_val = XLEN'($signed(32'(32'(op_in.rs1_val) - 32'(op_in.rs2_val))));
      end

      SLLW: begin
        op_out_next.rd_val =
            XLEN'($signed(32'(32'(op_in.rs1_val) << $unsigned(op_in.rs2_val[4:0]))));
      end

      SRAW: begin
        op_out_next.rd_val =
            XLEN'($signed(32'(32'(op_in.rs1_val) >>> $unsigned(op_in.rs2_val[4:0]))));
      end

      SRLW: begin
        op_out_next.rd_val =
            XLEN'($signed(32'(32'(op_in.rs1_val) >> $unsigned(op_in.rs2_val[4:0]))));
      end

      // [2026-12-08] M拡張の乗算は複数サイクルのMultiplier(除算と同じポート)で行う.

      default: ;
    endcase
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      op_out <= '{opcode: NOP, default: 0};
    end else if (flush_in) begin
      op_out <= '{opcode: NOP, default: 0};
    end else begin
      op_out <= op_out_next;
    end
  end


endmodule
