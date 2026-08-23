# Theory: what this port is, and what you need to know to follow it

This document assumes no prior knowledge of FPGAs, RISC-V, vector processors or
out-of-order execution. It explains the concepts needed to understand the work
recorded in [`README.md`](README.md) — why CoralNPU's vector core does not fit a
Xilinx Artix-7, and why the obvious ways to shrink it did not work.

Read this first if any of the following are unfamiliar: *LUT*, *post-opt*, *uop*,
*reorder buffer*, *LMUL*, *reservation station*.

---

## Part 1 — The target: what an FPGA is and what "fits" means

### 1.1 An FPGA is a fixed budget of tiny parts

A normal chip is manufactured with its circuit baked in. An **FPGA**
(Field-Programmable Gate Array) is manufactured as a sea of small, generic,
configurable pieces, plus a programmable network of wires between them. You
"build" a design by deciding what each piece does and how the wires connect.

The consequence that drives this entire project: **the pieces are a fixed
inventory**. You cannot use more than exist. Our target part, the Xilinx Artix-7
`xc7a200tsbg484-1`, contains exactly:

| Resource | Count | What it is |
|---|---:|---|
| **LUT** (6-input lookup table) | 134,600 | The logic. A 64-bit memory acting as a truth table — it can implement *any* boolean function of up to 6 inputs. |
| **Flip-flop** (FF) | 269,200 | The memory of one bit, updated once per clock tick. Registers, counters, pipeline stages. |
| **Block RAM** (RAMB36) | 365 | A dedicated 36 Kbit memory block. Used for real memories — caches, SRAM, buffers. |
| **DSP48E1** | 740 | A hard-wired multiplier-accumulator. Used for multiplication, which would be enormously expensive in LUTs. |

Everything combinational — every AND, every adder, every multiplexer, every
comparison — is built out of LUTs. That is why **the LUT count is the number
this project keeps reporting**. When we say "212 %", it means the design needs
285,302 LUTs and the chip has 134,600. It cannot be built. Not slowly, not
inefficiently — at all.

Note that these are **four independent budgets**. A design can use 20 % of the
LUTs and 100 % of the block RAM. This turns out to matter enormously: at one
point in this project the design was over budget on block RAM while LUTs were
fine, and later the reverse. **Making memory smaller does not free up LUTs**, and
that killed one whole family of ideas early on.

### 1.2 The XC7A200T is the end of the road for this family

The 200T is the largest Artix-7 that exists. If a design doesn't fit it, there is
no bigger Artix to move to — the next step is a different, more expensive family
(Kintex-7, Virtex). That is why "does it fit?" is a hard yes/no question here
rather than a budgeting exercise.

### 1.3 The toolchain, and why only one number counts

Getting from source code to a working FPGA takes several stages. Vivado (Xilinx's
tool) runs them in order:

1. **Synthesis** — translate SystemVerilog into a generic netlist of gates and
   flip-flops. Fast-ish, and *pessimistic*: it does a mostly literal translation.
2. **`opt_design`** — optimise that netlist. Propagate constants, delete
   unreachable logic, merge duplicated logic, remove anything whose output nobody
   reads.
3. **Place** — assign every piece to a specific physical location on the die.
4. **Route** — find paths through the wiring network to connect them.
5. **Bitstream** — emit the configuration file that programs the chip.

**Only the post-`opt_design` number is meaningful for "does it fit".** In this
project post-synthesis 164,821 LUTs became post-opt 83,981 — a 49 % reduction.
Judging by the synthesis number would have led to abandoning a design that
comfortably fits.

This is not a detail; it is load-bearing for a later section. `opt_design`
deletes logic that drives **unconnected outputs**. Remember that.

### 1.4 Timing: the other way a design fails

Fitting is necessary but not sufficient. Signals take time to travel through
LUTs and wires. If the clock ticks every 20 ns, every path from one flip-flop to
the next must complete in under 20 ns. The margin is called **slack**; negative
slack means failure.

