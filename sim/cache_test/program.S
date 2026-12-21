.section .text
.globl _start
trap:
    csrr t2, mcause
    li t1, 11
    bne t1, t2, fail
    j check_memory
    .org 0x80
_start:
    lui t0, 0x21
    li t1, 4
    sw t1, 4(t0)
    lw t2, 4(t0)
    bne t1, t2, fail
    lw t2, 0(t0)
    beqz t2, fail

    # Test-only accelerator page. The normal base must not alias it.
    lui t3, 0x20
    lui t4, 0x10002
    li t1, 37
    sw t1, 0x20(t3)
    sw zero, 0x20(t4)
    lw t2, 0x20(t4)
    bnez t2, fail
    lw t2, 0x20(t3)
    bne t1, t2, fail

    # Exercise CTRL, DONE and result with 7 * 9 mod 17 = 12.
    li t1, 17
    sw t1, 0x10(t3)
    li t1, 7
    sw t1, 0x20(t3)
    li t1, 9
    sw t1, 0x30(t3)
    li t1, 1
    sw t1, 0(t3)
wait_done:
    lw t2, 4(t3)
    andi t2, t2, 1
    beqz t2, wait_done
    lw t2, 0x40(t3)
    li t1, 12
    bne t1, t2, fail

    # Trap to IMEM base, then check the DMEM stack boundary.
    ecall
    j fail
check_memory:
    lui sp, 0x14
    mv t3, sp
    li t4, 0x80000000
    sw t1, 0(t4)
    lw t2, 0(t4)
    bnez t2, fail
    lw t2, -4(t3)
    li t1, 42
    bne t1, t2, fail
    sw t1, 0(t3)
    lw t2, 0(t3)
    bnez t2, fail
    lw t2, 0(zero)
    bnez t2, fail
    addi t1, t1, 1
    sw t1, -4(t3)
    lw t2, -4(t3)
    bne t1, t2, fail
    # Fetch from each I$ way and publish RESULT[0] to the tapeout mailbox.
    j way1
fail:
    li t1, 1
    j done
    .org 0x1000
way1:
    j way2
    .org 0x2000
way2:
    j way3
    .org 0x3000
way3:
    lui t3, 0x10
    sw t1, 4(t3)
    lw t2, 4(t3)
    beq t1, t2, success
    j fail
success:
    li t1, 3
done:
    sw t1, 4(t0)
1:  j 1b
