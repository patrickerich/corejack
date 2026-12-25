"""cocotb regression for soc_gpio.

Covers the register interface (reset values, byte writes, set and clear,
unmapped offsets), the input path, every interrupt trigger, and the rule that
an event is never lost to a simultaneous clear. The last test compares a random
run, cycle by cycle, with a model written from rdl/platform/gpio.rdl.

The tests need at least two pins. `make gpio-sim` runs them for several counts.
"""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

DATA_IN = 0x00
DATA_OUT = 0x04
DATA_OUT_SET = 0x08
DATA_OUT_CLEAR = 0x0C
OUT_ENABLE = 0x10
INTR_STATE = 0x14
INTR_ENABLE = 0x18
INTR_RISE = 0x1C
INTR_FALL = 0x20
INTR_HIGH = 0x24
INTR_LOW = 0x28
NUM_PINS = 0x2C

PLAIN_REGS = (DATA_OUT, OUT_ENABLE, INTR_ENABLE, INTR_RISE, INTR_FALL, INTR_HIGH, INTR_LOW)
ALL_REGS = (DATA_IN, INTR_STATE, DATA_OUT_SET, DATA_OUT_CLEAR, *PLAIN_REGS)

MAX_WAIT = 20
# Clock edges from a pin change until data_in and intr_state show it.
SYNC_CYCLES = 2
EVENT_CYCLES = SYNC_CYCLES + 1


def pin_mask(dut: HierarchyObject) -> int:
    """The register bits of the pins this build has."""
    return (1 << len(dut.gpio_i)) - 1


async def reset_dut(dut: HierarchyObject, pins: int = 0) -> None:
    """Start the clock, idle the bus and reset the DUT."""
    cocotb.start_soon(Clock(dut.clk_i, 10, unit="ns").start())
    dut.psel_i.value = 0
    dut.penable_i.value = 0
    dut.pwrite_i.value = 0
    dut.paddr_i.value = 0
    dut.pwdata_i.value = 0
    dut.pstrb_i.value = 0
    dut.gpio_i.value = pins
    await pulse_reset(dut)


async def pulse_reset(dut: HierarchyObject) -> None:
    dut.rst_ni.value = 0
    await cycles(dut, 3)
    dut.rst_ni.value = 1
    await cycles(dut, 1)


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


async def sample(dut: HierarchyObject) -> tuple[int, int, int]:
    """Return gpio_o, gpio_oe_o and irq_o in the middle of the cycle, then finish it."""
    await FallingEdge(dut.clk_i)
    await ReadOnly()
    values = int(dut.gpio_o.value), int(dut.gpio_oe_o.value), int(dut.irq_o.value)
    await RisingEdge(dut.clk_i)
    return values


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_reset_values(dut: HierarchyObject) -> None:
    """After reset every pin is an undriven input and no interrupt is pending."""
    mask = pin_mask(dut)
    await reset_dut(dut, pins=mask)
    assert await sample(dut) == (0, 0, 0)
    for addr in ALL_REGS:
        expected = mask if addr == DATA_IN else 0
        assert await read(dut, addr) == expected, f"register {addr:#x}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_num_pins(dut: HierarchyObject) -> None:
    """num_pins gives the number of pins and is read-only."""
    await reset_dut(dut)
    assert await read(dut, NUM_PINS) == len(dut.gpio_i)
    await write(dut, NUM_PINS, 0xFFFFFFFF)
    assert await read(dut, NUM_PINS) == len(dut.gpio_i)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_register_writes(dut: HierarchyObject) -> None:
    """Registers are independent, honor byte strobes, and only have bits for real pins."""
    mask = pin_mask(dut)
    await reset_dut(dut)
    values = {addr: random.getrandbits(32) for addr in PLAIN_REGS}
    for addr, value in values.items():
        await write(dut, addr, value)
    for addr, value in values.items():
        assert await read(dut, addr) == value & mask, f"register {addr:#x}"

    for addr in PLAIN_REGS:
        await write(dut, addr, 0xFFFFFFFF)
        assert await read(dut, addr) == mask, f"register {addr:#x}"

    expected = 0x12345678
    await write(dut, OUT_ENABLE, expected)
    for byte in range(4):
        lane = 0xFF << (8 * byte)
        expected = (expected & ~lane) | (0xAABBCCDD & lane)
        await write(dut, OUT_ENABLE, 0xAABBCCDD, strb=1 << byte)
        assert await read(dut, OUT_ENABLE) == expected & mask, f"byte {byte}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_outputs(dut: HierarchyObject) -> None:
    """data_out and out_enable reach the pins; set and clear change only the written bits."""
    mask = pin_mask(dut)
    await reset_dut(dut)
    await write(dut, DATA_OUT, 0x00F000F1)
    await write(dut, OUT_ENABLE, 0x0FF00FF2)
    assert await sample(dut) == (0x00F000F1 & mask, 0x0FF00FF2 & mask, 0)

    await write(dut, DATA_OUT_SET, 0x80010002)
    assert await read(dut, DATA_OUT) == 0x80F100F3 & mask
    await write(dut, DATA_OUT_CLEAR, 0x80100011)
    assert await read(dut, DATA_OUT) == 0x00E100E2 & mask
    expected = 0x00E100E2
    for byte in range(4):
        lane = 0xFF << (8 * byte)
        await write(dut, DATA_OUT_SET, 0xFFFFFFFF, strb=1 << byte)
        assert await read(dut, DATA_OUT) == (expected | lane) & mask, f"byte {byte}"
        expected &= ~lane
        await write(dut, DATA_OUT_CLEAR, 0xFFFFFFFF, strb=1 << byte)
        assert await sample(dut) == (expected & mask, 0x0FF00FF2 & mask, 0), f"byte {byte}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_unmapped_offsets(dut: HierarchyObject) -> None:
    """Offsets without a register return an error and change nothing, up to the window end."""
    mask = pin_mask(dut)
    await reset_dut(dut)
    await write(dut, DATA_OUT, 0x5A5A5A5A)
    for addr in (0x30, 0x34, 0x40, 0x44, 0x100, 0x804, 0xFFC):
        _, error = await transfer(dut, addr)
        assert error, f"read of {addr:#x} returned no error"
        _, error = await transfer(dut, addr, data=0xFFFFFFFF, strb=0xF, write=True)
        assert error, f"write to {addr:#x} returned no error"
    assert await read(dut, DATA_OUT) == 0x5A5A5A5A & mask


