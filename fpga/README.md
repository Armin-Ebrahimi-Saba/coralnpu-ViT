# `//fpga` — CoralNPU SoC, Verilator simulation, and the Nexus bitstream

This directory holds everything between the CoralNPU core complex (generated
from Chisel, in `//hdl/chisel`) and a running system: the SystemVerilog SoC that
wraps it, the peripherals, the bare-metal software and tests, the Verilator
simulation model, and the Vivado flow that produces a bitstream for the **Nexus**
SOM.

Two top levels are built from the same SoC:

| Top level | Where | Tool | Purpose |
| --- | --- | --- | --- |
| `chip_verilator` | `rtl/chip_verilator.sv` | Verilator | simulation, with DPI models for UART, JTAG, SPI, GPIO, display, flash and camera |
| `chip_nexus` | `rtl/chip_nexus.sv` | Vivado | bitstream for the Nexus SOM (`xcvu13p-fhga2104-2-e`) |

A third board lives in [`//fpga_rvlab`](../fpga_rvlab) (Nexys Video,
XC7A200T); it reuses this directory's SoC and software and only adds its own
top level, clocking and constraints.

---

## Clocks

Set in `BUILD` and passed to both the RTL parameters and the `clk_table` CSR so
software can read back the real frequencies:

| Clock | Frequency | Source | Used by |
| --- | --- | --- | --- |
| `clk` (main) | **50 MHz** | `MMCME2_ADV` CLKOUT0, `rtl/clkgen_xilultrascaleplus.sv` | core complex, TCMs, most peripherals |
| `clk_spim` | **100 MHz** | CLKOUT2 | both SPI masters (peripheral + boot flash) |
| `clk_isp` | **10 MHz** | CLKOUT4 | ISP (`ispyocto`) |
| `c0_ddr4_ui_clk` | from the DDR4 MIG | `ddr_system_bd_ddr4_0_0` | DDR AXI ports of the SoC |
| board input | 100 MHz differential (`clk_p_i`/`clk_n_i`) | board oscillator, `IBUFDS` | MMCM input |
| `tck_i` | 500 kHz (constraint ceiling) | external debug adapter | RISC-V debug tap |
| `spi_clk_i` | 12 MHz | host FTDI (ELF loader) | SPI slave port |

Note that the Verilator build uses 50 MHz for `SpimClockFrequencyMhz` while the
Nexus bitstream uses 100 MHz — see `_VERILATOR_NAME_MAP` and `_NEXUS_NAME_MAP`
in `BUILD`.

## Memory map

Defined once in `//hdl/chisel/src/soc/CrossbarConfig.scala` and shared by every
target; the C headers under `sw/` mirror it.

| Base | Size | Region |
| --- | --- | --- |
| `0x0000_0000` | 8 KiB / 1 MiB | ITCM |
| `0x0001_0000` | 32 KiB | DTCM (default memory config) |
| `0x0010_0000` | 1 MiB | DTCM (`_highmem` config) |
| `0x0003_0000` | 4 KiB | core-local CSR window (default config) |
| `0x0020_0000` | 4 KiB | core-local CSR window (`_highmem` config) |
| `0x0200_0000` | 64 KiB | CLINT (`mtime`, `mtimecmp`) |
| `0x0C00_0000` | 64 MiB | PLIC |
| `0x1000_0000` | 32 KiB | boot ROM (`_rom` variants; `BootAddr` points here) |
| `0x2000_0000` | 4 MiB | SRAM (128-bit port) |
| `0x4000_0000` | 4 KiB | UART0 (`sw/uart.h`) |
| `0x4000_1000` | 4 KiB | clock table CSRs (`sw/clk.h`) |
| `0x4001_0000` | 4 KiB | UART1 |
| `0x4002_0000` | 4 KiB | SPI master (`sw/spi.h`) |
| `0x4003_0000` | 4 KiB | GPIO (`sw/gpio.h`) |
| `0x4004_0000` | 4 KiB | I2C master (`sw/i2c.c`) |
| `0x4005_0000` | 4 KiB | DMA (`sw/dma.h`) |
| `0x4007_0000` | 4 KiB | SPI master for boot flash |
| `0x5000_0000` | 1 MiB | ISP control (`ispyocto`, on `clk_isp`) |
| `0x7000_0000` | 4 KiB | DDR controller CSRs (on the DDR UI clock) |
| `0x8000_0000` | 2 GiB | DDR memory window (128-bit port) |

