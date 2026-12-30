"""cocotb regression for soc_i2c.

The two bus lines are modeled here as open-drain wires with pull-up resistors: a
line is low while anything pulls it low, and rises some cycles after the last
release. Target devices and a second controller share the bus with the DUT.

The bus checks every time of the I2C specification (NXP UM10204, table 10) that
the controller is responsible for, in all tests in which it is the only
controller. Register behavior comes from rdl/platform/i2c.rdl. Two tests repeat
the register accesses of the Linux and Zephyr drivers for this register layout.
"""

import random
from collections.abc import Callable
from dataclasses import dataclass, field

import cocotb
from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

PRESCALE_LOW = 0x00
PRESCALE_HIGH = 0x04
CONTROL = 0x08
DATA = 0x0C  # rxdata and txdata
STATUS = 0x10
COMMAND = 0x10

ENABLE, INTR_ENABLE = 0x80, 0x40
NACK, BUSY, ARB_LOST, IN_PROGRESS, INTR = 0x80, 0x40, 0x20, 0x02, 0x01
START, STOP, READ, WRITE, SEND_NACK, CLEAR = 0x80, 0x40, 0x20, 0x10, 0x08, 0x01

CLK_NS = 40  # 25 MHz
MAX_WAIT = 20
ADDR = 0x50


@dataclass
class Limits:
    """Minimum times on the bus in clock cycles."""

    low: float
    high: float
    hold_start: float
    setup_start: float
    setup_stop: float
    free: float
    setup_data: float

    @classmethod
    def from_ns(cls, *times: int) -> "Limits":
        return cls(*(time / CLK_NS for time in times))

    @classmethod
    def from_prescale(cls, prescale: int) -> "Limits":
        """What the controller promises for any speed, in its own phases."""
        phase = max(prescale, 3) + 1
        return cls(*(count * phase for count in (3, 2, 3, 3, 2, 3, 2)))


# SDA may take 300 ns to fall, which comes off the hold time of a START. The lines fall
# at once here, so that time is added to the limit.
STANDARD_MODE = Limits.from_ns(4700, 4000, 4000 + 300, 4700, 4000, 4700, 250)
FAST_MODE = Limits.from_ns(1300, 600, 600 + 300, 600, 600, 1300, 100)


class Device:
    """Something on the bus that can pull the lines low."""

    scl_low = False
    sda_low = False

    def step(self, scl: int, sda: int) -> None:
        """See the lines of one clock cycle."""


@dataclass
class Target(Device):
    """A target with a small memory: the first byte written sets the address in it."""

    addr: int = ADDR
    memory: list[int] = field(default_factory=lambda: [random.getrandbits(8) for _ in range(16)])
    accept: int = 1000  # data bytes to acknowledge in one transfer
    hold: int = 0  # cycles from SCL falling until SDA changes
    stretch: Callable[[], int] = lambda: 0  # cycles to hold SCL low, asked for each SCL pulse

    def __post_init__(self) -> None:
        self.log: list[str | int] = []  # S, P and every byte: + 0x100 if not acknowledged
        self.mode = "idle"
        self.pointer = 0
        self.pointer_set = False
        self.count = 0
        self.shift = 0
        self.accepted = 0
        self.nacked = False
        self.addressed = False  # and willing to take the byte
        self.scl, self.sda = 1, 1
        self.stretch_left = 0
        self.change: tuple[int, bool] | None = None

    def drive(self, low: bool) -> None:
        self.change = (self.hold, low)

    def step(self, scl: int, sda: int) -> None:
        last_scl, last_sda, self.scl, self.sda = self.scl, self.sda, scl, sda
        if scl and last_scl and sda != last_sda:
            self.log.append("P" if sda else "S")
            self.mode = "idle" if sda else "address"
            self.count, self.accepted, self.pointer_set = 0, 0, False
            self.sda_low, self.change = False, None
        elif scl and not last_scl:
            self.on_rise(sda)
        elif last_scl and not scl:
            self.on_fall()
            self.stretch_left = self.stretch()
        if self.change is not None:
            left, low = self.change
            if left == 0:
                self.sda_low, self.change = low, None
            else:
                self.change = (left - 1, low)
        self.scl_low = self.stretch_left > 0
        self.stretch_left = max(self.stretch_left - 1, 0)

    def on_rise(self, sda: int) -> None:
        self.count += 1
        if self.count == 9:
            self.nacked = bool(sda)
        elif self.mode != "send":
            self.shift = (self.shift << 1 | sda) & 0xFF

    def on_fall(self) -> None:
        if self.mode == "idle":
            return
        if self.mode == "send":
            if self.count < 8:
                self.drive(not self.shift >> (7 - self.count) & 1)
            elif self.count == 8:
                self.drive(False)
            else:
                self.log.append(self.shift | self.nacked << 8)
                self.next_byte("idle" if self.nacked else "send")
        elif self.count == 8:
            self.addressed = self.receive()
            self.drive(self.addressed)
        elif self.count == 9:
            self.log.append(self.shift | self.nacked << 8)
            if not self.addressed:
                self.next_byte("idle")
            elif self.mode == "address" and self.shift & 1:
                self.next_byte("send")
            else:
                self.next_byte("receive")

    def receive(self) -> bool:
        """Handle a received byte. Returns whether to acknowledge it."""
        if self.mode == "address":
            return self.shift >> 1 == self.addr
        if self.accepted == self.accept:
            return False
        self.accepted += 1
        if self.pointer_set:
            self.memory[self.pointer] = self.shift
            self.pointer = (self.pointer + 1) % len(self.memory)
        else:
            self.pointer, self.pointer_set = self.shift % len(self.memory), True
        return True

    def next_byte(self, mode: str) -> None:
        self.mode, self.count = mode, 0
        self.drive(False)
        if mode == "send":
            self.shift = self.memory[self.pointer]
            self.pointer = (self.pointer + 1) % len(self.memory)
            self.drive(not self.shift >> 7)


