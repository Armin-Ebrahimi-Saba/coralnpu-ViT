# CoralNPU on the RVLab board (Nexys Video, XC7A200T)

This directory is the RVLab-board counterpart to [`//fpga`](../fpga), which
targets the Nexus SOM (`xcvu13p-fhga2104-2-e`). The SoC, its software and the
Verilator simulation targets are shared and still live in `//fpga`; only the
board-specific top level, clocking, pin constraints and Vivado flow live here.

Board: Digilent Nexys Video, Xilinx Artix-7 **XC7A200T-1SBG484**
(part string `xc7a200tsbg484-1`, matching `rvlab/flow/rvlab_fpga_top.py`).

## Layout

| Path | Purpose |
| --- | --- |
| `chip_rvlab.core` | FuseSoC CAPI2 core; sets the part and the `synth` target |
| `rtl/chip_rvlab.sv` | Board top level (pads → `coralnpu_soc`) |
| `rtl/clkgen_rvlab.sv` | 7-series MMCM clocking from the 100 MHz oscillator |
| `rtl/ddr_axi_tieoff.sv` | Terminates the SoC DDR AXI ports (no MIG yet) |
| `pins_rvlab.xdc` | Pin/timing constraints, pins taken from `rvlab/src/design/xdc/rvlab_fpga_top.xdc` |
| `vivado_setup_hooks.tcl` | Registers the pre-opt hook, fixes up `MemInitFile` paths |
| `vivado_pre_opt_hooks.tcl` | Runs the pin-assignment check before `opt_design` |
| `board/load_bitstream.sh` | Programs the board over the on-board FT2232H |

## Building

```sh
# Full bitstream (default 8 KiB ITCM / 32 KiB DTCM, ITCM boot)
bazel build //fpga_rvlab:build_chip_rvlab_bitstream

# Synthesis only (no place & route), useful for quick utilization checks
bazel build //fpga_rvlab:build_chip_rvlab_synth_only
```

Variants follow the same naming scheme as the Nexus targets — cross
`_highmem` (1 MiB ITCM/DTCM) with `_rom` (SPI-flash ROM boot at
`0x10000000`):

```
build_chip_rvlab_bitstream
build_chip_rvlab_bitstream_rom
build_chip_rvlab_bitstream_highmem
build_chip_rvlab_bitstream_highmem_rom
build_chip_rvlab_synth_only[...]
```

These targets are `manual`, so they are not picked up by `bazel build //...`;
they need Vivado on `PATH`.

> **Heads up:** `synth_only` completes (~40 min) and produces useful reports,
> but the design as configured is far too large for this device and
> place-and-route will not succeed. See *Resource utilization* below.

Programming, once a bitstream exists:

```sh
./fpga_rvlab/board/load_bitstream.sh -b bazel-bin/fpga_rvlab/.../chip_rvlab.bit
```

## Board I/O map

| SoC signal | Board connection |
| --- | --- |
| `clk_100mhz_i` | 100 MHz oscillator (R4) |
| `rst_ni` | `cpu_resetn` push button (G4) |
| `tck/tms/td_i/td_o/trst_n` | FT2232H JTAG (prog_d0..d4) |
| `uart_tx_o[0]`/`uart_rx_i[0]` | USB-UART bridge (AA19 / V18) |
| `uart_tx_o[1]`/`uart_rx_i[1]` | Pmod JC upper row |
| `spi_*` (ELF loader, slave) | Pmod JA |
| `spim_*` (SPI master) | Pmod JB lower row |
| `spim_flash_*` | Pmod JB upper row, reset on Pmod JC |
| `gpio[3:0]` | Pmod JC lower row |
| `i2c_scl`/`i2c_sda` | Board I2C bus (W5 / V5) |
| `led_o[7:0]` | LEDs: halted, fault, locked, rst_n, then `gpio[3:0]` |

## Resource utilization

