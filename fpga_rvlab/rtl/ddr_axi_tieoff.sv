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

// AXI4 slave terminator for the CoralNPU SoC DDR ports.
//
// The RVLab board has DDR3 (not the DDR4 controller used by the Nexus target),
// and no MIG is instantiated for it yet. Rather than leaving the SoC's DDR AXI
// ports dangling - which would hang the fabric on the first access - this
// module completes every transaction and returns SLVERR, so software that
// touches the DDR aperture faults instead of locking up.
module ddr_axi_tieoff #(
    parameter int DataWidth = 32,
    parameter int IdWidth = 1
) (
    input logic clk_i,
    input logic rst_ni,

    // Write address channel
    input  logic               aw_valid,
    output logic               aw_ready,
    input  logic [IdWidth-1:0] aw_id,

    // Write data channel
    input  logic w_valid,
    output logic w_ready,
    input  logic w_last,

    // Write response channel
    output logic               b_valid,
    input  logic               b_ready,
    output logic [IdWidth-1:0] b_id,
    output logic [1:0]         b_resp,

    // Read address channel
    input  logic               ar_valid,
    output logic               ar_ready,
    input  logic [IdWidth-1:0] ar_id,
    input  logic [7:0]         ar_len,

    // Read data channel
    output logic                 r_valid,
    input  logic                 r_ready,
    output logic [DataWidth-1:0] r_data,
    output logic [IdWidth-1:0]   r_id,
    output logic [1:0]           r_resp,
    output logic                 r_last
);

  localparam logic [1:0] RespSlvErr = 2'b10;

  typedef enum logic [1:0] {
    WrIdle,
    WrData,
    WrResp
  } wr_state_e;

  typedef enum logic {
    RdIdle,
    RdData
  } rd_state_e;

  wr_state_e wr_state_q;
  rd_state_e rd_state_q;

  logic [IdWidth-1:0] aw_id_q;
  logic [IdWidth-1:0] ar_id_q;
  logic [7:0] rd_beats_q;

  // Write channel: accept the address, sink all data beats, then respond.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_state_q <= WrIdle;
      aw_id_q <= '0;
    end else begin
      unique case (wr_state_q)
        WrIdle: begin
          if (aw_valid) begin
            aw_id_q <= aw_id;
            wr_state_q <= WrData;
          end
        end
        WrData: begin
          if (w_valid && w_last) begin
            wr_state_q <= WrResp;
          end
        end
        WrResp: begin
          if (b_ready) begin
            wr_state_q <= WrIdle;
          end
        end
        default: wr_state_q <= WrIdle;
      endcase
    end
  end

  assign aw_ready = (wr_state_q == WrIdle);
  assign w_ready = (wr_state_q == WrData);
  assign b_valid = (wr_state_q == WrResp);
  assign b_id = aw_id_q;
  assign b_resp = RespSlvErr;

  // Read channel: return `ar_len + 1` beats of zeroes, all flagged SLVERR.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_state_q <= RdIdle;
      ar_id_q <= '0;
      rd_beats_q <= '0;
    end else begin
      unique case (rd_state_q)
        RdIdle: begin
          if (ar_valid) begin
            ar_id_q <= ar_id;
            rd_beats_q <= ar_len;
            rd_state_q <= RdData;
          end
        end
        RdData: begin
          if (r_ready) begin
            if (rd_beats_q == 8'd0) begin
              rd_state_q <= RdIdle;
            end else begin
              rd_beats_q <= rd_beats_q - 8'd1;
            end
          end
        end
        default: rd_state_q <= RdIdle;
      endcase
    end
  end

  assign ar_ready = (rd_state_q == RdIdle);
  assign r_valid = (rd_state_q == RdData);
  assign r_data = '0;
  assign r_id = ar_id_q;
  assign r_resp = RespSlvErr;
  assign r_last = (rd_beats_q == 8'd0);

endmodule
