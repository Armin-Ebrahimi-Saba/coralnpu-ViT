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
class TlulToSramTest extends AnyFreeSpec with ChiselSim with TLULTestUtils {
  val p = new Parameters
  p.lsuDataBits = 128
  val tlul_p = p.toTLUL()

  "TlulToSram should handle basic read/write" in {
    simulate(new Module {
      val io = IO(new Bundle {
        val tl = Flipped(new OpenTitanTileLink.Host2Device(tlul_p))
      })
      val dut = Module(new TlulToSram(tlul_p, 10))
      io.tl <> dut.io.tl

      // Mock SRAM (registered memory)
      val mem = SyncReadMem(1024, Vec(16, UInt(8.W)))

      // Simple 1-cycle latency mock
      dut.io.sram.rvalid := RegNext(dut.io.sram.enable)
      val memReadData = mem.read(dut.io.sram.addr, dut.io.sram.enable && !dut.io.sram.write)
      dut.io.sram.rdata := memReadData.asUInt

      when(dut.io.sram.enable && dut.io.sram.write) {
        mem.write(
          dut.io.sram.addr,
          dut.io.sram.wdata.asTypeOf(Vec(16, UInt(8.W))),
          dut.io.sram.wmask.asBools
        )
      }
    }) { dut =>
      dut.reset.poke(true.B)
      dut.clock.step()
      dut.reset.poke(false.B)

      val testData = BigInt("DEADBEEFCAFEBABE1234567887654321", 16)
      // Write to address 0x10 (word address 1)
      // mask=0xffff, size=4 (16 bytes), source=1
      tlWrite(dut.io.tl, dut.clock, 0x10.U, testData.U, 0xffff.U, 4.U, 1.U)

      // Read back from address 0x10
      // size=4 (16 bytes), source=2
      val rdata = tlReadData(dut.io.tl, dut.clock, 0x10.U, 4.U, 2.U)
      assert(rdata == testData, s"Expected 0x${testData.toString(16)}, got 0x${rdata.toString(16)}")

      // Write another value
      val testData2 = BigInt("1234567890ABCDEF1234567890ABCDEF", 16)
      tlWrite(dut.io.tl, dut.clock, 0x20.U, testData2.U, 0xffff.U, 4.U, 1.U)
      val rdata2 = tlReadData(dut.io.tl, dut.clock, 0x20.U, 4.U, 2.U)
      assert(rdata2 == testData2)
    }
  }

  "TlulToSram should handle backpressure" in {
    simulate(new Module {
      val io = IO(new Bundle {
        val tl = Flipped(new OpenTitanTileLink.Host2Device(tlul_p))
      })
      val dut = Module(new TlulToSram(tlul_p, 10))
      io.tl <> dut.io.tl

      // Mock SRAM
      val rvalid = RegInit(false.B)
      val rdata  = RegInit(0.U(128.W))
      dut.io.sram.rvalid := rvalid
      dut.io.sram.rdata  := rdata
      rvalid             := dut.io.sram.enable
    }) { dut =>
      dut.reset.poke(true.B)
      dut.clock.step()
      dut.reset.poke(false.B)

      // Stall the D channel
      dut.io.tl.d.ready.poke(false.B)

      // Send a request
      dut.io.tl.a.valid.poke(true.B)
      dut.io.tl.a.bits.opcode.poke(TLULOpcodesA.Get.asUInt)
      dut.io.tl.a.bits.address.poke(0x10.U)

      while (dut.io.tl.a.ready.peek().litValue == 0) dut.clock.step()
      dut.clock.step()
      dut.io.tl.a.valid.poke(false.B)

      // Request should be in the pipeline, but D channel is stalled.
      // Wait a few cycles.
      dut.clock.step(5)

      // D channel should have a valid response waiting
      assert(dut.io.tl.d.valid.peek().litValue == 1)

      // Now release the stall
      dut.io.tl.d.ready.poke(true.B)
      dut.clock.step()
      assert(dut.io.tl.d.valid.peek().litValue == 0)
    }
  }