> **The default configuration does not fit this device — it overflows LUTs by
> roughly 9×.** The numbers below are from a real post-synthesis Vivado report,
> not an estimate. Read the breakdown before planning any work on this board.

Measured with Vivado 2022.2 on `xc7a200tsbg484-1`, design `chip_rvlab`, default
memory config (8 KiB ITCM / 32 KiB DTCM), ITCM boot:

| Resource | Used | Available | Util% |
| --- | ---: | ---: | ---: |
| Slice LUTs (total) | **1,167,491** | 134,600 | **867.4 %** |
|  — LUT as logic | 474,545 | 134,600 | 352.6 % |
|  — LUT as memory (distributed RAM) | 692,946 | 46,200 | 1499.9 % |
| Slice registers | 233,959 | 269,200 | 86.9 % |
| F7 muxes | 397,251 | 67,300 | 590.3 % |
| F8 muxes | 17,667 | 33,650 | 52.5 % |
| Block RAM (RAMB36) | 360 | 365 | 98.6 % |
| DSP48E1 | 188 | 740 | 25.4 % |
| Bonded IOB | 38 | 285 | 13.3 % |
| MMCM | 1 | 10 | 10.0 % |
| BUFGCTRL | 12 | 32 | 37.5 % |

### Device capacity

Official figures for the XC7A200T, from the AMD Artix-7 product-selection
table. Note that these are **device** maxima — the `Available` column in the
Vivado report is what this specific package and part offer, and differs where
noted:

| Resource | XC7A200T (AMD table) | Vivado `Available` for `xc7a200tsbg484-1` |
| --- | ---: | ---: |
| Logic cells | 215,360 | — (not a placeable site type) |
| Slices | 33,650 | — (reported indirectly: 33,650 F8 mux sites, one per slice) |
| CLB flip-flops | 269,200 | 269,200 slice registers |
| Maximum distributed RAM | 2,888 Kb | 46,200 LUTs usable as memory |
| Block RAM/FIFO (36 Kb each) | 365 | 365 RAMB36 / 730 RAMB18 |
| Total block RAM | 13,140 Kb | — |
| CMTs (1 MMCM + 1 PLL) | 10 | 10 MMCM, 10 PLL |
| Maximum single-ended I/O | 500 | **285** bonded IOB (SBG484 package) |
| Maximum differential I/O pairs | 240 | 274 IBUFDS sites (package-dependent) |
| DSP slices | 740 | 740 DSP48E1 |

Two entries deserve care. The AMD table quotes **logic cells** (215,360), not
LUTs; Vivado counts the 134,600 physical 6-input LUTs (33,650 slices × 4), and
the two are not interchangeable. And the 500 I/O maximum applies to the largest
package — the SBG484 on this board exposes 285, which is the number the fit is
judged against.

### Reproducing, and the raw report

```sh
bazel build //fpga_rvlab:build_chip_rvlab_synth_only   # ~40 min
```

The report is written to
`bazel-bin/fpga_rvlab/build.build_chip_rvlab_synth_only/com.google.coralnpu_fpga_rvlab_chip_rvlab_0.1/synth-vivado/com.google.coralnpu_fpga_rvlab_chip_rvlab_0.1.runs/synth_1/chip_rvlab_utilization_synth.rpt`,
and the same run's `runme.log` carries the Block RAM and Distributed RAM mapping
reports the analysis below is drawn from. Verbatim, as generated:

