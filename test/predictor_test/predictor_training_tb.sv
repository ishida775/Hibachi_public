`timescale 1ns/1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"
module predictor_training_tb;
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  logic clock=0;
  always #5 clock=~clock;
  logic reset=1,stall_in=0,flush_in=0,flush_full=0;
  program_counter_t pc[NUM_OF_FETCH];
  is_taken_feedback_to_pred_t feedback[NUM_OF_GRADUATE];
  logic [NUM_OF_FETCH-1:0] pred;
  ghist_t pred_ghist;
  ghist_restore_t ghist_restore='0;
  addr_with_valid_t ubtb_push='0;
  Predictor #(.BASE_ENTRIES(16),.TAGGED_ENTRIES(8)) dut(
    .clock,.reset,.pc_in_cur(pc),.pred_taken(pred),.pred_ghist,
    .ghist_restore,.flush_full,.ubtb_push,.feedback,.stall_in,.flush_in);
  task automatic tick;
    @(posedge clock);#1;@(negedge clock);
  endtask
  task automatic query(input int row);
    for(int b=0;b<NUM_OF_FETCH;b++)
      pc[b]='{valid:1,vaddr:VADDR_WIDTH'('h80000000+4*NUM_OF_FETCH*row+4*b),fetch_id:0};
  endtask
  task automatic clear_feedback;
    feedback='{default:'0};
  endtask
  task automatic train_one(input logic taken,input int n);
    clear_feedback();feedback[0].valid=1;feedback[0].op_addr=VADDR_WIDTH'('h80000000);feedback[0].taken=taken;
    repeat(n)begin
      tick();
      if(dut.trainq_num!=0)assert(dut.train_issue)else $fatal(1,"fetch starved training");
    end
    clear_feedback();repeat(4)tick();
  endtask
  initial begin
    pc='{default:'0};clear_feedback();tick();reset=0;repeat(16)tick();
    assert(dut.initialized)else $fatal(1,"initialization");
    query(0);tick();assert(pred=='0)else $fatal(1,"cold prediction");
    train_one(1,64);
    assert(pred[0]&&dut.base_rdata[0]==3)else $fatal(1,"continuous-fetch taken training");
    assert(dut.base_rdata==dut.base_train_rdata)else $fatal(1,"read copies diverged");
    query(1);tick();assert(pred=='0)else $fatal(1,"untrained row changed");
    train_one(0,64);
    assert(pred=='0&&dut.base_rdata[0]==1)else $fatal(1,"training damaged prediction row");
    query(0);tick();assert(!pred[0]&&dut.base_rdata[0]==0)else $fatal(1,"independent train row");
    // Back-to-back updates to different slots of one RAM row must all survive.
    repeat(16)begin
      clear_feedback();
      for(int b=0;b<NUM_OF_FETCH;b++)begin
        feedback[b].valid=1;feedback[b].op_addr=VADDR_WIDTH'('h80000000+4*b);feedback[b].taken=(b%2)==0;
      end
      tick();clear_feedback();repeat(6)tick();
    end
    for(int b=0;b<NUM_OF_FETCH;b++)begin
      assert(dut.base_rdata[b]==((b%2)==0?2'd3:2'd0))else $fatal(1,"same-row slot update lost");
      assert(pred[b]==((b%2)==0))else $fatal(1,"trained slot prediction");
    end
    stall_in=1;tick();assert(dut.pending&&dut.query_valid_q=='0)else $fatal(1,"stall capture");
    query(1);repeat(2)tick();stall_in=0;tick();
    assert(&dut.query_valid_q)else $fatal(1,"pending replay");
    for(int b=0;b<NUM_OF_FETCH;b++)assert(pred[b]==((b%2)==0))else $fatal(1,"replayed row changed");
    tick();assert(pred=='0)else $fatal(1,"next row corrupted");
    flush_in=1;tick();assert(dut.query_valid_q=='0&&!dut.pending)else $fatal(1,"flush");flush_in=0;
    reset=1;tick();reset=0;repeat(16)tick();query(0);tick();
    assert(pred=='0)else $fatal(1,"reset scrub");
    $display("PASS predictor: concurrent prediction/training, row forwarding, slot preservation, stall/flush/reset");
    $finish;
  end
endmodule