Slack is reported as **WNS** (worst negative slack) and a count of failing
endpoints. This project lowered the clock from 50 MHz to 20 MHz to close timing
on a 68-level-deep carry chain in the scalar core's instruction counter.

---

## Part 2 — The design: what CoralNPU is

CoralNPU is Google's open-source neural-network accelerator. Its structure:

```
CoralNPU
├── SCore          a scalar RISC-V CPU  — control, branches, address arithmetic
└── RVV core       a vector unit        — the actual number crunching
```

**RISC-V** is an open instruction set architecture — the vocabulary of machine
instructions the processor understands (`add`, `load`, `branch`, …). "Scalar"
means each instruction operates on one value at a time.

### 2.1 There is no separate matrix engine — and this matters

A natural assumption about an NPU is that it contains a dedicated matrix
multiply unit (a systolic array or similar), separate from the vector unit, so
you could remove vector processing and keep matrix acceleration.

**That is not how CoralNPU is built.** The Chisel source tree
(`hdl/chisel/src/coralnpu/`) contains exactly three compute directories:
`scalar`, `rvv` and `float`. There is no MXU, no systolic array, no matrix
module. The project's own matrix-multiply benchmark describes matmul as
"accelerated by RISC-V Vector (RVV) instructions", and the hardware that executes
it is `rvv_backend_mulmac.sv` → `rvv_backend_mac_unit.sv`, which lives **inside
the vector multiply unit**.

So: **the vector unit *is* the matrix engine.** Removing vector support removes
matrix multiply. The measurements agree — disabling RVV took the DSP count from
154 to 4, and an ML accelerator with four multipliers is not an ML accelerator.

This is why the whole project reduces to one question: *can the vector core be
made to fit?*

---

## Part 3 — Vector processing and the RVV extension

### 3.1 The basic idea

A scalar instruction adds two numbers. A **vector** instruction adds two *arrays*
of numbers in one go. For workloads like neural networks — where you multiply
large matrices, i.e. do the same arithmetic on thousands of values — this is a
large win: one instruction fetch, one decode, many results.

**RVV** (RISC-V Vector) is the standard vector extension. It adds 32 vector
registers, `v0`–`v31`.

### 3.2 The four numbers that define what a vector instruction does

This is the part that generates most of the hardware complexity, so it's worth
getting straight.

| Term | Meaning | In this build |
|---|---|---|
| **`VLEN`** | Physical width of one vector register, in bits. Fixed at build time. | **128** |
| **`SEW`** | Selected element width — how many bits per element *right now*. Software-settable. | 8, 16 or 32 |
| **`LMUL`** | Length multiplier — how many registers to gang together into one logical register. | 1 to 8 |
| **`vl`** | Vector length — how many elements this instruction should actually process. | runtime |

`SEW` and `LMUL` are not fixed in hardware; software sets them with a `vsetvl`
instruction, and the same opcode behaves differently afterwards. With
`VLEN=128`:

- `SEW=32` → one register holds **4** elements
- `SEW=8` → one register holds **16** elements
- `SEW=8, LMUL=8` → eight registers gang together: **128** elements in one
  instruction

### 3.3 Why one instruction becomes many operations

Here is the crucial consequence. The hardware datapath is 128 bits wide — one
register's worth. But `LMUL=8` asks it to process eight registers.

The hardware cannot do that in one step. It **splits the instruction into
multiple internal operations**, called **micro-operations** or **uops**. Each uop
handles one register's worth, and the results are stitched back together.

In this design the splitting limits are in `../inc/rvv_backend_define.svh`:

```systemverilog
`define UOP_NUM_ALU  8    // an arithmetic instruction → up to 8 uops
`define UOP_NUM_LSU  32   // a load/store instruction → up to 32 uops
```

**So a single vector instruction can turn into 32 internal operations.** This is
the root of the pipeline's shape: the front end handles *instructions*, the back
end handles *uops*, and there is a large, bursty expansion in between. Almost
every buffer in the design exists to absorb that expansion.

---

## Part 4 — Out-of-order execution

### 4.1 The problem

