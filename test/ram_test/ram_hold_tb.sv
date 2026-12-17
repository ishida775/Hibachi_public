`timescale 1ns/1ps
module ram_hold_tb #(parameter bit USE_BRAM = 1);
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset = 1;
  logic [0:0] r_en;
  logic [0:0][1:0] r_idx;
  logic [0:1] w_en;
  logic [0:1][1:0] w_idx;
  logic [0:1][7:0] w_data;
  logic [7:0] q[1];
  LVTRAM #(.RAM_WIDTH(8), .RAM_DEPTH(4), .NUM_OF_READ_PORT(1),
           .NUM_OF_WRITE_PORT(2), .IS_BRAM(USE_BRAM)) dut (
    .clock(clock), .reset(reset), .r_en('{r_en[0]}), .r_ram_idx('{r_idx[0]}),
    .r_data(q), .w_en('{w_en[0], w_en[1]}), .w_ram_idx('{w_idx[0], w_idx[1]}),
    .w_data('{w_data[0], w_data[1]}));

  byte unsigned model[4];
  byte unsigned expected;
  int scenario;
  int checks = 0;
  int errors = 0;
  int unsigned rng = 32'h12345678;
  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  task automatic tick();
    @(posedge clock);
    for (int p = 0; p < 2; p++)
      if (w_en[p]) model[w_idx[p]] = w_data[p];
    if (r_en[0]) expected = model[r_idx[0]];
    #1;
    if (!reset) begin
      checks++;
      if (q[0] !== expected) begin
        if (errors < 5) $display("mismatch check=%0d got=%h expected=%h", checks, q[0], expected);
        errors++;
      end
    end
    @(negedge clock);
  endtask
  initial begin
    if (!$value$plusargs("scenario=%d", scenario)) scenario = 0;
    r_en = '{0}; r_idx = '{0};
    w_en = '{0, 0}; w_idx = '{0, 0}; w_data = '{0, 0};
    tick(); reset = 0;
    // Initialize all locations, independently of power-on RAM contents.
    for (int a = 0; a < 4; a++) begin
      w_en = '{1, 0}; w_idx[0] = 2'(a); w_data[0] = 8'(a + 16);
      r_en[0] = 1; r_idx[0] = 2'(a); tick();
    end
    w_en = '{0, 0}; r_idx[0] = 0; tick();
    case (scenario)
      0: begin // Read/write collision followed by an idle read port.
        w_en = '{1, 0}; w_idx[0] = 0; w_data[0] = 8'hA5; tick();
        w_en = '{0, 0}; r_en[0] = 0; tick(); tick();
      end
      1: begin // Disabled address changes must not select another RAM bank.
        w_en = '{0, 1}; w_idx[1] = 1; w_data[1] = 8'hB6; tick();
        w_en = '{0, 0}; r_en[0] = 0; r_idx[0] = 1; tick();
      end
      2: begin // Writes to a held address must not change the selected bank.
        r_en[0] = 0; w_en = '{0, 1}; w_idx[1] = 0; w_data[1] = 8'hC7;
        tick(); w_en = '{0, 0}; tick();
      end
      3: begin
        for (int n = 0; n < 10000; n++) begin
          r_en[0] = 1'(random_word()); r_idx[0] = 2'(random_word());
          for (int p = 0; p < 2; p++) begin
            w_en[p] = 1'(random_word()); w_idx[p] = 2'(random_word());
            w_data[p] = 8'(random_word());
          end
          tick();
        end
      end
    endcase
    if (errors != 0) $fatal(1, "FAIL scenario=%0d errors=%0d/%0d", scenario, errors, checks);
    $display("PASS scenario=%0d checks=%0d", scenario, checks);
    $finish;
  end
endmodule
