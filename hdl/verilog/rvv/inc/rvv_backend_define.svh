`ifndef HDL_VERILOG_RVV_DESIGN_RVV_DEFINE_SVH
`define HDL_VERILOG_RVV_DESIGN_RVV_DEFINE_SVH

`ifdef TB_SUPPORT
  `ifndef RVVI_ON
    `define RVVI_ON
  `endif
`endif

// number of scalar core issue lane
`define ISSUE_LANE              4
`define INST_LANE               4

`define REGIDX_WIDTH            5

`define RV32F_ON

// multi-issue and multi-read-ports of VRF
`ifdef DISPATCH3
  // the max number of instructions are decoded per cycle in DE stage
  `define NUM_DE_INST           3'd2
  // the max number of uops are written to Uops Queue per cycle in DE stage
  `define NUM_DE_UOP            6
  // the max number of uops are dispated per cycle in DP stage.
  `define NUM_DP_UOP            3
  // the number of read ports for VRF
  `define NUM_DP_VRF            6

  // the depth of queue/station/buffer
  `define CQ_DEPTH              8
  `define LCQ_DEPTH             8
  `define UQ_DEPTH              16
  `define ALU_RS_DEPTH          8
  `define PMTRDT_RS_DEPTH       4
  `define MUL_RS_DEPTH          8
  `define DIV_RS_DEPTH          4
  `define FALU_RS_DEPTH         8
  `define FRDT_RS_DEPTH         4
  `define LSU_RS_DEPTH          4
  `define LSUMAP_DEPTH          8
  `define ROB_DEPTH             16

`else  // DISPATCH2
  // the max number of instructions are decoded per cycle in DE stage
  `define NUM_DE_INST           3'd2
  // the max number of uops are written to Uops Queue per cycle in DE stage
  `define NUM_DE_UOP            4
  // the max number of uops are dispated per cycle in DP stage
  `define NUM_DP_UOP            2
  // the number of read ports for VRF
  `define NUM_DP_VRF            4

  // the depth of queue/station/buffer
  //
  // Halved 2026-08-11 for area on XC7A200T. Every multi_fifo exports its whole
  // contents barrel-rotated by rptr (common/multi_fifo.sv:121), so depth is
  // expensive out of proportion to the storage. Costs stall frequency only --
  // these are elasticity buffers, not correctness structures.
  //
  // Floors: DEPTH >= max(M,N) of the instantiation, and DEPTH must stay a power
  // of two so `rptr + i` wraps naturally. Taken from the actual .M/.N bindings
  // in rvv_backend.sv / rvv_backend_rob.sv, not from the queue's name:
  //   CQ  : M=ISSUE_LANE(4) N=NUM_DE_INST(2)  -> 4   AT FLOOR
  //   LCQ : M=N=NUM_DE_INST(2)                -> 2
  //   UQ  : M=NUM_DE_UOP(4) N=NUM_DP_UOP(2)   -> 4
  //   *_RS: M=NUM_DP_UOP(2) N=NUM_<unit>(1-2) -> 2
  //   ROB : M=NUM_DP_UOP(2) N=NUM_RT_UOP(4)   -> 4   AT FLOOR
  //
  // CQ and ROB are therefore already as small as they go -- unfortunate, since
  // the ROB FIFO is the single largest at 25,129 LUTs. LCQ, UQ and the RS depths
  // could each drop one more step, but note that multi_fifo cannot push while
  // full unless FULL_PUSH is set (only the ROB sets it), so an RS at DEPTH=2
  // taking 2 pushes/cycle would stall dispatch almost every cycle. Measured
  // return from the 8->4 step was only 5,271 LUTs; a further step buys little.
  // ALL AT FLOOR as of 2026-08-12. Everything below is the minimum legal value.
  // The RS depths at 2 accept M=2 pushes/cycle into a 2-entry buffer with no
  // FULL_PUSH, so dispatch stalls whenever a station is momentarily full. That
  // is a deliberate area-for-throughput trade, not an oversight.
  `define CQ_DEPTH              4   // floor = ISSUE_LANE
  `define LCQ_DEPTH             2   // floor = NUM_DE_INST
  `define UQ_DEPTH              4   // floor = NUM_DE_UOP
  `define ALU_RS_DEPTH          2   // floor = max(NUM_DP_UOP, NUM_ALU)
  `define PMTRDT_RS_DEPTH       2   // floor = NUM_DP_UOP
  `define MUL_RS_DEPTH          2   // floor = max(NUM_DP_UOP, NUM_MUL)
  `define DIV_RS_DEPTH          2   // floor = NUM_DP_UOP
  `define FALU_RS_DEPTH         4   // unused, Zve32f off
  `define FRDT_RS_DEPTH         4   // unused, Zve32f off
  `define LSU_RS_DEPTH          2   // floor = max(NUM_DP_UOP, NUM_LSU)
  `define LSUMAP_DEPTH          8   // upstream value, not yet measured here
  `define ROB_DEPTH             4   // floor = NUM_RT_UOP
`endif

