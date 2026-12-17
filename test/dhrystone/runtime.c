#include "dhry_runtime.h"
#include <stdarg.h>

static void putchar_uart(char c)
{
    volatile unsigned char *uart = (volatile unsigned char *)0x10000000UL;
    while (!(uart[5] & 0x20)) {}
    uart[0] = (unsigned char)c;
}
static void number(uint64_t value, unsigned int base)
{
    char buf[32];
    unsigned int n = 0;
    do {
        buf[n++] = "0123456789abcdef"[value % base];
        value /= base;
    } while (value);
    while (n) putchar_uart(buf[--n]);
}
void printf(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    while (*fmt) {
        if (*fmt++ != '%') { putchar_uart(fmt[-1]); continue; }
        int wide = 0;
        while (*fmt == 'l') { wide = 1; ++fmt; }
        char spec = *fmt++;
        if (spec == 's') {
            const char *s = va_arg(ap, const char *);
            while (*s) putchar_uart(*s++);
        } else if (spec == 'c') putchar_uart((char)va_arg(ap, int));
        else if (spec == 'd' || spec == 'i') {
            int64_t value = wide ? va_arg(ap, long) : va_arg(ap, int);
            if (value < 0) putchar_uart('-');
            number(value < 0 ? 0-(uint64_t)value : (uint64_t)value, 10);
        } else if (spec == 'u' || spec == 'x' || spec == 'p') {
            uint64_t value;
            if (spec == 'p') {
                value = (uintptr_t)va_arg(ap, void *);
                putchar_uart('0'); putchar_uart('x');
            } else value = wide ? va_arg(ap, unsigned long) : va_arg(ap, unsigned int);
            number(value, spec == 'u' ? 10 : 16);
        } else if (spec == '%') putchar_uart('%');
    }
    va_end(ap);
}
void *malloc(unsigned int size)
{
    static unsigned char heap[4096] __attribute__((aligned(16)));
    static unsigned int used;
    size = (size + 15U) & ~15U;
    if (size > sizeof(heap) - used) exit(2);
    void *p = heap + used;
    used += size;
    return p;
}
char *strcpy(char *dst, const char *src)
{
    char *result = dst;
    while ((*dst++ = *src++) != 0) {}
    return result;
}
int strcmp(const char *a, const char *b)
{
    while (*a && *a == *b) { ++a; ++b; }
    return (unsigned char)*a - (unsigned char)*b;
}
void *memcpy(void *dst, const void *src, size_t n)
{
    unsigned char *d = dst;
    const unsigned char *s = src;
    while (n--) *d++ = *s++;
    return dst;
}
void exit(int status)
{
    printf("DHRYSTONE_EXIT status=%d\n", status);
    for (;;) asm volatile("j .");
}
void report_trap(uint64_t cause, uint64_t pc, uint64_t value)
{
    printf("DHRYSTONE_TRAP mcause=%lx mepc=%lx mtval=%lx\n", cause, pc, value);
    exit(3);
}
