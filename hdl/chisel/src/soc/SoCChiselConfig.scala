package coralnpu.soc

import chisel3.Data
import coralnpu.{DmReqOp, DmRspOp, MemoryRegion, MemoryRegions, MemorySize, Parameters}

// --- External Port Definitions ---

/** A simple enumeration for port directions. */
sealed trait PortDirection
case object In  extends PortDirection
case object Out extends PortDirection

/** A simple enumeration for basic port types. */
sealed trait PortType
case object Clk                    extends PortType
case object Bool                   extends PortType
case class Logic(width: Int)       extends PortType
case class Custom(gen: () => Data) extends PortType

/** Defines a non-TileLink port to be exposed at the subsystem boundary.
  *
  * @param name
  *   The name of the port on the subsystem's IO bundle.
  * @param portType
  *   The Chisel type of the port (e.g., Clock, Bool).
  * @param direction
  *   The direction of the port (In or Out).
  * @param modulePort
  *   The full path to the port on the instantiated module (e.g., "io.halted", "io.spi.csb").
  */
case class ExternalPort(
  name: String,
  portType: PortType,
  direction: PortDirection,
  modulePort: String
)

// --- Type-Safe Module Parameter Definitions ---

/** A trait representing the parameters for any configurable Chisel module. */
sealed trait ModuleParameters

/** Parameters for the CoreTlul module. */
case class CoreTlulParameters(
  lsuDataBits: Int,
  enableRvv: Boolean,
  enableFetchL0: Boolean,
  fetchDataBits: Int,
  enableFloat: Boolean,
  enableZfbfmin: Boolean = true,
  enableVectorBf16: Boolean = true,
  enableAxiInstructionFetch: Boolean = true,
  // VME (Zvt matrix engine). Requires enableRvv. Integer-only unless
  // enableFloat, which is what turns on ZVE32F_ON and with it the FP lanes.
  enableVme: Boolean = false,
  // Scalar issue width (fetch/decode lanes, ALUs, branch units).
  instructionLanes: Int = 4,
  // Scalar integer divider; false makes DIV/REM trap as illegal.
  enableDvu: Boolean = true,
  // Older, much smaller load/store unit; no VME tile load/store.
  useLsuV2: Boolean = false,
  // LsuV3 capacity in vector registers (EMUL*NFIELDS bound); see Parameters.
  lsuMaxVregs: Int = 8,
  // Registered branch redirect + dispatch stall behind branches; see Parameters.
  registerBranchRedirect: Boolean = false,
  memoryRegions: Seq[MemoryRegion]
) extends ModuleParameters

/** Parameters for the Spi2TLUL module. */
case class Spi2TlulParameters(
  lsuDataBits: Int
) extends ModuleParameters

/** Parameters for the SpiMaster module. */
case class SpiMasterParameters(
  lsuDataBits: Int
) extends ModuleParameters

/** Parameters for the GPIO module. */
case class GPIOModuleParameters(
  width: Int
) extends ModuleParameters

/** Parameters for the DMA engine module. */
case class DmaParameters(
  hostDataBits: Int,
  deviceDataBits: Int
) extends ModuleParameters

/** Parameters for the CLINT module. */
case object ClintParameters extends ModuleParameters

/** Parameters for the IspWrapper module. */
case class IspParameters(
  // Add specific params here if needed, for nothing just empty or dummy
  dummy: Int = 0
) extends ModuleParameters

/** Parameters for the PLIC module. */
case class PlicParameters(numInterrupts: Int, priorityWidth: Int) extends ModuleParameters

/** Parameters for the TlulSram module. */
case class TlulSramParameters(sramSizeBytes: Int, globalBaseAddr: Int) extends ModuleParameters

/** Defines the parameters for a Chisel module to be instantiated within the subsystem.
  *
  * @param name
  *   A unique instance name for the module.
  * @param moduleClass
  *   The fully qualified Scala class name of the Chisel Module to instantiate.
  * @param hostConnections
  *   A map where keys are port names on the module that are TileLink hosts, and values are the
  *   names of the host ports on the crossbar to connect to.
  * @param deviceConnections
  *   A map where keys are port names on the module that are TileLink devices, and values are the
  *   names of the device ports on the crossbar to connect to.
  * @param externalPorts
  *   A sequence of non-TileLink ports that need to be wired to the subsystem's top-level IO.
  */
