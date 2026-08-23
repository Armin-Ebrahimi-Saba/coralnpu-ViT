# `hdl/verilog/rvv/design` — the RVV vector unit

This directory holds the SystemVerilog RTL for CoralNPU's RISC-V Vector (RVV)
unit. It is the single largest block in the design: on an XC7A200T, in the
configuration that currently fits (`DISPATCH2`, Zve32f off, all queues at floor,
VLEN=64, `AreaOptimized_high`), it measures **45,754 LUTs** for `rvv_backend`
alone, versus 31,203 for the entire scalar core beside it. In the shipped
configuration at VLEN=128 those figures were 113,382 and 43,432.

Two codebases live here side by side, and telling them apart matters:

| | Google-authored | Vendor RVV IP |
|---|---|---|
| **Files** | `RvvCore.sv`, `RvvFrontEnd.sv`, `Aligner.sv`, `MultiFifo.sv` | everything named `rvv_backend_*` |
| **Header** | Apache 2.0 boilerplate | none |
| **Style** | ANSI ports, `parameter type T`, `logic` | non-ANSI ports (name list, then declarations), `` `define `` globals |
| **Config** | Verilog parameters | `` `ifdef `` macros from `../inc/` |

Shared helper modules (`multi_fifo`, `cdffr`, `edff`, `arb_round_robin`,
`compressor_4_2`) live one level up in [`../common/`](../common), and all the
`` `define ``s and type declarations are in [`../inc/`](../inc) — chiefly
`rvv_backend_define.svh` (sizes) and `rvv_backend_config.svh` (feature
switches). **Read `../inc/rvv_backend_define.svh` before changing any size
here**; it carries a warning about `NUM_PU` that has already caused one
silently-broken build.

---

## The pipeline, top to bottom

```
RvvCore.sv                     ← thin adapter, instantiated by Chisel
 ├── RvvFrontEnd.sv            ← scalar-side instruction assembly
 │    └── Aligner.sv           ← compact sparse valid vector
 └── rvv_backend.sv            ← the vector machine (everything below)
      ├── rvv_backend_decode*  ← DE : instruction → uops
      ├── rvv_backend_dispatch*← DP : hazard check, VRF read, issue to RS
      ├── rvv_backend_vrf*     ← the 32 × VLEN vector register file
      ├── execution units      ← EX : alu / mulmac / pmtrdt / div / fma
      ├── rvv_backend_arb.sv   ← EX result-port arbitration
      ├── rvv_backend_rob.sv   ← reorder buffer
      └── rvv_backend_retire*  ← RT : in-order commit back to scalar
```

Stage names (`DE`, `DP`, `EX`, `RT`) appear throughout the vendor RTL's signal
names — `rs_dp2alu` is "reservation-station data, dispatch to ALU".

---

## File reference

### Top level and scalar interface

| File | Lines | Purpose |
|---|---:|---|
| `RvvCore.sv` | 300 | Instantiates `RvvFrontEnd` + `rvv_backend` and adapts them to the port list that `RvvCore.scala`'s generated wrapper expects. Its `async_frd_*` ports are declared **unconditionally** even when Zve32f is off — the `` `ifndef ZVE32F_ON `` block ties them off — so the Chisel generator never needs to know whether vector FP exists. |
| `RvvFrontEnd.sv` | 458 | Assembles `RVVInstruction`s into `RVVCmd`s and owns the architectural config state (`LMUL`, `SEW`, `vl`). Scalar operands arrive one cycle after dispatch, so this adds a cycle of latency. Accepts unaligned valid vectors, emits aligned ones. |
| `Aligner.sv` | 62 | Pure combinational compaction: `[0,1,0,1]/[A,B,C,D]` → `[1,1,0,0]/[B,D,X,X]`. Prefix-sum of the valid bits drives a crossbar. |
| `MultiFifo.sv` | 100 | Google's multi-enqueue/multi-dequeue FIFO. **Not** the same module as `../common/multi_fifo.sv`, which the vendor backend uses — different interface, different author, similar name. |
| `rvv_backend.sv` | 1154 | The backend top. Instantiates every queue, reservation station and execution unit, and concatenates the EX results into `res_pu2arb`. The `` `ifdef ZVE32F_ON `` blocks that add the FMA path are here. |

### DE — decode

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_decode.sv` | 43 | Wrapper: `NUM_DE_INST` parallel decode units. |
| `rvv_backend_decode_ctrl.sv` | 696 | Steers instructions from the command queue into the decode units and the uop queue. |
| `rvv_backend_decode_unit.sv` | 82 | Splits one instruction to the arithmetic or load/store decoder. |
| `rvv_backend_decode_unit_ari.sv` | 3354 | **The arithmetic decode table** — the largest file here. One `case` arm per RVV opcode, expanding each into uops with EMUL/EEW per operand. The `OPFVV`/`OPFVF` arms are inside `` `ifdef ZVE32F_ON ``. |
| `rvv_backend_decode_unit_lsu.sv` | 3200 | The same for loads/stores: unit-stride, strided, indexed, segmented, whole-register, fault-only-first. |
| `rvv_backend_decode_de2.sv`, `_unit_de2.sv`, `_unit_ari_de2.sv`, `_unit_lsu_de2.sv` | 90 / 86 / 2187 / 805 | The second decode stage, added later (marked `# New` in `BUILD`). Splits decode across two pipeline stages for timing. |

