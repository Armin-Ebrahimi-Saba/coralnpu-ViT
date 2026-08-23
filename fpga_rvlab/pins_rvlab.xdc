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

# =============================================================================
# pins_rvlab.xdc - physical and timing constraints for the RVLab board
# =============================================================================
#
# WHAT THIS FILE IS
#   The Xilinx Design Constraints (XDC) file for the `chip_rvlab` top level
#   (rtl/chip_rvlab.sv). Vivado reads it during synthesis and implementation;
#   it is pulled in by the `files_constraints` fileset of chip_rvlab.core.
#
# WHAT IT DOES, in three jobs:
#   1. Placement: binds every top-level port to a package pin (PACKAGE_PIN)
#      and an electrical standard (IOSTANDARD). Every port must appear here -
#      check_pin_assignments.tcl aborts the build before implementation if any
#      port is left unassigned, and //fpga_rvlab:check_pins_test catches it
#      earlier still, at `bazel test` time.
#   2. Timing: declares the clocks that enter the chip from the outside world
#      (board oscillator, JTAG TCK, the host's SPI clock), names the clocks the
#      MMCM derives from them, and tells Vivado which of those clock domains are
#      mutually asynchronous.
#   3. Bitstream/bank configuration: CONFIG_VOLTAGE and CFGBVS.
#
# BOARD
#   Digilent Nexys Video, Xilinx Artix-7 XC7A200T-1SBG484 (part
#   `xc7a200tsbg484-1`). All package pins below are copied from the RVLab
#   reference constraints, rvlab/src/design/xdc/rvlab_fpga_top.xdc, which in
#   turn come from the Digilent master XDC for this board. The `Sch=` and
#   `ja[n]`/`jb_p[n]` trailing comments are the board schematic net names, kept
#   so a pin can be traced back to the reference file.
#
# CONVENTIONS
#   * `set_property -dict {...} [get_ports {x}]` sets several properties on one
#     port in a single command - here always PACKAGE_PIN plus IOSTANDARD.
#   * The IOSTANDARD must match the Vcco of the bank the pin lives in, which is
#     why the LEDs are LVCMOS25 and the reset button LVCMOS15 while everything
#     else on this board is LVCMOS33. These are board facts, not choices.
#   * Signal directions are named from the FPGA's point of view (`_i` input,
#     `_o` output), so an FPGA output can land on a board net whose schematic
#     name says "rx" - see the UART0 section for the one case where that reads
#     confusingly.
#
# =============================================================================

# -----------------------------------------------------------------------------
# Design options
# -----------------------------------------------------------------------------
# Voltage of the FPGA configuration bank (bank 14 on this board), in volts.
# Vivado uses it to pick the right I/O drive for configuration pins and to check
# the DRC rules for the bank.
set_property CONFIG_VOLTAGE 3.3 [current_design]
# CFGBVS = Configuration Bank Voltage Select. VCCO means the configuration bank
# is powered from its own Vcco rail (correct for a 3.3 V bank); the alternative,
# GND, is for banks running at 1.8 V or below. Getting this wrong produces a DRC
# error at bitstream generation.
set_property CFGBVS VCCO [current_design]

# -----------------------------------------------------------------------------
# Clock Signal
# -----------------------------------------------------------------------------
# The board's single-ended 100 MHz oscillator, the only free-running clock in
# the design. 10.00 ns period = 100 MHz; the waveform {0 5} declares a 50% duty
# cycle (rising edge at 0 ns, falling at 5 ns). The clock object is named
# `sys_clk_pin` and is referenced again in the clock-groups section at the
# bottom of this file.
create_clock -period 10.00 -name sys_clk_pin -waveform {0 5} [get_ports clk_100mhz_i]
# Pin R4, 3.3 V CMOS. This pin is on a clock-capable (MRCC) input, so it can
# drive the MMCM directly without a CLOCK_DEDICATED_ROUTE override.
set_property -dict { PACKAGE_PIN R4  IOSTANDARD LVCMOS33 } [get_ports { clk_100mhz_i }]; # Sch=sysclk

