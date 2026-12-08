// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Clock generation for the RVLab board (Artix-7 / 7-series MMCM).
//
// The board provides a single-ended 100 MHz oscillator, so unlike the Nexus
// clkgen there is no IBUFDS here.
//
// The VCO runs at 875 MHz (100 MHz * 8.75), not the 1200 MHz the RVLab
// reference design uses. clk_table reports the main clock to software as an
// integer MHz, and both CLKFBOUT_MULT_F and CLKOUT0_DIVIDE_F take multiples
// of 0.125, so VCO = 25 * f with a divide of 25 reaches any integer f from
// 24 to 48 MHz inside the -1 part's 600..1200 MHz VCO range. 875 gives the
// 35 MHz this design closes at (900 MHz, used for 18 MHz and then 36, cannot
// make 35: 900 / 35 = 25.714).
//
// Moving the VCO means moving SPIM and ISP too: their dividers are integers
// (int'(VcoFreqMhz) / f, truncating), so f must divide the VCO exactly or
// the clock silently comes out at another frequency. 875 / 7 = 125 MHz and
// 875 / 35 = 25 MHz. Neither clock has a consumer in this SoC (no SPI
// masters, no ISP), so their ratio to clk_main creates no timed crossings.
module clkgen_rvlab
    #(parameter int ClockFrequencyMhz = 50,
      parameter int IspClockFrequencyMhz = 10,
      parameter int SpimClockFrequencyMhz = 100,
      // Add BUFG if not done by downstream logic
      parameter bit AddClkBuf = 1)
    (input clk_i,
     input rst_ni,
     input srst_ni,
     output clk_main_o,
     output clk_isp_o,
     output clk_spim_o,
     output rst_no,
     output locked_o,
     output clk_100_o);  // the BUFG'd input clock, for other MMCMs (DDR3)

  // Keep every divider derived from VcoFreqMhz. The two integer ones used to
  // repeat the 1200 literal, which is exactly the kind of duplication that
  // silently mis-scales the SPIM and ISP clocks when the VCO moves.
  localparam real VcoFreqMhz = 875.0;
  localparam real VcoMultF = VcoFreqMhz / 100.0;  // 100 MHz board oscillator.
  localparam real Clkout0DivideF = VcoFreqMhz / ClockFrequencyMhz;
  localparam int Clkout2Divide = int'(VcoFreqMhz) / SpimClockFrequencyMhz;
  localparam int Clkout4Divide = int'(VcoFreqMhz) / IspClockFrequencyMhz;

  logic locked_pll;
  logic clk_in_buf;
  logic clk_fb_buf;
  logic clk_fb_unbuf;
  logic clk_main_buf;
  logic clk_main_unbuf;
  logic clk_isp_buf;
  logic clk_isp_unbuf;
  logic clk_spim_buf;
  logic clk_spim_unbuf;

  BUFG clk_in_bufg(.I(clk_i),
                   .O(clk_in_buf));

  MMCME2_BASE #(
          .BANDWIDTH("OPTIMIZED"),
          .STARTUP_WAIT("FALSE"),
          .DIVCLK_DIVIDE(1),
          .CLKFBOUT_MULT_F(VcoMultF),
          .CLKFBOUT_PHASE(0.000),
          .CLKIN1_PERIOD(10.000),
          .CLKOUT0_DIVIDE_F(Clkout0DivideF),
          .CLKOUT0_PHASE(0.000),
          .CLKOUT0_DUTY_CYCLE(0.500),
          .CLKOUT1_DIVIDE(Clkout2Divide),
          .CLKOUT1_PHASE(0.000),
          .CLKOUT1_DUTY_CYCLE(0.500),
          .CLKOUT2_DIVIDE(Clkout2Divide),
          .CLKOUT2_PHASE(0.000),
          .CLKOUT2_DUTY_CYCLE(0.500),
          .CLKOUT3_DIVIDE(Clkout4Divide),
          .CLKOUT3_PHASE(0.000),
          .CLKOUT3_DUTY_CYCLE(0.500),
          .CLKOUT4_DIVIDE(Clkout4Divide),
          .CLKOUT4_PHASE(0.000),
          .CLKOUT4_DUTY_CYCLE(0.500),
          .CLKOUT4_CASCADE("FALSE"),
          .CLKOUT5_DIVIDE(Clkout4Divide),
          .CLKOUT6_DIVIDE(Clkout4Divide),
          .REF_JITTER1(0.000))
      pll(.CLKOUT0(clk_main_unbuf),
          .CLKOUT0B(),
          .CLKOUT1(),
          .CLKOUT1B(),
          .CLKOUT2(clk_spim_unbuf),
          .CLKOUT2B(),
          .CLKOUT3(),
          .CLKOUT3B(),
          .CLKOUT4(clk_isp_unbuf),
          .CLKOUT5(),
          .CLKOUT6(),
          .CLKFBOUT(clk_fb_unbuf),
          .CLKFBOUTB(),
          .LOCKED(locked_pll),
          .CLKIN1(clk_in_buf),
          .PWRDWN(1'b0),
          // Do not reset the MMCM on external reset, otherwise the ILA
          // disconnects at a reset.
          .RST(1'b0),
          .CLKFBIN(clk_fb_buf));

  // output buffering
  BUFG clk_fb_bufg(.I(clk_fb_unbuf),
                   .O(clk_fb_buf));

  BUFG clk_spim_bufg(.I(clk_spim_unbuf),
                     .O(clk_spim_buf));

  BUFG clk_isp_bufg(.I(clk_isp_unbuf),
                    .O(clk_isp_buf));

  if (AddClkBuf == 1) begin : gen_clk_bufs
    BUFG clk_main_bufg(.I(clk_main_unbuf),
                       .O(clk_main_buf));

  end else begin : gen_no_clk_bufs
    // BUFGs added by downstream modules, no need to add here
    assign clk_main_buf = clk_main_unbuf;
  end

  // outputs
  // clock
  assign clk_main_o = clk_main_buf;
  assign clk_isp_o = clk_isp_buf;
  assign clk_spim_o = clk_spim_buf;

  // reset
  assign rst_no = locked_pll & rst_ni & srst_ni;
  assign locked_o = locked_pll;
  assign clk_100_o = clk_in_buf;
endmodule
