// irq_test.c — tests machine-mode interrupts on the MC-RISCV core.
//
//  T1 CSRs       : mstatus.MPP reads M, mip is read-only, mie keeps only 3/7/11
//  T2 timer      : mtimecmp fires once, mcause = 0x80000007, MIE off inside
//                  the handler, MPIE on, clean return
//  T3 masking    : pending timer with mstatus.MIE = 0 is NOT taken, mip.MTIP
//                  shows it; taken as soon as MIE is set
//  T4 software   : CLINT msip -> mcause 0x80000003
//  T5 external   : test device line -> mcause 0x8000000B
//  T6 priority   : all three pending at once -> taken external, software, timer
//  T7 ecall      : a synchronous exception still works next to interrupts
//  T8 vectored   : mtvec MODE 1 -> timer lands on BASE + 4*7
//  T9 torture    : shared-memory + mul/div workload with a timer interrupt
//                  every 40-103 cycles (the handler also uses the bus and the
//                  divider); result must equal the run without interrupts
//  T10 fast entry: an assembly handler that uses the shared bus and the
//                  divider within its first few instructions, against a main
//                  loop dense in shared accesses and divides. Catches an
//                  interrupt that abandons a half-done instruction: the
//                  handler would then receive the old access's data or the
//                  old divide's result.
// Exit code 0 = all passed, otherwise the number of the failing test.
#include "mc.h"

#define CLINT_MSIP   (*(volatile uint32_t *)0x02000000)
#define MTIMECMP_LO  (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI  (*(volatile uint32_t *)0x02004004)
#define MTIME_LO     (*(volatile uint32_t *)0x0200BFF8)
#define TEST_IRQ     (*(volatile uint32_t *)0x1000000C)

#define csr_read(r)      ({ uint32_t v; __asm__ volatile ("csrr %0, " #r : "=r"(v)); v; })
#define csr_write(r, v)  __asm__ volatile ("csrw " #r ", %0" :: "r"(v))
#define csr_set(r, v)    __asm__ volatile ("csrs " #r ", %0" :: "r"(v))
#define csr_clear(r, v)  __asm__ volatile ("csrc " #r ", %0" :: "r"(v))

#define MSTATUS_MIE  (1u << 3)
#define MSTATUS_MPIE (1u << 7)
#define MIE_MSIE (1u << 3)
#define MIE_MTIE (1u << 7)
#define MIE_MEIE (1u << 11)

static void timer_off(void) { MTIMECMP_HI = 0xFFFFFFFF; MTIMECMP_LO = 0xFFFFFFFF; }
static void timer_in(uint32_t dt) {
    uint32_t t = MTIME_LO + dt;               // simulation stays below 2^32 cycles
    MTIMECMP_HI = 0xFFFFFFFF; MTIMECMP_LO = t; MTIMECMP_HI = 0;
}

static volatile uint32_t n_irq, last_cause, last_mstatus, seq[8], nseq;
static volatile int torture;                  // handler re-arms the timer (T9)
static volatile uint32_t rng = 12345, hscratch;
static volatile int32_t *const SH = SHARED_HI;

static void fail(int t) {
    puts_("FAIL T"); putu(t); puts_(" cause="); putu(last_cause); putch('\n');
    IO_HALT = t;
    for (;;) ;
}

// ---- the trap handler: interrupts and ecall ----
void __attribute__((interrupt("machine"), aligned(4))) trap_handler(void) {
    uint32_t cause = csr_read(mcause);
    last_cause = cause;
    last_mstatus = csr_read(mstatus);
    if (!(cause & 0x80000000u)) {             // exception
        if (cause == 11) csr_write(mepc, csr_read(mepc) + 4);   // skip the ecall
        return;
    }
    n_irq++;
    if (nseq < 8) seq[nseq++] = cause & 0xFF;
    switch (cause & 0xFF) {
    case 3:  CLINT_MSIP = 0; break;
    case 11: TEST_IRQ = 0;   break;
    case 7:
        if (torture) {
            // use the shared bus and the divider inside the handler too
            hscratch = (uint32_t)SH[512] / ((rng & 7) + 1);
            SH[512] = (int32_t)(hscratch + n_irq);
            rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
            timer_in(40 + (rng & 63));
        } else {
            timer_off();
        }
        break;
    }
}

