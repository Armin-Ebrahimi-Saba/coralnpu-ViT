/*
 * Copyright 2025 Google LLC
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

.section .data
.align 16

.global input_data
input_data:
    .space 64

.global output_data
output_data:
    .space 64

.section .text
.global main
.option norelax

main:
    la t0, input_data
    la t1, output_data

    # vl = VLMAX for e8/m1 (the `vsetvli rd, x0` form with rd != x0).
    # This was `vsetivli x0, 16, ...`, and 16 is VLMAX only at VLEN=128;
    # at VLEN=64 vsetvl saturates vl to 8 and the upper half is never
    # stored, which looks like a vstart bug rather than a vl one.
    vsetvli t3, x0, e8, m1, ta, ma
    vle8.v v1, (t0)

    li t2, 4
    csrw vstart, t2

    vse8.v v1, (t1)

    li t5, 0x800
    csrs mie, t5
    wfi
    ret
