/* DAv2 engine on CoralNPU, Nexys Video.
 *   ITCM  0x00000000   8 KB  boot code and the hottest kernels (.text.itcm)
 *   DTCM  0x00010000  32 KB  dav2_scratch (the GEMM activation tile)
 *   SRAM  0x20000000 256 KB  code, data, bss, stack; hostio at 0x2003F7C0
 *   DDR3  0x80000000 512 MB  weights, image, arena, result, heap */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY {
  ITCM (rx)  : ORIGIN = 0x00000000, LENGTH = 8K
  DTCM (rw)  : ORIGIN = 0x00010000, LENGTH = 32K
  SRAM (rwx) : ORIGIN = 0x20000000, LENGTH = 256K - 0x840
  /* status block + console ring polled over JTAG while the program runs:
   * in SRAM, because JTAG reads of DDR3 concurrent with CPU stores to
   * DDR3 can deadlock the DDR3 path (seen on the board, 2026-12-07) */
  HOSTIO (rw) : ORIGIN = 0x2003F7C0, LENGTH = 0x840
}
__stack_size = 20K;
SECTIONS {
  .itcm : { KEEP(*(.text.boot)) *(.text.itcm .text.itcm.*) } > ITCM
  .dtcm_bss (NOLOAD) : ALIGN(16) {
    __dtcm_bss_start = .;
    *(.bss.dav2_scratch)
    *(.dtcm .dtcm.*)
    . = ALIGN(4);
    __dtcm_bss_end = .;
  } > DTCM
  .text : ALIGN(16) { *(.text .text.*) } > SRAM
  .rodata : ALIGN(16) { *(.srodata .srodata.* .rodata .rodata.*) } > SRAM
  .init_array : { __init_array_start = .; KEEP(*(SORT(.init_array.*) .init_array)) __init_array_end = .; } > SRAM
  .fini_array : { __fini_array_start = .; KEEP(*(.fini_array*)) __fini_array_end = .; } > SRAM
  .data : ALIGN(16) {
    *(.data .data.*)
    __global_pointer$ = . + 0x800;
    *(.sdata .sdata.*)
  } > SRAM
  .bss (NOLOAD) : ALIGN(16) {
    __bss_start = .;
    *(.sbss .sbss.* .bss .bss.* COMMON)
    . = ALIGN(4);
    __bss_end = .;
  } > SRAM
  .stack (NOLOAD) : ALIGN(16) {
    . += __stack_size;
    __stack_top = .;
  } > SRAM
  .hostio (NOLOAD) : { KEEP(*(.hostio)) } > HOSTIO
  _end = .;
  /DISCARD/ : { *(.comment) *(.riscv.attributes) }
}
