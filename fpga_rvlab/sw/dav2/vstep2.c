#include <riscv_vector.h>
#include <stdint.h>
#include <stdio.h>
void uart_init(void);
extern volatile uint32_t *const st;
#define STEP(n, s) do { st[10] = (n); printf("step %d %s\n", (n), s); } while (0)
int main(void)
{
  uart_init();
  st[0] = 0xB0070002;
  int16_t *a = (int16_t *)0x10000; int8_t *w = (int8_t *)0x10100;
  for (int i = 0; i < 64; i++) { a[i] = i - 7; w[i] = 3 - i; }
  int32_t r; size_t vl;
  STEP(1, "vsext.vf2 e16m1");
  vl = __riscv_vsetvl_e16m1(4);
  r = __riscv_vmv_x_s_i16m1_i16(__riscv_vsext_vf2_i16m1(__riscv_vle8_v_i8mf2(w + 1, vl), vl)); printf("  -> %ld\n", (long)r);
  STEP(2, "vsext.vf2 e16m2");
  vl = __riscv_vsetvl_e16m2(8);
  r = __riscv_vmv_x_s_i16m2_i16(__riscv_vsext_vf2_i16m2(__riscv_vle8_v_i8m1(w + 1, vl), vl)); printf("  -> %ld\n", (long)r);
  STEP(3, "vwmul e16m1->e32m2");
  vl = __riscv_vsetvl_e16m1(4);
  { vint16m1_t va = __riscv_vle16_v_i16m1(a, vl);
    r = __riscv_vmv_x_s_i32m2_i32(__riscv_vwmul_vv_i32m2(va, va, vl)); printf("  -> %ld\n", (long)r); }
  STEP(4, "vwmacc ta e16m1->e32m2");
  { vint16m1_t va = __riscv_vle16_v_i16m1(a + 8, vl);
    vint32m2_t c = __riscv_vmv_v_x_i32m2(1, vl);
    c = __riscv_vwmacc_vv_i32m2(c, va, va, vl);
    r = __riscv_vmv_x_s_i32m2_i32(c); printf("  -> %ld\n", (long)r); }
  STEP(5, "vwmacc tu e16m1->e32m2");
  { vint16m1_t va = __riscv_vle16_v_i16m1(a + 8, vl);
    vint32m2_t c = __riscv_vmv_v_x_i32m2(1, 4);
    c = __riscv_vwmacc_vv_i32m2_tu(c, va, va, vl);
    r = __riscv_vmv_x_s_i32m2_i32(c); printf("  -> %ld\n", (long)r); }
  STEP(6, "vwmacc e16m2->e32m4");
  vl = __riscv_vsetvl_e16m2(8);
  { vint16m2_t va = __riscv_vle16_v_i16m2(a + 8, vl);
    vint32m4_t c = __riscv_vmv_v_x_i32m4(1, vl);
    c = __riscv_vwmacc_vv_i32m4(c, va, va, vl);
    r = __riscv_vmv_x_s_i32m4_i32(c); printf("  -> %ld\n", (long)r); }
  STEP(7, "vredsum m2");
  vl = __riscv_vsetvl_e32m2(4);
  { vint32m2_t c = __riscv_vmv_v_x_i32m2(3, vl);
    r = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m2_i32m1(c, __riscv_vmv_v_x_i32m1(0, 1), vl)); printf("  -> %ld\n", (long)r); }
  STEP(8, "vredsum m4");
  vl = __riscv_vsetvl_e32m4(8);
  { vint32m4_t c = __riscv_vmv_v_x_i32m4(3, vl);
    r = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m4_i32m1(c, __riscv_vmv_v_x_i32m1(0, 1), vl)); printf("  -> %ld\n", (long)r); }
  STEP(9, "done");
  st[0] = 0xD0DEC0DE;
  for (;;) __asm__ volatile("wfi");
}
