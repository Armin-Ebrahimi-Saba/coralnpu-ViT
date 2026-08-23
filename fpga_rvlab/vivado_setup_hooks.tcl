# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

## Elevate warning for not finding file for readmemh to ERROR.
set_msg_config -id {[Synth 8-4445]} -new_severity ERROR

# -----------------------------------------------------------------------------
# Area-directed synthesis.
#
# WHY: this design is LUT-bound, not FF- or BRAM-bound. On XC7A200T the budgets
# are independent -- 134,600 LUTs vs 269,200 FFs -- and the RVV configuration
# lands at ~145% of the LUT budget while using only ~17% of the flops. Until
# 2026-08-13 no synthesis options were set at all, so every area number this
# project has quoted was measured at Vivado's *default* effort.
#
# `-directive` is mutually exclusive with the individual optimisation switches
# (-resource_sharing, -control_set_opt_threshold, -fsm_extraction, -no_lc,
# -shreg_min_size, -fanout_limit, -keep_equivalent_registers). Vivado errors out
# if both are given, so this is one or the other, never both. AreaOptimized_high
# is the strongest area directive; it costs runtime and some Fmax.
#
# Set on synth_1 rather than passed to synth_design because FuseSoC/edalize
# drives a *project*-mode flow (launch_runs synth_1), not a direct synth_design
# call. This file is sourced by the generated project .tcl before the run is
# launched, which is also why the impl_1 hook further down works.
#
# MEASURED 2026-08-13, //fpga_rvlab:build_chip_rvlab_synth_only (RVV config,
# DISPATCH2, Zve32f off, all queue depths at floor), post-opt_design:
#   default directive : 195,078 LUTs (144.93%),   4 DSPs
#   AreaOptimized_high: 165,927 LUTs (123.27%), 132 DSPs   -> -29,151 (-14.9%)
#
# Most of that came from somewhere I did not expect. AreaOptimized_high pushes
# multipliers into DSP48E1s, and rvv_backend_mul_unit.sv instantiates a 4x4x4
# generate array of 16x16 `mul8` cells -- 64 per unit, 128 with NUM_MUL=2. All
# 128 moved out of LUTs into DSPs (u_mulmac: 128 DSPs), on a device where 736 of
# 740 DSPs were sitting idle. An explicit (* use_dsp = "yes" *) on that module
# is therefore redundant; the directive already does it.
#
# Do NOT also set `opt_design -directive ExploreArea`. Measured on the same
# checkpoint it gives 168,147 LUTs -- 2,220 *worse* than plain opt_design, whose
# default LUT-combining it partly undoes. Plain opt_design is the better flow.
set_property STEPS.SYNTH_DESIGN.ARGS.DIRECTIVE AreaOptimized_high [get_runs synth_1]
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Timing-directed implementation.
#
# WHY: after pipelining minstret the design still misses 20 MHz by -2.481 ns
# WNS, and the worst path is 52.384 ns of which 39.718 ns (75.8%) is *routing*.
# Until now impl_1 ran entirely at Vivado defaults, so -- exactly as with
# synthesis before AreaOptimized_high -- none of the placer/router effort levels
# had ever been tried. At ~89% LUT occupancy the placement is congested enough
# that the default directives leave real slack on the table.
#
# Explore raises placer and router effort. The two phys_opt passes are disabled
# by default in project mode; the post-route pass is the one that can actually
# attack route delay (it re-places and re-routes critical cells after seeing
# real routing), which is the term that dominates here.
#
# These cost runtime, not area, and cannot change functional behaviour.
set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE Explore [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE Explore [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE Explore [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE \
    AggressiveExplore [get_runs impl_1]
# -----------------------------------------------------------------------------

set workroot [pwd]

# Fix up MemInitFile path if it's relative to the execroot but we are in a subdirectory
# This is common in Bazel builds where FuseSoC runs in a subdirectory of the sandbox.
set generics [get_property generic [get_filesets sources_1]]
set new_generics [list]
set changed 0
foreach g $generics {
    if {[regexp {MemInitFile=\"?([^\"]*)\"?} $g match val]} {
        if {$val != "" && ![file exists $val]} {
            # Search for the file in parent directories (up to 10 levels)
            set search_root $workroot
            set found 0
            for {set i 0} {$i < 10} {incr i} {
                set search_root [file dirname $search_root]
                if {[file exists [file join $search_root $val]]} {
                    set val [file normalize [file join $search_root $val]]
                    set found 1
                    break
                }
            }
            if {$found} {
                set changed 1
            }
        }
        # Re-quote the value for the generic property
        lappend new_generics "MemInitFile=\"$val\""
    } else {
        lappend new_generics $g
    }
}
if {$changed} {
    set_property generic $new_generics [get_filesets sources_1]
}

# Register the pre-optimization hooks (pin check).
set_property STEPS.OPT_DESIGN.TCL.PRE "${workroot}/vivado_pre_opt_hooks.tcl" [get_runs impl_1]
