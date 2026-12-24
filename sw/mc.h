// mc.h — MMIO map and helpers for programs on the MC-RISCV HI core.
#ifndef MC_H
#define MC_H
#include <stdint.h>

#define IO_PUTC    (*(volatile uint32_t *)0x10000000)
#define IO_HALT    (*(volatile uint32_t *)0x10000004)
#define IO_REPORT  (*(volatile uint32_t *)0x10000008)   // value -> testbench log

#define MC_POLICY  (*(volatile uint32_t *)0x11000000)   // 0 RR, 1 FP, 2 MC
#define MC_MODE    (*(volatile uint32_t *)0x11000004)   // 0 LO, 1 HI
#define MC_PERIOD  (*(volatile uint32_t *)0x11000008)
#define MC_CRIT    (*(volatile uint32_t *)0x1100000C)
#define MC_SWITCH  (*(volatile uint32_t *)0x11000010)
#define MC_BUDGET(i) (*(volatile uint32_t *)(0x11000020 + 4 * (i)))

#define BM_START    (*(volatile uint32_t *)0x12000000)  // job starts
#define BM_STOP     (*(volatile uint32_t *)0x12000004)  // job ends
#define BM_BUDGET   (*(volatile uint32_t *)0x12000008)  // C_LO, cycles
#define BM_CFG      (*(volatile uint32_t *)0x1200000C)  // bit0 HW_SWITCH, bit1 AUTO_RETURN
#define BM_ELAPSED  (*(volatile uint32_t *)0x12000010)
#define BM_OVERRUNS (*(volatile uint32_t *)0x12000014)
#define BM_STATUS   (*(volatile uint32_t *)0x12000018)

// shared memory: the HI region is 0x2000_0000 .. 0x2000_0FFF (1024 words)
#define SHARED_HI  ((volatile int32_t *)0x20000000)

static inline uint32_t rdcycle(void) {
    uint32_t c; __asm__ volatile ("csrr %0, mcycle" : "=r"(c)); return c;
}

static inline void putch(char c) { IO_PUTC = (uint32_t)c; }
static inline void puts_(const char *s) { while (*s) putch(*s++); }
static inline void putu(uint32_t v) {
    char b[11]; int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) putch(b[--n]);
}
#endif
