/*
 * [2026-12-09] F/D拡張のシステムテスト(bare metal, M-mode).
 *
 * 全てのF/D命令を,全ての丸めモード(RNE,RTZ,RDN,RUP,RMM と frm を使う DYN)で,
 * 境界値とランダムな値について実行し,命令ごとに (結果, fflags) のハッシュを出力する.
 * 同じプログラムを QEMU(qemu-system-riscv64 -machine virt) と RTL で実行し,出力を比べる.
 *
 * そのほか:
 *   - FLW/FLD/FSW/FSD と NaN-boxing, FMV
 *   - fflags/frm/fcsr の CSR 操作と,fflags の累積
 *   - 依存関係のある浮動小数点演算の連鎖(行列積, ニュートン法)と分岐予測ミス
 *   - mstatus.FS=Off での不正命令例外
 *
 * -DVERBOSE を付けると,全ての結果を1行ずつ出力する(不一致の場所を探す用).
 * -DQEMU を付けると,終了時に virt の test finisher で QEMU を終了する.
 * -DSKIP_OPS を付けると,命令ごとのテストを飛ばす(デバッグ用).
 * -DVERBOSE_OP=n を付けると,n番目の命令の結果だけを出力する(デバッグ用).
 */
#include <stdint.h>

typedef uint64_t u64;
typedef uint32_t u32;

/* ---------------- 出力 ---------------- */
static void putc_(char c)
{
    /* 16550互換UART(0x10000000). LSRのTHREを待ってから送る. */
    volatile unsigned char *uart = (volatile unsigned char *)0x10000000UL;
    while (!(uart[5] & 0x20)) {
    }
    uart[0] = (unsigned char)c;
}
static void puts_(const char *s)
{
    while (*s)
        putc_(*s++);
}
static void puthex(u64 v, int digits)
{
    for (int i = digits - 1; i >= 0; i--)
        putc_("0123456789abcdef"[(v >> (i * 4)) & 15]);
}
static void putdec(u64 v)
{
    char b[24];
    int n = 0;
    do {
        b[n++] = (char)('0' + v % 10);
        v /= 10;
    } while (v);
    while (n)
        putc_(b[--n]);
}

void exit(int status)
{
    puts_("COREMARK_EXIT status=");
    putdec((u64)status);
    putc_('\n');
#ifdef QEMU
    *(volatile u32 *)0x100000UL = 0x5555; /* virt test finisher: pass */
#endif
    for (;;)
        asm volatile("j .");
}

/* ---------------- トラップ ---------------- */
/* 不正命令の例外を数える(mstatus.FS=Offのテスト用). */
static volatile u64 illegal_count;
u64 handle_trap(u64 cause, u64 epc, u64 tval)
{
    if (cause == 2) {
        illegal_count++;
        return epc + 4;
    }
    puts_("TRAP mcause=");
    puthex(cause, 16);
    puts_(" mepc=");
    puthex(epc, 16);
    puts_(" mtval=");
    puthex(tval, 16);
    putc_('\n');
    exit(3);
    return 0;
}

