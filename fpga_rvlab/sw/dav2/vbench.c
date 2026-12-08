/* Vector microbenchmarks for the GEMM kernel design. */
#include <riscv_vector.h>
#include <stdint.h>
#include <stdio.h>
void uart_init(void);
extern volatile uint32_t *const st;
static inline uint32_t mcyc(void) { uint32_t t; __asm__ volatile("csrr %0, mcycle" : "=r"(t)); return t; }

__attribute__((noinline)) static int32_t dot1(const int16_t *a, const int8_t *w, int K)
{
  size_t vl = __riscv_vsetvlmax_e32m4();
  vint32m4_t acc = __riscv_vmv_v_x_i32m4(0, vl);
  for (int k = 0; k < K;) {
    size_t n = __riscv_vsetvl_e16m2(K - k);
    vint16m2_t va = __riscv_vle16_v_i16m2(a + k, n);
    vint16m2_t vw = __riscv_vsext_vf2_i16m2(__riscv_vle8_v_i8m1(w + k, n), n);
    acc = __riscv_vwmacc_vv_i32m4_tu(acc, va, vw, n);
    k += n;
  }
  vl = __riscv_vsetvlmax_e32m4();
  return __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(acc, __riscv_vmv_v_x_i32m1(0, 1), vl));
}
/* 4 activation rows share each weight chunk */
__attribute__((noinline)) static void dot4(const int16_t *a, int lda, const int8_t *w, int K, int32_t *out)
{
  size_t vl = __riscv_vsetvlmax_e32m4();
  vint32m4_t c0 = __riscv_vmv_v_x_i32m4(0, vl), c1 = c0, c2 = c0, c3 = c0;
  for (int k = 0; k < K;) {
    size_t n = __riscv_vsetvl_e16m2(K - k);
    vint16m2_t vw = __riscv_vsext_vf2_i16m2(__riscv_vle8_v_i8m1(w + k, n), n);
    c0 = __riscv_vwmacc_vv_i32m4_tu(c0, __riscv_vle16_v_i16m2(a + k, n), vw, n);
    c1 = __riscv_vwmacc_vv_i32m4_tu(c1, __riscv_vle16_v_i16m2(a + lda + k, n), vw, n);
    c2 = __riscv_vwmacc_vv_i32m4_tu(c2, __riscv_vle16_v_i16m2(a + 2 * lda + k, n), vw, n);
    c3 = __riscv_vwmacc_vv_i32m4_tu(c3, __riscv_vle16_v_i16m2(a + 3 * lda + k, n), vw, n);
    k += n;
  }
  vl = __riscv_vsetvlmax_e32m4();
  vint32m1_t z = __riscv_vmv_v_x_i32m1(0, 1);
  out[0] = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(c0, z, vl));
  out[1] = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(c1, z, vl));
  out[2] = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(c2, z, vl));
  out[3] = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(c3, z, vl));
}
__attribute__((noinline)) static void vcopy8(int8_t *d, const int8_t *s, int n)
{
  for (int i = 0; i < n;) { size_t vl = __riscv_vsetvl_e8m2(n - i); __riscv_vse8_v_i8m2(d + i, __riscv_vle8_v_i8m2(s + i, vl), vl); i += vl; }
}
static int32_t dot_ref(const int16_t *a, const int8_t *w, int K) { int32_t s = 0; for (int k = 0; k < K; k++) s += a[k] * w[k]; return s; }

static int8_t w_sram[2048] __attribute__((aligned(16)));
int main(void)
{
  uart_init();
  st[0] = 0xB0070002;
  int16_t *a = (int16_t *)0x10000;          /* DTCM, 4 rows x 1536 */
  int8_t *w_ddr = (int8_t *)0x83000000;
  for (int i = 0; i < 4 * 1536; i++) a[i] = (int16_t)((i * 37) % 16383 - 8191);
  for (int i = 0; i < 2048; i++) { w_sram[i] = (int8_t)((i * 11) % 255 - 127); w_ddr[i] = w_sram[i]; }
  int K = 1536; uint32_t t; int32_t r, o[4]; int bad = 0;
  t = mcyc(); r = dot1(a, w_sram, K); t = mcyc() - t;
  bad += r != dot_ref(a, w_sram, K);
  printf("dot1 K=%d w in SRAM: %lu cycles = %lu.%02lu c/MAC\n", K, (unsigned long)t, (unsigned long)(t / K), (unsigned long)(t * 100 / K % 100));
  int8_t *w_dtcm = (int8_t *)(0x10000 + 4 * 1536 * 2);
  for (int i = 0; i < K; i++) w_dtcm[i] = w_sram[i];
  t = mcyc(); r = dot1(a, w_dtcm, K); t = mcyc() - t;
  bad += r != dot_ref(a, w_sram, K);
  printf("dot1 K=%d w in DTCM: %lu cycles = %lu.%02lu c/MAC\n", K, (unsigned long)t, (unsigned long)(t / K), (unsigned long)(t * 100 / K % 100));
  t = mcyc(); r = dot1(a, w_ddr, K); t = mcyc() - t;
  bad += r != dot_ref(a, w_sram, K);
  printf("dot1 K=%d w in DDR:  %lu cycles = %lu.%02lu c/MAC\n", K, (unsigned long)t, (unsigned long)(t / K), (unsigned long)(t * 100 / K % 100));
  t = mcyc(); dot4(a, 1536, w_dtcm, K, o); t = mcyc() - t;
  for (int j = 0; j < 4; j++) bad += o[j] != dot_ref(a + j * 1536, w_sram, K);
  printf("dot4 K=%d w in DTCM: %lu cycles = %lu.%02lu c/MAC\n", K, (unsigned long)t, (unsigned long)(t / (4 * K)), (unsigned long)(t * 100 / (4 * K) % 100));
  t = mcyc(); vcopy8(w_sram, w_ddr, 2048); t = mcyc() - t;
  printf("vcopy8 2048 B DDR->SRAM: %lu cycles = %lu.%02lu c/B\n", (unsigned long)t, (unsigned long)(t / 2048), (unsigned long)(t * 100 / 2048 % 100));
  t = mcyc(); vcopy8(w_dtcm, w_ddr, 1536); t = mcyc() - t;
  printf("vcopy8 1536 B DDR->DTCM: %lu cycles = %lu.%02lu c/B\n", (unsigned long)t, (unsigned long)(t / 1536), (unsigned long)(t * 100 / 1536 % 100));
  printf("mismatches: %d\n", bad);
  fflush(stdout);
  st[0] = 0xD0DEC0DE;
  for (;;) __asm__ volatile("wfi");
}