### DP — dispatch

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_dispatch.sv` | 500 | Reads uops from the uop queue, resolves hazards, fetches operands from the VRF, and issues to the reservation stations. Stalls or forwards from the ROB. |
| `rvv_backend_dispatch_ctrl.sv` | 203 | Issue control and stall generation. |
| `rvv_backend_dispatch_bypass.sv` | 79 | ROB → operand forwarding. |
| `rvv_backend_dispatch_operand.sv` | 336 | Assembles the final operand bundle per uop. |
| `rvv_backend_dispatch_opr_byte_type.sv` | 296 | Per-byte operand type classification (which bytes are active given `vl`/`vstart`/mask). |
| `rvv_backend_dispatch_raw_uop_rob.sv` | 83 | RAW detection against in-flight ROB entries. |
| `rvv_backend_dispatch_raw_uop_uop.sv` | 82 | RAW detection between uops dispatched in the same cycle. |
| `rvv_backend_dispatch_structure_hazard.sv` | 441 | Structural hazards — VRF read ports (`NUM_DP_VRF`) and RS capacity. |

### VRF — vector register file

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_vrf.sv` | 119 | Read-port muxing and write-port merge over the register array. |
| `rvv_backend_vrf_reg.sv` | 46 | The array itself: 32 registers × `VLEN` bits. At VLEN=128 this is exactly **4,096 flip-flops** — it must be flops, not BRAM, because dispatch reads 4 registers combinationally in one cycle. |

