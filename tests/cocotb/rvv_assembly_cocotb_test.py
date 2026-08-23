import cocotb
import itertools
import numpy as np
import tqdm
from coralnpu_test_utils.core_mini_axi_interface import CoreMiniAxiInterface
from coralnpu_test_utils.rvv_type_util import construct_vtype, DTYPE_TO_SEW, SEWS, SEW_TO_LMULS_AND_VLMAXS, LMUL_TO_EMUL, VLEN, VLENB, vlmax as compute_vlmax
from coralnpu_test_utils.sim_test_fixture import Fixture
from bazel_tools.tools.python.runfiles import runfiles

SEWS = [
    0b000,  # SEW8
    0b001,  # SEW16
    0b010,  # SEW32
]

# See 3.4.2. Vector Register Grouping of RVV Spec
LMULS = [
    0b100,  # Reserved
    0b101,  # LMUL1/8
    0b110,  # LMUL1/4
    0b111,  # LMUL1/2
    0b000,  # LMUL1
    0b001,  # LMUL2
    0b010,  # LMUL4
    0b011,  # LMUL8
]

def _illegal_vtype(sew, lmul):
    # SEW must be SEW8,16,32. Others are illegal
    if not ((sew == 0b000) or (sew == 0b001) or (sew == 0b010)):
      return True

    # Reserved or LMUL=1/8 always illegal
    if (lmul == 0b100) or (lmul == 0b101):
      return True

    # LMUL=1/4 is illegal for SEW16 and SEW32
    if (sew != 0b000) and (lmul == 0b110):
      return True

    # LMUL=1/2 is illegal for SEW32
    if (sew == 0b010) and (lmul == 0b111):
      return True

    return False


# vtype.vlmul encodings, keyed by the suffix the test symbols use.
_LMUL_SUFFIX_TO_ENC = {
    "mf4": 0b110,
    "mf2": 0b111,
    "m1": 0b000,
    "m2": 0b001,
    "m4": 0b010,
    "m8": 0b011,
}
_LMUL_ENC_TO_SUFFIX = {v: k for k, v in _LMUL_SUFFIX_TO_ENC.items()}
_SEW_ENC_TO_DTYPE = {0b000: np.int8, 0b001: np.int16, 0b010: np.int32}


def _slide_cases(op, with_offsets=True, offset_overrides=None):
    """Slide test cases for every (SEW, LMUL) legal at the configured VLEN.

    These were hand-tabulated for VLEN=128, but every number in them is a pure
    function of VLMAX: vl covers {VLMAX, VLMAX-1}, and where the op takes an
    offset it covers {0, log2(VLMAX)-1, VLMAX-2, VLMAX} -- none, a small
    non-trivial shift, one short of the end, and the whole register group.
    Degenerate values are dropped, which matters at VLEN=64 where the narrowest
    configurations bottom out at VLMAX=2.

    Verified to reproduce the original hand-written lists entry for entry at
    VLEN=128.
    """
    overrides = offset_overrides or {}
    cases = []
    for sew, pairs in sorted(SEW_TO_LMULS_AND_VLMAXS.items()):
        for lmul, vmax in pairs:
            impl = "%s_i%d%s" % (op, 8 << sew, _LMUL_ENC_TO_SUFFIX[lmul])
            vls = list(dict.fromkeys(v for v in (vmax, vmax - 1) if v >= 1))
            if not with_offsets:
                offsets = [0]
            elif impl in overrides:
                offsets = overrides[impl]
            else:
                offsets = list(dict.fromkeys(
                    o for o in (0, max(vmax.bit_length() - 2, 0), vmax - 2, vmax)
                    if o >= 0))
            cases += [
                {"impl": impl, "dtype": _SEW_ENC_TO_DTYPE[sew],
                 "vl": vl, "offset": offset}
                for vl in vls for offset in offsets
            ]
    return cases


