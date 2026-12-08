# Dump the result block (2 header words + int16 depth map) to $OUT as hex
# words, one per line. NWORDS defaults to the 126x126 map.
dw 0x10 1
sbsetup
if {![info exists NWORDS]} { set NWORDS [expr {2 + (15876 + 1) / 2}] }
set f [open $OUT w]
for {set i 0} {$i < $NWORDS} {incr i} { puts $f [sbrd [expr {0x81F10000 + 4*$i}]] }
close $f
sbsetup
puts "RESULT dumped $NWORDS words to $OUT"
shutdown
