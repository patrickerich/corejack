from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, ReadWrite, RisingEdge
import cocotb
from cocotb.handle import HierarchyObject


DEBUG_BASE = 0x0000_0000
DM_HALT_ADDR = DEBUG_BASE + 0x800
DM_HALT_ENTRY_INSN = 0x0180_006F
RAM_BASE = 0x8000_0000


async def _reset(dut):
    cocotb.start_soon(Clock(dut.clk_i, 20, unit="ns").start())
    dut.rst_ni.value = 0
    dut.dbg_force_core_req.value = 0
    dut.dbg_force_sba_req.value = 0
    dut.dbg_force_debug_req.value = 0
    dut.dbg_force_ndmreset.value = 0
    dut.dbg_instr_req.value = 0
    dut.dbg_instr_addr.value = 0
    dut.dbg_data_req.value = 0
    dut.dbg_data_we.value = 0
    dut.dbg_data_be.value = 0
    dut.dbg_data_addr.value = 0
    dut.dbg_data_wdata.value = 0
    dut.dbg_sba_req.value = 0
    dut.dbg_sba_we.value = 0
    dut.dbg_sba_be.value = 0
    dut.dbg_sba_addr.value = 0
    dut.dbg_sba_wdata.value = 0
    for _ in range(10):
        await RisingEdge(dut.clk_i)
    dut.rst_ni.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk_i)


def _platform(dut):
    return dut.i_soc_top.gen_platform


async def _wait_for_signal(clk, signal, cycles=32):
    for _ in range(cycles):
        await RisingEdge(clk)
        await ReadOnly()
        if int(signal.value):
            return
    raise AssertionError(f"Timed out waiting for {signal._path}")


@cocotb.test()
async def debug_window_fetch_reaches_dm_through_axi_fabric(dut):
    await _reset(dut)
    p = _platform(dut)

    dut.dbg_force_core_req.value = 1
    dut.dbg_force_sba_req.value = 1
    dut.dbg_instr_req.value = 1
    dut.dbg_instr_addr.value = DM_HALT_ADDR
    dut.dbg_data_req.value = 0
    dut.dbg_sba_req.value = 0

    await ReadWrite()
    await ReadOnly()

    assert int(p.instr_gnt.value) == 1, "debug-window instruction fetch was not granted"

    await _wait_for_signal(dut.clk_i, p.dm_device_req, cycles=8)
    assert int(p.dm_device_addr.value) == 0x800, "dm_top slave address mismatch"
    assert int(p.dm_device_we.value) == 0, "instruction fetch must be a debug-memory read"

    await _wait_for_signal(dut.clk_i, p.instr_rvalid, cycles=8)

    assert int(p.instr_rvalid.value) == 1, "debug-memory read did not produce a response"
    assert int(p.instr_rdata.value) == DM_HALT_ENTRY_INSN, (
        f"unexpected halt-entry instruction 0x{int(p.instr_rdata.value):08x}"
    )

    await RisingEdge(dut.clk_i)
    dut.dbg_force_core_req.value = 0
    dut.dbg_force_sba_req.value = 0


@cocotb.test()
async def sba_writes_and_reads_ram_while_core_is_in_ndmreset(dut):
    await _reset(dut)
    p = _platform(dut)

    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    dut.dbg_sba_addr.value = RAM_BASE
    dut.dbg_sba_be.value = 0xF

    for _ in range(8):
        await RisingEdge(dut.clk_i)
    await ReadOnly()
    assert int(p.core_rst_ni.value) == 0, "core reset was not asserted by ndmreset"
    assert int(p.instr_req.value) == 0, "core instruction traffic active during ndmreset"
    assert int(p.data_req.value) == 0, "core data traffic active during ndmreset"

    await RisingEdge(dut.clk_i)
    dut.dbg_sba_we.value = 1
    dut.dbg_sba_wdata.value = 0xA5A5_1234
    dut.dbg_sba_req.value = 1
    await _wait_for_signal(dut.clk_i, p.sba_gnt)
    await RisingEdge(dut.clk_i)
    dut.dbg_sba_req.value = 0
    await _wait_for_signal(dut.clk_i, p.sba_r_valid)
    assert int(p.sba_r_err.value) == 0, "SBA RAM write returned an error"

    await RisingEdge(dut.clk_i)
    dut.dbg_sba_we.value = 0
    dut.dbg_sba_req.value = 1
    await _wait_for_signal(dut.clk_i, p.sba_gnt)
    await RisingEdge(dut.clk_i)
    dut.dbg_sba_req.value = 0
    await _wait_for_signal(dut.clk_i, p.sba_r_valid)
    assert int(p.sba_r_err.value) == 0, "SBA RAM read returned an error"
    assert int(p.sba_r_rdata.value) == 0xA5A5_1234, (
        f"SBA RAM readback mismatch: 0x{int(p.sba_r_rdata.value):08x}"
    )

    await RisingEdge(dut.clk_i)
    dut.dbg_force_sba_req.value = 0
    dut.dbg_force_ndmreset.value = 0