/* ---------------- 乱数と入力値 ---------------- */
static u64 rng_state = 0x123456789abcdefULL;
static u64 rnd(void)
{
    u64 x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

/* 倍精度の境界値. */
static const u64 spec_d[] = {
    0x0000000000000000ULL, 0x8000000000000000ULL, 0x0000000000000001ULL, 0x800fffffffffffffULL,
    0x0010000000000000ULL, 0x7fefffffffffffffULL, 0xffefffffffffffffULL, 0x3ff0000000000000ULL,
    0xbff0000000000000ULL, 0x3ff0000000000001ULL, 0x3fffffffffffffffULL, 0x7ff0000000000000ULL,
    0xfff0000000000000ULL, 0x7ff8000000000000ULL, 0x7ff0000000000001ULL, 0xfff8000000000001ULL,
    0x4330000000000000ULL, 0x41e0000000000000ULL, 0xc1e0000000000000ULL, 0x43e0000000000000ULL,
    0xc3e0000000000000ULL, 0x41efffffffe00000ULL, 0x3fe0000000000000ULL, 0x3fe8000000000000ULL,
    0x36a0000000000000ULL, 0x3690000000000000ULL, 0x47efffffe0000000ULL, 0x0008000000000000ULL,
};
/* 単精度の境界値(boxしていない32bit). */
static const u32 spec_s[] = {
    0x00000000, 0x80000000, 0x00000001, 0x807fffff, 0x00800000, 0x7f7fffff, 0xff7fffff, 0x3f800000,
    0xbf800000, 0x3f800001, 0x3fffffff, 0x7f800000, 0xff800000, 0x7fc00000, 0x7f800001, 0xffc00001,
    0x4b000000, 0x4f000000, 0xcf000000, 0x5f000000, 0xdf000000, 0x3f000000, 0x3f400000, 0x00400000,
};

/* 指数を中心付近に寄せたランダムな倍精度. */
static u64 rand_d(void)
{
    u64 r = rnd();
    u32 sel = (u32)(r & 15);
    if (sel < 3)
        return spec_d[(r >> 8) % (sizeof(spec_d) / 8)];
    if (sel < 5)
        return rnd();
    u64 e = 1023 + (u64)((int64_t)((r >> 8) % 61) - 30);
    if (sel == 5)
        e = (r >> 16) % 2047;
    u64 m = rnd() & 0xfffffffffffffULL;
    if (sel == 6)
        m |= 0xffffffffff000ULL; /* 丸めの境界付近 */
    return (r >> 63) << 63 | e << 52 | m;
}
/* 指数を中心付近に寄せたランダムな単精度(NaN-boxing済み. たまにboxしない). */
static u64 rand_s(void)
{
    u64 r = rnd();
    u32 sel = (u32)(r & 15);
    u32 v;
    if (sel < 3)
        v = spec_s[(r >> 8) % (sizeof(spec_s) / 4)];
    else if (sel < 5)
        v = (u32)rnd();
    else {
        u32 e = 127 + (u32)((int)((r >> 8) % 41) - 20);
        if (sel == 5)
            e = (u32)((r >> 16) % 255);
        u32 m = (u32)rnd() & 0x7fffff;
        if (sel == 6)
            m |= 0x7ff000;
        v = (u32)(r >> 63) << 31 | e << 23 | m;
    }
    if ((r >> 40 & 63) == 0)
        return (rnd() << 32) | v; /* boxされていない入力 */
    return 0xffffffff00000000ULL | v;
}
/* 整数入力. */
static u64 rand_i(void)
{
    static const u64 sp[] = {0, 1, ~0ULL, 1ULL << 63, (1ULL << 63) - 1, 1ULL << 31, (1ULL << 31) - 1,
                             0xffffffffULL, 0xffffffff80000000ULL, 1ULL << 53, (1ULL << 53) + 1,
                             (1ULL << 24) + 1, (1ULL << 54) - 1};
    u64 r = rnd();
    if ((r & 7) < 2)
        return sp[(r >> 8) % (sizeof(sp) / 8)];
    u64 v = rnd() >> ((r >> 8) & 63);
    return (r & 8) ? (u64)(-(int64_t)v) : v;
}

/* ---------------- 命令の呼び出し ---------------- */
/* 1回の実行結果: 結果(64bit)と fflags. */
typedef struct {
    u64 r;
    u64 f;
} res_t;

/* rmごとの関数を作るマクロ. 引数は64bitのレジスタ値(FPレジスタへはfmv.d.xで入れる). */
#define FP3(NAME, INSN, RM)                                                                       \
    static res_t NAME##_##RM(u64 a, u64 b, u64 c)                                                 \
    {                                                                                              \
        res_t o;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n fmv.d.x ft1, %3\n fmv.d.x ft2, %4\n" INSN    \
                     " ft3, ft0, ft1, ft2, " #RM "\n fmv.x.d %0, ft3\n frflags %1"                 \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a), "r"(b), "r"(c)                                                     \
                     : "ft0", "ft1", "ft2", "ft3");                                               \
        return o;                                                                                  \
    }
#define FP2(NAME, INSN, RM)                                                                       \
    static res_t NAME##_##RM(u64 a, u64 b, u64 c)                                                 \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n fmv.d.x ft1, %3\n" INSN                      \
                     " ft3, ft0, ft1, " #RM "\n fmv.x.d %0, ft3\n frflags %1"                       \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a), "r"(b)                                                             \
                     : "ft0", "ft1", "ft3");                                                      \
        return o;                                                                                  \
    }
