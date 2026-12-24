/* link.ld for FreeRTOS on the MC-RISCV HI core.
   Local RAM (private, 1 cycle): code, read-only data, the kernel's own data
   (every object file named k_*.o: its .data/.bss), sections .local*, task
   stacks / TCBs placed there by the application, and the ISR stack.
   Shared memory (through the MC arbiter): the application's writable globals.
   With KERNEL_SHARED the build renames the kernel objects (no k_ prefix), so
   the kernel's data go to shared memory too (all globals shared, as in the
   TACLeBench runs). */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
    RAM    (rwx) : ORIGIN = 0x00000000, LENGTH = 128K
    SHARED (rw)  : ORIGIN = 0x20000000, LENGTH = 64K
}

SECTIONS {
    .text : { *(.text.init) *(.text*) } > RAM
    .rodata : { *(.rodata*) *(.srodata*) } > RAM

    /* private initialised data: loaded in place */
    .ldata : ALIGN(4) { *k_*.o(.data* .sdata*) *(.local.data*) } > RAM

    .data : ALIGN(4) {
        _data_start = .;
        *(.data*) *(.sdata*)
        . = ALIGN(4);
        _data_end = .;
    } > SHARED AT > RAM
    _data_lma = LOADADDR(.data);
    _code_end = _data_lma + (_data_end - _data_start);

    /* private zero-initialised data: after the image, zeroed by crt0 */
    .lbss _code_end (NOLOAD) : ALIGN(16) {
        _lbss_start = .;
        *k_*.o(.sbss* .bss* COMMON) *(.local.bss*)
        . = ALIGN(16);
        _lbss_end = .;
    } > RAM

    .bss (NOLOAD) : ALIGN(4) {
        _bss_start = .;
        *(.sbss*) *(.scommon) *(.bss*) *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > SHARED

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);   /* main stack, then the ISR stack (top 4 KB) */
    __freertos_irq_stack_top = _stack_top;
    /* the rest of the local RAM: the stack of the HI task (tacle_rtos.c) */
    _free_start = _lbss_end;
    _free_end   = _stack_top - 0x1000;
    ASSERT(_free_end - _free_start >= 0x2000, "image + private data leave < 8 KB for the HI task stack")
}
