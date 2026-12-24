// lo_wrap.c -- a TACLeBench program as the LO task of the second core
// (rtl/lo_core_sys.v). Built with -DBENCH=<name> -Dmain=tacle_entry.
// Runs <name>_init(); <name>_main() forever and reports each finished
// iteration (0x1000_0008, counted by the testbench: LO progress) with its
// self-check: report = iteration number, bit 31 set if <name>_return() != 0.
#include <stdint.h>
#define LO_REPORT (*(volatile uint32_t *)0x10000008)
#define CAT2(a, b) a##b
#define CAT(a, b) CAT2(a, b)
void CAT(BENCH, _init)(void);
void CAT(BENCH, _main)(void);
int CAT(BENCH, _return)(void);

#define WEAK __attribute__((weak))
WEAK int printf(const char *f, ...) { (void)f; return 0; }
WEAK double fabs(double x) { return x < 0 ? -x : x; }
WEAK float fabsf(float x) { return x < 0 ? -x : x; }
WEAK void *memcpy(void *d, const void *s, unsigned n) { char *a = d; const char *b = s; while (n--) *a++ = *b++; return d; }
WEAK void *memmove(void *d, const void *s, unsigned n) {
    char *a = d; const char *b = s;
    if (a < b) while (n--) *a++ = *b++; else { a += n; b += n; while (n--) *--a = *--b; }
    return d;
}
WEAK void *memset(void *d, int c, unsigned n) { char *a = d; while (n--) *a++ = (char)c; return d; }
WEAK int memcmp(const void *x, const void *y, unsigned n) {
    const unsigned char *a = x, *b = y;
    for (; n; n--, a++, b++) if (*a != *b) return *a - *b;
    return 0;
}

int main(void) {
    for (uint32_t n = 1;; n++) {
        CAT(BENCH, _init)();
        CAT(BENCH, _main)();
        LO_REPORT = n | (CAT(BENCH, _return)() ? 0x80000000u : 0);
    }
}