#define FP1(NAME, INSN, RM)                                                                       \
    static res_t NAME##_##RM(u64 a, u64 b, u64 c)                                                 \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n" INSN " ft3, ft0, " #RM                       \
                     "\n fmv.x.d %0, ft3\n frflags %1"                                             \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft0", "ft3");                                                             \
        return o;                                                                                  \
    }
/* FP -> 整数 (rdは整数). */
#define F2I(NAME, INSN, RM)                                                                       \
    static res_t NAME##_##RM(u64 a, u64 b, u64 c)                                                 \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n" INSN " %0, ft0, " #RM "\n frflags %1"       \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft0");                                                                    \
        return o;                                                                                  \
    }
/* 整数 -> FP (rs1は整数). */
#define I2F(NAME, INSN, RM)                                                                       \
    static res_t NAME##_##RM(u64 a, u64 b, u64 c)                                                 \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n" INSN " ft3, %2, " #RM "\n fmv.x.d %0, ft3\n frflags %1"       \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft3");                                                                    \
        return o;                                                                                  \
    }
/* 丸めモードを持たない命令. */
#define NR2(NAME, INSN)                                                                           \
    static res_t NAME##_x(u64 a, u64 b, u64 c)                                                    \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n fmv.d.x ft1, %3\n" INSN                      \
                     " ft3, ft0, ft1\n fmv.x.d %0, ft3\n frflags %1"                                \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a), "r"(b)                                                             \
                     : "ft0", "ft1", "ft3");                                                      \
        return o;                                                                                  \
    }
#define CMP(NAME, INSN)                                                                           \
    static res_t NAME##_x(u64 a, u64 b, u64 c)                                                    \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n fmv.d.x ft1, %3\n" INSN                      \
                     " %0, ft0, ft1\n frflags %1"                                                  \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a), "r"(b)                                                             \
                     : "ft0", "ft1");                                                             \
        return o;                                                                                  \
    }
#define F2IX(NAME, INSN)                                                                          \
    static res_t NAME##_x(u64 a, u64 b, u64 c)                                                    \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n" INSN " %0, ft0\n frflags %1"                \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft0");                                                                    \
        return o;                                                                                  \
    }
#define I2FX(NAME, INSN)                                                                          \
    static res_t NAME##_x(u64 a, u64 b, u64 c)                                                    \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n" INSN " ft3, %2\n fmv.x.d %0, ft3\n frflags %1"                \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft3");                                                                    \
        return o;                                                                                  \
    }
#define F2FX(NAME, INSN)                                                                          \
    static res_t NAME##_x(u64 a, u64 b, u64 c)                                                    \
    {                                                                                              \
        res_t o;                                                                                   \
        (void)b;                                                                                   \
        (void)c;                                                                                   \
        asm volatile("fsflags x0\n fmv.d.x ft0, %2\n" INSN " ft3, ft0\n fmv.x.d %0, ft3\n frflags %1" \
                     : "=&r"(o.r), "=&r"(o.f)                                                       \
                     : "r"(a)                                                                     \
                     : "ft0", "ft3");                                                             \
        return o;                                                                                  \
    }

/* 全ての丸めモードの関数を作る. */
#define ALLRM(M, NAME, INSN) M(NAME, INSN, rne) M(NAME, INSN, rtz) M(NAME, INSN, rdn) M(NAME, INSN, rup) M(NAME, INSN, rmm) M(NAME, INSN, dyn)
#define RMTAB(NAME) {NAME##_rne, NAME##_rtz, NAME##_rdn, NAME##_rup, NAME##_rmm, NAME##_dyn}
#define XTAB(NAME) {NAME##_x, 0, 0, 0, 0, 0}

