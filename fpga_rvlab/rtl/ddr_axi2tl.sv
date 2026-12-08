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

// AXI4 slave -> 32-bit TL-UL host, for the CoralNPU SoC's DDR ports on the
// Nexys Video: the SoC presents DDR as AXI (TLUL2Axi), the rvlab DDR3 stack
// (ddr3/rvlab_tlul_ddr.sv) takes the older rvlab TL-UL (rvl_tlul_pkg).
//
// TLUL2Axi only ever issues single-beat transactions (len = 0), so bursts are
// not supported: len != 0 is answered with SLVERR without touching memory.
//
// One transaction at a time, writes before reads when both are waiting. A
// beat of DataWidth bits is split into 32-bit TL-UL accesses:
//   write: one Put per 32-bit word with a non-zero strobe (PutFullData when
//          all four strobes are set, PutPartialData otherwise);
//   read:  one Get per word covered by 2^arsize bytes at araddr, each placed
//          in its lane of the returned beat (other lanes read as zero).
// Any TL-UL error response turns the AXI response into SLVERR.
module ddr_axi2tl #(
    parameter int DataWidth = 256,
    parameter int IdWidth   = 1
) (
    input clk_i,
    input rst_ni,

    input                        aw_valid,
    output logic                 aw_ready,
    input        [         31:0] aw_addr,
    input        [  IdWidth-1:0] aw_id,
    input        [          7:0] aw_len,
    input                        w_valid,
    output logic                 w_ready,
    input        [DataWidth-1:0] w_data,
    input        [DataWidth/8-1:0] w_strb,
    output logic                 b_valid,
    input                        b_ready,
    output logic [  IdWidth-1:0] b_id,
    output logic [          1:0] b_resp,
    input                        ar_valid,
    output logic                 ar_ready,
    input        [         31:0] ar_addr,
    input        [  IdWidth-1:0] ar_id,
    input        [          7:0] ar_len,
    input        [          2:0] ar_size,
    output logic                 r_valid,
    input                        r_ready,
    output logic [DataWidth-1:0] r_data,
    output logic [  IdWidth-1:0] r_id,
    output logic [          1:0] r_resp,
    output logic                 r_last,

    output rvl_tlul_pkg::tl_h2d_t tl_o,
    input  rvl_tlul_pkg::tl_d2h_t tl_i
);
  localparam int NW = DataWidth / 32;  // 32-bit words per beat
  localparam int WB = (NW > 1) ? $clog2(NW) : 1;
  localparam int LaneLsb = 2;           // byte address -> word index
  localparam logic [1:0] RespOkay = 2'b00, RespSlverr = 2'b10;

  typedef enum logic [2:0] {Idle, WrIssue, WrWait, WrResp, RdIssue, RdWait, RdResp} state_e;
  state_e state_q;

  logic [31:0]          base_q;     // beat-aligned byte address
  logic [IdWidth-1:0]   id_q;
  logic [NW-1:0]        todo_q;     // words still to access
  logic [WB-1:0]        cur_q;      // word in flight
  logic [DataWidth-1:0] data_q;
  logic [DataWidth/8-1:0] strb_q;
  logic                 err_q;

  // Lowest set bit of todo_q.
  logic [WB-1:0] next_word;
  always_comb begin
    next_word = '0;
    for (int i = NW - 1; i >= 0; i--) if (todo_q[i]) next_word = WB'(i);
  end

  // Words covered by a read of 2^size bytes at addr (single beat).
  function automatic logic [NW-1:0] read_words(input logic [31:0] addr, input logic [2:0] size);
    int unsigned nbytes, nwords, first;
    logic [NW-1:0] m;
    nbytes = 1 << size;
    nwords = (nbytes + 3) / 4;
    if (nwords > NW) nwords = NW;
    first = (NW > 1) ? ((addr >> LaneLsb) & (NW - 1)) : 0;
    first = first & ~(nwords - 1);  // naturally aligned
    m = '0;
    for (int i = 0; i < NW; i++) if (i >= first && i < first + nwords) m[i] = 1'b1;
    return m;
  endfunction

  function automatic logic [NW-1:0] write_words(input logic [DataWidth/8-1:0] strb);
    logic [NW-1:0] m;
    for (int i = 0; i < NW; i++) m[i] = |strb[4*i+:4];
    return m;
  endfunction

  wire wr_start = (state_q == Idle) && aw_valid && w_valid;
  wire rd_start = (state_q == Idle) && !wr_start && ar_valid;
  assign aw_ready = wr_start;
  assign w_ready  = wr_start;
  assign ar_ready = rd_start;

  wire a_fire = tl_o.a_valid && tl_i.a_ready;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      base_q  <= '0;
      id_q    <= '0;
      todo_q  <= '0;
      cur_q   <= '0;
      data_q  <= '0;
      strb_q  <= '0;
      err_q   <= 1'b0;
    end else begin
      unique case (state_q)
        Idle: begin
          if (wr_start) begin
            base_q <= aw_addr & ~32'(DataWidth / 8 - 1);
            id_q   <= aw_id;
            data_q <= w_data;
            strb_q <= w_strb;
            todo_q <= (aw_len == 8'd0) ? write_words(w_strb) : '0;
            err_q  <= (aw_len != 8'd0);
            state_q <= WrIssue;
          end else if (rd_start) begin
            base_q <= ar_addr & ~32'(DataWidth / 8 - 1);
            id_q   <= ar_id;
            data_q <= '0;
            todo_q <= (ar_len == 8'd0) ? read_words(ar_addr, ar_size) : '0;
            err_q  <= (ar_len != 8'd0);
            state_q <= RdIssue;
          end
        end
        WrIssue, RdIssue: begin
          if (todo_q == '0) begin
            state_q <= (state_q == WrIssue) ? WrResp : RdResp;
          end else if (a_fire) begin
            cur_q  <= next_word;
            todo_q[next_word] <= 1'b0;
            state_q <= (state_q == WrIssue) ? WrWait : RdWait;
          end
        end
        WrWait, RdWait: begin
          if (tl_i.d_valid) begin
            if (tl_i.d_error) err_q <= 1'b1;
            if (state_q == RdWait) data_q[32*cur_q+:32] <= tl_i.d_data;
            state_q <= (state_q == WrWait) ? WrIssue : RdIssue;
          end
        end
        WrResp: if (b_ready) state_q <= Idle;
        RdResp: if (r_ready) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end

  logic [3:0] cur_strb;
  assign cur_strb = strb_q[4*next_word+:4];

  always_comb begin
    tl_o = '0;
    tl_o.a_valid   = ((state_q == WrIssue) || (state_q == RdIssue)) && (todo_q != '0);
    tl_o.a_opcode  = (state_q == RdIssue) ? rvl_tlul_pkg::Get :
                     (&cur_strb) ? rvl_tlul_pkg::PutFullData : rvl_tlul_pkg::PutPartialData;
    tl_o.a_size    = 2'd2;
    tl_o.a_source  = '0;
    tl_o.a_address = base_q | (32'(next_word) << LaneLsb);
    tl_o.a_mask    = (state_q == RdIssue) ? 4'hF : cur_strb;
    tl_o.a_data    = data_q[32*next_word+:32];
    tl_o.d_ready   = 1'b1;
  end

  assign b_valid = (state_q == WrResp);
  assign b_id    = id_q;
  assign b_resp  = err_q ? RespSlverr : RespOkay;
  assign r_valid = (state_q == RdResp);
  assign r_id    = id_q;
  assign r_data  = data_q;
  assign r_resp  = err_q ? RespSlverr : RespOkay;
  assign r_last  = 1'b1;
endmodule