DMA_BASE = 0x0100_0000
DMA_REG_CONF = DMA_BASE + 0x00
DMA_REG_NEXT_ID_0 = DMA_BASE + 0x44
DMA_REG_DONE_ID_0 = DMA_BASE + 0x84
DMA_REG_DST_ADDR = DMA_BASE + 0xD0
DMA_REG_SRC_ADDR = DMA_BASE + 0xD8
DMA_REG_LENGTH = DMA_BASE + 0xE0
DMA_REG_IRQ_STATUS = DMA_BASE + 0xF00
DMA_ERROR = 2


async def _sba_access(dut, addr, *, we=False, wdata=0, be=0xF):
    """Run one forced SBA access to a 32-bit register.

    The SBA port is 64 bits wide, so the byte enables and the data move to the
    upper half when address bit 2 is set. Returns (error, read data).
    """
    p = _platform(dut)
    shift = 4 if addr & 0x4 else 0
    await RisingEdge(dut.clk_i)
    dut.dbg_sba_addr.value = addr
    dut.dbg_sba_we.value = int(we)
    dut.dbg_sba_be.value = be << shift
    dut.dbg_sba_wdata.value = wdata << (8 * shift)
    dut.dbg_sba_req.value = 1
    # The idle bridge grants combinationally. Waiting for the next edge to
    # start sampling misses that grant and launches NEXT_ID a second time.
    await ReadOnly()
    if not p.sba_gnt.value:
        await _wait_for_signal(dut.clk_i, p.sba_gnt)
    await RisingEdge(dut.clk_i)
    dut.dbg_sba_req.value = 0
    await _wait_for_signal(dut.clk_i, p.sba_r_valid, cycles=64)
    rdata = (int(p.sba_r_rdata.value) >> (8 * shift)) & 0xFFFF_FFFF
    return int(p.sba_r_err.value), rdata


async def _sba_read(dut, addr):
    err, rdata = await _sba_access(dut, addr)
    assert err == 0, f"SBA read of 0x{addr:08x} returned an error"
    return rdata


@cocotb.test()
async def plic_rejects_partial_writes(dut: HierarchyObject) -> None:
    """A narrow AXI write must reach SBA as an error and preserve the enable bits."""
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_i)

    plic_enable = 0x0C00_2000
    err, _ = await _sba_access(dut, plic_enable, we=True, wdata=0x6)
    assert err == 0
    for be in (0x2, 0x3):
        err, _ = await _sba_access(dut, plic_enable, we=True, wdata=0, be=be)
        assert await _sba_read(dut, plic_enable) == 0x6, f"enable changed with be={be:#x}"
        assert err == 1, f"partial write accepted with be={be:#x}"