// ---- vectored mode table (T8): entry i at BASE + 4*i ----
static volatile uint32_t vec_hit;
void __attribute__((interrupt("machine"))) vec_timer(void) { vec_hit = 7; timer_off(); }
void __attribute__((interrupt("machine"))) vec_other(void) { vec_hit = 99; CLINT_MSIP = 0; TEST_IRQ = 0; timer_off(); }
__asm__(
    ".section .text\n.balign 64\n.globl vec_table\nvec_table:\n"
    "  j vec_other\n  j vec_other\n  j vec_other\n  j vec_other\n"
    "  j vec_other\n  j vec_other\n  j vec_other\n  j vec_timer\n"
    "  j vec_other\n  j vec_other\n  j vec_other\n  j vec_other\n");
extern char vec_table[];

// ---- T10 handler: shared load + divide right at entry ----
volatile uint32_t fast_cnt, fast_err;
__asm__(
    ".section .text\n.balign 4\n.globl fast_handler\nfast_handler:\n"
    "  addi sp, sp, -16\n  sw t0, 0(sp)\n  sw t1, 4(sp)\n  sw t2, 8(sp)\n"
    "  li   t0, 0x20000804\n"
    "  lw   t1, 0(t0)\n"            // shared load: must read 0x01234567
    "  li   t2, 0x07654321\n"
    "  divu t2, t2, t1\n"           // must be 6
    "  li   t0, 6\n"
    "  beq  t2, t0, 1f\n"
    "  la   t0, fast_err\n  lw t1, 0(t0)\n  addi t1, t1, 1\n  sw t1, 0(t0)\n"
    "1:\n"
    "  la   t0, fast_cnt\n  lw t1, 0(t0)\n  addi t1, t1, 1\n  sw t1, 0(t0)\n"
    "  li   t0, 0x0200BFF8\n  lw t2, 0(t0)\n"       // re-arm: 45..76 cycles
    "  andi t1, t1, 31\n  addi t2, t2, 45\n  add t2, t2, t1\n"
    "  li   t0, 0x02004000\n  sw t2, 0(t0)\n"
    "  lw t0, 0(sp)\n  lw t1, 4(sp)\n  lw t2, 8(sp)\n  addi sp, sp, 16\n"
    "  mret\n");
extern char fast_handler[];

static uint32_t dense(int n) {          // shared loads/stores and divides back to back
    uint32_t acc = 7;
    for (int i = 0; i < 128; i++) SH[i] = i * 5 + 1;
    for (int i = 0; i < n; i++) {
        acc += (uint32_t)SH[i & 127];
        SH[(i + 1) & 127] = (int32_t)acc;
        acc = acc / (uint32_t)((i & 7) + 2) + (uint32_t)i;
    }
    return acc;
}

// ---- T9 workload: deterministic, uses shared memory and mul/div ----
static uint32_t workload(int n) {
    uint32_t acc = 1, loc[16];
    for (int i = 0; i < 16; i++) loc[i] = i * 3 + 1;
    for (int i = 0; i < 256; i++) SH[i] = i;
    for (int i = 0; i < n; i++) {
        SH[i & 255] = (int32_t)acc;                          // shared write
        acc = acc * 1103515245u + (uint32_t)SH[(i * 7) & 255]; // mul + shared read
        acc ^= acc / (uint32_t)((i & 15) + 3);               // divide
        acc += loc[i & 15];
        loc[i & 15] = acc;
    }
    return acc;
}

static void spin(int n) { for (volatile int i = 0; i < n; i++) ; }

