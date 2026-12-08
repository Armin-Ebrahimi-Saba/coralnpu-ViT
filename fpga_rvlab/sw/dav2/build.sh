#!/bin/bash
# Build the DAv2 engine for CoralNPU on the Nexys Video.
#   ./build.sh [out_dir]       (default: ./out)
# Engine sources: $DAV2_SRC (default ~/Public/rvlab/src/sw/project).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${DAV2_SRC:-$HERE/engine}
OUT=${1:-$HERE/out}
TC=${RISCV_PREFIX:-$HOME/.local/opt/riscv/bin/riscv-none-elf-}
mkdir -p "$OUT"
# rv32im + -mno-div: the core has a multiplier but no divider. The rv32im
# multilib's libgcc/newlib still contain DIV/REM; port.c traps and emulates
# them. EXTRA_CFLAGS for experiments (e.g. -DDAV2_TRACE).
# Only vme_gemm.c is built with the vector extension: GCC auto-vectorises at
# -O2, and the RVV multiply-accumulate (vmacc, vwmul, vwmacc) hangs this
# board's VLEN=64 backend. VME=0 builds the scalar-GEMM baseline.
VME=${VME:-1}
COMMON="-mabi=ilp32 -mno-div -mcmodel=medany -O2 -g -ffunction-sections \
  -fdata-sections -Wall -Wno-unused-parameter -Wno-format-overflow \
  -DDAV2_NO_ACCEL -I$SRC -I$HERE ${EXTRA_CFLAGS:-}"
SCALAR="-march=rv32im_zicsr"
VECTOR="-march=rv32im_zve32x_zvl64b_zicsr"
SRCS="$HERE/port.c $SRC/dav2_ops.c $SRC/dav2_engine.c $SRC/dav2_blob.c \
  $SRC/dav2_accel.c $SRC/dav2_graph.c $SRC/dav2_ops_ext.c ${EXTRA_SRCS:-}"
OBJS=()
[ "$VME" = 1 ] && COMMON="$COMMON -DDAV2_VME"
for f in $SRCS; do
  o="$OUT/$(basename "${f%.c}").o"
  # dav2_ops_ext.c (the graph interpreter's extra operators) at -Os: 35 KB
  # of code at -O2, 11 KB at -Os, and SRAM is full.
  opt=""
  [ "$(basename "$f")" = dav2_ops_ext.c ] && opt="-Os"
  ${TC}gcc $SCALAR $COMMON $opt -c "$f" -o "$o"
  OBJS+=("$o")
done
if [ "$VME" = 1 ]; then
  ${TC}gcc $VECTOR $COMMON -c "$HERE/vme_gemm.c" -o "$OUT/vme_gemm.o"
  OBJS+=("$OUT/vme_gemm.o")
fi
${TC}gcc $SCALAR $COMMON -nostartfiles --specs=nano.specs -T "$HERE/link.ld" \
  -Wl,--gc-sections -Wl,-Map="$OUT/dav2.map" -u _printf_float \
  -o "$OUT/dav2.elf" "$HERE/crt0.S" "${OBJS[@]}" -lm
${TC}size "$OUT/dav2.elf"
${TC}objdump -d "$OUT/dav2.elf" > "$OUT/dav2.dis"
echo "DIV/REM instructions in image: $(grep -cE '\s(div|divu|rem|remu)\s' "$OUT/dav2.dis" || true)"
