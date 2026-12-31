"""cocotb regression for soc_timer.

Expected times come from rdl/platform/timer.rdl: a counter restarts every load value + 2
clock cycles, and counter 1 sets the high time of the PWM output in the same way. Several
tests repeat the register accesses of the Linux and Zephyr drivers for this register layout.

`make timer-sim` runs the tests for several numbers of timers. Most use the last one.
"""

import random
from itertools import groupby

import cocotb
from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

CONTROL = (0x00, 0x10)
LOAD = (0x04, 0x14)
COUNT = (0x08, 0x18)
STRIDE = 0x100

DOWN, OUTPUT, RELOAD, HOLD, INTR_ENABLE = 0x002, 0x004, 0x010, 0x020, 0x040
ENABLE, INTR, PWM, ENABLE_ALL = 0x080, 0x100, 0x200, 0x400
STORED = DOWN | OUTPUT | RELOAD | HOLD | INTR_ENABLE | ENABLE | PWM

MAX = 0xFFFFFFFF
MAX_WAIT = 20

# What the drivers write.
ZEPHYR_TOP = INTR_ENABLE | RELOAD | OUTPUT | DOWN
ZEPHYR_ALARM = INTR_ENABLE | OUTPUT | DOWN
ZEPHYR_PWM = DOWN | OUTPUT | RELOAD | PWM
LINUX_PWM = OUTPUT | RELOAD | ENABLE | PWM


class Timer:
    """Register access to one timer, and its two outputs."""

    def __init__(self, dut: HierarchyObject, index: int | None = None) -> None:
        self.dut = dut
        self.index = len(dut.pwm_o) - 1 if index is None else index

    async def write(self, addr: int, data: int, strb: int = 0xF) -> None:
        _, error = await transfer(
            self.dut, self.index * STRIDE + addr, data=data, strb=strb, write=True
        )
        assert not error, f"write to {addr:#x} returned an error"

    async def read(self, addr: int) -> int:
        data, error = await transfer(self.dut, self.index * STRIDE + addr)
        assert not error, f"read of {addr:#x} returned an error"
        return data

    async def sample(self) -> tuple[int, int]:
        """Return the PWM output and the interrupt in the middle of the cycle, then finish it."""
        await FallingEdge(self.dut.clk_i)
        await ReadOnly()
        values = tuple(int(sig.value) >> self.index & 1 for sig in (self.dut.pwm_o, self.dut.irq_o))
        await RisingEdge(self.dut.clk_i)
        return values

    async def wait_irq(self, limit: int) -> int:
        """Return the number of cycles until the interrupt is high."""
        for count in range(limit):
            if (await self.sample())[1]:
                return count
        raise AssertionError(f"no interrupt within {limit} cycles")

    async def start_pwm(
        self, period: int, high: int, down: tuple[bool, bool] = (True, True)
    ) -> None:
        """Start a PWM output from standstill, as the drivers do."""
        base = [ZEPHYR_PWM if is_down else ZEPHYR_PWM & ~DOWN for is_down in down]
        for i, cycles in enumerate((period, high)):
            await self.write(LOAD[i], load_for(cycles, down[i]))
            await self.write(CONTROL[i], base[i] | HOLD)
        await self.write(CONTROL[0], base[0])
        await self.write(CONTROL[1], base[1] | ENABLE_ALL)


def load_for(cycles: int, down: bool = True) -> int:
    """The load value for a period or high time."""
    return cycles - 2 if down else MAX - (cycles - 2)


async def clock_cycles(dut: HierarchyObject, count: int) -> None:
    for _ in range(count):
        await RisingEdge(dut.clk_i)


async def pulse_reset(dut: HierarchyObject) -> None:
    dut.rst_ni.value = 0
    await clock_cycles(dut, 3)
    dut.rst_ni.value = 1
    await clock_cycles(dut, 1)


