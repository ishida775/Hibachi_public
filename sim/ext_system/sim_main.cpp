// [2026-12-15] ASIC + 外部FPGA の全体シミュレーション (SimSystem) のドライバ.
// 使い方: ./VSimSystem [最大サイクル数]
//   クロック: コア(252MHz想定), AXI(コアの2/5 = 約100MHz), VGAの画素(コアの1/10 = 25.2MHz).
//
// 確認すること:
//   1. Linuxの /init が /dev/fb0 にテスト模様を書く ("HIBACHI framebuffer pattern written").
//   2. その後のVGA出力を1フレーム取り込み,テスト模様と全画素が一致する. run/frame.ppm に保存する.
//   3. VGAの読み出しが間に合わなかったこと(アンダーフロー)が無い.
//   4. Linuxがユーザ空間に到達する ("HIBACHI Linux userspace reached").
// [2026-12-15] /init が GUI版 (test/linux/gui.c) のときは 1,2 の代わりに次を確認する.
//   a. "HIBACHI GUI start" の時点の画面 (fbconのカーネルコンソール) を console.ppm に保存する. 何か表示されていること.
//   b. "HIBACHI GUI drawn hash=XXXXXXXX" の後のVGA出力を取り込み, RGB565に戻した画素のハッシュが一致する. gui.ppm に保存する.
#include <verilated.h>
#include "VSimSystem.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>
#include <poll.h>
#include <unistd.h>

static const int kWidth = 640;
static const int kHeight = 480;

static bool userspace_reached = false;
// ベアメタルのベンチマーク (test/coremark) が終わったら止める.
static bool bench_exit = false;
static bool fb_written = false;
static bool fb_failed = false;
static bool gui_start = false;
static bool gui_drawn = false;
static bool gui_failed = false;
static uint32_t gui_hash_expected = 0;
static std::string line;

extern "C" void print_char_verilator(int ch) {
    char c = static_cast<char>(ch);
    std::putchar(c);
    if (c == '\n') {
        if (line.find("HIBACHI Linux userspace reached") != std::string::npos) userspace_reached = true;
        if (line.rfind("COREMARK_EXIT", 0) == 0) bench_exit = true;
        if (line.find("HIBACHI framebuffer pattern written") != std::string::npos) fb_written = true;
        if (line.find("HIBACHI framebuffer FAILED") != std::string::npos) fb_failed = true;
        if (line.find("HIBACHI GUI start") != std::string::npos) gui_start = true;
        if (line.find("HIBACHI GUI FAILED") != std::string::npos) gui_failed = true;
        size_t pos = line.find("HIBACHI GUI drawn hash=");
        if (pos != std::string::npos) {
            gui_hash_expected = (uint32_t)std::strtoul(line.c_str() + pos + 23, nullptr, 16);
            gui_drawn = true;
        }
        line.clear();
    } else {
        line += c;
    }
}

// Send at most one command per verified frame, even with piped input.
static bool accept_input = false, input_done = false;
extern "C" int scan_char_verilator() {
    if (!accept_input) return -1;
    pollfd fd{STDIN_FILENO, POLLIN, 0};
    if (poll(&fd, 1, 0) <= 0) return -1;
    unsigned char c;
    if (read(STDIN_FILENO, &c, 1) != 1) {
        input_done = true;
        accept_input = false;
        return -1;
    }
    if (c == '\n') accept_input = false;
    return c;
}

// test/linux/init.S と同じ式のテスト模様 (RGB565) を,VgaScanoutと同じ方法でRGB888に広げる.
static uint32_t expected_pixel(int x, int y) {
    uint32_t r = (x >> 4) & 31;
    uint32_t g = (y >> 3) & 63;
    uint32_t b = ((x ^ y) >> 3) & 31;
    uint32_t r8 = (r << 3) | (r >> 2);
    uint32_t g8 = (g << 2) | (g >> 4);
    uint32_t b8 = (b << 3) | (b >> 2);
    return (r8 << 16) | (g8 << 8) | b8;
}

