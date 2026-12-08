/* Zvt (VME) helpers for CoralNPU at VLEN=64: TE = 8, int32 accumulator tile
 * mt0 only (NUM_MT = 4). Encodings from tests/cocotb/vme_test/. */
#ifndef DAV2_VME_H
#define DAV2_VME_H
#include <stdint.h>
#define TE 8
#define VME_WORD(f6, vs2, rs1, f3, rd) \
  (((f6) << 26) | (1u << 25) | ((vs2) << 20) | ((rs1) << 15) | ((f3) << 12) | ((rd) << 7) | 0x57u)
#define MTYPE(tm, tk, mtw) ((((tm) & 0x3FFF) << 10) | (((tk) & 3) << 5) | ((mtw) & 3))
#define VTYPE_E8M1   0xC0u
#define VTYPE_E32M4  0xD2u

static inline __attribute__((always_inline)) void vme_msetmtype(uint32_t mt, uint32_t vt)
{
  register uint32_t a0 asm("a0") = mt;
  register uint32_t a1 asm("a1") = vt;
  __asm__ volatile(".insn r 0b1010111, 0b111, 0b1000001, x0, a0, a1" :: "r"(a0), "r"(a1));
}
static inline __attribute__((always_inline)) uint32_t vme_msettn(uint32_t avl)
{
  register uint32_t a0 asm("a0") = avl;
  register uint32_t t0 asm("t0");
  __asm__ volatile(".insn r 0b1010111, 0b111, 0b1000010, t0, a0, x0" : "=r"(t0) : "r"(a0));
  return t0;
}
/* vtzero mt0 */
static inline __attribute__((always_inline)) void vme_zero0(void)
{ __asm__ volatile(".word %0" :: "i"(VME_WORD(0x10, 30, 0, 6, 0)) : "memory"); }
/* vtmms.tvv mt0: C += int8(A[v8,v10,v12])^T x uint8(B[v16,v18,v20]) */
static inline __attribute__((always_inline)) void vme_mms0(void)
{ __asm__ volatile(".word %0" :: "i"(VME_WORD(0x3C, 8, 16, 0, 1)) : "memory"); }
/* vtmv.v.t v4..v7 <- tile row (a0 = TSS) */
static inline __attribute__((always_inline)) void vme_row_out(uint32_t tss)
{
  register uint32_t a0 asm("a0") = tss;
  __asm__ volatile(".word %0" :: "i"(VME_WORD(0x10, 31, 10, 6, 4)), "r"(a0) : "v4", "v5", "v6", "v7", "memory");
}
/* tile moves: SEW32 LMUL4, tm = tn = TE */
static inline __attribute__((always_inline)) void vme_cfg_moves(void)
{ vme_msetmtype(MTYPE(TE, 1, 1), VTYPE_E32M4); (void)vme_msettn(TE); }
/* int8 matmul, k depth tk (1..3) */
static inline __attribute__((always_inline)) void vme_cfg_mm(uint32_t tk)
{ vme_msetmtype(MTYPE(TE, tk, 3), VTYPE_E8M1); (void)vme_msettn(TE); }
/* load 3 A rows (8 B apart) to v8/v10/v12 and 3 B rows to v16/v18/v20, then mms */
static inline __attribute__((always_inline)) void vme_step3(const int8_t *a, const uint8_t *b)
{
  __asm__ volatile(
    "vle8.v v8, (%0)\n\t"
    "addi t1, %0, 8\n\t"  "vle8.v v10, (t1)\n\t"
    "addi t1, %0, 16\n\t" "vle8.v v12, (t1)\n\t"
    "vle8.v v16, (%1)\n\t"
    "addi t1, %1, 8\n\t"  "vle8.v v18, (t1)\n\t"
    "addi t1, %1, 16\n\t" "vle8.v v20, (t1)\n\t"
    ".word %2\n\t"
    :: "r"(a), "r"(b), "i"(VME_WORD(0x3C, 8, 16, 0, 1))
    : "t1", "v8", "v10", "v12", "v16", "v18", "v20", "memory");
}
/* read tile row i (8 x int32) to dst */
static inline __attribute__((always_inline)) void vme_store_row(uint32_t i, int32_t *dst)
{
  vme_row_out(i);
  __asm__ volatile("vs2r.v v4, (%0)\n\tvs2r.v v6, (%1)" :: "r"(dst), "r"(dst + 4) : "memory");
}
#endif
