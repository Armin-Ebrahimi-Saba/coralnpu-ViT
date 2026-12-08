init

irscan cnpu.tap 0x10
set dtmcs 0x[drscan cnpu.tap 32 0]
set ::abits [expr {($dtmcs >> 4) & 0x3f}]
irscan cnpu.tap 0x11
proc dmi {op a d} {
  set w [expr {$::abits + 34}]
  set v [format 0x%x [expr {($a << 34) | ($d << 2) | $op}]]
  for {set t 0} {$t < 50} {incr t} {
    drscan cnpu.tap $w $v
    runtest 20
    set r 0x[drscan cnpu.tap $w 0]
    runtest 20
    set st [expr {$r & 3}]
    if {$st == 0} { return [expr {($r >> 2) & 0xffffffff}] }
    irscan cnpu.tap 0x10; drscan cnpu.tap 32 0x10000; irscan cnpu.tap 0x11
  }
  return "BUSY($st)"
}
proc dr {a} { set x [dmi 1 $a 0]; if {[string is integer $x]} {return [format 0x%08x $x]}; return $x }
proc dw {a d} { dmi 2 $a $d }
proc sbsetup {} { dw 0x38 [expr {(7<<12)|(1<<22)|(2<<17)|(1<<20)}] }
proc sbr {a} { dw 0x39 $a; return [dr 0x3c] }
proc sbw {a v} { dw 0x39 $a; dw 0x3c $v }
proc sberr {} { return [expr {([dr 0x38] >> 12) & 7}] }
# Read one word, waiting for the bus: with the CPU busy on DDR3 a read can
# take longer than the next JTAG scan, and reading sbdata0 while sbbusy
# returns stale data (and sets sbbusyerror). sbsetup leaves readonaddr on.
proc sbrd {a} {
  dw 0x39 $a
  for {set i 0} {$i < 1000} {incr i} { if {!([dr 0x38] & (1<<21))} break }
  return [dr 0x3c]
}
