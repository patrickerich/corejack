"""cocotb regression for soc_spi.

An SPI device model watches the pins once per clock cycle, keeps every bit it
receives and answers with random bits. It holds each answer only from half a
clock cycle before the sampling edge to half a clock cycle after it, so a
controller that samples MISO at any other moment fails.

Expected values come from rdl/platform/spi.rdl. `make spi-sim` runs the tests
for several numbers of chip selects.
"""

import random
from collections.abc import Callable
from dataclasses import dataclass

import cocotb
from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

SCKDIV = 0x00
SCKMODE = 0x04
CSID = 0x10
CSDEF = 0x14
CSMODE = 0x18
DELAY0 = 0x28
DELAY1 = 0x2C
FMT = 0x40
TXDATA = 0x48
RXDATA = 0x4C
TXMARK = 0x50
RXMARK = 0x54
FCTRL = 0x60
IE = 0x70
IP = 0x74

AUTO, HOLD, OFF = 0, 2, 3
FLAG = 1 << 31  # txdata.full and rxdata.empty
TXWM, RXWM = 1, 2
FIFO_DEPTH = 8
MAX_WAIT = 20


@dataclass
class Config:
    """Settings of the controller, with small values that keep the tests short."""

    pol: int = 0
    pha: int = 0
    div: int = 1
    lsb_first: int = 0
    discard: int = 0
    length: int = 8
    csmode: int = AUTO
    csid: int = 0
    cssck: int = 1
    sckcs: int = 1
    intercs: int = 1
    interxfr: int = 0

    @property
    def half(self) -> int:
        """Clock cycles in half an SCK period."""
        return self.div + 1

    @property
    def fmt(self) -> int:
        return self.length << 16 | self.discard << 3 | self.lsb_first << 2

    def to_bits(self, data: int) -> list[int]:
        """The bits of a frame in the order they are on the wire."""
        order = range(self.length) if self.lsb_first else range(7, 7 - self.length, -1)
        return [data >> bit & 1 for bit in order]

    def from_bits(self, bits: list[int]) -> int:
        """The rxdata value of a received frame."""
        order = range(self.length) if self.lsb_first else range(7, 7 - self.length, -1)
        return sum(value << bit for value, bit in zip(bits, order, strict=True))


class Device:
    """SPI device. It follows SCK whether or not a chip select is asserted."""

    def __init__(self, dut: HierarchyObject) -> None:
        self.dut = dut
        self.pol = 0
        self.pha = 0
        self.delay = 0  # cycles from a shift edge until MISO is valid
        self.cycle = 0
        self.clear()

    def clear(self) -> None:
        """Forget what was recorded."""
        self.received: list[int] = []
        self.sent: list[int] = []
        self.cs_at_sample: list[int] = []
        self.sck_edges: list[int] = []
        self.cs_edges: list[tuple[int, int]] = []

    def follow(self, cfg: Config) -> None:
        """Use a clock mode. Call while SCK is idle and already at its new level."""
        self.pol, self.pha = cfg.pol, cfg.pha
        self.delay = random.choice((0, cfg.half - 1))
        self.clear()
        self.present_at = self.cycle + 1

    async def run(self) -> None:
        dut = self.dut
        bit = random.getrandbits(1)
        self.present_at = 0
        await FallingEdge(dut.clk_i)
        sck, cs, mosi = int(dut.sck_o.value), int(dut.cs_o.value), int(dut.mosi_o.value)
        while True:
            await FallingEdge(dut.clk_i)
            self.cycle += 1
            last_sck, last_cs, last_mosi = sck, cs, mosi
            sck, cs, mosi = int(dut.sck_o.value), int(dut.cs_o.value), int(dut.mosi_o.value)
            if cs != last_cs:
                self.cs_edges.append((self.cycle, cs))
            if sck != last_sck:
                self.sck_edges.append(self.cycle)
                leading = sck != self.pol
                if leading == (self.pha == 0):
                    assert mosi == last_mosi, "MOSI changed at the sampling edge"
                    self.received.append(mosi)
                    self.sent.append(bit)
                    self.cs_at_sample.append(cs)
                    dut.miso_i.value = 1 - bit
                    bit = random.getrandbits(1)
                else:
                    self.present_at = self.cycle + self.delay
            if self.cycle == self.present_at:
                dut.miso_i.value = bit


