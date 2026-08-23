# CoralNPU — Project Structure

CoralNPU is an open-source neural processing unit (NPU) IP designed by Google Research. It is a fused scalar + vector (SIMD) + matrix processor based on a 32-bit RISC-V ISA (`rv32imf_zve32x_zicsr_zifencei_zbb`), targeting ultra-low-power wearable SoCs.

---

## Top-Level Layout

```
coralnpu/
├── hdl/            # Hardware description (Chisel + Verilog RTL)
├── sw/             # Firmware and software libraries
├── tests/          # Verification (cocotb, Verilator, UVM, SystemC)
├── hw_sim/         # C++ hardware simulator wrappers
├── fpga/           # FPGA integration (FuseSoC / Xilinx)
├── toolchain/      # RISC-V cross-compiler toolchain wrappers and CRT
├── coralnpu_test_utils/ # Python test utilities and hardware interfaces
├── examples/       # Minimal firmware examples
├── doc/            # Architecture and microarch documentation
├── lib/            # Shared Bazel library targets
├── third_party/    # External dependencies (vendored + patched)
├── utils/          # Build utilities, Docker image, regression scripts
├── platforms/      # Bazel platform definitions
└── rules/          # Custom Bazel rules
```

---

## Hardware Description (`hdl/`)

All RTL is written in **Chisel** (Scala DSL) under `hdl/chisel/src/`, generating SystemVerilog. A small set of hand-written Verilog primitives lives in `hdl/verilog/`.

### `hdl/chisel/src/coralnpu/` — Core processor

| Sub-package | Contents |
|---|---|
| *(root)* | Top-level core (`Core.scala`, `CoreAxi.scala`, `Fabric.scala`), AXI slave, L1 caches, TCM, SRAM wrappers, CSR interface |
| `scalar/` | Five-stage scalar pipeline: `Fetch`, `Decode`, `Alu`, `Bru`, `Mlu`, `Dvu`, `Lsu`, `Csr`, `Fpu`, `SCore`, register files, fault manager, debug |
| `rvv/` | RVV (vector) decode, ALU, and core (`RvvCore`, `RvvAlu`, `RvvDecode`) |
| `float/` | Floating-point core and interface |

The pipeline is an in-order three-stage design (Fetch → Decode/Dispatch → Execute/Writeback) capable of dispatching up to 4 instructions per cycle. Out-of-order retirement is supported via a retirement buffer.

### `hdl/chisel/src/bus/` — Interconnect and peripherals

AXI ↔ TileLink-UL bridges, TL-UL socket fabric (1:N, M:1), async/sync FIFOs, DMA engine, SPI master, CLINT, PLIC, GPIO, and SECDED integrity logic.

### `hdl/chisel/src/soc/` — SoC integration

Top-level SoC crossbar (`CoralNPUXbar`), Chisel subsystem configuration, SRAM-backed TL-UL nodes, and SoC config records for different memory configurations (default / highmem).

### `hdl/chisel/src/common/` — Shared RTL utilities

Arbiters, FIFOs, circular buffers, scatter-gather, instruction buffer, FP/FMA helpers, math utilities, and code-generation helpers.

### `hdl/chisel/src/peripherals/` — Peripheral interface

Generic peripheral bus interface used by SPI, GPIO, etc.

### `hdl/verilog/` — Verilog primitives

Clock gate, reset synchronizer, SRAM models (1RW and 1RWM variants), and RVV-specific Verilog under `rvv/`.

---

## Software (`sw/`)

| Path | Contents |
|---|---|
| `sw/coralnpu_sim/` | Python bindings (`pybind`) for the CoralNPU v2 simulator and test/utility helpers |
| `sw/opt/` | RVV-optimized kernel headers (`rvv_opt.h`) and LiteRT-Micro integration for on-device inference |
| `sw/utils/` | Nexus board loader utility and shared software utilities |

---

## Tests (`tests/`)

| Path | Description |
|---|---|
| `tests/cocotb/` | Python-driven RTL simulation tests (cocotb). Covers ISA compliance, RVV arithmetic/load-store/ML ops, cache, interrupts, debug, and FreeRTOS |
| `tests/verilator_sim/` | Standalone Verilator testbenches (C++/SystemC): cache, semihosting, HTIF |
| `tests/npusim_examples/` | End-to-end examples running MobileNet V1 through the NPU simulator |
| `tests/systemc/` | SystemC-based integration tests |
| `tests/uvm/` | UVM verification environment |
| `tests/vcs_sim/` | VCS simulation targets |

---

## Hardware Simulator (`hw_sim/`)

