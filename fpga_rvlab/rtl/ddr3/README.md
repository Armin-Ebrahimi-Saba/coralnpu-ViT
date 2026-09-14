# DDR3 path fixes, carried over from the ViT accelerator project

Nothing in this directory is compiled today. `chip_rvlab.sv` terminates the
SoC's DDR AXI ports with `ddr_axi_tieoff` and no DDR3 controller is wired in
(see `../../README.md`, "No DDR"). These files are here so that whoever wires
one in starts from the fixed rvlab DDR3 path, not the broken one.

They come from `github.com/Armin-Ebrahimi-Saba/RISC-V-ViT-accelerator`, where
three defects in rvlab's DDR3 path — none in the accelerator — caused every
symptom seen on this exact board, and each one hid the next. The full account,
including the wrong theories, is `doc/bringup/DEBUGGING.md`; the portable rules
are `doc/bringup/LESSONS.md`.

## What is fixed

| File | Defect | Symptom without it |
|---|---|---|
| `rvlab_tlul_ddr.sv` | `a_ready` was taken from `tlul_err_resp` while the response came from the cache. Once calibration completed the bus handshaked requests away that nobody accepted. | Any master writing DDR3 wedges the CPU on a load it can never retire. The debugger reports "running" and cannot halt it. |
| `rvlab_tlul_ddr.sv` | `rvlab_ddr_prefetch` returns the alias partner's line when two regions collide in every set of the direct-mapped cache. Bypassed via `USE_PREFETCH = 0`. | Data verified byte-for-byte in DDR3 over JTAG reads back as another region's contents. |
| `rvlab_ddr_block_cache.sv` | Write-back read the data RAM at the live bus index instead of the stalled request's index, and used the un-forwarded RAM output, one cycle stale after a same-cycle write. | One word per tile silently lost on back-to-back misses to the same set; 111 of 65536 words in a random test, deterministically. |

## The watchdog

`student_tl_watch.sv` is a pure observer on a TL-UL port: it latches the
oldest unanswered request (address, source, opcode, outstanding count) and a
saturating stall counter, exposed as two `hwext` read-only registers. It drives
nothing, so it cannot disturb what it watches, and it is readable over JTAG
system-bus access, which keeps working when the CPU is wedged and cannot be
halted. It is what found the `a_ready` bug after days of software probing
could not. It is reusable as-is on any TL-UL port; the register additions are
in `ddr_ctrl.hjson` and the instantiation is at the top of `rvlab_tlul_ddr.sv`.

## Dependencies the patched `rvlab_tlul_ddr.sv` pulls in

* `student_tl_rsp_hold.sv` — a skid buffer for the cache's ignored `d_ready`.
  Instantiated inside `if (USE_RSP_HOLD)` with `USE_RSP_HOLD = 0`; kept so the
  file elaborates unchanged and the switch is available. Read the comment above
  it before turning it on: its throttle deasserts `a_ready`, which is the
  signal the mux bug mishandled.
* `ddr3_blk_model.sv` — behavioural back end under `` `ifdef RVLAB_DDR_BEHAVIOURAL ``,
  replacing controller, PHY and CDC with a block-protocol memory model. Only for
  simulation of the cache/prefetcher; the full DDR3 stack is not merely slow
  but per-microsecond slow (700 µs of reset and CKE sequencing at a 3 ns
  clock) and should not be simulated at all.

## Applying

`*.patch` are the diffs against rvlab commit `9c2e0cb` (the clone at
`../../../rvlab`, gitignored), paths relative to the rvlab root, verified with
`git apply --check`. The `.sv` and `.hjson` files are the full patched
versions of the same. After changing `ddr_ctrl.hjson`, every register after
the two new ones shifts offset: rebuild every consumer of the register map,
not just the one you edited.
