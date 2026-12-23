`timescale 1ns / 1ps
`include "HART_DEFS.svh"
`include "COMMON_PARAMS.svh"

module MultiplierTest;
  import HART_DEFS::*;
  import COMMON_PARAMS::*;
  logic clock, reset, flush_in, stall_out;
  vuop_back_t op_in;
  vuop_result_t op_out;
  feedback_rd_t early_wakeup;
  br_update_t br_update;
  Multiplier dut (.*);

  task automatic tick;
    #1 clock = 1;
    #1 clock = 0;
    #1;
  endtask

  task automatic check(input opcode_t op, input logic [63:0] a, b, input int cancel = 0);
    logic [127:0] x, y, product;
    logic [63:0] expected;
    int steps;
    x = { {64{a[63] && (op inside {MULH, MULHSU})}}, a };
    y = { {64{b[63] && op == MULH}}, b };
    product = x * y;
    expected = op == MULW ? 64'($signed(product[31:0])) :
               op == MUL ? product[63:0] : product[127:64];
    steps = 4;
    if (op == MULW) steps = b[31:16] == 0 ? 1 : 2;
    if (op == MUL) steps = b[63:16] == 0 ? 1 : b[63:32] == 0 ? 2 : b[63:48] == 0 ? 3 : 4;
    op_in = '0;
    op_in.valid = 1;
    op_in.opcode = op;
    op_in.rd_exist = 1;
    op_in.rd = 5;
    op_in.br_mask = 1;
    op_in.rs1_val = a;
    op_in.rs2_val = b;
    tick();
    op_in.valid = 0;
    for (int i = 1; i <= steps; i++) begin
      if (i == steps) begin
        flush_in = cancel == 1;
        br_update.kill_mask[0] = cancel == 2;
      end
      #1;
      if (!stall_out || op_out.valid || early_wakeup.valid != (i == steps && cancel == 0) ||
          (early_wakeup.valid && early_wakeup.rd != 5)) $fatal(1, "wakeup step %d/%d", i, steps);
      tick();
    end
    flush_in = 0;
    br_update = '0;
    #1;
    if (stall_out || early_wakeup.valid || op_out.valid != (cancel == 0) ||
        (op_out.valid && op_out.rd_val !== expected))
      $fatal(1, "%s %h * %h got %h expected %h", op.name(), a, b, op_out.rd_val, expected);
    tick();
    if (op_out.valid || early_wakeup.valid) $fatal(1, "duplicate result");
  endtask

  initial begin
    logic [63:0] a, b;
    clock = 0;
    reset = 1;
    flush_in = 0;
    br_update = '0;
    op_in = '0;
    tick();
    reset = 0;
    check(MUL, '1, 0);
    check(MULW, '1, 64'hffff_ffff_0000_0001);
    check(MUL, 5, 7, 1);
    check(MULH, '1, '1, 2);
    for (int i = 0; i < 1000; i++) begin
      a = {$urandom, $urandom};
      b = {$urandom, $urandom};
      check(MUL, a, b >> (16 * (i % 4)));
      check(MULW, a, i[0] ? b : b & 64'hffff_ffff_0000_ffff);
      check(MULH, a, b);
      check(MULHU, a, b);
      check(MULHSU, a, b);
    end
    $display("MultiplierTest PASS");
    $finish;
  end
endmodule
