"""VeeR EL2 debug, driven through the JTAG pins the way a debugger drives it.

VeeR EL2 does not use riscv-dbg's debug module. The platform's JTAG front end
(dmi_jtag) hands its DMI requests to VeeR's own debug module, which halts the
core in place, reads and writes its registers by abstract command, reaches
memory through its own bus port and resets the core by itself. This test walks
that whole path:

- the JTAG front end answers as it does for every other core (IDCODE, dtmcs);
- halt, then register access by abstract command;
- memory access both ways VeeR offers it, abstract command and system bus;
- a program written by the debugger runs after a resume and stops on a halt;
- ndmreset resets the core alone: memory stays reachable while it is held, the
  core's AXI link is isolated and comes back, the core halts at its reset
  vector and runs a program afterwards.

Nothing is preloaded into RAM. Until the first halt the core takes illegal
instruction traps on the zeroes it fetches, which is as good a workload as any
for a halt request.
"""

from cocotb.clock import Clock
from cocotb.handle import HierarchyObject
from cocotb.triggers import ReadOnly, RisingEdge, Timer
import cocotb

CLK_PERIOD_NS = 20
# TCK is several times slower than the SoC clock, as on the boards.
TCK_HALF_PERIOD_NS = 3 * CLK_PERIOD_NS
# Run-Test/Idle cycles between a DMI request and collecting its answer. The
# request crosses to the SoC clock and the answer crosses back in this time.
DMI_IDLE_CYCLES = 12

IR_IDCODE = 0x01
IR_DTMCS = 0x10
IR_DMI = 0x11
IR_LENGTH = 5

DMI_OP_READ = 1
DMI_OP_WRITE = 2

DM_DATA0 = 0x04
DM_DATA1 = 0x05
DM_DMCONTROL = 0x10
DM_DMSTATUS = 0x11
DM_ABSTRACTCS = 0x16
DM_COMMAND = 0x17
DM_SBCS = 0x38
DM_SBADDRESS0 = 0x39
DM_SBDATA0 = 0x3C

DMCONTROL_DMACTIVE = 1 << 0
DMCONTROL_NDMRESET = 1 << 1
DMCONTROL_ACKHAVERESET = 1 << 28
DMCONTROL_RESUMEREQ = 1 << 30
DMCONTROL_HALTREQ = 1 << 31

DMSTATUS_ALLHALTED = 1 << 9
DMSTATUS_ALLRUNNING = 1 << 11
DMSTATUS_ALLUNAVAIL = 1 << 13
DMSTATUS_ALLRESUMEACK = 1 << 17
DMSTATUS_ALLHAVERESET = 1 << 19

ABSTRACTCS_BUSY = 1 << 12
ABSTRACTCS_CMDERR = 0x7 << 8

# Access register: 32-bit, transfer. Access memory: 32-bit.
COMMAND_REG = (0 << 24) | (2 << 20) | (1 << 17)
COMMAND_MEM = (2 << 24) | (2 << 20)
COMMAND_WRITE = 1 << 16

REG_DPC = 0x7B1
REG_T0 = 0x1005

# sbcs: 32-bit access, read on address write. sberror is write-one-to-clear.
SBCS_SBACCESS32 = 2 << 17
SBCS_SBREADONADDR = 1 << 20
SBCS_SBBUSY = 1 << 21
SBCS_SBERROR = 0x7 << 12

RAM_BASE = 0x8000_0000
BOOT_ADDR = RAM_BASE + 0x80
PROGRAM_ADDR = RAM_BASE + 0x100
RESULT_ADDR = RAM_BASE + 0x200
RESULT_VALUE = 0x1234_5678

# Stores RESULT_VALUE at RESULT_ADDR, then spins.
PROGRAM = [
    0x8000_02B7,  # lui   t0, 0x80000
    0x2002_8293,  # addi  t0, t0, 0x200
    0x1234_5337,  # lui   t1, 0x12345
    0x6783_0313,  # addi  t1, t1, 0x678
    0x0062_A023,  # sw    t1, 0(t0)
    0x0000_006F,  # j     .
]
PROGRAM_SPIN_ADDR = PROGRAM_ADDR + 4 * (len(PROGRAM) - 1)

POLL_LIMIT = 50