case class ChiselModuleConfig(
  name: String,
  moduleClass: String,
  params: ModuleParameters,
  hostConnections: Map[String, String] = Map.empty,
  deviceConnections: Map[String, String] = Map.empty,
  externalPorts: Seq[ExternalPort] = Seq.empty
)

/** The single source of truth for the entire Chisel-based portion of the SoC.
  */
object SoCChiselConfig {
  def apply(
    itcmSize: MemorySize = MemorySize.fromKBytes(Parameters.itcmSizeKBytesDefault),
    dtcmSize: MemorySize = MemorySize.fromKBytes(Parameters.dtcmSizeKBytesDefault),
    xlen: Int = 32
  ): SoCChiselConfig = {
    new SoCChiselConfig(itcmSize, dtcmSize, xlen)
  }
}

class SoCChiselConfig(itcmSize: MemorySize, dtcmSize: MemorySize, val xlen: Int = 32) {
  // --- Memory Map ---
  val memoryRegions = {
    val defaultItcmSize = MemorySize.fromKBytes(Parameters.itcmSizeKBytesDefault)
    val defaultDtcmSize = MemorySize.fromKBytes(Parameters.dtcmSizeKBytesDefault)

    if (itcmSize == defaultItcmSize && dtcmSize == defaultDtcmSize) {
      MemoryRegions.default
    } else {
      MemoryRegions.highmem(itcmSize.kBytes, dtcmSize.kBytes)
    }
  }

