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
     // DDR3 SDRAM (MT41K256M16HA-125, 512 MiB), see rtl/ddr3/
     inout  wire  [15:0] ddr3_dq,
     inout  wire  [ 1:0] ddr3_dqs_n,
     inout  wire  [ 1:0] ddr3_dqs_p,
     output wire  [14:0] ddr3_addr,
     output wire  [ 2:0] ddr3_ba,
     output wire         ddr3_ras_n,
     output wire         ddr3_cas_n,
     output wire         ddr3_we_n,
     output wire         ddr3_reset_n,
     output wire  [ 0:0] ddr3_ck_p,
     output wire  [ 0:0] ddr3_ck_n,
     output wire  [ 0:0] ddr3_cke,
     output wire  [ 1:0] ddr3_dm,
     output wire  [ 0:0] ddr3_odt,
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
  logic clk_100_buf;  // BUFG'd board oscillator, also feeds the DDR3 MMCM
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
               .locked_o(locked),
               .clk_100_o(clk_100_buf));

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
  //== DDR3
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
  logic [31:0]  ddr_ctrl_aw_addr, ddr_ctrl_ar_addr, ddr_mem_aw_addr, ddr_mem_ar_addr;
  logic [7:0]   ddr_ctrl_aw_len, ddr_mem_aw_len;
  logic [2:0]   ddr_ctrl_ar_size, ddr_mem_ar_size;
  logic [31:0]  ddr_ctrl_w_data;
  logic [3:0]   ddr_ctrl_w_strb;
  logic [255:0] ddr_mem_w_data;
  logic [31:0]  ddr_mem_w_strb;

  // DDR3: the SoC's ddr_mem AXI port (single-beat, from TLUL2Axi) become
  // 32-bit rvlab TL-UL, into the rvlab DDR3 stack (cache + UberDDR3
  // controller/PHY with its own MMCM, see rtl/ddr3/README.md). The SoC's
  // "ddr" clock domain is driven from clk_main; rvlab_tlul_ddr does the CDC.
  rvl_tlul_pkg::tl_h2d_t tl_ddr_h2d, tl_ddr_ctrl_h2d;
  rvl_tlul_pkg::tl_d2h_t tl_ddr_d2h, tl_ddr_ctrl_d2h;
  rvl_tlul_pkg::tl_h2d_t tl_mem_h2d;  // ddr_axi2tl output, before the ctrl demux
  rvl_tlul_pkg::tl_d2h_t tl_mem_d2h;

  // The SoC's ddr_ctrl AXI port stays terminated: once driven, its TL->AXI
  // ID remapper and crossbar bridge synthesise to ~29k LUTs of queues for a
  // 4 KiB register window. The DDR3 control registers are reached through the
  // ddr_mem port instead, at DdrCtrlBase (see the demux below).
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

  ddr_axi2tl #(.DataWidth(256), .IdWidth(1)) i_ddr_mem_axi2tl (
    .clk_i(clk),
    .rst_ni(rst_n),
    .aw_valid(ddr_mem_aw_valid), .aw_ready(ddr_mem_aw_ready), .aw_addr(ddr_mem_aw_addr),
    .aw_id(ddr_mem_aw_id), .aw_len(ddr_mem_aw_len),
    .w_valid(ddr_mem_w_valid), .w_ready(ddr_mem_w_ready), .w_data(ddr_mem_w_data), .w_strb(ddr_mem_w_strb),
    .b_valid(ddr_mem_b_valid), .b_ready(ddr_mem_b_ready), .b_id(ddr_mem_b_id), .b_resp(ddr_mem_b_resp),
    .ar_valid(ddr_mem_ar_valid), .ar_ready(ddr_mem_ar_ready), .ar_addr(ddr_mem_ar_addr),
    .ar_id(ddr_mem_ar_id), .ar_len(ddr_mem_ar_len), .ar_size(ddr_mem_ar_size),
    .r_valid(ddr_mem_r_valid), .r_ready(ddr_mem_r_ready), .r_data(ddr_mem_r_data),
    .r_id(ddr_mem_r_id), .r_resp(ddr_mem_r_resp), .r_last(ddr_mem_r_last),
    .tl_o(tl_mem_h2d),
    .tl_i(tl_mem_d2h)
  );

  // 0x8000_0000..0xEFFF_FFFF -> DDR3 (512 MiB, aliased), 0xF000_0000.. -> the
  // DDR3 control registers (ddr_ctrl.hjson). ddr_axi2tl has at most one
  // request outstanding, so the response side is a plain OR of the two.
  localparam logic [3:0] DdrCtrlBase = 4'hF;
  logic mem_sel_ctrl;
  assign mem_sel_ctrl = (tl_mem_h2d.a_address[31:28] == DdrCtrlBase);
  always_comb begin
    tl_ddr_h2d = tl_mem_h2d;
    tl_ddr_ctrl_h2d = tl_mem_h2d;
    tl_ddr_h2d.a_valid = tl_mem_h2d.a_valid && !mem_sel_ctrl;
    tl_ddr_ctrl_h2d.a_valid = tl_mem_h2d.a_valid && mem_sel_ctrl;
    tl_mem_d2h = tl_ddr_ctrl_d2h.d_valid ? tl_ddr_ctrl_d2h : tl_ddr_d2h;
    tl_mem_d2h.a_ready = mem_sel_ctrl ? tl_ddr_ctrl_d2h.a_ready : tl_ddr_d2h.a_ready;
  end

  // Instance name fixed: rtl/ddr3/rvlab_ddr.xdc names its MMCM by hierarchy.
  rvlab_tlul_ddr tlul_ddr_i (
    .clk_i       (clk),
    .clk_100mhz_i(clk_100_buf),
    .rst_ni      (rst_n),
    .tl_i        (tl_ddr_h2d),
    .tl_o        (tl_ddr_d2h),
    .tl_ctrl_i   (tl_ddr_ctrl_h2d),
    .tl_ctrl_o   (tl_ddr_ctrl_d2h),
    .ddr3_dq, .ddr3_dqs_n, .ddr3_dqs_p, .ddr3_addr, .ddr3_ba, .ddr3_ras_n,
    .ddr3_cas_n, .ddr3_we_n, .ddr3_reset_n, .ddr3_ck_p, .ddr3_ck_n, .ddr3_cke,
    .ddr3_dm, .ddr3_odt
  );

  logic dm_req_valid, dm_req_ready;
  dm::dmi_req_t dm_req;
  logic dm_rsp_valid, dm_rsp_ready;
  dm::dmi_resp_t dm_rsp;
  logic dmi_rst_n;

  // System bus access (sbcs/sbaddress0/sbdata0) in front of the CoralNPU debug
  // module, which has none: lets JTAG load memory and release the core while
  // the hart is in reset and cannot halt. See rtl/dbg_sysbus.sv.
  logic dtm_req_valid, dtm_req_ready;
  dm::dmi_req_t dtm_req;
  logic dtm_rsp_valid, dtm_rsp_ready;
  dm::dmi_resp_t dtm_rsp;
  coralnpu_tlul_pkg_32::tl_h2d_t sba_tl_h2d;
  coralnpu_tlul_pkg_32::tl_d2h_t sba_tl_d2h;

  dbg_sysbus i_dbg_sysbus (
    .clk_i(clk),
    .rst_ni(rst_n),
    .up_req_valid_i(dtm_req_valid),
    .up_req_ready_o(dtm_req_ready),
    .up_req_i(dtm_req),
    .up_rsp_valid_o(dtm_rsp_valid),
    .up_rsp_ready_i(dtm_rsp_ready),
    .up_rsp_o(dtm_rsp),
    .dn_req_valid_o(dm_req_valid),
    .dn_req_ready_i(dm_req_ready),
    .dn_req_o(dm_req),
    .dn_rsp_valid_i(dm_rsp_valid),
    .dn_rsp_ready_o(dm_rsp_ready),
    .dn_rsp_i(dm_rsp),
    .tl_o(sba_tl_h2d),
    .tl_i(sba_tl_d2h)
  );

  dmi_jtag #(.IdcodeValue(32'h04f5484d)) i_jtag (
    .clk_i(clk),
    .rst_ni(rst_n),
    .testmode_i(1'b0),
    .test_rst_ni(1'b1),
    .dmi_rst_no(dmi_rst_n),
    .dmi_req_o(dtm_req),
    .dmi_req_valid_o(dtm_req_valid),
    .dmi_req_ready_i(dtm_req_ready),
    .dmi_resp_i(dtm_rsp),
    .dmi_resp_ready_o(dtm_rsp_ready),
    .dmi_resp_valid_i(dtm_rsp_valid),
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
    .ext_host_tl_i(sba_tl_h2d),
    .ext_host_tl_o(sba_tl_d2h),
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
    .io_ddr_ctrl_axi_aw_bits_len(),
    .io_ddr_ctrl_axi_w_valid(ddr_ctrl_w_valid),
    .io_ddr_ctrl_axi_w_ready(ddr_ctrl_w_ready),
    .io_ddr_ctrl_axi_w_bits_data(),
    .io_ddr_ctrl_axi_w_bits_strb(),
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
    .io_ddr_ctrl_axi_ar_bits_size(),
    .io_ddr_ctrl_axi_r_valid(ddr_ctrl_r_valid),
    .io_ddr_ctrl_axi_r_ready(ddr_ctrl_r_ready),
    .io_ddr_ctrl_axi_r_bits_data(ddr_ctrl_r_data),
    .io_ddr_ctrl_axi_r_bits_id(ddr_ctrl_r_id),
    .io_ddr_ctrl_axi_r_bits_resp(ddr_ctrl_r_resp),
    .io_ddr_ctrl_axi_r_bits_last(ddr_ctrl_r_last),
    .io_ddr_mem_axi_aw_valid(ddr_mem_aw_valid),
    .io_ddr_mem_axi_aw_ready(ddr_mem_aw_ready),
    .io_ddr_mem_axi_aw_bits_addr(ddr_mem_aw_addr),
    .io_ddr_mem_axi_aw_bits_id(ddr_mem_aw_id),
    .io_ddr_mem_axi_aw_bits_len(ddr_mem_aw_len),
    .io_ddr_mem_axi_w_valid(ddr_mem_w_valid),
    .io_ddr_mem_axi_w_ready(ddr_mem_w_ready),
    .io_ddr_mem_axi_w_bits_data(ddr_mem_w_data),
    .io_ddr_mem_axi_w_bits_last(ddr_mem_w_last),
    .io_ddr_mem_axi_w_bits_strb(ddr_mem_w_strb),
    .io_ddr_mem_axi_b_valid(ddr_mem_b_valid),
    .io_ddr_mem_axi_b_ready(ddr_mem_b_ready),
    .io_ddr_mem_axi_b_bits_id(ddr_mem_b_id),
    .io_ddr_mem_axi_b_bits_resp(ddr_mem_b_resp),
    .io_ddr_mem_axi_ar_valid(ddr_mem_ar_valid),
    .io_ddr_mem_axi_ar_ready(ddr_mem_ar_ready),
    .io_ddr_mem_axi_ar_bits_addr(ddr_mem_ar_addr),
    .io_ddr_mem_axi_ar_bits_id(ddr_mem_ar_id),
    .io_ddr_mem_axi_ar_bits_len(ddr_mem_ar_len),
    .io_ddr_mem_axi_ar_bits_size(ddr_mem_ar_size),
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