class Jtag:
    """Bit-level JTAG driver for the single TAP on the testbench pins."""

    def __init__(self, dut) -> None:
        self.dut = dut
        self.ir = None

    async def _clock(self, tms: int, tdi: int = 0) -> int:
        """One TCK cycle. Returns TDO as the TAP presents it before the rising edge."""
        self.dut.dbg_jtag_tms.value = tms
        self.dut.dbg_jtag_tdi.value = tdi
        await Timer(TCK_HALF_PERIOD_NS, unit="ns")
        tdo = int(self.dut.dbg_jtag_tdo.value)
        self.dut.dbg_jtag_tck.value = 1
        await Timer(TCK_HALF_PERIOD_NS, unit="ns")
        self.dut.dbg_jtag_tck.value = 0
        return tdo

    async def reset(self) -> None:
        """Release TRST and walk to Run-Test/Idle through Test-Logic-Reset."""
        self.dut.dbg_jtag_trst_n.value = 1
        for _ in range(6):
            await self._clock(tms=1)
        await self._clock(tms=0)
        self.ir = None

    async def idle(self, cycles: int) -> None:
        for _ in range(cycles):
            await self._clock(tms=0)

    async def _shift(self, value: int, length: int) -> int:
        """Shift `length` bits, LSB first, from Shift-xR. Leaves in Run-Test/Idle."""
        captured = 0
        for i in range(length):
            last = i == length - 1
            captured |= (await self._clock(tms=int(last), tdi=(value >> i) & 1)) << i
        await self._clock(tms=1)  # Exit1 -> Update
        await self._clock(tms=0)  # Update -> Run-Test/Idle
        return captured

    async def set_ir(self, ir: int) -> None:
        if self.ir == ir:
            return
        await self._clock(tms=1)  # Select-DR-Scan
        await self._clock(tms=1)  # Select-IR-Scan
        await self._clock(tms=0)  # Capture-IR
        await self._clock(tms=0)  # Shift-IR
        await self._shift(ir, IR_LENGTH)
        self.ir = ir

    async def scan_dr(self, ir: int, value: int, length: int) -> int:
        await self.set_ir(ir)
        await self._clock(tms=1)  # Select-DR-Scan
        await self._clock(tms=0)  # Capture-DR
        await self._clock(tms=0)  # Shift-DR
        return await self._shift(value, length)


