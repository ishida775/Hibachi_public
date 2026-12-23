`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module IssueWakeupTest #(parameter bit OLDEST = 1);
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  logic clock, reset, stall_out, stall_in_from_div, wake;
  vuop_front_t op_in[NUM_OF_FETCH], op_out_ari[NUM_OF_ARI_ISSUE],
               op_out_div[NUM_OF_DIV_ISSUE], op_out_ld[NUM_OF_LD_ISSUE],
               op_out_st_amo[NUM_OF_ST_AMO_ISSUE], op_out_csr[NUM_OF_CSR_ISSUE];
  feedback_rd_t mul_early_wakeup[NUM_OF_DIV_ISSUE];
  logic [$clog2(NUM_OF_PHYREGS)-1:0] dest;
  assign mul_early_wakeup[0] = '{valid: wake, rd: dest};
  IntIssueQueue #(.OLDEST_FIRST(OLDEST)) dut (
    .feedback('{default:'0}), .ld_early_wakeup('{default:'0}),
    .ld_speculative_feedback_valid(1'b0), .ld_speculative_feedback_al_idx('0),
    .al_rp('0), .flush_in(1'b0), .br_update('0),
    .stall_in_from_ldst(1'b0), .stall_in_from_csr(1'b0), .*
  );

  task automatic tick;
    #1 clock = 1;
    #1 clock = 0;
    #1;
  endtask

  int phase;
  always_comb begin
    op_in = '{default:'0};
    // 全バンクの先頭を停止中の乗算で埋める.
    if (phase == 1) foreach (op_in[i]) begin
      op_in[i].valid = 1;
      op_in[i].opcode = MUL;
      op_in[i].al_idx = AL_IDX_WIDTH'(i);
      op_in[i].rd_exist = 1;
      op_in[i].rd = $bits(op_in[i].rd)'(5+i);
    end
    if (phase == 2) begin
      op_in[0].valid = 1;
      op_in[0].opcode = ADD;
      op_in[0].al_idx = AL_IDX_WIDTH'(NUM_OF_FETCH);
    end
    if (phase == 3) begin
      op_in[0].valid = 1;
      op_in[0].opcode = ADD;
      op_in[0].rs1_exist = 1;
      op_in[0].rs1 = dest;
      op_in[0].al_idx = AL_IDX_WIDTH'(NUM_OF_FETCH+1);
    end
  end

  initial begin
    clock = 0;
    reset = 1;
    stall_in_from_div = 1;
    wake = 0;
    phase = 0;
    tick();
    reset = 0;
    phase = 1;
    tick();
    phase = 2;
    tick();
    phase = 0;
    tick();
    if (!op_out_ari[0].valid || op_out_ari[0].opcode != ADD || op_out_div[0].valid)
      $fatal(1, "independent ADD blocked");
    stall_in_from_div = 0;
    tick();
    if (!op_out_div[0].valid) $fatal(1, "MUL did not resume");
    stall_in_from_div = 1;
    dest = op_out_div[0].rd;
    phase = 3;
    tick();
    phase = 0;
    tick();
    if (op_out_ari[0].valid) $fatal(1, "dependent ADD issued before wakeup");
    wake = 1;
    tick();
    if (op_out_ari[0].valid) $fatal(1, "dependent ADD issued too soon");
    wake = 0;
    tick();
    if (!op_out_ari[0].valid || op_out_ari[0].rs1 != dest) $fatal(1, "missed wakeup");
    $display("IssueWakeupTest PASS oldest=%b", OLDEST);
    $finish;
  end
endmodule