```
---------------------------------------------------------------------------------------------------------------
| Tool Version : Vivado v.2022.2 (lin64) Build 3671981 Fri Oct 14 04:59:54 MDT 2022
| Design       : chip_rvlab
| Device       : xc7a200tsbg484-1
| Speed File   : -1
| Design State : Synthesized
---------------------------------------------------------------------------------------------------------------

1. Slice Logic
--------------

+----------------------------+---------+-------+------------+-----------+---------+
|          Site Type         |   Used  | Fixed | Prohibited | Available |  Util%  |
+----------------------------+---------+-------+------------+-----------+---------+
| Slice LUTs*                | 1167491 |     0 |          0 |    134600 |  867.38 |
|   LUT as Logic             |  474545 |     0 |          0 |    134600 |  352.56 |
|   LUT as Memory            |  692946 |     0 |          0 |     46200 | 1499.88 |
|     LUT as Distributed RAM |  692946 |     0 |            |           |         |
|     LUT as Shift Register  |       0 |     0 |            |           |         |
| Slice Registers            |  233959 |     0 |          0 |    269200 |   86.91 |
|   Register as Flip Flop    |  233945 |     0 |          0 |    269200 |   86.90 |
|   Register as Latch        |      14 |     0 |          0 |    269200 |   <0.01 |
| F7 Muxes                   |  397251 |     0 |          0 |     67300 |  590.27 |
| F8 Muxes                   |   17667 |     0 |          0 |     33650 |   52.50 |
+----------------------------+---------+-------+------------+-----------+---------+
* Warning! The Final LUT count, after physical optimizations and full implementation,
  is typically lower. Run opt_design after synthesis for a more realistic count.

2. Memory
---------

+-------------------+------+-------+------------+-----------+-------+
|     Site Type     | Used | Fixed | Prohibited | Available | Util% |
+-------------------+------+-------+------------+-----------+-------+
| Block RAM Tile    |  360 |     0 |          0 |       365 | 98.63 |
|   RAMB36/FIFO*    |  360 |     0 |          0 |       365 | 98.63 |
|     RAMB36E1 only |  360 |       |            |           |       |
|   RAMB18          |    0 |     0 |          0 |       730 |  0.00 |
+-------------------+------+-------+------------+-----------+-------+

3. DSP
------

+----------------+------+-------+------------+-----------+-------+
|    Site Type   | Used | Fixed | Prohibited | Available | Util% |
+----------------+------+-------+------------+-----------+-------+
| DSPs           |  188 |     0 |          0 |       740 | 25.41 |
|   DSP48E1 only |  188 |       |            |           |       |
+----------------+------+-------+------------+-----------+-------+

4. IO and GT Specific (non-zero rows only)
------------------------------------------

+-----------------------------+------+-------+------------+-----------+-------+
|          Site Type          | Used | Fixed | Prohibited | Available | Util% |
+-----------------------------+------+-------+------------+-----------+-------+
| Bonded IOB                  |   38 |     0 |          0 |       285 | 13.33 |
+-----------------------------+------+-------+------------+-----------+-------+

5. Clocking (non-zero rows only)
--------------------------------

+------------+------+-------+------------+-----------+-------+
|  Site Type | Used | Fixed | Prohibited | Available | Util% |
+------------+------+-------+------------+-----------+-------+
| BUFGCTRL   |   12 |     0 |          0 |        32 | 37.50 |
| MMCME2_ADV |    1 |     0 |          0 |        10 | 10.00 |
+------------+------+-------+------------+-----------+-------+

7. Primitives
-------------

+------------+--------+---------------------+
|  Ref Name  |  Used  | Functional Category |
+------------+--------+---------------------+
| RAMD64E    | 690176 |  Distributed Memory |
| MUXF7      | 397251 |               MuxFx |
| LUT6       | 261620 |                 LUT |
| FDCE       | 204339 |        Flop & Latch |
| LUT4       | 151856 |                 LUT |
| LUT5       |  87882 |                 LUT |
| LUT3       |  38086 |                 LUT |
| LUT2       |  29263 |                 LUT |
| FDRE       |  29044 |        Flop & Latch |
| MUXF8      |  17667 |               MuxFx |
| CARRY4     |  10395 |          CarryLogic |
| LUT1       |   3132 |                 LUT |
| RAMD32     |   2082 |  Distributed Memory |
| RAMS64E    |   1282 |  Distributed Memory |
| RAMS32     |    726 |  Distributed Memory |
| FDPE       |    559 |        Flop & Latch |
| RAMB36E1   |    360 |        Block Memory |
| DSP48E1    |    188 |    Block Arithmetic |
| OBUF       |     19 |                  IO |
| IBUF       |     19 |                  IO |
| LDCE       |     14 |        Flop & Latch |
| BUFG       |     10 |               Clock |
| OBUFT      |      6 |                  IO |
| FDSE       |      3 |        Flop & Latch |
| BUFGCTRL   |      2 |               Clock |
| MMCME2_ADV |      1 |               Clock |
+------------+--------+---------------------+

8. Black Boxes: none
9. Instantiated Netlists: none
```

