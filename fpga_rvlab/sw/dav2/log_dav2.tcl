# Print the status block and console text from the SRAM ring (0x2003F7C0),
# from byte $FROM (default: as far back as the ring holds). Safe while the
# program runs: it never touches DDR3. With DDR=1, reads the 60 KB DDR3 log
# instead (only once the program has stopped).
dw 0x10 1
sbsetup
set H 0x2003F7C0
set s {}
for {set i 0} {$i < 11} {incr i} { lappend s [sbrd [expr {$H + 4*$i}]] }
puts "STATUS $s"
set pos [sbrd [expr {$H + 0x1C}]]
if {[info exists DDR]} { set base 0x81F01000; set size 0xF000 } else { set base [expr {$H + 64}]; set size 2048 }
if {![info exists FROM]} { set FROM 0 }
set from [expr {$FROM & ~3}]
if {$pos - $from > $size} { set from [expr {($pos - $size + 3) & ~3}] }
set txt ""
for {set a $from} {$a < $pos} {incr a 4} {
  set w [sbrd [expr {$base + ($a % $size)}]]
  for {set b 0} {$b < 4} {incr b} { append txt [format %c [expr {($w >> (8*$b)) & 0xff}]] }
}
sbsetup
puts "LOGPOS $pos"
puts "LOG_BEGIN"
puts [string map {"\r" ""} [string range $txt 0 [expr {$pos - $from - 1}]]]
puts "LOG_END"
shutdown
