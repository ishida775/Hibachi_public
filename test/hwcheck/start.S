# [2026-12-20] 実機確認用の小さなプログラム (kernel.bin として 0x80000000 に置く).
    .section .text.start
    .globl _start
_start:
    la sp, _stack_top
    la t0, trap
    csrw mtvec, t0
    # .bss を0にする (メモリの中身に依らないように)
    la t0, _bss_start
    la t1, _bss_end
3:  bgeu t0, t1, 4f
    sd zero, 0(t0)
    addi t0, t0, 8
    j 3b
4:
    call main
1:  wfi
    j 1b

    .align 4
trap:
    call trap_handler
2:  wfi
    j 2b
