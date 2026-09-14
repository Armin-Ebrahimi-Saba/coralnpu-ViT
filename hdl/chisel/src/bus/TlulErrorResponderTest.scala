// Copyright 2026 Google LLC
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

package bus

import chisel3._
import chisel3.simulator.scalatest.ChiselSim
import coralnpu.Parameters
import org.scalatest.freespec.AnyFreeSpec

class TlulErrorResponderTest extends AnyFreeSpec with ChiselSim {
  val p = new Parameters
  p.lsuDataBits = 128
  val tlul_p = new TLULParameters(p)

  // The error responder is the path an access to an unmapped address takes.
  // It exists so that such an access faults instead of hanging, which only
  // holds if its response survives a host that is not ready the cycle it is
  // offered. Drive requests the way a host does -- back to back, with d.ready
  // low -- and require one response per request, each with its own source.
  "TlulErrorResponder should hold its response until the host takes it" in {
    simulate(new TlulErrorResponder(tlul_p)) { dut =>
      dut.reset.poke(true.B)
      dut.clock.step()
      dut.reset.poke(false.B)

      dut.io.tl_h.d.ready.poke(false.B)
      dut.io.tl_h.a.bits.opcode.poke(TLULOpcodesA.Get.asUInt)
      dut.io.tl_h.a.bits.size.poke(2.U)

      var accepted = 0
      var idle = 0
      dut.io.tl_h.a.valid.poke(true.B)
      while (accepted < 4 && idle < 8) {
        dut.io.tl_h.a.bits.source.poke(accepted.U)
        if (dut.io.tl_h.a.ready.peek().litValue == 1) { accepted += 1; idle = 0 } else idle += 1
        dut.clock.step()
      }
      dut.io.tl_h.a.valid.poke(false.B)
      assert(accepted >= 1)

      dut.clock.step(3)
      dut.io.tl_h.d.ready.poke(true.B)
      var received = 0
      var wait = 0
      while (received < accepted && wait < 16) {
        if (dut.io.tl_h.d.valid.peek().litValue == 1) {
          val src = dut.io.tl_h.d.bits.source.peek().litValue
          assert(src == received, s"response $received carries source $src")
          assert(dut.io.tl_h.d.bits.error.peek().litValue == 1)
          received += 1
          wait = 0
        } else wait += 1
        dut.clock.step()
      }
      assert(received == accepted, s"accepted $accepted requests, got $received responses")
    }
  }
}