class Dmi:
    """Debug module register access over the JTAG DTM."""

    def __init__(self, jtag: Jtag) -> None:
        self.jtag = jtag

    async def _access(self, op: int, addr: int, data: int) -> int:
        request = (addr << 34) | (data << 2) | op
        await self.jtag.scan_dr(IR_DMI, request, 41)
        await self.jtag.idle(DMI_IDLE_CYCLES)
        answer = await self.jtag.scan_dr(IR_DMI, 0, 41)
        status = answer & 0x3
        assert status == 0, f"DMI access to 0x{addr:02x} ended with status {status}"
        return (answer >> 2) & 0xFFFF_FFFF

    async def read(self, addr: int) -> int:
        return await self._access(DMI_OP_READ, addr, 0)

    async def write(self, addr: int, data: int) -> None:
        await self._access(DMI_OP_WRITE, addr, data)

    async def wait_dmstatus(self, mask: int, what: str) -> int:
        for _ in range(POLL_LIMIT):
            dmstatus = await self.read(DM_DMSTATUS)
            if dmstatus & mask == mask:
                return dmstatus
        raise AssertionError(f"timed out waiting for {what}, dmstatus=0x{dmstatus:08x}")

    async def command(self, command: int) -> None:
        """Run an abstract command and check that it completed without error."""
        await self.write(DM_COMMAND, command)
        for _ in range(POLL_LIMIT):
            abstractcs = await self.read(DM_ABSTRACTCS)
            if not abstractcs & ABSTRACTCS_BUSY:
                break
        else:
            raise AssertionError(f"abstract command 0x{command:08x} stayed busy")
        assert not abstractcs & ABSTRACTCS_CMDERR, (
            f"abstract command 0x{command:08x} failed, abstractcs=0x{abstractcs:08x}"
        )

    async def read_reg(self, regno: int) -> int:
        await self.command(COMMAND_REG | regno)
        return await self.read(DM_DATA0)

    async def write_reg(self, regno: int, value: int) -> None:
        await self.write(DM_DATA0, value)
        await self.command(COMMAND_REG | COMMAND_WRITE | regno)

    async def read_mem_abstract(self, addr: int) -> int:
        await self.write(DM_DATA1, addr)
        await self.command(COMMAND_MEM)
        return await self.read(DM_DATA0)

    async def write_mem_abstract(self, addr: int, value: int) -> None:
        await self.write(DM_DATA1, addr)
        await self.write(DM_DATA0, value)
        await self.command(COMMAND_MEM | COMMAND_WRITE)

    async def _sb_done(self) -> None:
        for _ in range(POLL_LIMIT):
            sbcs = await self.read(DM_SBCS)
            if not sbcs & SBCS_SBBUSY:
                break
        else:
            raise AssertionError("system bus access stayed busy")
        assert not sbcs & SBCS_SBERROR, f"system bus access failed, sbcs=0x{sbcs:08x}"

    async def read_mem_sysbus(self, addr: int) -> int:
        await self.write(DM_SBCS, SBCS_SBACCESS32 | SBCS_SBREADONADDR)
        await self.write(DM_SBADDRESS0, addr)
        await self._sb_done()
        # Reading sbdata0 starts no new access: sbreadondata is clear.
        return await self.read(DM_SBDATA0)

    async def write_mem_sysbus(self, addr: int, value: int) -> None:
        await self.write(DM_SBCS, SBCS_SBACCESS32)
        await self.write(DM_SBADDRESS0, addr)
        await self.write(DM_SBDATA0, value)
        await self._sb_done()

    async def load_program(self) -> None:
        """Write PROGRAM over the system bus, which needs no halted core."""
        for i, insn in enumerate(PROGRAM):
            await self.write_mem_sysbus(PROGRAM_ADDR + 4 * i, insn)

    async def run_program(self) -> None:
        """From a halted core: run PROGRAM, halt it again and check what it did."""
        await self.write_reg(REG_DPC, PROGRAM_ADDR)
        await self.resume()
        dmstatus = await self.read(DM_DMSTATUS)
        assert dmstatus & DMSTATUS_ALLRUNNING, f"core is not running: 0x{dmstatus:08x}"

        await self.halt()
        dpc = await self.read_reg(REG_DPC)
        assert dpc == PROGRAM_SPIN_ADDR, f"core halted at 0x{dpc:08x}, not in the program's loop"
        result = await self.read_mem_sysbus(RESULT_ADDR)
        assert result == RESULT_VALUE, f"program stored 0x{result:08x}"
        t0 = await self.read_reg(REG_T0)
        assert t0 == RESULT_ADDR, f"t0 is 0x{t0:08x} after the program"

    async def halt(self) -> None:
        await self.write(DM_DMCONTROL, DMCONTROL_HALTREQ | DMCONTROL_DMACTIVE)
        await self.wait_dmstatus(DMSTATUS_ALLHALTED, "the core to halt")
        await self.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)

    async def resume(self) -> None:
        await self.write(DM_DMCONTROL, DMCONTROL_RESUMEREQ | DMCONTROL_DMACTIVE)
        await self.wait_dmstatus(DMSTATUS_ALLRESUMEACK, "the core to resume")
        await self.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)


async def _start(dut) -> Dmi:
    cocotb.start_soon(Clock(dut.clk_i, CLK_PERIOD_NS, unit="ns").start())
    dut.rst_ni.value = 0
    dut.dbg_force_core_req.value = 0
    dut.dbg_force_sba_req.value = 0
    dut.dbg_force_debug_req.value = 0
    dut.dbg_force_ndmreset.value = 0
    dut.dbg_cva6_gate.value = 0
    dut.dbg_cva6_hold_rsp_ready.value = 0
    dut.dbg_jtag_tck.value = 0
    dut.dbg_jtag_tms.value = 0
    dut.dbg_jtag_tdi.value = 0
    dut.dbg_jtag_trst_n.value = 0
    for _ in range(10):
        await RisingEdge(dut.clk_i)
    dut.rst_ni.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk_i)
    jtag = Jtag(dut)
    await jtag.reset()
    return Dmi(jtag)