# -----------------------------------------------------------------------------
# Generated Clocks
# -----------------------------------------------------------------------------
# The three MMCM outputs inside clkgen_rvlab (instance `i_clkgen`, MMCME2_BASE
# instance `pll`). Vivado can usually infer generated clocks from an MMCM on its
# own, but naming them explicitly gives stable, readable names in timing reports
# and in the -include_generated_clocks group at the bottom of this file.
# CLKOUT0 -> main SoC clock, 900 MHz VCO / 50 = 18 MHz by default. The divider
# follows the ClockFrequencyMhz parameter, so no ratio is hard-coded here.
create_generated_clock -name clk_main [get_pin i_clkgen/pll/CLKOUT0]
# CLKOUT2 -> SPI master bit clock source, 900 / 10 = 90 MHz by default. The
# 5:1 ratio against clk_main is load-bearing -- see the async group at the
# bottom of this file, which covers all three MMCM outputs as one group and so
# leaves clk_main <-> clk_spim analysed synchronously.
create_generated_clock -name clk_spim [get_pin i_clkgen/pll/CLKOUT2]
# CLKOUT4 -> ISP clock, 900 / 90 = 10 MHz by default. The ISP has no camera
# wired up on this board, but the SoC still expects the clock to be running.
create_generated_clock -name clk_isp [get_pin i_clkgen/pll/CLKOUT4]

# -----------------------------------------------------------------------------
# Reset (CPU reset push button)
# -----------------------------------------------------------------------------
# `cpu_resetn`, the red push button. Active low, and on this board it sits in a
# 1.5 V bank, hence LVCMOS15 rather than the LVCMOS33 used almost everywhere
# else here.
set_property -dict { PACKAGE_PIN G4  IOSTANDARD LVCMOS15 } [get_ports { rst_ni }]; # Sch=cpu_resetn
# A human pressing a button is asynchronous to every clock in the design, and
# the reset is synchronised inside clkgen_rvlab before use. Timing the pad-to-
# first-flop path would only produce a meaningless violation, so cut it.
set_false_path -from [get_ports rst_ni]

# -----------------------------------------------------------------------------
# JTAG via FT2232H
# -----------------------------------------------------------------------------
# RISC-V debug JTAG, driven by channel A of the on-board FT2232H (the same chip
# that programs the FPGA). These are *not* the FPGA's own configuration JTAG
# pins; they are ordinary I/O routed to the debug tap inside the SoC.
#
# 500 kHz clock constraint: 2000 ns period, 50% duty cycle. This is a ceiling
# for timing analysis rather than a promise about what OpenOCD will use - a
# slower real TCK is always safe, a faster one is not.
create_clock -period 2000.00 -name jtag_tck_i -waveform {0 1000} [get_ports { tck_i }]
# TCK, the JTAG test clock driven by the host adapter.
set_property -dict { PACKAGE_PIN U20 IOSTANDARD LVCMOS33 } [get_ports { tck_i }];   # Sch=prog_d0/sck
# TDI, test data in (host -> FPGA).
set_property -dict { PACKAGE_PIN P14 IOSTANDARD LVCMOS33 } [get_ports { td_i }];    # Sch=prog_d1/mosi
# TDO, test data out (FPGA -> host). The only output in this group.
set_property -dict { PACKAGE_PIN P15 IOSTANDARD LVCMOS33 } [get_ports { td_o }];    # Sch=prog_d2/miso
# TMS, test mode select; drives the JTAG state machine.
set_property -dict { PACKAGE_PIN U17 IOSTANDARD LVCMOS33 } [get_ports { tms_i }];   # Sch=prog_d3/ss
# TRST_N, asynchronous active-low tap reset.
set_property -dict { PACKAGE_PIN R17 IOSTANDARD LVCMOS33 } [get_ports { trst_ni }]; # Sch=prog_d[4]
# TRST_N is asynchronous by definition and is synchronised inside the debug tap,
# so exclude it from timing analysis the same way as the reset button above.
set_false_path -from [get_ports trst_ni]