@cocotb.test(timeout_time=100, timeout_unit="us")
@cocotb.parametrize(
    (("trigger", "before", "event_pins", "after"), [
        (INTR_RISE, 0x0, 0x1, 0x1),
        (INTR_FALL, 0x1, 0x0, 0x0),
        (INTR_HIGH, 0x0, 0x1, 0x0),
        (INTR_LOW, 0x1, 0x0, 0x1),
    ])
)
async def test_trigger(
    dut: HierarchyObject, trigger: int, before: int, event_pins: int, after: int
) -> None:
    """A pin sets its flag only on the chosen event, and the flag stays until cleared."""
    await reset_dut(dut, pins=before)
    await cycles(dut, EVENT_CYCLES)
    await write(dut, trigger, 0x1)
    await write(dut, INTR_ENABLE, 0x1)
    await cycles(dut, EVENT_CYCLES)
    assert await read(dut, INTR_STATE) == 0

    dut.gpio_i.value = event_pins
    for _ in range(EVENT_CYCLES):
        assert (await sample(dut))[2] == 0, "interrupt before the synchronizer delay"
    assert (await sample(dut))[2] == 1

    dut.gpio_i.value = after
    await cycles(dut, EVENT_CYCLES)
    assert await read(dut, INTR_STATE) == 0x1, "flag did not stay set"
    await write(dut, INTR_STATE, 0xFFFFFFFE)
    assert await read(dut, INTR_STATE) == 0x1, "clearing other pins cleared this one"
    await write(dut, INTR_STATE, 0x1)
    assert await read(dut, INTR_STATE) == 0
    assert (await sample(dut))[2] == 0


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_interrupt_enable(dut: HierarchyObject) -> None:
    """A masked pin records its event but does not interrupt until it is enabled."""
    await reset_dut(dut)
    await write(dut, INTR_RISE, 0x0003)
    await write(dut, INTR_ENABLE, 0x0002)
    dut.gpio_i.value = 0x0001
    await cycles(dut, EVENT_CYCLES)
    assert await read(dut, INTR_STATE) == 0x0001
    assert (await sample(dut))[2] == 0
    await write(dut, INTR_ENABLE, 0x0003)
    assert (await sample(dut))[2] == 1


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_active_level(dut: HierarchyObject) -> None:
    """An active level cannot be cleared itself, but does not block clearing other pins."""
    await reset_dut(dut)
    await write(dut, INTR_HIGH, 0x0001)
    await write(dut, INTR_RISE, 0x0002)
    dut.gpio_i.value = 0x0003
    await cycles(dut, EVENT_CYCLES)
    assert await read(dut, INTR_STATE) == 0x0003
    await write(dut, INTR_STATE, 0x0003)
    assert await read(dut, INTR_STATE) == 0x0001
    dut.gpio_i.value = 0
    await cycles(dut, EVENT_CYCLES)
    await write(dut, INTR_STATE, 0x0001)
    assert await read(dut, INTR_STATE) == 0


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_event_during_clear(dut: HierarchyObject) -> None:
    """For any alignment, a new event survives a clear and does not cancel it for other pins."""
    await reset_dut(dut)
    await write(dut, INTR_RISE, 0x0003)
    for delay in range(8):
        # Pin 0 has a pending flag. Pin 1 rises some cycles before or after the clear.
        dut.gpio_i.value = 0x0001
        await cycles(dut, EVENT_CYCLES)
        assert await read(dut, INTR_STATE) == 0x0001

        async def late_event(wait: int) -> None:
            await cycles(dut, wait)
            dut.gpio_i.value = 0x0003

        event = cocotb.start_soon(late_event(delay))
        await cycles(dut, 3)
        await write(dut, INTR_STATE, 0x0001)
        await event
        await cycles(dut, EVENT_CYCLES)
        assert await read(dut, INTR_STATE) == 0x0002, f"event {delay} cycles in"

        dut.gpio_i.value = 0
        await cycles(dut, EVENT_CYCLES)
        await write(dut, INTR_STATE, 0xFFFFFFFF)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def test_reset_while_active(dut: HierarchyObject) -> None:
    """Reset releases the pins and drops pending interrupts."""
    mask = pin_mask(dut)
    await reset_dut(dut)
    await write(dut, DATA_OUT, 0xFFFFFFFF)
    await write(dut, OUT_ENABLE, 0xFFFFFFFF)
    await write(dut, INTR_LOW, 0xFFFFFFFF)
    await write(dut, INTR_ENABLE, 0xFFFFFFFF)
    assert await sample(dut) == (mask, mask, 1)
    await pulse_reset(dut)
    assert await sample(dut) == (0, 0, 0)
    assert await read(dut, INTR_STATE) == 0