**Memory configurations.** Every build comes in two flavours, selected by
`_MEM_CONFIGS` in `BUILD`:

* **default** — 8 KiB ITCM, 32 KiB DTCM, DTCM at `0x0001_0000`
* **`_highmem`** — 1 MiB ITCM, 1 MiB DTCM, DTCM at `0x0010_0000`

They are not just parameters: each pulls a *different pre-generated Chisel
subsystem* (`ip/coralnpu_chisel_subsystem_default` vs `..._highmem`). Linker
scripts follow automatically via `//rules:linker.bzl`.

**Boot modes.** Crossed with the memory configs by `_BOOT_MODES`:

* **ITCM boot** (default) — `BootAddr = 0`; a host pushes an ELF in over the SPI
  slave port or JTAG, then releases the core.
* **`_rom` boot** — `BootAddr = 0x1000_0000`, `EnableAutoboot=1`, and
  `MemInitFile` preloads the ROM contents into the bitstream. The ROM code
  (`sw/rom_boot/`) copies an image out of SPI flash and jumps to it.

---

## Nexus board pinout

From `pins_nexus.xdc` (device `xcvu13p-fhga2104-2-e`, mostly LVCMOS18):

| Function | Ports | Pins |
| --- | --- | --- |
| Board clock | `clk_p_i` / `clk_n_i` | U13 / T13 (DIFF_SSTL18_I) |
| Reset | `rst_ni` | AR19 |
| RISC-V JTAG | `tck_i`, `tms_i`, `td_i`, `td_o`, `trst_ni` | AW18, BE18, BB19, BE17, BC19 |
| SPI slave (ELF loader, FTDI) | `spi_clk_i`, `spi_csb_i`, `spi_mosi_i`, `spi_miso_o` | AV19, AW20, AV20, AV18 |
| SPI master | `spim_mosi_o`, `spim_miso_i` (+ sclk/csb) | AY38, BA39 (PMOD4) |
| SPI boot flash | `spim_flash_sclk_o`, `mosi`, `miso`, `csb`, `rst_no` | A16, B16, C13, A14, C15 |
| GPIO | `gpio[1:0]` (of `gpio[3:0]`) | AW35, AY35 (PMOD4) |
| UART0 | `uart_tx_o[0]`, `uart_rx_i[0]` | BF20, BD20 |
| UART1 | `uart_tx_o[1]`, `uart_rx_i[1]` | R23, T23 |
| I2C | `i2c_scl`, `i2c_sda` | AR35, AT35 (PMOD2) |
| Status LEDs | `io_halted`, `io_fault`, `ddr_cal_complete_o`, `io_ddr_mem_axi_aw_ready`, `io_ddr_mem_axi_ar_ready`, `ddr_ui_clk`, `ddr_ui_clk_sync_rst` | T31, P31, N37, M38, L38, L36, K36 (LVCMOS12) |
| Camera (DVP) | `ISP_DVP_D[7:0]`, `PCLK`, `HSYNC`, `VSYNC`, `CAM_INT`, `CAM_TRIG` | PMOD1/PMOD2, AK29…AT37 |
| DDR4 | `c0_ddr4_*`, `c0_sys_clk_p/n` | `ip/ddr4_stub/pins_ddr_stub.xdc` or `//internal/fpga/ip/ddr4:pins_ddr.xdc` |

`ISP_DVP_PCLK` needs `CLOCK_DEDICATED_ROUTE FALSE` because AN33 has no clock
resources — this is deliberate, not a warning to silence elsewhere.

---