def cs_mask(dut: HierarchyObject) -> int:
    """The csdef bits of the chip selects this build has."""
    return (1 << len(dut.cs_o)) - 1


async def cycles(dut: HierarchyObject, count: int) -> None:
    for _ in range(count):
        await RisingEdge(dut.clk_i)


async def reset_dut(dut: HierarchyObject) -> Device:
    """Start the clock, idle the bus, reset the DUT and connect a device."""
    cocotb.start_soon(Clock(dut.clk_i, 10, unit="ns").start())
    dut.psel_i.value = 0
    dut.penable_i.value = 0
    dut.pwrite_i.value = 0
    dut.paddr_i.value = 0
    dut.pwdata_i.value = 0
    dut.pstrb_i.value = 0
    dut.miso_i.value = 0
    await pulse_reset(dut)
    device = Device(dut)
    cocotb.start_soon(device.run())
    await cycles(dut, 2)
    return device


async def pulse_reset(dut: HierarchyObject) -> None:
    dut.rst_ni.value = 0
    await cycles(dut, 3)
    dut.rst_ni.value = 1
    await cycles(dut, 1)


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


async def pins(dut: HierarchyObject) -> tuple[int, int, int]:
    """Return sck_o, cs_o and irq_o in the middle of the cycle, then finish it."""
    await FallingEdge(dut.clk_i)
    await ReadOnly()
    values = int(dut.sck_o.value), int(dut.cs_o.value), int(dut.irq_o.value)
    await RisingEdge(dut.clk_i)
    return values


async def configure(dut: HierarchyObject, device: Device, cfg: Config) -> None:
    """Apply a configuration while no frame is waiting or running."""
    await write(dut, CSMODE, OFF)
    await write(dut, DELAY0, cfg.sckcs << 16 | cfg.cssck)
    await write(dut, DELAY1, cfg.interxfr << 16 | cfg.intercs)
    await write(dut, CSID, cfg.csid)
    await write(dut, SCKDIV, cfg.div)
    await write(dut, SCKMODE, cfg.pol << 1 | cfg.pha)
    await write(dut, FMT, cfg.fmt)
    await cycles(dut, 4)
    device.follow(cfg)
    await write(dut, CSMODE, cfg.csmode)


async def wait_until(dut: HierarchyObject, condition: Callable[[], bool], limit: int) -> None:
    for _ in range(limit):
        if condition():
            return
        await RisingEdge(dut.clk_i)
    raise AssertionError(f"condition not met within {limit} cycles")


async def finish(dut: HierarchyObject, device: Device, bits: int, cfg: Config) -> None:
    """Wait for a number of bits, then until a chip select that has to go is released."""
    periods = bits + (bits + 1) * (cfg.cssck + cfg.sckcs + cfg.intercs + cfg.interxfr + 2)
    await wait_until(
        dut, lambda: len(device.received) >= bits, limit=2 * cfg.half * periods + 100
    )
    await cycles(dut, 2 * cfg.half * (cfg.sckcs + cfg.intercs + 1) + 6)
    assert len(device.received) == bits, "more SCK periods than expected"


async def exchange(
    dut: HierarchyObject, device: Device, cfg: Config, frames: list[int]
) -> list[int]:
    """Send up to a FIFO of frames, check MOSI and return what the device answered."""
    assert len(frames) <= FIFO_DEPTH
    start = len(device.received)
    for data in frames:
        await write(dut, TXDATA, data)
    await finish(dut, device, start + len(frames) * cfg.length, cfg)
    assert device.received[start:] == [bit for data in frames for bit in cfg.to_bits(data)]
    sent = device.sent[start:]
    return [
        cfg.from_bits(sent[i : i + cfg.length]) for i in range(0, len(sent), cfg.length)
    ]