# -----------------------------------------------------------------------------
# SPI slave: host ELF loader (Pmod JA)
# -----------------------------------------------------------------------------
# The SoC's SPI *slave* port, used by the host to push an ELF into ITCM/DTCM
# (see //utils/coralnpu_soc_loader). The host supplies the clock, so this is a
# second clock entering the chip.
#
# 83.333 ns period = 12 MHz, the FTDI MPSSE rate the loader drives; waveform
# {0 41.667} is the matching 50% duty cycle.
create_clock -period 83.333 -name spi_clk_i -waveform {0 41.667} [get_ports { spi_clk_i }]
# SCK, the host-supplied SPI clock.
set_property -dict { PACKAGE_PIN AB22 IOSTANDARD LVCMOS33 } [get_ports { spi_clk_i }];  # ja[1]
#
# AB22 (IO_L10N_T1_D15_14) is NOT a clock-capable pin, so the IBUF driving this
# clock cannot reach its BUFG over the dedicated clock route. Without the
# override below, place_design aborts with:
#   ERROR: [Place 30-574] Poor placement for routing between an IO pin and BUFG
#   ERROR: [Place 30-99]  Placer failed with error: 'IO Clock Placer failed'
#
# Relocating is not an option: no pin on Pmod JA, JB or JC is MRCC/SRCC, and
# every clock-capable pin in bank 14 is committed to a board function (U20/V20
# and V18/V19 to the prog header, UART and SD card; W19/W20 and Y18/Y19 to the
# SD card). Moving SCK to one of those would mean the host could no longer
# reach it from the Pmod connector it plugs into.
#
# Accepting a non-dedicated route is sound here: SCK is a 12 MHz externally
# supplied slave clock, and everything it clocks is resynchronised into the
# main domain before use, so the extra clock insertion delay has no path it
# can hurt. The set_clock_groups -asynchronous below already tells timing not
# to relate the two domains. Revisit this if SCK is ever pushed much faster.
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets spi_clk_i_IBUF]
# CS_B, active-low chip select.
set_property -dict { PACKAGE_PIN AB21 IOSTANDARD LVCMOS33 } [get_ports { spi_csb_i }];  # ja[2]
# MOSI, host -> FPGA data.
set_property -dict { PACKAGE_PIN AB20 IOSTANDARD LVCMOS33 } [get_ports { spi_mosi_i }]; # ja[3]
# MISO, FPGA -> host data.
set_property -dict { PACKAGE_PIN AB18 IOSTANDARD LVCMOS33 } [get_ports { spi_miso_o }]; # ja[4]

# -----------------------------------------------------------------------------
# SPI master (Pmod JB, lower row)
# -----------------------------------------------------------------------------
# The SoC's general-purpose SPI *master*, clocked internally from clk_spim, so
# there is no create_clock here - the clock leaves the chip rather than entering
# it.
# SCLK, driven out by the SoC.
set_property -dict { PACKAGE_PIN V9  IOSTANDARD LVCMOS33 } [get_ports { spim_sclk_o }]; # jb_p[1]
# CS_B, active-low chip select to the peripheral.
set_property -dict { PACKAGE_PIN V8  IOSTANDARD LVCMOS33 } [get_ports { spim_csb_o }];  # jb_n[1]
# MOSI, FPGA -> peripheral data.
set_property -dict { PACKAGE_PIN V7  IOSTANDARD LVCMOS33 } [get_ports { spim_mosi_o }]; # jb_p[2]
# MISO, peripheral -> FPGA data.
set_property -dict { PACKAGE_PIN W7  IOSTANDARD LVCMOS33 } [get_ports { spim_miso_i }]; # jb_n[2]

