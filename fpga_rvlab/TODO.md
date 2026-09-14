# TODO — CoralNPU on Nexys Video (XC7A200T)

Follow-up work for the `fpga_rvlab` board port. Status as of the first
timing-clean bitstream **with RVV enabled**.

## Where things stand

**A timing-clean bitstream builds at 18 MHz with RVV at VLEN=64 and a 256 KiB
SRAM.** WNS +0.254 ns, zero failing endpoints in every clock domain, fully
routed with 0 routing errors, hold clean.

| Resource | Used | Available | Util% |
| --- | ---: | ---: | ---: |
| Slice LUTs | 118,349 | 133,800 | 88.5 % |
| Slice registers | 55,973 | 269,200 | 20.8 % |
| Block RAM (RAMB36) | 74 | 365 | 20.3 % |
| DSP48E1 | 68 | 740 | 9.2 % |

| Clock | WNS | Failing endpoints |
| --- | ---: | ---: |
| `clk_main` (18 MHz) | **+0.254 ns** | 0 of 119,878 |
| `clk_spim` (90 MHz) | +1.932 ns | 0 of 2,017 |
| `clk_spim` ↔ `clk_main` | +6.900 ns | 0 of 458 |
| `spi_clk_i` (12 MHz) | +70.188 ns | 0 |
| `jtag_tck_i` (500 kHz) | +995.978 ns | 0 |

Hold margin on `clk_main` is **+0.008 ns**. Positive, but thin enough that an
unrelated change could tip it — check WHS as well as WNS after any edit.

The 50 MHz clock the Nexus target uses is not reachable here; see item 1.

### The earlier no-RVV milestone, for contrast

The numbers below are the **previous** configuration — RVV and float disabled,
SRAM at its 1408 KiB ceiling — kept because the SRAM sizing analysis still
applies if RVV is ever taken back out. Enabling RVV reversed that trade: the
vector unit needs LUTs, not BRAM, so SRAM came down to 256 KiB
(`CrossbarConfig.scala`) and BRAM went from 99.2 % to 20.3 % while LUTs went
from 62.7 % to 88.5 %. The two configurations are bound by different resources,
which is why neither one's numbers predict the other's.

How the LUT count came down, at each stage:

| Stage | Slice LUTs | Util% |
| --- | ---: | ---: |
| Original (4 MiB SRAM, RVV, ISP, 50 MHz) | 1,167,491 | 867 % |
| Post-synthesis (256 KiB, no RVV, no ISP) | 164,821 | 122.5 % |
| Post-`opt_design` | 83,981 | 62.4 % |
| **Final, post-route** | **83,893** | **62.7 %** |

That configuration — 1408 KiB SRAM, 20 MHz, no RVV, no float, no ISP —
post-route against `xc7a200tsbg484-1`:

| Resource | Used | Available | Util% |
| --- | ---: | ---: | ---: |
| Slice LUTs | 83,893 | 133,800 | 62.7 % |
| Slice registers | 46,701 | 269,200 | 17.4 % |
| **Block RAM (RAMB36)** | **362** | **365** | **99.2 %** |
| DSP48E1 | 4 | 740 | 0.5 % |

Timing, all domains clean:

| Clock | WNS | Failing endpoints |
| --- | ---: | ---: |
| `clk_main` (20 MHz) | **+1.280 ns** | 0 of 107,947 |
| `clk_spim` (100 MHz) | +2.000 ns | 0 |
| `spi_clk_i` (12 MHz) | +66.522 ns | 0 |
| `jtag_tck_i` (500 kHz) | +997.306 ns | 0 |

### SRAM sizing

BRAM is the binding resource. 365 RAMB36, less 10 for the TCMs (ITCM 512x128 = 2,
DTCM 2048x128 = 8), leaves 355. Each 2048x128 bank costs 8 RAMB36, so
floor(355/8) = **44 banks = 1408 KiB**, using 352 and totalling 362 of 365.
A 45th bank would need 8 more and only 3 remain — this is a hard ceiling.

