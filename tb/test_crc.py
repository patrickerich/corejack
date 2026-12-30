"""cocotb regression for soc_crc.

A model of the memory answers the reads in order, after a delay and with
back-pressure that each test chooses. Every run checks that exactly the words of
the buffer are read, once each. Expected CRCs come from Python's zlib, register
behavior from rdl/platform/crc.rdl. soc_axi_protocol_checker in crc_dut watches
the bus.
"""

import random
import zlib
from collections import deque

import cocotb
from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

SRC, LENGTH, CRC, CTRL, STATUS, INTR_STATE, INTR_ENABLE = range(0x00, 0x1C, 4)
DONE, ERROR = 1, 2

RAM_BASE = 0x8000_0000
RAM_BYTES = 8192
MAX_WAIT = 20
MAX_OUTSTANDING = 8


class Memory:
    """Answers reads in order. Bytes outside the RAM and in bad_words give an error."""

    def __init__(self, dut: HierarchyObject) -> None:
        self.dut = dut
        self.data = random.randbytes(RAM_BYTES)
        self.delay = (3, 3)  # cycles from request to response, minimum and maximum
        self.ar_ready = 1.0  # probabilities, per cycle
        self.r_valid = 1.0
        self.clear()

    def clear(self) -> None:
        """Forget the reads. Only between runs, or in reset."""
        self.bad_words: set[int] = set()
        self.reads: list[int] = []
        self.pending: deque[tuple[int, int]] = deque()
        self.max_pending = 0
        self.start_irqs: list[bool] = []  # irq_o in the cycle of each write to ctrl

    def randomize(self) -> None:
        """Pick a timing: from as fast as possible to slow and irregular."""
        low = random.randint(1, 12)
        self.delay = (low, low + random.choice((0, 0, 3, 20)))
        self.ar_ready = random.choice((1.0, 0.8, 0.3))
        self.r_valid = random.choice((1.0, 0.8, 0.3))

    def word(self, addr: int) -> tuple[int, int]:
        """The data and the error flag of a read."""
        offset = addr - RAM_BASE
        if addr in self.bad_words or not 0 <= offset <= RAM_BYTES - 8:
            return random.getrandbits(64), 1
        return int.from_bytes(self.data[offset : offset + 8], "little"), 0

    async def run(self) -> None:
        dut = self.dut
        cycle = 0
        offered = False  # a response that was not accepted has to stay
        irq = False
        while True:
            await FallingEdge(dut.clk_i)
            cycle += 1
            dut.ar_ready_i.value = int(random.random() < self.ar_ready)
            if not offered:
                offered = (
                    bool(self.pending)
                    and self.pending[0][1] <= cycle
                    and random.random() < self.r_valid
                )
                data, error = self.word(self.pending[0][0]) if offered else (0, 0)
                dut.r_valid_i.value = int(offered)
                dut.r_data_i.value = data
                dut.r_error_i.value = error
            await ReadOnly()
            if not dut.rst_ni.value:
                offered = irq = False
                self.pending.clear()
                continue
            assert irq or not (dut.irq_o.value and self.pending), "ended with reads in flight"
            irq = bool(dut.irq_o.value)
            if dut.psel_i.value and dut.penable_i.value and int(dut.paddr_i.value) == CTRL:
                self.start_irqs.append(bool(dut.irq_o.value))
            if offered and dut.r_ready_o.value:
                offered = False
                self.pending.popleft()
            if dut.ar_valid_o.value and dut.ar_ready_i.value:
                addr = int(dut.ar_addr_o.value)
                self.reads.append(addr)
                self.pending.append((addr, cycle + random.randint(*self.delay)))
                self.max_pending = max(self.max_pending, len(self.pending))


async def cycles(dut: HierarchyObject, count: int) -> None:
    for _ in range(count):
        await RisingEdge(dut.clk_i)


async def pulse_reset(dut: HierarchyObject) -> None:
    dut.rst_ni.value = 0
    await cycles(dut, 3)
    dut.rst_ni.value = 1
    await cycles(dut, 1)


