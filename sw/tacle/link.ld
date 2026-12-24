/* link.ld for TACLeBench on the MC-RISCV HI core.
   Code, read-only data and stack: private local RAM (TCM-like, 1 cycle).
   Writable globals (.data/.bss): shared memory, through the MC arbiter.
   .data is loaded with the program image in local RAM and copied by crt0. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
    RAM    (rwx) : ORIGIN = 0x00000000, LENGTH = 128K
    SHARED (rw)  : ORIGIN = 0x20000000, LENGTH = 64K
}

SECTIONS {
    .text : { *(.text.init) *(.text*) } > RAM
    .rodata : { *(.rodata*) *(.srodata*) } > RAM

    .data : ALIGN(4) {
        _data_start = .;
        *(.data*) *(.sdata*)
        . = ALIGN(4);
        _data_end = .;
    } > SHARED AT > RAM
    _data_lma = LOADADDR(.data);

    .bss (NOLOAD) : ALIGN(4) {
        _bss_start = .;
        *(.sbss*) *(.scommon) *(.bss*) *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > SHARED

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);   /* stack grows down from the top of RAM */
    _code_end  = _data_lma + (_data_end - _data_start);
    ASSERT(_code_end <= _stack_top - 0x2000, "code + data image leave < 8 KB of stack")
}
