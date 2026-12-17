// 様々な場所で使う関数の中で,個々のパラメータに依存しない関数郡

`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "CACHE_PROPS.svh"

`ifndef COMMON_FUNCS
`define COMMON_FUNCS

package COMMON_FUNCS;

  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import CACHE_PROPS::*;

  // RAS用: x1(ra)とx5(t0)がリンクレジスタ.
  function automatic logic is_link_reg(logic [4:0] r);
    return r == 5'd1 || r == 5'd5;
  endfunction

  // RISC-V非特権仕様のRAS hint表に従い,JAL/JALRがpush/popのどちらを行うかを返す.
  //   JAL : rdがlink => push
  //   JALR: rd!link, rs1 link            => pop
  //         rd link,  rs1!link           => push
  //         rd link,  rs1 link, rd!=rs1  => pop してから push
  //         rd link,  rs1 link, rd==rs1  => push
  // raw_opはJAL/JALRの32bit命令.
  function automatic logic ras_is_call(opcode_t opcode, logic [31:0] raw_op);
    if (opcode == JAL || opcode == JALR) begin
      return is_link_reg(raw_op[11:7]);
    end
    return 0;
  endfunction

  function automatic logic ras_is_ret(opcode_t opcode, logic [31:0] raw_op);
    if (opcode == JALR) begin
      return is_link_reg(raw_op[19:15]) &&
             (!is_link_reg(raw_op[11:7]) || raw_op[11:7] != raw_op[19:15]);
    end
    return 0;
  endfunction

  // 命令判別用関数.
  function automatic logic is_arithmetic_opcode(opcode_t opcode);
    if(opcode inside {ADD,SUB,SLL,SLT,OR,AND,XOR,SRL,SRA,SLTU,ADDW,SUBW,SLLW,SRLW,SRAW,
                      ADDI,SLTI,SLTIU,XORI,ORI,ANDI,SLLI,SRLI,SRAI,SRAIW,ADDIW,SLLIW,SRLIW,
                      BEQ,BNE,BLT,BGE,BLTU,BGEU,
                      JAL,JALR,LUI,AUIPC,
                      MUL,MULH,MULHSU,MULHU,DIV,DIVU,REM,REMU,MULW,DIVW,DIVUW,REMW,REMUW})begin
      return 1;
    end
    return 0;
  endfunction

  // 分岐命令
  function automatic logic is_branch_opcode(opcode_t opcode);
    if (opcode inside {BEQ, BNE, BLT, BGE, BLTU, BGEU}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  // ジャンプ命令
  function automatic logic is_jmp_opcode(opcode_t opcode);
    if (opcode inside {JAL, JALR}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_ld_opcode(opcode_t opcode);
    if (opcode inside {LB, LH, LW, LD, LBU, LHU, LWU, LR_W, LR_D}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_st_opcode(opcode_t opcode);
    if (opcode inside {SB, SH, SW, SD, SC_W, SC_D}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_lr_opcode(opcode_t opcode);
    if (opcode inside {LR_W, LR_D}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_sc_opcode(opcode_t opcode);
    if (opcode inside {SC_W, SC_D}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_csr_opcode(opcode_t opcode);
    if (opcode inside {CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_amo_opcode(opcode_t opcode);
    if(opcode inside {
      AMOSWAP_W, AMOADD_W, AMOXOR_W, AMOAND_W, AMOOR_W,
      AMOMIN_W, AMOMAX_W, AMOMINU_W, AMOMAXU_W,
      AMOSWAP_D, AMOADD_D, AMOXOR_D, AMOAND_D, AMOOR_D,
      AMOMIN_D, AMOMAX_D, AMOMINU_D, AMOMAXU_D
    })begin
      return 1;
    end else begin
      return 0;
    end
  endfunction

  function automatic logic is_lrsc_opcode(opcode_t opcode);
    if (opcode inside {LR_W, SC_W, LR_D, SC_D}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction


  function automatic req_policy_e get_read_req_policy(opcode_t opcode);
    case (opcode)
      LB, LBU: begin
        return READ_BYTE;
      end
      LH, LHU: begin
        return READ_HALF_WORD;
      end
      LW, LWU, LR_W,  AMOSWAP_W, AMOADD_W, AMOXOR_W, AMOAND_W, AMOOR_W,
      AMOMIN_W, AMOMAX_W, AMOMINU_W, AMOMAXU_W:begin
        return READ_WORD;
      end
      LD, LR_D, AMOSWAP_D, AMOADD_D, AMOXOR_D, AMOAND_D, AMOOR_D,
      AMOMIN_D, AMOMAX_D, AMOMINU_D, AMOMAXU_D : begin
        return READ_DOUBLE_WORD;
      end
      default: begin
`ifdef VERILATOR_COMPILE
        $display("[ERROR] [%s,%0d] get_read_req_policy(%s)", `__FILE__, `__LINE__, opcode.name());