## Files

### Top-level RTL — `rtl/`

| File | Role |
| --- | --- |
| `coralnpu_soc.sv` | The SoC. Instantiates the Chisel subsystem, TCMs, ROM, UARTs, SPI, I2C, GPIO, DMA, ISP and the DDR AXI ports. Shared by every top level. |
| `chip_nexus.sv` | Nexus top level: pads, IOBUFs, `STARTUPE3`, the DDR4 MIG instance, JTAG tap, clkgen. |
| `chip_verilator.sv` | Simulation top level: same SoC, DPI models instead of pads. |
| `clkgen_wrapper.sv` | Thin wrapper picking the technology-specific clock generator. |
| `clkgen_xilultrascaleplus.sv` | UltraScale+ `MMCME2_ADV` + `IBUFDS` + `BUFGCE`s producing the main/ISP/SPIM clocks. |
| `clk_table.sv` | CSR block reporting the three clock frequencies to software (`sw/clk.h`). |
| `autoboot.sv` | Releases the core from reset without a debugger; instantiated only when `EnableAutoboot=1` (the `_rom` variants). |
| `top_pkg.sv` | Top-level constants and the UART sideband structs. Exported as the virtual core `lowrisc:virtual_constants:top_pkg`. |
| `top_racl_pkg.sv` | RACL (access-control) constants; satisfies OpenTitan's `top_racl_pkg` virtual dependency. |

### FuseSoC core files

| File | Role |
| --- | --- |
| `coralnpu_soc.core` | The SoC core: dependencies on OpenTitan IP, TL-UL, the Chisel subsystem, I2C and the ISP. Has both a `sim` (Verilator) and a `synth` (Vivado) target. |
| `chip_nexus.core` | Nexus bitstream build: part `xcvu13p-fhga2104-2-e`, top `chip_nexus`, constraints and Vivado hooks. |
| `chip_verilator.core` | Verilator build: top `chip_verilator`, pulls in every DPI model, sets `--trace`/FST options. |
| `coralnpu_soc_pkg.core` | Wraps `rtl/top_pkg.sv`, declared `virtual: lowrisc:virtual_constants:top_pkg`. |
| `racl_pkg.core` | Wraps `rtl/top_racl_pkg.sv`, declared `virtual: lowrisc:virtual_constants:top_racl_pkg`. |

### Vivado flow scripts

| File | Role |
| --- | --- |
| `vivado_setup_hooks.tcl` | Runs at project setup: promotes the missing-`$readmemh`-file warning to an error, rewrites a sandbox-relative `MemInitFile` into an absolute path, registers the pre-opt hook, and registers the post-bitstream hook when the real DDR4 core is present. |
| `vivado_pre_opt_hooks.tcl` | `STEPS.OPT_DESIGN.TCL.PRE`: sources the pin check and the ISP pblock script before implementation. |
| `check_pin_assignments.tcl` | Fails the build if any top-level port lacks a `PACKAGE_PIN` (skipping DDR data/strobe pins when the DDR stub is in use). Catches the mistake before hours of place-and-route. |
| `pblock_u_isp.tcl` | Creates `pblock_u_isp` and floorplans the ISP hierarchy into it to help timing closure. |
| `vivado_hook_write_bitstream_post.tcl` | `STEPS.WRITE_BITSTREAM.TCL.POST`: stitches the DDR4 calibration microcode into the bitstream via an MMI, using the same endian-reversed BRAM sort as `create_final_mmi.tcl`. Only registered when the real DDR4 IP is present. |
| `extract_bram_details.tcl` | Standalone helper: opens the implemented design and dumps the calibration MicroBlaze's BRAM placement to `bram_details.txt`. |
| `create_final_mmi.tcl` | Standalone helper: turns `bram_details.txt` into a complete `.mmi` for the calibration firmware. |
| `convert_stitched_to_bin_smap.tcl` | Converts the stitched `.bit` into the `.bin` (SMAP/no bit-swap) format the Nexus loader expects. |
| `pins_nexus.xdc` | Nexus pin, clock and false-path constraints — see the table above. |
| `check_pins.py` | The same port-vs-XDC check as a `bazel test` (`:check_pins_test`), so a missing pin fails in seconds rather than in Vivado. |