class ClockShortener(Device):
    """Pulls SCL low soon after each rise, as a second controller with a faster clock does."""

    def __init__(self, high: int, low: int) -> None:
        self.high, self.low = high, low
        self.count = 0
        self.active = False

    def step(self, scl: int, sda: int) -> None:
        self.count = self.count + 1 if self.active and (scl or self.scl_low) else 0
        if self.count == self.high + self.low:
            self.count = 0
        self.scl_low = self.count >= self.high


class Bus:
    """The two lines, and the checks of the times on them."""

    def __init__(self, dut: HierarchyObject) -> None:
        self.dut = dut
        self.devices: list[Device] = []
        self.limits: Limits | None = None
        self.rise = 0  # cycles from the last release until a line is high
        self.glitches = False  # short pulses that only the DUT sees
        self.scl, self.sda = 1, 1
        self.cycle = 0
        self.scl_edges: list[tuple[int, int]] = []
        self.forget()

    def forget(self) -> None:
        """Start the time checks afresh, on an idle bus."""
        self.scl_rise = self.scl_fall = self.sda_change = self.start = self.stop = None

    def check(self, name: str, since: int | None, least: float) -> None:
        if since is not None:
            time = self.cycle - since
            assert time >= least, f"{name}: {time} cycles, at least {least} needed"

    def check_times(self, limits: Limits, scl: int, sda: int) -> None:
        if scl != self.scl:
            if scl:
                self.check("SCL low", self.scl_fall, limits.low)
                self.check("data setup", self.sda_change, limits.setup_data)
                self.scl_rise = self.cycle
            else:
                self.check("SCL high", self.scl_rise, limits.high)
                self.check("START hold", self.start, limits.hold_start)
                self.scl_fall, self.start = self.cycle, None
        if sda != self.sda:
            assert scl == self.scl, "SDA changed together with SCL"
            if scl and not sda:
                self.check("START setup", self.scl_rise, limits.setup_start)
                self.check("bus free", self.stop, limits.free)
                self.start = self.cycle
            elif scl:
                self.check("STOP setup", self.scl_rise, limits.setup_stop)
                self.stop = self.cycle
            else:
                self.sda_change = self.cycle

    async def run(self) -> None:
        dut = self.dut
        scl_high_at = sda_high_at = 0
        glitch_scl = glitch_sda = 0
        glitch_wait = 0
        while True:
            await FallingEdge(dut.clk_i)
            self.cycle += 1
            if int(dut.scl_oe_o.value) or any(device.scl_low for device in self.devices):
                scl_high_at = self.cycle + 1 + self.rise
            if int(dut.sda_oe_o.value) or any(device.sda_low for device in self.devices):
                sda_high_at = self.cycle + 1 + self.rise
            scl, sda = int(self.cycle >= scl_high_at), int(self.cycle >= sda_high_at)
            if scl != self.scl:
                self.scl_edges.append((self.cycle, scl))
            if self.limits:
                self.check_times(self.limits, scl, sda)
            self.scl, self.sda = scl, sda
            if self.glitches:
                glitch_wait -= 1
                if glitch_wait < 0:
                    glitch_wait = random.randrange(12, 40)
                    glitch_scl, glitch_sda = random.choice(((2, 0), (0, 2), (1, 2), (2, 2)))
            dut.scl_i.value = scl ^ (glitch_scl > 0)
            dut.sda_i.value = sda ^ (glitch_sda > 0)
            glitch_scl, glitch_sda = max(glitch_scl - 1, 0), max(glitch_sda - 1, 0)
            for device in self.devices:
                device.step(scl, sda)