async def check_received(dut: HierarchyObject, expected: list[int]) -> None:
    """The receive FIFO holds exactly these frames."""
    for data in expected:
        assert await read(dut, RXDATA) == data
    assert await read(dut, RXDATA) == FLAG


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_reset_values(dut: HierarchyObject) -> None:
    """After reset the chip selects are inactive high, SCK is low and both FIFOs are empty."""
    await reset_dut(dut)
    assert await pins(dut) == (0, cs_mask(dut), 0)
    expected = {
        SCKDIV: 3, SCKMODE: 0, CSID: 0, CSDEF: cs_mask(dut), CSMODE: 0,
        DELAY0: 0x0001_0001, DELAY1: 0x0000_0001, FMT: 0x0008_0000, TXDATA: 0, RXDATA: FLAG,
        TXMARK: 0, RXMARK: 0, FCTRL: 0, IE: 0, IP: 0,
    }
    for addr, value in expected.items():
        assert await read(dut, addr) == value, f"register {addr:#x}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_register_writes(dut: HierarchyObject) -> None:
    """Registers keep what is written to their fields, and only that."""
    num_cs = len(dut.cs_o)
    csid_mask = {1: 0, 2: 1, 3: 3, 4: 3}.get(num_cs, 7)
    await reset_dut(dut)
    masks = {
        SCKDIV: 0xFFF, SCKMODE: 0x3, CSID: csid_mask, CSDEF: cs_mask(dut), CSMODE: 0x3,
        DELAY0: 0x00FF_00FF, DELAY1: 0x00FF_00FF, FMT: 0x000F_000C, TXMARK: 0x7, RXMARK: 0x7,
        FCTRL: 0, IE: 0x3,
    }
    values = {addr: random.getrandbits(32) for addr in masks}
    for addr, value in values.items():
        await write(dut, addr, value)
    for addr, value in values.items():
        assert await read(dut, addr) == value & masks[addr], f"register {addr:#x}"
    for pattern in (0xFFFF_FFFF, 0):
        for addr, mask in masks.items():
            await write(dut, addr, pattern)
            assert await read(dut, addr) == pattern & mask, f"register {addr:#x}"
    # Without the byte that holds the field, a write changes nothing.
    for addr in (CSID, CSDEF, SCKDIV):
        await write(dut, addr, 0xFFFF_FFFF, strb=0xC)
        assert await read(dut, addr) == 0, f"register {addr:#x}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_unmapped_offsets(dut: HierarchyObject) -> None:
    """Offsets without a register return an error, up to the window end."""
    device = await reset_dut(dut)
    for addr in (0x08, 0x0C, 0x1C, 0x44, 0x64, 0x78, 0x80, 0x100, 0x848, 0xFFC):
        _, error = await transfer(dut, addr)
        assert error, f"read of {addr:#x} returned no error"
        _, error = await transfer(dut, addr, data=0xFFFFFFFF, strb=0xF, write=True)
        assert error, f"write to {addr:#x} returned no error"
    assert not device.cs_edges and not device.sck_edges


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(pol=[0, 1], pha=[0, 1], lsb_first=[0, 1])
async def test_modes(dut: HierarchyObject, pol: int, pha: int, lsb_first: int) -> None:
    """Data arrives in both directions in every clock mode, bit order, length and speed."""
    device = await reset_dut(dut)
    for length in range(1, 9):
        cfg = Config(
            pol=pol, pha=pha, lsb_first=lsb_first, length=length,
            div=random.choice((0, 1, 2, 5)), csmode=random.choice((AUTO, HOLD, OFF)),
        )
        await configure(dut, device, cfg)
        frames = [random.getrandbits(8) for _ in range(3)]
        await check_received(dut, await exchange(dut, device, cfg, frames))


