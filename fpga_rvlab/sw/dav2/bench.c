/* Microbenchmarks: what one instruction / load / store costs on this board. */
#include <stdint.h>
#include <stdio.h>
uint64_t cycles64(void);
void uart_init(void);
extern volatile uint32_t *const st;
#define N 1024
#define LOOP8(body) for (int i = 0; i < N; i++) { body body body body body body body body }

__attribute__((noinline)) static uint32_t alu_sram(void)
{ uint32_t a = 1; uint64_t t = cycles64(); LOOP8(__asm__ volatile("addi %0,%0,1" : "+r"(a));) return (uint32_t)(cycles64() - t); }
__attribute__((noinline, section(".text.itcm"))) static uint32_t alu_itcm(void)
{ uint32_t a = 1; uint32_t t0, t1; __asm__ volatile("csrr %0, mcycle" : "=r"(t0));
  LOOP8(__asm__ volatile("addi %0,%0,1" : "+r"(a));)
  __asm__ volatile("csrr %0, mcycle" : "=r"(t1)); return t1 - t0; }
__attribute__((noinline, section(".text.itcm"))) static uint32_t loads(volatile uint32_t *p, int stride_words)
{ uint32_t s = 0, t0, t1; __asm__ volatile("csrr %0, mcycle" : "=r"(t0));
  for (int i = 0; i < N; i++) s += p[i * stride_words];
  __asm__ volatile("csrr %0, mcycle" : "=r"(t1)); st[15] = s; return t1 - t0; }
__attribute__((noinline, section(".text.itcm"))) static uint32_t loads_b(volatile int8_t *p)
{ uint32_t s = 0, t0, t1; __asm__ volatile("csrr %0, mcycle" : "=r"(t0));
  for (int i = 0; i < N; i++) s += p[i];
  __asm__ volatile("csrr %0, mcycle" : "=r"(t1)); st[15] = s; return t1 - t0; }
__attribute__((noinline, section(".text.itcm"))) static uint32_t stores(volatile uint32_t *p)
{ uint32_t t0, t1; __asm__ volatile("csrr %0, mcycle" : "=r"(t0));
  for (int i = 0; i < N; i++) p[i] = i;
  __asm__ volatile("csrr %0, mcycle" : "=r"(t1)); return t1 - t0; }

static uint32_t sram_buf[N] __attribute__((aligned(64)));
int main(void)
{
    uart_init();
    st[0] = 0xB0070002;
    uint32_t r[12];
    r[0] = alu_sram();
    r[1] = alu_itcm();
    r[2] = loads((volatile uint32_t *)0x10000, 1);          /* DTCM */
    r[3] = loads(sram_buf, 1);                              /* SRAM */
    r[4] = loads((volatile uint32_t *)0x83000000, 1);       /* DDR seq, cold */
    r[5] = loads((volatile uint32_t *)0x83000000, 1);       /* DDR seq, warm */
    r[6] = loads((volatile uint32_t *)0x84000000, 1024);    /* DDR 4 KB stride */
    r[7] = loads_b((volatile int8_t *)0x83100000);          /* DDR bytes seq */
    r[8] = stores((volatile uint32_t *)0x10000);
    r[9] = stores(sram_buf);
    r[10] = stores((volatile uint32_t *)0x83200000);
    const char *nm[] = {"8 addi x1024, code in SRAM", "8 addi x1024, code in ITCM",
        "lw x1024 DTCM", "lw x1024 SRAM", "lw x1024 DDR seq cold", "lw x1024 DDR seq warm",
        "lw x1024 DDR 4KB stride", "lb x1024 DDR seq", "sw x1024 DTCM", "sw x1024 SRAM", "sw x1024 DDR seq"};
    for (int i = 0; i < 11; i++) {
        unsigned per = (unsigned)(r[i] * 100u / (i < 2 ? 8 * N : N));
        printf("%-28s %8lu cycles  %u.%02u per op\n", nm[i], (unsigned long)r[i], per / 100, per % 100);
    }
    fflush(stdout);
    st[0] = 0xD0DEC0DE;
    for (;;) __asm__ volatile("wfi");
}