@cocotb.test()
async def core_mini_rvv_load(dut):
    """Testbench to test RVV load intrinsics.

    This test loads 16 bytes of data and read back from the input address.
    Todo: update the test with store unit.
    """
    # Test bench setup
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/rvv_load.elf")
    num_test_bytes = VLENB
    intial_pass = True
    if not elf_path:
        raise ValueError("elf_path must consist a valid path")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)

    #Write your program inputs
    with open(elf_path, "rb") as f:
        input_1_addr = core_mini_axi.lookup_symbol(f, "input_1")
        output_1_addr = core_mini_axi.lookup_symbol(f, "output_1")

    for data_type in [np.int8, np.int16, np.int32]:

        num_bytes = np.dtype(data_type).itemsize
        min_value = np.iinfo(data_type).min
        max_value = np.iinfo(data_type).max
        num_values = int(num_test_bytes / num_bytes)
        input_1_data = np.random.randint(min_value, max_value, num_values, dtype=data_type)
        await core_mini_axi.write(input_1_addr, input_1_data)
        if intial_pass:
            intial_pass = False
            await core_mini_axi.execute_from(entry_point)

        await core_mini_axi.wait_for_wfi()
        routputs = (await core_mini_axi.read(input_1_addr, num_test_bytes)).view(data_type)
        print(f"loaded inputs are {routputs}", flush=True)
        print(f" number of values supposed to be printed {num_values}", flush=True)
        await core_mini_axi.raise_irq()
    await core_mini_axi.wait_for_halted()


@cocotb.test()
async def core_mini_rvv_add(dut):
    """Testbench to test RVV add intrinsics.

    This test loads 16 bytes of data from each input buffer and saved result into a register.

    Todo: update the test with store unit.
    """
    # Test bench setup
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/rvv_add.elf")
    num_test_bytes = VLENB
    intial_pass = True

    if not elf_path:
      raise ValueError("elf_path must consist a valid path ")
    with open(elf_path, "rb") as f:
      entry_point = await core_mini_axi.load_elf(f)

    #Write your program inputs
    with open(elf_path, "rb") as f:
      input_1_addr = core_mini_axi.lookup_symbol(f, "input_1")
      input_2_addr = core_mini_axi.lookup_symbol(f, "input_2")
      output_1_addr = core_mini_axi.lookup_symbol(f, "output_1")

    # todo ,np.uint8, np.uint16, np.uint32
    for data_type in [np.int8, np.int16, np.int32]:

        num_bytes = np.dtype(data_type).itemsize
        min_value = np.iinfo(data_type).min
        max_value = np.iinfo(data_type).max
        num_values = int(num_test_bytes / num_bytes)
        input_1_data = np.random.randint(min_value, max_value, num_values, dtype=data_type)
        input_2_data = np.random.randint(min_value, max_value, num_values, dtype=data_type)

        await core_mini_axi.write(input_1_addr, input_1_data)
        if intial_pass:
            intial_pass = False
            await core_mini_axi.execute_from(entry_point)
        await core_mini_axi.wait_for_wfi()
        routputs = (await core_mini_axi.read(input_1_addr, num_test_bytes)).view(data_type)
        print(f"loaded inputs are {routputs}", flush=True)
        routputs2 = (await core_mini_axi.read(input_1_addr, num_test_bytes)).view(data_type)
        print(f"loaded inputs are {routputs2}", flush=True)
        print(f" number of values supposed to be printed {num_values}", flush=True)
        await core_mini_axi.raise_irq()
    await core_mini_axi.wait_for_halted()


