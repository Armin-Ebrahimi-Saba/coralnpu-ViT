# Statistical PC profile: halt, read dpc, resume, $NS times, $GAP ms apart.
# Halting and resuming through the DM does not reset anything.
dw 0x10 1
if {![info exists NS]} { set NS 100 }
if {![info exists GAP]} { set GAP 50 }
set pcs {}
for {set i 0} {$i < $NS} {incr i} {
  dw 0x10 [expr {(1<<31)|1}]
  for {set j 0} {$j < 50 && !([dr 0x11] & (1<<9))} {incr j} {}
  dw 0x10 1
  dw 0x16 0x700
  dw 0x17 [expr {(2<<20)|(1<<17)|0x7b1}]
  lappend pcs [dr 0x04]
  dw 0x10 [expr {(1<<30)|1}]
  for {set j 0} {$j < 50 && !([dr 0x11] & (1<<17))} {incr j} {}
  dw 0x10 1
  after $GAP
}
puts "PCS $pcs"
shutdown