### Build and tooling

| File | Role |
| --- | --- |
| `BUILD` | All Bazel targets: the two `template_rule(fusesoc_build, …)` families, the software libraries and tests, Verilator flags (`verilator_options_*`, `make_options`), and the ROM/flash image genrules. |
| `main.cc` | Verilator harness: backdoor-loads an ELF into the Chisel SRAMs, wires up the simulation control extensions. |
| `get_bitstream.sh` | Downloads a prebuilt `chip_nexus.bin` from Artifact Registry for a given git ref, instead of building locally. |
| `nexus/load_bitstream.sh` | Copies a bitstream to a Nexus SOM over ssh and programs it (powering the camera down first, since loading with it powered can wedge it). |
| `0001-Export-hw-ip_templates.patch` | Applied to the vendored OpenTitan checkout so `hw/ip_templates` is exported to Bazel. |
| `0002-Use-hermetic-verilator-in-fusesoc-build.patch` | Makes OpenTitan's `fusesoc_build` rule use the hermetic Verilator toolchain instead of one from `PATH`. |
| `ispyocto_core.patch` | Removes lint waivers from the vendored `ispyocto` core. |

### IP — `ip/`

| Directory | Role |
| --- | --- |
| `coralnpu_chisel_subsystem_default/` | Generated Chisel subsystem, 8 KiB ITCM / 32 KiB DTCM (`.core.tpl` is templated at build time). |
| `coralnpu_chisel_subsystem_highmem/` | Same, 1 MiB ITCM / 1 MiB DTCM. |
| `coralnpu_tlul/` | TL-UL packages for the 32-bit and 128-bit bus widths used across the SoC. |
| `i2c_master/` | The I2C master block (has its own README). |
| `ispyocto/` | The ISP pipeline plus its TL-UL↔AHB-Lite bridge. |
| `ddr4_stub/` | Port-compatible stand-in for the DDR4 MIG, used when `//internal` is absent so the design still builds without the real IP. |
| `display_dpi/`, `gpio_dpi/`, `spi_dpi_master/`, `s25fl512s_dpi/` | DPI models for simulation: Waveshare display, GPIO, SPI host, and an S25FL512S flash. |
| `hm01b0_model/` | Behavioural model of the HM01B0 camera for ISP simulation. |

### Software — `sw/`

Bare-metal drivers and tests, built with `coralnpu_v2_binary` / run with
`coralnpu_v2_sim_test`:

* **Drivers**: `clk`, `uart`, `gpio`, `spi`, `spi_flash`, `i2c`, `dma`,
  `display_hal`/`display_renderer`.
* **Tests**: `*_test.c/cc` — these become both standalone binaries and Verilator
  simulation tests. `trivial_pass_sim_test` deliberately uses the SPI loader
  path to keep the `spi2tlul` ELF-load bridge under regression.
* **`rom_boot/`**: the ROM boot path — `crt0.S`, `main.c`, the `rom.ld` /
  `rom_highmem.ld` linker scripts, `make_flash_image.py`, and the end-to-end
  `rom_boot_sim_test.py`.
* **`flash_tool*`**: on-target flash programmer plus its host-side drivers
  (`flash_tool_ftdi.py` over an FTDI SPI master, `flash_tool_lib.py` shared).

---

## Building

Simulation (fast, runs in CI):

```sh
bazel build //fpga:build_chip_verilator            # default memory config
bazel build //fpga:build_chip_verilator_highmem
bazel test  //fpga:trivial_pass_sim_test           # a software test in Verilator
bazel test  //fpga:rom_boot_sim_test               # full ROM + flash boot path
```

Bitstream (needs Vivado; these targets are `manual`, so `bazel build //...`
skips them):

