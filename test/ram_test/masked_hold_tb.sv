`timescale 1ns/1ps
module masked_hold_tb;
  logic clock = 0;
  always #5 clock = ~clock;
  logic r_en = 0, w_en = 0;
  logic [1:0] r_idx = 0, w_idx = 0, mask = 0;
  logic [15:0] data_in = 0, data_out;
  logic [15:0] model[4];
  logic [15:0] expected;
  int unsigned rng = 32'h87654321;
  function automatic int unsigned random_word();
    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
    return rng;
  endfunction
  ram_1r1w_masked #(.RAM_WIDTH(16), .RAM_DEPTH(4)) dut (
    .clock(clock), .r_en(r_en), .r_ram_idx(r_idx), .r_data(data_out),
    .w_en(w_en), .w_ram_idx(w_idx), .w_data(data_in), .w_mask(mask));
  task automatic tick();
    @(posedge clock);
    for (int b = 0; b < 2; b++)
      if (w_en && mask[b]) model[w_idx][8*b+:8] = data_in[8*b+:8];
    if (r_en) expected = model[r_idx];
    #1;
    if (data_out !== expected)
      $fatal(1, "masked got=%h expected=%h", data_out, expected);
    @(negedge clock);
  endtask
  initial begin
    @(negedge clock);
    for (int a = 0; a < 4; a++) begin
      r_en = 1; w_en = 1; r_idx = 2'(a); w_idx = 2'(a);
      mask = 3; data_in = 16'h1234; tick();
    end
    // A partial write collision must remain visible during idle cycles.
    mask = 1; data_in = 16'hABCD; tick();
    r_en = 0; w_en = 0; tick(); tick();
    for (int n = 0; n < 10000; n++) begin
      r_en = 1'(random_word()); w_en = 1'(random_word());
      r_idx = 2'(random_word()); w_idx = 2'(random_word());
      mask = 2'(random_word()); data_in = 16'(random_word()); tick();
    end
    $display("PASS masked checks=10007");
    $finish;
  end
endmodule