ALLRM(FP2, fadd_s, "fadd.s")
ALLRM(FP2, fsub_s, "fsub.s")
ALLRM(FP2, fmul_s, "fmul.s")
ALLRM(FP2, fdiv_s, "fdiv.s")
ALLRM(FP1, fsqrt_s, "fsqrt.s")
ALLRM(FP3, fmadd_s, "fmadd.s")
ALLRM(FP3, fmsub_s, "fmsub.s")
ALLRM(FP3, fnmsub_s, "fnmsub.s")
ALLRM(FP3, fnmadd_s, "fnmadd.s")
ALLRM(F2I, fcvt_w_s, "fcvt.w.s")
ALLRM(F2I, fcvt_wu_s, "fcvt.wu.s")
ALLRM(F2I, fcvt_l_s, "fcvt.l.s")
ALLRM(F2I, fcvt_lu_s, "fcvt.lu.s")
ALLRM(I2F, fcvt_s_w, "fcvt.s.w")
ALLRM(I2F, fcvt_s_wu, "fcvt.s.wu")
ALLRM(I2F, fcvt_s_l, "fcvt.s.l")
ALLRM(I2F, fcvt_s_lu, "fcvt.s.lu")
ALLRM(FP2, fadd_d, "fadd.d")
ALLRM(FP2, fsub_d, "fsub.d")
ALLRM(FP2, fmul_d, "fmul.d")
ALLRM(FP2, fdiv_d, "fdiv.d")
ALLRM(FP1, fsqrt_d, "fsqrt.d")
ALLRM(FP3, fmadd_d, "fmadd.d")
ALLRM(FP3, fmsub_d, "fmsub.d")
ALLRM(FP3, fnmsub_d, "fnmsub.d")
ALLRM(FP3, fnmadd_d, "fnmadd.d")
ALLRM(F2I, fcvt_w_d, "fcvt.w.d")
ALLRM(F2I, fcvt_wu_d, "fcvt.wu.d")
ALLRM(F2I, fcvt_l_d, "fcvt.l.d")
ALLRM(F2I, fcvt_lu_d, "fcvt.lu.d")
ALLRM(I2F, fcvt_d_l, "fcvt.d.l")
ALLRM(I2F, fcvt_d_lu, "fcvt.d.lu")
ALLRM(FP1, fcvt_s_d, "fcvt.s.d")
NR2(fsgnj_s, "fsgnj.s")
NR2(fsgnjn_s, "fsgnjn.s")
NR2(fsgnjx_s, "fsgnjx.s")
NR2(fmin_s, "fmin.s")
NR2(fmax_s, "fmax.s")
CMP(feq_s, "feq.s")
CMP(flt_s, "flt.s")
CMP(fle_s, "fle.s")
F2IX(fclass_s, "fclass.s")
F2IX(fmv_x_w, "fmv.x.w")
I2FX(fmv_w_x, "fmv.w.x")
NR2(fsgnj_d, "fsgnj.d")
NR2(fsgnjn_d, "fsgnjn.d")
NR2(fsgnjx_d, "fsgnjx.d")
NR2(fmin_d, "fmin.d")
NR2(fmax_d, "fmax.d")
CMP(feq_d, "feq.d")
CMP(flt_d, "flt.d")
CMP(fle_d, "fle.d")
F2IX(fclass_d, "fclass.d")
F2IX(fmv_x_d, "fmv.x.d")
I2FX(fmv_d_x, "fmv.d.x")
I2FX(fcvt_d_w, "fcvt.d.w")
I2FX(fcvt_d_wu, "fcvt.d.wu")
F2FX(fcvt_d_s, "fcvt.d.s")