# -----------------------------------------------------------------------------
# SPI master: boot flash (Pmod JB, upper row + JC)
# -----------------------------------------------------------------------------
# A second, dedicated SPI master for the boot flash that the ROM boot path reads
# from (the `_rom` build variants). On this board the flash is expected on a
# Pmod, not on the FPGA's own configuration flash.
# SCLK to the flash.
set_property -dict { PACKAGE_PIN W9  IOSTANDARD LVCMOS33 } [get_ports { spim_flash_sclk_o }]; # jb_p[3]
# CS_B, active-low chip select to the flash.
set_property -dict { PACKAGE_PIN Y9  IOSTANDARD LVCMOS33 } [get_ports { spim_flash_csb_o }];  # jb_n[3]
# MOSI, FPGA -> flash (command and address bytes).
set_property -dict { PACKAGE_PIN Y8  IOSTANDARD LVCMOS33 } [get_ports { spim_flash_mosi_o }]; # jb_p[4]
# MISO, flash -> FPGA (read data).
set_property -dict { PACKAGE_PIN Y7  IOSTANDARD LVCMOS33 } [get_ports { spim_flash_miso_i }]; # jb_n[4]
# Active-low flash reset. Driven from gpio_o[4] inside coralnpu_soc, so it lands
# on a Pmod JC pin rather than next to the rest of the flash signals on JB.
set_property -dict { PACKAGE_PIN AB6 IOSTANDARD LVCMOS33 } [get_ports { spim_flash_rst_no }]; # jc_n[4]

# -----------------------------------------------------------------------------
# GPIO (Pmod JC, lower row)
# -----------------------------------------------------------------------------
# Four bidirectional GPIOs. Each goes through an IOBUF in chip_rvlab.sv, so the
# port is an `inout wire` and the direction is chosen at run time by the SoC's
# gpio_en_o. The SoC has eight GPIOs; only the low four are brought out here,
# the upper four are tied off in RTL.
set_property -dict { PACKAGE_PIN Y6  IOSTANDARD LVCMOS33 } [get_ports { gpio[0] }]; # jc_p[1]
set_property -dict { PACKAGE_PIN AA6 IOSTANDARD LVCMOS33 } [get_ports { gpio[1] }]; # jc_n[1]
set_property -dict { PACKAGE_PIN AA8 IOSTANDARD LVCMOS33 } [get_ports { gpio[2] }]; # jc_p[2]
set_property -dict { PACKAGE_PIN AB8 IOSTANDARD LVCMOS33 } [get_ports { gpio[3] }]; # jc_n[2]

# -----------------------------------------------------------------------------
# UART0: USB-UART bridge (FT2232H channel B)
# -----------------------------------------------------------------------------
# The console UART, appearing on the host as /dev/ttyUSBn once the board is
# plugged in. Note the direction flip in the schematic names: the board net
# called `uart_rx_out` is what the FPGA *transmits* (it is the receiver's input
# as seen from the FT2232H), and `uart_tx_in` is what the FPGA receives. The
# port names here are from the FPGA's point of view.
# FPGA TX -> host RX.
set_property -dict { PACKAGE_PIN AA19 IOSTANDARD LVCMOS33 } [get_ports { uart_tx_o[0] }]; # Sch=uart_rx_out
# Host TX -> FPGA RX.
set_property -dict { PACKAGE_PIN V18  IOSTANDARD LVCMOS33 } [get_ports { uart_rx_i[0] }]; # Sch=uart_tx_in

# -----------------------------------------------------------------------------
# UART1: Pmod JC, upper row
# -----------------------------------------------------------------------------
# The SoC's second UART. There is only one USB-UART bridge on the board, so this
# one is brought out to a Pmod for an external adapter.
# FPGA TX -> external adapter RX.
set_property -dict { PACKAGE_PIN R6  IOSTANDARD LVCMOS33 } [get_ports { uart_tx_o[1] }]; # jc_p[3]
# External adapter TX -> FPGA RX.
set_property -dict { PACKAGE_PIN T6  IOSTANDARD LVCMOS33 } [get_ports { uart_rx_i[1] }]; # jc_n[3]