int main(void) {
    csr_write(mtvec, (uint32_t)trap_handler);
    timer_off();

    // T1 CSR behaviour
    if ((csr_read(mstatus) & 0x1800) != 0x1800) fail(1);
    csr_write(mip, 0xFFFFFFFF);
    if (csr_read(mip) != 0) fail(1);
    csr_write(mie, 0xFFFFFFFF);
    if (csr_read(mie) != (MIE_MSIE | MIE_MTIE | MIE_MEIE)) fail(1);
    csr_write(mie, 0);
    puts_("T1 csr ok\n");

    // T2 timer interrupt
    csr_write(mie, MIE_MTIE);
    csr_set(mstatus, MSTATUS_MIE);
    timer_in(200);
    while (n_irq == 0) ;
    if (last_cause != 0x80000007u) fail(2);
    if (last_mstatus & MSTATUS_MIE) fail(2);           // MIE cleared in handler
    if (!(last_mstatus & MSTATUS_MPIE)) fail(2);       // MPIE remembers it
    if (!(csr_read(mstatus) & MSTATUS_MIE)) fail(2);   // restored by mret
    spin(50);
    if (n_irq != 1) fail(2);                           // fired exactly once
    puts_("T2 timer ok\n");

    // T3 global mask
    csr_clear(mstatus, MSTATUS_MIE);
    timer_in(10);
    spin(40);
    if (n_irq != 1) fail(3);                           // masked: not taken
    if (!(csr_read(mip) & (1u << 7))) fail(3);         // but pending
    csr_set(mstatus, MSTATUS_MIE);
    if (n_irq != 2) fail(3);                           // taken right away
    puts_("T3 mask ok\n");

    // T4 software interrupt
    csr_write(mie, MIE_MSIE);
    CLINT_MSIP = 1;
    spin(5);
    if (n_irq != 3 || last_cause != 0x80000003u) fail(4);
    puts_("T4 software ok\n");

    // T5 external interrupt
    csr_write(mie, MIE_MEIE);
    TEST_IRQ = 1;
    spin(5);
    if (n_irq != 4 || last_cause != 0x8000000Bu) fail(5);
    puts_("T5 external ok\n");

    // T6 priority: make all three pending with MIE off, then enable
    csr_clear(mstatus, MSTATUS_MIE);
    csr_write(mie, MIE_MSIE | MIE_MTIE | MIE_MEIE);
    nseq = 0;
    timer_in(1); CLINT_MSIP = 1; TEST_IRQ = 1;
    spin(5);
    csr_set(mstatus, MSTATUS_MIE);
    spin(20);
    if (nseq != 3 || seq[0] != 11 || seq[1] != 3 || seq[2] != 7) fail(6);
    puts_("T6 priority ok\n");

    // T7 ecall next to interrupts
    __asm__ volatile ("ecall");
    if (last_cause != 11) fail(7);
    puts_("T7 ecall ok\n");

    // T8 vectored mode
    csr_write(mie, MIE_MTIE);
    csr_write(mtvec, (uint32_t)vec_table | 1);
    timer_in(30);
    spin(60);
    if (vec_hit != 7) fail(8);
    csr_write(mtvec, (uint32_t)trap_handler);
    puts_("T8 vectored ok\n");

    // T9 torture: same result with and without interrupts
    csr_clear(mstatus, MSTATUS_MIE);
    uint32_t ref = workload(400);
    uint32_t before = n_irq;
    torture = 1;
    csr_write(mie, MIE_MTIE);
    timer_in(40);
    csr_set(mstatus, MSTATUS_MIE);
    uint32_t got = workload(400);
    csr_clear(mstatus, MSTATUS_MIE);
    torture = 0; timer_off();
    puts_("T9 torture: "); putu(n_irq - before); puts_(" interrupts, result ");
    puts_(got == ref ? "matches\n" : "DIFFERS\n");
    if (got != ref || n_irq - before < 100) fail(9);

    // T10 fast-entry handler against a dense bus/divide loop
    SH[513] = 0x01234567;
    uint32_t dref = dense(1500);
    csr_write(mtvec, (uint32_t)fast_handler);
    csr_write(mie, MIE_MTIE);
    MTIMECMP_HI = 0xFFFFFFFF; MTIMECMP_LO = MTIME_LO + 50; MTIMECMP_HI = 0;
    csr_set(mstatus, MSTATUS_MIE);
    uint32_t dgot = dense(1500);
    csr_clear(mstatus, MSTATUS_MIE);
    timer_off();
    csr_write(mtvec, (uint32_t)trap_handler);
    puts_("T10 fast entry: "); putu(fast_cnt); puts_(" interrupts, "); putu(fast_err);
    puts_(" wrong handler results, main result ");
    puts_(dgot == dref ? "matches\n" : "DIFFERS\n");
    if (fast_err != 0 || dgot != dref || fast_cnt < 100) fail(10);

    puts_("ALL IRQ TESTS PASSED\n");
    return 0;
}