/* 命令の一覧. kind: 入力の種類(0:単精度, 1:倍精度, 2:整数). */
typedef res_t (*fn_t)(u64, u64, u64);
typedef struct {
    const char *name;
    int kind;
    fn_t f[6];
} op_t;
static const op_t ops[] = {
    {"fadd.s", 0, RMTAB(fadd_s)},       {"fsub.s", 0, RMTAB(fsub_s)},
    {"fmul.s", 0, RMTAB(fmul_s)},       {"fdiv.s", 0, RMTAB(fdiv_s)},
    {"fsqrt.s", 0, RMTAB(fsqrt_s)},     {"fmadd.s", 0, RMTAB(fmadd_s)},
    {"fmsub.s", 0, RMTAB(fmsub_s)},     {"fnmsub.s", 0, RMTAB(fnmsub_s)},
    {"fnmadd.s", 0, RMTAB(fnmadd_s)},   {"fcvt.w.s", 0, RMTAB(fcvt_w_s)},
    {"fcvt.wu.s", 0, RMTAB(fcvt_wu_s)}, {"fcvt.l.s", 0, RMTAB(fcvt_l_s)},
    {"fcvt.lu.s", 0, RMTAB(fcvt_lu_s)}, {"fcvt.s.w", 2, RMTAB(fcvt_s_w)},
    {"fcvt.s.wu", 2, RMTAB(fcvt_s_wu)}, {"fcvt.s.l", 2, RMTAB(fcvt_s_l)},
    {"fcvt.s.lu", 2, RMTAB(fcvt_s_lu)}, {"fadd.d", 1, RMTAB(fadd_d)},
    {"fsub.d", 1, RMTAB(fsub_d)},       {"fmul.d", 1, RMTAB(fmul_d)},
    {"fdiv.d", 1, RMTAB(fdiv_d)},       {"fsqrt.d", 1, RMTAB(fsqrt_d)},
    {"fmadd.d", 1, RMTAB(fmadd_d)},     {"fmsub.d", 1, RMTAB(fmsub_d)},
    {"fnmsub.d", 1, RMTAB(fnmsub_d)},   {"fnmadd.d", 1, RMTAB(fnmadd_d)},
    {"fcvt.w.d", 1, RMTAB(fcvt_w_d)},   {"fcvt.wu.d", 1, RMTAB(fcvt_wu_d)},
    {"fcvt.l.d", 1, RMTAB(fcvt_l_d)},   {"fcvt.lu.d", 1, RMTAB(fcvt_lu_d)},
    {"fcvt.d.l", 2, RMTAB(fcvt_d_l)},   {"fcvt.d.lu", 2, RMTAB(fcvt_d_lu)},
    {"fcvt.s.d", 1, RMTAB(fcvt_s_d)},   {"fsgnj.s", 0, XTAB(fsgnj_s)},
    {"fsgnjn.s", 0, XTAB(fsgnjn_s)},    {"fsgnjx.s", 0, XTAB(fsgnjx_s)},
    {"fmin.s", 0, XTAB(fmin_s)},        {"fmax.s", 0, XTAB(fmax_s)},
    {"feq.s", 0, XTAB(feq_s)},          {"flt.s", 0, XTAB(flt_s)},
    {"fle.s", 0, XTAB(fle_s)},          {"fclass.s", 0, XTAB(fclass_s)},
    {"fmv.x.w", 0, XTAB(fmv_x_w)},      {"fmv.w.x", 2, XTAB(fmv_w_x)},
    {"fsgnj.d", 1, XTAB(fsgnj_d)},      {"fsgnjn.d", 1, XTAB(fsgnjn_d)},
    {"fsgnjx.d", 1, XTAB(fsgnjx_d)},    {"fmin.d", 1, XTAB(fmin_d)},
    {"fmax.d", 1, XTAB(fmax_d)},        {"feq.d", 1, XTAB(feq_d)},
    {"flt.d", 1, XTAB(flt_d)},          {"fle.d", 1, XTAB(fle_d)},
    {"fclass.d", 1, XTAB(fclass_d)},    {"fmv.x.d", 1, XTAB(fmv_x_d)},
    {"fmv.d.x", 2, XTAB(fmv_d_x)},      {"fcvt.d.w", 2, XTAB(fcvt_d_w)},
    {"fcvt.d.wu", 2, XTAB(fcvt_d_wu)},  {"fcvt.d.s", 0, XTAB(fcvt_d_s)},
};

#ifndef N_PER_RM
#define N_PER_RM 120
#endif

static u64 hash_mix(u64 h, u64 v)
{
    h ^= v;
    h *= 0x100000001b3ULL;
    return h ^ (h >> 29);
}

/* 値をハッシュに混ぜる. VERBOSEなら値も出力する(行番号付き). */
#ifdef VERBOSE
#define MIX(h, v)                                                                                 \
    do {                                                                                           \
        u64 v_ = (u64)(v);                                                                         \
        puts_("V ");                                                                               \
        putdec(__LINE__);                                                                          \
        putc_(' ');                                                                                \
        puthex(v_, 16);                                                                            \
        putc_('\n');                                                                               \
        h = hash_mix(h, v_);                                                                       \
    } while (0)
#else
#define MIX(h, v) (h = hash_mix(h, (u64)(v)))
#endif