@cocotb.test()
async def core_mini_vstart_store(dut):
    """Testbench to test vstart store.
    """
    # Test bench setup
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/vstart_store.elf")
    if not elf_path:
        raise ValueError("elf_path must consist a valid path")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)

    #Write your program inputs
    with open(elf_path, "rb") as f:
        input_addr = core_mini_axi.lookup_symbol(f, "input_data")
        output_addr = core_mini_axi.lookup_symbol(f, "output_data")

    # e8/m1 => VLMAX == VLENB, which is what the .S now asks vsetvli for.
    n = VLENB
    input_data = np.random.randint(
        np.iinfo(np.uint8).min, np.iinfo(np.uint8).max, n, dtype=np.uint8)
    await core_mini_axi.write(input_addr, input_data)
    await core_mini_axi.write(output_addr, np.zeros(n, dtype=np.uint8))

    await core_mini_axi.execute_from(entry_point)
    await core_mini_axi.wait_for_wfi()

    output_data = (await core_mini_axi.read(output_addr, n)).view(np.uint8)

    # vstart is 4, so first 4 elements are skipped.
    # 12 elements are stored.
    assert np.array_equal(output_data[0:4], np.zeros(4, dtype=np.uint8))
    assert np.array_equal(output_data[4:], input_data[4:])

    await core_mini_axi.raise_irq()
    await core_mini_axi.wait_for_halted()


@cocotb.test()
async def core_mini_vcsr_test(dut):
    """Testbench to test vcsr is set correctly."""
    # Test bench setup
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/vcsr_test.elf")
    if not elf_path:
        raise ValueError("elf_path must consist a valid path")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)
        vma_addr = core_mini_axi.lookup_symbol(f, "vma")
        vta_addr = core_mini_axi.lookup_symbol(f, "vta")
        sew_addr = core_mini_axi.lookup_symbol(f, "sew")
        lmul_addr = core_mini_axi.lookup_symbol(f, "lmul")
        vl_addr = core_mini_axi.lookup_symbol(f, "vl")
        vtype_addr = core_mini_axi.lookup_symbol(f, "vtype")

    combined_loops = itertools.product(range(2), range(2), SEWS, LMULS)
    total_loops = 2 * 2 * len(SEWS) * len(LMULS)
    with tqdm.tqdm(combined_loops, total=total_loops) as t:
        for ma, ta, sew, lmul in t:
            t.set_postfix(
                {'ma': ma, 'ta': ta, 'sew': bin(sew), 'lmul': bin(lmul) })
            await core_mini_axi.write_word(vma_addr, ma)
            await core_mini_axi.write_word(vta_addr, ta)
            await core_mini_axi.write_word(sew_addr, sew)
            await core_mini_axi.write_word(lmul_addr, lmul)
            # TODO(derekjchow): Pick random VL
            await core_mini_axi.write_word(vl_addr, 1)

            await core_mini_axi.execute_from(entry_point)
            await core_mini_axi.wait_for_halted()

            vtype_result = (
                await core_mini_axi.read_word(vtype_addr)).view(np.uint32)[0]

            # Check if vtype is legal
            expected_illegal = _illegal_vtype(sew, lmul)
            result_illegal = (vtype_result & (1 << 31)) >> 31
            assert (expected_illegal == result_illegal)

            if expected_illegal:
                ma_result = (vtype_result & (1 << 7)) >> 7
                ta_result = (vtype_result & (1 << 6)) >> 6
                sew_result = (vtype_result & (0b111 << 3)) >> 3
                lmul_result = (vtype_result & 0b111)

                assert (ma == ma_result)
                assert (ta == ta_result)
                assert (sew == sew_result)
                assert (lmul == lmul_result)