@cocotb.test()
async def idma_csr_writes_honour_byte_strobes(dut):
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_i)

    # The engine's registers take whole-word writes only: a one-byte write
    # must be rejected with an error and leave the register as it was.
    err, _ = await _sba_access(dut, DMA_REG_DST_ADDR, we=True, wdata=RAM_BASE + 0x1000)
    assert err == 0, "full-word write to DST_ADDR returned an error"
    err, _ = await _sba_access(dut, DMA_REG_DST_ADDR, we=True, wdata=0x55, be=0x1)
    assert err == 1, "one-byte write to DST_ADDR was not rejected"
    rdata = await _sba_read(dut, DMA_REG_DST_ADDR)
    assert rdata == RAM_BASE + 0x1000, f"one-byte write changed DST_ADDR to 0x{rdata:08x}"

    # Run one copy so the completion flag is set.
    for addr, value in (
        (DMA_REG_SRC_ADDR, RAM_BASE),
        (DMA_REG_LENGTH, 8),
        (DMA_REG_CONF, 0),
    ):
        err, _ = await _sba_access(dut, addr, we=True, wdata=value)
        assert err == 0, f"write to 0x{addr:08x} returned an error"
    transfer_id = await _sba_read(dut, DMA_REG_NEXT_ID_0)
    for _ in range(50):
        if await _sba_read(dut, DMA_REG_DONE_ID_0) == transfer_id:
            break
    else:
        raise AssertionError("iDMA copy did not complete")
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 1, "completion flag not set"

    # Bit 0 lives in byte 0: a write that does not strobe byte 0 must not
    # clear the flag, whatever the data says. Three byte enables are not a
    # legal access size, so the bridge sends this as a 64-bit write. The
    # upper word with no strobes must not access the adjacent unmapped register.
    err, _ = await _sba_access(dut, DMA_REG_IRQ_STATUS, we=True, wdata=0x0001_0001, be=0xE)
    assert not err
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 1, "flag cleared without strobe on byte 0"

    err, _ = await _sba_access(dut, DMA_REG_IRQ_STATUS, we=True, wdata=0x1, be=0x1)
    assert err == 0, "write to IRQ_STATUS returned an error"
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 0, "flag not cleared by a write of 1"

    await RisingEdge(dut.clk_i)
    dut.dbg_force_sba_req.value = 0
    dut.dbg_force_ndmreset.value = 0


@cocotb.test()
async def idma_rejects_invalid_ranges_before_copying(dut: HierarchyObject) -> None:
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_i)

    async def write(addr: int, value: int) -> None:
        err, _ = await _sba_access(dut, addr, we=True, wdata=value)
        assert not err, f"write to 0x{addr:08x} failed"

    async def launch(src: int, dst: int, size: int) -> int:
        await write(DMA_REG_SRC_ADDR, src)
        await write(DMA_REG_DST_ADDR, dst)
        await write(DMA_REG_LENGTH, size)
        return await _sba_read(dut, DMA_REG_NEXT_ID_0)

    async def watch_dma_ports() -> None:
        # SRAM ports 3 and 4 carry the DMA read and write requests.
        while True:
            await RisingEdge(dut.clk_i)
            assert int(_platform(dut).mem_init_req.value) & 0b11000 == 0

    end = RAM_BASE + 4 * int(dut.i_soc_top.RamWords.value)
    dst = RAM_BASE + 0x100
    await write(RAM_BASE, 0x12345678)
    await write(dst, 0xDEADBEEF)
    await write(end - 8, 0x87654321)
    done = await _sba_read(dut, DMA_REG_DONE_ID_0)
    monitor = cocotb.start_soon(watch_dma_ports())
    for src, dest, length in (
        (end, dst, 4),
        (RAM_BASE, end, 4),
        (RAM_BASE - 1, dst, 4),
        (RAM_BASE, RAM_BASE - 1, 4),
        (end - 8, dst, 9),
        (RAM_BASE, end - 8, 9),
        (RAM_BASE, dst, 0xFFFFFFFF),
        (RAM_BASE, dst, 0),
    ):
        assert await launch(src, dest, length) == 0
        assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR
        assert await _sba_read(dut, DMA_REG_DONE_ID_0) == done
        assert await _sba_read(dut, dst) == 0xDEADBEEF
        assert await _sba_read(dut, end - 8) == 0x87654321
        await write(DMA_REG_IRQ_STATUS, DMA_ERROR)
        assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 0

    # No rows in either dimension.
    await write(DMA_REG_CONF, 2 << 10)
    assert await launch(RAM_BASE, dst, 8) == 0
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR
    await write(DMA_REG_IRQ_STATUS, DMA_ERROR)

    # Reject the entire copy if either row is outside RAM, even when the
    # other row is valid. Then retry with a range ending exactly at end.
    await write(DMA_REG_CONF, 1 << 10)
    await write(DMA_BASE + 0xF8, 2)  # REPS_2
    await write(DMA_BASE + 0xE8, 8)  # DST_STRIDE_2
    # The last stride would alias RAM if the second row were truncated to 32 bits.
    for src, stride in ((RAM_BASE - 8, 8), (RAM_BASE + 8, 0xFFFF_FFF8), (end - 8, 8)):
        await write(DMA_BASE + 0xF0, stride)  # SRC_STRIDE_2
        await write(DMA_REG_IRQ_STATUS, DMA_ERROR)
        assert await launch(src, dst, 8) == 0
        assert await _sba_read(dut, dst) == 0xDEADBEEF
        assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR
        assert await _sba_read(dut, DMA_REG_DONE_ID_0) == done
    monitor.cancel()
    await write(end - 16, 0xABCDEF01)
    assert await launch(end - 16, dst, 8) == done + 1
    for _ in range(50):
        if await _sba_read(dut, DMA_REG_DONE_ID_0) == done + 1:
            break
    else:
        raise AssertionError("valid transfer after rejection did not retire")
    assert await _sba_read(dut, dst) == 0xABCDEF01
    assert await _sba_read(dut, dst + 8) == 0x87654321
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR | 1
    await _sba_access(dut, DMA_REG_IRQ_STATUS, we=True, wdata=DMA_ERROR, be=0xE)
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR | 1
    await write(DMA_REG_IRQ_STATUS, 1)
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == DMA_ERROR
    await write(DMA_REG_IRQ_STATUS, DMA_ERROR)
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 0