async def reset_dut(dut: HierarchyObject) -> None:
    """Start the clock, idle the bus and reset the DUT."""
    cocotb.start_soon(Clock(dut.clk_i, 10, unit="ns").start())
    dut.psel_i.value = 0
    dut.penable_i.value = 0
    dut.pwrite_i.value = 0
    dut.paddr_i.value = 0
    dut.pwdata_i.value = 0
    dut.pstrb_i.value = 0
    await pulse_reset(dut)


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


class PwmRecorder:
    """Record the PWM output in every cycle while the test uses the bus."""

    def __init__(self, timer: Timer) -> None:
        self.levels: list[int] = []
        self.task = cocotb.start_soon(self.run(timer))

    async def run(self, timer: Timer) -> None:
        while True:
            self.levels.append((await timer.sample())[0])

    def pulses(self) -> list[tuple[int, int]]:
        """Stop, and return (high cycles, cycles to the next rise) of every whole period."""
        self.task.cancel()
        runs = [(level, len(list(group))) for level, group in groupby(self.levels)]
        if runs and runs[0][0] == 0:
            runs = runs[1:]
        return [
            (runs[i][1], runs[i][1] + runs[i + 1][1]) for i in range(0, len(runs) - 2, 2)
        ]


@cocotb.test(timeout_time=100, timeout_unit="us")
async def reset_values(dut: HierarchyObject) -> None:
    """After reset every register is 0, the outputs are low and no interrupt is pending."""
    await reset_dut(dut)
    for index in range(len(dut.pwm_o)):
        timer = Timer(dut, index)
        for addr in (*CONTROL, *LOAD, *COUNT):
            assert await timer.read(addr) == 0, f"timer {index} register {addr:#x}"
        assert await timer.sample() == (0, 0)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def register_writes(dut: HierarchyObject) -> None:
    """Registers of all timers are independent, honor byte strobes and drop missing bits."""
    await reset_dut(dut)
    timers = [Timer(dut, index) for index in range(len(dut.pwm_o))]
    values = {
        (timer, addr): random.getrandbits(32) & ~(ENABLE | ENABLE_ALL if addr in CONTROL else 0)
        for timer in timers
        for addr in (*CONTROL, *LOAD)
    }
    for (timer, addr), value in values.items():
        await timer.write(addr, value)
    for (timer, addr), value in values.items():
        expected = value & STORED if addr in CONTROL else value
        assert await timer.read(addr) == expected, f"timer {timer.index} register {addr:#x}"

    expected = values[timers[0], LOAD[0]]
    for byte in range(4):
        lane = 0xFF << (8 * byte)
        expected = (expected & ~lane) | (0xAABBCCDD & lane)
        await timers[0].write(LOAD[0], 0xAABBCCDD, strb=1 << byte)
        assert await timers[0].read(LOAD[0]) == expected, f"byte {byte}"


