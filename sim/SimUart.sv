`timescale 1ns / 1ps
// Host console. A pending input byte owns the half-duplex bus for one transfer.
module SimUart (
    input logic clock, reset,
    output logic [7:0] rx_data,
    output logic rx_valid,
    input logic rx_ready,
    input logic [7:0] tx_data,
    input logic tx_valid,
    output logic tx_ready
);
  import "DPI-C" function void print_char_verilator(input int ch);
  import "DPI-C" function int scan_char_verilator();
  logic [9:0] poll_count;
  assign tx_ready = !rx_valid;
  always_ff @(posedge clock) begin
    if (reset) begin
      poll_count <= 0;
      rx_valid <= 0;
      rx_data <= 0;
    end else begin
      if (tx_valid && tx_ready) print_char_verilator(32'(tx_data));
      if (rx_valid && rx_ready) rx_valid <= 0;
      poll_count <= poll_count == 999 ? 0 : poll_count + 1'b1;
      if (poll_count == 0 && !rx_valid && rx_ready) begin
        automatic int ch = scan_char_verilator();
        if (ch >= 0) begin
          rx_data <= ch[7:0];
          rx_valid <= 1;
        end
      end
    end
  end
endmodule