@cocotb.test(timeout_time=100, timeout_unit="us")
@cocotb.parametrize(length=[0, 9, 15])
async def test_invalid_length(dut: HierarchyObject, length: int) -> None:
    """A frame length without a meaning acts as 8 bits."""
    device = await reset_dut(dut)
    cfg = Config()
    await configure(dut, device, cfg)
    await write(dut, FMT, length << 16)
    await check_received(dut, await exchange(dut, device, cfg, [0x35, 0xC6]))


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(pol=[0, 1], pha=[0, 1], div=[0, 3])
async def test_auto_timing(dut: HierarchyObject, pol: int, pha: int, div: int) -> None:
    """AUTO mode asserts the chip select for each frame, with the programmed delays."""
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    for cssck, sckcs, intercs in ((1, 1, 1), (3, 2, 5), (0, 4, 1), (2, 0, 3)):
        cfg = Config(pol=pol, pha=pha, div=div, cssck=cssck, sckcs=sckcs, intercs=intercs)
        await configure(dut, device, cfg)
        await exchange(dut, device, cfg, [0xA5, 0x3C])

        half = cfg.half
        times = [cycle for cycle, _ in device.cs_edges]
        assert [level for _, level in device.cs_edges] == [mask & ~1, mask] * 2
        for frame in range(2):
            edges = device.sck_edges[16 * frame : 16 * (frame + 1)]
            asserted, released = times[2 * frame : 2 * frame + 2]
            assert [b - a for a, b in zip(edges, edges[1:])] == [half] * 15
            assert edges[0] - asserted == half * (2 * cssck + 1 - pha)
            assert released - edges[-1] == half * (2 * sckcs + pha)
        # One cycle more: the controller is idle before it takes the next frame.
        assert times[2] - times[1] == half * 2 * intercs + 1


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(csmode=[HOLD, OFF], pha=[0, 1], interxfr=[0, 1, 3])
async def test_frame_gap(dut: HierarchyObject, csmode: int, pha: int, interxfr: int) -> None:
    """In HOLD and OFF mode frames follow each other after interxfr SCK periods."""
    device = await reset_dut(dut)
    cfg = Config(csmode=csmode, pha=pha, div=9, interxfr=interxfr)
    await configure(dut, device, cfg)
    await exchange(dut, device, cfg, [0x5A, 0xF0, 0x81])
    gaps = [b - a for a, b in zip(device.sck_edges, device.sck_edges[1:])]
    frame = [cfg.half] * 15
    between = [cfg.half * (1 + 2 * interxfr)]
    assert gaps == frame + between + frame + between + frame
    if csmode == OFF:
        assert not device.cs_edges
    else:
        assert [level for _, level in device.cs_edges] == [cs_mask(dut) & ~1]


