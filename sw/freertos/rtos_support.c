// rtos_support.c -- the few hooks FreeRTOS needs on MC-RISCV.
#include "FreeRTOS.h"
#include "task.h"
#include <string.h>
#include "../mc.h"

#ifdef RTOS_IBEX
// Ibex has no direct mode: a vectored table (256-byte aligned). Exceptions
// (ecall = yield) enter at base, the machine timer at base + 0x1C; both jump
// to the port's trap handler, which reads mcause. Every other slot spins.
// The request lookahead takes the timer slot as the handler entry
// (side_table.py --handler rtos_vec_mti) while mie enables MTIE alone, so the
// HI task clears MEIE (port.c sets MTIE | MEIE; no external source is used).
__asm__(".section .text\n.balign 256\n.globl rtos_vec\nrtos_vec:\n"
        "j freertos_risc_v_trap_handler\n"
        ".rept 6\nj .\n.endr\n"
        ".globl rtos_vec_mti\nrtos_vec_mti:\nj freertos_risc_v_trap_handler\n"
        ".rept 24\nj .\n.endr\n.text\n");
void rtos_init(void) {
    extern char rtos_vec[];
    __asm__ volatile ("csrw mtvec, %0" :: "r"((uint32_t)rtos_vec | 1u));   // vectored mode
}
void rtos_timer_only(void) { __asm__ volatile ("csrc mie, %0" :: "r"(1u << 11)); }
#else
// the port's trap handler, direct mode (set before the scheduler starts)
void rtos_init(void) {
    extern void freertos_risc_v_trap_handler(void);
    __asm__ volatile ("csrw mtvec, %0" :: "r"(freertos_risc_v_trap_handler));
}
#endif

void rtos_assert_failed(const char *file, int line) {
    __asm__ volatile ("csrc mstatus, 8");
    puts_("ASSERT "); puts_(file); puts_(":"); putu((uint32_t)line); puts_("\n");
    IO_HALT = 2;
    for (;;) ;
}

// an exception that is not an ecall: report and halt
void freertos_risc_v_application_exception_handler(void) {
    uint32_t c, e;
    __asm__ volatile ("csrr %0, mcause" : "=r"(c));
    __asm__ volatile ("csrr %0, mepc" : "=r"(e));
    puts_("EXCEPTION mcause "); putu(c); puts_(" mepc "); putu(e); puts_("\n");
    IO_HALT = 4;
    for (;;) ;
}

void freertos_risc_v_application_interrupt_handler(void) {
    uint32_t c;
    __asm__ volatile ("csrr %0, mcause" : "=r"(c));
    puts_("UNEXPECTED IRQ "); putu(c & 0xff); puts_("\n");
    IO_HALT = 5;
    for (;;) ;
}

// freestanding helpers the kernel uses
#define WEAK __attribute__((weak))
WEAK void *memset(void *d, int c, size_t n) { char *a = d; while (n--) *a++ = (char)c; return d; }
WEAK void *memcpy(void *d, const void *s, size_t n) { char *a = d; const char *b = s; while (n--) *a++ = *b++; return d; }
WEAK size_t strlen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