async def test_vstart_not_zero_failure(dut, binary):
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation(binary)
    if not elf_path:
        raise ValueError("elf_path must consist a valid path")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)
        vma_addr = core_mini_axi.lookup_symbol(f, "vma")
        vta_addr = core_mini_axi.lookup_symbol(f, "vta")
        sew_addr = core_mini_axi.lookup_symbol(f, "sew")
        lmul_addr = core_mini_axi.lookup_symbol(f, "lmul")
        vl_addr = core_mini_axi.lookup_symbol(f, "vl")
        vstart_addr = core_mini_axi.lookup_symbol(f, "vstart")
        faulted_addr = core_mini_axi.lookup_symbol(f, "faulted")
        mcause_addr = core_mini_axi.lookup_symbol(f, "mcause")

    for ma in range(2):
      for ta in range(2):
        for sew in SEWS:
          for lmul in LMULS:
            vl = 4 # TODO(derekjchow): Pick random VL
            vstart = 1 # Non-zero to trigger failure

            await core_mini_axi.write_word(vma_addr, ma)
            await core_mini_axi.write_word(vta_addr, ta)
            await core_mini_axi.write_word(sew_addr, sew)
            await core_mini_axi.write_word(lmul_addr, lmul)
            await core_mini_axi.write_word(vl_addr, vl)
            await core_mini_axi.write_word(vstart_addr, vstart)

            await core_mini_axi.execute_from(entry_point)
            await core_mini_axi.wait_for_halted()

            faulted_result = (
                await core_mini_axi.read_word(faulted_addr)).view(np.uint32)[0]
            assert (faulted_result == 1)
            mcause_result = (
                await core_mini_axi.read_word(mcause_addr)).view(np.uint32)[0]
            assert (mcause_result == 0x2)


@cocotb.test()
async def core_mini_viota_test(dut):
    """Testbench to test vstart!=0 viota."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/viota_test.elf")


@cocotb.test()
async def core_mini_vfirst_test(dut):
    """Testbench to test vstart!=0 vfirst."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vfirst_test.elf")


@cocotb.test()
async def core_mini_vcpop_exception_test(dut):
    """Testbench to test vstart!=0 vcpop."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vcpop_exception_test.elf")


@cocotb.test()
async def core_mini_vcpop_test(dut):
    """Test vcpop usage accessible from intrinsics."""
    # mask is not accessible from here.
    fixture = await Fixture.Create(dut)
    r = runfiles.Create()
    # vcpop_m_bN counts bits in a mask with one bit per N bits of vector, so
    # its VLMAX is VLEN/N. Where that is big enough, also cover the two lengths
    # straddling the byte boundary below it; at VLEN=64 the narrow ratios bottom
    # out at VLMAX=2, where vlmax-8 would be an illegal vl of 0.
    cases = []
    for _ratio in (1, 2, 4, 8, 16, 32):
        _vlmax_bits = VLEN // _ratio
        if _vlmax_bits < 1:
            continue
        _vls = ([_vlmax_bits, _vlmax_bits - 7, _vlmax_bits - 8]
                if _vlmax_bits >= 16 else [_vlmax_bits, 1])
        for _vl in dict.fromkeys(v for v in _vls if v >= 1):
            cases.append({'impl': 'vcpop_m_b%d' % _ratio, 'vl': _vl})
    await fixture.load_elf_and_lookup_symbols(
        r.Rlocation('coralnpu_hw/tests/cocotb/rvv/vcpop_test.elf'),
        ['vl', 'in_buf', 'result', 'impl'] + [c['impl'] for c in cases],
    )
    rng = np.random.default_rng()
    for c in cases:
        impl = c['impl']
        vl = c['vl']
        in_bytes = (vl + 7) // 8
        last_byte_mask = (1 << (vl % 8) - 1) if vl % 8 else 0xFF

        input_data = rng.integers(
            low=0, high=256, size=in_bytes, dtype=np.uint8)
        input_data_trimmed = input_data
        input_data_trimmed[-1] = input_data_trimmed[-1] & last_byte_mask
        expected_output = np.sum(
            np.bitwise_count(input_data), dtype=np.uint32)

        await fixture.write_ptr('impl', impl)
        await fixture.write_word('vl', vl)
        await fixture.write('in_buf', input_data)
        await fixture.write_word('result', 0)

        await fixture.run_to_halt()

        actual_output = (await fixture.read_word('result')).view(np.uint32)

        debug_msg = str({
            'impl': impl,
            'input': input_data,
            'expected': expected_output,
            'actual': actual_output,
        })
        assert (actual_output == expected_output), debug_msg


@cocotb.test()
async def core_mini_vcompress_test(dut):
    """Testbench to test vstart!=0 vcompress."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vcompress_test.elf")