Note the region is not a power of two (`0x2000_0000`-`0x2015_FFFF`, size
`0x160000`); above 1 MiB none is, since 2 MiB would want 512 RAMB36. The
crossbar decodes it with a magnitude comparator rather than a prefix compare,
and software cannot mask the region with a simple `& 0xFFF00000`.
`TlulSram` derives a 17-bit address (131,072 entries) for 90,112 real ones, so
an access above the top bank returns 0 and drops writes silently instead of
faulting. The crossbar never routes such an address there, but it is worth
knowing when debugging.

`place_design`, `route_design` and `write_bitstream` all completed with
**0 errors and 0 critical warnings**. Output:
`bazel-bin/fpga_rvlab/build.build_chip_rvlab_bitstream/.../impl_1/chip_rvlab.bit`

`opt_design` removed 49 % of the LUTs and 69 % of the registers relative to
post-synthesis. With RVV and the ISP gone, much of the crossbar's 128-bit width
bridging became constant-driven or unreachable and was propagated away. Judge
fit on post-`opt_design` numbers, never post-synthesis.

## Blocking

Items 1 and 2 are closed; item 3 is a recorded workaround, not an open task.
Item 10 is the only genuinely blocking one left, so it comes first.

### 10. Nothing has ever run on the board

Every claim in this document comes from Vivado reports. The bitstream builds,
routes and closes timing, and the RTL passes 98 cocotb tests in simulation —
but no bitstream has been loaded onto a Nexys Video, no UART output has been
observed, and no software has executed on the real part.

`board/load_bitstream.sh` is the entry point. First bring-up should check, in
order:

1. MMCM lock — the VCO moved from 1200 to 900 MHz and nothing has confirmed the
   MMCM locks at the new settings on real silicon.
2. UART at 115200 — the NCO divisor now derives from 18 rather than 20 MHz. A
   garbled console is the expected symptom if `clk_table` is misread.
3. SPI boot flash — `spi_flash_init` changed from a fixed divisor to a
   `clk_table`-derived 2 MHz target (item 7).
4. Anything touching the 256 KiB SRAM, whose memory map has **not** been
   audited (also item 7).

The `clk_main` hold margin of +0.008 ns is worth remembering here: hold
failures are not fixable by slowing the clock, so if the board misbehaves in a
way that does not track frequency, suspect hold before logic.

Two bus defects were found by applying `doc/bringup/LESSONS.md` to this tree
before bring-up — both the same shape as the DDR3 cache defect that cost the
ViT project weeks, both invisible to any test that drives one request and
waits, and both fixed with a test that failed first:

* `TlulToSram` checked `d_q.enq.ready` at issue but not the response already
  in the SRAM pipeline. With `d.ready` low and `a.valid` held, the third
  back-to-back request's data was dropped and every later response carried
  the previous request's source. Fixed by crediting the in-flight response
  and deepening `d_q` to 3 so a ready host still gets one issue per cycle.
* `TlulErrorResponder` pulsed `d.valid` for one cycle regardless of `d.ready`.
  An access to an unmapped address on a busy bus did not fault; it hung. Now
  holds the response until taken.

