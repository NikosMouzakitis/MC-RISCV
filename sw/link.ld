/* link.ld — memory layout for our tiny core. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
    RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 64K
}

SECTIONS {
    . = 0x00000000;

    .text : {
        *(.text.init)     /* _start must be first, at address 0 */
        *(.text*)
    } > RAM

    .rodata : { *(.rodata*) } > RAM
    /* MC-RISCV fix: small-data sections (.sdata/.sbss) were not listed, so
       small globals landed outside the zeroed .bss range. */
    .data   : { *(.data*) *(.sdata*) } > RAM

    .bss : {
        . = ALIGN(4);
        _bss_start = .;
        *(.sbss*)
        *(.scommon)
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > RAM

    . = ALIGN(16);
    . = . + 0x1000;         /* 4 KB of stack space */
    _stack_top = .;
}