@cocotb.test()
async def core_mini_vmsbf_test(dut):
    """Testbench to test vstart!=0 vmsbf."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vmsbf_test.elf")


@cocotb.test()
async def core_mini_vmsof_test(dut):
    """Testbench to test vstart!=0 vmsof."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vmsof_test.elf")


@cocotb.test()
async def core_mini_vmsif_test(dut):
    """Testbench to test vstart!=0 vmsbf."""
    await test_vstart_not_zero_failure(
        dut, "coralnpu_hw/tests/cocotb/rvv/vmsif_test.elf")


@cocotb.test()
async def core_mini_vill_test(dut):
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/vill_test.elf")
    if not elf_path:
        raise ValueError("elf_path must consist a valid path")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)
        faulted_addr = core_mini_axi.lookup_symbol(f, "faulted")
        mcause_addr = core_mini_axi.lookup_symbol(f, "mcause")

    await core_mini_axi.execute_from(entry_point)
    await core_mini_axi.wait_for_halted()

    faulted_result = (
        await core_mini_axi.read_word(faulted_addr)).view(np.uint32)[0]
    assert (faulted_result == 1)
    mcause_result = (
        await core_mini_axi.read_word(mcause_addr)).view(np.uint32)[0]
    assert (mcause_result == 0x2)


@cocotb.test()
async def core_mini_vl_test(dut):
    """Testbench to test vsetvl instruciton saturate vl correctly."""
    # Test bench setup
    core_mini_axi = CoreMiniAxiInterface(dut)
    await core_mini_axi.init()
    await core_mini_axi.reset()
    cocotb.start_soon(core_mini_axi.clock.start())
    r = runfiles.Create()

    elf_path = r.Rlocation("coralnpu_hw/tests/cocotb/rvv/vcsr_test.elf")
    with open(elf_path, "rb") as f:
        entry_point = await core_mini_axi.load_elf(f)
        sew_addr = core_mini_axi.lookup_symbol(f, "sew")
        lmul_addr = core_mini_axi.lookup_symbol(f, "lmul")
        vl_addr = core_mini_axi.lookup_symbol(f, "vl")
        vtype_addr = core_mini_axi.lookup_symbol(f, "vtype")
        result_vl_addr = core_mini_axi.lookup_symbol(f, "result_vl")

    # Every legal (SEW, LMUL, VLMAX) triple for the configured VLEN. This was a
    # literal table valid only at VLEN=128; rvv_type_util derives it now.
    cases = [
        (sew, lmul, vlmax_value)
        for sew, pairs in sorted(SEW_TO_LMULS_AND_VLMAXS.items())
        for lmul, vlmax_value in pairs
    ]
    for sew, lmul, vlmax in tqdm.tqdm(cases):
        await core_mini_axi.write_word(sew_addr, sew)
        await core_mini_axi.write_word(lmul_addr, lmul)

        # Test saturation above vlmax
        vl_to_set = vlmax + 1
        await core_mini_axi.write_word(vl_addr, vl_to_set)
        await core_mini_axi.execute_from(entry_point)
        await core_mini_axi.wait_for_halted()
        vl_result = (
            await core_mini_axi.read_word(result_vl_addr)).view(np.uint32)[0]
        assert(vl_result == vlmax)

        # Test vlmax
        await core_mini_axi.write_word(vl_addr, vlmax)
        await core_mini_axi.execute_from(entry_point)
        await core_mini_axi.wait_for_halted()
        vl_result = (
            await core_mini_axi.read_word(result_vl_addr)).view(np.uint32)[0]
        assert(vl_result == vlmax)

        # Test below vlmax
        await core_mini_axi.write_word(vl_addr, vlmax - 1)
        await core_mini_axi.execute_from(entry_point)
        await core_mini_axi.wait_for_halted()
        vl_result = (
            await core_mini_axi.read_word(result_vl_addr)).view(np.uint32)[0]
        assert(vl_result == (vlmax - 1))