@cocotb.test()
async def jtag_front_end_answers_as_for_every_core(dut):
    dmi = await _start(dut)

    idcode = await dmi.jtag.scan_dr(IR_IDCODE, 0, 32)
    assert idcode == 0x0000_0001, f"unexpected IDCODE 0x{idcode:08x}"

    dtmcs = await dmi.jtag.scan_dr(IR_DTMCS, 0, 32)
    assert dtmcs & 0xF == 1, f"dtmcs does not report debug spec 0.13: 0x{dtmcs:08x}"
    assert (dtmcs >> 4) & 0x3F == 7, f"dtmcs does not report 7 address bits: 0x{dtmcs:08x}"

    # A debugger reads dmstatus before it activates the debug module, and again
    # whenever it finds the module deactivated, as after a board reset.
    dmstatus = await dmi.read(DM_DMSTATUS)
    assert dmstatus & 0xF == 2, (
        f"inactive debug module does not report debug spec 0.13: 0x{dmstatus:08x}"
    )
    assert dmstatus & DMSTATUS_ALLRUNNING, (
        f"inactive debug module does not report the core running: 0x{dmstatus:08x}"
    )
    # This is how the debugger notices the reset at all.
    assert dmstatus & DMSTATUS_ALLHAVERESET, (
        f"inactive debug module does not report the reset: 0x{dmstatus:08x}"
    )

    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)
    dmcontrol = await dmi.read(DM_DMCONTROL)
    assert dmcontrol & DMCONTROL_DMACTIVE, f"dmactive did not stick: 0x{dmcontrol:08x}"

    dmstatus = await dmi.read(DM_DMSTATUS)
    assert dmstatus & 0xF == 2, f"dmstatus does not report debug spec 0.13: 0x{dmstatus:08x}"
    assert dmstatus & DMSTATUS_ALLRUNNING, f"core is not running: 0x{dmstatus:08x}"
    assert dmstatus & DMSTATUS_ALLHAVERESET, f"havereset is not set: 0x{dmstatus:08x}"

    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE | DMCONTROL_ACKHAVERESET)
    dmstatus = await dmi.read(DM_DMSTATUS)
    assert not dmstatus & DMSTATUS_ALLHAVERESET, f"havereset not cleared: 0x{dmstatus:08x}"

    await dmi.write(DM_DMCONTROL, 0)
    dmstatus = await dmi.read(DM_DMSTATUS)
    assert dmstatus & 0xF == 2, (
        f"deactivated debug module does not report debug spec 0.13: 0x{dmstatus:08x}"
    )
    assert not dmstatus & DMSTATUS_ALLHAVERESET, (
        f"deactivated debug module reports a reset that was acknowledged: 0x{dmstatus:08x}"
    )


@cocotb.test()
async def debugger_loads_and_runs_a_program(dut):
    dmi = await _start(dut)
    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)
    await dmi.halt()

    await dmi.write_reg(REG_T0, 0xDEAD_BEEF)
    t0 = await dmi.read_reg(REG_T0)
    assert t0 == 0xDEAD_BEEF, f"t0 read back as 0x{t0:08x}"

    # Load the program by abstract command and check it over the system bus,
    # then the other way round for one more word, so both ways are seen to
    # reach the same memory.
    for i, insn in enumerate(PROGRAM):
        await dmi.write_mem_abstract(PROGRAM_ADDR + 4 * i, insn)
    for i, insn in enumerate(PROGRAM):
        word = await dmi.read_mem_sysbus(PROGRAM_ADDR + 4 * i)
        assert word == insn, f"program word {i} read back as 0x{word:08x} over the system bus"
    await dmi.write_mem_sysbus(RESULT_ADDR, 0xCAFE_F00D)
    word = await dmi.read_mem_abstract(RESULT_ADDR)
    assert word == 0xCAFE_F00D, f"system bus write read back as 0x{word:08x}"

    await dmi.run_program()


@cocotb.test()
async def ndmreset_resets_the_core_alone(dut):
    dmi = await _start(dut)
    path = dut.i_soc_top.gen_platform.gen_cva6_core_path
    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)

    await dmi.load_program()
    await dmi.write_mem_sysbus(RESULT_ADDR, 0x0BAD_C0DE)

    # Reset with the halt request up, as a debugger does for "reset halt".
    await dmi.write(
        DM_DMCONTROL, DMCONTROL_HALTREQ | DMCONTROL_NDMRESET | DMCONTROL_DMACTIVE
    )
    dmstatus = await dmi.read(DM_DMSTATUS)
    assert dmstatus & DMSTATUS_ALLUNAVAIL, f"core is not held in reset: 0x{dmstatus:08x}"
    await ReadOnly()
    assert int(path.cva6_isolate.value), "the core's AXI link is not isolated during ndmreset"
    assert int(path.cva6_isolated.value), "the core's AXI link did not drain during ndmreset"
    await RisingEdge(dut.clk_i)

    # The debug module and memory stay up: the reset is the core's alone.
    word = await dmi.read_mem_sysbus(RESULT_ADDR)
    assert word == 0x0BAD_C0DE, f"memory read 0x{word:08x} while the core was in reset"

    await dmi.write(DM_DMCONTROL, DMCONTROL_HALTREQ | DMCONTROL_DMACTIVE)
    dmstatus = await dmi.wait_dmstatus(DMSTATUS_ALLHALTED, "the core to halt out of reset")
    assert dmstatus & DMSTATUS_ALLHAVERESET, f"havereset is not set: 0x{dmstatus:08x}"
    await ReadOnly()
    assert not int(path.cva6_isolate.value), "the core's AXI link stayed isolated after ndmreset"
    await RisingEdge(dut.clk_i)

    await dmi.write(DM_DMCONTROL, DMCONTROL_ACKHAVERESET | DMCONTROL_DMACTIVE)
    dmstatus = await dmi.read(DM_DMSTATUS)
    assert not dmstatus & DMSTATUS_ALLHAVERESET, f"havereset did not clear: 0x{dmstatus:08x}"

    dpc = await dmi.read_reg(REG_DPC)
    assert dpc == BOOT_ADDR, f"core halted at 0x{dpc:08x}, not at its reset vector"

    # The core's own bus works again after the reset.
    await dmi.run_program()