// VRF REG depth
`define NUM_VRF                 32

// Uops Queue data width
`define UQ_WIDTH                $bits(UOP_QUEUE_t)

// the max number of processor unit in EX stage
//
// WARNING: these are NOT free knobs. rvv_backend_arb.sv hard-codes the PU
// index map for both of its branches -- the ZVE32F_ON branch assumes NUM_PU=10
// (it reads grant[8]/grant[9]) and the else branch assumes NUM_PU=8 (it reads
// grant[7:6]). Changing NUM_ALU/NUM_MUL/NUM_PMTRDT/NUM_DIV/NUM_LSU changes
// NUM_PU and desynchronises that map. Vivado only *errors* on the out-of-range
// part-select; an out-of-range single-bit select is a mere [Synth 8-324]
// warning, so a wrong value can synthesise into a silently broken arbiter.
// Measured 2026-08-11: NUM_ALU=1/NUM_MUL=1 with ZVE32F on gives NUM_PU=8 and
// drops both FMA grants without failing the build.
//   ZVE32F on : NUM_ALU+NUM_PMTRDT+NUM_MUL+NUM_DIV+NUM_FMA+NUM_LSU must be 10
//   ZVE32F off: NUM_ALU+NUM_PMTRDT+NUM_MUL+NUM_DIV+NUM_LSU        must be 8
//   ZVE32F off + ZVT: arb picks its map from NUM_PU (8 or 9), so NUM_ALU may
//   be 1 or 2 there.
`define NUM_LSU                 2
// Integer-only VME config (ZVT on, Zve32f off) = the Nexys Video board build:
// one vector ALU (the compare-capable unit), saving ~6.4k LUTs. The Zve32f
// arbiter maps (NUM_PU 10/11) are not generalised, so keep 2 ALUs there.
`ifdef ZVT_ON
  `ifndef ZVE32F_ON
    `define NUM_ALU             1
  `endif
`endif
`ifndef NUM_ALU
  `define NUM_ALU               2
`endif
`define NUM_MUL                 2
`define NUM_PMTRDT              1
`define NUM_DIV                 1

`ifdef ZVE32F_ON
  `define NUM_FALU              2
  `define NUM_FRDT              1
  `define NUM_FDIV              1
  `define NUM_FSUB              4
`else
  `define NUM_FALU              0
  `define NUM_FRDT              0
  `define NUM_FDIV              0
  `define NUM_FSUB              0
`endif

`ifdef ZVT_ON
  `define NUM_VME               1
`else
  `define NUM_VME               0
`endif

`define NUM_ARI               (`NUM_ALU+`NUM_PMTRDT+`NUM_MUL+`NUM_DIV+`NUM_FALU+`NUM_VME)
`define NUM_PU_NOPINGPONG       (`NUM_LSU+`NUM_VME)
`define NUM_PU                  (`NUM_ARI+`NUM_LSU)

`ifdef ARBITER_ON
`define NUM_SMPORT              4
`else
`define NUM_SMPORT              (`NUM_PU)
`endif

`define ROB_DEPTH_WIDTH         $clog2(`ROB_DEPTH)
// Matches log2(p.retirementBufferSize) for retirementBufferSize = 16 in CoralNPU
`ifdef RTBUF_DEPTH
  `define ROB_TAG_WIDTH         $clog2(`RTBUF_DEPTH)
`else
  `define ROB_TAG_WIDTH         4
`endif
`define NUM_RT_UOP              4
`define PC_WIDTH                32
`define XLEN                    32
`define FLEN                    32
`define BYTE_WIDTH              8
`define HWORD_WIDTH             16
`define WORD_WIDTH              32
`define EMUL_MAX                8

`ifdef ZVE32F_ON
  `define LAST_UOP_VLD        1
  `ifdef TB_SUPPORT
    `define FP_RDT_TAG_WIDTH  (`LAST_UOP_VLD+`PC_WIDTH+`ROB_DEPTH_WIDTH)
  `else
    `define FP_RDT_TAG_WIDTH  (`LAST_UOP_VLD+`ROB_DEPTH_WIDTH)
  `endif
`else
  // Define FP variables even if not used
  // TODO(derekjchow): Remove FP modules from chisel build once float is
  // configurable.
  `define FP_RDT_TAG_WIDTH    0
`endif

// ALU instruction will be split 8 uops at most
`define UOP_NUM_ALU             8
`define UOP_INDEX_WIDTH_ALU     $clog2(`UOP_NUM_ALU)

// LSU instruction will be split to EMUL_max=32 uops at most
`define UOP_NUM_LSU             32
`define UOP_INDEX_WIDTH_LSU     $clog2(`UOP_NUM_LSU)