# -----------------------------------------------------------------------------
# I2C (audio codec / Ethernet EEPROM bus)
# -----------------------------------------------------------------------------
# The board's shared I2C bus, which already has pull-ups and hangs off the audio
# codec and the Ethernet EEPROM. Both signals are open-drain: chip_rvlab.sv puts
# an IOBUF on each and only ever drives a low, so the ports are `inout wire`.
# SCL, the I2C clock. Driven by the SoC's I2C master, hence no create_clock: it
# is a slow bit-banged-rate signal, not a timing-analysed clock.
set_property -dict { PACKAGE_PIN W5 IOSTANDARD LVCMOS33 } [get_ports { i2c_scl }]; # Sch=scl
# SDA, the bidirectional I2C data line.
set_property -dict { PACKAGE_PIN V5 IOSTANDARD LVCMOS33 } [get_ports { i2c_sda }]; # Sch=sda

# -----------------------------------------------------------------------------
# Status LEDs
# -----------------------------------------------------------------------------
# The eight user LEDs. chip_rvlab.sv drives them as
# {gpio_out[3:0], rst_n, locked, io_fault, io_halted}, so the low nibble is
# SoC/clocking state and the high nibble mirrors the GPIO outputs - handy when
# nothing is plugged into the Pmods. These pins sit in a 2.5 V bank, hence
# LVCMOS25 rather than the LVCMOS33 used for most of this design.
# Core halted (the SoC is in debug halt or has not been released from reset).
set_property -dict { PACKAGE_PIN T14 IOSTANDARD LVCMOS25 } [get_ports { led_o[0] }]; # io_halted
# Core faulted.
set_property -dict { PACKAGE_PIN T15 IOSTANDARD LVCMOS25 } [get_ports { led_o[1] }]; # io_fault
# MMCM locked; if this is dark, the clocking never came up and nothing else on
# the board will work.
set_property -dict { PACKAGE_PIN T16 IOSTANDARD LVCMOS25 } [get_ports { led_o[2] }]; # mmcm locked
# Synchronised reset released (rst_n high = design is out of reset).
set_property -dict { PACKAGE_PIN U16 IOSTANDARD LVCMOS25 } [get_ports { led_o[3] }]; # rst_n
# Mirror of GPIO output 0.
set_property -dict { PACKAGE_PIN V15 IOSTANDARD LVCMOS25 } [get_ports { led_o[4] }]; # gpio[0]
# Mirror of GPIO output 1.
set_property -dict { PACKAGE_PIN W16 IOSTANDARD LVCMOS25 } [get_ports { led_o[5] }]; # gpio[1]
# Mirror of GPIO output 2.
set_property -dict { PACKAGE_PIN W15 IOSTANDARD LVCMOS25 } [get_ports { led_o[6] }]; # gpio[2]
# Mirror of GPIO output 3.
set_property -dict { PACKAGE_PIN Y13 IOSTANDARD LVCMOS25 } [get_ports { led_o[7] }]; # gpio[3]

# -----------------------------------------------------------------------------
# Asynchronous Clock Groups
# -----------------------------------------------------------------------------
# The three clock domains in this design have no fixed phase relationship: the
# board oscillator free-runs, TCK comes from the debug adapter, and the SPI clock
# comes from the loader host. Crossings between them are handled by explicit
# synchronisers in the RTL, so tell Vivado not to attempt setup/hold analysis
# across the groups - otherwise it reports large, meaningless violations and can
# waste implementation effort trying to close them.
#
# -include_generated_clocks on the oscillator group pulls in clk_main, clk_spim
# and clk_isp (declared above), so the whole MMCM fan-out is covered by one line.
set_clock_groups -asynchronous \
  -group [get_clocks -include_generated_clocks sys_clk_pin] \
  -group [get_clocks spi_clk_i] \
  -group [get_clocks jtag_tck_i]