@cocotb.test()
async def deactivate_during_stalled_write(dut: HierarchyObject) -> None:
    """A write accepted before deactivation must finish before the next request."""
    dmi = await _start(dut)
    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)
    await dmi.halt()

    # Preflight a long, invalid strided transfer to hold the DMA CSR port
    # busy without touching RAM. The core reads NEXT_ID, then spins.
    dma = 0x0100_0000
    await dmi.write_mem_sysbus(dma, 1 << 10)
    await dmi.write_mem_sysbus(dma + 0xE0, 8)
    await dmi.write_mem_sysbus(dma + 0xF8, 12000)
    program = (
        0x7C05_5073,  # csrwi mrac, 10
        0x0100_00B7,  # lui x1, 0x1000
        0x0440_A103,  # lw x2, 0x44(x1)
        0x0000_006F,  # j .
    )
    for i, word in enumerate(program):
        await dmi.write_mem_sysbus(PROGRAM_ADDR + 4 * i, word)
    await dmi.write_reg(REG_DPC, PROGRAM_ADDR)
    await dmi.resume()

    dst = dma + 0xD0
    await dmi.write(DM_SBCS, SBCS_SBACCESS32)
    await dmi.write(DM_SBADDRESS0, dst)
    await dmi.write(DM_SBDATA0, RESULT_ADDR)
    assert await dmi.read(DM_SBCS) & SBCS_SBBUSY
    await dmi.write(DM_DMCONTROL, 0)
    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)

    # Queue another request before the stalled write drains. Its response
    # must come from the new read, not the abandoned write.
    assert await dmi.read_mem_sysbus(dst) == RESULT_ADDR
    await dmi.write_mem_sysbus(RESULT_ADDR, RESULT_VALUE)
    assert await dmi.read_mem_sysbus(RESULT_ADDR) == RESULT_VALUE


@cocotb.test()
async def sparse_peripheral_writes(dut: HierarchyObject) -> None:
    """Before MRAC setup, VeeR sends word stores as sparse 64-bit AXI writes."""
    dmi = await _start(dut)
    await dmi.write(DM_DMCONTROL, DMCONTROL_DMACTIVE)
    await dmi.halt()
    program = (
        0x0200_40B7,  # lui x1, 0x2004 (mtimecmp)
        0x0010_0113,  # li x2, 1
        0x0020_A223,  # sw x2, 4(x1)
        0x0FF0_000F,  # fence
        0x0020_A023,  # sw x2, 0(x1)
        0x0100_00B7,  # lui x1, 0x1000 (DMA)
        0x0C20_A823,  # sw x2, 0xd0(x1)
        0x0FF0_000F,  # fence
        0x0000_006F,  # j .
    )
    for i, word in enumerate(program):
        await dmi.write_mem_sysbus(PROGRAM_ADDR + 4 * i, word)
    await dmi.write_reg(REG_DPC, PROGRAM_ADDR)
    await dmi.resume()
    await dmi.halt()
    # A spurious SLVERR on the untouched half redirects execution to the NMI vector.
    assert await dmi.read_reg(REG_DPC) == PROGRAM_ADDR + 4 * (len(program) - 1)
    for addr in (0x0200_4000, 0x0200_4004, 0x0100_00D0):
        assert await dmi.read_mem_sysbus(addr) == 1
