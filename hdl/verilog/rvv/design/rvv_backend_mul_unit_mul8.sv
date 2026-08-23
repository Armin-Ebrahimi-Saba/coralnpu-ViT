
// Map the multiply below onto a DSP48E1 rather than building it from LUTs.
//
// rvv_backend_mul_unit.sv instantiates this cell from a 4x4x4 generate nest --
// 64 per MUL unit, so 128 at NUM_MUL=2 (64 at VLEN=64). Built in fabric they
// cost thousands of LUTs on a part that is LUT-bound; the XC7A200T has 740
// DSP48E1s and this design was using 4 of them.
//
// Vivado's AreaOptimized_high directive (fpga_rvlab/vivado_setup_hooks.tcl)
// already infers DSPs for these, so this attribute does not change area today.
// It is here so the mapping does not silently depend on that directive: with
// the default directive these all land back in LUTs, which is most of why the
// directive was worth 29,151 LUTs when it was first set.
//
// The arithmetic is unchanged -- DSP48E1 is 25x18 signed, so this 16x16 signed
// product fits exactly and the low 2*MUL_WIDTH bits are the same either way.
(* use_dsp = "yes" *)
module rvv_backend_mul_unit_mul8 (
  res,
  src0, 
  src0_is_signed,
  src1, 
  src1_is_signed
);

parameter MUL_WIDTH = `BYTE_WIDTH;

input   [MUL_WIDTH-1:0]   src0;
input                     src0_is_signed;
input   [MUL_WIDTH-1:0]   src1;
input                     src1_is_signed;
output  [2*MUL_WIDTH-1:0] res;

logic                     src0_sgn;
logic                     src1_sgn;

assign src0_sgn = src0_is_signed&src0[MUL_WIDTH-1];
assign src1_sgn = src1_is_signed&src1[MUL_WIDTH-1];

assign res = {{MUL_WIDTH{src0_sgn}}, src0} * {{MUL_WIDTH{src1_sgn}}, src1};

endmodule