// max(`UOP_INDEX_WIDTH_ALU,`UOP_INDEX_WIDTH_LSU)
`define UOP_INDEX_WIDTH         5

// Vector
//
// VLEN_64 is NOT an upstream configuration -- the authors parameterised this
// design upward (128/256/512/1024), never down. It exists here because the RVV
// configuration does not fit on XC7A200T at VLEN=128: after AreaOptimized_high
// the design is 165,608 LUTs against a 134,600 budget, and every other lever
// combined (unit de-duplication, all peripherals, the DDR paths) is worth only
// ~29k against a 31k deficit. Halving VLEN is the only remaining knob whose
// scope matches the gap.
//
// Known VLEN=128 assumptions that this relies on being benign:
//   rvv_backend_mul_unit.sv chunks its sources as `[mul_uop_index*64 +: 64]`
//   on a `VLEN`-wide vector. At VLEN=64 that is in range only while
//   mul_uop_index == 0. An out-of-range single-bit/part select is a mere
//   [Synth 8-324] warning in Vivado, so a violation here would synthesise
//   silently wrong -- the cocotb suite is the gate, not the tool.
// The ALU by contrast indexes relative to `VLEN/2 and scales cleanly.
`ifdef VLEN_64
`define VLEN                    64
`endif
`ifdef VLEN_128
`define VLEN                    128
`endif
`ifdef VLEN_256
`define VLEN                    256
`endif
`ifdef VLEN_512
`define VLEN                    512
`endif
`ifdef VLEN_1024
`define VLEN                    1024
`endif

`define VLENB                   (`VLEN/`BYTE_WIDTH)
`define VLENH                   (`VLEN/`HWORD_WIDTH)
`define VLENW                   (`VLEN/`WORD_WIDTH)
// VLMAX = VLEN*LMUL/SEW
// vstart < VLMAX_max and vl <= VLMAX_max, VLMAX_max=VLEN*LMUL_max(8)/SEW_min(8)=VLEN
`define VLMAX_MAX               `VLEN
`define VSTART_WIDTH            $clog2(`VLEN)
`define VL_WIDTH                $clog2(`VLEN)+1
`define VTYPE_VILL_WIDTH        1
`define VTYPE_VMA_WIDTH         1
`define VTYPE_VTA_WIDTH         1
`define VTYPE_VSEW_WIDTH        3
`define VTYPE_VLMUL_WIDTH       3
`define VCSR_VXRM_WIDTH         2
`define VCSR_VXSAT_WIDTH        1

// Instruction encoding
`define FUNCT6_WIDTH            6
`define NFIELD_WIDTH            3
`define VM_WIDTH                1
`define REGFILE_INDEX_WIDTH     5
`define UMOP_WIDTH              5
`define NREG_WIDTH              3
`define IMM_WIDTH               5
`define FUNCT3_WIDTH            3
`define OPCODE_WIDTH            7

// V0 mask regsiter index
`define V0_INDEX                5'b00000

// ZVT
`ifdef ZVT_ON
  // Board build: minimum depth. Floor = max(NUM_DP_UOP, ZVT_LMUL): the engine
  // pops a whole ZVT_LMUL-uop group at once, so the queue must hold one.
  // Upstream uses (`ZVT_LMUL*2) for back-to-back groups.
  `define ZVT_RS_DEPTH        (`ZVT_LMUL)
  
  // Matrix tile registers (upstream 16). Tile numbers in instructions are
  // taken modulo NUM_MT: software must use tiles < NUM_MT.
  //  - integer-only (the Nexys Video board): 4, i.e. one int32 (e32)
  //    accumulator tile, mt0, or four e8 tiles. Frees ~10k LUTs for DDR3.
  //  - with FP: 8, two e32 tiles (mt0, mt4).
  `ifndef ZVE32F_ON
    `define NUM_MT            4
  `else
    `define NUM_MT            8
  `endif
  // 16 byte each subtile
  `define SUBTILE_SIZE        16
  `define NUM_BLK             4
  
  `define TE                  (`VLEN/8)

  `ifdef ZVT_MAXCOMPUTING
  `define COMPRATIO           1/4
  `else       
  `define COMPRATIO           4/`TE
  `endif 

  `ifdef ZVT_MAXCOMPUTING
  `define PROCESS_DELAY       4
  `define NUM_PE              (`TE*`TE/4)
  `else
  `define PROCESS_DELAY       (`TE/4)
  `define NUM_PE              (4*`TE)
  `endif
  `define ZVT_LMUL            (`WORD_WIDTH*`TE/`VLEN)
  // The quantity of subtile for each acc
  `define NUM_SUBTILE         (`TE*`TE/`SUBTILE_SIZE)
  // The quantity of subtile ports for each block
  `ifdef ZVT_MAXCOMPUTING
  `define NUM_BLKPORT         (((`TE + 15) / 16) * `TE/4)
  `else
  `define NUM_BLKPORT         (`TE/4)
  `endif
`endif // ZVT_ON

`endif // HDL_VERILOG_RVV_DESIGN_RVV_DEFINE_SVH
