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
  STEP(1, "vmul e32m1");
  vl = __riscv_vsetvl_e32m1(2);
  { vint32m1_t x = __riscv_vmv_v_x_i32m1(7, vl); r = __riscv_vmv_x_s_i32m1_i32(__riscv_vmul_vv_i32m1(x, x, vl)); printf("  -> %ld\n", (long)r); }
  STEP(2, "vmacc e32m1");
  { vint32m1_t x = __riscv_vmv_v_x_i32m1(7, vl), c = __riscv_vmv_v_x_i32m1(1, vl);
    r = __riscv_vmv_x_s_i32m1_i32(__riscv_vmacc_vv_i32m1(c, x, x, vl)); printf("  -> %ld\n", (long)r); }
  STEP(3, "vsext.vf2 e32m2 from e16");
  vl = __riscv_vsetvl_e32m2(4);
  r = __riscv_vmv_x_s_i32m2_i32(__riscv_vsext_vf2_i32m2(__riscv_vle16_v_i16m1(a + 1, vl), vl)); printf("  -> %ld\n", (long)r);
  STEP(4, "vsext.vf4 e32m2 from e8");
  r = __riscv_vmv_x_s_i32m2_i32(__riscv_vsext_vf4_i32m2(__riscv_vle8_v_i8mf2(w + 1, vl), vl)); printf("  -> %ld\n", (long)r);
  STEP(5, "vmacc e32m2");
  { vint32m2_t x = __riscv_vsext_vf2_i32m2(__riscv_vle16_v_i16m1(a + 9, vl), vl);
    vint32m2_t y = __riscv_vsext_vf4_i32m2(__riscv_vle8_v_i8mf2(w + 9, vl), vl);
    vint32m2_t c = __riscv_vmv_v_x_i32m2(1, vl);
    r = __riscv_vmv_x_s_i32m2_i32(__riscv_vmacc_vv_i32m2(c, x, y, vl)); printf("  -> %ld (expect %ld)\n", (long)r, (long)(1 + a[9] * w[9])); }
  STEP(6, "vmul e16m1");
  vl = __riscv_vsetvl_e16m1(4);
  { vint16m1_t x = __riscv_vle16_v_i16m1(a + 10, vl); r = __riscv_vmv_x_s_i16m1_i16(__riscv_vmul_vv_i16m1(x, x, vl)); printf("  -> %ld\n", (long)r); }
  STEP(7, "vredsum e32m2");
  vl = __riscv_vsetvl_e32m2(4);
  { vint32m2_t c = __riscv_vmv_v_x_i32m2(3, vl);
    r = __riscv_vmv_x_s_i32m1_i32(__riscv_vredsum_vs_i32m2_i32m1(c, __riscv_vmv_v_x_i32m1(0, 1), vl)); printf("  -> %ld\n", (long)r); }
  STEP(8, "vwadd e16m1->e32m2");
  vl = __riscv_vsetvl_e16m1(4);
  { vint16m1_t x = __riscv_vle16_v_i16m1(a + 10, vl); r = __riscv_vmv_x_s_i32m2_i32(__riscv_vwadd_vv_i32m2(x, x, vl)); printf("  -> %ld\n", (long)r); }
  STEP(9, "done");
  st[0] = 0xD0DEC0DE;
  for (;;) __asm__ volatile("wfi");
}