### Why it does not fit

The blocker is **not** the TCMs and **not** the logic — it is the shared 4 MiB
SRAM at `0x2000_0000`. The Chisel subsystem generates it as `SRAM_262144x128`:
128 banks of 2K × 128 bits, 32 KiB each. On this device:

* **45 banks** were mapped to block RAM, at 8 RAMB36 each — that is all 360
  RAMB36 the design uses, 98.6 % of the 365 the device has.
* **The remaining 83 banks** had nowhere left to go and were implemented in
  **distributed LUT RAM**: 83 × 2048 = 169,984 `RAM128X1D` primitives.
* The ITCM (512 × 128) and DTCM (2K × 128) landed in LUT RAM too, adding 2,560
  more, for 172,544 `RAM128X1D` in total — which is where the 692,946
  LUT-as-memory and 397,251 F7 muxes come from.

The arithmetic is simply unwinnable: 4 MiB of SRAM is **32,768 Kb** of storage,
and this device has **13,140 Kb of block RAM in total and no UltraRAM at all**.
Even devoting 100 % of BRAM to it holds only about 40 % of the array — under
1.6 MiB. The spill has nowhere cheap to land either: the device tops out at
2,888 Kb of distributed RAM, and the 83 overflow banks alone want 2,656 KiB.
The xcvu13p the Nexus target uses has ~94,000 Kb of block RAM *plus* 360 Mb of
UltraRAM, so the same RTL is comfortable there.

### What would have to change

Nothing in this directory can fix it — the SRAM size is baked into the
pre-generated Chisel subsystem (`//fpga/ip/coralnpu_chisel_subsystem_default`),
so making CoralNPU fit an XC7A200T requires generating a subsystem with a much
smaller SRAM (on the order of 1 MiB or less, sized against 13,140 Kb of BRAM),
and confirming the 128-bit banks map to BRAM rather than LUT RAM. That is a
change to the Chisel configuration and `//fpga`, not to the board port.

Two things the run did establish, which are worth keeping:

* The board port itself is sound — RTL elaborates, the XDC parses, generated
  clocks derive, all 38 pins are assigned, and the clocking maps to a single
  MMCM. Nothing in `rtl/`, `pins_rvlab.xdc` or `chip_rvlab.core` is implicated
  in the overflow.
* Logic (as opposed to memory) is not the problem: 474,545 LUTs as logic is
  still 3.5× over, but registers land at 87 % and DSPs at 25 %, so a
  memory-reduced configuration is worth measuring rather than assuming hopeless.

`synth_only` reports *post-synthesis* numbers, which Vivado notes are typically
higher than the final count after `opt_design` and implementation. That caveat
does not rescue an 867 % LUT figure, but it does mean a re-measured, smaller
configuration deserves a full `bitstream` run before being called a fit.

## What it took to support this board

The board-specific files are **new and confined to this directory**. Fitting
the vector unit on this device and closing timing still needed changes to
shared RTL under `//hdl` and `//fpga`. Several of them apply to the Nexus target
and the Verilator simulation too, notably the VLEN, the dispatch width, the
ISP removal and `REDUCE_LMUL`.

