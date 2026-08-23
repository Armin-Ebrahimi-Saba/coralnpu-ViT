// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package common

import chisel3._
import chisel3.util._

class CircularBufferMulti[T <: Data](t: T, n: Int, capacity: Int) extends Module {
  // For the time being, restrict to powers of 2
  assert(isPow2(n))
  assert(isPow2(capacity))
  val io = IO(new Bundle {
    val enqValid = Input(UInt(log2Ceil(n + 1).W))
    val enqData = Input(Vec(n, t))

    val nEnqueued = Output(UInt(log2Ceil(capacity + 1).W))
    val nSpace = Output(UInt(log2Ceil(capacity + 1).W))

    val dataOut = Output(Vec(n, t))
    val deqReady = Input(UInt(log2Ceil(n + 1).W))

    val flush = Input(Bool())
  })
  dontTouch(io)

  // Note first assert below should be sufficient it allows enqueueing items when buffer
  // is full or close to full provided deqReady >= enqValid.
  // The second assert is more conservative, and will never allow enqueueing more items
  // than there is space in the buffer, under any circumstances. May be removed if
  // desire for more is greater than the need to be more conservative.
  assert(io.nEnqueued +& io.enqValid -& io.deqReady <= capacity.U)
  assert(io.enqValid <= (capacity.U -& io.nEnqueued))

  assert(io.deqReady <= io.nEnqueued)

  val buffer = RegInit(VecInit.fill(capacity)(0.U.asTypeOf(t)))
  val enqPtr = RegInit(0.U(log2Ceil(capacity).W))
  val deqPtr = RegInit(0.U(log2Ceil(capacity).W))

  val expandedInput = Wire(Vec(capacity, Valid(t)))
  for (i <- 0 until capacity) {
    if (i < n) {
      expandedInput(i) := MakeValid(i.U < io.enqValid, io.enqData(i))
    } else {
      expandedInput(i) := MakeInvalid(t)
    }
  }

  // The rotate below looks like the expensive part of this module -- it is
  // bit-granular (RotateVectorLeft shifts `expandedInput.asUInt` by `enqPtr *
  // elemSize`, so firtool emits a ~log2(capacity*elemSize)-stage log-shifter
  // over the full width) and, unlike the dequeue side, it cannot be pruned,
  // because writes really do target all `capacity` slots.
  //
  // It is not. Measured 2026-08-14: replacing it with per-slot indexing
  // (each slot asks "where am I in the incoming batch, and is that position
  // live", which is n:1 muxes instead of a log-shifter) made things *worse* --
  // circularBuffer 11,383 -> 12,408 LUTs, design 165,608 -> 165,728. Reverted.
  //
  // Do not re-attempt this without first inspecting the firtool output. The
  // LUT6-counting model that predicts these structures has now missed twice on
  // this module, in both directions; whatever dominates circularBuffer's ~11k
  // LUTs is not the rotation network.
  val rotatedInput = RotateVectorLeft(expandedInput, enqPtr)
  for (i <- 0 until capacity) {
    buffer(i) := Mux(rotatedInput(i).valid, rotatedInput(i).bits, buffer(i))
  }

  var nEnqueued = RegInit(0.U(io.nEnqueued.getWidth.W))
  enqPtr    := Mux(io.flush, 0.U, enqPtr + io.enqValid)
  deqPtr    := Mux(io.flush, 0.U, deqPtr + io.deqReady)
  nEnqueued := Mux(io.flush, 0.U, nEnqueued + io.enqValid - io.deqReady)

  io.nEnqueued := nEnqueued
  io.nSpace := capacity.U - nEnqueued

  // Read the n live entries by indexing the buffer directly, rather than
  // RotateVectorRight(buffer, deqPtr) and taking the first n.
  //
  // Equivalence: RotateVectorRight(v, s)(i) == v[(i + s) % v.size], because
  // Vec.asUInt puts element 0 in the low bits and UInt.rotateRight(k) maps
  // result bit j to input bit (j + k). capacity is asserted a power of two
  // above, so truncating the sum to log2Ceil(capacity) bits *is* the modulo.
  //
  // Measured 2026-08-13: worth only 319 LUTs design-wide. The rotate looks
  // costly -- bit-granular, log2(capacity*elemSize) log-shifter stages over the
  // full concatenation -- but only 4 of the 16 outputs are read here, so
  // firtool had already pruned most of it. Kept because it is clearer and
  // strictly cheaper, not because it bought area. The enqueue path above is
  // where the cost actually was.
  val deqIdxBits = log2Ceil(capacity)
  for (i <- 0 until n) {
    io.dataOut(i) := buffer((deqPtr +& i.U)(deqIdxBits - 1, 0))
  }
}