### EX — execution units

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_alu.sv` | 133 | Instantiates `NUM_ALU` ALU units. |
| `rvv_backend_alu_unit.sv` | 250 | One ALU lane; dispatches to the five sub-units below. |
| `rvv_backend_alu_unit_addsub.sv` | 1582 | Add/subtract/compare, with widening, narrowing and saturation. |
| `rvv_backend_alu_unit_execution_p1.sv` | 1659 | Pipeline stage 1 of ALU execution. |
| `rvv_backend_alu_unit_shift.sv` | 1009 | Shifts and rotates. |
| `rvv_backend_alu_unit_mask.sv` | 447 | Mask-register logic ops. |
| `rvv_backend_alu_unit_mask_viota.sv` | 441 | `viota`/`vid` prefix-sum. |
| `rvv_backend_alu_unit_other.sv` | 631 | Merge, move, sign/zero extend, everything else. |
| `rvv_backend_mulmac.sv` | 120 | MUL/MAC top, with the MUL-vs-MAC arbiter. |
| `rvv_backend_mul_unit.sv` | 550 | Vector multiply. |
| `rvv_backend_mul_unit_mul8.sv` | 26 | The 8-bit multiply primitive that the wider widths are built from. |
| `rvv_backend_mac_unit.sv` | 993 | Multiply-accumulate — **this is the hardware that executes matmul kernels**. There is no separate matrix engine anywhere in CoralNPU. |
| `rvv_backend_pmtrdt.sv` | 112 | Permutation / reduction / compare top. |
| `rvv_backend_pmtrdt_unit.sv` | 252 | One PMT/RDT lane. Unit 0 handles compare, reduction and compress; the others are a subset. |
| `rvv_backend_pmtrdt_unit_permutation.sv` | 431 | `vslide*`, `vrgather`, `vcompress`. |
| `rvv_backend_pmtrdt_unit_reduction.sv` | 1053 | Reduction tree. |
| `rvv_backend_pmtrdt_unit_reduction_alu.sv` | 138 | One node of that tree. |
| `rvv_backend_div.sv` | 128 | Divide top; also hosts the FP-divide wrapper when Zve32f is on. |
| `rvv_backend_div_unit.sv` | 517 | Integer divide control. |
| `rvv_backend_div_unit_divider.sv` | 570 | The radix divider datapath. |
| `rvv_backend_lsu_remap.sv` | 102 | Maps LSU results back onto vector register writes. |
| `rvv_backend_arb.sv` | 212 | **Result-port arbitration.** See the warning below. |

### Vector floating point (`ZVE32F_ON` only)

Each of these is wrapped whole in `` `ifdef ZVE32F_ON ``. Every instantiation of
them is already guarded (`rvv_backend.sv:922`, `rvv_backend_div.sv:88`,
`rvv_backend_pmtrdt_unit.sv:149`), so undefining the macro removes them cleanly.

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_fma.sv` | 162 | FMA top: routes FP uops to the wrappers and results to the ROB. |
| `rvv_backend_fma_wrapper.sv` | 997 | The FP add/multiply/FMA datapath. |
| `rvv_backend_fdiv_wrapper.sv` | 192 | FP divide and square root. |
| `rvv_backend_sqrt7_rec7.sv` | 730 | The `vfrsqrt7`/`vfrec7` estimate tables. |
| `rvv_backend_freduction.sv` | 404 | FP reduction tree. |

Removing all five is worth **54,215 LUTs** (measured 2026-08-11: 261,912 →
207,697 post-`opt_design`) and 20 DSP48s.

### ROB and retire

| File | Lines | Purpose |
|---|---:|---|
| `rvv_backend_rob.sv` | 318 | Reorder buffer. Holds `ROB_DEPTH` entries and supplies forwarding data to dispatch. |
| `rvv_backend_retire.sv` | 301 | In-order commit: writes to VRF/XRF/FRF and reports to the scalar core. |
| `rvv_backend_retire_waw.sv` | 49 | WAW resolution among uops retiring in the same cycle. |

### Testbenches

`Aligner_tb.sv` (83) and `MultiFifo_tb.sv` (258) run under `vcs_testbench_test`
in `BUILD`. They cover only the two Google helper modules; the vendor backend is
verified through the cocotb tests in `//tests/cocotb`.

---

> **New to this code?** [`THEORY.md`](THEORY.md) explains the background from
> scratch — FPGA resources, RVV, out-of-order execution, and why the pipeline is
> shaped the way it is. This document assumes that material.

## Where the area actually goes

Post-`opt_design` on XC7A200T, Zve32f off, `DISPATCH2`, VLEN=128, default
synthesis effort (`hier_deep_nofp.rpt`, 2026-08-11). This is the *old* baseline
— kept because the proportions are what the rest of this section explains. For
the current configuration (VLEN=64, `AreaOptimized_high`) divide roughly by two
and move the multipliers into DSPs; see the progression table below.

| Block | LUTs | Share of `rvv_backend` | At VLEN=64 |
|---|---:|---:|---:|
| **All `multi_fifo` instances** | **73,893** | **65.2 %** | — |
| `u_rob` | 25,337 | 22.3 % | 8,286 |
| `u_alu` (2 units) | 16,906 | 14.9 % | 4,664 |
| `u_mulmac` (+128 DSP) | 9,233 | 8.1 % | 3,964 (64 DSP) |
| `u_vrf` (4,096 FFs) | 6,528 | 5.8 % | 3,136 (2,048 FFs) |
| `u_div` | 3,805 | 3.4 % | — |
| `u_pmtrdt` | 2,414 | 2.1 % | — |

**Two thirds of the vector backend is queues, not arithmetic.** The execution
units together — ALU, MUL/MAC, divide, permute/reduce — come to about 32,000
LUTs; the FIFOs that feed them cost more than twice that.

The reason is in [`../common/multi_fifo.sv:121`](../common/multi_fifo.sv):