@cocotb.test(timeout_time=100, timeout_unit="us")
async def unmapped_offsets(dut: HierarchyObject) -> None:
    """Offsets without a register and timers that do not exist return an error."""
    await reset_dut(dut)
    offsets = [index * STRIDE + addr for index in range(4) for addr in (0x0C, 0x1C, 0x20, 0xFC)]
    offsets += [index * STRIDE + LOAD[0] for index in range(len(dut.pwm_o), 16)]
    for addr in offsets:
        for is_write in (False, True):
            _, error = await transfer(dut, addr, data=MAX, strb=0xF * is_write, write=is_write)
            assert error, f"access to {addr:#x} returned no error"
    for index in range(len(dut.pwm_o)):
        assert await Timer(dut, index).read(LOAD[0]) == 0


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(counter=[0, 1], down=[False, True])
async def periodic_interrupt(dut: HierarchyObject, counter: int, down: bool) -> None:
    """With auto_reload the flag comes every load value + 2 cycles, however late it is cleared."""
    await reset_dut(dut)
    timer = Timer(dut)
    period = random.randrange(40, 80)
    control = INTR_ENABLE | RELOAD | (DOWN if down else 0)
    await timer.write(LOAD[counter], load_for(period, down))
    await timer.write(CONTROL[counter], control | HOLD)
    await timer.write(CONTROL[counter], control | ENABLE)
    elapsed = await timer.wait_irq(2 * period)
    assert elapsed == period - 1, "first event"
    for _ in range(6):
        late = random.randrange(period // 2)
        await clock_cycles(dut, late)
        await timer.write(CONTROL[counter], control | ENABLE | INTR)
        waited = await timer.wait_irq(2 * period)
        # The sample that saw the flag took one cycle and the write two.
        assert late + waited + 3 == period


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(counter=[0, 1], down=[False, True])
async def one_shot(dut: HierarchyObject, counter: int, down: bool) -> None:
    """Without auto_reload there is one event; the counter stays at its end until load is set."""
    await reset_dut(dut)
    timer = Timer(dut)
    control = INTR_ENABLE | (DOWN if down else 0)
    for cycles in (30, 47):
        await timer.write(LOAD[counter], load_for(cycles, down))
        await timer.write(CONTROL[counter], control | HOLD)
        assert await timer.read(COUNT[counter]) == load_for(cycles, down)
        await timer.write(CONTROL[counter], control | ENABLE)
        assert await timer.wait_irq(100) == cycles - 1
        await timer.write(CONTROL[counter], control | ENABLE | INTR)
        for _ in range(200):
            assert (await timer.sample())[1] == 0, "second event"
        assert await timer.read(COUNT[counter]) == (0 if down else MAX)


@cocotb.test(timeout_time=100, timeout_unit="us")
async def stop_and_resume(dut: HierarchyObject) -> None:
    """Clearing enable stops the counter and setting it resumes at the same value."""
    await reset_dut(dut)
    timer = Timer(dut)
    await timer.write(LOAD[0], 1000)
    await timer.write(CONTROL[0], DOWN | HOLD)
    await clock_cycles(dut, 5)
    assert await timer.read(COUNT[0]) == 1000, "load did not hold the counter"
    left = 1000
    for _ in range(5):
        run = random.randrange(20)
        await timer.write(CONTROL[0], DOWN | ENABLE)
        await clock_cycles(dut, run)
        await timer.write(CONTROL[0], DOWN)
        left -= run + 2  # the write that stops it takes two cycles
        for _ in range(2):
            assert await timer.read(COUNT[0]) == left


@cocotb.test(timeout_time=100, timeout_unit="us")
async def load_holds(dut: HierarchyObject) -> None:
    """While load is set an enabled counter raises no interrupt and starts no period."""
    await reset_dut(dut)
    timer = Timer(dut)
    for load in (0, 30):
        for i, value in enumerate((load, load + 5)):
            await timer.write(LOAD[i], value)
            await timer.write(CONTROL[i], ZEPHYR_PWM | INTR_ENABLE | ENABLE | HOLD)
        for _ in range(50):
            assert await timer.sample() == (0, 0)
        # The counter follows the load register meanwhile.
        await timer.write(LOAD[0], load + 7)
        assert await timer.read(COUNT[0]) == load + 7


@cocotb.test(timeout_time=100, timeout_unit="us")
@cocotb.parametrize(written=[0, 1])
async def enable_all(dut: HierarchyObject, written: int) -> None:
    """enable_all in either register starts both counters in the same cycle and reads 0."""
    await reset_dut(dut)
    timer = Timer(dut)
    for i in range(2):
        await timer.write(LOAD[i], 1000)
        await timer.write(CONTROL[i], DOWN | HOLD)
        await timer.write(CONTROL[i], DOWN)
    await timer.write(CONTROL[written], DOWN | ENABLE_ALL)
    await clock_cycles(dut, 10)
    first = await timer.read(COUNT[0])
    assert await timer.read(COUNT[1]) == first - 2, "the reads are two cycles apart"
    assert first < 1000
    for i in range(2):
        assert await timer.read(CONTROL[i]) == DOWN | ENABLE
    # Writing back what was read must not start a counter that software has stopped.
    await timer.write(CONTROL[1 - written], DOWN)
    await timer.write(CONTROL[written], await timer.read(CONTROL[written]))
    assert await timer.read(CONTROL[1 - written]) == DOWN


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def event_during_clear(dut: HierarchyObject) -> None:
    """For any alignment of a clear, an event is never lost, and one flag leaves the other."""
    await reset_dut(dut)
    timer = Timer(dut)
    period = 12
    control = DOWN | RELOAD | INTR_ENABLE
    for delay in range(period):
        await timer.write(LOAD[0], load_for(period))
        await timer.write(CONTROL[0], control | HOLD | INTR)
        await timer.write(CONTROL[0], control | ENABLE)
        start = cocotb.utils.get_sim_time("ns")
        await timer.wait_irq(2 * period)
        await clock_cycles(dut, delay)
        await timer.write(CONTROL[0], control | ENABLE | INTR)
        cleared = round((cocotb.utils.get_sim_time("ns") - start) / 10)
        # Flags set in the cycle of the clear or later, up to the cycle that is sampled. The
        # n-th flag is set in the cycle n * period - 2 after the start.
        first = -(-(cleared - 1 + 2) // period)
        expected = int(first * period - 2 <= cleared - 1)
        assert (await timer.sample())[1] == expected, f"clear {delay} cycles after the event"

    await timer.write(CONTROL[0], INTR | HOLD)
    for i in range(2):
        await timer.write(CONTROL[i], DOWN | ENABLE)  # both expire at once
    await clock_cycles(dut, 5)
    await timer.write(CONTROL[0], INTR)
    assert await timer.read(CONTROL[0]) == 0
    assert await timer.read(CONTROL[1]) == DOWN | ENABLE | INTR


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def interrupt_enable(dut: HierarchyObject) -> None:
    """Each timer raises only its own interrupt, and only for an enabled counter."""
    await reset_dut(dut)
    for index in range(len(dut.irq_o)):
        timer = Timer(dut, index)
        for counter in range(2):
            await timer.write(CONTROL[counter], DOWN | ENABLE)
            await clock_cycles(dut, 5)
            assert await timer.read(CONTROL[counter]) & INTR
            assert int(dut.irq_o.value) == 0
            await timer.write(CONTROL[counter], INTR_ENABLE)
            await timer.sample()
            assert int(dut.irq_o.value) == 1 << index
            await timer.write(CONTROL[counter], INTR)
            await timer.sample()
            assert int(dut.irq_o.value) == 0


@cocotb.test(timeout_time=5, timeout_unit="ms")
@cocotb.parametrize(down0=[False, True], down1=[False, True])
async def pwm_times(dut: HierarchyObject, down0: bool, down1: bool) -> None:
    """Every period and high time is exact from the first one, down to the shortest."""
    await reset_dut(dut)
    timer = Timer(dut)
    pairs = [(3, 2), (4, 2), (4, 3), (60, 2), (60, 59)]
    for _ in range(15):
        period = random.randrange(4, 80)
        pairs.append((period, random.randrange(2, period)))
    for period, high in pairs:
        for i in range(2):
            await timer.write(CONTROL[i], 0)
        assert (await timer.sample())[0] == 0, "high outside PWM mode"
        recorder = PwmRecorder(timer)
        await timer.start_pwm(period, high, (down0, down1))
        await clock_cycles(dut, 6 * period)
        pulses = recorder.pulses()
        assert len(pulses) >= 4
        assert set(pulses) == {(high, period)}, f"{high}/{period}: {pulses}"


@cocotb.test(timeout_time=1, timeout_unit="ms")
@cocotb.parametrize(down=[False, True])
async def pwm_limits(dut: HierarchyObject, down: bool) -> None:
    """A high time equal to the period keeps the output low, a longer one keeps it high."""
    await reset_dut(dut)
    timer = Timer(dut)
    for period in (2, 3, 25):
        for extra, level in ((0, 0), (1, 1), (2, 1), (1000, 1)):
            for i in range(2):
                await timer.write(CONTROL[i], 0)
            await timer.start_pwm(period, period + extra, (down, down))
            await clock_cycles(dut, 2)
            for _ in range(5 * period):
                assert (await timer.sample())[0] == level, f"{period + extra}/{period}"


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def pwm_mode_bits(dut: HierarchyObject) -> None:
    """The output needs pwm and output_enable in both counters."""
    await reset_dut(dut)
    timer = Timer(dut)
    await timer.start_pwm(20, 30)
    for counter in (0, 1):
        for bit in (PWM, OUTPUT):
            await clock_cycles(dut, 50)
            assert (await timer.sample())[0] == 1
            await timer.write(CONTROL[counter], (ZEPHYR_PWM | ENABLE) & ~bit)
            await clock_cycles(dut, 2)
            for _ in range(50):
                assert (await timer.sample())[0] == 0, f"counter {counter} without {bit:#x}"
            await timer.write(CONTROL[counter], ZEPHYR_PWM | ENABLE)


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def pwm_output_enable(dut: HierarchyObject) -> None:
    """The pin is driven in PWM mode only, and driven low for a cycle before it is let go."""
    await reset_dut(dut)
    timer = Timer(dut)

    async def driven() -> bool:
        await FallingEdge(dut.clk_i)
        await ReadOnly()
        value = int(dut.pwm_oe_o.value)
        await RisingEdge(dut.clk_i)
        assert value & ~(1 << timer.index) == 0, "another output is driven"
        return value != 0

    assert not await driven()
    await timer.write(LOAD[0], 5)
    await timer.write(CONTROL[0], ZEPHYR_TOP | ENABLE)
    for _ in range(30):
        assert not await driven(), "driven by a plain timer"

    await timer.start_pwm(20, 30)
    for load, control in ((18, ENABLE), (3, ENABLE), (3, HOLD), (3, 0), (3, ENABLE)):
        await timer.write(LOAD[1], load)
        await timer.write(CONTROL[1], ZEPHYR_PWM | control)
        for _ in range(50):
            assert await driven(), f"not driven with load {load}, control {control:#x}"

    await timer.start_pwm(20, 30)
    await clock_cycles(dut, 50)
    trace: list[tuple[int, int]] = []

    async def record() -> None:
        while True:
            await FallingEdge(dut.clk_i)
            await ReadOnly()
            trace.append(
                tuple(int(sig.value) >> timer.index & 1 for sig in (dut.pwm_oe_o, dut.pwm_o))
            )

    recorder = cocotb.start_soon(record())
    await timer.write(CONTROL[0], 0)
    await clock_cycles(dut, 10)
    recorder.cancel()
    assert [pins for pins, _ in groupby(trace)] == [(1, 1), (1, 0), (0, 0)]


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def pwm_change_while_running(dut: HierarchyObject) -> None:
    """A new load value takes effect at the next period, without a period that has neither."""
    await reset_dut(dut)
    timer = Timer(dut)
    period, high = 40, 11
    await timer.start_pwm(period, high)
    await clock_cycles(dut, 2)
    for _ in range(60):
        new_high = random.choice([2, period - 1, period, period + 5, random.randrange(2, period)])
        recorder = PwmRecorder(timer)
        await clock_cycles(dut, random.randrange(2 * period))
        await timer.write(LOAD[1], load_for(new_high))
        await clock_cycles(dut, 4 * period)
        levels = recorder.levels
        recorder.pulses()

        def shown(cycles: int) -> int:
            return 0 if cycles == period else min(cycles, period)

        # Cut the record into periods at every possible start: with the right one, each
        # period has the old high time or the new one, and never the old one after the new.
        def fits(start: int) -> bool:
            is_new = False
            for at in range(start, len(levels) - period, period):
                part = levels[at : at + period]
                ones = sum(part)
                if part != [1] * ones + [0] * (period - ones):
                    return False
                if is_new and ones != shown(new_high):
                    return False
                if ones not in (shown(high), shown(new_high)):
                    return False
                is_new = is_new or ones == shown(new_high)
            return is_new

        assert any(fits(start) for start in range(period)), f"{high} to {new_high}: {levels}"
        high = new_high


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def pwm_interrupts(dut: HierarchyObject) -> None:
    """In PWM mode counter 0 reports each period and counter 1 the end of each pulse."""
    await reset_dut(dut)
    timer = Timer(dut)
    await timer.start_pwm(50, 20)
    for counter in (0, 1):
        for _ in range(4):
            await timer.write(CONTROL[counter], ZEPHYR_PWM | ENABLE | INTR)
            assert not await timer.read(CONTROL[counter]) & INTR
            await clock_cycles(dut, 50)
            assert await timer.read(CONTROL[counter]) & INTR


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def timers_are_independent(dut: HierarchyObject) -> None:
    """All timers produce their own PWM signal at the same time."""
    await reset_dut(dut)
    timers = [Timer(dut, index) for index in range(len(dut.pwm_o))]
    settings = [(random.randrange(20, 60), random.randrange(2, 20)) for _ in timers]
    for timer, setting in zip(timers, settings):
        await timer.start_pwm(*setting)
    recorders = [PwmRecorder(timer) for timer in timers]
    await clock_cycles(dut, 400)
    for recorder, (period, high) in zip(recorders, settings):
        assert set(recorder.pulses()[1:]) == {(high, period)}


@cocotb.test(timeout_time=100, timeout_unit="us")
async def reset_while_running(dut: HierarchyObject) -> None:
    """Reset stops the counters, drops the interrupt and makes the output low."""
    await reset_dut(dut)
    timer = Timer(dut)
    await timer.start_pwm(20, 25)
    await timer.write(CONTROL[0], ZEPHYR_PWM | ENABLE | INTR_ENABLE)
    await clock_cycles(dut, 40)
    assert await timer.sample() == (1, 1)
    await pulse_reset(dut)
    for _ in range(50):
        assert await timer.sample() == (0, 0)
    assert await timer.read(COUNT[0]) == 0


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def linux_pwm_driver(dut: HierarchyObject) -> None:
    """The accesses of pwm-xilinx.c, which leaves the counters counting up."""
    await reset_dut(dut)
    timer = Timer(dut)

    async def apply(period: int, duty: int, enabled: bool = True) -> None:
        duty = min(duty, period - 1)
        if duty < 2:
            duty = period
        control = [await timer.read(addr) for addr in CONTROL]
        for i, cycles in enumerate((period, duty)):
            await timer.write(LOAD[i], load_for(cycles, bool(control[i] & DOWN)))
        if not enabled:
            for addr in CONTROL:
                await timer.write(addr, 0)
        elif any(value & (LINUX_PWM | HOLD | 1) != LINUX_PWM for value in control):
            for addr, value in zip(CONTROL, control):
                await timer.write(addr, value | HOLD)
            await timer.write(CONTROL[0], LINUX_PWM & ~ENABLE)
            await timer.write(CONTROL[1], LINUX_PWM | ENABLE_ALL)

    await apply(50, 0)
    for _ in range(200):
        assert (await timer.sample())[0] == 0, "0 % is not low"
    for period, duty in ((50, 20), (50, 49), (30, 10)):
        await apply(period, duty)
        await clock_cycles(dut, 100)
        recorder = PwmRecorder(timer)
        await clock_cycles(dut, 5 * period)
        assert set(recorder.pulses()[1:]) == {(duty, period)}
    await apply(30, 10, enabled=False)
    for _ in range(100):
        assert (await timer.sample())[0] == 0, "not low while disabled"
    recorder = PwmRecorder(timer)
    await apply(40, 5)
    await clock_cycles(dut, 200)
    assert set(recorder.pulses()) == {(5, 40)}


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def zephyr_pwm_driver(dut: HierarchyObject) -> None:
    """The accesses of pwm_xlnx_axi_timer.c, with one counter stopped for 0 % and 100 %."""
    await reset_dut(dut)
    timer = Timer(dut)

    async def set_cycles(period: int, pulse: int) -> None:
        control = [ZEPHYR_PWM, ZEPHYR_PWM]
        if pulse == 0:
            control[1] |= ENABLE
        elif pulse == period:
            control[0] |= ENABLE
        else:
            for addr in CONTROL:
                await timer.write(addr, ZEPHYR_PWM)
            for i, cycles in enumerate((period, pulse)):
                await timer.write(LOAD[i], cycles - 2)
                await timer.write(CONTROL[i], ZEPHYR_PWM | HOLD)
            control[1] |= ENABLE_ALL
        for addr, value in zip(CONTROL, control):
            await timer.write(addr, value)

    period = 60
    pulses = [0, period, 0, 20, period, 45, 0, 7, 0, period, 0]
    pulses += [random.choice([0, period, random.randrange(2, period)]) for _ in range(30)]
    for pulse in pulses:
        await set_cycles(period, pulse)
        await clock_cycles(dut, random.randrange(period, 3 * period))
        recorder = PwmRecorder(timer)
        await clock_cycles(dut, 4 * period)
        if pulse in (0, period):
            assert set(recorder.levels) == {int(pulse == period)}, f"{pulse}/{period}"
            recorder.task.cancel()
        else:
            assert set(recorder.pulses()[1:]) == {(pulse, period)}


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def zephyr_counter_driver(dut: HierarchyObject) -> None:
    """The accesses of counter_xlnx_axi_timer.c: a periodic counter 0 and alarms on counter 1."""
    await reset_dut(dut)
    timer = Timer(dut)
    alarms = tops = 0

    async def service() -> None:
        """Its interrupt handler."""
        nonlocal alarms, tops
        if await timer.read(CONTROL[1]) & INTR:
            await timer.write(CONTROL[1], ZEPHYR_ALARM | INTR)
            alarms += 1
        value = await timer.read(CONTROL[0])
        if value & INTR:
            await timer.write(CONTROL[0], value)
            tops += 1

    async def run(count: int) -> None:
        for _ in range(count):
            if (await timer.sample())[1]:
                await service()

    await timer.write(LOAD[0], MAX)
    await timer.write(CONTROL[0], ZEPHYR_TOP | HOLD)
    await timer.write(CONTROL[1], ZEPHYR_ALARM)

    # An alarm set before the start begins to count with counter 0.
    await timer.write(LOAD[1], 100)
    await timer.write(CONTROL[1], ZEPHYR_ALARM | HOLD)
    await timer.write(CONTROL[1], ZEPHYR_ALARM)
    await run(200)
    assert alarms == 0
    await timer.write(CONTROL[0], ZEPHYR_TOP | ENABLE | ENABLE_ALL)
    assert await timer.wait_irq(200) == 101
    await service()
    assert (alarms, tops) == (1, 0)
    assert MAX - 120 < await timer.read(COUNT[0]) < MAX - 100

    # A new top value restarts counter 0.
    control = await timer.read(CONTROL[0])
    assert control == ZEPHYR_TOP | ENABLE
    await timer.write(LOAD[0], 298)
    await timer.write(CONTROL[0], control | HOLD)
    await timer.write(CONTROL[0], control)
    await run(1000)
    assert (alarms, tops) == (1, 3), "the alarm came back, or the period is wrong"

    # An alarm while counter 0 runs.
    await timer.write(LOAD[1], 50)
    await timer.write(CONTROL[1], ZEPHYR_ALARM | HOLD)
    await timer.write(CONTROL[1], ZEPHYR_ALARM | ENABLE)
    await run(1000)
    assert alarms == 2

    # Stop.
    await timer.write(CONTROL[1], ZEPHYR_ALARM)
    await timer.write(CONTROL[0], ZEPHYR_TOP)
    before = tops
    await run(1000)
    assert (alarms, tops) == (2, before)
