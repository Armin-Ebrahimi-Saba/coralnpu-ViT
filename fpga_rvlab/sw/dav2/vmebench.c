#include <stdint.h>
#include <stdio.h>
#include "vme.h"
void uart_init(void);
extern volatile uint32_t *const st;
static inline uint32_t mcyc(void) { uint32_t t; __asm__ volatile("csrr %0, mcycle" : "=r"(t)); return t; }
#define K 384
static int8_t  A_s[K * TE] __attribute__((aligned(16)));    /* SRAM */
static uint8_t B_s[K * TE] __attribute__((aligned(16)));
static int32_t C[TE * TE] __attribute__((aligned(16)));
static int run(const int8_t *A, const uint8_t *B, const char *where)
{
  uint32_t t0 = mcyc();
  vme_cfg_moves(); vme_zero0();
  vme_cfg_mm(3);
  for (int k = 0; k < K; k += 3) vme_step3(A + k * TE, B + k * TE);
  uint32_t t1 = mcyc();
  vme_cfg_moves();
  for (int i = 0; i < TE; i++) vme_store_row(i, C + i * TE);
  uint32_t t2 = mcyc();
  int bad = 0;
  for (int i = 0; i < TE; i++) for (int j = 0; j < TE; j++) {
    int32_t s = 0;
    for (int k = 0; k < K; k++) s += (int32_t)A[k * TE + i] * (int32_t)B[k * TE + j];
    if (s != C[i * TE + j]) { if (bad < 3) printf("  C[%d][%d]=%ld exp %ld\n", i, j, (long)C[i*TE+j], (long)s); bad++; }
  }
  unsigned macs = K * TE * TE;
  printf("%s: matmul %lu cycles (%u.%03u c/MAC, %lu c/vtmms), readout %lu, bad %d\n", where,
         (unsigned long)(t1 - t0), (unsigned)((t1 - t0) / macs), (unsigned)((t1 - t0) * 1000ull / macs % 1000),
         (unsigned long)((t1 - t0) / (K / 3)), (unsigned long)(t2 - t1), bad);
  return bad;
}
int main(void)
{
  uart_init();
  st[0] = 0xB0070002;
  int8_t *A_d = (int8_t *)0x10000; uint8_t *B_d = (uint8_t *)(0x10000 + K * TE);
  for (int i = 0; i < K * TE; i++) {
    A_s[i] = (int8_t)((i * 37 + 11) % 255 - 127); B_s[i] = (uint8_t)((i * 53 + 7) % 256);
    A_d[i] = A_s[i]; B_d[i] = B_s[i];
  }
  printf("VME bench, K=%d\n", K);
  int bad = run(A_d, B_d, "DTCM");
  bad += run(A_s, B_s, "SRAM");
  printf("total bad %d\n", bad);
  fflush(stdout);
  st[0] = 0xD0DEC0DE;
  for (;;) __asm__ volatile("wfi");
}