The generated `RvvCoreWrapper` also announces `VLEN`/`N`/`NUM_DP_UOP`/`ZVE32F`
on the first line of every simulation log and `$fatal`s if the Chisel
`rvvVlen` and the SystemVerilog `` `VLEN `` disagree, which was previously a
silent truncation across the LSU interface.

A stalled-transaction watchdog (`rtl/ddr3/student_tl_watch.sv`) on the SRAM
port would be the cheap next instrument if bring-up hangs without UART output.

### 1. ~~`clk_main` is capped near 24 MHz~~ — now capped at 19.69 MHz, run at 18 MHz

**The cause has changed.** Option 2 of item 2 was applied and the `minstret`
path is no longer the limit; the limit is now the serial vsetvl config-state
chain in the RVV frontend, which did not exist in the configuration this
section was originally written against. See item 2 for the current numbers.

Choosing the replacement clock was not the one-line change it looks like.
Three constraints have to hold at once, and only the first two are obvious:

1. `CLKOUT0_DIVIDE_F` takes multiples of 0.125.
2. `clk_table.sv` publishes the frequency to software as an **integer** MHz.
3. `pins_rvlab.xdc` groups `clk_main`, `clk_spim` and `clk_isp` into a *single*
   `set_clock_groups -asynchronous` (via `-include_generated_clocks` on the
   oscillator), so crossings **between** them are still analysed synchronously
   and the `clk_spim`/`clk_main` ratio must stay integral.

(1) and (2) together rule out 19.5 and leave nothing between 16 and 20 at the
original 1200 MHz VCO, which is why the VCO moved to 900, where 18 divides
exactly. (3) is the one that bites: at 18/100 MHz the ratio is 50:9, the common
period stretches to 500 ns, and Vivado finds edge pairs about a nanosecond
apart — a measured -0.893 ns over 347 failing endpoints on a build whose
`clk_main` was otherwise clean at +0.919. `clk_spim` is therefore 90 MHz,
restoring 5:1 and a setup window of 11.111 ns, slightly wider than the
10.000 ns the design closed at under 20/100.

The historical measurements below are from the **no-RVV** configuration and are
kept only for the observation that follows them about slack not scaling:

| Clock | Period | WNS | Failing endpoints |
| --- | ---: | ---: | ---: |
| 50 MHz | 20 ns | -19.273 ns | 29,157 of 105,118 |
| 25 MHz | 40 ns | -0.537 ns | 18 of 103,781 |
| **20 MHz** | **50 ns** | **+1.280 ns** | **0 of 107,947** |

Confined entirely to `clk_main`; every other domain always passed with margin.
The critical path lands on the same endpoint every time:

```
Source:      rvv_core/…/score/fetch/instructionBuffer/circularBuffer/deqPtr_reg[1]
Destination: rvv_core/…/score/csr/minstret_reg[61]
Data Path Delay: 39.255 ns  (logic 10.441 ns 27 %, route 28.814 ns 73 %)
Logic Levels:    61  (CARRY4=26, LUT6=27, LUT5=4, LUT4=1, LUT3=2, LUT2=1)
```

Notes:

* Not caused by the size reduction. It is a long combinational path in the
  core's retirement counter, present at any SRAM size and with or without the
  ISP. It had simply never been measured, because no earlier run reached
  implementation.
* **The path is not a fixed length — it tracks the constraint.** Measured at
  39.3 ns / 61 logic levels under a 50 MHz target, 40.5 ns / 68 levels at
  25 MHz, and longer still at 20 MHz (WNS settles at +1.28 ns of a 50 ns
  period). Vivado stops optimising once timing is met, so a relaxed constraint
  yields a deeper adder. Do not assume slack scales linearly when changing the
  clock: predicting +0.727 ns for the 25 MHz run gave -0.537 ns in practice.
* 73 % of the delay is routing — what a 62 %-full device with a congested
  crossbar does to a 61-level path. It would be shorter on a larger or faster
  part.

### 2. ~~Pipeline the `minstret` increment~~ — done; the limit moved

**Option 2 was applied** (`Csr.scala`: register the retirement count before it
reaches the adder). Option 1 was not needed and option 3 is moot — the carry
chain was never the dominant term, routing was. Measured at 20 MHz:

| Step | WNS | TNS | Failing endpoints |
| --- | ---: | ---: | ---: |
| VLEN=64 baseline | -4.301 | -238.808 | 91 |
| + pipelined `minstret` | -2.481 | -54.893 | 37 |
| + impl directives & `REDUCE_LMUL=0` | -0.791 | -8.009 | 21 |
| + `clk_main` 18 MHz, `clk_spim` 90 MHz | **+0.254** | **0.000** | **0** |

The critical path no longer ends at `minstret`. It lands on
`retirement_buffer/resultBuffer_*_bits_trap_reg`, sourced from
`frontend/valid_inst_q_reg[0]`: ~80 logic levels, 50.665 ns of which 38.028
(75 %) is routing. That is the **serial vsetvl config-state chain** in
`RvvFrontEnd.sv` — slot *i+1* starts from slot *i*'s result, four slots of
32-bit `avl > vlmax` compare-and-saturate. It fans out to several endpoints, so
cutting at one destination will not help again.

To reach 20 MHz: hoist `vlmax`/`vill` out of that chain. They depend only on
already-registered `inst_q` bits, so it costs no throughput — but it is vendor
RTL and needs its own verification, which is why the clock gave way instead.

The two levers in the third row ran in **one** P&R job and are therefore not
attributed between them; rerun separately if the split matters. Area was flat
to slightly worse across it (118,532 → 119,031 LUTs), so the LUT saving
expected from `REDUCE_LMUL=0` did not materialise.

`mcycle` and the other 64-bit counters were **not** checked for the same shape.

Original analysis follows.

#### Original analysis (pre-RVV)

`minstret` is the RISC-V retired-instruction counter: a 64-bit CSR incremented
every cycle by the number of instructions that retired. The path above runs
from the fetch buffer's dequeue pointer, through the retirement count, into a
**26-deep CARRY4 chain** doing the 64-bit add, and lands on `minstret_reg[60..63]`
— the top bits, i.e. the far end of the carry chain. Combinational depth 61.

Nothing reads `minstret` in the same cycle it is written; it is
software-visible through a CSR read, which is already several cycles behind.
That makes it a good candidate for pipelining. Options, cheapest first:

1. **Split the adder.** Carry-save or two-stage: add into the low 32 bits, and
   register the carry into the high 32 bits one cycle later. Halves the carry
   chain from 26 CARRY4 to 13 and should roughly halve the logic delay. The
   counter stays architecturally correct because the value is only observed via
   CSR read.
2. **Register the retirement count** before it reaches the adder, moving the
   `deqPtr` → count logic into its own stage. Attacks the front of the path
   rather than the carry chain.
3. **Both**, if 50 MHz is the target.

Worth checking whether the same carry-chain shape affects `mcycle` and the
other 64-bit counters — they are likely built identically.

This is a change to `//hdl/chisel` (the core), **not** to the board port. It
benefits the Nexus target too.

