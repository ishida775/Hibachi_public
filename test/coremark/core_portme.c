/*
 * Hibachi ベアメタル (M-mode) 用の CoreMark ポート。
 * EEMBC barebones/core_portme.c を元にしている (Apache-2.0)。
 */
#include "coremark.h"
#include "core_portme.h"

#if VALIDATION_RUN
volatile ee_s32 seed1_volatile = 0x3415;
volatile ee_s32 seed2_volatile = 0x3415;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PERFORMANCE_RUN
volatile ee_s32 seed1_volatile = 0x0;
volatile ee_s32 seed2_volatile = 0x0;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PROFILE_RUN
volatile ee_s32 seed1_volatile = 0x8;
volatile ee_s32 seed2_volatile = 0x8;
volatile ee_s32 seed3_volatile = 0x8;
#endif
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;

static unsigned long read_cycle(void)
{
    unsigned long v;
    asm volatile("rdcycle %0" : "=r"(v));
    return v;
}
static unsigned long read_instret(void)
{
    unsigned long v;
    asm volatile("rdinstret %0" : "=r"(v));
    return v;
}

static CORETIMETYPE start_time_val, stop_time_val;
static unsigned long start_instret_val, stop_instret_val;

void
start_time(void)
{
    start_time_val    = read_cycle();
    start_instret_val = read_instret();
}
void
stop_time(void)
{
    stop_time_val    = read_cycle();
    stop_instret_val = read_instret();
}
CORE_TICKS
get_time(void)
{
    return (CORE_TICKS)(stop_time_val - start_time_val);
}
/* 1 tick = 1 cycle。秒への換算は意味を持たないので 1MHz とみなす。 */
secs_ret
time_in_secs(CORE_TICKS ticks)
{
    return (secs_ret)(ticks / 1000000UL);
}

ee_u32 default_num_contexts = 1;

void
portable_init(core_portable *p, int *argc, char *argv[])
{
    (void)argc;
    (void)argv;
    if (sizeof(ee_ptr_int) != sizeof(ee_u8 *))
        ee_printf("ERROR! Please define ee_ptr_int to a type that holds a pointer!\n");
    if (sizeof(ee_u32) != 4)
        ee_printf("ERROR! Please define ee_u32 to a 32b unsigned type!\n");
    p->portable_id = 1;
}
void
portable_fini(core_portable *p)
{
    p->portable_id = 0;
    /* ホスト側スクリプトが読むための行。 */
    ee_printf("SUIU_CYCLES %lu\n", (unsigned long)(stop_time_val - start_time_val));
    ee_printf("SUIU_INSTRET %lu\n", stop_instret_val - start_instret_val);
}

/* -------- start.S から呼ばれる最小ランタイム -------- */
void
exit(int status)
{
    ee_printf("COREMARK_EXIT status=%d\n", status);
    for (;;)
        asm volatile("j .");
}
void
report_trap(unsigned long cause, unsigned long pc, unsigned long value)
{
    ee_printf("COREMARK_TRAP mcause=%lx mepc=%lx mtval=%lx\n", cause, pc, value);
    exit(3);
}
/* gcc が暗黙に呼ぶことがあるので用意する。 */
void *
memset(void *dst, int c, size_t n)
{
    unsigned char *d = dst;
    while (n--)
        *d++ = (unsigned char)c;
    return dst;
}
void *
memcpy(void *dst, const void *src, size_t n)
{
    unsigned char       *d = dst;
    const unsigned char *s = src;
    while (n--)
        *d++ = *s++;
    return dst;
}
