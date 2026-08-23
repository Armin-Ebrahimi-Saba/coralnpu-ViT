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
// The VCO runs at 900 MHz (100 MHz * 9), not the 1200 MHz the RVLab reference
// design uses. That is a consequence of the main clock having to be 18 MHz:
// CLKOUT0_DIVIDE_F only takes multiples of 0.125, and clk_table reports the
// frequency to software as an integer MHz, so the main clock must be an
// integer that divides the VCO into an eighth. At a 1200 MHz VCO the integer
// frequencies below this design's ~19.7 MHz Fmax stop at 16; at 900 MHz, 18
// works exactly (900 / 18 = 50.000).
//
// SPIM moves to 90 MHz with it, and that is not cosmetic. pins_rvlab.xdc puts
// clk_main, clk_spim and clk_isp in a single asynchronous group (they all come
// off this MMCM), so crossings *between* them are analysed synchronously. At
// 20/100 MHz the ratio was exactly 5:1 and those ~460 paths closed. At 18/100
// it is 50:9, the common period stretches to 500 ns, and Vivado finds edge
// pairs about a nanosecond apart -- measured -0.893 ns WNS over 347 failing
// endpoints, plus hold violations, on a build whose clk_main was otherwise
// clean at +0.919. 90 MHz restores 5:1 and with it a slightly *larger* setup
// window than the design had before (11.111 ns rather than 10.000).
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
     output locked_o);

  // Keep every divider derived from VcoFreqMhz. The two integer ones used to
  // repeat the 1200 literal, which is exactly the kind of duplication that
  // silently mis-scales the SPIM and ISP clocks when the VCO moves.
  localparam real VcoFreqMhz = 900.0;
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
endmodule