| Change | Files | Commit |
| --- | --- | --- |
| RVV VLEN 128 → 64 (a global constant) and backend shrunk to DISPATCH2: 4 VRF read ports instead of 6, 2 uops/cycle instead of 3, half-depth ALU/MUL/FMA reservation stations | `hdl/chisel/src/coralnpu/BUILD`, `fpga/BUILD`, `fpga/chip_nexus.core`, `fpga/coralnpu_soc.core` | `093922fa` |
| ISP made optional and removed: no ISP ports, AXI bridges or `isp_axi_clk` domain | `CrossbarConfig.scala`, `SoCChiselConfig.scala`, `CoralNPUChiselSubsystem.scala`, `fpga/rtl/coralnpu_soc.sv` | `64d80118` |
| RVV builds without vector float (Zve32f off on this board); FP-only backend modules wrapped in `` `ifdef ZVE32F_ON `` | `RvvCore.scala`, `SCore.scala`, `hdl/verilog/rvv/design/RvvCore.sv`, five `rvv_backend_f*`/`sqrt7` files | `e8df78fd`, `43a01f3c`, `df58e2be` |
| VLEN-dependent bugs exposed by VLEN=64: unit-stride LSU address step hardcoded to 16; `vl` CSR one bit too narrow | `Lsu.scala`, `Csr.scala` | `7277c376` |
| Timing: `minstret` count registered before its adder; `REDUCE_LMUL=0` | `Csr.scala`, `RvvCore.sv` | `6adc0510` |
| Area: dequeue view of `CircularBufferMulti` indexed instead of rotated | `CircularBufferMulti.scala` | `7c17cd68` |
| 7-series: RVV `mul8` cell mapped to DSP48; BUFGCE `SIM_DEVICE` chosen by `FPGA_XILINX_7SERIES` | `rvv_backend_mul_unit_mul8.sv`, `hdl/verilog/ClockGate.sv` | `dfc39ba0`, `99115f13` |
| Bus fixes: response slot reserved at issue (queue 3 deep); error responder holds its response until accepted | `TlulToSram.scala`, `TlulSocket1N.scala` | `66586c06`, `285b9a0c` |
| Generated `RvvCoreWrapper` prints its configuration and `$fatal`s on a VLEN mismatch | `RvvCore.scala` | `deb1857c` |

Files written from scratch, in the order they matter:

| File | Why it was needed |
| --- | --- |
| `rtl/chip_rvlab.sv` | A board top level had to exist. `chip_nexus.sv` is unusable here: it takes a differential clock, instantiates `STARTUPE3` and a DDR4 MIG, and exposes camera pins this board does not have. |
| `rtl/clkgen_rvlab.sv` | `clkgen_xilultrascaleplus.sv` is UltraScale+-only — `IBUFDS` for the differential input, `MMCME2_ADV`, `BUFGCE`. This board has a single-ended 100 MHz oscillator and a 7-series device, so it needs `BUFG` + `MMCME2_BASE`. The VCO runs at 900 MHz rather than 1200, so that the 18 MHz main clock (and 90 MHz SPI master clock) divide exactly; see `TODO.md` item 1. |
| `rtl/ddr_axi_tieoff.sv` | `coralnpu_soc` always exposes two DDR AXI ports. With no MIG on this board they would dangle and the fabric would hang on the first DDR access, so both ports are terminated and return `SLVERR`. |
| `pins_rvlab.xdc` | Every top-level port needs a package pin and the incoming clocks need constraining. Pins are transcribed from `rvlab/src/design/xdc/rvlab_fpga_top.xdc`. |
| `chip_rvlab.core` | FuseSoC needs a core file to know the part (`xc7a200tsbg484-1`), the top module, the file list and the parameter values. |
| `BUILD` | Bazel needs the eight `fusesoc_build` targets and the pin-check test. It references `//fpga` for the shared SoC sources and cores rather than copying them. |
| `rtl/BUILD` | Exposes the three RTL files as a filegroup so the FuseSoC action can stage them. |
| `vivado_setup_hooks.tcl` | Same `MemInitFile` sandbox-path fixup as the Nexus flow, minus the DDR4 bitstream-stitching hook, which has nothing to stitch here. |
| `vivado_pre_opt_hooks.tcl` | Runs the pin check before `opt_design`. The Nexus version also sources `pblock_u_isp.tcl`; there is no ISP floorplan on this board. |
| `check_pin_assignments.tcl` | Copied verbatim from `//fpga`. Could be shared instead of duplicated — see below. |
| `board/load_bitstream.sh` | Convenience only. The Nexus loader ships a bitstream to a SOM over ssh; this board is programmed locally over its own FT2232H. |

