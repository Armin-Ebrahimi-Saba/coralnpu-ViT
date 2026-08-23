# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Bitstream builds for the RVLab board (Digilent Nexys Video, XC7A200T).
# Mirrors the Nexus (xcvu13p) targets in //fpga:BUILD; the SoC, software and
# Verilator targets are shared and live there.

load("@lowrisc_opentitan_gh//rules:fusesoc.bzl", "fusesoc_build")
load("//rules:utils.bzl", "template_rule")

package(default_visibility = ["//visibility:public"])

# Main SoC clock. 18 MHz, not the 50 MHz the Nexus target uses.
#
# The limit is no longer the minstret adder -- that is pipelined now (see
# Csr.scala). What remains is the serial vsetvl config-state chain in
# RvvFrontEnd.sv: ~80 logic levels from the frontend's inst_q, and after
# place/phys_opt/route directives it still closes only at 19.69 MHz
# (WNS -0.791 ns against a 50 ns period). Closing the rest would mean hoisting
# vlmax/vill out of that chain, which is vendor RTL and needs its own
# verification, so the clock gives way instead.
#
# 18 rather than 19: clkgen_rvlab's CLKOUT0_DIVIDE_F only takes multiples of
# 0.125 and clk_table publishes this number to software as an integer MHz, so
# the frequency has to divide the VCO into an eighth. 19 does not divide any
# legal VCO; 18 does, at a 900 MHz VCO, which is why the VCO moved with it.
_CLOCK_FREQUENCY_MHZ = "18"

_ISP_CLOCK_FREQUENCY_MHZ = "10"

# 90 MHz, not 100: clk_spim and clk_main share one asynchronous clock group in
# pins_rvlab.xdc, so paths between them are timed synchronously and the ratio
# has to stay integral. See the header comment in rtl/clkgen_rvlab.sv.
_SPIM_CLOCK_FREQUENCY_MHZ = "90"

filegroup(
    name = "rtl_files",
    srcs = glob(["*.core"]) + [
        "//fpga_rvlab/rtl:rtl_files",
    ],
)

# Kept in sync with CORALNPU_SOC_SRCS_COMMON / CORALNPU_SOC_CORES_COMMON in
# //fpga:BUILD. Starlark lists are file-scoped, so the shared SoC sources are
# referenced here through the //fpga package targets.
CORALNPU_SOC_SRCS_COMMON = [
    "//fpga:rtl_files_common",
    "//fpga:main.cc",
    "@lowrisc_opentitan_gh//hw/dv/sv:dv_macros",
    "@lowrisc_opentitan_gh//hw/dv:verilator_files",
    "@lowrisc_opentitan_gh//hw:check_tool_requirements.py",
    "@lowrisc_opentitan_gh//hw:lint/tools/verilator/common.vlt",
    "@lowrisc_opentitan_gh//hw:lint/tools/verilator/comportable.vlt",
    "@lowrisc_opentitan_gh//hw:rtl_files",
    "@lowrisc_opentitan_gh//hw:tool_requirements.py",
    "@lowrisc_opentitan_gh//hw:vendor/lint/pulp_riscv_dbg.vlt",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/debug_rom/debug_rom.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/debug_rom/debug_rom_one_scratch.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dm_csrs.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dm_mem.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dm_pkg.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dm_sba.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dm_top.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dmi_cdc.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dmi_jtag.sv",
    "@lowrisc_opentitan_gh//hw:vendor/pulp_riscv_dbg/src/dmi_jtag_tap.sv",
    "@lowrisc_opentitan_gh//hw:verilator_files",
]

CORALNPU_SOC_CORES_COMMON = [
    "//fpga:coralnpu_soc.core",
    "//fpga:coralnpu_soc_pkg.core",
    "//fpga:racl_pkg.core",
    "@lowrisc_opentitan_gh//hw:check_tool_requirements.core",
]