class Model:
    """soc_gpio as rdl/platform/gpio.rdl describes it, one step per clock edge."""

    def __init__(self, num_pins: int) -> None:
        self.num_pins = num_pins
        self.regs = dict.fromkeys(PLAIN_REGS, 0)
        self.state = 0
        # Pin levels at the last clock edges, newest first.
        self.history = [0] * (SYNC_CYCLES + 1)

    @property
    def data_in(self) -> int:
        return self.history[SYNC_CYCLES - 1]

    def step(self, pins: int, access: tuple[int, int] | None) -> None:
        """Advance one edge. access is the register write that takes effect on it."""
        now, last = self.history[SYNC_CYCLES - 1], self.history[SYNC_CYCLES]
        events = 0
        for pin in range(self.num_pins):
            bit = 1 << pin
            high, was_high = bool(now & bit), bool(last & bit)
            if (
                (self.regs[INTR_RISE] & bit and high and not was_high)
                or (self.regs[INTR_FALL] & bit and was_high and not high)
                or (self.regs[INTR_HIGH] & bit and high)
                or (self.regs[INTR_LOW] & bit and not high)
            ):
                events |= bit
        if access:
            addr, data = access
            data &= (1 << self.num_pins) - 1
            if addr == INTR_STATE:
                self.state &= ~data
            elif addr == DATA_OUT_SET:
                self.regs[DATA_OUT] |= data
            elif addr == DATA_OUT_CLEAR:
                self.regs[DATA_OUT] &= ~data
            elif addr in self.regs:
                self.regs[addr] = data
        self.state |= events
        self.history = [pins, *self.history[:-1]]


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_random_against_model(dut: HierarchyObject) -> None:
    """Outputs, interrupt and read data match the model through random pins and accesses."""
    await reset_dut(dut)
    num_pins = len(dut.gpio_i)
    model = Model(num_pins)
    pins = 0
    reads = interrupts = 0
    addr = data = 0
    is_write = False
    phase = "idle"
    for _ in range(5000):
        # Drive this cycle.
        if random.random() < 0.3:
            pins ^= 1 << random.randrange(num_pins)
        dut.gpio_i.value = pins
        if phase == "idle" and random.random() < 0.7:
            phase = "setup"
            addr = random.choice(ALL_REGS)
            data = random.getrandbits(32) & random.getrandbits(32)
            is_write = random.random() < 0.6
            dut.paddr_i.value = addr
            dut.pwdata_i.value = data
            dut.pstrb_i.value = 0xF if is_write else 0
            dut.pwrite_i.value = int(is_write)
        dut.psel_i.value = int(phase != "idle")
        dut.penable_i.value = int(phase == "access")

        # Compare what this cycle shows.
        await FallingEdge(dut.clk_i)
        await ReadOnly()
        irq = int(bool(model.state & model.regs[INTR_ENABLE]))
        assert int(dut.gpio_o.value) == model.regs[DATA_OUT]
        assert int(dut.gpio_oe_o.value) == model.regs[OUT_ENABLE]
        assert int(dut.irq_o.value) == irq
        interrupts += irq
        access = None
        if phase == "access":
            assert dut.pready_o.value == 1 and dut.pslverr_o.value == 0
            if is_write:
                access = (addr, data)
            else:
                expected = {DATA_IN: model.data_in, INTR_STATE: model.state, **model.regs}
                assert int(dut.prdata_o.value) == expected.get(addr, 0), f"read of {addr:#x}"
                reads += 1

        await RisingEdge(dut.clk_i)
        model.step(pins, access)
        phase = {"idle": "idle", "setup": "access", "access": "idle"}[phase]
    assert reads > 200 and 0 < interrupts < 5000, "the random run exercised too little"
