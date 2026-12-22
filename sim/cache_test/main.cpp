#include "Vsoc_top.h"
#include <array>
#include <fstream>
#include <stdexcept>

static void check(bool ok, const char *message) {
    if (!ok) throw std::runtime_error(message);
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vsoc_top dut;
    unsigned clocks = 0;
    auto tick = [&]() {
        dut.clk_in = 0;
        dut.eval();
        dut.clk_in = 1;
        dut.eval();
        clocks = dut.rstn_in ? clocks + 1 : 0;
        check(dut.obs_out == ((clocks >> 15) & 1), "clock divider");
        check(!dut.data_out_valid, "unexpected external transfer");
    };
    dut.data_in = dut.data_in_first = dut.data_in_valid = dut.data_clk_in = 0;
    dut.rstn_in = dut.cpu_rstn_in = dut.ext_mem_mode_in = 0;
    dut.ext_mem_en_in = dut.ext_we_in = dut.ext_addr_in = dut.ext_wdata_in = 0;
    tick();
    tick();
    dut.rstn_in = dut.ext_mem_mode_in = 1;
    auto write = [&](unsigned addr, unsigned value) {
        dut.ext_mem_en_in = dut.ext_we_in = 1;
        dut.ext_addr_in = addr;
        dut.ext_wdata_in = value;
        tick();
    };
    auto read = [&](unsigned addr) {
        dut.ext_we_in = 0;
        dut.ext_mem_en_in = 1;
        dut.ext_addr_in = addr;
        tick();
        dut.ext_mem_en_in = 0;
        // Input register, SRAM read, output register: valid after 3 edges.
        tick();
        check(!dut.ext_rdata_out_valid, "early host response");
        tick();
        check(dut.ext_rdata_out_valid, "missing host response");
        return dut.ext_rdata_out;
    };
    std::array<uint32_t, 4096> image;
    for (unsigned i = 0; i < image.size(); ++i) image[i] = 0xabcd0000 | i;
    std::ifstream file("program.bin", std::ios::binary);
    file.read(reinterpret_cast<char *>(image.data()), sizeof(image));
    check(file.gcount() > 0 && file.eof(), "missing or oversized test program");
    for (unsigned i = 0; i < image.size(); ++i) write(0x4000 + i, ~image[i]);
    for (unsigned i = 0; i < image.size(); ++i) write(i, image[i]);
    write(0x1000, 0);
    write(0x4fff, 42);
    check(read(0x1000) == 0, "host range");
    for (unsigned i = 0; i < image.size(); ++i) {
        check(read(i) == image[i], "instruction readback");
        check(read(0x4000 + i) == (i == 4095 ? 42 : ~image[i]), "data readback");
    }
    while (clocks < 32768) tick();
    dut.ext_mem_mode_in = 0;
    for (int i = 0; i < 4; ++i) tick();
    dut.cpu_rstn_in = 1;
    for (int i = 0; i < 5000 && !(dut.cpu_status_out & 1); ++i) tick();
    printf("STATUS=%x\n", dut.cpu_status_out);
    check(dut.cpu_status_out == 3, "CPU test failed or timed out");
    dut.cpu_rstn_in = 0;
    tick();
    tick();
    dut.ext_mem_mode_in = 1;
    check(read(0x4fff) == 43 && read(0x4000) == ~image[0], "store readback");
    check(dut.cpu_status_out == 3, "STATUS lost on CPU reset");
    dut.rstn_in = 0;
    tick();
    check(!dut.cpu_status_out && !dut.obs_out, "chip reset");
    dut.final();
    puts("PASS");
}
