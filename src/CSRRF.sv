`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
`include "CSR_PROPS.svh"



module CSRRF
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  import CSR_PROPS::*;
(
    input logic clock,
    input logic reset,

    output csr_reg_u satp_out,

    // renamer
    csr_renamer_if.CSRRF renamer_port,

    // csrexe
    csr_csru_if.csrrf csru_port,

    // plic
    csr_plic_if.csr plic_port,

    // clint
    csr_clint_if.csr clint_port,

    output csr_reg_u mcycle,
    output csr_reg_u minstret,

    // [2026-12-09] 動的丸めモード(frm). FPRFとFpConvertがrm=DYNの命令で使う.
    output logic [2:0] frm_out
);

  // ------------------------------------------------------------------
  // 実装ビットのマスク
  // ------------------------------------------------------------------
  // csr_regsの各エントリで,FFとして持つビットを1にしたもの.それ以外のビットは初期値の定数に固定する.
  // 定数にしてよいのは,外から見えない(読み出しマスクが0の)ビットと,書き換えられることが無いビット.
  // 基本は,そのエントリに対応する全てのCSR名(MSTATUSとSSTATUSなど)の読み出しマスクのORをとる.
  // 読み取り専用のCSR(書き込みマスクが常に0で,csrunit以外からも書かれないもの)は,書き込めるビットだけにする.
  // 定数にしたビットのFFは合成で削除される(面積削減のため).
  // 注意: CSR_PROPS.svhのinternal_idxの対応表を変えたら,ここも合わせて変える必要がある.
  //       シミュレーション(VERILATOR_COMPILE)時は,下のinitialブロックで対応が取れているかを確認する.
  function automatic logic [XLEN-1:0] implemented_mask(input int unsigned idx);
    case (idx)
      0: return get_read_mask(TIME);
      1: return get_read_mask(STVEC);
      2: return get_read_mask(SCOUNTEREN);
      3: return get_read_mask(SENVCFG);
      4: return get_read_mask(SSCRATCH);
      5: return get_read_mask(SEPC);
      6: return get_read_mask(SCAUSE);
      7: return get_read_mask(STVAL);
      8: return get_read_mask(SCOUNTOVF);
      9: return get_read_mask(SATP);
      10: return get_read_mask(SCONTEXT);
      11: return get_read_mask(SSTATEEN0);
      12: return get_read_mask(SSTATEEN1);
      13: return get_read_mask(SSTATEEN2);
      14: return get_read_mask(SSTATEEN3);
      15: return get_read_mask(MVENDORID) & get_write_mask(MVENDORID, '0);  // 読み取り専用(書き込みマスクが0)
      16: return get_read_mask(MARCHID) & get_write_mask(MARCHID, '0);  // 読み取り専用(書き込みマスクが0)
      17: return get_read_mask(MIMPID) & get_write_mask(MIMPID, '0);  // 読み取り専用(書き込みマスクが0)
      18: return get_read_mask(MHARTID) & get_write_mask(MHARTID, '0);  // 読み取り専用(書き込みマスクが0)
      19: return get_read_mask(MCONFIGPTR);
      20: return get_read_mask(MSTATUS) | get_read_mask(SSTATUS);
      21: return get_read_mask(MISA) & get_write_mask(MISA, '0);  // 読み取り専用(書き込みマスクが0)
      22: return get_read_mask(MEDELEG);
      23: return get_read_mask(MIDELEG) & get_write_mask(MIDELEG, '0);  // 書き込めるビットだけ(マスクはデータによらない)
      24: return get_read_mask(MIE) | get_read_mask(SIE);
      25: return get_read_mask(MTVEC);
      26: return get_read_mask(MCOUNTEREN);
      27: return get_read_mask(MSCRATCH);
      28: return get_read_mask(MEPC);
      29: return get_read_mask(MCAUSE);
      30: return get_read_mask(MTVAL);
      31: return get_read_mask(MIP) | get_read_mask(SIP);
      32: return get_read_mask(MTINST);
      33: return get_read_mask(MTVAL2);
      34: return get_read_mask(MENVCFG);
      35: return get_read_mask(MSECCFG);
      36: return get_read_mask(PMPCFG0);
      37: return get_read_mask(PMPADDR0);
      38: return get_read_mask(PMPADDR1);
      39: return get_read_mask(PMPADDR2);
      40: return get_read_mask(PMPADDR3);
      41: return get_read_mask(PMPADDR4);
      42: return get_read_mask(PMPADDR5);
      43: return get_read_mask(PMPADDR6);
      44: return get_read_mask(PMPADDR7);
      45: return get_read_mask(MSTATEEN0);
      46: return get_read_mask(MSTATEEN1);
      47: return get_read_mask(MSTATEEN2);
      48: return get_read_mask(MSTATEEN3);
      49: return get_read_mask(MCYCLE) | get_read_mask(CYCLE);
      50: return get_read_mask(MINSTRET) | get_read_mask(INSTRET);
      51: return get_read_mask(MCOUNTINHIBIT) | get_read_mask(SCOUNTINHIBIT);
      52: return get_read_mask(STIMECMP);
      // [2026-12-09] fcsr(frm,fflags). F/D拡張なしなら持たない.
      53: return HAS_FPU ? 64'hFF : '0;
      62: return get_read_mask(CSR_NONE);
      // 63はinternal_idxの既定値で,対応表に無いCSR(HPMCOUNTER3など)の読み書きが全てここに集まる.
      // それらの読み出しマスクは0でないものがあるので,全ビットを残す.
      63: return '1;
      default: return '0;
    endcase
  endfunction

  // 本体(FF).外からは直接読まず,必ずcsr_regsを通して読む.
  csr_reg_u csr_regs_raw[64];
  // 読み出し用のCSRの値.実装ビットはcsr_regs_rawの値,それ以外は初期値の定数.
  csr_reg_u csr_regs[64];
  // 各CSRの初期値.
  csr_reg_u csr_regs_init[64];

  logic [XLEN-1:0] old_csr_val;
  logic [XLEN-1:0] new_csr_val;
  logic [XLEN-1:0] new_masked_csr_val;

  logic cycle_inhibited;
  always_comb begin
    cycle_inhibited = csr_regs[internal_idx(MCOUNTINHIBIT)].as_mcountinhibit.CY;
  end


  CSRInit csrinit (.csr_regs_init(csr_regs_init));

  // 実装ビットだけFFの値を使い,それ以外は初期値に固定する.
  always_comb begin
    for (int unsigned idx = 0; idx < 64; idx++) begin
      csr_regs[idx] = (csr_regs_raw[idx] & implemented_mask(idx)) |
          (csr_regs_init[idx] & ~implemented_mask(idx));
    end
    // [2026-12-09] mstatus.SDはFS/VS/XSのどれかがDirtyなら1(FFとしては持たない).
    csr_regs[internal_idx(MSTATUS)].as_mstatus.SD =
        csr_regs[internal_idx(MSTATUS)].as_mstatus.FS == 2'b11 ||
        csr_regs[internal_idx(MSTATUS)].as_mstatus.VS == 2'b11 ||
        csr_regs[internal_idx(MSTATUS)].as_mstatus.XS == 2'b11;
  end

  // [2026-12-09] fflags/frm/fcsrは1つのエントリ(fcsrの並び)に持つので,名前ごとにビット位置を合わせる.
  // エントリの値 => そのCSRの見え方.
  function automatic logic [XLEN-1:0] fp_csr_view(input csr_name_e name, input logic [XLEN-1:0] raw);
    case (name)
      FFLAGS:  return XLEN'(raw[4:0]);
      FRM:     return XLEN'(raw[7:5]);
      default: return XLEN'(raw[7:0]);  // FCSR
    endcase
  endfunction
  // そのCSRの見え方での値(書き込みマスク適用済み) => エントリの値.
  function automatic logic [XLEN-1:0] fp_csr_store(input csr_name_e name, input logic [XLEN-1:0] old_raw,
                                                   input logic [XLEN-1:0] val);
    case (name)
      FFLAGS:  return {old_raw[XLEN-1:5], val[4:0]};
      FRM:     return {old_raw[XLEN-1:8], val[2:0], old_raw[4:0]};
      default: return {old_raw[XLEN-1:8], val[7:0]};  // FCSR
    endcase
  endfunction
  // 浮動小数点のCSRか.
  function automatic logic is_fp_csr(input csr_name_e name);
    return HAS_FPU && name inside {FFLAGS, FRM, FCSR};
  endfunction

  always_comb begin
    frm_out = csr_regs[internal_idx(FCSR)][7:5];
  end

`ifdef VERILATOR_COMPILE
  // implemented_maskの確認.外から読めて,かつ書き換えられるビットは,FFとして持っていなければならない.
  // csrunitからの書き込みは書き込みマスクで,それ以外(renamer,clint,plic,mcycle)は全ビットを書くとみなす.
  // (書き込みマスクはデータによって変わり得るので,いくつかのデータで調べる簡易的な確認.)
  initial begin
    // 確認中のCSR名.
    csr_name_e name;
    // エントリごとの読み出しマスクのOR.
    logic [XLEN-1:0] readable[64];
    // エントリごとの書き込みマスクのOR.
    logic [XLEN-1:0] writable[64];
    // 書き込みマスクを調べるデータ.
    logic [XLEN-1:0] probe_data;
    readable = '{default: '0};
    writable = '{default: '0};
    name = name.first();
    forever begin
      readable[internal_idx(name)] |= get_read_mask(name);
      for (int unsigned t = 0; t < 16; t++) begin
        probe_data = (t == 0) ? '0 : (t == 1) ? '1 : {$urandom, $urandom};
        writable[internal_idx(name)] |= get_write_mask(name, probe_data);
      end
      if (name == name.last()) break;
      name = name.next();
    end
    // csrunit以外から全ビットを書かれるエントリ.
    foreach (writable[idx]) begin
      if (idx == int'(internal_idx(MEDELEG)) || idx == int'(internal_idx(MSTATUS)) ||
          idx == int'(internal_idx(MEPC)) || idx == int'(internal_idx(MTVAL)) ||
          idx == int'(internal_idx(MCAUSE)) || idx == int'(internal_idx(SEPC)) ||
          idx == int'(internal_idx(STVAL)) || idx == int'(internal_idx(SCAUSE)) ||
          idx == int'(internal_idx(MINSTRET)) || idx == int'(internal_idx(TIME)) ||
          idx == int'(internal_idx(MIP)) || idx == int'(internal_idx(MCYCLE))) begin
        writable[idx] = '1;
      end
    end
    foreach (readable[idx]) begin
      if ((readable[idx] & writable[idx] & ~implemented_mask(idx)) != '0) begin
        $display("[ERROR][CSRRF.sv] implemented_mask(%0d) lacks readable and writable bits: %016h", idx,
                 readable[idx] & writable[idx] & ~implemented_mask(idx));
        $fatal(1);
      end
    end
  end
`endif

  // csru_port.write_req
  always_comb begin
    // write_maskはnew_csr_valの内,書き込み可能な所だけ1になっている.
    // 0の部分にはold_csr_valを柄う.
    logic [XLEN-1:0] write_mask;
    old_csr_val = csr_regs[internal_idx(csru_port.write_req.csr_name)];
    new_csr_val = csru_port.write_req.data;
    write_mask = get_write_mask(csru_port.write_req.csr_name, csru_port.write_req.data);
    if (is_fp_csr(csru_port.write_req.csr_name)) begin
      // [2026-12-09] そのCSRの見え方でマスクしてから,エントリのビット位置に戻す.
      new_masked_csr_val = fp_csr_store(csru_port.write_req.csr_name, old_csr_val,
                                        new_csr_val & write_mask);
    end else begin
      new_masked_csr_val = (new_csr_val & write_mask) | (old_csr_val & ~write_mask);
    end
  end

  // csr_unit
  always_comb begin
    csru_port.read_res = '{default: 0};
    if (csru_port.read_req.valid) begin
      csru_port.read_res = '{
          valid: 1,
          data:
          get_read_mask
          (
            csru_port.read_req.csr_name
          ) &
          csr_regs[internal_idx(csru_port.read_req.csr_name)]
      };
      if (is_fp_csr(csru_port.read_req.csr_name)) begin
        // [2026-12-09] エントリの値をそのCSRの見え方にする.
        csru_port.read_res.data = fp_csr_view(csru_port.read_req.csr_name,
                                              csr_regs[internal_idx(csru_port.read_req.csr_name)]);
      end
    end
  end

  always_comb begin
    // satp
    satp_out = get_read_mask(SATP) & csr_regs[internal_idx(SATP)];

    // renamer
    renamer_port.mideleg_rdata = get_read_mask(MIDELEG) & csr_regs[internal_idx(MIDELEG)];
    renamer_port.mie_rdata = get_read_mask(MIE) & csr_regs[internal_idx(MIE)];
    renamer_port.mip_rdata = get_read_mask(MIP) & csr_regs[internal_idx(MIP)];
    renamer_port.medeleg_rdata = get_read_mask(MEDELEG) & csr_regs[internal_idx(MEDELEG)];
    renamer_port.mstatus_rdata = get_read_mask(MSTATUS) & csr_regs[internal_idx(MSTATUS)];
    renamer_port.mepc_rdata = get_read_mask(MEPC) & csr_regs[internal_idx(MEPC)];
    renamer_port.mtvec_rdata = get_read_mask(MTVEC) & csr_regs[internal_idx(MTVEC)];
    renamer_port.mcounteren_rdata = get_read_mask(MCOUNTEREN) & csr_regs[internal_idx(MCOUNTEREN)];
    renamer_port.mcountinhibit_rdata = get_read_mask(MCOUNTINHIBIT) &
        csr_regs[internal_idx(MCOUNTINHIBIT)];
    renamer_port.minstret_rdata = get_read_mask(MINSTRET) & csr_regs[internal_idx(MINSTRET)];

    renamer_port.sie_rdata = get_read_mask(SIE) & csr_regs[internal_idx(SIE)];
    renamer_port.sip_rdata = get_read_mask(SIP) & csr_regs[internal_idx(SIP)];
    renamer_port.sstatus_rdata = get_read_mask(SSTATUS) & csr_regs[internal_idx(SSTATUS)];
    renamer_port.sepc_rdata = get_read_mask(SEPC) & csr_regs[internal_idx(SEPC)];
    renamer_port.stvec_rdata = get_read_mask(STVEC) & csr_regs[internal_idx(STVEC)];
    renamer_port.scounteren_rdata = get_read_mask(SCOUNTEREN) & csr_regs[internal_idx(SCOUNTEREN)];
    renamer_port.stimecmp_rdata = get_read_mask(STIMECMP) & csr_regs[internal_idx(STIMECMP)];
    // [2026-12-09] コミット時の不正命令判定(rm=DYNでfrmが不正)に使う.
    renamer_port.frm_rdata = csr_regs[internal_idx(FCSR)][7:5];

    renamer_port.pmpcfg_rdata[0] = get_read_mask(PMPCFG0) & csr_regs[internal_idx(PMPCFG0)];
    // renamer_port.pmpcfg_rdata[1] = get_read_mask(PMPCFG2) & csr_regs[internal_idx(PMPCFG2)];
    // renamer_port.pmpcfg_rdata[2] = get_read_mask(PMPCFG4) & csr_regs[internal_idx(PMPCFG4)];
    // renamer_port.pmpcfg_rdata[3] = get_read_mask(PMPCFG6) & csr_regs[internal_idx(PMPCFG6)];
    // renamer_port.pmpcfg_rdata[4] = get_read_mask(PMPCFG8) & csr_regs[internal_idx(PMPCFG8)];
    // renamer_port.pmpcfg_rdata[5] = get_read_mask(PMPCFG10) & csr_regs[internal_idx(PMPCFG10)];
    // renamer_port.pmpcfg_rdata[6] = get_read_mask(PMPCFG12) & csr_regs[internal_idx(PMPCFG12)];
    // renamer_port.pmpcfg_rdata[7] = get_read_mask(PMPCFG14) & csr_regs[internal_idx(PMPCFG14)];

    renamer_port.pmpaddr_rdata[0] = get_read_mask(PMPADDR0) & csr_regs[internal_idx(PMPADDR0)];
    renamer_port.pmpaddr_rdata[1] = get_read_mask(PMPADDR1) & csr_regs[internal_idx(PMPADDR1)];
    renamer_port.pmpaddr_rdata[2] = get_read_mask(PMPADDR2) & csr_regs[internal_idx(PMPADDR2)];
    renamer_port.pmpaddr_rdata[3] = get_read_mask(PMPADDR3) & csr_regs[internal_idx(PMPADDR3)];
    renamer_port.pmpaddr_rdata[4] = get_read_mask(PMPADDR4) & csr_regs[internal_idx(PMPADDR4)];
    renamer_port.pmpaddr_rdata[5] = get_read_mask(PMPADDR5) & csr_regs[internal_idx(PMPADDR5)];
    renamer_port.pmpaddr_rdata[6] = get_read_mask(PMPADDR6) & csr_regs[internal_idx(PMPADDR6)];
    renamer_port.pmpaddr_rdata[7] = get_read_mask(PMPADDR7) & csr_regs[internal_idx(PMPADDR7)];
    // renamer_port.pmpaddr_rdata[8] = get_read_mask(PMPADDR8) & csr_regs[internal_idx(PMPADDR8)];
    // renamer_port.pmpaddr_rdata[9] = get_read_mask(PMPADDR9) & csr_regs[internal_idx(PMPADDR9)];
    // renamer_port.pmpaddr_rdata[10] = get_read_mask(PMPADDR10) & csr_regs[internal_idx(PMPADDR10)];
    // renamer_port.pmpaddr_rdata[11] = get_read_mask(PMPADDR11) & csr_regs[internal_idx(PMPADDR11)];
    // renamer_port.pmpaddr_rdata[12] = get_read_mask(PMPADDR12) & csr_regs[internal_idx(PMPADDR12)];
    // renamer_port.pmpaddr_rdata[13] = get_read_mask(PMPADDR13) & csr_regs[internal_idx(PMPADDR13)];
    // renamer_port.pmpaddr_rdata[14] = get_read_mask(PMPADDR14) & csr_regs[internal_idx(PMPADDR14)];
    // renamer_port.pmpaddr_rdata[15] = get_read_mask(PMPADDR15) & csr_regs[internal_idx(PMPADDR15)];
    // renamer_port.pmpaddr_rdata[16] = get_read_mask(PMPADDR16) & csr_regs[internal_idx(PMPADDR16)];
    // renamer_port.pmpaddr_rdata[17] = get_read_mask(PMPADDR17) & csr_regs[internal_idx(PMPADDR17)];
    // renamer_port.pmpaddr_rdata[18] = get_read_mask(PMPADDR18) & csr_regs[internal_idx(PMPADDR18)];
    // renamer_port.pmpaddr_rdata[19] = get_read_mask(PMPADDR19) & csr_regs[internal_idx(PMPADDR19)];
    // renamer_port.pmpaddr_rdata[20] = get_read_mask(PMPADDR20) & csr_regs[internal_idx(PMPADDR20)];
    // renamer_port.pmpaddr_rdata[21] = get_read_mask(PMPADDR21) & csr_regs[internal_idx(PMPADDR21)];
    // renamer_port.pmpaddr_rdata[22] = get_read_mask(PMPADDR22) & csr_regs[internal_idx(PMPADDR22)];
    // renamer_port.pmpaddr_rdata[23] = get_read_mask(PMPADDR23) & csr_regs[internal_idx(PMPADDR23)];
    // renamer_port.pmpaddr_rdata[24] = get_read_mask(PMPADDR24) & csr_regs[internal_idx(PMPADDR24)];
    // renamer_port.pmpaddr_rdata[25] = get_read_mask(PMPADDR25) & csr_regs[internal_idx(PMPADDR25)];
    // renamer_port.pmpaddr_rdata[26] = get_read_mask(PMPADDR26) & csr_regs[internal_idx(PMPADDR26)];
    // renamer_port.pmpaddr_rdata[27] = get_read_mask(PMPADDR27) & csr_regs[internal_idx(PMPADDR27)];
    // renamer_port.pmpaddr_rdata[28] = get_read_mask(PMPADDR28) & csr_regs[internal_idx(PMPADDR28)];
    // renamer_port.pmpaddr_rdata[29] = get_read_mask(PMPADDR29) & csr_regs[internal_idx(PMPADDR29)];
    // renamer_port.pmpaddr_rdata[30] = get_read_mask(PMPADDR30) & csr_regs[internal_idx(PMPADDR30)];
    // renamer_port.pmpaddr_rdata[31] = get_read_mask(PMPADDR31) & csr_regs[internal_idx(PMPADDR31)];
    // renamer_port.pmpaddr_rdata[32] = get_read_mask(PMPADDR32) & csr_regs[internal_idx(PMPADDR32)];
    // renamer_port.pmpaddr_rdata[33] = get_read_mask(PMPADDR33) & csr_regs[internal_idx(PMPADDR33)];
    // renamer_port.pmpaddr_rdata[34] = get_read_mask(PMPADDR34) & csr_regs[internal_idx(PMPADDR34)];
    // renamer_port.pmpaddr_rdata[35] = get_read_mask(PMPADDR35) & csr_regs[internal_idx(PMPADDR35)];
    // renamer_port.pmpaddr_rdata[36] = get_read_mask(PMPADDR36) & csr_regs[internal_idx(PMPADDR36)];
    // renamer_port.pmpaddr_rdata[37] = get_read_mask(PMPADDR37) & csr_regs[internal_idx(PMPADDR37)];
    // renamer_port.pmpaddr_rdata[38] = get_read_mask(PMPADDR38) & csr_regs[internal_idx(PMPADDR38)];
    // renamer_port.pmpaddr_rdata[39] = get_read_mask(PMPADDR39) & csr_regs[internal_idx(PMPADDR39)];
    // renamer_port.pmpaddr_rdata[40] = get_read_mask(PMPADDR40) & csr_regs[internal_idx(PMPADDR40)];
    // renamer_port.pmpaddr_rdata[41] = get_read_mask(PMPADDR41) & csr_regs[internal_idx(PMPADDR41)];
    // renamer_port.pmpaddr_rdata[42] = get_read_mask(PMPADDR42) & csr_regs[internal_idx(PMPADDR42)];
    // renamer_port.pmpaddr_rdata[43] = get_read_mask(PMPADDR43) & csr_regs[internal_idx(PMPADDR43)];
    // renamer_port.pmpaddr_rdata[44] = get_read_mask(PMPADDR44) & csr_regs[internal_idx(PMPADDR44)];
    // renamer_port.pmpaddr_rdata[45] = get_read_mask(PMPADDR45) & csr_regs[internal_idx(PMPADDR45)];
    // renamer_port.pmpaddr_rdata[46] = get_read_mask(PMPADDR46) & csr_regs[internal_idx(PMPADDR46)];
    // renamer_port.pmpaddr_rdata[47] = get_read_mask(PMPADDR47) & csr_regs[internal_idx(PMPADDR47)];
    // renamer_port.pmpaddr_rdata[48] = get_read_mask(PMPADDR48) & csr_regs[internal_idx(PMPADDR48)];
    // renamer_port.pmpaddr_rdata[49] = get_read_mask(PMPADDR49) & csr_regs[internal_idx(PMPADDR49)];
    // renamer_port.pmpaddr_rdata[50] = get_read_mask(PMPADDR50) & csr_regs[internal_idx(PMPADDR50)];
    // renamer_port.pmpaddr_rdata[51] = get_read_mask(PMPADDR51) & csr_regs[internal_idx(PMPADDR51)];
    // renamer_port.pmpaddr_rdata[52] = get_read_mask(PMPADDR52) & csr_regs[internal_idx(PMPADDR52)];
    // renamer_port.pmpaddr_rdata[53] = get_read_mask(PMPADDR53) & csr_regs[internal_idx(PMPADDR53)];
    // renamer_port.pmpaddr_rdata[54] = get_read_mask(PMPADDR54) & csr_regs[internal_idx(PMPADDR54)];
    // renamer_port.pmpaddr_rdata[55] = get_read_mask(PMPADDR55) & csr_regs[internal_idx(PMPADDR55)];
    // renamer_port.pmpaddr_rdata[56] = get_read_mask(PMPADDR56) & csr_regs[internal_idx(PMPADDR56)];
    // renamer_port.pmpaddr_rdata[57] = get_read_mask(PMPADDR57) & csr_regs[internal_idx(PMPADDR57)];
    // renamer_port.pmpaddr_rdata[58] = get_read_mask(PMPADDR58) & csr_regs[internal_idx(PMPADDR58)];
    // renamer_port.pmpaddr_rdata[59] = get_read_mask(PMPADDR59) & csr_regs[internal_idx(PMPADDR59)];
    // renamer_port.pmpaddr_rdata[60] = get_read_mask(PMPADDR60) & csr_regs[internal_idx(PMPADDR60)];
    // renamer_port.pmpaddr_rdata[61] = get_read_mask(PMPADDR61) & csr_regs[internal_idx(PMPADDR61)];
    // renamer_port.pmpaddr_rdata[62] = get_read_mask(PMPADDR62) & csr_regs[internal_idx(PMPADDR62)];
    // renamer_port.pmpaddr_rdata[63] = get_read_mask(PMPADDR63) & csr_regs[internal_idx(PMPADDR63)];


    // PLIC

    // CLINT
    clint_port.time_rdata = get_read_mask(TIME) & csr_regs[internal_idx(TIME)];
    clint_port.mcountinhibit_rdata = get_read_mask(MCOUNTINHIBIT) &
        csr_regs[internal_idx(MCOUNTINHIBIT)];
    clint_port.stimecmp_rdata = get_read_mask(STIMECMP) & csr_regs[internal_idx(STIMECMP)];
    clint_port.menvcfg_rdata = get_read_mask(MENVCFG) & csr_regs[internal_idx(MENVCFG)];

  end

  always_ff @(posedge clock) begin
    if (reset) begin
      // 初期化.
      csr_regs_raw <= csr_regs_init;
    end else begin
      // renamerからの書き込み.
      if (renamer_port.medeleg_w.en) begin
        csr_regs_raw[internal_idx(MEDELEG)] <= renamer_port.medeleg_w.data;
      end
      if (renamer_port.mstatus_w.en) begin
        csr_regs_raw[internal_idx(MSTATUS)] <= renamer_port.mstatus_w.data;
      end
      if (renamer_port.mepc_w.en) begin
        csr_regs_raw[internal_idx(MEPC)] <= renamer_port.mepc_w.data;
      end
      if (renamer_port.mtval_w.en) begin
        csr_regs_raw[internal_idx(MTVAL)] <= renamer_port.mtval_w.data;
      end
      if (renamer_port.mcause_w.en) begin
        csr_regs_raw[internal_idx(MCAUSE)] <= renamer_port.mcause_w.data;
      end
      if (renamer_port.sstatus_w.en) begin
        csr_regs_raw[internal_idx(SSTATUS)] <= renamer_port.sstatus_w.data;
      end
      if (renamer_port.sepc_w.en) begin
        csr_regs_raw[internal_idx(SEPC)] <= renamer_port.sepc_w.data;
      end
      if (renamer_port.stval_w.en) begin
        csr_regs_raw[internal_idx(STVAL)] <= renamer_port.stval_w.data;
      end
      if (renamer_port.scause_w.en) begin
        csr_regs_raw[internal_idx(SCAUSE)] <= renamer_port.scause_w.data;
      end
      if (renamer_port.minstret_w.en) begin
        csr_regs_raw[internal_idx(MINSTRET)] <= renamer_port.minstret_w.data;
      end

      // clintからの書き込み
      if (clint_port.time_w.en) begin
        csr_regs_raw[internal_idx(TIME)] <= clint_port.time_w.data;
      end
      // [2026-12-12] STIPはmenvcfg.STCE=1(Sstc有効)のときだけstimecmpとの比較で決まる.
      // STCE=0のときはM-modeのソフト(OpenSBI)がmipに書く値を保つ.
      if (clint_port.menvcfg_rdata.as_menvcfg.STCE) begin
        csr_regs_raw[internal_idx(MIP)].as_mip.STIP <= clint_port.mip_stip;
      end
      csr_regs_raw[internal_idx(MIP)].as_mip.MTIP <= clint_port.mip_mtip;
      csr_regs_raw[internal_idx(MIP)].as_mip.MSIP <= clint_port.mip_msip;

      // plicからの書き込み
      csr_regs_raw[internal_idx(MIP)].as_mip.MEIP <= plic_port.mip_meip;
      csr_regs_raw[internal_idx(MIP)].as_mip.SEIP <= plic_port.mip_seip;

      // csrunit からの書き込み.
      if (csru_port.write_req.valid) begin
        csr_regs_raw[internal_idx(csru_port.write_req.csr_name)] <= new_masked_csr_val;
      end

      // [2026-12-09] コミットした浮動小数点命令の例外フラグをfflagsへORする.
      // CSR命令の書き込みはそのCSR命令のコミット時に行われ,CSR命令は必ず先頭(スロット0)でコミットするので,
      // 同じサイクルにコミットした浮動小数点命令はCSR命令より新しい. よってCSR命令が書いた値にORする.
      if (HAS_FPU && renamer_port.fflags_accrue != 0) begin
        csr_regs_raw[internal_idx(FCSR)][4:0] <=
            ((csru_port.write_req.valid && is_fp_csr(csru_port.write_req.csr_name)) ?
                 new_masked_csr_val[4:0] : csr_regs[internal_idx(FCSR)][4:0]) | renamer_port.fflags_accrue;
      end
      // [2026-12-09] 浮動小数点の状態を変えたらmstatus.FSをDirtyにする.
      // (他のmstatusの書き込みの後に書くので,FSのビットだけこちらが優先される)
      if (HAS_FPU && (renamer_port.fs_set_dirty ||
                      (csru_port.write_req.valid && is_fp_csr(csru_port.write_req.csr_name)))) begin
        csr_regs_raw[internal_idx(MSTATUS)].as_mstatus.FS <= 2'b11;
      end


      // cycleの更新.
      begin
        if (!cycle_inhibited) begin
          csr_regs_raw[internal_idx(MCYCLE)] <= csr_regs[internal_idx(MCYCLE)] + 1;
        end
      end


    end
  end


  // -------------------
  // FOR DEBUG
  // -------------------
  /*   csr_reg_u csr_regs_prev[256];
  always_ff @(posedge clock) begin
    if (reset) begin
      csr_regs_prev <= '{default: 0};
    end else begin
      csr_regs_prev <= csr_regs;
    end
  end

  int fp;
  initial begin
    fp = $fopen("./log/csrrflog.txt");
  end
  always_ff @(posedge clock) begin
`ifdef CSRRFLOG_EN
    // if (csr_regs[internal_idx(MIP)]) begin
    //   $fdisplay(fp, "%b %b %b %b", csr_regs[internal_idx(MIE)][9], csr_regs[internal_idx(MIP)][9],csr_regs[internal_idx(SIE)][9], csr_regs[internal_idx(SIP)][9]);
    //   $fdisplay(fp, "%b", csr_regs[internal_idx(MIP)][10]);
    //   $fdisplay(fp, "%b", csr_regs[internal_idx(SIE)][10]);
    //   $fdisplay(fp, "%b", csr_regs[internal_idx(SIP)][10]);
    //   $fdisplay(fp, "");
    // end
    if (csr_regs[internal_idx(
            MIP
        )].as_mip.SEIP && !csr_regs_prev[internal_idx(
            MIP
        )].as_mip.SEIP) begin
      $display(
          "[LOG][CSRRF.sv] mip.seip up. MIE:%016b, SIE:%016b, MIDELEG:%016b, mstatus.mie is %b, mstatus.sie is %b",
          csr_regs[internal_idx(MIE)][15:0], csr_regs[internal_idx(SIE)][15:0],
          csr_regs[internal_idx(MIDELEG)][15:0], csr_regs[internal_idx(MSTATUS)].as_mstatus.MIE,
          csr_regs[internal_idx(MSTATUS)].as_mstatus.SIE);
    end
    if (!csr_regs[internal_idx(
            MIP
        )].as_mip.SEIP && csr_regs_prev[internal_idx(
            MIP
        )].as_mip.SEIP) begin
      $display(
          "[LOG][CSRRF.sv] mip.seip down. MIE:%016b, SIE:%016b, MIDELEG:%016b, mstatus.mie is %b, mstatus.sie is %b",
          csr_regs[internal_idx(MIE)][15:0], csr_regs[internal_idx(SIE)][15:0],
          csr_regs[internal_idx(MIDELEG)][15:0], csr_regs[internal_idx(MSTATUS)].as_mstatus.MIE,
          csr_regs[internal_idx(MSTATUS)].as_mstatus.SIE);
    end
`endif
  end

  logic [XLEN-1:0] mtvec_val;
  assign mtvec_val = csr_regs[internal_idx(MTVEC)];
  logic [XLEN-1:0] mstatus_val;
  assign mstatus_val = csr_regs[internal_idx(MSTATUS)];
  logic [XLEN-1:0] mscratch_val;
  assign mscratch_val = csr_regs[internal_idx(MSCRATCH)];

 */

  always_comb begin
    mcycle   = get_read_mask(MCYCLE) & csr_regs[internal_idx(MCYCLE)];
    minstret = get_read_mask(MINSTRET) & csr_regs[internal_idx(MINSTRET)];
  end

  // always_ff @(posedge clock) begin
  //   if (!reset) begin
  //     if (csr_regs[internal_idx(
  //             MCYCLE
  //         )] != 0 && csr_regs[internal_idx(
  //             MCYCLE
  //         )] % 1000_0000 == 0) begin
  //       $display("[LOG][CSRRF.sv] IPC:%f", real'(csr_regs[internal_idx(MINSTRET
  //                )]) / real'(csr_regs[internal_idx(MCYCLE)]));
  //     end
  //   end
  // end

endmodule

