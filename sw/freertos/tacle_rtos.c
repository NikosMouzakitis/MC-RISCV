// tacle_rtos.c -- a TACLeBench program as the periodic HI task under FreeRTOS.
// Build: scripts/freertos_build.py --bench <name> (BENCH=<name>, the
// benchmark's main renamed tacle_entry, as sw/tacle/wrap.c).
//   task "hi" (prio 3): runs the benchmark's own main once (self-check), then
//       NJOBS jobs: <name>_init(), then the job is released by the kernel at
//       the next tick (xTaskDelayUntil): BM_START; <name>_main(); BM_STOP.
//       The job time goes to the testbench (IO_REPORT). The tick stays on
//       during the job; the kernel's tick handler runs inside it.
//   task "lo" (prio 1): LO-criticality software on the same core; it runs
//       whenever "hi" waits for its next release, on application data in
//       shared memory, and yields (ecall) now and then.
#include "FreeRTOS.h"
#include "task.h"
#include "../mc.h"
#define MTIME_LO    (*(volatile uint32_t *)0x0200BFF8)
#define MTIMECMP_LO (*(volatile uint32_t *)0x02004000)

#ifndef NJOBS
#define NJOBS 2
#endif
#define CAT2(a, b) a##b
#define CAT(a, b) CAT2(a, b)
#define STR2(x) #x
#define STR(x) STR2(x)
void CAT(BENCH, _init)(void);
void CAT(BENCH, _main)(void);
int tacle_entry(void);
void rtos_init(void);

#define LOCAL __attribute__((section(".local.bss")))
// the HI task's stack: all local RAM left between the private data and the
// ISR stack (link.ld), as the bare-metal runs give the program the rest of RAM
extern StackType_t _free_start[], _free_end[];
static StackType_t st_lo[512] LOCAL;
static StaticTask_t tcb_hi LOCAL, tcb_lo LOCAL;

volatile uint32_t lo_work[64], lo_rounds;           // LO task data: shared memory

// freestanding helpers some benchmarks need (as in sw/tacle/wrap.c)
#define WEAK __attribute__((weak))
WEAK int printf(const char *f, ...) { (void)f; return 0; }
WEAK double fabs(double x) { return x < 0 ? -x : x; }
WEAK float fabsf(float x) { return x < 0 ? -x : x; }
WEAK void *memmove(void *d, const void *s, unsigned n) {
    char *a = d; const char *b = s;
    if (a < b) while (n--) *a++ = *b++; else { a += n; b += n; while (n--) *--a = *--b; }
    return d;
}
WEAK int memcmp(const void *x, const void *y, unsigned n) {
    const unsigned char *a = x, *b = y;
    for (; n; n--, a++, b++) if (*a != *b) return *a - *b;
    return 0;
}

void rtos_timer_only(void);
static void hi_task(void *p) {
    (void)p;
#ifdef RTOS_IBEX
    rtos_timer_only();          // Ibex: MTIE alone (one known handler entry)
#endif
    int rc = tacle_entry();
    puts_("TACLeBench " STR(BENCH) ": self-check "); putu((uint32_t)rc); puts_("\n");
    uint32_t late = 0;
    for (int j = 0; j < NJOBS; j++) {
        CAT(BENCH, _init)();
        TickType_t last = xTaskGetTickCount();
        xTaskDelayUntil(&last, 1);                   // release: at the next tick
        if (xTaskGetTickCount() != last) late++;
        BM_START = 1;
        uint32_t t0 = rdcycle();
        uint32_t ph = MTIME_LO - (MTIMECMP_LO - RTOS_TICK);   // cycles since the release tick
        TickType_t k0 = xTaskGetTickCount();
        CAT(BENCH, _main)();
        uint32_t t1 = rdcycle();
        BM_STOP = 1;
        IO_REPORT = t1 - t0;
        TickType_t k1 = xTaskGetTickCount();
        puts_("  job "); putu(j); puts_(": "); putu(t1 - t0); puts_(" cycles, phase ");
        putu(ph); puts_(", ticks "); putu(k1 - k0); puts_("\n");
    }
    puts_("lo rounds "); putu(lo_rounds); puts_(" late "); putu(late); puts_("\n");
    if (rc != 0) { puts_("CHECK FAILED\n"); IO_HALT = 3; }
    puts_(late ? "LATE RELEASE\n" : "check ok\n");
    IO_HALT = late ? 6 : 0;
    for (;;) ;
}

static void lo_task(void *p) {
    (void)p;
    for (uint32_t i = 0;; i++) {
        lo_work[i & 63] += i;
        if ((i & 255) == 255) { lo_rounds++; taskYIELD(); }
    }
}

int main(void) {
    rtos_init();
    xTaskCreateStatic(hi_task, "hi", (uint32_t)(_free_end - _free_start), NULL, 3, _free_start, &tcb_hi);
    xTaskCreateStatic(lo_task, "lo", 512, NULL, 1, st_lo, &tcb_lo);
    vTaskStartScheduler();
    return 9;
}