@cocotb.test()
async def sba_word_lanes(dut: HierarchyObject) -> None:
    """The two words in one 64-bit RAM beat must keep independent data."""
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for offset, word in ((0, 0x12345678), (4, 0xABCDEF01)):
        err, _ = await _sba_access(dut, RAM_BASE + offset, we=True, wdata=word)
        assert not err
    assert await _sba_read(dut, RAM_BASE) == 0x12345678
    assert await _sba_read(dut, RAM_BASE + 4) == 0xABCDEF01


@cocotb.test()
async def side_effect_reads_require_a_word(dut: HierarchyObject) -> None:
    """A byte/halfword read must neither launch a DMA nor claim its interrupt."""
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for addr, value in (
        (0x0C00_0008, 1),  # source 2 priority
        (0x0C00_2000, 4),  # source 2 enable
        (DMA_REG_SRC_ADDR, RAM_BASE),
        (DMA_REG_DST_ADDR, RAM_BASE + 0x100),
        (DMA_REG_LENGTH, 8),
        (DMA_REG_CONF, 0),
    ):
        err, _ = await _sba_access(dut, addr, we=True, wdata=value)
        assert not err

    async def reject_narrow(addr: int) -> None:
        for be in (1, 2, 4, 8, 3, 12):
            err, _ = await _sba_access(dut, addr, be=be)
            assert err, f"read at {addr:#x} with be={be:#x} succeeded"
        # A doubleword read of the preceding register also spans this word.
        err, _ = await _sba_access(dut, addr - 4, be=0xFF)
        assert err

    done = await _sba_read(dut, DMA_REG_DONE_ID_0)
    await reject_narrow(DMA_REG_NEXT_ID_0)
    await reject_narrow(DMA_REG_NEXT_ID_0 + 0x200)  # same nine-bit frontend decode
    assert await _sba_read(dut, DMA_REG_DONE_ID_0) == done
    assert await _sba_read(dut, DMA_REG_IRQ_STATUS) == 0
    assert await _sba_read(dut, DMA_REG_NEXT_ID_0) == done + 1
    for _ in range(50):
        if await _sba_read(dut, 0x0C00_1000) == 4:
            break
    else:
        raise AssertionError("DMA interrupt did not pend")
    await reject_narrow(0x0C20_0004)
    assert await _sba_read(dut, 0x0C20_0004) == 2


@cocotb.test()
async def empty_write_skips_both_words(dut: HierarchyObject) -> None:
    """All-zero SBA strobes produce a full-width AXI beat with no active lanes."""
    await _reset(dut)
    dut.dbg_force_ndmreset.value = 1
    dut.dbg_force_sba_req.value = 1
    for addr in (0x0200_0000, DMA_REG_DST_ADDR):
        before = await _sba_read(dut, addr)
        err, _ = await _sba_access(dut, addr, we=True, wdata=0xFFFFFFFF, be=0)
        assert not err
        assert await _sba_read(dut, addr) == before
