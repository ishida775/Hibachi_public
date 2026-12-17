#include <verilated.h>
#include "VTop.h"
#include <cstdio>
#include <cstdlib>
#include <string>
static bool complete = false;
static int guest_status = -1;
static std::string line;
extern "C" void print_char_verilator(int ch) {
    char c = static_cast<char>(ch);
    std::putchar(c);
    if (c == '\n') {
        if (line.rfind("DHRYSTONE_EXIT status=", 0) == 0) {
            guest_status = std::atoi(line.c_str() + 22);
            complete = true;
        }
        line.clear();
    } else line += c;
}
extern "C" int scan_char_verilator() { return -1; }
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    const uint64_t limit = argc > 1 ? std::strtoull(argv[1], nullptr, 10) : 200000000;
    auto top = new VTop;
    top->clock_in = 0; top->reset_in = 1; top->inv_dump_sig = 0; top->eval();
    auto tick = [&]() {
        top->clock_in = 1; top->eval();
        top->clock_in = 0; top->eval();
    };
    for (int i = 0; i < 3; ++i) tick();
    top->reset_in = 0; top->eval();
    uint64_t cycle = 0;
    for (; cycle < limit && !complete && !Verilated::gotFinish(); ++cycle) {
        tick();
        if (cycle == 1000000 && top->minstret == 0) {
            std::fprintf(stderr, "開始から100万サイクルで卒業命令が0件のため、停止構成として検証を終了\n");
            break;
        }
        if ((cycle+1) % 10000000 == 0)
            std::fprintf(stderr, "sim_cycles=%llu mcycle=%llu minstret=%llu\n",
                (unsigned long long)(cycle+1), (unsigned long long)top->mcycle,
                (unsigned long long)top->minstret);
    }
    std::fprintf(stderr, "complete=%d guest_status=%d sim_cycles=%llu\n", complete, guest_status,
        (unsigned long long)cycle);
    top->final(); delete top;
    return complete && guest_status == 0 ? 0 : 1;
}