```systemverilog
for (i=0; i<DEPTH; i++) begin : gen_fifo_data
  assign fifo_data[i] = mem[wind_rptr[i]];   // wind_rptr[i] = rptr + i
end
```

Every `multi_fifo` *can* export its entire contents barrel-rotated by the read
pointer, on top of the normal `dataout` path — a `DEPTH × DEPTH` crossbar as wide
as the payload. That looks like the dominant cost. **It is not**, for two reasons
established below: only 2 of 18 instances connect the port at all, and the real
driver is payload width against the FPGA's mux granularity.

### What actually makes a queue expensive

One entry of the ALU reservation station (`../inc/rvv_backend.svh:523`):

```systemverilog
logic [`VLEN-1:0]  v0_data;    // 128 bits - the mask register
logic [`VLEN-1:0]  vd_data;    // 128 bits - the destination's OLD value
logic [`VLEN-1:0]  vs1_data;   // 128 bits - source 1
logic [`VLEN-1:0]  vs2_data;   // 128 bits - source 2
```

**~560 bits per entry.** Storage is cheap (4 × 560 flip-flops out of a 269,200
budget). The muxing is not, and it is per-bit, per-port: a 3:1 write mux on each
of 4 slots (~2,240 LUTs) plus a 4:1 read mux on each of 2 pop ports (~1,120
LUTs) ≈ **3,400 LUTs for one reservation station**. Five of those plus the uop
queue is where 73,893 comes from.

Then the granularity floor. A LUT6 implements a 4:1 mux (4 data + 2 select = 6
inputs) in **one** LUT — and a 2:1 mux (3 inputs) in **one** LUT as well. Per
output bit the read path costs 2 LUTs at `DEPTH=8`, 1 at `DEPTH=4`, and still 1
at `DEPTH=2`. **Below depth 4, shrinking a queue stops helping.**

*(Caveat on leaf attribution: reports credit mux cones to sub-instances, so a
2-flop `cdffr` can appear with tens of thousands of LUTs. Block-level totals in
the table above are trustworthy; leaf rows inside a block are not. An earlier
version of this file reported "the ROB's FIFO costs 25,129 LUTs" — that payload
`DP2ROB_t` carries no vector data at all, ~70 bits, so the figure was
misattribution.)*

## If you need it smaller

Every configuration-level lever in this IP has now been pulled and measured on
XC7A200T (134,600 LUTs), post-`opt_design`, whole-SoC:

| Step | LUTs | Util | Saved |
|---|---:|---:|---:|
| Shipped (`DISPATCH3`, Zve32f on, full depths) | 285,302 | 212.0 % | — |
| + `DISPATCH2` | 261,912 | 194.6 % | 23,390 |
| + `ZVE32F_ON` off | 207,697 | 154.3 % | 54,215 |
| + queue depths halved | 202,426 | 150.4 % | 5,271 |
| + `UQ` 8→4 | 201,335 | 149.6 % | 1,091 |
| + all queues at floor | 195,078 | 144.9 % | 6,257 |
| + `AreaOptimized_high` (synthesis directive) | 165,927 | 123.3 % | **29,151** |
| + `CircularBufferMulti` dequeue indexing | 165,608 | 123.0 % | 319 |
| + **`VLEN` 128→64** | **121,202** | **90.1 %** | **44,406** |

**It fits by area**, at 57.5 % removed (164,100 LUTs). Two things did the work,
and neither was a queue depth:

* **The synthesis directive nobody had set.** Until 2026-08-13 no
  `synth_design` options were passed at all, so every number above the line was
  measured at Vivado's *default* effort. `AreaOptimized_high` alone returned
  29,151 LUTs — more than every queue-depth reduction in this table combined,
  ×2.5 — mostly because it moves `rvv_backend_mul_unit`'s 4×4×4 array of 16×16
  `mul8` cells (128 of them at `NUM_MUL`=2) into DSP48E1s, on a part where 736
  of 740 DSPs sat idle. See `fpga_rvlab/vivado_setup_hooks.tcl`. Do **not** also
  set `opt_design -directive ExploreArea`: measured at 168,147, i.e. 2,220
  *worse* than plain `opt_design`.
* **`VLEN` 128→64**, which halves the whole datapath. `backend` 85,429→45,754,
  `u_rob` 18,193→8,286, `u_alu` 14,699→4,664, `u_vrf` 6,272→3,136 (FFs exactly
  halved, 4096→2048), `u_mulmac` 7,877→3,964. `xbar` is unchanged at 28,134 —
  its 128-bit ports are AXI width, unrelated to VLEN.

**Place-and-route confirms the area result and produces a bitstream**
(2026-08-16, `//fpga_rvlab:build_chip_rvlab_bitstream`): 118,982 LUTs placed
(88.93 % of 133,800), 56,029 FFs, 74/365 BRAM, 68 DSP, **all 166,232 routable
nets fully routed, 0 routing errors, 0 critical warnings.**

**It does not meet timing.** WNS **−4.301 ns**, TNS −238.808 ns, 91 failing
endpoints of 138,460 at the 20 MHz target; hold is clean (WHS +0.030, 0
failing). Every violated path reported lands on `score/csr/minstret_reg[53..63]`
— the top of the 64-bit retired-instruction counter's carry chain. This is
**not** an RVV problem and not new: it is `fpga_rvlab/TODO.md` item 2, which
already names this path and pipelining the increment as the real fix. RVV makes
it worse in two ways — the path now *starts* in the RVV frontend, because vector
retirement feeds the increment amount, and at 89 % utilisation the delay is 72 %
routing (38.9 ns of 54.0 ns). Max frequency as built is ~18.4 MHz.

So the two caveats this document carried are both now closed:

* ~~**Timing, not area.**~~ Closed, at 18 MHz. Measured progression, all
  post-route on XC7A200T:

  | Step | Target | WNS | TNS | Failing endpoints |
  |---|---:|---:|---:|---:|
  | VLEN=64 baseline | 20 MHz | -4.301 | -238.808 | 91 |
  | + pipelined `minstret` (`Csr.scala`) | 20 MHz | -2.481 | -54.893 | 37 |
  | + impl directives & `REDUCE_LMUL=0` | 20 MHz | -0.791 | -8.009 | 21 |
  | + clk_main 18 MHz, clk_spim 90 MHz | 18 MHz | **+0.254** | **0.000** | **0** |

  Final build: 118,349 LUTs (88.45%), 55,973 FF (20.79%), 74 BRAM (20.27%),
  68 DSP (9.19%), fully routed with 0 routing errors, hold clean. The hold
  margin on `clk_main` is **+0.008 ns** -- positive but thin enough that an
  unrelated change could tip it, so re-check WHS, not just WNS, after edits.

  The *directives and `REDUCE_LMUL=0`* row combines two levers in one run and so
  does **not** attribute between them -- rerun them separately if the split
  matters. Area was flat to
  slightly worse across it (118,532 -> 119,031 LUTs, +499); the LUT saving
  expected from `REDUCE_LMUL=0` did not materialise, and 68 DSPs is unchanged.

  The remaining path no longer ends at `minstret` -- it lands on
  `retirement_buffer/resultBuffer_*_bits_trap_reg` -- but the source is the same
  cone as ever: `frontend/valid_inst_q_reg[0]`, 80 logic levels, 50.665 ns of
  which 38.028 (75%) is routing. That is the serial vsetvl config-state chain
  in `RvvFrontEnd.sv`, and it now fans out to several endpoints, so cutting at
  one destination will not help again. Hoisting `vlmax`/`vill` out of the chain
  would close it at 20 MHz -- they depend only on the already-registered
  `inst_q` bits, so it costs no throughput -- but that is vendor RTL and needs
  its own verification, so the clock gave way instead.

  Dropping the clock was **not** the one-line change it looked like. Three
  constraints have to hold at once, and only the first two are obvious:

  1. `CLKOUT0_DIVIDE_F` takes multiples of 0.125.
  2. `clk_table.sv` publishes the frequency to software as an integer MHz.
  3. `pins_rvlab.xdc` groups `clk_main`, `clk_spim` and `clk_isp` into a
     *single* `set_clock_groups -asynchronous` (via `-include_generated_clocks`
     on the oscillator), so crossings **between** them are still analysed
     synchronously and the `clk_spim`/`clk_main` ratio must stay integral.

  (1) and (2) together rule out 19.5 and leave nothing between 16 and 20 at the
  original 1200 MHz VCO, which is why the VCO moved to 900. (3) is the one that
  bites: at 18/100 MHz the ratio is 50:9, the common period stretches to 500 ns,
  and Vivado finds edge pairs about a nanosecond apart -- a measured -0.893 ns
  over 347 failing endpoints, plus hold violations, on a build whose `clk_main`
  was otherwise clean at +0.919. Taking `clk_spim` to 90 MHz restores 5:1 and a
  setup window of 11.111 ns, slightly wider than the 10.000 ns the design had
  been closing at 20/100.
* ~~**VLEN=64 is functionally unverified.**~~ Now verified, and the inference
  above was **half wrong**. The suites did hardcode VLEN=128 and did all need
  reworking (`coralnpu_test_utils/rvv_type_util.py` now derives VLMAX from
  `VLEN * LMUL / SEW`; `tests/cocotb/build_defs.bzl:RVV_VLEN` is the single
  source of truth feeding both the RTL `VLEN_<n>` define and the tests'
  `CORALNPU_VLEN`). But behind the harness noise there was also a **real RTL
  bug**, and it was not in the vendor backend — it was in the scalar LSU.

  Final state: **rvv_arithmetic 22/22, rvv_load_store 52/52, rvv_assembly
  19/19, rvv_ml_ops 5/5**, plus `core_mini_axi_csr_test` (which is what
  actually covers the pipelined `minstret` and the `vl` width fix below).

  `rvv_ml_ops_cocotb_test` needed **no** changes, contrary to what this
  document claimed while it was still unrun. Its `kInner` / `kLhsRows` /
  `kRhsCols` constants are matrix shapes, not VLEN assumptions: every kernel in
  `tests/cocotb/rvv/ml_ops/` strip-mines with a runtime `__riscv_vsetvl_*`
  (or the `vsetvli rd, rs` form in the assembly variants) and reduces over the
  `vlmax` that returns, so the same source runs at any VLEN. `rvv_matmul.cc` is
  the one worth understanding: it sets `vlmax` once from `vsetvl_e8m2(inner)`
  and reuses that number as the `e32m8` reduction length. That is not a
  coincidence to preserve by luck — `VLEN*2/8 == VLEN*8/32` holds for every
  VLEN, so the e8m2 and e32m8 element counts are always equal.

  The lesson cuts the other way from the rest of this section: a literal in a
  test is only a VLEN bug if it is a *vector length*. Shapes, buffer sizes, and
  loop bounds that get strip-mined are fine, and treating them as suspect costs
  a parameterisation pass that changes nothing.

  The ratio is worth remembering before the next VLEN move: one RTL bug, one
  latent RTL width bug, and *six* separate places where VLEN=128 was baked into
  tests or codegen. None of them fail loudly — they all present as the vector
  unit corrupting data. `RVV_VLEN` in `tests/cocotb/build_defs.bzl` is now the
  single source of truth feeding the RTL define, the tests' `CORALNPU_VLEN`,
  and the widen codegen's `vl_step`.

Remaining ideas, in the order I'd now try them:

1. **Queue depths** in `../inc/rvv_backend_define.svh` — now exhausted. Applied:
   `CQ`/`LCQ` 8→4, `PMTRDT_RS` 8→4, `UQ` 16→8→4. Cost is stall frequency only —
   these are elasticity buffers, not correctness structures. **Returns much less
   than it looks like it should** (see below). Current state, from the actual
   `.M`/`.N` bindings rather than the queue names:

   | Queue | M (push) | N (pop) | Floor | Now |
   |---|---:|---:|---:|---:|
   | `CQ` | `ISSUE_LANE` 4 | `NUM_DE_INST` 2 | 4 | **4** |
   | `ROB` | `NUM_DP_UOP` 2 | `NUM_RT_UOP` 4 | 4 | **4** |
   | `UQ` | `NUM_DE_UOP` 4 | `NUM_DP_UOP` 2 | 4 | **4** |
   | `LCQ` | 2 | 2 | 2 | **2** |
   | `*_RS` | `NUM_DP_UOP` 2 | 1–2 | 2 | **2** |

   **All at floor — this lever is spent.** Those floors come from *interface
   widths*, not from choice: going lower means narrowing the pipeline itself
   (fewer issue lanes, a narrower retire stage), which changes the ROB's contract
   with the rest of the backend.

   Note the throughput cost now baked in: `multi_fifo` **cannot push while full**
   unless `FULL_PUSH` is set, and only the ROB sets it. The reservation stations
   at `DEPTH=2` accept 2 pushes/cycle into 2 slots, so dispatch stalls whenever a
   station is momentarily full. Deliberate area-for-throughput trade.
2. ~~**Make `fifo_data` optional.**~~ **Dead — do not attempt.** See below.
3. ~~**`VLEN_128`** is already the smallest supported VLEN.~~ **Wrong — this was
   the lever that actually fitted the design.** Upstream parameterises VLEN
   *upward* (128/256/512/1024), so there was no `VLEN_64` branch, but nothing in
   the vendor backend requires 128: the ALU indexes relative to `` `VLEN/2 ``
   and scales cleanly. Adding `VLEN_64` to `../inc/rvv_backend_define.svh` and
   flipping `Parameters.scala:rvvVlen` returned 44,406 LUTs.

   It did expose three places where VLEN=128 had been baked in as a literal.
   All three would have silently mis-sized rather than errored, so check them
   first if you move VLEN again:

   | Where | Was | Should be |
   |---|---|---|
   | `RvvCore.sv:18-20` | `VRegDataT=logic [127:0]`, `MaskT=logic [15:0]` | `` [`VLEN-1:0] ``, `` [`VLENB-1:0] `` |
   | `RvvCore.scala:140` | `[127:0] w_data`, `[15:0] vd_type`/`vxsaturate` | substituted from `vlen` |
   | `Lsu.scala:879,883,996,1072` | `bytesPerSlot` passed as literal `16` | `p.rvvVlenb` |
   | `Lsu.scala:554` | unit-stride advance `segment.max * 16 + 16` | `* bytesPerSlot + bytesPerSlot` |
   | `Csr.scala:CsrRvvIO.vl` | `log2Ceil(rvvVlen)` bits | `log2Ceil(rvvVlen + 1)` |

   `Lsu.scala:554` is the one that actually broke silicon behaviour, and it hid
   well. The per-register address advance for **unit-stride** vector accesses
   was the literal 16 while the **strided** branch three lines below already
   scaled by `bytesPerSlot`. At VLEN=64 every unit-stride LMUL>=2 access wrote
   each uop's 8 bytes 16 bytes apart, leaving 8-byte holes:

   ```
   load_store32_unit_m2, VLEN=64:
     expected [a b c d | e f g h]
     actual   [a b 0 0 | e f 0 0]     <- 2 written, 2 skipped, repeating
   ```

   In the arithmetic suite the same bug presented completely differently —
   `test_i8_m2` looked like "only the first register was written", because the
   later uops landed *past* the window the test reads and the buffer was
   pre-zeroed. Two unrelated-looking symptoms, one literal.

   `Csr.scala` is cosmetic by comparison and is wrong upstream too: `vl` ranges
   0..VLEN inclusive, so it needs `log2Ceil(VLEN+1)` bits. One bit short means a
   full-width vector (`vl == VLEN`, i.e. e8/m8) reads back as 0 from the `vl`
   CSR. Nothing in the suites reads that CSR at VLMAX, which is why it survived.

   The first entry is the nastiest: `RvvCoreWrapper.sv` instantiates
   `RvvCore#(.N (...))` and overrides **only** `N`, so the parameter defaults
   were live, and at any VLEN≠128 the entire LSU interface would have truncated
   against the wrapper's `[VLEN-1:0]` wires without a single warning.

4. **Set a synthesis directive.** Cheapest lever in this document and it was
   never tried — see the table above.

`NUM_ALU`/`NUM_MUL` look like knobs and are not — see the arbiter trap below.
`NUM_RT_UOP` looks like one too and also is not: `RvvCore.scala:135` replicates
`rd_rob2rt_o` exactly `instructionLanes` (4) times while the SV declares it
`` [`NUM_RT_UOP-1:0] ``, so narrowing it desynchronises the port list.

### Why the `fifo_data` lever is dead

Halving four queues that measured 22,497 LUTs returned **5,271** — about 23 %,
where the barrel-rotation story predicts well over 50 %. Checking the
instantiations explains it completely:

**Of the 18 `multi_fifo` instances in the Zve32f-off build, only 2 connect
`fifo_data` at all** — the ROB's `u_uop_info_fifo` and `u_uop_valid_fifo`
(`rvv_backend_rob.sv:128`, `:166`). Every other instance ties the port off with
`.fifo_data ()`. Synthesis already deletes the rotation network for all sixteen
of them; an `EXPORT_ALL` parameter would be a **no-op** everywhere it could
legally be applied.

And the ROB, the one place the rotation is real, genuinely needs it: `uop_info`
and `entry_valid` feed `uop_rob2dp` (`:306-314`), the forwarding and hazard bus
back to dispatch. Execution units complete out of order and write into whichever
entry they were allocated, so dispatch must see all `ROB_DEPTH` entries at once,
head-relative. Removing the export means redesigning ROB forwarding.

So the 73,893-LUT FIFO total is **payload width and port count**, not rotation.
The `u_rptr_reg` attribution earlier in this document is an artefact of how
Vivado credits mux cones to leaf instances — do not build a plan on it.

*(Verified 2026-08-13: all four RVV cocotb suites — arithmetic, assembly,
load/store, ml_ops — pass with every queue at its floor, at VLEN=128. That
closes a caveat this document carried for two days. Re-verified at VLEN=64
after the `Lsu.scala` stride fix: all four suites pass again, 98 tests total.)*

### Two dead levers, so nobody re-derives them

Both looked large and measured as nothing. In both cases the mechanism is the
same one that killed `fifo_data`: **Vivado had already deleted the logic**, so
there was nothing left to save.

* **The DDR paths in the crossbar.** `ddr_ctrl` and `ddr_mem` are crossbar
  devices in a separate `ddr` clock domain (`CrossbarConfig.scala:117-118`),
  reachable from three hosts, one of them 128 bits wide — which looks like
  thousands of LUTs of address decode and CDC FIFOs for a board whose DDR3 is
  not wired up. In the netlist they total **~320 LUTs**: `ddr_ctrl_axi_conv`
  123, `ddr_mem_axi_conv` 78, `ddr_ctrl_socket` 80, `ddr_mem_socket` 40.
  `ddr_axi_tieoff.sv` returns constant error responses and Vivado propagated
  those constants backwards through the whole path.
* **`CircularBufferMulti`'s barrel rotations** (`hdl/chisel/src/common/`). The
  module costs ~11k LUTs and rotates its whole buffer twice, bit-granularly.
  Replacing the *dequeue* rotate with direct indexing saved 319 LUTs, because
  only 4 of 16 outputs are read and firtool had already pruned the rest.
  Replacing the *enqueue* rotate with per-slot indexing made it **worse**
  (circularBuffer 11,383→12,408). Whatever dominates that module is not the
  rotation network; inspect the firtool output before trying again.

### Two traps that have already cost real time

**`` `ifdef `` tests existence, not value.** FuseSoC's `vlogdefine` emits
`ZVE32F_ON=0` for `false`, which still *defines* the macro and leaves the FP
pipeline fully enabled. To disable it, remove the parameter from the target
entirely — see the comment in `fpga_rvlab/chip_rvlab.core`. `chip_nexus.core`
and `coralnpu_soc.core` still pin it to `true`.

**`rvv_backend_arb.sv` hard-codes the PU index map.** It derives nothing from
`NUM_PU`. The `ZVE32F_ON` branch reads `grant[8]`/`grant[9]` and needs
`NUM_PU == 10`; the `else` branch reads `grant[7:6]` and needs `NUM_PU == 8`.
So:

```
NUM_ALU + NUM_PMTRDT + NUM_MUL + NUM_DIV + NUM_FMA + NUM_LSU == 10   (Zve32f on)
NUM_ALU + NUM_PMTRDT + NUM_MUL + NUM_DIV +            NUM_LSU ==  8   (Zve32f off)
```

`NUM_ALU` and `NUM_MUL` are therefore **not** independently adjustable. Worse,
the failure is asymmetric: Vivado *errors* on the out-of-range part-select
(`[Synth 8-524]`) but only *warns* on an out-of-range single-bit select
(`[Synth 8-324] index out of range`). A configuration that breaks only the
single-bit path — `NUM_ALU=1, NUM_MUL=1` with Zve32f on — synthesizes to a
clean-looking netlist in which both FMA units can never be granted a result
port. Making these knobs real means rewriting the arbiter to generate its map
from `NUM_PU`.
