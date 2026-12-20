`timescale 1ns/1ps
`include "HART_DEFS.svh"
// PS のトグル転送、FIFO の空き待ち、MMIO 読み出し、IRQ をまとめて確認する。
module UsbHidTest;
  import HART_DEFS::*;
  bit clock, reset = 1, toggle;
  always #5 clock = !clock;
  logic [31:0] data;
  logic ack, irq;
  device_req_t req;
  device_res_t res;
  UartHidDevice #(.FIFO_DEPTH(2)) dut (
      .clock, .reset, .in_data('0), .in_valid(1'b0), .in_ready(),
      .out_data(), .out_valid(), .out_ready(1'b1),
      .usb_data(data), .usb_toggle(toggle), .usb_ack(ack),
      .req_in(req), .res_out(res), .irq);

  task automatic push(input logic [31:0] word);
    data = word;
    #3 toggle = !toggle;
    do @(negedge clock); while (toggle != ack);
  endtask

  task automatic pop(input logic [31:0] addr, input logic [31:0] word);
    req = '0;
    req.valid = 1;
    req.paddr = addr;
    @(negedge clock);
    req = '0;
    if (!res.valid || res.data[31:0] != word) $fatal(1, "bad event %h", res.data);
  endtask

  initial begin
    req = '0;
    repeat (6) @(negedge clock);
    reset = 0;
    req.valid = 1;
    req.is_write = 1;
    req.paddr = 32'h10003004;
    req.data = 3;
    @(negedge clock);
    req = '0;
    push(32'h0001001e); // A down
    if (!irq) $fatal(1, "missing keyboard IRQ");
    push(32'h0000001e); // A up
    push(32'h8100ff0a); // 左ボタン、dx=10、dy=-1
    data = 32'h00010030;
    #3 toggle = !toggle;
    repeat (8) @(negedge clock);
    if (ack == toggle) $fatal(1, "accepted into full FIFO");
    pop(32'h10003008, 32'h8001001e);
    @(negedge clock);
    if (ack != toggle) $fatal(1, "did not resume");
    pop(32'h10003008, 32'h8000001e);
    pop(32'h10003008, 32'h80010030);
    if (!irq) $fatal(1, "missing mouse IRQ");
    pop(32'h1000300c, 32'h8100ff0a);
    if (irq) $fatal(1, "stuck IRQ");
    $display("UsbHidTest PASS");
    $finish;
  end
  initial #3000 $fatal(1, "USB timeout");
endmodule