### 3. `spi_clk_i` is on a non-clock-capable pin

Already worked around in `pins_rvlab.xdc`, recorded here so the compromise is
not forgotten. `spi_clk_i` (AB22, `IO_L10N_T1_D15_14`, Pmod JA pin 1) is a real
clock needing a BUFG, but AB22 is not MRCC/SRCC, so placement failed:

```
ERROR: [Place 30-574] Poor placement for routing between an IO pin and BUFG
ERROR: [Place 30-99]  Placer failed with error: 'IO Clock Placer failed'
```

Relocating is not possible: **no pin on Pmod JA, JB or JC is MRCC/SRCC**, and
every clock-capable pin in bank 14 is committed to a board function (U20/V20
and V18/V19 to the prog header, UART and SD card; W19/W20 and Y18/Y19 to the SD
card). Moving SCK there would put it where the host cannot reach it from the
Pmod connector.

Resolved with `set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets spi_clk_i_IBUF]`.
Sound at 12 MHz — everything SCK clocks is resynchronised into the main domain,
and `set_clock_groups -asynchronous` already declares the domains unrelated.
**Revisit if SCK is ever pushed much faster.**

## Non-blocking

### 4. The crossbar's width bridges dominate the area

Measured post-synthesis, before `opt_design`: the crossbar was the single
largest block, and its cost was almost entirely 128-bit ↔ 32-bit conversion —
one bridge per 32-bit peripheral, ~50,000 LUTs and ~120,000 FFs across 13 of
them. Worst ratio: the I²C master is a 219-LUT peripheral behind an 8,185-LUT
bridge, a 37× overhead.

Fix: put the 32-bit peripherals behind **one** shared 128→32 bridge and a
32-bit peripheral sub-bus, instead of parallel bridges on the main fabric.
Keeps every peripheral, and helps the Nexus target as well. `opt_design` already
reclaims much of this for the current configuration, so this is an optimisation
rather than a blocker — but it would reduce congestion, which is 73 % of the
critical path delay.

### 5. Decide what the reduced configuration should permanently be

The changes made to fit the device are global and affect `//fpga` (Nexus) too:

* `SoCChiselConfig.scala` — `enableRvv = false`, `enableFloat = false`,
  reduced `sramSizeBytes`
