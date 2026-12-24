// hi_task.c — the HI-criticality task: a periodic sensor-filter job.
//
// Each job (think: one activation of a control loop)
//   1. reads NS input samples from SHARED memory (sensor buffer)
//   2. smooths them with a 5-tap binomial filter [1 4 6 4 1]/16
//      (shift-and-add fixed point, local registers only)
//   3. writes NS filtered outputs back to SHARED memory (actuator buffer)
// That is 2*NS shared accesses per job plus ~20 local instructions per
// sample, so the job's time depends on how fast the shared bus serves it.
//
// Overrun handling (mixed criticality): every job is bracketed by
// BM_START / BM_STOP so the hardware budget monitor knows when it runs.
//   * hardware monitor (BM_CFG = HW_SWITCH|AUTO_RETURN): nothing to do in C,
//     the monitor switches the arbiter to HI mode at C_LO cycles by itself.
//   * software monitor (compile with -DSW_POLL=K): the job itself reads
//     mcycle every K samples and writes MC_MODE = 1 once C_LO has passed.
//     This is the software baseline the hardware is compared against.
//   * interrupt-driven software monitor (compile with -DSW_IRQ): at job start
//     the CLINT timer is set to fire at C_LO; its handler writes MC_MODE = 1.
//     The fair software opponent: no polling cost inside the job.
//   * critical sections (compile with -DCRIT=K, K a power of two <= NS):
//     the samples are processed in blocks of K with interrupts disabled
//     (mstatus.MIE = 0) around each block, as an RTOS critical section or an
//     "update the actuator buffer atomically" would do. Same work, only the
//     masking granularity changes. A software monitor cannot run inside a
//     block; the hardware monitor does not care.
//
// The job is executed NJOBS times; each job's execution time in cycles
// (from mcycle) is sent to the testbench via IO_REPORT. The testbench takes
// the maximum = observed WCET of the job under the configured interference.
#include "mc.h"

#define NS    128     // samples per job
#define NJOBS 10

static volatile int32_t *const in  = SHARED_HI;          // words   0..127
static volatile int32_t *const out = SHARED_HI + 256;    // words 256..383

static inline int32_t smooth(int32_t x0, int32_t x1, int32_t x2, int32_t x3, int32_t x4) {
    // (x0 + 4*x1 + 6*x2 + 4*x3 + x4) / 16, without the multiplier
    return (x0 + (x1 << 2) + (x2 << 2) + (x2 << 1) + (x3 << 2) + x4) >> 4;
}

#if defined(SW_POLL) || defined(SW_IRQ)
static volatile int switched;                     // this job entered HI mode
#endif

#ifdef SW_IRQ
#define MTIMECMP_LO (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI (*(volatile uint32_t *)0x02004004)
#define MTIME_LO    (*(volatile uint32_t *)0x0200BFF8)
// timer handler = the software budget monitor
void __attribute__((interrupt("machine"), aligned(4))) budget_irq(void) {
    MC_MODE = 1;                                  // enter HI mode
    switched = 1;
    MTIMECMP_HI = 0xFFFFFFFF;                     // one shot: disarm
}
#endif

static void job(uint32_t t0) {
    int32_t x1 = 0, x2 = 0, x3 = 0, x4 = 0;
#ifdef SW_POLL
    uint32_t c_lo = BM_BUDGET;
    int k = SW_POLL;
#endif
#ifndef CRIT
#define BLK NS                                    // one block, never masked
#else
#define BLK CRIT
    _Static_assert(CRIT > 0 && CRIT <= NS && (NS % CRIT) == 0, "CRIT must divide NS");
#endif
    for (int b = 0; b < NS; b += BLK) {
#ifdef CRIT
        __asm__ volatile ("csrc mstatus, %0" :: "r"(1u << 3) : "memory");  // enter critical section
#endif
        for (int n = b; n < b + BLK; n++) {
            int32_t x0 = in[n];                   // shared read
            out[n] = smooth(x0, x1, x2, x3, x4);  // shared write
            x4 = x3; x3 = x2; x2 = x1; x1 = x0;   // local
#ifdef SW_POLL
            if (--k == 0) {                       // software budget check
                k = SW_POLL;
                if (!switched && rdcycle() - t0 >= c_lo) { MC_MODE = 1; switched = 1; }
            }
#endif
        }
#ifdef CRIT
        __asm__ volatile ("csrs mstatus, %0" :: "r"(1u << 3) : "memory");  // leave critical section
#endif
    }
    (void)t0;
}

static int32_t sample(int n) { return n < 0 ? 0 : (n * 37) & 0xFF; }

int main(void) {
#ifdef SW_IRQ
    __asm__ volatile ("csrw mtvec, %0" :: "r"(budget_irq));
    __asm__ volatile ("csrw mie, %0"   :: "r"(1u << 7));    // MTIE
    __asm__ volatile ("csrs mstatus, %0" :: "r"(1u << 3));  // MIE
#elif defined(CRIT)
    // same masking pattern as the SW_IRQ build, so mstatus.MIE is meaningful
    __asm__ volatile ("csrs mstatus, %0" :: "r"(1u << 3));
#endif
    // the "sensor" fills the input buffer once
    for (int n = 0; n < NS; n++) in[n] = sample(n);

    puts_("HI task: policy="); putu(MC_POLICY);
    puts_(" mode=");           putu(MC_MODE);
    puts_(" period=");         putu(MC_PERIOD);
    puts_("\n");

    for (int j = 0; j < NJOBS; j++) {
#ifdef SW_IRQ
        // read the time BEFORE marking the start, so the software timer never
        // fires later than the hardware's overrun instant (favours software)
        uint32_t tnow = MTIME_LO;
        MTIMECMP_HI = 0xFFFFFFFF; MTIMECMP_LO = tnow + BM_BUDGET; MTIMECMP_HI = 0;
#endif
        BM_START = 1;
        uint32_t t0 = rdcycle();
        job(t0);
        uint32_t t1 = rdcycle();
        BM_STOP = 1;
#ifdef SW_IRQ
        MTIMECMP_HI = 0xFFFFFFFF;                 // disarm if it did not fire
#endif
#if defined(SW_POLL) || defined(SW_IRQ)
        if (switched) { MC_MODE = 0; switched = 0; }  // back to LO mode
#endif
        IO_REPORT = t1 - t0;
        puts_("  job "); putu(j); puts_(": "); putu(t1 - t0); puts_(" cycles\n");
    }

    // self-check: compare one output with a local recomputation
    int32_t ref = smooth(sample(10), sample(9), sample(8), sample(7), sample(6));
    if (out[10] != ref) { puts_("CHECK FAILED\n"); IO_HALT = 3; }
    puts_("check ok\n");
    return 0;
}