/* ---------------- 命令ごとのテスト ---------------- */
static void test_ops(void)
{
    for (unsigned i = 0; i < sizeof(ops) / sizeof(ops[0]); i++) {
        const op_t *op = &ops[i];
        u64 h = 0xcbf29ce484222325ULL;
        u64 n = 0;
        for (int m = 0; m < 6; m++) {
            if (!op->f[m])
                continue;
            for (int k = 0; k < N_PER_RM; k++) {
                u64 a, b, c;
                if (op->kind == 0) {
                    a = rand_s();
                    b = rand_s();
                    c = rand_s();
                } else if (op->kind == 1) {
                    a = rand_d();
                    b = rand_d();
                    c = rand_d();
                } else {
                    a = rand_i();
                    b = c = 0;
                }
                /* 比較やmin/maxでは同じ値・符号違いの値も試す. */
                if ((k & 7) == 1)
                    b = a;
                if ((k & 7) == 2)
                    b = a ^ (op->kind == 0 ? 0x80000000ULL : 0x8000000000000000ULL);
                /* DYNでは frm を変えながら実行する. */
                if (m == 5) {
                    u64 frm = (u64)(k % 5);
                    asm volatile("fsrm %0" ::"r"(frm));
                }
                res_t o = op->f[m](a, b, c);
                h = hash_mix(h, o.r);
                h = hash_mix(h, o.f);
                n++;
#ifdef VERBOSE_OP
                if (i == VERBOSE_OP) {
#else
#ifdef VERBOSE
                {
#else
                if (0) {
#endif
#endif
                puts_(op->name);
                putc_(' ');
                putdec((u64)m);
                putc_(' ');
                puthex(a, 16);
                putc_(' ');
                puthex(b, 16);
                putc_(' ');
                puthex(c, 16);
                puts_(" -> ");
                puthex(o.r, 16);
                putc_(' ');
                puthex(o.f, 2);
                putc_('\n');
                }
            }
        }
        puts_("OP ");
        puts_(op->name);
        putc_(' ');
        putdec(n);
        putc_(' ');
        puthex(h, 16);
        putc_('\n');
    }
    asm volatile("fsrm x0");
}

/* ---------------- ロード/ストアとCSR ---------------- */
static volatile u64 mem64[8];
static volatile u32 mem32[8];
static void test_ldst_csr(void)
{
    u64 h = 0xcbf29ce484222325ULL;
    u64 r, f;
    /* FLWはNaN-boxingされる. FSWは下位32bitを書く. */
    mem32[0] = 0x40490fdb; /* pi */
    mem32[1] = 0xc0000000;
    asm volatile("flw ft0, 0(%1)\n fmv.x.d %0, ft0" : "=r"(r) : "r"(&mem32[0]) : "ft0");
    MIX(h, r);
    asm volatile("flw ft0, 4(%0)\n flw ft1, 0(%0)\n fmul.s ft2, ft0, ft1\n fsw ft2, 8(%0)"
                 ::"r"(&mem32[0]) : "ft0", "ft1", "ft2", "memory");
    MIX(h, mem32[2]);
    mem64[0] = 0x400921fb54442d18ULL;
    asm volatile("fld ft0, 0(%1)\n fadd.d ft1, ft0, ft0\n fsd ft1, 8(%1)\n fld ft2, 8(%1)\n"
                 " fmul.d ft3, ft2, ft0\n fsd ft3, 16(%1)\n fmv.x.d %0, ft3"
                 : "=r"(r) : "r"(&mem64[0]) : "ft0", "ft1", "ft2", "ft3", "memory");
    MIX(h, r);
    MIX(h, mem64[1]);
    MIX(h, mem64[2]);
    /* FSDで単精度(boxed)の値を書くと64bitそのまま. */
    asm volatile("flw ft0, 0(%0)\n fsd ft0, 24(%1)" ::"r"(&mem32[0]), "r"(&mem64[0]) : "ft0", "memory");
    MIX(h, mem64[3]);
    /* fcsr, frm, fflags の読み書き. */
    asm volatile("csrw fcsr, %0" ::"r"(0xffULL));
    asm volatile("csrr %0, fcsr" : "=r"(r));
    MIX(h, r);
    asm volatile("csrr %0, frm" : "=r"(r));
    MIX(h, r);
    asm volatile("csrr %0, fflags" : "=r"(r));
    MIX(h, r);
    asm volatile("csrwi frm, 3\n csrwi fflags, 0\n csrr %0, fcsr" : "=r"(r));
    MIX(h, r);
    asm volatile("fsrmi 2\n fsflagsi 0x15\n frcsr %0" : "=r"(r));
    MIX(h, r);
    /* fflagsは累積する(NX, その後DZ). */
    asm volatile("fscsr x0\n fmv.d.x ft0, %1\n fmv.d.x ft1, %2\n fdiv.d ft2, ft0, ft1\n"
                 " fmv.d.x ft1, x0\n fdiv.d ft3, ft0, ft1\n frflags %0"
                 : "=r"(f) : "r"(0x3ff0000000000000ULL), "r"(0x4008000000000000ULL) : "ft0", "ft1", "ft2", "ft3");
    MIX(h, f);
    asm volatile("fscsr x0");
    /* mstatus.FS は Dirty になっている. */
    asm volatile("csrr %0, mstatus" : "=r"(r));
    MIX(h, (r >> 13) & 3);
    MIX(h, r >> 63);
    puts_("LDST_CSR ");
    puthex(h, 16);
    putc_('\n');
}

/* ---------------- 依存関係のある計算 ---------------- */
#define MN 12
static double ma[MN][MN], mb[MN][MN], mc[MN][MN];
static float sa[64];
static void test_chain(void)
{
    u64 h = 0xcbf29ce484222325ULL;
    /* 行列積(倍精度). */
    for (int i = 0; i < MN; i++)
        for (int j = 0; j < MN; j++) {
            ma[i][j] = (double)(int)(rnd() % 2001 - 1000) / 37.0;
            mb[i][j] = (double)(int)(rnd() % 2001 - 1000) / 13.0;
        }
    for (int i = 0; i < MN; i++)
        for (int j = 0; j < MN; j++) {
            double s = 0;
            for (int k = 0; k < MN; k++)
                s += ma[i][k] * mb[k][j];
            mc[i][j] = s;
        }
    for (int i = 0; i < MN; i++)
        for (int j = 0; j < MN; j++) {
            union {
                double d;
                u64 u;
            } x = {mc[i][j]};
            MIX(h, x.u);
        }
    /* ニュートン法の平方根(単精度)と,値に依存する分岐(予測ミスでFP命令が消される). */
    for (int i = 0; i < 64; i++) {
        float v = (float)(rnd() % 100000) / 7.0f + 1.0f;
        float x = v;
        for (int it = 0; it < 8; it++) {
            x = 0.5f * (x + v / x);
            if (x * x > v * 1.0001f)
                x -= x * 0.0001f;
            else if ((rnd() & 3) == 0)
                x += x * 0.00001f;
        }
        sa[i] = x;
        union {
            float f;
            u32 u;
        } y = {x};
        MIX(h, y.u);
    }
    /* 整数と浮動小数点の行き来. */
    long acc = 0;
    for (int i = 0; i < 200; i++) {
        double d = (double)(long)(rnd() >> 20) * 1.5 - 1e9;
        long l = (long)d;
        acc += l ^ (long)(float)d;
        unsigned u = (unsigned)(d > 0 ? d : -d);
        acc += (long)u;
    }
    MIX(h, (u64)acc);
    puts_("CHAIN ");
    puthex(h, 16);
    putc_('\n');
}

/* ---------------- mstatus.FS=Off ---------------- */
static void test_fs_off(void)
{
    u64 r = 0;
    illegal_count = 0;
    asm volatile("li t0, 0x6000\n csrc mstatus, t0" ::: "t0");
    /* 以下の4つは不正命令例外になり,ハンドラで飛ばされる. */
    asm volatile("fadd.d ft0, ft1, ft2" ::: "ft0");
    asm volatile("fmv.x.d %0, ft0" : "=r"(r));
    asm volatile("csrr %0, fcsr" : "=r"(r));
    asm volatile("fld ft0, 0(%0)" ::"r"(&mem64[0]) : "ft0");
    asm volatile("li t0, 0x2000\n csrs mstatus, t0" ::: "t0");
    /* DYNでfrmが不正(5)な場合も不正命令. */
    asm volatile("csrwi frm, 5\n fadd.d ft0, ft1, ft2, dyn\n csrwi frm, 0" ::: "ft0");
    puts_("FS_OFF illegal=");
    putdec(illegal_count);
    putc_('\n');
}

int main(void)
{
    puts_("FP_TEST start\n");
#ifndef SKIP_OPS
    test_ops();
#endif
    test_ldst_csr();
    test_chain();
    test_fs_off();
    puts_("FP_TEST done\n");
    return 0;
}