* `CrossbarConfig.scala` — matching SRAM `AddressRange`, ISP hosts/device removed
* `CoralNPUChiselSubsystem.scala` — ISP wiring made conditional on `hasIsp`
* `fpga/rtl/coralnpu_soc.sv` — ISP instance and wiring removed (~276 lines)

The `hasIsp` mechanism means the ISP is now a genuine config-level option, so
per-target configurations are possible without `ifdef`s. Worth doing rather
than leaving Nexus degraded.

~~Note **RVV is disabled** — that is the NPU.~~ No longer true: RVV is enabled
at VLEN=64 (see item 6), so the bitstream is a working CoralNPU. The list above
is otherwise still current except that `enableRvv` and `enableFloat` no longer
read as in the bullet.

Still open, and now the sharper form of this item: **`rvvVlen` is a single
global constant** in `Parameters.scala`, so VLEN=64 applies to the Nexus
`xcvu13p` target too, which has no area pressure and is silently degraded by
it. Same for `DISPATCH2` in `rvv_backend_config.svh`. Threading both through
per-target configuration is the fix.

### 6. ~~RVV does not fit the XC7A200T~~ — it does; this analysis was wrong

**Resolved: RVV now runs on this board** at VLEN=64 with DISPATCH2, 118,349
LUTs (88.5 %), timing clean. The analysis below concluded the opposite, and
the specific error is worth keeping because it was a search-space error, not
an arithmetic one:

> `rvv_backend_define.svh` offers VLEN_128 / 256 / 512, of which 128 is
> already the smallest and is pinned via `VLEN_128=true` in the `.core`.

That was true of the file as written and false as a statement about the design.
VLEN=64 was not offered, but the parameterisation was general enough to accept
it once `VLEN_64` was defined — as was `DISPATCH2`, already present in
`rvv_backend_config.svh` and simply not selected. The lever table below asked
"what can I remove" and never asked "what is configurable but unconfigured",
so both of the levers that actually closed a 150,702-LUT gap were scored as
"0 — not possible".

The rest of the analysis holds up: SRAM really cannot be traded for logic
(~2,000 LUTs), peripherals really do not reach, and the XC7A200T really is the
largest Artix-7. What changed is that the vector unit turned out to be
shrinkable along two axes nobody had enumerated. Before concluding a design
does not fit, enumerate the config space of the IP, not just the instance list.

The costs are real and are recorded in the commit history: VLEN=64 halves
vector throughput per instruction, and DISPATCH2 cuts dispatch from three uops
per cycle to two with half-depth reservation stations.

Original analysis follows.

#### Original analysis (concluded, wrongly, that it could not fit)

There is no separate matrix engine in CoralNPU. The Chisel compute directories
are `scalar`, `rvv` and `float`; the project's own matmul benchmark
(`tests/cocotb/rvv_ml_ops_cocotb_test.py`) describes matrix multiplication as
"accelerated by RISC-V Vector (RVV) instructions". **Matmul is RVV**, so
`enableRvv = false` removes the NPU.

Measured 2026-08-07 with RVV and float on and the SRAM at its *smallest*
(256 KiB) — deliberately the best case for fitting:

| Stage | Slice LUTs | Util% |
| --- | ---: | ---: |
| Post-synthesis | 366,533 | 272.3 % |
| **Post-`opt_design`** | **285,302** | **212.0 %** |
| Slice registers (post-synth) | 194,710 | 72.3 % |
| Block RAM | 74 | 20.3 % |
| DSP48E1 | 154 | 20.8 % |

**Deficit: 150,702 LUTs. 52.8 % of the design would have to disappear.**

Why no lever reaches that:

| Lever | Post-opt LUTs recovered |
| --- | ---: |
| Shrink SRAM (even to zero) | ~2,000 |
| Strip every optional peripheral | ~35,700 |
| Peripheral sub-bus restructure | mostly overlaps the above |
| Shrink RVV itself | 0 — not possible |

Stripping every optional peripheral still leaves **249,602 LUTs = 185 %**.
Memory cannot be traded for logic: at 256 KiB the SRAM costs 678 LUTs plus a
1,574-LUT crossbar socket, so deleting it outright recovers ~2,000 against a
150,702 gap. And RVV cannot be narrowed — `RvvCoreWrapper` is a `BlackBox` over
external SystemVerilog IP in `hdl/verilog/rvv/`, and `rvv_backend_define.svh`
offers VLEN_128 / 256 / 512, of which 128 is already the smallest and is pinned
via `VLEN_128=true` in the `.core`.

