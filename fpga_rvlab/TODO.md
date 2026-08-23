# TODO — CoralNPU on Nexys Video (XC7A200T)

Follow-up work for the `fpga_rvlab` board port. Status as of the first
timing-clean bitstream.

## Where things stand

**A timing-clean bitstream builds at 20 MHz with a 1408 KiB SRAM.** WNS +1.280 ns,
zero failing endpoints in every clock domain, 0 errors, 0 critical warnings.
The 50 MHz clock the Nexus target uses is not reachable here — see item 2.

How the LUT count came down, at each stage:

| Stage | Slice LUTs | Util% |
| --- | ---: | ---: |
| Original (4 MiB SRAM, RVV, ISP, 50 MHz) | 1,167,491 | 867 % |
| Post-synthesis (256 KiB, no RVV, no ISP) | 164,821 | 122.5 % |
| Post-`opt_design` | 83,981 | 62.4 % |
| **Final, post-route** | **83,893** | **62.7 %** |

Final configuration — 1408 KiB SRAM, 20 MHz, no RVV, no float, no ISP —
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

### 1. `clk_main` is capped near 24 MHz — worked around by running at 20 MHz

Timing closes now, but only because the clock was lowered from the 50 MHz the
Nexus target uses. Measured across three runs:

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

### 2. Pipeline the `minstret` increment  ← the real fix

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

Note **RVV is disabled** — that is the NPU. The current bitstream is a scalar
RISC-V SoC on this board, not a working CoralNPU. See item 6.

### 6. RVV does not fit the XC7A200T — measured, not estimated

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

Reducing the SRAM changes a software-visible memory map. Anything assuming
4 MiB at `0x2000_0000` needs auditing: `fpga/sw/dma_test.cc`,
`tests/cocotb/tlul/*`, `fpga/main.cc`'s `RegisterMemoryArea`,
`coralnpu_test_utils/core_mini_axi_interface.py`.

Changing `ClockFrequencyMhz` is likewise software-visible: the `clk_table` CSR
at `0x4000_1000` reports the frequency, and UART baud divisors and CLINT timer
maths derive from it. Software that reads `clk_table` adapts; anything with a
hardcoded 50 MHz will compute baud rates 2× off.

### 8. Unused ISP ports on `coralnpu_soc`

`clk_isp_i` and `ISP_DVP_*` were deliberately kept on the `coralnpu_soc` port
list so `chip_rvlab.sv` and `chip_nexus.sv` still compile unchanged. They are
now unused inputs and Vivado warns about them. Clean up when the ISP's fate is
settled (item 5).

### 9. `hdl/verilog/ClockGate.sv` is modified in the working tree

`SIM_DEVICE("ULTRASCALE_PLUS")` → `SIM_DEVICE("7SERIES")`, changed by someone
else and not required for this board — Vivado only warns and retargets.
Hard-coding it makes the attribute wrong for `xcvu13p` simulation. Select it by
define instead of committing either value.

## Reference

* Architecture diagram, memory map, connectivity matrix and per-block resource
  usage: `doc/arch/coralnpu_soc_arch.md`, regenerate with
  `doc/arch/gen_soc_diagram.py`
* Raw hierarchical utilization: `doc/arch/xc7a200t_hier_util.rpt`
