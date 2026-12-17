// Input byte 'Z' must produce a UART interrupt on PLIC source 10.
.section .text
.globl _start
_start:
    li s0, 0x10000000
    li s1, 0x0c000000
    li s2, 0x0c002080
    li s3, 0x0c201004
    li s4, 0x10002000
    li t0, 1
    sw t0, 40(s1)
    sb t0, 1(s0)
    li t0, 1024
    sw t0, 0(s2)
1:
    lw t0, 0(s3)
    beqz t0, 1b
    li t1, 10
    bne t0, t1, fail
    lbu t2, 0(s0)
    li t1, 'Z'
    bne t2, t1, fail
    sw t0, 0(s3)
    lw t0, 0(s3)
    bnez t0, fail

    // ECDSA MMIO. 7 * 9 mod 17 = 12.
    li t0, 17
    sw t0, 16(s4)
    li t0, 7
    sw t0, 32(s4)
    li t0, 9
    sw t0, 48(s4)
    li t0, 1
    sw t0, 0(s4)
2:
    lw t0, 4(s4)
    beqz t0, 2b
    lw t0, 64(s4)
    li t1, 12
    bne t0, t1, fail
    li t0, 'O'
    sb t0, 0(s0)
    li t0, 'K'
    j emit
fail:
    li t0, 'F'
emit:
    sb t0, 0(s0)
    li t0, 10
    sb t0, 0(s0)
3:  j 3b
