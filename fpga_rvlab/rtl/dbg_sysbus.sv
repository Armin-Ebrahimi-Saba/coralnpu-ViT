// Copyright 2026 Google LLC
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

// RISC-V debug system bus access (debug spec 0.13 §3.10) for the CoralNPU
// debug module, which implements none: its sbcs reads 0 (Debug.scala).
//
// Sits on the DMI between the JTAG DTM and the SoC's debug port. Requests to
// sbcs (0x38), sbaddress0 (0x39) and sbdata0 (0x3c) are answered here; every
// other DMI request passes through unchanged. Bus accesses go out on a 32-bit
// TL-UL host port, so the debugger can read and write memory, and release the
// core from reset through its CSR, while the hart is in reset or wedged and
// cannot halt - the case where progbuf/abstract memory access cannot help.
//
// Supported: 32-bit accesses only (sbaccess=2), sbreadonaddr, sbreadondata,
// sbautoincrement, sbbusyerror, sberror (3 = misaligned, 4 = size, 2 = bus
// error response). One bus access at a time.
module dbg_sysbus
  import tlul_pkg::*;
(
    input clk_i,
    input rst_ni,

    // DMI from the DTM.
    input                    up_req_valid_i,
    output logic             up_req_ready_o,
    input  dm::dmi_req_t     up_req_i,
    output logic             up_rsp_valid_o,
    input                    up_rsp_ready_i,
    output dm::dmi_resp_t    up_rsp_o,

    // DMI to the debug module.
    output logic             dn_req_valid_o,
    input                    dn_req_ready_i,
    output dm::dmi_req_t     dn_req_o,
    input                    dn_rsp_valid_i,
    output logic             dn_rsp_ready_o,
    input  dm::dmi_resp_t    dn_rsp_i,

    // System bus master.
    output coralnpu_tlul_pkg_32::tl_h2d_t tl_o,
    input  coralnpu_tlul_pkg_32::tl_d2h_t tl_i
);
  // dmi_req_t is {addr, op[1:0], data[31:0]}; the address width differs
  // between riscv-dbg versions (7 bits upstream, 32 in the vendored copy).
  localparam int unsigned AddrW = $bits(dm::dmi_req_t) - 34;
  localparam logic [AddrW-1:0] AddrSbcs = AddrW'('h38);
  localparam logic [AddrW-1:0] AddrSbaddress0 = AddrW'('h39);
  localparam logic [AddrW-1:0] AddrSbdata0 = AddrW'('h3c);

  // --- DMI demux -------------------------------------------------------------
  logic is_sb;
  assign is_sb = (up_req_i.addr == AddrSbcs) || (up_req_i.addr == AddrSbaddress0) ||
                 (up_req_i.addr == AddrSbdata0);

  logic          lrsp_valid_q;
  dm::dmi_resp_t lrsp_q;
  logic          local_fire;
  assign local_fire = up_req_valid_i && is_sb && !lrsp_valid_q;

  assign dn_req_valid_o = up_req_valid_i && !is_sb && !lrsp_valid_q;
  assign dn_req_o = up_req_i;
  assign up_req_ready_o = lrsp_valid_q ? 1'b0 : (is_sb ? 1'b1 : dn_req_ready_i);
  assign up_rsp_valid_o = lrsp_valid_q || dn_rsp_valid_i;
  assign up_rsp_o = lrsp_valid_q ? lrsp_q : dn_rsp_i;
  assign dn_rsp_ready_o = up_rsp_ready_i && !lrsp_valid_q;

  // --- SBA registers -----------------------------------------------------------
  typedef enum logic [1:0] {SbIdle, SbReq, SbRsp} sb_state_e;
  sb_state_e state_q;

  logic [31:0] addr_q, data_q;
  logic        busyerror_q, readonaddr_q, autoinc_q, readondata_q;
  logic [2:0]  access_q, error_q;
  logic        we_q;  // current bus access is a write

  logic busy;
  assign busy = (state_q != SbIdle);

  logic [31:0] sbcs_rd;
  assign sbcs_rd = {3'd1,           // sbversion: 0.13
                    6'd0,
                    busyerror_q,    // 22
                    busy,           // 21
                    readonaddr_q,   // 20
                    access_q,       // 19:17
                    autoinc_q,      // 16
                    readondata_q,   // 15
                    error_q,        // 14:12
                    7'd32,          // sbasize
                    5'b00100};      // sbaccess32 only

  wire is_read = (up_req_i.op == dm::DTM_READ);
  wire is_write = (up_req_i.op == dm::DTM_WRITE);

  // Start a bus access if the error state allows it; flag size/alignment errors.
  function automatic logic [2:0] check(input logic [2:0] acc, input logic [31:0] a);
    if (acc != 3'd2) return 3'd4;
    if (a[1:0] != 2'b00) return 3'd3;
    return 3'd0;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lrsp_valid_q <= 1'b0;
      lrsp_q       <= '0;
      state_q      <= SbIdle;
      addr_q       <= '0;
      data_q       <= '0;
      busyerror_q  <= 1'b0;
      readonaddr_q <= 1'b0;
      autoinc_q    <= 1'b0;
      readondata_q <= 1'b0;
      access_q     <= 3'd2;
      error_q      <= 3'd0;
      we_q         <= 1'b0;
    end else begin
      if (lrsp_valid_q && up_rsp_ready_i) lrsp_valid_q <= 1'b0;

      // Bus side.
      unique case (state_q)
        SbReq: if (tl_i.a_ready) state_q <= SbRsp;
        SbRsp: if (tl_i.d_valid) begin
          state_q <= SbIdle;
          if (tl_i.d_error) begin
            error_q <= 3'd2;
          end else begin
            if (!we_q) data_q <= tl_i.d_data;
            if (autoinc_q) addr_q <= addr_q + 32'd4;
          end
        end
        default: ;
      endcase

      // DMI side.
      if (local_fire) begin
        lrsp_valid_q <= 1'b1;
        lrsp_q.resp  <= 2'h0;
        lrsp_q.data  <= '0;
        unique case (up_req_i.addr)
          AddrSbcs: begin
            if (is_read) lrsp_q.data <= sbcs_rd;
            if (is_write) begin
              if (up_req_i.data[22]) busyerror_q <= 1'b0;
              error_q      <= error_q & ~up_req_i.data[14:12];
              readonaddr_q <= up_req_i.data[20];
              access_q     <= up_req_i.data[19:17];
              autoinc_q    <= up_req_i.data[16];
              readondata_q <= up_req_i.data[15];
            end
          end
          AddrSbaddress0: begin
            if (is_read) lrsp_q.data <= addr_q;
            if (is_write) begin
              if (busy) begin
                busyerror_q <= 1'b1;
              end else if (!busyerror_q && error_q == 3'd0) begin
                addr_q <= up_req_i.data;
                if (readonaddr_q) begin
                  if (check(access_q, up_req_i.data) != 3'd0) begin
                    error_q <= check(access_q, up_req_i.data);
                  end else begin
                    we_q    <= 1'b0;
                    state_q <= SbReq;
                  end
                end
              end
            end
          end
          AddrSbdata0: begin
            if (is_read) begin
              lrsp_q.data <= data_q;
              if (busy) begin
                busyerror_q <= 1'b1;
              end else if (readondata_q && !busyerror_q && error_q == 3'd0) begin
                if (check(access_q, addr_q) != 3'd0) begin
                  error_q <= check(access_q, addr_q);
                end else begin
                  we_q    <= 1'b0;
                  state_q <= SbReq;
                end
              end
            end
            if (is_write) begin
              if (busy) begin
                busyerror_q <= 1'b1;
              end else if (!busyerror_q && error_q == 3'd0) begin
                data_q <= up_req_i.data;
                if (check(access_q, addr_q) != 3'd0) begin
                  error_q <= check(access_q, addr_q);
                end else begin
                  we_q    <= 1'b1;
                  state_q <= SbReq;
                end
              end
            end
          end
          default: ;
        endcase
      end
    end
  end

  // --- TL-UL request (integrity as in autoboot.sv) -----------------------------
  function automatic logic [6:0] secded_inv_39_32_enc(logic [31:0] data);
    logic [6:0] ecc;
    ecc[0] = ^(data & 32'h2606BD25);
    ecc[1] = ^(data & 32'hDEBA8050);
    ecc[2] = ^(data & 32'h413D89AA);
    ecc[3] = ^(data & 32'h31234ED1);
    ecc[4] = ^(data & 32'hC2C1323B);
    ecc[5] = ^(data & 32'h2DCC624C);
    ecc[6] = ^(data & 32'h98505586);
    return ecc ^ 7'h2A;
  endfunction

  function automatic logic [6:0] secded_inv_64_57_enc(logic [56:0] data);
    logic [6:0] ecc;
    ecc[0] = ^(data & 57'h0103FFF800007FFF);
    ecc[1] = ^(data & 57'h017C1FF801FF801F);
    ecc[2] = ^(data & 57'h01BDE1F87E0781E1);
    ecc[3] = ^(data & 57'h01DEEE3B8E388E22);
    ecc[4] = ^(data & 57'h01EF76CDB2C93244);
    ecc[5] = ^(data & 57'h01F7BB56D5525488);
    ecc[6] = ^(data & 57'h01FBDDA769A46910);
    return ecc ^ 7'h2a;
  endfunction

  tl_a_op_e a_opcode;
  assign a_opcode = we_q ? PutFullData : Get;
  logic [31:0] a_data;
  assign a_data = we_q ? data_q : 32'h0;

  assign tl_o.a_valid = (state_q == SbReq);
  assign tl_o.a_opcode = a_opcode;
  assign tl_o.a_param = 3'h0;
  assign tl_o.a_size = 2'h2;
  assign tl_o.a_source = 8'h0;
  assign tl_o.a_address = addr_q;
  assign tl_o.a_mask = 4'hF;
  assign tl_o.a_data = a_data;
  assign tl_o.a_user.rsvd = '0;
  assign tl_o.a_user.instr_type = prim_mubi_pkg::MuBi4False;
  assign tl_o.a_user.cmd_intg =
      secded_inv_64_57_enc({14'h0, prim_mubi_pkg::MuBi4False, addr_q, a_opcode, 4'hF});
  assign tl_o.a_user.data_intg = secded_inv_39_32_enc(a_data);
  assign tl_o.d_ready = 1'b1;
endmodule