@cocotb.test(timeout_time=100, timeout_unit="us")
@cocotb.parametrize(
    (("addr", "value"), [(CSMODE, OFF), (CSMODE, AUTO), (CSDEF, 0), (SCKMODE, 3)]),
    during_frame=[False, True],
)
async def test_end_of_hold(
    dut: HierarchyObject, addr: int, value: int, during_frame: bool
) -> None:
    """HOLD ends with a change to the chip select settings, never within a frame."""
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    cfg = Config(csmode=HOLD, div=4)
    await configure(dut, device, cfg)
    await write(dut, TXDATA, 0x96)
    if during_frame:
        await wait_until(dut, lambda: len(device.received) == 3, limit=200)
    else:
        await finish(dut, device, 8, cfg)
        await cycles(dut, 200)
    # Repeating the current settings changes nothing.
    await write(dut, CSMODE, HOLD)
    await write(dut, CSID, 0)
    await write(dut, CSDEF, 0xFF)
    assert (await pins(dut))[1] == mask & ~1
    changed = device.cycle
    await write(dut, addr, value)
    await finish(dut, device, 8, cfg)
    assert device.received == cfg.to_bits(0x96)
    if addr == SCKMODE:
        # The clock mode is not one of them. It waits for the end of the HOLD.
        assert len(device.cs_edges) == 1 and (await pins(dut))[0] == 0
        await write(dut, CSMODE, OFF)
        await cycles(dut, 100)
        assert (await pins(dut))[0] == 1
        assert device.sck_edges[-1] > device.cs_edges[-1][0]
        return
    if addr == CSDEF:
        # The new inactive level is the one the pin already has: the next frame inverts it.
        assert (await pins(dut))[1] == 0
        await write(dut, TXDATA, 0x69)
        await finish(dut, device, 16, cfg)
        assert [level & 1 for level in device.cs_at_sample[:8]] == [0] * 8
        assert device.cs_at_sample[8:] == [1] * 8
        return
    released, level = device.cs_edges[-1]
    assert level == mask
    if during_frame:
        assert released - device.sck_edges[-1] == cfg.half * 2 * cfg.sckcs
    else:
        assert 0 < released - changed <= cfg.half * 2 * cfg.sckcs + 5


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_hold_again(dut: HierarchyObject) -> None:
    """A change and its reversal within a frame still release the chip select once."""
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    cfg = Config(csmode=HOLD, div=4)
    await configure(dut, device, cfg)
    await write(dut, TXDATA, 0x11)
    await write(dut, TXDATA, 0x22)
    await wait_until(dut, lambda: len(device.received) == 3, limit=200)
    await write(dut, CSMODE, OFF)
    await write(dut, CSMODE, HOLD)
    await finish(dut, device, 16, cfg)
    assert device.received == cfg.to_bits(0x11) + cfg.to_bits(0x22)
    assert [level for _, level in device.cs_edges] == [mask & ~1, mask, mask & ~1]


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_change_of_chip_select(dut: HierarchyObject) -> None:
    """In HOLD mode another csid releases the old pin before it asserts the new one."""
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    cfg = Config(csmode=HOLD, div=4)
    await configure(dut, device, cfg)
    await exchange(dut, device, cfg, [0x5A])
    await write(dut, CSID, 1)
    await exchange(dut, device, cfg, [0xA5])
    levels = [level for _, level in device.cs_edges]
    if len(dut.cs_o) == 1:
        # csid stays 0, so nothing changed.
        assert levels == [mask & ~1]
    else:
        assert levels == [mask & ~1, mask, mask & ~2]


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_chip_selects(dut: HierarchyObject) -> None:
    """csid selects the pin, csdef gives its inactive level, an ID without a pin does nothing."""
    num_cs = len(dut.cs_o)
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    for csdef in (mask, 0, random.getrandbits(num_cs)):
        await write(dut, CSDEF, csdef)
        await cycles(dut, 2)
        assert (await pins(dut))[1] == csdef
        for csid in range(8):
            cfg = Config(csid=csid)
            await configure(dut, device, cfg)
            selected = await read(dut, CSID)
            expected = csdef ^ (1 << selected if selected < num_cs else 0)
            await exchange(dut, device, cfg, [random.getrandbits(8)])
            assert device.cs_at_sample == [expected] * 8, f"csid {csid}"
            assert (await pins(dut))[1] == csdef


