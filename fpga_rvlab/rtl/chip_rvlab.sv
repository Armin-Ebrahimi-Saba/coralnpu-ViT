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

// CoralNPU top level for the RVLab FPGA board (Digilent Nexys Video,
// Artix-7 XC7A200T-1SBG484). Board pinout mirrors rvlab/src/rtl/rvlab_fpga/
// rvlab_fpga_top.sv and rvlab/src/design/xdc/rvlab_fpga_top.xdc.
//
// Differences from the Nexus (xcvu13p) target:
//   * single-ended 100 MHz board oscillator instead of a differential clock
//   * no DDR controller: the SoC DDR AXI ports are terminated by
//     ddr_axi_tieoff (see that file for why)
//   * no ISP camera connector: the DVP inputs are tied off
module chip_rvlab
    #(parameter MemInitFile = "",
      parameter int ClockFrequencyMhz = 50,
      parameter int IspClockFrequencyMhz = 10,
      parameter int SpimClockFrequencyMhz = 100,
      parameter int BootAddr = 0,
      parameter int EnableAutoboot = 0,
      parameter int ItcmSizeKBytes = 8,
      parameter int DtcmSizeKBytes = 32
) (
     input clk_100mhz_i,
     input rst_ni,               // cpu_resetn push button, active low
     // SPI slave: host ELF loader
     input spi_clk_i,
     input spi_csb_i,
     input spi_mosi_i,
     output logic spi_miso_o,
     // SPI master
     output logic spim_sclk_o,
     output logic spim_csb_o,
     output logic spim_mosi_o,
     input spim_miso_i,
     // SPI master: boot flash
     output logic spim_flash_sclk_o,
     output logic spim_flash_csb_o,
     output logic spim_flash_mosi_o,
     input spim_flash_miso_i,
     output logic spim_flash_rst_no,
     inout wire [3:0] gpio,
     output [1 : 0] uart_tx_o,
     input [1 : 0] uart_rx_i,
     inout wire i2c_scl,
     inout wire i2c_sda,
     output logic [7:0] led_o,
     // RISC-V debug JTAG (FT2232H)
     input tck_i,
     input tms_i,
     input trst_ni,
     input td_i,
     output td_o
    );

  logic clk;
  logic rst_n;
  logic clk_isp;
  logic clk_spim;
  logic locked;
  logic io_halted;
  logic io_fault;

  clkgen_rvlab #(.ClockFrequencyMhz(ClockFrequencyMhz),
                 .IspClockFrequencyMhz(IspClockFrequencyMhz),
                 .SpimClockFrequencyMhz(SpimClockFrequencyMhz))
      i_clkgen(.clk_i(clk_100mhz_i),
               .rst_ni(rst_ni),
               .srst_ni(rst_ni),
               .clk_main_o(clk),
               .clk_isp_o(clk_isp),
               .clk_spim_o(clk_spim),
               .rst_no(rst_n),
               .locked_o(locked));

  top_pkg::uart_sideband_i_t[1 : 0] uart_sideband_i;
  top_pkg::uart_sideband_o_t[1 : 0] uart_sideband_o;

  assign uart_sideband_i[0].cio_rx = uart_rx_i[0];
  assign uart_sideband_i[1].cio_rx = uart_rx_i[1];
  assign uart_tx_o[0] = uart_sideband_o[0].cio_tx;
  assign uart_tx_o[1] = uart_sideband_o[1].cio_tx;

  wire [7:0] gpio_out;
  wire [7:0] gpio_en;
  wire [7:0] gpio_in;

  genvar i;
  generate
    for (i = 0; i < 4; i = i + 1) begin : gen_gpio_iobuf
      IOBUF i_iobuf (
        .O(gpio_in[i]),
        .IO(gpio[i]),
        .I(gpio_out[i]),
        .T(~gpio_en[i]) // T is active low enable (Tristate)
      );
    end
  endgenerate
  assign gpio_in[7:4] = 4'b0;

  logic scl_in, scl_out, scl_en;
  logic sda_in, sda_out, sda_en;

  IOBUF i_scl_iobuf (.O(scl_in), .IO(i2c_scl), .I(scl_out), .T(~scl_en));
  IOBUF i_sda_iobuf (.O(sda_in), .IO(i2c_sda), .I(sda_out), .T(~sda_en));

  // Status LEDs: low nibble is SoC/clocking state, high nibble mirrors GPIO.
  assign led_o = {gpio_out[3:0], rst_n, locked, io_fault, io_halted};

  //================================================================
  //== DDR AXI termination (no DDR controller on this board yet)
  //================================================================
  logic ddr_ctrl_aw_valid, ddr_ctrl_aw_ready;
  logic [5:0] ddr_ctrl_aw_id;
  logic ddr_ctrl_w_valid, ddr_ctrl_w_ready, ddr_ctrl_w_last;
  logic ddr_ctrl_b_valid, ddr_ctrl_b_ready;
  logic [5:0] ddr_ctrl_b_id;
  logic [1:0] ddr_ctrl_b_resp;
  logic ddr_ctrl_ar_valid, ddr_ctrl_ar_ready;
  logic [5:0] ddr_ctrl_ar_id;
  logic [7:0] ddr_ctrl_ar_len;
  logic ddr_ctrl_r_valid, ddr_ctrl_r_ready, ddr_ctrl_r_last;
  logic [31:0] ddr_ctrl_r_data;
  logic [5:0] ddr_ctrl_r_id;
  logic [1:0] ddr_ctrl_r_resp;

  logic ddr_mem_aw_valid, ddr_mem_aw_ready;
  logic [0:0] ddr_mem_aw_id;
  logic ddr_mem_w_valid, ddr_mem_w_ready, ddr_mem_w_last;
  logic ddr_mem_b_valid, ddr_mem_b_ready;
  logic [0:0] ddr_mem_b_id;
  logic [1:0] ddr_mem_b_resp;
  logic ddr_mem_ar_valid, ddr_mem_ar_ready;
  logic [0:0] ddr_mem_ar_id;
  logic [7:0] ddr_mem_ar_len;
  logic ddr_mem_r_valid, ddr_mem_r_ready, ddr_mem_r_last;
  logic [255:0] ddr_mem_r_data;
  logic [0:0] ddr_mem_r_id;
  logic [1:0] ddr_mem_r_resp;

  ddr_axi_tieoff #(.DataWidth(32), .IdWidth(6)) i_ddr_ctrl_tieoff (
    .clk_i(clk),
    .rst_ni(rst_n),
    .aw_valid(ddr_ctrl_aw_valid),
    .aw_ready(ddr_ctrl_aw_ready),
    .aw_id(ddr_ctrl_aw_id),
    .w_valid(ddr_ctrl_w_valid),
    .w_ready(ddr_ctrl_w_ready),
    .w_last(ddr_ctrl_w_last),
    .b_valid(ddr_ctrl_b_valid),
    .b_ready(ddr_ctrl_b_ready),
    .b_id(ddr_ctrl_b_id),
    .b_resp(ddr_ctrl_b_resp),
    .ar_valid(ddr_ctrl_ar_valid),
    .ar_ready(ddr_ctrl_ar_ready),
    .ar_id(ddr_ctrl_ar_id),
    .ar_len(ddr_ctrl_ar_len),
    .r_valid(ddr_ctrl_r_valid),
    .r_ready(ddr_ctrl_r_ready),
    .r_data(ddr_ctrl_r_data),
    .r_id(ddr_ctrl_r_id),
    .r_resp(ddr_ctrl_r_resp),
    .r_last(ddr_ctrl_r_last)
  );

  ddr_axi_tieoff #(.DataWidth(256), .IdWidth(1)) i_ddr_mem_tieoff (
    .clk_i(clk),
    .rst_ni(rst_n),
    .aw_valid(ddr_mem_aw_valid),
    .aw_ready(ddr_mem_aw_ready),
    .aw_id(ddr_mem_aw_id),
    .w_valid(ddr_mem_w_valid),
    .w_ready(ddr_mem_w_ready),
    .w_last(ddr_mem_w_last),
    .b_valid(ddr_mem_b_valid),
    .b_ready(ddr_mem_b_ready),
    .b_id(ddr_mem_b_id),
    .b_resp(ddr_mem_b_resp),
    .ar_valid(ddr_mem_ar_valid),
    .ar_ready(ddr_mem_ar_ready),
    .ar_id(ddr_mem_ar_id),
    .ar_len(ddr_mem_ar_len),
    .r_valid(ddr_mem_r_valid),
    .r_ready(ddr_mem_r_ready),
    .r_data(ddr_mem_r_data),
    .r_id(ddr_mem_r_id),
    .r_resp(ddr_mem_r_resp),
    .r_last(ddr_mem_r_last)
  );

  logic dm_req_valid, dm_req_ready;
  dm::dmi_req_t dm_req;
  logic dm_rsp_valid, dm_rsp_ready;
  dm::dmi_resp_t dm_rsp;
  logic dmi_rst_n;

  dmi_jtag #(.IdcodeValue(32'h04f5484d)) i_jtag (
    .clk_i(clk),
    .rst_ni(rst_n),
    .testmode_i(1'b0),
    .test_rst_ni(1'b1),
    .dmi_rst_no(dmi_rst_n),
    .dmi_req_o(dm_req),
    .dmi_req_valid_o(dm_req_valid),
    .dmi_req_ready_i(dm_req_ready),
    .dmi_resp_i(dm_rsp),
    .dmi_resp_ready_o(dm_rsp_ready),
    .dmi_resp_valid_i(dm_rsp_valid),
    .tck_i(tck_i),
    .tms_i(tms_i),
    .trst_ni(trst_ni),
    .td_i(td_i),
    .td_o(td_o),
    .tdo_oe_o(/*tdo_oe_o*/)
  );

  coralnpu_soc #(.MemInitFile(MemInitFile),
                 .ClockFrequencyMhz(ClockFrequencyMhz),
                 .IspClockFrequencyMhz(IspClockFrequencyMhz),
                 .SpimClockFrequencyMhz(SpimClockFrequencyMhz),
                 .EnableAutoboot(EnableAutoboot),
                 .ItcmSizeKBytes(ItcmSizeKBytes),
                 .DtcmSizeKBytes(DtcmSizeKBytes))
  i_coralnpu_soc(
    .clk_i(clk),
    .clk_isp_i(clk_isp),
    .rst_ni(rst_n),
    .spi_clk_i(spi_clk_i),
    .spi_csb_i(spi_csb_i),
    .spi_mosi_i(spi_mosi_i),
    .spi_miso_o(spi_miso_o),
    .spim_sclk_o(spim_sclk_o),
    .spim_csb_o(spim_csb_o),
    .spim_mosi_o(spim_mosi_o),
    .spim_miso_i(spim_miso_i),
    .spim_clk_i(clk_spim),
    .boot_addr_i(BootAddr),
    .spim_flash_sclk_o(spim_flash_sclk_o),
    .spim_flash_csb_o(spim_flash_csb_o),
    .spim_flash_mosi_o(spim_flash_mosi_o),
    .spim_flash_miso_i(spim_flash_miso_i),
    .spim_flash_clk_i(clk_spim),
    .spim_flash_rst_no(spim_flash_rst_no),
    .gpio_o(gpio_out),
    .gpio_en_o(gpio_en),
    .gpio_i(gpio_in),
    // No camera connector on this board.
    .ISP_DVP_D0(1'b0),
    .ISP_DVP_D1(1'b0),
    .ISP_DVP_D2(1'b0),
    .ISP_DVP_D3(1'b0),
    .ISP_DVP_D4(1'b0),
    .ISP_DVP_D5(1'b0),
    .ISP_DVP_D6(1'b0),
    .ISP_DVP_D7(1'b0),
    .ISP_DVP_PCLK(1'b0),
    .ISP_DVP_HSYNC(1'b0),
    .ISP_DVP_VSYNC(1'b0),
    .CAM_INT(1'b0),
    .CAM_TRIG(/* unused */),
    .scanmode_i('0),
    .uart_sideband_i(uart_sideband_i),
    .uart_sideband_o(uart_sideband_o),
    .scl_i(scl_in),
    .scl_o(scl_out),
    .scl_en_o(scl_en),
    .sda_i(sda_in),
    .sda_o(sda_out),
    .sda_en_o(sda_en),
    .io_halted(io_halted),
    .io_fault(io_fault),
    .ddr_clk_i(clk),
    .ddr_rst(~rst_n),
    .io_ddr_ctrl_axi_aw_valid(ddr_ctrl_aw_valid),
    .io_ddr_ctrl_axi_aw_ready(ddr_ctrl_aw_ready),
    .io_ddr_ctrl_axi_aw_bits_addr(),
    .io_ddr_ctrl_axi_aw_bits_id(ddr_ctrl_aw_id),
    .io_ddr_ctrl_axi_w_valid(ddr_ctrl_w_valid),
    .io_ddr_ctrl_axi_w_ready(ddr_ctrl_w_ready),
    .io_ddr_ctrl_axi_w_bits_data(),
    .io_ddr_ctrl_axi_w_bits_last(ddr_ctrl_w_last),
    .io_ddr_ctrl_axi_b_valid(ddr_ctrl_b_valid),
    .io_ddr_ctrl_axi_b_ready(ddr_ctrl_b_ready),
    .io_ddr_ctrl_axi_b_bits_id(ddr_ctrl_b_id),
    .io_ddr_ctrl_axi_b_bits_resp(ddr_ctrl_b_resp),
    .io_ddr_ctrl_axi_ar_valid(ddr_ctrl_ar_valid),
    .io_ddr_ctrl_axi_ar_ready(ddr_ctrl_ar_ready),
    .io_ddr_ctrl_axi_ar_bits_addr(),
    .io_ddr_ctrl_axi_ar_bits_id(ddr_ctrl_ar_id),
    .io_ddr_ctrl_axi_ar_bits_len(ddr_ctrl_ar_len),
    .io_ddr_ctrl_axi_r_valid(ddr_ctrl_r_valid),
    .io_ddr_ctrl_axi_r_ready(ddr_ctrl_r_ready),
    .io_ddr_ctrl_axi_r_bits_data(ddr_ctrl_r_data),
    .io_ddr_ctrl_axi_r_bits_id(ddr_ctrl_r_id),
    .io_ddr_ctrl_axi_r_bits_resp(ddr_ctrl_r_resp),
    .io_ddr_ctrl_axi_r_bits_last(ddr_ctrl_r_last),
    .io_ddr_mem_axi_aw_valid(ddr_mem_aw_valid),
    .io_ddr_mem_axi_aw_ready(ddr_mem_aw_ready),
    .io_ddr_mem_axi_aw_bits_addr(),
    .io_ddr_mem_axi_aw_bits_id(ddr_mem_aw_id),
    .io_ddr_mem_axi_w_valid(ddr_mem_w_valid),
    .io_ddr_mem_axi_w_ready(ddr_mem_w_ready),
    .io_ddr_mem_axi_w_bits_data(),
    .io_ddr_mem_axi_w_bits_last(ddr_mem_w_last),
    .io_ddr_mem_axi_w_bits_strb(),
    .io_ddr_mem_axi_b_valid(ddr_mem_b_valid),
    .io_ddr_mem_axi_b_ready(ddr_mem_b_ready),
    .io_ddr_mem_axi_b_bits_id(ddr_mem_b_id),
    .io_ddr_mem_axi_b_bits_resp(ddr_mem_b_resp),
    .io_ddr_mem_axi_ar_valid(ddr_mem_ar_valid),
    .io_ddr_mem_axi_ar_ready(ddr_mem_ar_ready),
    .io_ddr_mem_axi_ar_bits_addr(),
    .io_ddr_mem_axi_ar_bits_id(ddr_mem_ar_id),
    .io_ddr_mem_axi_ar_bits_len(ddr_mem_ar_len),
    .io_ddr_mem_axi_r_valid(ddr_mem_r_valid),
    .io_ddr_mem_axi_r_ready(ddr_mem_r_ready),
    .io_ddr_mem_axi_r_bits_data(ddr_mem_r_data),
    .io_ddr_mem_axi_r_bits_id(ddr_mem_r_id),
    .io_ddr_mem_axi_r_bits_resp(ddr_mem_r_resp),
    .io_ddr_mem_axi_r_bits_last(ddr_mem_r_last),
    .io_dm_req_valid(dm_req_valid),
    .io_dm_req_ready(dm_req_ready),
    .io_dm_req_bits_address(dm_req.addr),
    .io_dm_req_bits_data(dm_req.data),
    .io_dm_req_bits_op(dm_req.op),
    .io_dm_rsp_ready(dm_rsp_ready),
    .io_dm_rsp_valid(dm_rsp_valid),
    .io_dm_rsp_bits_data(dm_rsp.data),
    .io_dm_rsp_bits_op(dm_rsp.resp)
  );

endmodule