`endif
        return REQ_POLICY_NONE;

      end

    endcase
  endfunction


  function automatic req_policy_e get_write_req_policy(opcode_t opcode);
    case (opcode)
      SB: begin
        return WRITE_BYTE;
      end
      SH: begin
        return WRITE_HALF_WORD;
      end
      SW, SC_W,
      AMOSWAP_W, AMOADD_W, AMOXOR_W, AMOAND_W, AMOOR_W,
      AMOMIN_W, AMOMAX_W, AMOMINU_W, AMOMAXU_W: begin
        return WRITE_WORD;
      end
      SD, SC_D,
      AMOSWAP_D, AMOADD_D, AMOXOR_D, AMOAND_D, AMOOR_D,
      AMOMIN_D, AMOMAX_D, AMOMINU_D, AMOMAXU_D: begin
        return WRITE_DOUBLE_WORD;
      end
      default: begin
`ifdef VERILATOR_COMPILE
        $display("[ERROR] [%s,%0d] Unexpected value was passed over to get_write_req_policy()",
                 `__FILE__, `__LINE__);
`endif
        return REQ_POLICY_NONE;
      end
    endcase
  endfunction



  // opcode => データサイズ
  function automatic int unsigned get_data_size_from_opcode(opcode_t opcode);
    case (opcode)
      LB, LBU, SB: return 1;
      LH, LHU, SH: return 2;
      LW, LWU, SW, LR_W, SC_W, AMOSWAP_W, AMOADD_W, AMOXOR_W, AMOAND_W, AMOOR_W,
      AMOMIN_W, AMOMAX_W, AMOMINU_W, AMOMAXU_W:
      return 4;
      LD,SD, LR_D,SC_D,  AMOSWAP_D, AMOADD_D, AMOXOR_D, AMOAND_D, AMOOR_D,
      AMOMIN_D, AMOMAX_D, AMOMINU_D, AMOMAXU_D:
      return 8;
      default: return 0;
    endcase
  endfunction



  // 命令がwrite命令かread命令かの判別.
  function automatic logic is_write_policy(input req_policy_e req_policy_origin);
    if (req_policy_origin inside {WRITE_BYTE, WRITE_HALF_WORD, WRITE_WORD, WRITE_DOUBLE_WORD, WRITE_QUAD_WORD}) begin
      return 1;
    end else begin
      return 0;
    end

  endfunction

  function automatic logic is_read_policy(input req_policy_e req_policy_origin);
    if (req_policy_origin inside {READ_BYTE, READ_HALF_WORD, READ_WORD, READ_DOUBLE_WORD, READ_QUAD_WORD}) begin
      return 1;
    end else begin
      return 0;
    end
  endfunction




  // 比較
  function automatic logic [31:0] max_32(input logic [31:0] a, input logic [31:0] b);
    if (a > b) begin
      return a;
    end else begin
      return b;
    end
  endfunction

  function automatic logic [31:0] min_32(input logic [31:0] a, input logic [31:0] b);
    if (a < b) begin
      return a;
    end else begin
      return b;
    end
  endfunction


  // paddrのalign

  function automatic logic [PADDR_WIDTH-1:0] to_dw_aligned_paddr(logic [PADDR_WIDTH-1:0] paddr);
    return {paddr[PADDR_WIDTH-1:3], 3'b000};
  endfunction

  // opcode_typeを取得する
  // opcode_typeを取得する
  function automatic opcode_type_e get_opcode_type(opcode_t opcode);
    case (opcode)

      // -------------------------------
      // 算術系（整数算術 + 即値算術 + LUI/AUIPC + 分岐）
      // -------------------------------
      NOP,
    ADD,  SUB,  SLL,  SLT,  OR,   AND,  XOR,  SRL,  SRA,  SLTU,
    ADDW, SUBW, SLLW, SRLW, SRAW,
    ADDI, SLTI, SLTIU, XORI, ORI, ANDI, SLLI, SRLI, SRAI,
    SRAIW, ADDIW, SLLIW, SRLIW,
    LUI, AUIPC,
    BEQ, BNE, BLT, BGE, BLTU, BGEU,
    JAL, JALR:begin
        get_opcode_type = ARITH_OPCODE;
      end

      // div
      // [2026-12-08] 乗算も除算と同じポートの複数サイクル乗算器で行うので,DIV_OPCODEとして扱う.
      MUL, MULH, MULHSU, MULHU, MULW,
      DIV, DIVU, REM, REMU, DIVW, DIVUW, REMW, REMUW: begin
        get_opcode_type = DIV_OPCODE;
      end

      // -------------------------------
      // ロード
      // -------------------------------
      LB, LH, LW, LD, LBU, LHU, LWU, LR_W, LR_D: begin
        get_opcode_type = LD_OPCODE;
      end

      // -------------------------------
      // ストア + AMO(A拡張)
      // -------------------------------
      SB, SH, SW, SD,
    SC_W, AMOSWAP_W, AMOADD_W, AMOXOR_W, AMOAND_W, AMOOR_W,
    AMOMIN_W, AMOMAX_W, AMOMINU_W, AMOMAXU_W,
    SC_D, AMOSWAP_D, AMOADD_D, AMOXOR_D, AMOAND_D, AMOOR_D,
    AMOMIN_D, AMOMAX_D, AMOMINU_D, AMOMAXU_D:begin
        get_opcode_type = STAMO_OPCODE;
      end

      // -------------------------------
      // CSR(Zicsr)
      // -------------------------------
      CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI: begin
        get_opcode_type = CSR_OPCODE;
      end

      // -------------------------------
      // [2026-12-09] 整数->浮動小数点(整数レジスタを読む). DIVのポートのFpConvertで実行する.
      // -------------------------------
      FCVT_S_W, FCVT_S_WU, FCVT_S_L, FCVT_S_LU, FMV_W_X,
      FCVT_D_W, FCVT_D_WU, FCVT_D_L, FCVT_D_LU, FMV_D_X: begin
        get_opcode_type = DIV_OPCODE;
      end

      // -------------------------------
      // [2026-12-09] 浮動小数点演算, 浮動小数点->整数. FIQで発行してFPUで実行する.
      // (FLW/FLD/FSW/FSDはLWU/LD/SW/SDとしてデコードされる)
      // -------------------------------
      FADD_S, FSUB_S, FMUL_S, FDIV_S, FSQRT_S, FSGNJ_S, FSGNJN_S, FSGNJX_S, FMIN_S, FMAX_S,
      FCVT_W_S, FCVT_WU_S, FCVT_L_S, FCVT_LU_S, FMV_X_W, FEQ_S, FLT_S, FLE_S, FCLASS_S,
      FMADD_S, FMSUB_S, FNMSUB_S, FNMADD_S,
      FADD_D, FSUB_D, FMUL_D, FDIV_D, FSQRT_D, FSGNJ_D, FSGNJN_D, FSGNJX_D, FMIN_D, FMAX_D,
      FCVT_W_D, FCVT_WU_D, FCVT_L_D, FCVT_LU_D, FMV_X_D, FEQ_D, FLT_D, FLE_D, FCLASS_D,
      FMADD_D, FMSUB_D, FNMSUB_D, FNMADD_D,
      FCVT_S_D, FCVT_D_S: begin
        get_opcode_type = FP_OPCODE;
      end

      // -------------------------------
      // それ以外
      // -------------------------------
      FENCE, FENCE_TSO, PAUSE,
    ECALL, EBREAK,
    FENCE_I,
    MRET, SRET,
    WFI,
    SFENCE_VMA,
    ILLEGAL_INSTR:begin
`ifdef VERILATOR_COMPILE
        $display("[ERROR][COMMON_FUNCS.svh] error in get_opcode_type() ");
`endif
        get_opcode_type = NONE_OPCODE;
      end

      default: begin
`ifdef VERILATOR_COMPILE
        $display("[ERROR][COMMON_FUNCS.svh] error in get_opcode_type() ");
`endif
        get_opcode_type = NONE_OPCODE;
      end

    endcase
  endfunction


  function automatic int unsigned max_u(input int unsigned a, input int unsigned b);
    return (a > b) ? a : b;
  endfunction

endpackage

`endif
