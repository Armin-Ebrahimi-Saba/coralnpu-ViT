open_hw_manager
connect_hw_server
open_hw_target [lindex [get_hw_targets *B] 0]
set d [lindex [get_hw_devices xc7a200t*] 0]
current_hw_device $d
set_property PROGRAM.FILE {/home/armin/Public/coralnpu/fpga_rvlab/sw/dav2/bit/chip_rvlab_35mhz.bit} $d
program_hw_devices $d
refresh_hw_device $d
puts "DONE=[get_property REGISTER.IR.BIT5_DONE $d]"
close_hw_target