async def reset_dut(dut: HierarchyObject) -> Memory:
    """Start the clock, idle the bus, reset the DUT and connect a memory."""
    cocotb.start_soon(Clock(dut.clk_i, 10, unit="ns").start())
    dut.psel_i.value = 0
    dut.penable_i.value = 0
    dut.pwrite_i.value = 0
    dut.paddr_i.value = 0
    dut.pwdata_i.value = 0
    dut.pstrb_i.value = 0
    dut.ar_ready_i.value = 0
    dut.r_valid_i.value = 0
    dut.r_data_i.value = 0
    dut.r_error_i.value = 0
    await pulse_reset(dut)
    memory = Memory(dut)
    cocotb.start_soon(memory.run())
    return memory


async def transfer(
    dut: HierarchyObject, addr: int, *, data: int = 0, strb: int = 0, write: bool = False
) -> tuple[int, bool]:
    """Run one APB transfer from a rising edge. Returns the read data and PSLVERR."""
    dut.psel_i.value = 1
    dut.penable_i.value = 0
    dut.pwrite_i.value = int(write)
    dut.paddr_i.value = addr
    dut.pwdata_i.value = data
    dut.pstrb_i.value = strb
    await RisingEdge(dut.clk_i)
    dut.penable_i.value = 1
    for _ in range(MAX_WAIT):
        await FallingEdge(dut.clk_i)
        await ReadOnly()
        ready = bool(dut.pready_o.value)
        result = (int(dut.prdata_o.value), bool(dut.pslverr_o.value))
        await RisingEdge(dut.clk_i)
        if ready:
            dut.psel_i.value = 0
            dut.penable_i.value = 0
            return result
    raise AssertionError(f"no PREADY for {addr:#x} within {MAX_WAIT} cycles")


async def write(dut: HierarchyObject, addr: int, data: int, strb: int = 0xF) -> None:
    _, error = await transfer(dut, addr, data=data, strb=strb, write=True)
    assert not error, f"write to {addr:#x} returned an error"


async def read(dut: HierarchyObject, addr: int) -> int:
    data, error = await transfer(dut, addr)
    assert not error, f"read of {addr:#x} returned an error"
    return data


async def start(dut: HierarchyObject, src: int, length: int) -> None:
    await write(dut, SRC, src)
    await write(dut, LENGTH, length)
    await write(dut, CTRL, 1)


async def finish(dut: HierarchyObject, limit: int = 100_000) -> int:
    """Wait for the end of a run through irq_o. Returns intr_state and clears it."""
    for _ in range(limit):
        await FallingEdge(dut.clk_i)
        if dut.irq_o.value:
            break
    else:
        raise AssertionError(f"the run did not end within {limit} cycles")
    await RisingEdge(dut.clk_i)
    assert await read(dut, STATUS) == 0, "still busy after the interrupt"
    state = await read(dut, INTR_STATE)
    await write(dut, INTR_STATE, state)
    return state


def words(src: int, length: int) -> list[int]:
    """The addresses a run has to read, in order."""
    return list(range(src & ~7, src + length, 8)) if length else []