  val crossbar = CrossbarConfig(itcmSize, dtcmSize)
  val modules  = Seq(
    ChiselModuleConfig(
      name = "rvv_core",
      moduleClass = "coralnpu.CoreTlul",
      params = CoreTlulParameters(
        lsuDataBits = 128,
        // EXPERIMENT: RVV on, with the backend cut to DISPATCH2 and ZVE32F
        // off, to measure whether a reduced vector core fits. Baseline for
        // comparison: 285,302 LUTs post-opt at DISPATCH3 + ZVE32F.
        enableRvv = true,
        enableFetchL0 = false,
        fetchDataBits = 128,
        // Scalar FPU off. This used to be forced true whenever enableRvv was
        // true, because SCore only drove the rvvcore async_frd handshake
        // inside its enableFloat branch; SCore.scala now stubs that port in
        // the else branch, so the two are independent.
        enableFloat = false,
        // BF16 is a float extension; off along with the FPU.
        enableZfbfmin = false,
        enableVectorBf16 = false,
        // Zvt matrix engine, integer only (int8 x int8 -> int32): with
        // enableFloat off there is no ZVE32F_ON, so its FP lanes are compiled
        // out and FP matmul decodes as illegal.
        enableVme = true,
        // Single-issue scalar core: one fetch/decode lane, one ALU, one
        // branch unit. Cuts the 4-wide dispatch, regfile ports and LSU
        // queue fan-in to fit the XC7A200T.
        instructionLanes = 1,
        // No scalar divider: DIV/REM trap. Software must avoid them
        // (-march=rv32i_zmmul... so libgcc does division in software).
        enableDvu = false,
        // LsuV3 super-slot sized for 2 vregs (16 cells), not 8: at 8 its slot
        // was 72.6k LUTs. Loads/stores with EMUL*NFIELDS > 2 trap as illegal,
        // as do vtle32/vtse32 (a TE x int32 tile row is 4 vregs). Move int32
        // accumulator rows with vtmv + whole-register vl2r/vs2r pairs.
        lsuMaxVregs = 2,
        // Cut the branch-compare -> fetch-flush -> dispatch -> retirement
        // buffer loop, the worst path at 50 MHz (-6.6 ns, 43 logic levels).
        registerBranchRedirect = true,
        // Not LsuV2: it is 15k LUTs smaller and was 1.3 ns faster at 50 MHz,
        // but with it //tests/cocotb/vme_test:vme_int_test's
        // vme_matmul_int8_test hangs (vle8 + vtmms + vtmv/vs2r, no tile
        // load/store); with LsuV3 every VME test passes.
        memoryRegions = memoryRegions,
      ),
      hostConnections = Map("io.tl_host" -> "coralnpu_core"),
      deviceConnections = Map("io.tl_device" -> "coralnpu_device"),
      externalPorts = Seq(
        ExternalPort("halted", Bool, Out, "io.halted"),
        ExternalPort("fault", Bool, Out, "io.fault"),
        ExternalPort("wfi", Bool, Out, "io.wfi"),
        ExternalPort("te", Bool, In, "io.te"),
        ExternalPort("boot_addr", Logic(xlen), In, "io.boot_addr"),
        ExternalPort("dm_req_valid", Bool, In, "io.dm.req.valid"),
        ExternalPort("dm_req_ready", Bool, Out, "io.dm.req.ready"),
        ExternalPort("dm_req_bits_address", Logic(32), In, "io.dm.req.bits.address"),
        ExternalPort("dm_req_bits_data", Logic(32), In, "io.dm.req.bits.data"),
        ExternalPort("dm_req_bits_op", Custom(() => DmReqOp()), In, "io.dm.req.bits.op"),
        ExternalPort("dm_rsp_valid", Bool, Out, "io.dm.rsp.valid"),
        ExternalPort("dm_rsp_ready", Bool, In, "io.dm.rsp.ready"),
        ExternalPort("dm_rsp_bits_data", Logic(32), Out, "io.dm.rsp.bits.data"),
        ExternalPort("dm_rsp_bits_op", Custom(() => DmRspOp()), Out, "io.dm.rsp.bits.op")
      )
    ),
    ChiselModuleConfig(
      name = "spi2tlul",
      moduleClass = "bus.Spi2TLUL",
      params = Spi2TlulParameters(lsuDataBits = 128),
      hostConnections = Map("io.tl" -> "spi2tlul"),
      externalPorts = Seq(
        ExternalPort("spi_clk", Clk, In, "io.spi.clk"),
        ExternalPort("spi_csb", Bool, In, "io.spi.csb"),
        ExternalPort("spi_mosi", Bool, In, "io.spi.mosi"),
        ExternalPort("spi_miso", Bool, Out, "io.spi.miso")
      )
    ),
    ChiselModuleConfig(
      name = "gpio",
      moduleClass = "bus.GPIO",
      params = GPIOModuleParameters(width = 8),
      deviceConnections = Map("io.tl" -> "gpio"),
      externalPorts = Seq(
        ExternalPort("gpio_o", Logic(8), Out, "io.gpio_o"),
        ExternalPort("gpio_en_o", Logic(8), Out, "io.gpio_en_o"),
        ExternalPort("gpio_i", Logic(8), In, "io.gpio_i")
      )
    ),
    ChiselModuleConfig(
      name = "dma",
      moduleClass = "bus.DmaEngine",
      params = DmaParameters(hostDataBits = 128, deviceDataBits = 32),
      hostConnections = Map("io.tl_host" -> "dma"),
      deviceConnections = Map("io.tl_device" -> "dma"),
      externalPorts = Seq.empty
    ),
    ChiselModuleConfig(
      name = "clint",
      moduleClass = "bus.Clint",
      params = ClintParameters,
      deviceConnections = Map("io.tl" -> "clint"),
      externalPorts = Seq.empty
    ),
    ChiselModuleConfig(
      name = "plic",
      moduleClass = "bus.Plic",
      params = PlicParameters(numInterrupts = 31, priorityWidth = 3),
      deviceConnections = Map("io.tl" -> "plic"),
      externalPorts = Seq(
        ExternalPort("ext_intrs", Logic(31), In, "io.srcs")
      )
    ),
    ChiselModuleConfig(
      name = "sram",
      moduleClass = "soc.TlulSram",
      // EXPERIMENT: 256 KiB, matching the RVV baseline measurement so the
      // delta is purely the vector-backend configuration change.
      params = TlulSramParameters(sramSizeBytes = 256 * 1024, globalBaseAddr = 0x20000000),
      deviceConnections = Map("io.tl" -> "sram"),
      externalPorts = Seq.empty
    )
  )
}