  // The test above drives one request and waits. A CPU does not: it presents
  // the next request the cycle the previous one is accepted, so several can be
  // in the pipeline while the D channel is stalled. Every accepted request
  // must still get exactly one response, in order, with its own source.
  "TlulToSram should not lose responses when pipelined requests meet a stalled D channel" in {
    simulate(new Module {
      val io = IO(new Bundle {
        val tl = Flipped(new OpenTitanTileLink.Host2Device(tlul_p))
      })
      val dut = Module(new TlulToSram(tlul_p, 10))
      io.tl <> dut.io.tl

      // Mock SRAM: registered, rvalid is a one-cycle pulse, rdata echoes the
      // address so a response can be matched to its request.
      val rvalid = RegInit(false.B)
      val rdata  = RegInit(0.U(128.W))
      dut.io.sram.rvalid := rvalid
      dut.io.sram.rdata  := rdata
      rvalid             := dut.io.sram.enable
      rdata              := dut.io.sram.addr
    }) { dut =>
      dut.reset.poke(true.B)
      dut.clock.step()
      dut.reset.poke(false.B)

      dut.io.tl.d.ready.poke(false.B)
      dut.io.tl.a.bits.opcode.poke(TLULOpcodesA.Get.asUInt)
      dut.io.tl.a.bits.size.poke(4.U)

      // Keep a.valid high and let the adapter take as many as it will.
      var accepted = 0
      val maxRequests = 8
      var idle = 0
      dut.io.tl.a.valid.poke(true.B)
      while (accepted < maxRequests && idle < 8) {
        dut.io.tl.a.bits.source.poke(accepted.U)
        dut.io.tl.a.bits.address.poke((accepted * 16).U)
        if (dut.io.tl.a.ready.peek().litValue == 1) {
          accepted += 1
          idle = 0
        } else {
          idle += 1
        }
        dut.clock.step()
      }
      dut.io.tl.a.valid.poke(false.B)
      // Upstream's skid-buffer TlulToSram (865cf3f9) admits a request only when
      // its response has somewhere to go, so with D stalled it holds exactly
      // one. What matters is that nothing accepted is lost.
      assert(accepted >= 1, s"adapter accepted nothing")

      // Let anything in flight land, then drain and check.
      dut.clock.step(4)
      dut.io.tl.d.ready.poke(true.B)
      var received = 0
      var wait = 0
      while (received < accepted && wait < 32) {
        if (dut.io.tl.d.valid.peek().litValue == 1) {
          val src  = dut.io.tl.d.bits.source.peek().litValue
          val data = dut.io.tl.d.bits.data.peek().litValue
          assert(src == received, s"response $received carries source $src")
          assert(data == received, s"response $received carries word address $data (source $src)")
          received += 1
          wait = 0
        } else {
          wait += 1
        }
        dut.clock.step()
      }
      assert(received == accepted, s"accepted $accepted requests, got $received responses")
    }
  }

  "TlulToSram should accept a request every cycle from a host that is always ready" in {
    simulate(new Module {
      val io = IO(new Bundle {
        val tl = Flipped(new OpenTitanTileLink.Host2Device(tlul_p))
      })
      val dut = Module(new TlulToSram(tlul_p, 10))
      io.tl <> dut.io.tl
      val rvalid = RegInit(false.B)
      dut.io.sram.rvalid := rvalid
      dut.io.sram.rdata  := 0.U
      rvalid             := dut.io.sram.enable
    }) { dut =>
      dut.reset.poke(true.B)
      dut.clock.step()
      dut.reset.poke(false.B)

      dut.io.tl.d.ready.poke(true.B)
      dut.io.tl.a.valid.poke(true.B)
      dut.io.tl.a.bits.opcode.poke(TLULOpcodesA.Get.asUInt)
      dut.io.tl.a.bits.size.poke(4.U)

      // After the pipeline fills, a.ready must never drop.
      dut.clock.step(4)
      for (i <- 0 until 16) {
        assert(dut.io.tl.a.ready.peek().litValue == 1, s"a.ready dropped on cycle $i of a ready host")
        dut.clock.step()
      }
    }
  }
}