static void save_ppm(const char *path, const std::vector<uint32_t> &frame) {
    FILE *fp = std::fopen(path, "wb");
    if (!fp) return;
    std::fprintf(fp, "P6\n%d %d\n255\n", kWidth, kHeight);
    for (uint32_t p : frame) {
        unsigned char rgb[3] = {(unsigned char)(p >> 16), (unsigned char)(p >> 8), (unsigned char)p};
        std::fwrite(rgb, 1, 3, fp);
    }
    std::fclose(fp);
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    const uint64_t limit = argc > 1 ? std::strtoull(argv[1], nullptr, 10) : 2000000000ULL;

    const bool desktop = std::getenv("HIBACHI_DESKTOP") != nullptr;
    auto top = new VSimSystem;

    // 半周期 (時間の単位は任意). コア: 周期4, AXI: 周期10, 画素: 周期40.
    const uint64_t kCoreHalf = 2;
    const uint64_t kAxiHalf = 5;
    const uint64_t kPixHalf = 20;
    uint64_t next_core = kCoreHalf;
    uint64_t next_axi = kAxiHalf;
    uint64_t next_pix = kPixHalf;
    uint64_t core_cycles = 0;

    // VGA出力の取り込み
    std::vector<uint32_t> frame(kWidth * kHeight, 0);
    int cx = 0, cy = 0;
    bool prev_de = false, prev_vsync = true;
    uint64_t frames = 0;
    int frames_after_fb = 0;
    bool fb_checked = false;
    uint64_t fb_mismatch = 0;
    std::vector<uint32_t> last_frame(kWidth * kHeight, 0);  // 最後に取り込み終えたフレーム
    bool console_saved = false;
    uint64_t console_pixels = 0;  // console.ppm の黒でない画素の数
    int frames_after_gui = 0;
    bool gui_checked = false;
    uint32_t gui_hash = 0;

    auto on_frame_done = [&]() {
        frames++;
        last_frame = frame;
        if (gui_drawn && !gui_checked && ++frames_after_gui >= 2) {
            gui_checked = true;
            // VgaScanoutはRGB565の上位ビットを下位に繰り返して広げるので,上位ビットを取れば元に戻る.
            uint32_t h = 2166136261u;
            for (uint32_t p : frame) {
                uint32_t px = (((p >> 19) & 31) << 11) | (((p >> 10) & 63) << 5) | ((p >> 3) & 31);
                h ^= px;
                h *= 16777619u;
            }
            gui_hash = h;
            save_ppm("gui.tmp", frame);
            if (std::rename("gui.tmp", "gui.ppm") != 0) gui_failed = true;
            if (desktop && gui_hash == gui_hash_expected && !gui_failed) {
                accept_input = true;
                gui_drawn = false;
                frames_after_gui = 0;
            }
            std::fprintf(stderr, "[VGA] frame %llu GUI checked: hash=%08x expected=%08x (saved gui.ppm)\n",
                         (unsigned long long)frames, gui_hash, gui_hash_expected);
        }
        if (!fb_written || fb_checked) return;
        // 書き込みが終わった直後のフレームは途中から始まっている場合があるので,2枚目を確認する.
        if (++frames_after_fb < 2) return;
        fb_checked = true;
        for (int y = 0; y < kHeight; y++) {
            for (int x = 0; x < kWidth; x++) {
                uint32_t got = frame[y * kWidth + x];
                uint32_t exp = expected_pixel(x, y);
                if (got != exp) {
                    if (fb_mismatch < 10)
                        std::fprintf(stderr, "[VGA] mismatch at (%d,%d): got %06x expected %06x\n", x, y,
                                     got, exp);
                    fb_mismatch++;
                }
            }
        }
        save_ppm("frame.ppm", frame);
        std::fprintf(stderr, "[VGA] frame %llu checked: mismatched pixels = %llu (saved frame.ppm)\n",
                     (unsigned long long)frames, (unsigned long long)fb_mismatch);
    };

    auto sample_vga = [&]() {
        bool de = top->vga_de;
        bool vsync = top->vga_vsync;
        if (de) {
            if (cx < kWidth && cy < kHeight)
                frame[cy * kWidth + cx] = ((uint32_t)top->vga_r << 16) | ((uint32_t)top->vga_g << 8) | top->vga_b;
            cx++;
        }
        if (prev_de && !de) {
            cy++;
            cx = 0;
        }
        if (prev_vsync && !vsync) {  // 垂直同期の始まり = 1フレームの終わり
            if (cy == kHeight) on_frame_done();
            cx = 0;
            cy = 0;
        }
        prev_de = de;
        prev_vsync = vsync;
    };

    top->clock_in = 0;
    top->aclk = 0;
    top->pix_clk = 0;
    top->reset_in = 1;
    top->inv_dump_sig = 0;
    top->eval();

    auto step = [&]() {
        uint64_t now = next_core;
        if (next_axi < now) now = next_axi;
        if (next_pix < now) now = next_pix;
        bool pix_rise = false;
        if (now == next_core) {
            top->clock_in ^= 1;
            if (top->clock_in) core_cycles++;
            next_core += kCoreHalf;
        }
        if (now == next_axi) {
            top->aclk ^= 1;
            next_axi += kAxiHalf;
        }
        if (now == next_pix) {
            top->pix_clk ^= 1;
            pix_rise = top->pix_clk;
            next_pix += kPixHalf;
        }
        top->eval();
        if (pix_rise) sample_vga();
    };

    // リセット
    while (core_cycles < 200) step();
    top->reset_in = 0;
    core_cycles = 0;

    uint64_t next_report = 10000000;
    while (core_cycles < limit && !Verilated::gotFinish()) {
        step();
        if (gui_start && !console_saved) {
            console_saved = true;
            for (uint32_t p : last_frame) console_pixels += (p != 0);
            save_ppm("console.ppm", last_frame);
            std::fprintf(stderr, "[VGA] console snapshot: non-black pixels = %llu (saved console.ppm)\n",
                         (unsigned long long)console_pixels);
        }
        if (desktop && gui_checked && gui_drawn && frames_after_gui == 0) gui_checked = false;
        if (bench_exit) break;
        if (userspace_reached && (fb_checked || fb_failed || gui_failed ||
            (gui_checked && (!desktop || input_done || gui_hash != gui_hash_expected)))) break;
        if (core_cycles >= next_report) {
            std::fprintf(stderr, "core_cycles=%llu frames=%llu\n", (unsigned long long)core_cycles,
                         (unsigned long long)frames);
            next_report += 10000000;
        }
    }

    const bool underflow = top->vga_underflow;
    const bool pattern_ok = fb_written && fb_checked && fb_mismatch == 0;
    const bool gui_ok = !gui_failed && (!desktop || input_done) && console_pixels > 0 && gui_checked && gui_hash == gui_hash_expected;
    const bool ok = userspace_reached && (pattern_ok || gui_ok) && !underflow;
    std::fprintf(stderr,
                 "userspace_reached=%d fb_written=%d fb_checked=%d fb_mismatch=%llu vga_underflow=%d "
                 "console_pixels=%llu gui_checked=%d gui_hash_ok=%d "
                 "link_addr_error=%d frames=%llu core_cycles=%llu\n",
                 userspace_reached, fb_written, fb_checked, (unsigned long long)fb_mismatch, underflow,
                 (unsigned long long)console_pixels, gui_checked, gui_checked && gui_hash == gui_hash_expected,
                 (int)top->link_addr_error, (unsigned long long)frames, (unsigned long long)core_cycles);
    const uint64_t lookups = top->l2_hits + top->l2_misses;
    std::fprintf(stderr, "l2_read_hits=%llu l2_read_misses=%llu hit_rate=%.2f%%\n",
                 (unsigned long long)top->l2_hits, (unsigned long long)top->l2_misses,
                 lookups ? 100.0 * top->l2_hits / lookups : 0.0);
    std::fprintf(stderr, "minstret=%llu ipc=%.6f\n", (unsigned long long)top->retired,
                 core_cycles ? double(top->retired) / core_cycles : 0.0);
    std::fprintf(stderr, "%s\n", ok ? "PASS" : "FAIL");
    top->final();
    delete top;
    return ok ? 0 : 1;
}