async def check_run(
    dut: HierarchyObject, memory: Memory, offset: int, length: int, crc: int
) -> int:
    """Run over part of the RAM and check the result. Returns the new CRC."""
    memory.clear()
    await start(dut, RAM_BASE + offset, length)
    state = await finish(dut)
    what = f"offset {offset}, length {length}"
    assert state == DONE, f"{what}: intr_state {state:#x}"
    expected = zlib.crc32(memory.data[offset : offset + length], crc)
    got = await read(dut, CRC)
    assert got == expected, f"{what}: CRC {got:#010x}, expected {expected:#010x}"
    assert memory.reads == words(RAM_BASE + offset, length), f"{what}: wrong reads"
    assert memory.max_pending <= MAX_OUTSTANDING, f"{what}: {memory.max_pending} reads in flight"
    return expected


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def registers(dut: HierarchyObject) -> None:
    """Reset values, byte strobes, read-only bits and an error for unused offsets."""
    await reset_dut(dut)
    for addr in (SRC, LENGTH, CRC, CTRL, STATUS, INTR_STATE, INTR_ENABLE):
        assert await read(dut, addr) == 0, f"reset value of {addr:#x}"
    for addr in (SRC, LENGTH, CRC):
        await write(dut, addr, 0x1234_5678)
        await write(dut, addr, 0xAABB_CCDD, strb=0b0101)
        assert await read(dut, addr) == 0x12BB_56DD
    await write(dut, INTR_ENABLE, 0xFFFF_FFFF)
    assert await read(dut, INTR_ENABLE) == DONE | ERROR
    await write(dut, STATUS, 1)
    await write(dut, INTR_STATE, 0xFFFF_FFFF)
    assert await read(dut, STATUS) == 0
    assert await read(dut, INTR_STATE) == 0
    for addr in (0x1C, 0x100, 0xFFC):
        _, error = await transfer(dut, addr)
        assert error, f"read of unused offset {addr:#x} gave no error"


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def check_value(dut: HierarchyObject) -> None:
    """The published check value: the CRC of "123456789" is 0xCBF43926."""
    memory = await reset_dut(dut)
    memory.data = b"123456789" + memory.data[9:]
    await write(dut, INTR_ENABLE, DONE)
    await start(dut, RAM_BASE, 9)
    assert await finish(dut) == DONE
    assert await read(dut, CRC) == 0xCBF4_3926


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def every_alignment(dut: HierarchyObject) -> None:
    """Every start and end position within a word, for buffers of up to four words."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    for offset in range(8):
        for length in range(26):
            memory.randomize()
            await write(dut, CRC, 0)
            await check_run(dut, memory, offset, length, 0)


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def random_buffers(dut: HierarchyObject) -> None:
    """Random buffers and memory timing. Some continue the CRC of the previous one."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    crc = 0
    for _ in range(150):
        memory.randomize()
        if random.random() < 0.5:
            crc = 0
            await write(dut, CRC, 0)
        length = random.choice((random.randint(0, 40), random.randint(0, 800)))
        crc = await check_run(dut, memory, random.randint(0, RAM_BYTES - length), length, crc)


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def buffer_in_pieces(dut: HierarchyObject) -> None:
    """A buffer split at random places gives the CRC of the whole buffer."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    for _ in range(5):
        await write(dut, CRC, 0)
        cuts = sorted(random.sample(range(1, 1000), 6))
        crc = 0
        for begin, end in zip([0, *cuts], [*cuts, 1000], strict=True):
            crc = await check_run(dut, memory, begin, end - begin, crc)
        assert crc == zlib.crc32(memory.data[:1000])


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def empty_buffer(dut: HierarchyObject) -> None:
    """Length 0 ends at once, reads nothing and keeps the CRC."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    await write(dut, CRC, 0x1234_5678)
    for src in (RAM_BASE, RAM_BASE + 5, 0):
        await start(dut, src, 0)
        assert await finish(dut, limit=5) == DONE
    assert await read(dut, CRC) == 0x1234_5678
    assert memory.reads == []


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def read_errors(dut: HierarchyObject) -> None:
    """A read error ends the run with error and no done, after the reads in flight."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    for _ in range(60):
        memory.clear()
        memory.randomize()
        offset, length = random.randint(0, 100), random.randint(1, 600)
        expected = words(RAM_BASE + offset, length)
        bad = random.randrange(len(expected))
        memory.bad_words = {expected[bad]}
        await start(dut, RAM_BASE + offset, length)
        state = await finish(dut)
        assert state == ERROR, f"intr_state {state:#x}"
        count = len(memory.reads)
        assert memory.reads == expected[:count], "wrong reads"
        # Reads that were in flight, and two before the error is registered.
        assert bad < count <= bad + MAX_OUTSTANDING + 2, f"{count} reads, error in word {bad}"
        # The next run is not affected.
        await write(dut, CRC, 0)
        await check_run(dut, memory, offset, length, 0)


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def extreme_addresses(dut: HierarchyObject) -> None:
    """The largest length and address start at the right word instead of overflowing."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    for src, length in ((RAM_BASE + 7, 0xFFFF_FFFF), (0xFFFF_FFFF, 0xFFFF_FFFF), (0xFFFF_FFFF, 1)):
        memory.clear()
        memory.bad_words = {src & ~7}
        await start(dut, src, length)
        assert await finish(dut) == ERROR
        assert memory.reads[0] == src & ~7
        assert (len(memory.reads) > 1) == (length > 1)


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def writes_while_busy(dut: HierarchyObject) -> None:
    """While busy, a second start and new src, length and crc values are ignored."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    memory.ar_ready = 0.2
    await write(dut, CRC, 0)
    await start(dut, RAM_BASE + 3, 500)
    assert await read(dut, STATUS) == 1
    for _ in range(3):
        await write(dut, SRC, RAM_BASE)
        await write(dut, LENGTH, 1)
        await write(dut, CRC, 0)
        await write(dut, CTRL, 1)
    assert await read(dut, STATUS) == 1, "run too short for this test"
    assert await finish(dut) == DONE
    assert await read(dut, SRC) == RAM_BASE + 3
    assert await read(dut, LENGTH) == 500
    assert await read(dut, CRC) == zlib.crc32(memory.data[3:503])
    assert memory.reads == words(RAM_BASE + 3, 500)


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def start_at_the_end(dut: HierarchyObject) -> None:
    """A start up to the last cycle of a run is ignored, the next one starts a new run."""
    memory = await reset_dut(dut)
    await write(dut, INTR_ENABLE, DONE | ERROR)
    sides = set()
    for wait in range(30):
        memory.clear()
        await write(dut, CRC, 0)
        await start(dut, RAM_BASE, 64)
        await cycles(dut, wait)
        await write(dut, CTRL, 1)
        # The interrupt rises when busy falls, and nothing has cleared it yet.
        _, ended = memory.start_irqs
        sides.add(ended)
        await cycles(dut, 60)
        assert await read(dut, STATUS) == 0
        await write(dut, INTR_STATE, DONE | ERROR)
        runs = 2 if ended else 1
        assert memory.reads == words(RAM_BASE, 64) * runs, f"wait {wait}: wrong reads"
        assert await read(dut, CRC) == zlib.crc32(memory.data[:64] * runs), f"wait {wait}"
    assert sides == {False, True}, "the starts did not reach both sides of the end"


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def interrupt(dut: HierarchyObject) -> None:
    """Each flag raises irq_o only when enabled and stays set until software clears it."""
    memory = await reset_dut(dut)
    for bad, flag in ((set(), DONE), ({RAM_BASE}, ERROR)):
        for enable in range(4):
            memory.clear()
            memory.bad_words = bad
            await write(dut, INTR_ENABLE, enable)
            await start(dut, RAM_BASE, 64)
            await cycles(dut, 60)
            assert await read(dut, INTR_STATE) == flag
            assert int(dut.irq_o.value) == int(bool(enable & flag))
            await write(dut, INTR_STATE, flag ^ (DONE | ERROR))
            assert await read(dut, INTR_STATE) == flag, "cleared by the other flag's bit"
            await write(dut, INTR_STATE, flag)
            await cycles(dut, 2)
            assert await read(dut, INTR_STATE) == 0
            assert int(dut.irq_o.value) == 0


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def reset_while_busy(dut: HierarchyObject) -> None:
    """A reset during a run stops it, and the next run is correct."""
    memory = await reset_dut(dut)
    for _ in range(20):
        memory.randomize()
        await start(dut, RAM_BASE + 1, 700)
        await cycles(dut, random.randint(0, 60))
        await pulse_reset(dut)
        assert await read(dut, STATUS) == 0
        assert await read(dut, INTR_STATE) == 0
        await write(dut, INTR_ENABLE, DONE | ERROR)
        await check_run(dut, memory, random.randint(0, 50), 100, 0)


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def throughput(dut: HierarchyObject) -> None:
    """One 64-bit word per cycle if the answers take less than MAX_OUTSTANDING cycles."""
    memory = await reset_dut(dut)
    memory.delay = (MAX_OUTSTANDING - 1, MAX_OUTSTANDING - 1)
    await write(dut, INTR_ENABLE, DONE)
    await start(dut, RAM_BASE, 2048)
    count = 0
    while not dut.irq_o.value:
        await FallingEdge(dut.clk_i)
        count += 1
    cocotb.log.info(f"2048 bytes in {count} cycles, {memory.max_pending} reads in flight")
    assert count <= 2048 // 8 + 15
    assert await read(dut, CRC) == zlib.crc32(memory.data[:2048])