```sh
bazel build //fpga:build_chip_nexus_bitstream
bazel build //fpga:build_chip_nexus_synth_only     # stops after synthesis (--pnr=none)
```

Both families cross memory config with boot mode, giving names like
`build_chip_nexus_bitstream_highmem_rom` and
`build_chip_verilator_highmem_rom`.

Useful knobs:

```sh
# Verilator thread count / C++ compile parallelism (defaults come from nproc)
bazel build //fpga:build_chip_verilator \
  --//fpga:verilator_options_default="--threads 4" --//fpga:make_options=-j8
```

## Resource utilization

**No utilization figures are recorded here yet.** Nothing in this repository
stores a Vivado report, and the `xcvu13p` part cannot be synthesized without a
Vivado install that includes the UltraScale+ device files — so any number
written here without a build behind it would be a guess. Generate them and fill
in the table below:

```sh
bazel build //fpga:build_chip_nexus_synth_only        # stops after synthesis
```

The report lands in the target's output directory under
`com.google.coralnpu_fpga_chip_nexus_0.1/synth-vivado/`, alongside the Vivado
project. `report_utilization` in the run log gives the same numbers; for a
post-implementation view use `build_chip_nexus_bitstream` instead, whose
utilization reflects the placed and routed design.

Device capacity for the Nexus part (`xcvu13p-fhga2104-2-e`), from the
UltraScale+ datasheet, as the denominator for those numbers:

| Resource | Available on xcvu13p |
| --- | --- |
| CLB LUTs | 1,728,000 |
| CLB flip-flops | 3,456,000 |
| Block RAM (RAMB36) | 2,688 (94.5 Mb) |
| UltraRAM (URAM288) | 1,280 (360 Mb) |
| DSP slices (DSP48E2) | 12,288 |

| Design | LUT | FF | BRAM | URAM | DSP |
| --- | --- | --- | --- | --- | --- |
| `bitstream` (8 KiB ITCM / 32 KiB DTCM) | — | — | — | — | — |
| `bitstream_highmem` (1 MiB / 1 MiB) | — | — | — | — | — |

Expect the memory configuration to dominate the difference between the two rows:
the `_highmem` variant adds ~2 MiB of TCM (≈16,384 Kb of BRAM/URAM) over the
default. The ISP (`ip/ispyocto`) is the other large block, and is the reason
`pblock_u_isp.tcl` floorplans it explicitly.

