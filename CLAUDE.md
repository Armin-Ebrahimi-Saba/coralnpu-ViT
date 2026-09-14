# Hardware

- Our hardware is Xilinx Artix-7 XC7A200T (Digilent Nexys Video), target `//fpga_rvlab`.

# Run

Bazel needs the JDK override for `build` and `test` (not for `query`):

    BZ="bazel --java_runtime_version=remotejdk_21 --tool_java_runtime_version=remotejdk_21"

    # 1. simulation — cocotb suites (minutes)
    $BZ test //tests/cocotb:rvv_arithmetic_cocotb_test
    $BZ test //tests/cocotb:rvv_load_store_cocotb_test
    $BZ test //tests/cocotb:rvv_assembly_cocotb_test
    $BZ test //tests/cocotb:rvv_ml_ops_cocotb_test

    # 2. hardware (targets are `manual`; //... does not build them)
    $BZ build //fpga_rvlab:build_chip_rvlab_synth_only   # ~40 min
    $BZ build //fpga_rvlab:build_chip_rvlab_bitstream    # synth + P&R, ~85 min
    ./fpga_rvlab/board/load_bitstream.sh -b bazel-bin/fpga_rvlab/.../chip_rvlab.bit

`-R`-style forcing is not needed: Bazel tracks RTL inputs. One Bazel server
serialises invocations, so a build queued behind synthesis waits ~40 min.

After running bitstream, pnr and syn check the following files for warnings and fix them without changing third party libraries if possible:

- fpga_rvlab/build/rvlab_fpga_top/bitstream/rvlab_fpga_top.io_report.txt
- fpga_rvlab/build/rvlab_fpga_top/syn/rvlab_fpga_top.*.txt
- fpga_rvlab/build/rvlab_fpga_top/pnr/rvlab_fpga_top.*.txt

Re-check WHS as well as WNS after any edit: hold margin on `clk_main` is +0.008 ns.

DDR3 simulation is very slow, do not do it. It is per-microsecond slow (700 µs
of reset/CKE sequencing at a 3 ns clock), so shrinking the part does not help;
`fpga_rvlab/rtl/ddr3/ddr3_blk_model.sv` replaces the whole stack for
cache-level simulation if that is ever needed.

Changing a register in a reggen `*.hjson` shifts the offsets of every register
after it. Rebuild every consumer of the register map, not only the one edited;
software built against a stale map fails in confusing ways (a control bit
written into a read-only address, for instance).

pkill -f "[x]simk" matches the simulation kernel but not the xsim --gui parent
that owns the window. Killing -f "[x]sim" (no trailing k) gets both. Use the
`[b]racket` form so the pattern does not match its own shell.

# Debug

Read `doc/bringup/LESSONS.md` before debugging a hang; `doc/bringup/DEBUGGING.md`
has the full account of the DDR3 defects on this board and the wrong theories.

A CPU wedged on a bus request that will never be answered cannot retire the
instruction, so it cannot enter debug mode: the debugger reports "running" and
there is no PC to read. When the debugger structurally cannot answer, define a
hardware register that can. A few flops snooping the port, latching the oldest
unanswered request and readable over JTAG system-bus, found in one line what
days of software probing could not (`fpga_rvlab/rtl/ddr3/student_tl_watch.sv`).
Add counters of accepted requests and received responses early, before you need
them.

Killing the runner to attach causes a debugger start to reset the core, so
every PC reading is a freshly restarted program, not a stalled one. Know what
your attach does to the target before trusting a reading.

Use the debugger for software issues. As the program can hang, check progress
every 30–60 s. Bound every wait; on timeout print the state.

Nothing has yet run on the board — every result so far is a Vivado report or a
simulation. See `fpga_rvlab/TODO.md` item 10 for the bring-up order.