Instructions take different amounts of time. A vector add might take 1 cycle; a
vector divide might take 20. In a simple **in-order** machine, if a divide is
executing, everything behind it waits — even instructions that are completely
unrelated and could run immediately.

An **out-of-order** machine lets independent instructions execute as soon as
their inputs are ready, regardless of program order. This is a large performance
win and a large amount of hardware.

### 4.2 The catch, and the reorder buffer

Out-of-order execution creates a correctness problem: **programs must still
behave as though instructions ran in order.** If instruction 5 finishes before
instruction 3, and instruction 3 then causes an error (a page fault, a divide by
zero), the machine must be able to act as if 5 never happened.

The solution is universal in modern CPUs: **execute out of order, but *commit* in
order.** Results are held in a staging structure until every earlier instruction
has completed, then written to the real registers in program order. That
structure is the **ROB** — reorder buffer.

The ROB is why an out-of-order machine can be interrupted safely, and it is the
single largest structure in this design.

### 4.3 The stages

Every out-of-order machine has roughly these stages, and CoralNPU's vector
backend is a textbook example:

| Stage | Job |
|---|---|
| **Decode** | Work out what the instruction means; check it is legal for the current `vtype`; split it into uops. |
| **Dispatch** | Read the operands, allocate a ROB entry, send the uop to the right execution unit. |
| **Execute** | Do the arithmetic. Several units run in parallel and finish out of order. |
| **Retire** | Commit finished results to the architectural registers, in program order. |

---

## Part 5 — Why every stage boundary has a queue

### 5.1 Elasticity

Consecutive stages rarely run at the same rate. The scalar core issues 4
instructions per cycle; the vector decoder consumes 2. Decode emits uops in
bursts of 4; dispatch drains 2 per cycle steadily.

If stages were wired directly together, the faster one would stall every time the
slower one was busy, and a hiccup anywhere would immediately propagate everywhere.
Putting a small buffer between them **decouples** them: the producer keeps working
into the buffer, the consumer keeps working out of it, and only a sustained
mismatch causes a stall.

These buffers are **FIFOs** — first-in, first-out queues. In this design they are
all instances of one module, [`../common/multi_fifo.sv`](../common/multi_fifo.sv).

The important classification: **these are elasticity buffers, not correctness
structures.** Making them smaller costs *performance* (more stalls), not
*correctness* — with the exception of the ROB, whose depth also bounds how many
instructions can be in flight. That is what made queue depth look like a safe
place to save area.

### 5.2 The three size parameters of `multi_fifo`

This FIFO can accept several entries and release several entries **in the same
cycle** — necessary because the stages around it are multi-wide.

| Parameter | Meaning |
|---|---|
| **`M`** | Push width — how many entries can be written per cycle |
| **`N`** | Pop width — how many entries can be read per cycle |
| **`DEPTH`** | How many entries the buffer holds in total |

`M` and `N` are **port widths** set by the stages on either side. `DEPTH` is
**storage**. Only `DEPTH` is a free choice — and only down to a floor:

**`DEPTH` ≥ max(`M`, `N`)**, because the buffer must be able to hold one cycle's
arrivals and supply one cycle's departures. Below `M`, the full-detection logic
at `multi_fifo.sv:109` asserts permanently and the producer is told "no space"
forever.

**`DEPTH` must be a power of two**, because the read pointer is `$clog2(DEPTH)`
bits wide and `multi_fifo.sv:128` computes `wind_rptr[i] = rptr + i`, which wraps
modulo 2^bits — equal to modulo `DEPTH` only for powers of two. So depths go
8 → 4 → 2, never 6 or 3.

---

## Part 6 — The actual pipeline

```
scalar core (4 issue lanes)
   ↓  CQ           command queue
DE1  decode                        legality check
   ↓  LCQ          legal command queue
DE2  decode_de2                    expand instruction → uops
   ↓  UQ           uop queue
DP   dispatch                      read VRF, allocate ROB entry
   ↓  ALU_RS  PMTRDT_RS  MUL_RS  DIV_RS  LSU_RS  (+ lsu_map_info)
EX   execution units               run in parallel, finish out of order
   ↓  res_ff × 6   per-unit result skid buffers
ARB  arbiter                       grant writeback ports
   ↓  ROB          reorder buffer (2 parallel FIFOs)
RT   retire → VRF                  commit in program order
```