@cocotb.test()
async def vsetvl_test(dut):
    cases = [
        {
            'impl': 'vsetvl_max',
            'vtype': construct_vtype(1, 1, sew, lmul),
            'vlmax': vlmax,
        }
        for sew, t in SEW_TO_LMULS_AND_VLMAXS.items()
        for lmul, vlmax in t
    ] + [
        {
            'impl': 'vsetvl_keep',
            'vtype': construct_vtype(1, 1, sew, lmul),
            'avl': vlmax - 1,
            'vlmax': vlmax,
        }
        for sew, t in SEW_TO_LMULS_AND_VLMAXS.items()
        for lmul, vlmax in t
    ] + [
        # Implements the TODO that was here: the impl names and their VLMAXs are
        # both derivable, and the literal list was VLEN=128 only.
        {
            'impl': 'vsetvli_max_e%d%s' % (8 << sew, _LMUL_ENC_TO_SUFFIX[lmul]),
            'vtype': construct_vtype(1, 1, sew=sew, lmul=lmul),
            'vlmax': vlmax_value,
        }
        for sew, pairs in sorted(SEW_TO_LMULS_AND_VLMAXS.items())
        for lmul, vlmax_value in pairs
    ] + [
        # TODO(davidgao): do we wan to test all vtype pairs for this one?
        {
            'impl': 'vsetvli_keep',
            'vtype': construct_vtype(1, 1, sew=0b000, lmul=0b000),
            'avl': compute_vlmax(0b000, 0b000) - 1,
            'vlmax': compute_vlmax(0b000, 0b000),
        },
    ]

    fixture = await Fixture.Create(dut)
    r = runfiles.Create()
    await fixture.load_elf_and_lookup_symbols(
        r.Rlocation('coralnpu_hw/tests/cocotb/rvv/vsetvl_test.elf'),
        ['impl', 'vtype', 'avl', 'vl_out1', 'vl_out2', 'vtype_out'] +
            list({c['impl'] for c in cases}),
    )

    with tqdm.tqdm(cases) as t:
        for c in t:
            impl = c['impl']
            vtype = c['vtype']
            vlmax = c['vlmax']

            t.set_postfix({
                'impl': impl,
                'vtype': vtype,
            })

            await fixture.write_ptr('impl', impl)
            await fixture.write_word('vtype', vtype)
            if 'avl' in c:
                avl = c['avl']
                expected_vl = min(avl, vlmax)
                await fixture.write_word('avl', avl)
            else:
                expected_vl = vlmax

            await fixture.run_to_halt()

            actual_vl1 = (await fixture.read_word('vl_out1')).view(np.uint32)
            actual_vl2 = (await fixture.read_word('vl_out1')).view(np.uint32)
            actual_vtype = (await fixture.read_word('vtype_out')).view(np.uint32)

            assert(actual_vl1 == expected_vl)
            assert(actual_vl2 == expected_vl)
            assert(actual_vtype == vtype)