@cocotb.test(timeout_time=100, timeout_unit="us")
@cocotb.parametrize(csmode=[AUTO, HOLD, OFF])
async def test_fifo_limits(dut: HierarchyObject, csmode: int) -> None:
    """Writes to a full transmit FIFO and frames for a full receive FIFO are lost."""
    device = await reset_dut(dut)
    cfg = Config(csmode=csmode, div=20)
    await configure(dut, device, cfg)
    # The first frame leaves the FIFO at once.
    frames = [random.getrandbits(8) for _ in range(FIFO_DEPTH + 1)]
    for index, data in enumerate(frames):
        assert await read(dut, TXDATA) == 0, f"full with {index} frames"
        await write(dut, TXDATA, data)
        await cycles(dut, 60 if index == 0 else 0)
    assert await read(dut, TXDATA) == FLAG
    await write(dut, TXDATA, 0xEE)
    await finish(dut, device, 8 * len(frames), cfg)
    assert device.received == [bit for data in frames for bit in cfg.to_bits(data)]
    answers = [cfg.from_bits(device.sent[i : i + 8]) for i in range(0, 8 * FIFO_DEPTH, 8)]
    await check_received(dut, answers)
    assert await read(dut, TXDATA) == 0


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_txdata_strobe(dut: HierarchyObject) -> None:
    """Only a write that includes the data byte sends a frame."""
    device = await reset_dut(dut)
    cfg = Config()
    await configure(dut, device, cfg)
    await write(dut, TXDATA, 0x12345678, strb=0xE)
    await cycles(dut, 100)
    assert not device.received
    await write(dut, TXDATA, 0x12345678, strb=0x1)
    await finish(dut, device, 8, cfg)
    assert device.received == cfg.to_bits(0x78)


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_watermarks(dut: HierarchyObject) -> None:
    """ip follows the FIFO levels, and ie decides which of its bits interrupt."""
    device = await reset_dut(dut)
    cfg = Config(div=50, cssck=20)
    await configure(dut, device, cfg)
    # The first frame waits for its chip select delay while the FIFO fills up.
    for level in range(FIFO_DEPTH + 1):
        for mark in range(8):
            await write(dut, TXMARK, mark)
            assert await read(dut, IP) == (TXWM if level < mark else 0), f"{level} {mark}"
        if level < FIFO_DEPTH:
            await write(dut, TXDATA, level)
    assert not device.received

    await write(dut, TXMARK, 0)
    await write(dut, SCKDIV, 0)
    cfg.div = 50
    await finish(dut, device, 8 * FIFO_DEPTH, cfg)
    for level in range(FIFO_DEPTH, -1, -1):
        for mark in range(8):
            await write(dut, RXMARK, mark)
            assert await read(dut, IP) == (RXWM if level > mark else 0), f"{level} {mark}"
        if level:
            assert not await read(dut, RXDATA) & FLAG

    await write(dut, RXMARK, 0)
    for txwm, rxwm in ((0, 0), (1, 0), (0, 1), (1, 1)):
        await write(dut, TXMARK, txwm)
        if rxwm:
            await write(dut, TXDATA, 0)
            await finish(dut, device, len(device.received) + 8, cfg)
        for enable in range(4):
            await write(dut, IE, enable)
            pending = txwm * TXWM | rxwm * RXWM
            assert await read(dut, IP) == pending
            assert (await pins(dut))[2] == int(bool(pending & enable))
        await read(dut, RXDATA)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_discard(dut: HierarchyObject) -> None:
    """With fmt.dir set the frame is sent, but nothing is received."""
    device = await reset_dut(dut)
    cfg = Config(discard=1)
    await configure(dut, device, cfg)
    await exchange(dut, device, cfg, [1, 2, 3])
    await check_received(dut, [])
    await write(dut, FMT, Config().fmt)
    await check_received(dut, await exchange(dut, device, cfg, [4]))


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_change_during_frame(dut: HierarchyObject) -> None:
    """A frame keeps the speed and format it started with; the next one uses the new ones."""
    device = await reset_dut(dut)
    old = Config(csmode=HOLD, div=5)
    new = Config(csmode=HOLD, div=2, length=5, lsb_first=1, discard=1)
    await configure(dut, device, old)
    device.delay = 0
    await write(dut, TXDATA, 0x4B)
    await write(dut, TXDATA, 0x4B)
    await wait_until(dut, lambda: len(device.received) == 2, limit=200)
    await write(dut, FMT, new.fmt)
    await write(dut, SCKDIV, new.div)
    await finish(dut, device, 13, old)
    assert device.received == old.to_bits(0x4B) + new.to_bits(0x4B)
    gaps = [b - a for a, b in zip(device.sck_edges, device.sck_edges[1:])]
    assert gaps == [old.half] * 15 + [new.half] * 10
    await check_received(dut, [old.from_bits(device.sent[:8])])


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_polarity_change(dut: HierarchyObject) -> None:
    """SCK reaches its new idle level before a chip select asserts, even if a frame waits."""
    device = await reset_dut(dut)
    for pol in (1, 0, 1):
        device.pol = pol
        await write(dut, SCKMODE, pol << 1)
        await write(dut, TXDATA, 0x55)
        await cycles(dut, 200)
        assert device.sck_edges[0] < device.cs_edges[0][0]
        assert len(device.sck_edges) == 1 + 16
        assert (await pins(dut))[0] == pol
        device.clear()


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_polarity_change_between_frames(dut: HierarchyObject) -> None:
    """Whenever the polarity changes, SCK moves for it while no chip select is asserted."""
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    cfg = Config(div=0, length=2)
    await configure(dut, device, cfg)
    pol = 0
    for delay in range(24):
        device.clear()
        await write(dut, TXDATA, 0)
        await write(dut, TXDATA, 0)
        await cycles(dut, delay)
        pol = 1 - pol
        await write(dut, SCKMODE, pol << 1)
        await cycles(dut, 60)
        assert (await pins(dut))[0] == pol
        assert [level for _, level in device.cs_edges] == [mask & ~1, mask] * 2
        times = [cycle for cycle, _ in device.cs_edges]
        inside = [
            sum(start <= edge < end for edge in device.sck_edges)
            for start, end in ((times[0], times[1]), (times[2], times[3]))
        ]
        assert inside == [4, 4], f"delay {delay}"
        assert len(device.sck_edges) == 9, f"delay {delay}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_reset_during_frame(dut: HierarchyObject) -> None:
    """Reset ends a frame, releases the chip select and empties the FIFOs."""
    device = await reset_dut(dut)
    cfg = Config(pol=1, div=3)
    await configure(dut, device, cfg)
    for data in range(4):
        await write(dut, TXDATA, data)
    await wait_until(dut, lambda: len(device.received) == 12, limit=500)
    dut.rst_ni.value = 0
    await cycles(dut, 1)
    assert await pins(dut) == (0, cs_mask(dut), 0)
    await pulse_reset(dut)
    assert await pins(dut) == (0, cs_mask(dut), 0)
    device.clear()
    await cycles(dut, 300)
    assert not device.sck_edges and not device.cs_edges
    await check_received(dut, [])
    cfg = Config()
    await configure(dut, device, cfg)
    await check_received(dut, await exchange(dut, device, cfg, [0xC3]))


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_random(dut: HierarchyObject) -> None:
    """Long transfers with random settings lose nothing while software keeps up."""
    num_cs = len(dut.cs_o)
    mask = cs_mask(dut)
    device = await reset_dut(dut)
    for _ in range(60):
        cfg = Config(
            pol=random.getrandbits(1), pha=random.getrandbits(1), div=random.randrange(6),
            lsb_first=random.getrandbits(1), length=random.randint(1, 8),
            csmode=random.choice((AUTO, HOLD, OFF)), csid=random.randrange(num_cs),
            cssck=random.randrange(4), sckcs=random.randrange(4), intercs=random.randrange(4),
            interxfr=random.randrange(4),
        )
        await configure(dut, device, cfg)
        frames = [random.getrandbits(8) for _ in range(random.randint(1, 30))]
        answers: list[int] = []
        written = 0
        for _ in range(20000):
            if len(answers) == len(frames):
                break
            # As drivers do: never more frames under way than the receive FIFO holds.
            if written < len(frames) and written - len(answers) < FIFO_DEPTH:
                await write(dut, TXDATA, frames[written])
                written += 1
            if random.random() < 0.6:
                data = await read(dut, RXDATA)
                if not data & FLAG:
                    answers.append(data)
            await cycles(dut, random.choice((0, 0, 3, 40)))
        await finish(dut, device, len(frames) * cfg.length, cfg)
        assert device.received == [bit for data in frames for bit in cfg.to_bits(data)]
        assert answers == [
            cfg.from_bits(device.sent[i : i + cfg.length])
            for i in range(0, len(device.sent), cfg.length)
        ]
        selected = mask if cfg.csmode == OFF else mask & ~(1 << cfg.csid)
        assert set(device.cs_at_sample) == {selected}
        assert len(device.cs_edges) == {AUTO: 2 * len(frames), HOLD: 1, OFF: 0}[cfg.csmode]
        # Release a held chip select before the next round looks at the pins. The gap
        # after the last frame may still be running and ends first.
        await write(dut, CSMODE, OFF)
        await cycles(dut, 2 * cfg.half * (cfg.interxfr + cfg.sckcs + cfg.intercs) + 6)
        assert (await pins(dut))[1] == mask
    await check_received(dut, [])
