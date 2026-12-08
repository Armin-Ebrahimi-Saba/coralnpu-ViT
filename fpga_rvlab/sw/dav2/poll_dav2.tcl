# Read the DAv2 status block without disturbing the core.
dw 0x10 1
sbsetup
set s {}
for {set i 0} {$i < 10} {incr i} { lappend s [sbr [expr {0x81F00000 + 4*$i}]] }
puts "STATUS $s"
shutdown