Deliberately **not** duplicated: the SoC RTL, all IP under `//fpga/ip`, the
software and drivers under `//fpga/sw`, and the Verilator targets. `BUILD` here
pulls them in by label (`//fpga:rtl_files_common`, `//fpga:coralnpu_soc.core`,
the Chisel subsystem cores, …), so a change to the SoC reaches both boards.

Two loose ends left by that approach:

* **`check_pin_assignments.tcl` is a copy.** It is identical to
  `//fpga/check_pin_assignments.tcl` apart from being staged from this
  directory. Fixing a bug in one will not fix the other. Promoting it to a
  shared location would need a small change to `//fpga`, which is why it was
  copied instead.
* **The SoC-source list in `BUILD` is a copy.** Starlark lists are file-scoped,
  so `CORALNPU_SOC_SRCS_COMMON` / `CORALNPU_SOC_CORES_COMMON` are repeated here
  rather than imported. The clean fix is to move them into a `.bzl` file that
  both packages load — again, a change to `//fpga`.

### One shared file is currently modified

`hdl/verilog/ClockGate.sv` is modified in the working tree: the `FPGA_XILINX`
branch's `BUFGCE` had `SIM_DEVICE("ULTRASCALE_PLUS")` and now reads
`SIM_DEVICE("7SERIES")`. Vivado only warns about the mismatch and retargets the
primitive automatically, so this is **not** required to build for this board.

It is worth being aware that this file is shared with the Nexus target: hard-
coding `7SERIES` makes the attribute wrong for `xcvu13p` in the same way it was
wrong here, which matters for functional simulation of the netlist (the
attribute does not affect synthesised hardware). If the value needs to be
correct for both, it should be selected by a define rather than pinned to
either device family.

## Known gaps versus the Nexus target

* **No DDR.** The Nexus target instantiates a DDR4 MIG; this board has DDR3
  and no controller is wired up yet. `ddr_axi_tieoff` completes DDR
  transactions with `SLVERR` so an access faults instead of hanging the
  fabric. Adding DDR3 means generating a MIG 7-series IP and replacing the
  tie-offs (`rvlab/src/rtl/ddr3` and `rvlab/src/design/xdc/rvlab_ddr.xdc` are
  a useful reference). Start from `rtl/ddr3/`, not the rvlab clone: rvlab's
  DDR3 path has three defects that wedge the CPU or lose writes, and that
  directory holds the fixed files, the patches, and a stalled-transaction
  watchdog. See `rtl/ddr3/README.md` and `doc/bringup/`.
* **No camera/ISP.** The DVP inputs are tied to zero; the ISP clock is still
  generated so `coralnpu_soc` keeps its normal structure.
* **The design does not currently fit.** Measured, not predicted: the default
  configuration needs 867 % of the device's LUTs, because the shared 4 MiB SRAM
  (32,768 Kb) cannot fit in 13,140 Kb of block RAM and spills into distributed
  LUT RAM. See *Resource utilization* above for the full breakdown and what
  would have to change. The `_highmem` variants add 2 MiB of TCM on top of
  that, so they are further out of reach still. Synthesis runs to completion
  and the reports are useful; place-and-route will not succeed.
