# Load and start the DAv2 engine on CoralNPU over JTAG.
#   openocd -f coralnpu_ocd.cfg -f dmi_lib.tcl \
#     -c "set BLOB <weights.bin>; set IMG <image.dav2img>; set ELF <dav2.elf>" \
#     -f run_dav2.tcl
# Leaves the core running; poll with poll_dav2.tcl.
proc sbclr {} { dw 0x38 [expr {(7<<12)|(1<<22)}] }
proc ms {} { return [clock milliseconds] }
dw 0x10 1
sbsetup
# DDR3: release the controller and wait for calibration.
set C 0xF0000000
if {!([sbr $C] & 2)} {
  sbw [expr {$C+0xC}] 1
  for {set i 0} {$i < 100 && !([sbr $C] & 2)} {incr i} { after 10 }
}
puts "ddr status=[sbr $C]"
# Park the core in a spin loop so OpenOCD can examine (halt) it.
sbw 0x30000 3
sbw 0x0 0x0000006f
sbw 0x30000 1
sbw 0x30000 0
cnpu.cpu arp_examine
# Halt the hart through the DM directly. While it runs, its fetches from
# ITCM starve the debug write port and a sysbus write to ITCM never
# completes; halted, the port is free. (OpenOCD's examine does not leave
# it halted on this core.)
dw 0x10 [expr {(1<<31)|1}]
for {set i 0} {$i < 100 && !([dr 0x11] & (1<<9))} {incr i} { after 1 }
dw 0x10 1
puts "halted: dmstatus=[dr 0x11]"
sbclr
set t0 [ms]
if {![info exists SKIP_BLOB]} {
  load_image $BLOB 0x80000000 bin
}
set t1 [ms]
puts "LOAD blob [file size $BLOB] bytes in [expr {$t1-$t0}] ms"
load_image $IMG 0x81E00000 bin
set t2 [ms]
puts "LOAD image [file size $IMG] bytes in [expr {$t2-$t1}] ms"
# A graph file selects the graph interpreter (MiDaS, YuNet); a zero word
# at GRAPH_ADDR selects the fixed DAv2 engine.
if {[info exists GRAPH]} {
  load_image $GRAPH 0x81D00000 bin
  puts "LOAD graph [file size $GRAPH] bytes"
} else {
  sbsetup
  sbw 0x81D00000 0
}
load_image $ELF
puts "LOAD elf in [expr {[ms]-$t2}] ms"
# Spot-check the blob: dump three 64 KB windows for the caller to compare.
foreach off [list 0 0xC00000 [expr {([file size $BLOB] - 65536) & ~3}]] {
  set off [expr {$off}]
  dump_image /tmp/claude-1000/s/998850724448/scratchpad/chk_$off.bin [expr {0x80000000 + $off}] 65536
}
sbsetup
# Clear the status block, then restart the core from 0 (_start).
for {set i 0} {$i < 16} {incr i} { sbw [expr {0x2003F7C0 + 4*$i}] 0 }
sbw 0x30000 3
sbw 0x30000 1
sbw 0x30000 0
after 500
puts "STARTED state=[sbrd 0x2003F7C0] logpos=[sbrd 0x2003F7DC]"
shutdown
