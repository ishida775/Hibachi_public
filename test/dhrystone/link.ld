OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.start) *(.text .text.*) }
  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) }
  .data : {
    __global_pointer$ = . + 0x800;
    *(.data .data.* .sdata .sdata.*)
  }
  . = ALIGN(8);
  __bss_start = .;
  .bss : { *(.bss .bss.* .sbss .sbss.*) *(COMMON) }
  . = ALIGN(8);
  __bss_end = .;
  __stack_top = 0x80080000;
  ASSERT(__bss_end < 0x80070000, "benchmark overlaps stack")
}
