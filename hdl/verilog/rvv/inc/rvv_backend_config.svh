`ifndef RVV_CONFIG_SVH
`define RVV_CONFIG_SVH

// config for multi-dispatch
// DISPATCH2 rather than DISPATCH3: 4 VRF read ports instead of 6, 2 uops
// dispatched per cycle instead of 3, and half-depth ALU/MUL/FMA reservation
// stations. Costs throughput; needed to fit an XC7A200T.
`define DISPATCH2
//`define DISPATCH3

// FP ISA 
//`define ZVE32F_ON
//`define ZVFBFWMA_ON

// LSU interaction
// Disable until scalar side supports NOHANDSHAKE
// `define UNMK_USCS_LOAD_NOHANDSHAKE

// ARBITER
`define ARBITER_ON

`endif // RVV_CONFIG_SVH
