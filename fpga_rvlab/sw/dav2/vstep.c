#include <riscv_vector.h>
#include <stdint.h>
#include <stdio.h>
void uart_init(void);
extern volatile uint32_t *const st;
static int8_t sbuf[64] __attribute__((aligned(16)));
#define STEP(n) do { st[10] = (n); printf("step %d\n", (n)); } while (0)
int main(void)
{
  uart_init();
  st[0] = 0xB0070002;
  volatile int8_t *dt = (volatile int8_t *)0x10000;
  volatile int8_t *dd = (volatile int8_t *)0x83000000;
  for (int i = 0; i < 64; i++) { dt[i] = i; sbuf[i] = i + 1; dd[i] = i + 2; }
  int32_t r;
  STEP(1);
  size_t vl = __riscv_vsetvl_e32m1(2);
  vint32m1_t x = __riscv_vadd_vx_i32m1(__riscv_vmv_v_x_i32m1(5, vl), 3, vl);
  r = __riscv_vmv_x_s_i32m1_i32(x); printf("  vadd -> %ld\n", (long)r);
  STEP(2);
  vl = __riscv_vsetvl_e8m1(8);
  r = __riscv_vmv_x_s_i8m1_i8(__riscv_vle8_v_i8m1((const int8_t *)dt + 3, vl)); printf("  vle8 DTCM e8m1 -> %ld\n", (long)r);
  STEP(3);
  vl = __riscv_vsetvl_e16m2(8);
  r = __riscv_vmv_x_s_i8m1_i8(__riscv_vle8_v_i8m1((const int8_t *)dt + 4, vl)); printf("  vle8 DTCM under e16m2 -> %ld\n", (long)r);
  STEP(4);
  vl = __riscv_vsetvl_e8m1(8);
  r = __riscv_vmv_x_s_i8m1_i8(__riscv_vle8_v_i8m1(sbuf + 3, vl)); printf("  vle8 SRAM -> %ld\n", (long)r);
  STEP(5);
  r = __riscv_vmv_x_s_i8m1_i8(__riscv_vle8_v_i8m1((const int8_t *)dd + 3, vl)); printf("  vle8 DDR -> %ld\n", (long)r);
  STEP(6);
  st[0] = 0xD0DEC0DE;
  for (;;) __asm__ volatile("wfi");
}