async def vslide_test(dut, cases, expfunc, ignore_tail=False):
    """Test slide[1]{up,down} usage accessible from intrinsics."""
    # mask is not accessible from here.
    fixture = await Fixture.Create(dut)
    r = runfiles.Create()
    await fixture.load_elf_and_lookup_symbols(
        r.Rlocation('coralnpu_hw/tests/cocotb/rvv/vslide.elf'),
        [
            'impl',
            'vl',
            'offset',
            'buf_dest8',
            'buf_dest16',
            'buf_dest32',
            'buf_src8',
            'buf_src16',
            'buf_src32',
            'scalar8',
            'scalar16',
            'scalar32',
        ] + [c['impl'] for c in cases],
    )
    rng = np.random.default_rng()
    for c in tqdm.tqdm(cases):
        impl = c['impl']
        vl = c['vl']
        offset = c['offset']
        dtype = c['dtype']

        src_data = rng.integers(
            low=np.iinfo(dtype).min,
            high=np.iinfo(dtype).max+1, size=vl, dtype=dtype)
        dest_data = rng.integers(
            low=np.iinfo(dtype).min,
            high=np.iinfo(dtype).max+1, size=vl, dtype=dtype)
        scalar = rng.integers(
            low=np.iinfo(dtype).min,
            high=np.iinfo(dtype).max+1, size=1, dtype=dtype)
        expected_output = expfunc(dest_data, src_data, scalar, vl, offset)

        if dtype == np.int8:
            dest_buf = 'buf_dest8'
            src_buf = 'buf_src8'
            scalar_sym = 'scalar8'
        elif dtype == np.int16:
            dest_buf = 'buf_dest16'
            src_buf = 'buf_src16'
            scalar_sym = 'scalar16'
        elif dtype == np.int32:
            dest_buf = 'buf_dest32'
            src_buf = 'buf_src32'
            scalar_sym = 'scalar32'

        await fixture.write_ptr('impl', impl)
        await fixture.write_word('vl', vl)
        await fixture.write_word('offset', offset)
        await fixture.write(dest_buf, dest_data)
        await fixture.write(src_buf, src_data)
        await fixture.write(scalar_sym, scalar)

        await fixture.run_to_halt()

        actual_output = (
            await fixture.read(dest_buf, vl * np.dtype(dtype).itemsize)
        ).view(dtype)

        if ignore_tail:
            expected_output = expected_output[0:max(vl-offset, 0)]
            actual_output = actual_output[0:max(vl-offset, 0)]
        debug_msg = str({
            'impl': impl,
            'vl': vl,
            'offset': offset,
            'src': src_data,
            'dest': dest_data,
            'expected': expected_output,
            'actual': actual_output,
        })
        assert (actual_output == expected_output).all(), debug_msg


@cocotb.test()
async def vslideup_test(dut):
    """Test slideup usage accessible from intrinsics."""
    def expfunc(dest, src, scalar, vl, offset):
        return np.concat((
            dest[0:offset], src[0:max(vl-offset, 0)]))

    cases = _slide_cases('vslideup')
    await vslide_test(dut, cases, expfunc)


@cocotb.test()
async def vslidedown_test(dut):
    """Test slidedown usage accessible from intrinsics."""
    def expfunc(dest, src, scalar, vl, offset):
        return np.concat((
            src[offset:max(vl, offset)],
            np.zeros(max(offset, 0), dtype=src.dtype)))

    cases = _slide_cases(
        'vslidedown',
        # The hand-written list used {1, 2} for the narrowest LMUL rather
        # than the usual set; preserved so coverage is unchanged at VLEN=128.
        offset_overrides={'vslidedown_i8mf4': [1, 2]},
    )
    await vslide_test(dut, cases, expfunc, ignore_tail=True)


@cocotb.test()
async def vslide1up_test(dut):
    """Test slide1up usage accessible from intrinsics."""
    def expfunc(dest, src, scalar, vl, offset):
        return np.concat((scalar, src[0:max(vl-1, 0)]))

    cases = _slide_cases('vslide1up', with_offsets=False)
    await vslide_test(dut, cases, expfunc)


@cocotb.test()
async def vslide1down_test(dut):
    """Test slide1down usage accessible from intrinsics."""
    def expfunc(dest, src, scalar, vl, offset):
        return np.concat((src[1:max(vl, 1)], scalar))

    cases = _slide_cases('vslide1down', with_offsets=False)
    await vslide_test(dut, cases, expfunc)