# Configuration for different memory variants
_MEM_CONFIGS = [
    {
        "name": "default",
        "suffix": "",
        "chisel_core": "//fpga/ip/coralnpu_chisel_subsystem_default:coralnpu_chisel_subsystem_default.core",
        "chisel_rtl": "//fpga/ip/coralnpu_chisel_subsystem_default:rtl_files",
        "itcm": "8",
        "dtcm": "32",
        "rom_vmem": "//fpga:rom_test_vmem",
        "rom_vmem_file": "$(location //fpga:rom_test_vmem)",
    },
    {
        "name": "highmem",
        "suffix": "_highmem",
        "chisel_core": "//fpga/ip/coralnpu_chisel_subsystem_highmem:coralnpu_chisel_subsystem_highmem.core",
        "chisel_rtl": "//fpga/ip/coralnpu_chisel_subsystem_highmem:rtl_files",
        "itcm": "1024",
        "dtcm": "1024",
        "rom_vmem": "//fpga:rom_test_highmem_vmem",
        "rom_vmem_file": "$(location //fpga:rom_test_highmem_vmem)",
    },
]

# Boot modes to generate for each memory variant
_BOOT_MODES = [
    {
        "name": "itcm",
        "suffix": "",
        "is_rom": False,
    },
    {
        "name": "rom",
        "suffix": "_rom",
        "is_rom": True,
    },
]

VIVADO_HOOKS = [
    "vivado_setup_hooks.tcl",
    "check_pin_assignments.tcl",
    "vivado_pre_opt_hooks.tcl",
]

RVLAB_COMMON_SRCS = CORALNPU_SOC_SRCS_COMMON + [
    ":rtl_files",
    "pins_rvlab.xdc",
] + VIVADO_HOOKS

RVLAB_COMMON_CORES = [
    ":chip_rvlab.core",
    "//fpga/ip/i2c_master:i2c_master.core",
    "//fpga/ip/ispyocto:ispyocto_core",
    "//fpga/ip/ispyocto:tlul2ahblite_files",
]

# Generate RVLab build targets (bitstream and synth_only)
_RVLAB_NAME_MAP = {
    "build_chip_rvlab_" + build_type + m["suffix"] + b["suffix"]: {
        "cores": CORALNPU_SOC_CORES_COMMON + RVLAB_COMMON_CORES + [m["chisel_core"]],
        "srcs": RVLAB_COMMON_SRCS + [m["chisel_rtl"]] + ([m["rom_vmem"]] if b["is_rom"] else []),
        "flags": [
            "--ClockFrequencyMhz=" + _CLOCK_FREQUENCY_MHZ,
            "--IspClockFrequencyMhz=" + _ISP_CLOCK_FREQUENCY_MHZ,
            "--SpimClockFrequencyMhz=" + _SPIM_CLOCK_FREQUENCY_MHZ,
            "--ItcmSizeKBytes=" + m["itcm"],
            "--DtcmSizeKBytes=" + m["dtcm"],
        ] + ([
            "--EnableAutoboot=1",
            "--MemInitFile=" + m["rom_vmem_file"],
            "--BootAddr=268435456",
        ] if b["is_rom"] else []) + (["--pnr=none"] if build_type == "synth_only" else []),
    }
    for m in _MEM_CONFIGS
    for b in _BOOT_MODES
    for build_type in ["bitstream", "synth_only"]
}

template_rule(
    fusesoc_build,
    _RVLAB_NAME_MAP,
    output_groups = {
        "all": ["com.google.coralnpu_fpga_rvlab_chip_rvlab_0.1/"],
    },
    systems = ["com.google.coralnpu:fpga_rvlab:chip_rvlab:0.1"],
    tags = ["manual"],
    target = "synth",
)

# Every top-level port must be constrained; this catches missing pins before a
# multi-hour Vivado run does.
py_test(
    name = "check_pins_test",
    srcs = ["//fpga:check_pins.py"],
    args = [
        "--xdc",
        "$(location pins_rvlab.xdc)",
        "--sv",
        "$(location //fpga_rvlab/rtl:chip_rvlab.sv)",
    ],
    data = [
        "pins_rvlab.xdc",
        "//fpga_rvlab/rtl:chip_rvlab.sv",
    ],
    main = "//fpga:check_pins.py",
)