### 6.1 Each queue and its role

**CQ — command queue** (`rvv_backend.sv:319`, 4 in / 2 out)
The handoff from the scalar core, which issues up to 4 vector instructions per
cycle while the vector decoder consumes 2. Also does flow control:
`remaining_count_cq2rvs` reports free space back so the scalar core knows how much
it may issue. The 4-wide push port comes from `ISSUE_LANE`.

**LCQ — legal command queue** (`:371`, 2 in / 2 out)
Decode is split across two stages. DE1 checks the instruction is legal for the
current `vtype`/`vl`; DE2 expands it into uops. The LCQ lets DE1 keep working
while DE2 is busy on a long expansion. The coupling is explicit at `:359` — DE1
runs only when the CQ has data *and* the LCQ has room.

**UQ — uop queue** (`:417`, 4 in / 2 out)
Where the §3.3 expansion is absorbed. DE2 emits up to 4 uops per cycle in bursts;
dispatch drains 2 steadily. This is why its push width exceeds its pop width.

**Reservation stations — ALU_RS, PMTRDT_RS, MUL_RS, DIV_RS, LSU_RS** (2 in / 1–2 out)
One work queue per execution unit type. Dispatch pushes up to 2 uops per cycle
spread across units; each unit drains at its own rate (`NUM_ALU=2` pops two per
cycle, `NUM_DIV=1` only one — divide is slow). A long divide backing up in
`DIV_RS` cannot block an ALU op behind it.

*(Terminology note: in classic Tomasulo out-of-order designs, a "reservation
station" holds an instruction waiting for its operands to become available. Here
dispatch reads the register file itself, with forwarding from the ROB, so entries
arrive largely operand-complete. These are work queues rather than wait
stations.)*

**res_ff — result skid buffers** (`:998`, one per arithmetic unit, 1 in / 1 out,
`DEPTH=2`)
Execution units finish whenever they finish, but only a limited number of results
can be written back per cycle, so an arbiter grants writeback ports. Each unit
gets a 2-entry buffer so it can start its next result while the previous one waits
for a grant, instead of stalling.

**ROB — reorder buffer** (`rvv_backend_rob.sv:104`, `:141`, 2 in / 4 out)
Two FIFOs in lockstep: one holds entry payloads, one holds a valid bit per entry.
This is the §4.2 structure. Dispatch allocates entries **in program order**;
execution units complete **out of order** into whichever entry they were
allocated; retire pops up to 4 **in order** and commits to the vector register
file. A trap unwinds it via `trap_flush_rvv`. Its 4-wide *pop* port is what sets
its minimum depth.

---

## Part 7 — Where the area goes, and the mistake worth learning from

### 7.0 Why a queue can cost thousands of LUTs

The intuition that a "small 4-entry buffer" must be cheap is the main thing to
unlearn. Look at one entry of the ALU reservation station
(`../inc/rvv_backend.svh:523`):

