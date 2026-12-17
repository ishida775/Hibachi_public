`timescale 1ns/1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
module tage_tb;
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset = 1, stall_in = 0, flush_in = 0;
  program_counter_t pc[NUM_OF_FETCH];
  is_taken_feedback_to_pred_t feedback[NUM_OF_GRADUATE];
  logic [NUM_OF_FETCH-1:0] pred;
  Predictor dut (.clock(clock), .reset(reset), .pc_in_cur(pc),
      .pred_taken(pred), .feedback(feedback), .stall_in(stall_in), .flush_in(flush_in));
  task automatic tick;
    @(posedge clock); #1;
    @(negedge clock);
  endtask
  task automatic train(input logic taken, input int cycles);
    feedback = '{default: '0};
    feedback[0] = '{valid: 1, op_addr: VADDR_WIDTH'('h80000000), taken: taken};
    repeat (cycles) tick();
    feedback = '{default: '0};
    repeat (3) tick();
  endtask
  task automatic restore_history;
    // A different physical bank leaves the tested bank's counters untouched.
    feedback = '{default: '0};
    feedback[0] = '{valid: 1, op_addr: VADDR_WIDTH'('h80000004), taken: 0};
    repeat (32) tick();
    feedback = '{default: '0};
    repeat (3) tick();
  endtask
  initial begin
    pc = '{default: '0};
    feedback = '{default: '0};
    tick(); reset = 0;
    repeat (512) tick();
    assert (dut.initialized) else $fatal(1, "RAM scrub did not finish");
    for (int s = 0; s < NUM_OF_FETCH; s++)
      pc[s] = '{valid: 1, vaddr: VADDR_WIDTH'('h80000000)+VADDR_WIDTH'(4*s), fetch_id: 0};
    tick();
    assert (pred == 0) else $fatal(1, "cold prediction must be not taken");
    train(1, 80);
    assert (pred[0]) else $fatal(1, "taken training failed");
    assert (dut.base_rdata[0][0] == 3) else $fatal(1, "counter forwarding/saturation failed");
    train(0, 80);
    assert (!pred[0]) else $fatal(1, "not-taken training failed");
    assert (dut.base_rdata[0][0] == 0) else $fatal(1, "counter decrement/saturation failed");

    if (NUM_OF_FETCH >= 2) begin
      reset = 1; tick(); reset = 0;
      repeat (512) tick();
      train(0, 4);
      // Force base/tagged disagreement through real feedback. A weak taken
      // allocation must override a still-not-taken base counter at history zero.
      train(1, 1); restore_history();
      assert (pred[0] && !dut.base_rdata[0][0][1]) else $fatal(1, "tagged override/allocation failed");
      pc[0].vaddr = VADDR_WIDTH'('h80000000) + VADDR_WIDTH'(512*4*NUM_OF_FETCH);
      tick();
      assert (!pred[0]) else $fatal(1, "tag mismatch must fall back to base");
      pc[0].vaddr = VADDR_WIDTH'('h80000000); tick();
      assert (pred[0]) else $fatal(1, "tag hit lost");
      train(0, 1); restore_history(); // allocate history-8 table
      train(1, 1); restore_history(); // allocate history-16 table
      assert (pred[0]) else $fatal(1, "longer-history allocation failed");
      train(0, 1); restore_history(); // allocate history-32 table
      assert (dut.tagged_rdata[0][0][3].valid) else $fatal(1, "longest table was not allocated");
      assert (dut.tagged_rdata[0][0][1].ctr[2] && !pred[0])
          else $fatal(1, "longest hit must override shorter taken provider");
    end

    // Two retired branches in the same bank: retain both outcomes in order.
    if (NUM_OF_GRADUATE >= 2) begin
      feedback[0] = '{valid: 1, op_addr: VADDR_WIDTH'('h80000000), taken: 1};
      feedback[1] = '{valid: 1, op_addr: VADDR_WIDTH'('h80000000)+VADDR_WIDTH'(4*NUM_OF_FETCH), taken: 0};
      tick(); feedback = '{default: '0};
      assert (dut.history[1:0] == 2'b10) else $fatal(1, "retirement history ordering failed");
    end

    // Bank-to-slot mapping must also work for an unaligned fetch group.
    for (int s = 0; s < NUM_OF_FETCH; s++)
      pc[s].vaddr = VADDR_WIDTH'('h80000004)+VADDR_WIDTH'(4*s);
    tick();
    for (int s = 0; s < NUM_OF_FETCH; s++)
      assert (dut.slot_bank_q[s] == dut.bank_of(pc[s].vaddr)) else $fatal(1, "slot mapping failed");
    stall_in = 1;
    tick();
    assert (dut.pending && dut.query_valid_q == 0) else $fatal(1, "stall capture failed");
    pc = '{default: '0};
    repeat (3) tick();
    stall_in = 0;
    tick();
    assert (&dut.query_valid_q) else $fatal(1, "stall replay failed");
    flush_in = 1;
    tick();
    assert (dut.query_valid_q == 0 && !dut.pending) else $fatal(1, "flush failed");
    flush_in = 0;
    reset = 1; tick(); reset = 0;
    repeat (512) tick();
    assert (dut.history == 0 && dut.initialized) else $fatal(1, "reset/reinitialization failed");
    pc[0] = '{valid: 1, vaddr: VADDR_WIDTH'('h80000000), fetch_id: 0};
    tick();
    assert (!pred[0]) else $fatal(1, "reset did not clear learned state");
    $display("PASS: TAGE cold start, training, forwarding, history, banking, stall, flush, reset");
    $finish;
  end
endmodule
