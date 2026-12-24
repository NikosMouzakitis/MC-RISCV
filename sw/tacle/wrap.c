// wrap.c -- runs one TACLeBench program as the HI task of MC-RISCV.
// Build with -DBENCH=<name> and -Dmain=tacle_entry on the benchmark sources.
//   1. the benchmark's own main (init + main + return check) once: correctness
//   2. NJOBS jobs: <name>_init() outside the job, then
//      BM_START ; <name>_main() ; BM_STOP, the job time sent to the testbench
#include "../mc.h"
#ifndef NJOBS
#define NJOBS 2
#endif
#define CAT2(a, b) a##b
#define CAT(a, b) CAT2(a, b)
void CAT(BENCH, _init)(void);
void CAT(BENCH, _main)(void);
int tacle_entry(void);

// freestanding helpers gcc may call for struct copies / initialisers (weak:
// a benchmark's own definition wins), and stubs for the few library calls
// some benchmarks make (printf output is discarded)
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

// TICK=<cycles>: a periodic timer interrupt, like an RTOS tick, enabled for
// the whole run (interrupts ON). The handler re-arms the CLINT timer (device
// registers, not shared memory) first and then updates the tick count
// (kernel data in .bss, i.e. shared memory). Its first shared access comes
// late in the handler, which the request lookahead needs (side_table.py
// --handler checks it).
#ifdef TICK
#define MTIMECMP_LO (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI (*(volatile uint32_t *)0x02004004)
#define MTIME_LO    (*(volatile uint32_t *)0x0200BFF8)
#define MTIME_HI    (*(volatile uint32_t *)0x0200BFFC)
// TICK64: the compare value is kept in 64 bits. Without it the upper half is always 0 and a
// run of more than 2^32 cycles stays in the handler for ever.
#ifdef TICK64
#define HI_OF(hi, old, new) ((hi) + ((new) < (old)))
#else
#define HI_OF(hi, old, new) 0
#endif
// The handler's data live in .data, placed before .bss: a driver's data are
// its own, not next to an application's arrays (a program that overruns its
// .bss arrays, such as anagram run several times, must not change them).
#define HDATA __attribute__((section(".data")))
volatile uint32_t tacle_ticks HDATA;
#ifdef TICK_HEAVY
// ADC/motor-control-like handler: reads 16 samples from a shared buffer (a
// DMA'd ADC frame), runs a small fixed-point filter / PI step, and writes 4
// duty values back to shared memory. Straight line (unrolled).
volatile int32_t tacle_adc[16] HDATA, tacle_duty[4] HDATA;
static int32_t tacle_integ HDATA;
#endif
void __attribute__((interrupt("machine"), aligned(4))) tacle_tick(void) {
#if defined(TICK_EARLY) && !defined(TICK_VEC)
    tacle_ticks++;          // fault-injection variant: shared access first
#endif
#ifdef TICK64
    uint32_t hi = MTIMECMP_HI, old = MTIMECMP_LO, next = old + TICK;
#else
    uint32_t next = MTIMECMP_LO + TICK;
#endif
    MTIMECMP_HI = 0xFFFFFFFF;
    MTIMECMP_LO = next;
    MTIMECMP_HI = HI_OF(hi, old, next);
#if !defined(TICK_EARLY) || defined(TICK_VEC)
    tacle_ticks++;
#endif
#ifdef TICK_HEAVY
    int32_t s = 0, d = 0;
#pragma GCC unroll 16
    for (int i = 0; i < 16; i++) { int32_t v = tacle_adc[i]; s += v; d += (i & 1) ? -v : v; }
    int32_t err = (s >> 4) - 2048;
    tacle_integ += err >> 3;
    int32_t u = (err << 1) + tacle_integ;
    tacle_duty[0] = u; tacle_duty[1] = u + d; tacle_duty[2] = u - d; tacle_duty[3] = s;
#endif
}
// the periodic HI task is released by the tick: each job starts in phase
// with it (tick_phase right before BM_START), as under an RTOS
// (interrupts off meanwhile: a tick taken between reading mtime and the job
// start would shift the job against the tick schedule)
static void tick_phase(void) {
    __asm__ volatile ("csrc mstatus, %0" :: "r"(1u << 3));
#ifdef TICK64
    uint32_t hi, old;
    do { hi = MTIME_HI; old = MTIME_LO; } while (hi != MTIME_HI);
    uint32_t next = old + TICK;
#else
    uint32_t next = MTIME_LO + TICK;
#endif
    MTIMECMP_HI = 0xFFFFFFFF;
    MTIMECMP_LO = next;
    MTIMECMP_HI = HI_OF(hi, old, next);
    __asm__ volatile ("csrs mstatus, %0" :: "r"(1u << 3));
}
#ifdef TICK_VEC
// Vectored mtvec (Ibex has no direct mode): a 256-byte aligned table, the
// machine timer interrupt (cause 7) enters at base + 0x1C and jumps to the
// handler; every other slot spins (only MTIE is enabled). The request
// lookahead takes the slot as the handler entry (side_table.py --handler
// tacle_vec_mti; the core reports base + 0x1C while mie = MTIE only).
#ifdef TICK_EARLY
// fault-injection variant: the slot enters a stub whose 4th instruction (5th
// from the entry) reads shared memory, then the handler runs as usual
#define TICK_VEC_TARGET "tacle_tick_early"
__asm__(".section .text\n.balign 4\ntacle_tick_early:\n"
        "addi sp, sp, -16\nsw a5, 12(sp)\nlui a5, %hi(tacle_ticks)\nlw a5, %lo(tacle_ticks)(a5)\n"
        "lw a5, 12(sp)\naddi sp, sp, 16\nj tacle_tick\n.text\n");
