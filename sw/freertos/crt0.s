# crt0.s for FreeRTOS on MC-RISCV: copy .data to shared memory, zero the
# private (.lbss) and shared (.bss) zero-initialised data, call main, halt.
    .section .text.init
    .globl _start
_start:
    la   sp, _stack_top
    la   t0, _data_lma
    la   t1, _data_start
    la   t2, _data_end
1:  bge  t1, t2, 2f
    lw   t3, 0(t0)
    sw   t3, 0(t1)
    addi t0, t0, 4
    addi t1, t1, 4
    j    1b
2:  la   t0, _lbss_start
    la   t1, _lbss_end
3:  bge  t0, t1, 4f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    3b
4:  la   t0, _bss_start
    la   t1, _bss_end
5:  bge  t0, t1, 6f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    5b
6:  call main
    li   t0, 0x10000004       # halt, exit code = main's return value
    sw   a0, 0(t0)
7:  j    7b