```systemverilog
logic [`VLEN-1:0]  v0_data;    // 128 bits - the mask register
logic [`VLEN-1:0]  vd_data;    // 128 bits - the destination's OLD value
logic [`VLEN-1:0]  vs1_data;   // 128 bits - source 1
logic [`VLEN-1:0]  vs2_data;   // 128 bits - source 2
```

**512 bits of vector data per entry**, plus ~50 bits of control ≈ **560 bits**.
A queue entry here is not a pointer or an instruction word — it is four whole
vector registers.

Two of those four are architectural overhead. `v0` is RVV's mask register and
`vd_data` is the destination's previous contents, both required because
masked-off and tail elements must be left *undisturbed* (§3.2). So every entry
carries twice what the arithmetic actually consumes. It is also a consequence of
where operands are read: dispatch reads the register file, so operands travel
*with* the uop rather than being fetched at execute time (§6.1).

Now the cost split, which is the part that matters:

- **Storage is cheap.** 4 entries × 560 bits = 2,240 flip-flops, drawn from a
  269,200-FF budget that is barely used.
- **Muxing is expensive**, and it is per-bit, per-port:
  - *Write path*: each of the 4 slots selects between 2 incoming entries or holds
    its current value — a 3:1 mux on **every bit**. 4 × 560 ≈ 2,240 LUTs.
  - *Read path*: each of the 2 pop ports selects one of 4 slots — a 4:1 mux on
    every bit. 2 × 560 ≈ 1,120 LUTs.

That is where the FIFO total comes from: not anything subtle, just 560-bit-wide
multiplexers repeated across every port of every queue.

**Measured** (payload width derived from each instance's own flip-flop count,
`DEPTH=4`, post-`opt_design` 2026-08-12):

| Instance | LUTs | FFs | bits/entry | LUTs per payload bit |
|---|---:|---:|---:|---:|
| `u_alu_rs` | 9,746 | 2,228 | **557** | 17.5 |
| `u_uop_queue` | 3,347 | 584 | **146** | 22.9 |
| `u_command_queue` | 3,470 | 460 | **115** | 30.2 |

`ALU_RS_t` measures 557 bits, against 560 predicted from the struct — the model
holds. The empirical law across all three is **~20–30 LUTs per payload bit,
almost independent of `DEPTH`**. Width is the whole story.

Note what this implies about *which* queue to shrink. `UOP_QUEUE_t` is only 146
bits, because the uop queue sits **before** dispatch and carries register
*indices*, not operand data. The 557-bit payloads appear only after dispatch has
read the register file. So the wide queues are the reservation stations — and
they bottom out at `DEPTH=2`.

### 7.0.1 Why shrinking depth stops helping below 4

A Xilinx LUT6 has six inputs, and that granularity sets a hard floor:

| Mux | Inputs needed | LUTs |
|---|---|---:|
| 8:1 | 8 data + 3 select | 2 (+F7 mux) |
| 4:1 | 4 data + 2 select = **exactly 6** | **1** |
| 2:1 | 2 data + 1 select = 3 | **1** (half wasted) |

A 2:1 mux costs the same single LUT as a 4:1. So per output bit the read path
costs 2 LUTs at `DEPTH=8`, 1 at `DEPTH=4`, and **still 1** at `DEPTH=2`.

**Cutting a queue from 8 to 4 halves its read-mux cost. Cutting from 4 to 2 saves
nothing there.** That is the real explanation for the 23 %-instead-of-50 % result
in §7.2 — the queues cut from 8 crossed the boundary, the ones already at 4 did
not. It is a property of the FPGA's own granularity, not of the RTL.

Practical consequence: of the queues with headroom left (§8.2), only `UQ` 8→4
crosses that boundary. `LCQ` 4→2 and the reservation stations 4→2 are legal but
would buy essentially nothing while costing stalls.

### 7.1 Two thirds of the vector backend is queues

| Block | LUTs | Share of `rvv_backend` |
|---|---:|---:|
| **All `multi_fifo` instances** | **73,893** | **65.2 %** |
| `u_rob` | 25,337 | 22.3 % |
| `u_alu` (2 units) | 16,906 | 14.9 % |
| `u_mulmac` (+128 DSP) | 9,233 | 8.1 % |
| `u_vrf` | 6,528 | 5.8 % |
| `u_div` | 3,805 | 3.4 % |
| `u_pmtrdt` | 2,414 | 2.1 % |

All the arithmetic together is about 32,000 LUTs. The buffers feeding it cost
more than twice that. **The expensive part of this machine is not the maths — it
is moving uops around and keeping track of them.**

> **Read the sub-instance rows with suspicion.** An earlier version of these
> notes reported "the ROB's FIFO costs 25,129 LUTs". That cannot be right:
> `DP2ROB_t`, the payload of that FIFO, contains **no vector data at all** — just
> indices, byte masks and CSR state, roughly 70 bits. Four entries of 70 bits
> cannot exceed a few hundred LUTs by the §7.0 model. The figure is almost
> certainly Vivado attributing the ROB's *other* logic to that instance — most
> plausibly `res_mem`. **Confirmed 2026-08-12 from the netlist**: that FIFO holds
> 324 flip-flops — 81 bits per entry, exactly as the struct predicts — while
> 21,978 of its 22,028 LUTs are credited to `u_rptr_reg`, a `cdffr` holding a
> **2-bit** read pointer. That is not a register; it is everything in the
> rptr-driven cone. The ROB addresses all of its state head-relative
> (`uop_done[wind_uop_rptr[i]]`, `res_mem[wind_uop_rptr[i]]` at
> `rvv_backend_rob.sv:241,245`), so the `fifo_data` export, the `res_mem` read
> path for 4 retire ports and the completion-writeback indexing all collapse into
> one cone hanging off `rptr`. At 272 LUTs per payload bit against 17–30 for every
> other queue, the figure is self-evidently not the FIFO's own cost.
>
> Further evidence that leaf rows drift: cutting the reservation stations to
> `DEPTH=2` moved the design total by −6,257, while `u_alu_rs` **rose** by 7,791
> and `u_mul_rs` fell by 2,007. Block-level totals are trustworthy; leaf
> attributions inside a block are not.

### 7.2 The hypothesis that looked right and was wrong

`multi_fifo` has an unusual output. Alongside the normal read port, it exports
its **entire contents, barrel-rotated by the read pointer**
(`multi_fifo.sv:122`):

```systemverilog
for (i=0; i<DEPTH; i++) begin : gen_fifo_data
  assign fifo_data[i] = mem[wind_rptr[i]];   // wind_rptr[i] = rptr + i
end
```

That is a `DEPTH × DEPTH` crossbar as wide as the payload — and payloads here are
hundreds of bits. It looks like a quadratic cost in `DEPTH`, which suggests two
things: halving depths should save disproportionately, and making the export
optional would be the single biggest win available.

**Both conclusions were wrong.** Halving four queues measuring 22,497 LUTs
returned only 5,271 — about 23 %, where the theory predicted well over 50 %.

### 7.3 Why: a lesson about synthesis

Reading the instantiations explains it completely. **Of the 18 `multi_fifo`
instances in this build, exactly 2 connect `fifo_data`** — the ROB pair. Every
other instance ties the port off:

```systemverilog
.fifo_data    (),
```

Recall §1.3: `opt_design` deletes logic driving unconnected outputs. **The
expensive rotation network is already optimised away in sixteen of eighteen
instances.** It was never in the netlist to remove. The proposed `EXPORT_ALL`
parameter would have been a no-op.

And the ROB — the one place the rotation is real — needs it. `uop_info` and
`entry_valid` feed `uop_rob2dp` (`rvv_backend_rob.sv:306-314`), the forwarding
and hazard bus back to dispatch. Because completions land at arbitrary positions
(§4.2), dispatch must see all `ROB_DEPTH` entries at once, head-relative.

So the real driver of FIFO area is the §7.0 model — **payload width × port
count**, with a LUT-granularity floor below `DEPTH=4`. Depth barely enters it.

**The transferable lesson:** reading RTL tells you what was *written*. Only the
netlist tells you what was *built*. An area hypothesis based on source structure
must be checked against how the tool actually elaborated it — both for logic the
tool *deletes* (the unconnected `fifo_data` ports) and for logic it *cannot make
cheaper* (a 2:1 mux still costs a whole LUT6).

---

## Part 8 — The knobs, and what they cost

All in [`../inc/rvv_backend_define.svh`](../inc/rvv_backend_define.svh) and
`../inc/rvv_backend_config.svh`.

| Knob | Meaning | Cost of reducing |
|---|---|---|
| `DISPATCH3` / `DISPATCH2` | Instructions and uops handled per cycle; VRF read ports (6 vs 4) | Throughput. **23,390 LUTs** |
| `ZVE32F_ON` | Vector floating-point (FMA, divide, sqrt, reductions) | No vector FP. **54,215 LUTs** |
| `*_DEPTH` | Queue depths | Stall frequency. **5,271 LUTs** |
| `VLEN_128/256/512` | Vector register width | Already at minimum |
| `NUM_ALU`, `NUM_MUL`, … | Execution units per type | **Not usable — see below** |

### 8.1 Queue-depth headroom

Floors are `max(M,N)` rounded to a power of two (§5.2), taken from the actual
`.M`/`.N` bindings rather than the queue's name:

| Queue | M (push) | N (pop) | Floor | Worth cutting? |
|---|---:|---:|---:|---|
| `CQ` | `ISSUE_LANE` 4 | 2 | 4 | **at floor** |
| `ROB` | 2 | `NUM_RT_UOP` 4 | 4 | **at floor** |
| `UQ` | `NUM_DE_UOP` 4 | 2 | 4 | **at floor** |
| `LCQ` | 2 | 2 | 2 | **at floor** |
| `*_RS` | 2 | 1–2 | 2 | **at floor** |

All of them are now at their floors, and those floors are set by
**interface widths**, not by choice. Going below means narrowing the pipeline
itself — fewer issue lanes, a narrower retire stage — which changes the ROB's
contract with the rest of the backend. That is a microarchitecture change, not a
knob.

### 8.2 Two traps that cost real time

**`` `ifdef `` tests whether a macro *exists*, not its value.** The build system
emits `ZVE32F_ON=0` when the parameter is set false — which still *defines* it,
leaving vector FP fully enabled. This fails silently: the build succeeds and the
numbers simply do not move. The fix is to remove the parameter entirely.

**`rvv_backend_arb.sv` hard-codes the execution-unit index map.** It derives
nothing from `NUM_PU`. Its FP branch reads `grant[8]`/`grant[9]` and requires
`NUM_PU == 10`; the other branch reads `grant[7:6]` and requires `NUM_PU == 8`.
Change `NUM_ALU` or `NUM_MUL` and that map desynchronises.

The dangerous part is asymmetric tool behaviour: Vivado **errors** on an
out-of-range part-select but only **warns** on an out-of-range single-bit select.
So a wrong value synthesises into a silently broken arbiter. This actually
happened here: a build measuring 232,413 LUTs looked like the best result of the
campaign, and was smaller only because both FMA units could never be granted a
writeback port. The figure was retracted.

---

## Part 9 — Where this leaves the project

Every configuration-level lever has been pulled and measured:

| Step | LUTs | Util |
|---|---:|---:|
| Shipped (`DISPATCH3`, Zve32f on, full depths) | 285,302 | 212.0 % |
| + `DISPATCH2` | 261,912 | 194.6 % |
| + `ZVE32F_ON` off | 207,697 | 154.3 % |
| + queue depths halved | 202,426 | 150.4 % |
| + `UQ` 8→4 | 201,335 | 149.6 % |
| + every queue at its floor | **195,078** | **144.9 %** |

**31.6 % removed** (90,224 LUTs), and **it still does not fit** — 60,478 LUTs
over. The core alone is 145,399 LUTs, 108 % of the device with the entire rest of
the SoC deleted.

Nothing remains that doesn't require rewriting vendor RTL:

- Dispatch width, vector FP and VLEN are at their floors.
- The two largest queues (CQ, ROB) are at their floors, set by interface widths
  rather than by choice — going lower means narrowing the pipeline itself.
- Execution-unit counts are locked by the arbiter.
- The `fifo_data` idea is dead (§7.3).

**What does work today** is the scalar build: 83,893 LUTs (62.7 %), 1408 KiB
SRAM, timing met at 20 MHz. That is a working RISC-V SoC on this board — but
without the vector unit, and therefore without matrix acceleration (§2.1).

### 9.1 Caveats on the current configuration

- Correctness of the reduced queue depths is **inferred from the RTL** — they are
  elasticity buffers (§5.1), so shrinking them should cost stalls and not
  function. The cocotb test suite has **not** been run against these depths.
- Every reduction costs throughput. Even if it fitted, this would be a
  substantially slower machine than CoralNPU is designed to be.