**The XC7A200T is the largest Artix-7 made** (215,360 logic cells / 134,600
LUTs), so there is no larger part in this family. Running the NPU needs a
different device: Kintex-7 or above, or the `xcvu13p` this repo already targets.

Calibration note for future estimates: `opt_design` reduced this netlist by only
22 % (ratio 0.78), against the 49 % (0.51) measured with RVV disabled. Most of
what `opt_design` reclaims in the scalar build is 128-bit crossbar datapath made
dead *by* disabling RVV. Turn RVV on and that logic is live. A pre-run estimate
using the 0.51 ratio predicted 193,000–234,000 and was 18–32 % too optimistic.

### 7. Software assumptions

**Memory map — still open.** Reducing the SRAM changes a software-visible
memory map. Anything assuming 4 MiB at `0x2000_0000` needs auditing:
`fpga/sw/dma_test.cc`, `tests/cocotb/tlul/*`, `fpga/main.cc`'s
`RegisterMemoryArea`, `coralnpu_test_utils/core_mini_axi_interface.py`. This
has **not** been done.

**Clock frequencies — audited, one fix applied.** Both clocks moved
(`clk_main` 20 → 18 MHz, `clk_spim` 100 → 90 MHz), so every consumer of
`clk_table` at `0x4000_1000` was checked:

| Site | Derivation | Verdict |
| --- | --- | --- |
| `uart.c:uart_init` | NCO from `clk_get_main_freq_mhz` | OK — integer truncation costs ~0.013 % baud error at 18 MHz |
| `i2c.c:i2c_init` | `clk_div` from main | OK — exact (44) at 100 kHz; at 400 kHz it is 2.3 % fast, better than the 4.2 % at 20 MHz |
| `spi.c:spi_init` | `div` from `clk_get_spim_freq_mhz` | OK |
| `spi_flash.c:udelay` | `us * main_freq_mhz` | OK — `mtime` increments every `clk_main` cycle with no prescaler (`Clint.scala:68`) |
| `dma_test.cc` | same NCO formula as `uart_init` | OK |
| `spi_flash.c:spi_flash_init` | **literal `SPI_CTRL_DIV(20)`** | **fixed** — now `spi_init(..., 2 MHz, ...)` |

The last one was the only divisor in the tree that did not track `clk_table`.
It was wrong in the *safe* direction here — 2.38 MHz at the 100 MHz it was
written against, 2.14 MHz at 90 — which is exactly why it would have survived
until a board moved SPIM the other way and overclocked the boot flash.

Nothing hardcodes 50 MHz; that concern is stale.

### 8. Unused ISP ports on `coralnpu_soc`

`clk_isp_i` and `ISP_DVP_*` were deliberately kept on the `coralnpu_soc` port
list so `chip_rvlab.sv` and `chip_nexus.sv` still compile unchanged. They are
now unused inputs and Vivado warns about them. Clean up when the ISP's fate is
settled (item 5).

### 9. ~~`hdl/verilog/ClockGate.sv` is modified in the working tree~~ — done

Resolved as this item asked: `SIM_DEVICE` is selected by define rather than
either value being committed. `FPGA_XILINX_7SERIES`, pinned in
`chip_rvlab.core`, picks `"7SERIES"`; everything else, the Nexus target
included, gets `"ULTRASCALE_PLUS"` as before.

Worth noting the near-miss: the value *was* committed hardcoded first, in
`dfc39ba`, before this item was re-read. Vivado only warns and retargets, so
synthesis would never have caught it — it would only have shown up as a wrong
simulation model on `xcvu13p`, which is the kind of thing that goes unnoticed
for a long time.

## Reference

* Architecture diagram, memory map, connectivity matrix and per-block resource
  usage: `doc/arch/coralnpu_soc_arch.md`, regenerate with
  `doc/arch/gen_soc_diagram.py`
* Raw hierarchical utilization: `doc/arch/xc7a200t_hier_util.rpt`
