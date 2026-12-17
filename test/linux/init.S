/* initramfs の /init.
 * [2026-12-15] /dev/fb0 (simple-framebuffer, 640x480 RGB565) にテスト模様を書いてから,
 * コンソールに 1 行出し, シミュレータ (test/coremark/sim.cpp, sim/ext_system/sim_main.cpp) の終了文字列を出す.
 *
 * テスト模様 (sim/ext_system/sim_main.cpp の expected_pixel と同じ式):
 *   r = (x >> 4) & 31, g = (y >> 3) & 63, b = ((x ^ y) >> 3) & 31
 *   pixel = (r << 11) | (g << 5) | b
 */
#define FB_WIDTH  640
#define FB_HEIGHT 480

.section .text
.globl _start
_start:
    /* fd = openat(AT_FDCWD, "/dev/fb0", O_WRONLY) */
    li a0, -100
    la a1, fb_path
    li a2, 1
    li a3, 0
    li a7, 56
    ecall
    li s2, 0                  /* 失敗した段階 0: open */
    mv s3, a0
    bltz a0, fb_fail
    mv s0, a0

    li s1, 0                  /* y */
row_loop:
    la t0, row_buf
    li t1, 0                  /* x */
pixel_loop:
    srli t2, t1, 4            /* r = (x >> 4) & 31 */
    andi t2, t2, 31
    srli t3, s1, 3            /* g = (y >> 3) & 63 */
    andi t3, t3, 63
    xor t4, t1, s1            /* b = ((x ^ y) >> 3) & 31 */
    srli t4, t4, 3
    andi t4, t4, 31
    slli t2, t2, 11
    slli t3, t3, 5
    or t2, t2, t3
    or t2, t2, t4
    sh t2, 0(t0)
    addi t0, t0, 2
    addi t1, t1, 1
    li t5, FB_WIDTH
    blt t1, t5, pixel_loop

    /* write(fd, row_buf, 1280). /dev/fb0 は書いた分だけ先に進む. */
    mv a0, s0
    la a1, row_buf
    li a2, FB_WIDTH * 2
    li a7, 64
    ecall
    li t5, FB_WIDTH * 2
    li s2, 1                  /* 失敗した段階 1: write */
    mv s3, a0
    bne a0, t5, fb_fail

    addi s1, s1, 1
    li t5, FB_HEIGHT
    blt s1, t5, row_loop

    /* フレームバッファはD$を通さずに外部リンクへ書き込まれる(MemoryLayout.svhのFB_BASE)ので,書き戻しは不要. */

    la a1, fb_ok_msg
    la a2, fb_ok_msg_end
    j print_and_finish

fb_fail:
    /* "HIBACHI framebuffer FAILED stage=S ret=XXXXXXXXXXXXXXXX y=YYYY" を出す (16進).
     * 書き換える文字列は .bss に置き,.rodata の雛形から写す.
     * (.data を持つと exec 時にカーネルが padzero でページの残りを消すが,そこで EFAULT になったため) */
    la t0, fb_fail_tmpl
    la t1, fb_fail_msg
    la t2, fb_fail_tmpl_end
6:
    lbu t3, 0(t0)
    sb t3, 0(t1)
    addi t0, t0, 1
    addi t1, t1, 1
    bltu t0, t2, 6b
    la t0, fail_stage
    addi t1, s2, '0'
    sb t1, 0(t0)
    la t0, fail_ret
    mv t1, s3
    li t2, 16
    call put_hex
    la t0, fail_y
    mv t1, s1
    li t2, 4
    call put_hex
    la a1, fb_fail_msg
    la a2, fb_fail_msg_end

print_and_finish:
    li a0, 1
    sub a2, a2, a1
    li a7, 64            /* write */
    ecall

    li a0, 1
    la a1, message
    la a2, message_end
    sub a2, a2, a1
    li a7, 64            /* write */
    ecall
1:
    li a7, 124           /* sched_yield */
    ecall
    j 1b

/* t1 の下位 t2 桁を16進で t0 から書く */
put_hex:
    add t0, t0, t2
3:
    addi t0, t0, -1
    andi t3, t1, 15
    li t4, 10
    blt t3, t4, 4f
    addi t3, t3, 'a' - 10
    j 5f
4:
    addi t3, t3, '0'
5:
    sb t3, 0(t0)
    srli t1, t1, 4
    addi t2, t2, -1
    bnez t2, 3b
    ret

.section .rodata
fb_path:
    .asciz "/dev/fb0"
fb_ok_msg:
    .ascii "HIBACHI framebuffer pattern written\n"
fb_ok_msg_end:
message:
    .ascii "HIBACHI Linux userspace reached\n"
    .ascii "COREMARK_EXIT status=0\n"
message_end:

.section .rodata
fb_fail_tmpl:
    .ascii "HIBACHI framebuffer FAILED stage=? ret=???????????????? y=????\n"
fb_fail_tmpl_end:

.section .bss
/* fb_fail_tmpl と同じ配置 */
fb_fail_msg:
    .space 33
fail_stage:
    .space 6
fail_ret:
    .space 19
fail_y:
    .space 5
fb_fail_msg_end:

.balign 8
row_buf:
    .space FB_WIDTH * 2