C++ wrappers around the Verilated `core_mini_axi` model, exposing a `CoralnpuSimulator` API. Includes a mailbox primitive for host↔NPU communication and example wrapper code. Used by Python bindings and end-to-end tests.

---

## FPGA (`fpga/`)

FuseSoC `.core` files for targeting Xilinx FPGAs (Nexus board). Includes:
- `coralnpu_soc.core` — top-level SoC core descriptor
- IP templates for two subsystem configurations (`default` / `highmem`)
- TL-UL width-bridging package wrappers
- DDR4 stub, display DPI model, GPIO DPI model
- TCL scripts for bitstream generation and BRAM initialization

---

## Toolchain (`toolchain/`)

Bazel-hermetic RISC-V cross-compilation toolchain:
- `cc_toolchain_config.bzl` — Bazel toolchain configuration
- `crt/` — C runtime startup code (`coralnpu_start.S`, `crt.S`), gloss (syscall shims), HTIF gloss, exception handler, C++ guards
- `coralnpu_tcm.ld.tpl` — linker script template for TCM-based firmware
- `wrappers/` — compiler driver and GDB wrappers
- `build_scripts/` — toolchain build script and Rocky Linux Dockerfile

---

## Test Utilities (`coralnpu_test_utils/`)

Python utilities for driving hardware over physical and simulated interfaces:
- `axi_slave.py`, `TileLinkULInterface.py` — bus protocol models
- `core_mini_axi_interface.py` — simulation AXI interface
- `spi_master.py`, `ftdi_spi_master.py` — SPI drivers (simulated and FTDI)
- `backdoor.py` — memory backdoor for simulation
- `sim_test_fixture.py` — cocotb test fixture base
- `run_matmul_test.py`, `run_sram_test.py` — hardware-level regression runners
- `rvv_cpp_util_header_generator.py` — generates RVV C++ intrinsic utility headers
- `secded_golden.py` — reference SECDED encoder/decoder

---

## Examples (`examples/`)

Two minimal firmware programs demonstrating the toolchain and runtime:
- `hello_world_add_floats.cc` — scalar float addition
- `rvv_add_intrinsic.cc` — RVV vector addition using intrinsics

---

## Documentation (`doc/`)

| Path | Contents |
|---|---|
| `doc/overview.md` | Block diagram and architecture narrative |
| `doc/microarch/` | Pipeline, dispatch, LSU, MLU, and debug microarchitecture |
| `doc/integration_guide.md` | SoC integration guide |
| `doc/simulation.md` | Simulation setup and flow |
| `doc/sw/dma.md` | DMA software interface |
| `doc/peripherals/dma.md` | DMA hardware peripheral spec |
| `doc/tutorials/` | Writing CoralNPU programs; MobileNet on npusim walkthrough |

---

## Third-Party Dependencies (`third_party/`)

All vendored and patched external libraries consumed via Bazel:

| Dependency | Purpose |
|---|---|
| `cvfpu` | ETH Zürich floating-point unit |
| `fpu_div_sqrt_mvp` | FP divide/sqrt |
| `rocket_chip` | Rocket Chip Scala utilities (diplomacy, etc.) |
| `RVVI` | RISC-V Verification Interface |
| `spike` | RISC-V ISA simulator (patched for CoralNPU CSRs) |
| `riscv-tests` | RISC-V ISA test suite |
| `freertos` | FreeRTOS kernel (RISC-V port) |
| `tflite-micro` | TensorFlow Lite for Microcontrollers |
| `libsystemctlm-soc` | SystemC TLM SoC library |
| `llvm-firtool` | FIRRTL compiler (Chisel → SV) |
| `rules_hdl` | Bazel HDL rules (Verilator, cocotb) |
| `common_cells` | ETH Zürich common RTL cells |
| `srecord` | S-record binary utilities |
| `systemc` | SystemC simulation library |
| `waveshare_display` | LCD driver for Nexus demo board |

---

## Build System

The project uses **Bazel** (version pinned in `.bazelversion`). The `WORKSPACE` file pulls in all external dependencies. Key build targets:

```bash
# Run cocotb RTL simulation tests
bazel run //tests/cocotb:core_mini_axi_sim_cocotb

# Build a firmware binary
bazel build //examples:coralnpu_v2_hello_world_add_floats

# Build the Verilator simulator
bazel build //tests/verilator_sim:core_mini_axi_sim

# Run a binary on the simulator
bazel-bin/tests/verilator_sim/core_mini_axi_sim \
  --binary bazel-out/.../examples/coralnpu_v2_hello_world_add_floats.elf
```

**System requirements:** Bazel 7.4.1, Python 3.9–3.12, SRecord.
