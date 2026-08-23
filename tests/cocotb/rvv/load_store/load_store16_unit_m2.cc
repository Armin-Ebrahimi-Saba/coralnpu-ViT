// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#include <riscv_vector.h>
#include <stdint.h>

// Enough space for m2.
uint16_t in_buf[32] __attribute__((section(".data")));
uint16_t out_buf[32] __attribute__((section(".data")));

__attribute__((used, retain)) void test_intrinsic(const uint16_t *x,
                                                  uint16_t *y) {
  // VLMAX, not the literal 16: 16 is VLEN*2/16 only at VLEN=128, and at a
  // smaller VLEN the vsetvl saturates vl to VLMAX anyway, so the literal made
  // the test expect more elements than the hardware can hold.
  const size_t vl = __riscv_vsetvlmax_e16m2();
  vuint16m2_t v = __riscv_vle16_v_u16m2(x, vl);
  __riscv_vse16_v_u16m2(y, v, vl);
}

int main(int argc, char **argv) {
  test_intrinsic(in_buf, out_buf);
  return 0;
}
