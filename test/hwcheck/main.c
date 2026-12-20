/*
 * [2026-12-20] 実機(KV260)で除算・乗算・アトミック・メモリの読み書きを確かめる.
 *   結果は UART (0x1000_0000) に出す. PS UART にも "hibachi| " 付きで出る.
 *   期待値はコンパイル時に計算した定数 (コンパイラは volatile の値を畳み込めない).
 */
#include <stdint.h>

#define UART ((volatile uint8_t *)0x10000000UL)

static void putc_(char c)
{
    while ((UART[5] & 0x20) == 0)
        ;
    UART[0] = (uint8_t)c;
}
static void puts_(const char *s)
{
    while (*s) {
        if (*s == '\n')
            putc_('\r');
        putc_(*s++);
    }
}
/* 除算を使わずに16進で出す. */
static void puthex(uint64_t v)
{
    puts_("0x");
    for (int i = 60; i >= 0; i -= 4)
        putc_("0123456789abcdef"[(v >> i) & 0xf]);
}

static int fails;
static void check(const char *name, uint64_t got, uint64_t exp)
{
    if (got != exp) {
        fails++;
        puts_("NG ");
        puts_(name);
        puts_(" got=");
        puthex(got);
        puts_(" exp=");
        puthex(exp);
        puts_("\n");
    }
}

struct divcase { uint64_t a, b; };
static const struct divcase cases[] = {
    {100, 10}, {12345678901234ULL, 1000}, {0xffffffffffffffffULL, 3}, {7, 7}, {1, 3},
    {0x123456789abcdef0ULL, 0x1234567ULL}, {1000000, 999}, {0x8000000000000000ULL, 2},
    {0xdeadbeefcafebabeULL, 0x10001ULL}, {42, 0}, {(uint64_t)-100, 7}, {(uint64_t)-100, (uint64_t)-7},
    {0x7fffffffffffffffULL, 0x7fffffffULL}, {65536, 65537}, {0x0000000100000000ULL, 0xffffULL},
};
#define NCASES (sizeof(cases) / sizeof(cases[0]))

void trap_handler(void)
{
    uint64_t cause, epc, tval;
    __asm__ volatile("csrr %0, mcause" : "=r"(cause));
    __asm__ volatile("csrr %0, mepc" : "=r"(epc));
    __asm__ volatile("csrr %0, mtval" : "=r"(tval));
    puts_("TRAP cause=");
    puthex(cause);
    puts_(" epc=");
    puthex(epc);
    puts_(" tval=");
    puthex(tval);
    puts_("\n");
}

#define DIVTEST(i)                                                                            \
    do {                                                                                      \
        volatile uint64_t a = cases[i].a, b = cases[i].b;                                     \
        const uint64_t ea = cases[i].a, eb = cases[i].b;                                      \
        check("divu" #i, a / b, eb ? ea / eb : ~0ULL);                                        \
        check("remu" #i, a % b, eb ? ea % eb : ea);                                           \
        check("div" #i, (uint64_t)((int64_t)a / (int64_t)b),                                  \
              eb ? (uint64_t)((int64_t)ea / (int64_t)eb) : ~0ULL);                            \
        check("rem" #i, (uint64_t)((int64_t)a % (int64_t)b), eb ? (uint64_t)((int64_t)ea % (int64_t)eb) : ea); \
        check("divuw" #i, (uint64_t)(int64_t)(int32_t)((uint32_t)a / (uint32_t)b),            \
              (uint32_t)eb ? (uint64_t)(int64_t)(int32_t)((uint32_t)ea / (uint32_t)eb) : ~0ULL); \
        check("mul" #i, a * b, ea * eb);                                                      \
    } while (0)

static volatile uint64_t far_mem[4] __attribute__((section(".far")));

int main(void)
{
    puts_("\nhwcheck: start\n");

    /* 除算・乗算 (定数を畳み込ませないため,ケースごとに展開する) */
    DIVTEST(0); DIVTEST(1); DIVTEST(2); DIVTEST(3); DIVTEST(4);
    DIVTEST(5); DIVTEST(6); DIVTEST(7); DIVTEST(8); DIVTEST(9);
    DIVTEST(10); DIVTEST(11); DIVTEST(12); DIVTEST(13); DIVTEST(14);
    puts_("hwcheck: div/mul done\n");

    /* アトミック (OpenSBI の spin_lock と同じ amoadd.w.aqrl) */
    static volatile uint32_t lock;
    uint32_t old;
    lock = 5;
    __asm__ volatile("amoadd.w.aqrl %0, %2, (%1)" : "=r"(old) : "r"(&lock), "r"(0x10000) : "memory");
    check("amoadd_old", old, 5);
    check("amoadd_new", lock, 0x10005);
    static volatile uint64_t lrsc;
    uint64_t tmp, rc;
    __asm__ volatile("1: lr.d %0, (%2)\n addi %0, %0, 1\n sc.d %1, %0, (%2)\n bnez %1, 1b"
                     : "=&r"(tmp), "=&r"(rc) : "r"(&lrsc) : "memory");
    check("lrsc", lrsc, 1);
    puts_("hwcheck: atomic done\n");

    /* 少し離れたアドレス (0x82200000, OpenSBI が FDT を置く場所) への読み書き */
    volatile uint64_t *p = (volatile uint64_t *)0x82200000UL;
    for (int i = 0; i < 1024; i++)
        p[i * 8] = 0x1111111100000000ULL + (uint64_t)i;
    for (int i = 0; i < 1024; i++)
        check("mem_82200000", p[i * 8], 0x1111111100000000ULL + (uint64_t)i);
    /* D$ を溢れさせて書き戻し・読み直しをさせる (1MiB を 64B おきに) */
    volatile uint64_t *q = (volatile uint64_t *)0x80400000UL;
    for (uint64_t i = 0; i < (1u << 20) / 64; i++)
        q[i * 8] = i * 0x9e3779b97f4a7c15ULL;
    for (uint64_t i = 0; i < (1u << 20) / 64; i++)
        check("mem_80400000", q[i * 8], i * 0x9e3779b97f4a7c15ULL);
    (void)far_mem;
    puts_("hwcheck: memory done\n");

    puts_(fails ? "hwcheck: FAILED\n" : "hwcheck: ALL OK\n");
    return 0;
}