#else
#define TICK_VEC_TARGET "tacle_tick"
#endif
__asm__(".section .text\n.balign 256\n.globl tacle_vec\ntacle_vec:\n"
        ".rept 7\nj .\n.endr\n"
        ".globl tacle_vec_mti\ntacle_vec_mti:\nj " TICK_VEC_TARGET "\n"
        ".rept 24\nj .\n.endr\n.text\n");
extern char tacle_vec[];
#endif
static void tick_start(void) {
#ifdef TICK_WRAP                    // test: 2^32 is crossed TICK_WRAP cycles after the start
    MTIME_LO = -(uint32_t)TICK_WRAP;
#endif
    tick_phase();
#ifdef TICK_VEC
    __asm__ volatile ("csrw mtvec, %0" :: "r"((uint32_t)tacle_vec | 1u)); // vectored mode
#else
    __asm__ volatile ("csrw mtvec, %0" :: "r"(tacle_tick));   // direct mode
#endif
    __asm__ volatile ("csrw mie, %0"   :: "r"(1u << 7));      // MTIE
    __asm__ volatile ("csrs mstatus, %0" :: "r"(1u << 3));    // MIE
}
#endif

#define STR2(x) #x
#define STR(x) STR2(x)

int main(void) {
#ifdef TICK
    tick_start();
#endif
    int rc = tacle_entry();
    puts_("TACLeBench " STR(BENCH) ": self-check "); putu((uint32_t)rc); puts_("\n");
    for (int j = 0; j < NJOBS; j++) {
        CAT(BENCH, _init)();
#ifdef TICK
        tick_phase();
#endif
        BM_START = 1;
        uint32_t t0 = rdcycle();
        CAT(BENCH, _main)();
        uint32_t t1 = rdcycle();
        BM_STOP = 1;
        IO_REPORT = t1 - t0;
        puts_("  job "); putu(j); puts_(": "); putu(t1 - t0); puts_(" cycles\n");
    }
#ifdef TICK
    puts_("ticks "); putu(tacle_ticks); puts_("\n");
#endif
    if (rc != 0) { puts_("CHECK FAILED\n"); return 3; }
    puts_("check ok\n");
    return 0;
}