class Peer(Device):
    """A second controller that sends one byte after a START, with its own speed."""

    def __init__(self, bus: Bus, low: int, high: int) -> None:
        self.bus = bus
        self.low, self.high = low, high

    async def wait(self, count: int) -> None:
        for _ in range(count):
            await RisingEdge(self.bus.dut.clk_i)

    async def pulse(self, level: int) -> int:
        """Send one bit. Returns the level of SDA, or -1 after losing arbitration."""
        self.scl_low = True
        await self.wait(self.low // 2)
        self.sda_low = not level
        await self.wait(self.low - self.low // 2)
        self.scl_low = False
        while not self.bus.scl:
            await self.wait(1)
        sda = self.bus.sda
        if level and not sda:
            self.sda_low = False
            return -1
        await self.wait_high()
        return sda

    async def wait_high(self) -> None:
        """Wait for the high time, which ends early if another controller pulls SCL low."""
        for _ in range(self.high):
            if not self.bus.scl:
                break
            await self.wait(1)

    async def send(self, byte: int) -> bool:
        """START, one byte and STOP. Returns False after losing arbitration."""
        self.sda_low = True
        await self.wait_high()
        for bit in range(7, -1, -1):
            if await self.pulse(byte >> bit & 1) < 0:
                return False
        self.scl_low = True
        await self.wait(self.low // 2)
        self.sda_low = False
        await self.wait(self.low - self.low // 2)
        self.scl_low = False
        while not self.bus.scl:
            await self.wait(1)
        await self.wait(self.high)
        await self.stop()
        return True

    async def stop(self) -> None:
        await self.pulse(0)
        self.sda_low = False
        await self.wait(1)


async def cycles(dut: HierarchyObject, count: int) -> None:
    for _ in range(count):
        await RisingEdge(dut.clk_i)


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


async def set_speed(dut: HierarchyObject, bus: Bus, prescale: int, rise: int = 0) -> None:
    """Set the prescaler, enable the controller and check the times that belong to it."""
    await write(dut, CONTROL, 0)
    await write(dut, PRESCALE_LOW, prescale & 0xFF)
    await write(dut, PRESCALE_HIGH, prescale >> 8)
    await write(dut, CONTROL, ENABLE)
    bus.rise = rise
    bus.limits = Limits.from_prescale(prescale)
    bus.forget()


async def reset_dut(dut: HierarchyObject, *devices: Device, prescale: int | None = 5) -> Bus:
    """Start the clock, reset the DUT, connect the devices and set the speed."""
    cocotb.start_soon(Clock(dut.clk_i, CLK_NS, unit="ns").start())
    dut.psel_i.value = 0
    dut.penable_i.value = 0
    dut.pwrite_i.value = 0
    dut.paddr_i.value = 0
    dut.pwdata_i.value = 0
    dut.pstrb_i.value = 0
    dut.scl_i.value = 1
    dut.sda_i.value = 1
    dut.rst_ni.value = 0
    await cycles(dut, 3)
    dut.rst_ni.value = 1
    await cycles(dut, 1)
    bus = Bus(dut)
    bus.devices = list(devices)
    cocotb.start_soon(bus.run())
    if prescale is not None:
        await set_speed(dut, bus, prescale)
    return bus


async def lines(dut: HierarchyObject) -> tuple[int, int, int]:
    """Return scl_oe_o, sda_oe_o and irq_o in the middle of the cycle, then finish it."""
    await FallingEdge(dut.clk_i)
    await ReadOnly()
    values = int(dut.scl_oe_o.value), int(dut.sda_oe_o.value), int(dut.irq_o.value)
    await RisingEdge(dut.clk_i)
    return values


async def wait_done(dut: HierarchyObject, limit: int = 20000) -> int:
    """Poll until no command is in progress. Returns the status."""
    for _ in range(limit):
        status = await read(dut, STATUS)
        if not status & IN_PROGRESS:
            return status
    raise AssertionError(f"command still in progress after {limit} reads")


async def command(dut: HierarchyObject, bits: int, data: int | None = None) -> int:
    """Run one command to its end. Returns the status, whose interrupt flag must be set."""
    if data is not None:
        await write(dut, DATA, data)
    await write(dut, COMMAND, bits | CLEAR)
    status = await wait_done(dut)
    assert status & INTR, "command ended without the interrupt flag"
    return status


async def write_bytes(dut: HierarchyObject, data: list[int], addr: int = ADDR) -> int:
    """Address a target and send bytes, without STOP. Returns the last status."""
    status = await command(dut, START | WRITE, addr << 1)
    for byte in data:
        if status & (NACK | ARB_LOST):
            break
        status = await command(dut, WRITE, byte)
    return status


async def read_bytes(dut: HierarchyObject, count: int, addr: int = ADDR) -> list[int]:
    """Address a target and receive bytes, the last one with NACK, without STOP."""
    status = await command(dut, START | WRITE, addr << 1 | 1)
    assert not status & (NACK | ARB_LOST)
    data = []
    for i in range(count):
        status = await command(dut, READ | (SEND_NACK if i == count - 1 else 0))
        assert not status & ARB_LOST
        data.append(await read(dut, DATA))
    return data


async def stop(dut: HierarchyObject) -> None:
    status = await command(dut, STOP)
    assert not status & (BUSY | ARB_LOST), f"status {status:#x} after STOP"
    assert (await lines(dut))[:2] == (0, 0)


async def check_memory(dut: HierarchyObject, target: Target) -> None:
    """One transfer in each direction, to show that everything works (again)."""
    data = [random.getrandbits(8) for _ in range(2)]
    offset = random.randrange(len(target.memory) - 1)
    assert not await write_bytes(dut, [offset, *data], target.addr) & (NACK | ARB_LOST)
    await stop(dut)
    assert target.memory[offset : offset + 2] == data
    assert not await write_bytes(dut, [offset], target.addr) & (NACK | ARB_LOST)
    assert await read_bytes(dut, 2, target.addr) == data
    await stop(dut)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_registers(dut: HierarchyObject) -> None:
    """Reset values, writable fields and errors for offsets without a register."""
    await reset_dut(dut, prescale=None)
    assert await lines(dut) == (0, 0, 0)
    expected = {PRESCALE_LOW: 0xFF, PRESCALE_HIGH: 0xFF, CONTROL: 0, DATA: 0, STATUS: 0}
    for addr, value in expected.items():
        assert await read(dut, addr) == value, f"register {addr:#x}"
    masks = {PRESCALE_LOW: 0xFF, PRESCALE_HIGH: 0xFF, CONTROL: 0xC0}
    for pattern in (0, 0xFFFF_FFFF, random.getrandbits(32)):
        for addr, mask in masks.items():
            await write(dut, addr, pattern)
            assert await read(dut, addr) == pattern & mask, f"register {addr:#x}"
    # The drivers use byte accesses. Other bytes of the word hold nothing.
    await write(dut, PRESCALE_LOW, 0x1234_5678, strb=0x1)
    assert await read(dut, PRESCALE_LOW) == 0x78
    await write(dut, PRESCALE_LOW, 0, strb=0xE)
    assert await read(dut, PRESCALE_LOW) == 0x78
    await write(dut, CONTROL, ENABLE)
    await write(dut, COMMAND, START | WRITE, strb=0xE)
    assert await read(dut, STATUS) == 0
    for addr in (0x14, 0x18, 0x80, 0x100, 0x810, 0xFFC):
        for is_write in (False, True):
            _, error = await transfer(dut, addr, data=0xFF, strb=0xF, write=is_write)
            assert error, f"access to {addr:#x} returned no error"


@cocotb.test(timeout_time=20, timeout_unit="ms")
@cocotb.parametrize(prescale=[0, 3, 4, 5, 12, 31, 100])
async def test_transfers(dut: HierarchyObject, prescale: int) -> None:
    """Bytes arrive in both directions, with every acknowledge, at any speed."""
    target = Target()
    bus = await reset_dut(dut, target)
    phase = max(prescale, 3) + 1
    for _ in range(3):
        target.hold = random.randrange(phase)
        await set_speed(dut, bus, prescale, rise=random.randrange(2))
        target.log.clear()
        offset = random.randrange(12)
        data = [random.getrandbits(8) for _ in range(3)]
        assert not await write_bytes(dut, [offset, *data]) & NACK
        await stop(dut)
        assert target.log == ["S", ADDR << 1, offset, *data, "P"]
        assert target.memory[offset : offset + 3] == data
        target.log.clear()
        await write_bytes(dut, [offset])
        assert await read_bytes(dut, 3) == data
        await stop(dut)
        expected = ["S", ADDR << 1, offset, "S", ADDR << 1 | 1, *data[:2], data[2] | 0x100, "P"]
        assert target.log == expected


@cocotb.test(timeout_time=20, timeout_unit="ms")
@cocotb.parametrize(speed=["standard", "fast"])
async def test_specified_times(dut: HierarchyObject, speed: str) -> None:
    """The times on the bus meet the specification at 100 and 400 kHz."""
    prescale, limits, khz = (49, STANDARD_MODE, 100) if speed == "standard" else (
        11, FAST_MODE, 400)
    target = Target()
    bus = await reset_dut(dut, target)
    # Rise times of 0 and nearly the longest that is allowed: 1000 and 300 ns.
    for rise in (0, 22 if speed == "standard" else 7):
        await set_speed(dut, bus, prescale, rise=rise)
        bus.limits = limits
        bus.scl_edges.clear()
        await write_bytes(dut, [0, 0x55])
        falls = [cycle for cycle, level in bus.scl_edges if not level]
        await read_bytes(dut, 2)
        await stop(dut)
        await check_memory(dut, target)  # its START follows the STOP at once
        real = 1e6 / CLK_NS / (falls[8] - falls[1]) * 7
        dut._log.info(f"SCL {real:.1f} kHz for {khz} kHz with a rise time of {rise * CLK_NS} ns")
        assert 0.7 * khz < real <= khz


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_not_acknowledged(dut: HierarchyObject) -> None:
    """An absent target and a byte that a target refuses set the nack flag."""
    target = Target()
    bus = await reset_dut(dut, target)
    assert await write_bytes(dut, [], addr=0x23) & (NACK | ARB_LOST) == NACK
    await stop(dut)
    assert target.log == ["S", 0x23 << 1 | 0x100, "P"]
    # The next acknowledged byte clears the flag.
    assert not await write_bytes(dut, []) & NACK
    await stop(dut)
    target.accept = 2
    target.log.clear()
    assert await write_bytes(dut, [1, 2, 3, 4]) & NACK
    assert target.log == ["S", ADDR << 1, 1, 2, 3 | 0x100]
    await stop(dut)
    # Reading leaves the flag alone.
    target.accept = 1000
    await write_bytes(dut, [0])
    await read_bytes(dut, 1)
    assert not await read(dut, STATUS) & NACK
    await stop(dut)
    bus.devices.clear()
    assert await write_bytes(dut, [0]) & NACK
    await stop(dut)


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_combined_command(dut: HierarchyObject) -> None:
    """One command can hold START, a byte and STOP. The flags change only at its end."""
    target = Target()
    await reset_dut(dut, target)
    await write(dut, DATA, ADDR << 1)
    await write(dut, COMMAND, START | WRITE | STOP)
    assert await read(dut, STATUS) == IN_PROGRESS, "not in progress at the next read"
    # txdata is free for the next byte as soon as the command is written.
    await write(dut, DATA, 0xFF)
    status = IN_PROGRESS
    seen_busy = False
    while status & IN_PROGRESS:
        assert not status & INTR
        seen_busy |= bool(status & BUSY)
        status = await read(dut, STATUS)
    assert seen_busy
    assert status == INTR
    assert target.log == ["S", ADDR << 1, "P"]
    await command(dut, START | WRITE, ADDR << 1 | 1)
    await command(dut, READ | SEND_NACK | STOP)
    assert await read(dut, DATA) == target.memory[0]
    assert target.log[-2:] == [target.memory[0] | 0x100, "P"]
    # A START and a STOP on their own.
    target.log.clear()
    assert await command(dut, START) & BUSY
    await stop(dut)
    assert target.log == ["S", "P"]


@cocotb.test(timeout_time=20, timeout_unit="ms")
@cocotb.parametrize(prescale=[3, 11])
async def test_clock_stretching(dut: HierarchyObject, prescale: int) -> None:
    """A target may hold SCL low after any pulse, for any time."""
    phase = prescale + 1
    target = Target(stretch=lambda: random.choice((0, random.randrange(12 * phase))))
    await reset_dut(dut, target, prescale=prescale)
    for _ in range(4):
        await check_memory(dut, target)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_glitches(dut: HierarchyObject) -> None:
    """Pulses of two cycles on either line change nothing (80 ns; 50 ns are specified)."""
    target = Target()
    bus = await reset_dut(dut, target, prescale=11)
    bus.glitches = True
    bus.limits.high -= 6  # a pulse can hide the start of the high time
    for _ in range(6):
        await check_memory(dut, target)
    await cycles(dut, 500)
    assert await read(dut, STATUS) == INTR, "a pulse was taken for a START"


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_abort(dut: HierarchyObject) -> None:
    """Clearing enable releases both lines at once, at any point, and the bus works again."""
    target = Target()
    bus = await reset_dut(dut, target)
    for _ in range(40):
        await write(dut, DATA, ADDR << 1)
        await write(dut, COMMAND, START | WRITE | STOP | CLEAR)
        await cycles(dut, random.randrange(420))
        bus.limits = None
        await write(dut, CONTROL, 0)
        await cycles(dut, 1)
        assert (await lines(dut))[:2] == (0, 0)
        status = await read(dut, STATUS)
        assert not status & (IN_PROGRESS | BUSY | ARB_LOST), f"status {status:#x}"
        # Commands do nothing now, except for clearing the flag.
        received = await read(dut, DATA)
        await write(dut, DATA, received ^ 0xFF)
        await write(dut, COMMAND, START | WRITE | CLEAR)
        assert not await read(dut, STATUS) & (IN_PROGRESS | INTR)
        assert await read(dut, DATA) == received
        # The target may still be in the middle of a byte and pull SDA low.
        target.mode, target.sda_low, target.change = "idle", False, None
        await cycles(dut, 3)
        await set_speed(dut, bus, 5)
    await check_memory(dut, target)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_endless_stretching(dut: HierarchyObject) -> None:
    """While SCL is held low the command stays in progress, and it can be aborted."""
    stuck = Device()
    target = Target()
    bus = await reset_dut(dut, target, stuck)
    await write(dut, DATA, ADDR << 1)
    await write(dut, COMMAND, START | WRITE)
    await cycles(dut, 100)
    while bus.scl:
        await cycles(dut, 1)
    stuck.scl_low = True
    await cycles(dut, 3000)
    assert await read(dut, STATUS) == IN_PROGRESS | BUSY
    bus.limits = None
    await write(dut, CONTROL, 0)
    await cycles(dut, 1)
    assert (await lines(dut))[:2] == (0, 0)
    # A START has to wait for SCL as well.
    await write(dut, CONTROL, ENABLE)
    await write(dut, COMMAND, START | CLEAR)
    await cycles(dut, 300)
    assert await read(dut, STATUS) == IN_PROGRESS
    assert (await lines(dut))[:2] == (0, 0)
    stuck.scl_low = False
    target.mode, target.sda_low, target.change = "idle", False, None
    await set_speed(dut, bus, 5)
    await check_memory(dut, target)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_reset_during_transfer(dut: HierarchyObject) -> None:
    """A reset releases both lines at once and brings back the reset values."""
    target = Target()
    bus = await reset_dut(dut, target)
    for _ in range(10):
        await write(dut, DATA, ADDR << 1)
        await write(dut, COMMAND, START | WRITE)
        await cycles(dut, random.randrange(10, 300))
        bus.limits = None
        dut.rst_ni.value = 0
        assert await lines(dut) == (0, 0, 0)
        target.mode, target.sda_low, target.change = "idle", False, None
        await cycles(dut, 2)
        dut.rst_ni.value = 1
        await cycles(dut, 1)
        assert await read(dut, STATUS) == 0
        assert await read(dut, CONTROL) == 0
        assert await read(dut, PRESCALE_LOW) == 0xFF
        await set_speed(dut, bus, 5)
    await check_memory(dut, target)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_late_stop(dut: HierarchyObject) -> None:
    """A STOP written while a byte is on its way is sent after it, whenever it comes."""
    target = Target()
    bus = await reset_dut(dut, target)
    for delay in random.sample(range(330), 60):
        target.log.clear()
        await write(dut, DATA, ADDR << 1)
        await write(dut, COMMAND, START | WRITE | CLEAR)
        await cycles(dut, delay)
        # Neither a START nor a byte is accepted, only the STOP.
        started = int(dut.sda_oe_o.value) or await read(dut, STATUS) & BUSY
        await write(dut, COMMAND, STOP | (START | READ if delay < 200 else 0))
        await wait_done(dut)
        await cycles(dut, 60)
        if started or target.log:
            assert target.log == ["S", ADDR << 1, "P"], f"{delay=}"
        else:
            assert delay < 20, "START not sent"
        assert await read(dut, STATUS) == INTR
        bus.forget()


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_without_bus(dut: HierarchyObject) -> None:
    """Without a START, STOP does nothing but end, and a write is refused."""
    target = Target()
    await reset_dut(dut, target)
    assert await command(dut, STOP) == INTR
    assert await command(dut, WRITE, 0x12) == INTR | ARB_LOST
    assert await command(dut, STOP) == INTR | ARB_LOST
    # After losing the bus a read must not touch it either.
    assert await command(dut, READ) == INTR | ARB_LOST
    assert target.log == []
    await write(dut, CONTROL, 0)
    await write(dut, CONTROL, ENABLE)
    assert await read(dut, STATUS) == INTR
    assert await command(dut, WRITE, 0x12) == INTR | ARB_LOST
    assert await lines(dut) == (0, 0, 0)
    assert not await command(dut, START | WRITE, ADDR << 1) & ARB_LOST
    await stop(dut)
    assert target.log == ["S", ADDR << 1, "P"]


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_recovery(dut: HierarchyObject) -> None:
    """Nine clocks and a STOP free a target that was left in the middle of a read."""
    target = Target(memory=[0] * 16)
    bus = await reset_dut(dut, target)
    for clocks in range(9):
        await command(dut, START | WRITE, ADDR << 1 | 1)
        await write(dut, COMMAND, READ | CLEAR)
        while bus.scl_edges[-1][1]:
            await cycles(dut, 1)
        bus.scl_edges.clear()
        while len(bus.scl_edges) < 2 * clocks:
            await cycles(dut, 1)
        bus.limits = None
        await write(dut, CONTROL, 0)
        await cycles(dut, 20)
        held = clocks < 8
        assert bus.sda == int(not held), f"{clocks=}"
        await write(dut, CONTROL, ENABLE)
        if held:
            # A START has to wait for SDA. A STOP cancels it.
            await write(dut, COMMAND, START | CLEAR)
            await cycles(dut, 200)
            assert await read(dut, STATUS) == IN_PROGRESS
            await write(dut, COMMAND, STOP)
            assert await wait_done(dut) == INTR
        await command(dut, READ | SEND_NACK)
        assert await command(dut, STOP) == INTR
        await set_speed(dut, bus, 5)
        await check_memory(dut, target)
        target.memory = [0] * 16


@cocotb.test(timeout_time=20, timeout_unit="ms")
@cocotb.parametrize(prescale=[5, 49, 399])
async def test_reset_with_sda_low(dut: HierarchyObject, prescale: int) -> None:
    """SDA that is low since before the reset is not a START, so recovery is possible."""
    stuck = Device()
    bus = await reset_dut(dut, stuck, prescale=None)
    dut.rst_ni.value = 0
    stuck.sda_low = True
    await cycles(dut, 5)
    dut.rst_ni.value = 1
    await cycles(dut, 1)
    await set_speed(dut, bus, prescale)
    bus.limits = None
    await cycles(dut, 3 * prescale)
    assert await read(dut, STATUS) == 0
    stuck.sda_low = False
    assert not await command(dut, READ | SEND_NACK) & ARB_LOST
    await stop(dut)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_slow_stop(dut: HierarchyObject) -> None:
    """SDA that rises slowly for a STOP is not a lost bus, also at the lowest prescaler.

    With a clock of 8 MHz, 400 kHz needs this prescaler and SDA may take 430 ns to be high.
    """
    target = Target()
    bus = await reset_dut(dut, target)
    await set_speed(dut, bus, 3, rise=4)
    bus.limits = None
    await check_memory(dut, target)


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_interrupt(dut: HierarchyObject) -> None:
    """The interrupt follows the flag and its enable. Clearing never loses a new event."""
    target = Target()
    await reset_dut(dut, target)
    await command(dut, START | WRITE, ADDR << 1)
    assert (await lines(dut))[2] == 0
    await write(dut, CONTROL, ENABLE | INTR_ENABLE)
    assert (await lines(dut))[2] == 1
    await write(dut, COMMAND, CLEAR)
    assert (await lines(dut))[2] == 0
    assert await read(dut, STATUS) == BUSY
    for delay in range(12):
        # The byte takes the same time in every round. Clear at each cycle around its end.
        await write(dut, COMMAND, WRITE | CLEAR)
        cycle = 0
        while not (await lines(dut))[2]:
            cycle += 1
        await write(dut, COMMAND, WRITE | CLEAR)
        await cycles(dut, cycle - 8 + delay)
        await write(dut, COMMAND, CLEAR)
        cleared_before_end = bool(await read(dut, STATUS) & IN_PROGRESS)
        await wait_done(dut)
        flag = await read(dut, STATUS) & INTR
        assert flag or not cleared_before_end, f"event lost, {delay=}"
        if delay == 0:
            assert flag
        if delay == 11:
            assert not flag
    await stop(dut)


@cocotb.test(timeout_time=20, timeout_unit="ms")
@cocotb.parametrize(high=[4, 6, 9])
async def test_follows_faster_clock(dut: HierarchyObject, high: int) -> None:
    """If another device ends the high time early, the controller's low time starts as well."""
    target = Target()
    clock = ClockShortener(high=high, low=16)
    bus = await reset_dut(dut, target, clock, prescale=11)
    bus.limits = None

    async def start_and_send(*data: int) -> None:
        # During START and STOP the other device has to leave SCL alone.
        clock.active = False
        await command(dut, START)
        clock.active = True
        for byte in data:
            await write(dut, DATA, byte)
            await write(dut, COMMAND, WRITE | CLEAR)
            for _ in range(9):
                while not bus.scl:
                    await cycles(dut, 1)
                while bus.scl:
                    await cycles(dut, 1)
                await cycles(dut, 8)
                assert int(dut.scl_oe_o.value), "SCL is not pulled low in time"
            assert not await wait_done(dut) & (NACK | ARB_LOST)

    data = [random.getrandbits(8) for _ in range(4)]
    await start_and_send(ADDR << 1, 3, *data)
    assert target.memory[3:7] == data
    await start_and_send(ADDR << 1, 3)
    await start_and_send(ADDR << 1 | 1)
    for i, byte in enumerate(data):
        assert not await command(dut, READ | (SEND_NACK if i == 3 else 0)) & ARB_LOST
        assert await read(dut, DATA) == byte
    clock.active = False
    await stop(dut)


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_lost_arbitration(dut: HierarchyObject) -> None:
    """Against a lower address the controller gives up the bus without disturbing it."""
    target = Target(addr=0x10)
    bus = await reset_dut(dut, target)
    bus.limits = None
    for _ in range(20):
        peer = Peer(bus, low=random.randrange(10, 40), high=random.randrange(10, 30))
        bus.devices = [target, peer]
        target.log.clear()
        await write(dut, DATA, 0x50 << 1)
        await write(dut, COMMAND, START | WRITE | STOP | CLEAR)
        # Either may be a little earlier.
        while not int(dut.sda_oe_o.value):
            await cycles(dut, 1)
        await cycles(dut, random.randrange(4))
        assert await peer.send(0x10 << 1), "the peer lost"
        status = await wait_done(dut)
        assert status & ARB_LOST and status & INTR
        assert (await lines(dut))[:2] == (0, 0)
        await cycles(dut, 10)
        assert not await read(dut, STATUS) & BUSY
        assert target.log == ["S", 0x10 << 1, "P"]
        # A STOP after the loss just ends, as drivers expect.
        assert await command(dut, STOP) & INTR
        assert target.log == ["S", 0x10 << 1, "P"]


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_won_arbitration(dut: HierarchyObject) -> None:
    """Against a higher address the controller carries on, at the pace of the slower clock."""
    target = Target()
    bus = await reset_dut(dut, target)
    bus.limits = None
    for _ in range(20):
        peer = Peer(bus, low=random.randrange(10, 40), high=random.randrange(10, 30))
        bus.devices = [target, peer]
        target.log.clear()
        await write(dut, DATA, ADDR << 1)
        await write(dut, COMMAND, START | WRITE | STOP | CLEAR)
        while not int(dut.sda_oe_o.value):
            await cycles(dut, 1)
        await cycles(dut, random.randrange(4))
        assert not await peer.send(random.choice((0x51, 0x58, 0x60, 0x7F)) << 1)
        assert await wait_done(dut) == INTR
        assert target.log == ["S", ADDR << 1, "P"]


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_waits_for_free_bus(dut: HierarchyObject) -> None:
    """A START waits for the STOP of another controller and for the bus free time."""
    target = Target()
    bus = await reset_dut(dut, target)
    peer = Peer(bus, low=30, high=20)
    bus.devices.append(peer)
    bus.limits = None
    for delay in (10, 100, 300):
        target.log.clear()
        task = cocotb.start_soon(peer.send(0x23 << 1))
        await cycles(dut, delay)
        assert await read(dut, STATUS) & BUSY
        await write(dut, DATA, ADDR << 1)
        await write(dut, COMMAND, START | WRITE | CLEAR)
        assert await task
        stopped = bus.cycle
        while not int(dut.sda_oe_o.value):
            await cycles(dut, 1)
        assert bus.cycle - stopped >= 3 * 6 - 1, "bus free time too short"
        assert await wait_done(dut) & (ARB_LOST | NACK) == 0
        await stop(dut)
        assert target.log == ["S", 0x23 << 1 | 0x100, "P", "S", ADDR << 1, "P"]


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_disturbed_bus(dut: HierarchyObject) -> None:
    """A line held low where the controller needs it high counts as a lost bus."""
    stuck = Device()
    target = Target()
    bus = await reset_dut(dut, target, stuck)
    bus.limits = None
    for bits in (START, START | READ, STOP, READ | SEND_NACK):
        assert await command(dut, START | WRITE, ADDR << 1) & (ARB_LOST | BUSY) == BUSY
        stuck.sda_low = True
        assert await command(dut, bits) & (ARB_LOST | INTR) == ARB_LOST | INTR, f"{bits:#x}"
        assert (await lines(dut))[:2] == (0, 0)
        stuck.sda_low = False
        target.mode, target.sda_low, target.change = "idle", False, None
        await set_speed(dut, bus, 5)
        bus.limits = None
    # SCL falls during a repeated START, before a STOP and just as SDA is released for it.
    for bits, late in ((START, False), (STOP, False), (STOP, True)):
        assert await command(dut, START | WRITE, ADDR << 1) & (ARB_LOST | BUSY) == BUSY
        await write(dut, COMMAND, bits | CLEAR)
        bus.rise = 2  # so that SCL can fall before SDA is high
        while not bus.scl:
            await cycles(dut, 1)
        await cycles(dut, 8)  # past the input filter
        while late and int(dut.sda_oe_o.value):
            await cycles(dut, 1)
        stuck.scl_low = True
        status = await wait_done(dut)
        assert status & (ARB_LOST | INTR) == ARB_LOST | INTR, f"{bits:#x} {late=}"
        assert (await lines(dut))[:2] == (0, 0)
        stuck.scl_low = False
        target.mode, target.sda_low, target.change = "idle", False, None
        await set_speed(dut, bus, 5)
        bus.limits = None
    # SDA rises for the STOP in the same cycle as SCL falls: that is not a STOP.
    assert await command(dut, START | WRITE, ADDR << 1) & (ARB_LOST | BUSY) == BUSY
    await write(dut, COMMAND, STOP | CLEAR)
    while not int(dut.sda_oe_o.value):
        await cycles(dut, 1)
    stuck.sda_low = True
    while int(dut.sda_oe_o.value):
        await cycles(dut, 1)
    bus.rise = 0
    await cycles(dut, 2)
    stuck.sda_low, stuck.scl_low = False, True
    assert await wait_done(dut) & ARB_LOST
    stuck.scl_low = False
    target.mode, target.sda_low, target.change = "idle", False, None
    await set_speed(dut, bus, 5)
    bus.limits = None
    # Another controller was a little earlier with its START, and SCL falls early.
    await write(dut, COMMAND, START | CLEAR)
    while not int(dut.sda_oe_o.value):
        await cycles(dut, 1)
    stuck.scl_low = True
    await cycles(dut, 8)
    assert int(dut.scl_oe_o.value), "SCL is not pulled low in time"
    stuck.scl_low = False
    assert not await wait_done(dut) & ARB_LOST
    await stop(dut)
    # A STOP from elsewhere while a byte is received.
    await command(dut, START | WRITE, ADDR << 1 | 1)
    target.mode, target.sda_low, target.change = "idle", False, None
    stuck.sda_low = True
    await write(dut, COMMAND, READ | CLEAR)
    while bus.scl_edges[-1][1] or bus.scl:
        await cycles(dut, 1)
    while not bus.scl:
        await cycles(dut, 1)
    await cycles(dut, 1)
    stuck.sda_low = False
    status = await wait_done(dut)
    assert status & ARB_LOST and not status & BUSY


class LinuxDriver:
    """The register accesses of Linux's i2c-ocores.c for one transfer."""

    def __init__(self, dut: HierarchyObject) -> None:
        self.dut = dut

    async def transfer(self, messages: list[tuple[int, list[int] | int]], polling: bool) -> str:
        """Run messages of (address, bytes to send or number to read). Returns the last state."""
        dut = self.dut
        self.messages, self.index, self.pos = messages, 0, 0
        self.received: list[list[int]] = [[] for _ in messages]
        self.state = "start"
        await write(dut, CONTROL, ENABLE | (0 if polling else INTR_ENABLE), strb=1)
        await self.send_address()
        for _ in range(200):
            if polling:
                mask = BUSY if self.state in ("done", "error") else IN_PROGRESS
                for _ in range(5000):
                    if not await read(dut, STATUS) & mask:
                        break
                else:
                    raise AssertionError(f"status bit {mask:#x} did not clear")
            else:
                for _ in range(20000):
                    if (await lines(dut))[2]:
                        break
                else:
                    raise AssertionError("no interrupt")
            status = await read(dut, STATUS)
            if not status & INTR:
                assert polling and self.state in ("done", "error"), "no event after a command"
                return self.state
            finished = self.state in ("done", "error")
            await self.process(status)
            if finished and not polling:
                return self.state
        raise AssertionError("transfer does not end")

    async def send_address(self) -> None:
        addr, data = self.messages[self.index]
        await write(self.dut, DATA, addr << 1 | isinstance(data, int), strb=1)
        await write(self.dut, COMMAND, 0x91, strb=1)

    async def process(self, status: int) -> None:
        dut = self.dut
        if self.state in ("done", "error"):
            await write(dut, COMMAND, 0x01, strb=1)
            return
        if status & ARB_LOST:
            self.state = "error"
            await write(dut, COMMAND, 0x41, strb=1)
            return
        data = self.messages[self.index][1]
        if self.state in ("start", "write"):
            self.state = "read" if isinstance(data, int) else "write"
            if status & NACK:
                self.state = "error"
                await write(dut, COMMAND, 0x41, strb=1)
                return
        else:
            self.received[self.index].append(await read(dut, DATA))
            self.pos += 1
        if self.pos == (data if isinstance(data, int) else len(data)):
            self.index, self.pos = self.index + 1, 0
            if self.index < len(self.messages):
                self.state = "start"
                await self.send_address()
            else:
                self.state = "done"
                await write(dut, COMMAND, 0x41, strb=1)
        elif isinstance(data, int):
            await write(dut, COMMAND, 0x29 if self.pos == data - 1 else 0x21, strb=1)
        else:
            await write(dut, DATA, data[self.pos], strb=1)
            self.pos += 1
            await write(dut, COMMAND, 0x11, strb=1)


@cocotb.test(timeout_time=50, timeout_unit="ms")
@cocotb.parametrize(polling=[False, True])
async def test_linux_driver(dut: HierarchyObject, polling: bool) -> None:
    """The register accesses of Linux's driver work, with interrupts and without."""
    target = Target()
    bus = await reset_dut(dut, target)
    driver = LinuxDriver(dut)
    for _ in range(4):
        data = [random.getrandbits(8) for _ in range(4)]
        assert await driver.transfer([(ADDR, [2, *data])], polling) == "done"
        assert target.memory[2:6] == data
        assert await driver.transfer([(ADDR, [2]), (ADDR, 4)], polling) == "done"
        assert driver.received[1] == data
        assert await driver.transfer([(0x33, [1, 2])], polling) == "error"
        assert target.log[-1] == "P"
    # After a timeout the driver writes only a STOP. The next transfer works once SCL is free.
    stuck = Device()
    bus.devices.append(stuck)
    await write(dut, DATA, ADDR << 1)
    await write(dut, COMMAND, 0x91)
    await cycles(dut, 100)
    while bus.scl:
        await cycles(dut, 1)
    stuck.scl_low = True
    await cycles(dut, 1000)
    await write(dut, COMMAND, 0x41)
    stuck.scl_low = False
    await cycles(dut, 1000)
    assert await read(dut, STATUS) == INTR
    assert target.log[-3:] == ["S", ADDR << 1, "P"]
    await write(dut, COMMAND, 0x01)
    assert await driver.transfer([(ADDR, [2]), (ADDR, 4)], polling) == "done"
    assert driver.received[1] == data


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_zephyr_driver(dut: HierarchyObject) -> None:
    """The register accesses of Zephyr's i2c_sifive.c work. It never clears the flag."""
    target = Target()
    await reset_dut(dut, target)

    async def run(bits: int, data: int | None = None) -> int:
        if data is not None:
            await write(dut, DATA, data, strb=1)
        await write(dut, COMMAND, bits, strb=1)
        return await wait_done(dut)

    for _ in range(4):
        data = [random.getrandbits(8) for _ in range(3)]
        assert not await run(WRITE | START, ADDR << 1) & NACK
        for byte in (5, *data[:2]):
            assert not await run(WRITE, byte) & NACK
        assert not await run(WRITE | STOP, data[2]) & NACK
        assert not await run(WRITE | START, ADDR << 1) & NACK
        assert not await run(WRITE, 5) & NACK
        assert not await run(WRITE | START, ADDR << 1 | 1) & NACK
        received = []
        for bits in (READ, READ, READ | SEND_NACK | STOP):
            await run(bits)
            received.append(await read(dut, DATA))
        assert received == data
        assert target.log[-1] == "P"


@cocotb.test(timeout_time=100, timeout_unit="ms")
async def test_random_transfers(dut: HierarchyObject) -> None:
    """Random messages to two targets, with stretching, slow lines and changes of speed."""
    targets = [Target(addr=0x11), Target(addr=0x6E)]
    bus = await reset_dut(dut, *targets)
    expected = [list(target.memory) for target in targets]
    for _ in range(40):
        prescale = random.choice((3, 4, 7, 11, 20))
        await set_speed(dut, bus, prescale, rise=random.randrange(prescale // 4 + 1))
        for target in targets:
            longest = random.choice((1, 10 * prescale))
            target.stretch = lambda longest=longest: random.randrange(longest)
            target.hold = random.randrange(prescale)
        for _ in range(random.randrange(1, 4)):
            index = random.randrange(2)
            target, memory = targets[index], expected[index]
            offset, count = random.randrange(16), random.randrange(1, 5)
            if random.getrandbits(1):
                data = [random.getrandbits(8) for _ in range(count)]
                assert not await write_bytes(dut, [offset, *data], target.addr) & NACK
                for i, byte in enumerate(data):
                    memory[(offset + i) % 16] = byte
            else:
                assert not await write_bytes(dut, [offset], target.addr) & NACK
                data = [memory[(offset + i) % 16] for i in range(count)]
                assert await read_bytes(dut, count, target.addr) == data
        await stop(dut)
        assert [target.memory for target in targets] == expected
