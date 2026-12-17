#ifndef DHRY_RUNTIME_H
#define DHRY_RUNTIME_H
#include <stddef.h>
#include <stdint.h>
typedef uint64_t uint64;
void printf(const char *fmt, ...);
void *malloc(unsigned int size);
void exit(int status) __attribute__((noreturn));
char *strcpy(char *dst, const char *src);
int strcmp(const char *a, const char *b);
void *memcpy(void *dst, const void *src, size_t n);
#endif