For a sense of scale, the memory side has been measured on the other board: a
synthesis run of the same SoC for the Artix-7 target
([`//fpga_rvlab`](../fpga_rvlab/README.md#resource-utilization)) shows the
shared 4 MiB SRAM at `0x2000_0000` generated as 128 banks of 2K × 128 bits,
needing 32,768 Kb. That is comfortable on the xcvu13p (~94,000 Kb of BRAM plus
360 Mb of URAM) and impossible on an Artix-7 XC7A200T, which has 13,140 Kb of
BRAM and no URAM — the SRAM, not the TCMs, is the dominant memory cost in this
design.

## Notes and gotchas

* **`//internal` changes the build graph.** When the `internal/` directory is
  present, the real DDR4 IP and its constraints are used; otherwise
  `ip/ddr4_stub` stands in. This is decided at workspace-fetch time via
  `@internal_check//:status.bzl`, so adding or removing that directory requires
  a `bazel clean`.
* **ITCM/DTCM sizes are not free parameters.** Changing them means switching to
  the matching pre-generated Chisel subsystem; that is what the `_highmem`
  variants exist for.
* **Pin checks run twice** — once as a Bazel test (`:check_pins_test`, seconds)
  and once inside Vivado before `opt_design` (`check_pin_assignments.tcl`).
  Both must pass; the first is there so the second rarely fires.

---

## CoralNPU Nexus FPGA Operations

This document describes how to operate the CoralNPU Nexus FPGA emulation boards (e.g., Board 09, Board 10) in the lab.

### Loading the Bitstream

The FPGA configuration is volatile (stored in SRAM) and is **not** automatically loaded from flash on power-up or reset.

To load the bitstream, you must run `zturn` on the Zynq SOM Linux system.

1. SSH to the SOM (replace `XX` with the board ID, e.g., `09` or `10`):

   ```bash
   ssh root@nexusXX.mtv.corp.google.com
   ```

2. Run `zturn` to load the bitstream:

   ```bash
   cd /mnt/mmcp1
   ./zturn -d a chip_nexus.bin
   ```

   *Note: `zturn` returns exit code `1` on success.*

### Reset Mechanisms: Hard vs. Soft Reset

The platform supports two reset mechanisms. **Always prefer Soft Reset (`--soft_reset`) for normal operations.**

| Feature | Hard Reset (`--reset`) | Soft Reset (`--soft_reset`) |
| :--- | :--- | :--- |
| **Mechanism** | Physical `PROG_B` pin toggle (via FTDI ADBUS7). | SPI Opcode `0x03` command. |
| **FPGA Bitstream** | **Wiped** (SRAM cleared). | **Preserved** (remains configured). |
| **DDR Calibration** | **Lost** (requires reload + 1s wait). | **Preserved** (remains active). |
| **SoC Registers** | Reset to defaults (after reload). | Reset to defaults immediately. |
| **SOM Reload** | **Required** (via `zturn`). | **Not required**. Immediately ready. |
| **Execution Time** | ~3 seconds (reload + calibration). | Microseconds. |

#### When to use which

* **Use Soft Reset (`--soft_reset`) by default**:
  * To reset the core and peripherals to a clean state between test runs.
  * To recover from an AXI/TL-UL bus hang (e.g., if you accessed DDR before it calibrated).
  * *Command*:

      ```bash
      nexus_loader --serial Nexus-FTDI-XX --soft_reset
      ```

* **Use Hard Reset (`--reset`) ONLY when**:
  * The FPGA is completely unresponsive and `soft_reset` fails (e.g., the FPGA is unconfigured or the SPI slave logic is hung).
  * You want to completely clear the FPGA state before loading a new bitstream.
  * *Command*:

    ```bash
    nexus_loader --serial Nexus-FTDI-XX --reset
    ```

  * **CRITICAL**: You **MUST** run `zturn` on the SOM to reload the bitstream immediately after a hard reset!

---

### DDR Calibration Timing

* DDR calibration starts automatically after the bitstream is loaded (either on power-up or after `zturn`), but it is **NOT instant** (it can take up to 1 second).
* **DO NOT** attempt to read or write to the DDR memory range (`0x80000000`) immediately after loading.
* Accessing DDR before calibration completes will stall the TLUL-to-AXI bridge, hanging the entire crossbar and blocking subsequent transactions.
* If this happens, run `--soft_reset` to unjam the bus.

---

### Troubleshooting & Recovery

If you encounter consistent read/write timeouts (e.g., `Failed to read word` or `RMW read failed`):

#### Phase 1: Fast Recovery (Non-Destructive)

Try to recover the bus using soft reset:

```bash
## 1. Run soft reset (this will also unjam the FTDI MPSSE if it was hung)
nexus_loader --serial Nexus-FTDI-XX --soft_reset

## 2. Verify responsiveness by reading address 0x0
nexus_loader --serial Nexus-FTDI-XX --read_word_addr 0x0
```

If this succeeds, you can resume testing immediately.

#### Phase 2: Full Recovery (Destructive)

If Phase 1 fails (meaning the FPGA is empty or in a fatal state), you must perform a full hard reset and reload:

```bash
## 1. Hard reset (wipes FPGA)
nexus_loader --serial Nexus-FTDI-XX --reset

## 2. Reload bitstream via SOM
ssh root@nexusXX.mtv.corp.google.com "cd /mnt/mmcp1 && ./zturn -d a chip_nexus.bin"

## 3. Wait 1 second for DDR calibration, then verify
sleep 1
nexus_loader --serial Nexus-FTDI-XX --read_word_addr 0x0
```
