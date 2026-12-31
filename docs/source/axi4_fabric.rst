AXI4 Fabric
===========

The CoreJack platform uses AXI4 as the central SoC fabric. Core sockets may use
their native protocol at the core boundary, but UART, CLINT, PLIC, DMA
configuration, and debug traffic are routed through one explicit AXI
address-decode path. RAM traffic from the memory-heavy initiators takes a
dedicated port into the banked memory subsystem instead; see the
`platform rule <#platform-rule-direct-memory-ports-and-the-system-bus>`__.

Architecture
------------

Current RV32 cores expose separate instruction and data OBI-style interfaces.
The debug module exposes a system bus access path for GDB/OpenOCD memory loads.
Inside ``soc_top``, these become the three AXI initiators of the system crossbar:

-  instruction OBI through ``soc_obi_to_axi`` (non-RAM fetches only; RAM-window
   fetches take a native ``soc_mem_ss`` port, see below)
-  data OBI through ``soc_obi_to_axi`` (non-RAM accesses only, likewise)
-  debug SBA OBI through ``soc_obi_to_axi``

The iDMA system DMA (``rtl/platform/soc_idma.sv``: ``idma_reg32_3d`` register
frontend, ND midend, ``idma_backend_rw_axi``, joined read/write managers, then
an ``axi_burst_splitter`` so the platform only ever sees single-beat transfers,
and ``axi_cut`` stages that register the DMA leg) is **not** a crossbar
initiator. Its AXI memory manager drives its own ``soc_axi_to_mem`` into
dedicated ``soc_mem_ss`` ports; only its configuration window is reached through
the crossbar. The accelerator (see `Accelerator socket <#accelerator-socket>`__)
is connected in the same way.

The three AXI initiators enter a PULP ``axi_xbar`` system crossbar. The crossbar
decodes each initiator's address independently and routes the request to one of
five fabric targets:

-  RAM through ``soc_axi_to_mem`` (debug SBA and any other fabric-routed RAM
   access)
-  UART, GPIO, SPI, I2C, the timers, the iDMA configuration window and the accelerator registers
   through one ``soc_axi_to_apb``
-  debug module register/ROM window through ``soc_axi_to_dm``
-  CLINT (``rtl/platform/soc_clint.sv``) through ``soc_axi_to_reg``
-  the PLIC (``rtl/platform/soc_plic.sv``) through a second ``soc_axi_to_reg``;
   it aggregates the platform interrupt sources (UART, the iDMA
   completion interrupt, GPIO, SPI, I2C, the timers and the accelerator) onto each core's
   machine external interrupt line, with the standard RISC-V PLIC register layout (see
   `Platform Interrupts <#platform-interrupts>`__)

The crossbar runs with ``LatencyMode = CUT_ALL_AX`` (registered AW/AR channels
at both boundaries). The setting dates from when the iDMA was a crossbar
initiator: with a fully combinational crossbar, the valid-dependent readies of
the target adapters and the iDMA backend's internally coupled streams composed
into structural combinational loops (Vivado DRC LUTLP-1). Together with the
``axi_cut`` stages inside ``soc_idma``, every loop candidate is registered.
``CUT_ALL_AX`` registers AW/AR at the input demux *and* again at the output
mux, so CPU request paths through the crossbar pay two added cycles of address
latency on an unstalled path.

Because address decode is per initiator and arbitration is per target (inside
the crossbar's per-master-port multiplexers), initiators targeting different
targets proceed concurrently; arbitration only happens when two initiators
address the same target. This replaced the earlier single-outstanding
``soc_axi_arbiter`` + ``soc_axi_demux`` pair, which funnelled all initiators through
one shared transaction stream and serialized the whole fabric. The crossbar
forwards multiple outstanding requests (``MaxMstTrans`` / ``MaxSlvTrans``), so the
already-banked SRAM (see `memory throughput <#memory-throughput-is-no-longer-fabric-limited>`__)
can finally see parallel traffic. Decode misses are answered by the crossbar's
built-in error slave with ``RESP_DECERR`` (and implementation-defined poison read
data), rather than the demux's former hand-rolled ``0``-data error response.

The crossbar prepends the initiator (slave-port) index to the AXI ID so each
target's response routes back to the right initiator. Its master ports
therefore carry a wider ID than the initiator side (``AxiIdWidth + $clog2(N)`` for
``N`` initiators); ``soc_bus_pkg`` defines the matching ``soc_axi_mst_*`` types and
the target adapters are parameterized to accept them.

VeeR EL2 is the second native AXI core. Its adapter joins its fetch and
load/store ports into one AXI port, and from there it takes the CVA6 path
described next; see :doc:`veer_el2`.

CVA6 is integrated as a native AXI core and follows the same dual-port shape as
the RV32 routers: behind the reset-isolation stage, an ``axi_demux`` decodes each
AW/AR address and sends RAM-window transactions to a dedicated ``soc_axi_to_mem``
on ``soc_mem_ss`` 64-bit ports 5/6, and everything else to crossbar slave port 0.
The demux stalls a new request whose AXI ID is still in flight on the other
leg, so same-ID transactions stay ordered across the two paths.

The board wrapper does not own this policy. Board wrappers only adapt clocks,
resets, FPGA primitives, and physical IO pins.

.. image:: media/corejack_soc_axi_fabric.svg
   :alt: AXI Fabric

Address Map
-----------

``soc_top`` builds the active AXI decode table from its address parameters:

=================== ================= ============== ================
Target              Parameter         Default Base   Size
=================== ================= ============== ================
Debug module window ``DebugBaseAddr`` ``0x00000000`` ``0x00001000``
iDMA configuration  ``DmaBaseAddr``   ``0x01000000`` ``0x00001000``
Accelerator         ``AccelBaseAddr`` ``0x01001000`` ``0x00001000``
CLINT               ``ClintBaseAddr`` ``0x02000000`` ``0x00010000``
PLIC                ``PlicBaseAddr``  ``0x0C000000`` ``0x00400000``
UART                ``UartBaseAddr``  ``0x10000000`` ``0x00001000``
GPIO                ``GpioBaseAddr``  ``0x10001000`` ``0x00001000``
SPI                 ``SpiBaseAddr``   ``0x10003000`` ``0x00001000``
I2C                 ``I2cBaseAddr``   ``0x10004000`` ``0x00001000``
Timers              ``TimerBaseAddr`` ``0x10005000`` ``0x00001000``
RAM                 ``RamBaseAddr``   ``0x80000000`` ``RamWords * 4``
=================== ================= ============== ================

The decode windows exclude the upper bound (``[base, base + size)``).
``make axi-addr-map-check`` checks for overlaps and verifies that only UART,
GPIO, SPI, I2C, the timers, iDMA and the accelerator share a crossbar target.

The registers inside these windows are listed in :doc:`registers`.

.. image:: media/corejack_soc_memory_map.svg
   :alt: Memory Map

Shared APB bridge
-----------------

Independent crossbar rules route the UART, iDMA, GPIO, SPI, I2C, timer and accelerator
windows to target 1. The gaps between windows still reach the crossbar's decode error slave.
The bridge serializes accesses to the seven peripherals, so a UART wait
state can delay an iDMA register access. The iDMA data path continues to
use its dedicated SRAM ports.

For each 32-bit transfer, ``soc_axi_to_apb`` subtracts the peripheral base
address and selects the matching window. Only the selected peripheral sees
``PSEL`` and ``PENABLE`` and supplies ready, data and error responses.
APB port 0 drives the UART, port 1 the iDMA, port 2 the GPIO, port 3 the SPI
controller, port 4 the accelerator, port 5 the I2C controller and port 6 the timers. The iDMA
adapter converts these accesses to the register bus.

Peripheral access widths
------------------------

Use an aligned 32-bit read for the PLIC claim register and iDMA
``NEXT_ID_0``. An AXI byte, halfword or doubleword read touching either
register returns ``SLVERR`` without claiming an interrupt or launching a
transfer. The APB bridge applies this check to all nine-bit aliases of
``NEXT_ID_0`` within the DMA window only. A core that widens a load
to a word before presenting it to the fabric can still trigger the read.

On writes, the register and APB bridges skip each 32-bit word whose byte
strobes are all zero. The selected words still follow the target's normal
write rules.

GPIO
----

``soc_gpio`` has up to 32 pins. The board wrapper sets the number with the
``NumGpio`` parameter of ``soc_top``, and software reads it from ``NUM_PINS``.
Register bits of pins that do not exist read 0 and ignore writes, and synthesis
removes their logic. Each pin has an output value, an output enable and an
input that is synchronized to the SoC clock with two flip-flops. ``DATA_IN``
always shows the synchronized pin, also while the pin is an output. Writing a
one to a bit of ``DATA_OUT_SET`` or ``DATA_OUT_CLEAR`` changes only that output,
so two pieces of software can drive different pins without a read-modify-write.

A pin can set its flag in ``INTR_STATE`` on a rising edge, a falling edge, a high
level, a low level, or any combination. The flag stays set until software writes
a one to it. A level sets the flag again for as long as it lasts, and an event
that arrives in the same cycle as the clear is kept. Flags are recorded with or
without ``INTR_ENABLE``, so software can poll them. The enabled flags are
combined into PLIC source 3: clear the flag before completing the interrupt at
the PLIC.

The inputs are not filtered: a bouncing button gives several edges. A pulse
shorter than one SoC clock period can be missed.

.. list-table:: GPIO pins on the boards
   :header-rows: 1

   * - Pins
     - Arty A7-100T (20 pins)
     - AXKU5 (11 pins)
   * - 0-3
     - Pmod JA pins 1-4
     - J8 pins 3-6
   * - 4-7
     - Pmod JA pins 7-10
     - J8 pins 7-10
   * - 8-11
     - Buttons BTN0-BTN3, 1 when pressed
     - Pins 8-10: KEY2-KEY4, 0 when pressed
   * - 12-15
     - Switches SW0-SW3
     - none
   * - 16-19
     - Green part of the RGB LEDs LD0-LD3
     - none

The header pins use 3.3 V signals and have a pull-down in the FPGA. Buttons,
keys and switches are inputs only, and the LEDs are outputs only. The other LEDs
keep showing the board status.

Bare-metal software drives the GPIO through ``sw/c/common/gpio.h``, and Zephyr
has a driver, see :doc:`zephyr_bringup`. ``gpio_smoke`` drives the header pins
and reads them back, so disconnect anything from them before running it on a
board. The simulation has 20 pins and feeds each enabled output back to its own
input.

SPI
---

``soc_spi`` is an SPI controller with one data line in each direction. Its
registers have the layout of SiFive's SPI controller, so existing drivers for that
controller can use it. It differs from SiFive's in these points:

-  It has no memory-mapped flash mode and no dual or quad mode. ``FCTRL`` and
   ``FMT.PROTO`` read 0 and ignore writes.
-  A new clock mode in ``SCKMODE`` waits until no chip select is asserted and no
   frame is running, so that SCK never changes level under a selected device.
-  ``TXDATA`` and ``RXDATA`` have no atomic access. Use aligned 32-bit
   accesses: a 64-bit read of ``TXDATA`` also removes a frame from the receive
   FIFO.

SCK runs at the SoC clock divided by ``2 * (SCKDIV + 1)``, at most half the SoC
clock. A frame has 1 to 8 bits, and each FIFO holds 8 frames. ``NumSpiCs`` of
``soc_top`` sets the number of chip selects, 1 to 8. Software can count them: write
ones to ``CSDEF`` and read it back.

The controller samples MISO at the SCK edge. ``soc_spi`` synchronizes the input
with two flip-flops and delays the sampling moment by the same time, so the
synchronizer costs no speed. The device's answer has to be back at the FPGA
within half an SCK period.

A frame that arrives while the receive FIFO is full is lost, so do not have more
than 8 frames under way. The two watermark interrupts are combined into PLIC
source 4. They follow the FIFO levels and need no clearing: read the receive FIFO or
change the enables before completing the interrupt at the PLIC.

.. list-table:: SPI pins on the boards
   :header-rows: 1

   * - Signal
     - Arty A7-100T
     - AXKU5
   * - Chip select 0
     - Pmod JB pin 1
     - J8 pin 11
   * - MOSI
     - Pmod JB pin 2
     - J8 pin 13
   * - MISO
     - Pmod JB pin 3
     - J8 pin 14
   * - SCK
     - Pmod JB pin 4
     - J8 pin 12

On the AXKU5, chip select 1 is the micro SD slot (J4), for a card in SPI mode. The
slot has its own FPGA pins, so a device on J8 does not disturb it.

The pins use 3.3 V signals; a 5 V device needs a level shifter. MISO has a
pull-up in the FPGA. On the Arty the order is that of the Pmod SPI interface, so
a Pmod module with that interface fits the top row of JB. The constraints
reserve 15 ns of the half SCK period for the device and the wires at the highest
speed, 12.5 MHz. A slower device needs a larger ``SCKDIV``.

Bare-metal software drives the controller through ``sw/c/common/spi.h``, and
Zephyr has a driver, see :doc:`zephyr_bringup`.
``spi_smoke`` expects its own data back: the simulation feeds MOSI back to MISO,
and a board needs a wire between the two pins.

I2C
---

``soc_i2c`` is an I2C controller. Its registers have the layout of the OpenCores
I2C controller, 32 bits apart, which SiFive's I2C uses as well, so existing drivers
for those can use it. Software sends and receives one byte per command, and a command
can include the START before the byte and the STOP after it. It never answers as a
target.

SCL runs at the SoC clock divided by ``5 * (prescaler + 1)``, less the time the line
needs to rise and the few cycles until the controller sees it high. A prescaler for
100 or 400 kHz meets the times that the I2C specification requires for that
speed. The driver calculates it. Both inputs are synchronized and filtered: at
400 kHz, pulses of up to 50 ns are removed, as the specification asks.

The controller handles these conditions on the bus:

-  A target may stretch the clock for as long as it likes. There is no timeout in
   hardware: software that gives up clears ``CONTROL.enable``, which releases both
   lines at once.
-  Other controllers may share the bus. A START waits until the bus is free,
   the clock follows the slower controller, and ``STATUS.arbitration_lost`` reports
   that another one won.
-  A target that was reset or interrupted halfway through a read can hold SDA low,
   which blocks the bus. A ``read`` command with ``nack`` but without ``start`` sends nine
   clock pulses to free it. Then send a ``stop``.

Every command ends with ``STATUS.interrupt``, which raises PLIC source 6 if
``CONTROL.interrupt_enable`` is set. Write ``clear_interrupt``, alone or with the
next command, before completing the interrupt at the PLIC.

``TXDATA`` and ``RXDATA`` share an address, and so do ``COMMAND`` and ``STATUS``: the first
of each pair can only be written, the second only be read.

Both lines are open-drain. ``soc_top`` has an input and an active-high output enable for each:
while the enable is set, the pad pulls the line low, and otherwise a pull-up
resistor pulls it high.

.. list-table:: I2C pins on the boards
   :header-rows: 1

   * - Board
     - Connected to
     - SCL
     - SDA
     - Pull-ups
   * - Arty A7-100T
     - header J3
     - ``SCL``
     - ``SDA``
     - on the board
   * - AXKU5
     - EEPROM 24LC04 (addresses 0x50 to 0x57) and real-time clock DS1338 (0x68)
     - on the board
     - on the board
     - on the board
   * - AXKU5
     - temperature sensor LM75A (0x48)
     - on the board
     - on the board
     - on the board
   * - AXKU5
     - header J8
     - pin 15
     - pin 16
     - add your own

The pins use 3.3 V signals; a 5 V device needs a level shifter. On the AXKU5 the three
pin pairs form one bus: the wrapper pulls all of them low together, and reads a line
as low if any of its pins is low. A device on J8 therefore needs an address that
the devices on the board do not use, and resistors of about 2.2 to 4.7 kOhm from both
lines to 3.3 V. The EEPROM and the clock share their pins with the camera connector.

Bare-metal software drives the controller through ``sw/c/common/i2c.h``. ``i2c_smoke``
tests it with the devices that each board has, see :doc:`fpga_sw_flow`.

Timers and PWM
--------------

``soc_timer`` holds the timers. ``NumTimers`` in ``soc_top`` sets how many there are, from 1 to
4 with a default of 4, and each has its own PWM output and interrupt. The registers
of a timer have the layout of AMD's AXI Timer, for which Zephyr and Linux have drivers.
Timer ``n`` is at offset ``n * 0x100``. The CLINT keeps the core's own timer
interrupt, which Zephyr uses for its clock.

Each timer has two 32-bit counters that run at the SoC clock:

-  As a **timer**, each counter raises an event periodically or once. The time between
   periodic events is the load value plus 2 clock cycles, up to 171 seconds at 25 MHz.
-  As a **PWM output**, counter 0 sets the period and counter 1 the high time, also with 2
   clock cycles added. The output is a flip-flop, so it has no glitches.

A running PWM output takes new load values over when a period starts, and never cuts off a
pulse. A high time equal to the period gives 0 %, and a longer one gives 100 %.
Software that changes both the period and the high time writes two registers. If a period starts in
between, that one has the new length and the old high time.

An event sets ``CONTROL.interrupt`` of its counter, and raises the interrupt of the timer if
``interrupt_enable`` is set. Write 1 to the flag before completing the interrupt at the
PLIC.

These parts of the AXI Timer are left out: the capture inputs, the 64-bit mode and the freeze
input. ``CONTROL.enable_all`` always reads 0. A driver that writes back what it has read
therefore cannot start the other counter by accident.

Bare-metal software uses the timers through ``sw/c/common/timer.h``, and ``timer_smoke``
tests them, see :doc:`fpga_sw_flow`. For Zephyr, see :doc:`zephyr_bringup`.

``soc_top`` has an output ``pwm_o`` and an output enable ``pwm_oe_o`` for each timer. The enable is
only high in PWM mode, so the pin of an unused output is not driven, and a pull-down in the
FPGA keeps it low. A signal from outside on such a pin does no harm until a program
starts PWM on it.

.. list-table:: PWM pins on the boards
   :header-rows: 1

   * - Output
     - Arty A7-100T, Pmod JC
     - Arty A7-100T, LED
     - AXKU5
   * - PWM 0
     - pin 1
     - LD0 red
     - J8 pin 17
   * - PWM 1
     - pin 2
     - LD0 green, shared with GPIO 16
     - J8 pin 18
   * - PWM 2
     - pin 3
     - LD0 blue
     - J8 pin 19
   * - PWM 3
     - pin 4
     - LD1 red
     - J8 pin 20

The green part of LD0 lights if its GPIO or PWM 1 is high. The header pins use 3.3 V signals and
can drive a few mA: connect a motor or a servo through a driver or its own supply.

Accelerator socket
------------------

``soc_top`` has a place for one accelerator. ``corejack_accel_region``
(``rtl/platform/corejack_accel_region.sv``) puts the block chosen by the
``AccelType`` parameter there, as ``corejack_core_region`` does for the cores.
:doc:`adding_an_accelerator` shows how to add your own.
The accelerator sees only the signals of ``accel_socket_if``:

-  an APB port for its registers, at ``AccelBaseAddr``. Addresses start at 0
-  a 64-bit AXI manager that reaches the RAM and nothing else, through its own
   ``soc_axi_to_mem`` and ``soc_mem_ss`` ports 7 and 8. Reads and writes run
   independently. Transactions have to be single-beat, and an address outside
   the RAM gets an error response. The RAM side has 32-bit addresses: keep the
   upper 16 bits of the AXI address at 0, because nothing checks them
-  one level interrupt, on PLIC source 5
-  the SoC clock and reset. A debugger that resets the core does not reset the
   accelerator

The default, ``AccelCrc``, is ``soc_crc`` (``rtl/platform/soc_crc.sv``), a small
example that is still useful: it calculates the CRC-32 of a buffer, as used by
Ethernet, gzip and zlib. Software writes the address, the length and a start value
of 0, and starts it. The buffer can start and end at any byte. For data in several
buffers, start them one after another and leave the CRC register alone in
between. A run ends with ``done`` or, if a read failed, with ``error`` in
``INTR_STATE``. The block reads up to one 64-bit word per cycle.

Clock cycles for the CRC of 1024 bytes in ``crc_smoke``, in simulation. The software
handles four bits at a time with a small table. The accelerator's cycles include
writing its registers and polling for the end:

.. list-table:: CRC of 1024 bytes, cycles
   :header-rows: 1

   * - Core
     - Software
     - Accelerator
     - Speed-up
   * - Ibex
     - 86,082
     - 336
     - 256x
   * - CV32E40P
     - 74,812
     - 308
     - 243x
   * - CV32E40X
     - 74,810
     - 308
     - 243x
   * - CV32E40S
     - 74,824
     - 344
     - 218x
   * - CVA6
     - 135,310
     - 452
     - 299x
   * - CVW
     - 231,652
     - 608
     - 381x
   * - PicoRV32
     - 163,970
     - 486
     - 337x
   * - VeeR EL2
     - 116,876
     - 348
     - 336x
   * - SERV
     - 983,626
     - 2,134
     - 461x

Bare-metal software uses it through ``sw/c/common/crc.h``, and Zephyr has a driver, see
:doc:`zephyr_bringup`. ``make crc-sim`` tests
the block on its own and ``crc_smoke`` tests it in the SoC. With ``AccelNone`` the
socket is empty: its address window returns bus errors and its memory ports stay
idle.

CLINT time counter
------------------

``soc_clint`` uses the PULP CLINT register bank and RTC edge detector.
The 64-bit ``mtime`` register at ``0x0200bff8`` advances once every two
SoC clocks. The same value drives the timer comparisons and the
``time`` and ``timeh`` CSRs on CV32E40X and CVW. Writes to either half of
``mtime`` are visible through both interfaces. On RV32, read the high word,
the low word and the high word again, retrying if the high words differ.

iDMA launch and error handling
------------------------------

Reading ``NEXT_ID_0`` launches a copy only if it has at least one row,
its length is nonzero and every source and destination byte lies in RAM.
A range can end exactly at the exclusive upper bound. For a strided copy,
the controller checks every row before sending the first request to memory.
This adds one cycle per row to the launch read for multi-row copies.

On rejection, ``NEXT_ID_0`` returns zero. The rejected copy consumes no ID,
issues no memory traffic and generates no completion or interrupt.
Check the ID before waiting for ``DONE_ID_0`` or an interrupt.

The status register at DMA offset ``0xF00`` has two sticky flags. Write a one
to the corresponding bit to clear each flag independently.

-  Bit 0 records a completion and drives PLIC source 2.
-  Bit 1 records a rejected launch or an error response from the memory
   path. This flag covers the whole queue. An unexpected bus error during
   an accepted copy can leave partial writes and the ID can still retire.

In ``sw/c/common/dma.h``, ``dma_memcpy_start()`` returns ``DMA_INVALID_ID``
on rejection. On RV64 it also rejects addresses above 32 bits locally,
before touching the hardware. ``dma_wait()`` and ``dma_memcpy()`` return
``-1`` for an invalid ID or a pending hardware error. Inspect the flag with
``dma_error_pending()`` and clear it with ``dma_error_clear()`` before retrying.

Platform Interrupts
-------------------

``soc_plic`` is a CoreJack-original implementation of the M-mode subset of the
RISC-V PLIC specification: one hart context, level-triggered sources,
per-source priority and enable, a context threshold, and the claim/complete
handshake. Its register layout follows the de-facto standard PLIC memory map
(SiFive E/U series, QEMU ``virt``), so stock Zephyr/Linux PLIC drivers program
it unmodified; ``make plic-sim`` runs its focused cocotb regression.

Use 32-bit writes to PLIC registers. A partial write to a register returns
AXI ``SLVERR`` and leaves that register unchanged, including the completion
state of a claimed interrupt. A write with all byte strobes clear succeeds
without changing state.

The PLIC exists for uniformity: fast IRQ inputs are a vendor-specific feature
of the Ibex/CV32E40\* family, but the machine external interrupt (``mip.MEIP``)
is the one interrupt line every core contract provides. The PLIC's context-0
EIP output drives ``irq_external_i`` of every core, and peripheral interrupts
become PLIC sources instead of per-core wiring decisions:

+-----------+-------------------------------------------------------------------------------------+
| Source ID | Interrupt                                                                           |
+===========+=====================================================================================+
| 1         | UART (16550 ``INT``, enabled through the UART ``IER``)                              |
+-----------+-------------------------------------------------------------------------------------+
| 2         | iDMA transfer completion (sticky flag in the socket adapter; acknowledge with a W1C |
|           | write to DMA window offset ``0xF00`` before completing at the PLIC)                 |
+-----------+-------------------------------------------------------------------------------------+
| 3         | GPIO (any enabled flag in ``INTR_STATE``; clear the flag before completing at the   |
|           | PLIC)                                                                               |
+-----------+-------------------------------------------------------------------------------------+
| 4         | SPI (a FIFO level beyond its watermark, enabled in ``IE``)                          |
+-----------+-------------------------------------------------------------------------------------+
| 5         | Accelerator (CRC: ``done`` or ``error`` in ``INTR_STATE``, if enabled)              |
+-----------+-------------------------------------------------------------------------------------+
| 6         | I2C (a command has ended; clear the flag before completing at the PLIC)             |
+-----------+-------------------------------------------------------------------------------------+
| 7 to 10   | Timers 0 to 3 (an event of either counter; clear its flag before completing at the  |
|           | PLIC)                                                                               |
+-----------+-------------------------------------------------------------------------------------+

Software drives it through ``sw/c/common/plic.h``; ``plic_smoke`` validates
poll-mode claim/complete, threshold masking, and interrupt-driven delivery
through the crt0 vector table (see below). SERV and PicoRV32 have no external
interrupt input in their socket adapters and keep polling - that is a core
capability limit, not a PLIC one.

Bare-metal interrupt handling uses **vectored mode** as the portable contract:
Ibex implements ``mtvec`` as vectored-only WARL - its mode field is hardwired to
``2'b01`` - so pointing ``mtvec`` directly at a handler would enter it at
``+4*cause``. The CV32E40\* cores accept both direct and vectored mode, which
makes vectored the one setting every supported core honours. Apps set
``mtvec = _vectors | 1`` (the 32-slot table in ``sw/c/common/crt0.S``) and
override the weak per-cause symbols (``corejack_timer_vector``,
``corejack_external_vector``) with ``__attribute__((interrupt))`` handlers. The
CVA6 configuration enables vectored support for this (``DirectVecOnly = 0``);
direct mode still works for software that writes ``mtvec[0] = 0``.

Memory Width
------------

The shared SRAM path is 64-bit wide. This is the baseline for future RV64 cores
and AXI-native memory integration.

RV32 cores keep a 32-bit core-facing contract. The width adaptation uses the
byte address to select the low or high 32-bit lane of a 64-bit SRAM word and
carries that lane selection until the response returns; ``soc_mem_ss`` does this
on its native 32-bit ports and ``soc_obi_to_axi`` on the crossbar path.

Simulation preload files use one 64-bit word per line.

Protocol Checks
---------------

The software testbench ``tb/soc_dut.sv`` instantiates
``tb/soc_axi_protocol_checker.sv`` on the core-side AXI ports and the
target-side AXI ports of the crossbar. (There is no longer a single central
fabric port to check: the crossbar decodes per initiator and arbitrates per
target, so the per-initiator and per-target checkers cover the fabric ends.)
Further instances watch the legs that bypass the crossbar: the memory legs of the iDMA
and the accelerator and, on CVA6, the RAM leg and the fabric side of ``soc_axi_reset_bridge``.
The checker guards the subset used by this platform:

-  payload stability while ``valid`` is asserted and ``ready`` is low
-  stable read and write responses while the receiver applies backpressure
-  single-beat transactions only: ``len == 0`` and ``w.last == 1``

This is not a full AXI formal proof. It is a focused regression guard. The
single-beat assertions still hold: the current initiators emit single-beat
transactions, and the crossbar buys concurrency and multiple-outstanding rather
than bursts. The assertions are the guard that will flag the first burst-capable
initiator added later.

The same testbench instantiates ``tb/obi_protocol_checker.sv`` on the RV32
core's instruction and data buses, where the core adapter meets the OBI
buffers:

-  a request that is not granted stays up with a stable address, write enable,
   byte enables and write data
-  nothing is accepted from a core that is in reset
-  a response only arrives while an access is outstanding
-  no access is outstanding when the core reset releases

The two rules about the core reset are explained in :doc:`riscv_dbg_integration`.

Both checkers are testbench code under ``tb/``. ``soc_top`` instantiates
neither, so a new testbench around ``soc_top`` has to instantiate them itself.

Current Scope
-------------

The current platform use case is:

-  single-beat transfers per initiator
-  multiple outstanding transactions across the crossbar (the APB, DM, and
   register adapters accept one transfer at a time; the RAM bridges are
   pipelined; distinct initiators/targets are in flight concurrently)
-  32-bit core-side instruction/data access for current RV32 cores
-  64-bit AXI/memory data width inside the platform

This is sufficient for the currently supported flows: the OBI-style RV32
cores (Ibex, CV32E40P, CV32E40S) and the small core-specific adapters used
by SERV, PicoRV32, and CVW/Wally reach UART, CLINT, PLIC, and debug through
the same shared crossbar and RAM through their native memory ports, and CVA6
does the same as a native single-beat AXI initiator. AXI-native initiators
with bursts should still be introduced deliberately: the per-target adapters
and the single-beat protocol checker assume ``len == 0`` today, so adding bursts
means revisiting those, not extending the small adapters ad hoc.

Memory throughput is no longer fabric-limited
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

The shared SRAM is banked (see ``MemNumBanks`` on ``soc_top``, default 8, and
``soc_mem_ss``'s per-bank round-robin arbiter). Historically every initiator
reached the banks through the fabric and they could not run in parallel: the old
``soc_axi_arbiter`` was single-outstanding, accepting at most one transaction at
a time for the whole fabric, so the bank fan-out behind it saw no contention.
The ``axi_xbar`` removed that funnel - per-target arbitration with multiple
outstanding requests lets distinct initiators reach distinct banks concurrently.

The memory-heavy paths no longer reach RAM through the crossbar at all. Core
instruction and data RAM accesses are diverted to direct ``soc_mem_ss`` ports
ahead of their AXI bridges, as are CVA6's RAM-window traffic and the data paths
of the iDMA and the accelerator. What still reaches RAM across the crossbar is debug SBA and anything else
that decodes to the crossbar's RAM target, served by its read/write engines on
ports 0 and 1.

Because the crossbar can present a read and a write to the same target in the
same cycle (e.g. an instruction fetch and a data store to RAM, or a debug-SBA
peripheral read colliding with a core UART write), the single-port target
adapters (``soc_axi_to_apb``, ``soc_axi_to_dm``, ``soc_axi_to_reg``) arbitrate
the two sides with a starvation-free round-robin. ``soc_axi_to_mem`` does not
need to: it drives a separate ``soc_mem_ss`` port per direction, so its read and
write admission are independent and can proceed in the same cycle. The earlier
adapters gated each AXI channel's ``ready`` on the other channel's ``valid``, which
deadlocked under simultaneous read+write - a case the old serializing arbiter
never produced. ``axi-adapter-sim`` drives this exact collision against the RAM,
APB, and DM targets.

The memory subsystem itself is port-owned (``soc_mem_ss`` with per-port
ingress/egress logic), and the memory-heavy initiators do not go through the
crossbar to reach it. The RV32 CPU data and instruction RAM accesses use
**native 32-bit ``soc_mem_ss`` ports** (0 and 1), the iDMA uses **dedicated
64-bit read/write ports** (3 and 4), CVA6's RAM-window AXI traffic uses
**dedicated 64-bit read/write ports** (5 and 6) behind its own
``soc_axi_to_mem``, and so does the accelerator (7 and 8). Each reaches the banks directly with per-port
multi-outstanding, in-order delivery. The crossbar's RAM path (``soc_axi_to_mem``
on ports 0 and 1, split into read and write engines) carries debug SBA and any
other fabric-routed RAM traffic. The bank count is **8** against the eleven
ports that drive the subsystem (at most nine are active for any one core,
since the RV32 and CVA6 paths use disjoint ports), and the per-port and
per-bank outstanding depths are sized so ``soc_mem_ss`` sustains ~1 access/cycle
on both. See :doc:`roadmap` for the coupling between ``MemNumBanks``
and the port count.

Platform rule: direct memory ports and the system bus
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

The two paths are one layered design, not competing strategies, and the rule
is uniform across cores:

-  **RAM-window traffic uses a direct ``soc_mem_ss`` port.** An initiator-side
   request router decides per transaction: the RV32 instruction and data
   routers in ``soc_top``, and the ``axi_demux`` on CVA6's AXI port.
-  **Everything else uses the system bus.** UART, CLINT, PLIC, the iDMA
   configuration window, the debug module window, and decode misses go
   through the crossbar.
-  **The crossbar keeps its RAM target.** It serves debug SBA, and it is what
   lets a future single-port initiator reach the whole map with one AXI master
   before it earns a dedicated memory port.

The split has one ordering consequence to preserve. A CPU store to a DMA
buffer travels on the direct port; the CSR write that starts the iDMA travels
on the crossbar. Those paths are independent, so the handoff is only ordered
because the RV32 routers are single-outstanding (the store's response returns
before the CSR write is issued) and because CVA6's ``axi_demux`` stalls a request
whose ID is still in flight on the other leg. Raising the routers' outstanding
depth needs a fence or an equivalent ID-tracking rule first.

The bridge has to be pipelined for that to be usable
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

Making the memory fast is not enough on its own. ``soc_axi_to_mem`` originally
held one transaction per engine, so the whole round trip through the bridge and
the memory - about **nine cycles** - was paid on every word instead of being
hidden. The iDMA, the only high-bandwidth initiator on the platform, therefore
ran at ~11% of what its own memory ports could sustain.

Each engine is now a short pipeline rather than a four-state machine: one FIFO
carries accepted requests to the memory, one carries the AXI id through to the
response, one holds responses until the AXI channel takes them. No reorder
buffer is needed because ``soc_mem_ss`` returns a port's responses in order.

Two parameters size it. ``MaxOutstanding`` bounds the transactions in flight and
sets the depth of the narrow id FIFO. ``ReqDepth`` and ``RspDepth`` set the wide
request and response FIFOs, which default to ``MaxOutstanding``. On the direct
RAM legs (iDMA, CVA6 and accelerator) ``soc_top`` sets the queues to 2 and derives the bound
from the SRAM read latency (``mem_ss_pkg::mem_read_latency``):

-  A transaction takes the read latency plus six cycles from AXI accept to AXI
   response, and admission sees the registered count, so the bound needs one
   more than that. One short, each engine stalls one cycle per round trip.
-  One further entry leaves room for one-cycle latency jitter; at the exact
   bound the iDMA still hit it about once per 256-beat burst. It saved 22
   cycles of the copy below on CVA6 and 1 on Ibex. The bound is therefore read
   latency + 8: 9 on the model slice, 10 on the Xilinx slice.
-  The shallow queues backpressure into ``soc_mem_ss``'s reorder buffer instead
   of duplicating it, so only 4-bit id entries grow with the bound. Per bridge,
   FIFO payload storage drops from 1,680 bits (every FIFO 8 deep) to 484 at a
   bound of 10. The crossbar's RAM bridge keeps full-depth FIFOs at
   ``MaxMstTrans``; it carries different traffic and was not re-measured.

``tb/tb_axi_to_mem.sv`` measures the round trip on both slice models and checks
the bridge against ``soc_mem_ss`` with independent read and write ports, random
stalls and an iDMA-style coupled copy. ``soc_idma``'s ``NumAxInFlight`` counts
bursts ahead of the burst splitter, not single-beat transactions, and does not
have to match the bound.

Reference figures from ``make mem-bw-bench`` (a 24 KiB iDMA copy, timed with the
``mcycle`` CSR so the baud-throttled UART does not distort them). The Ibex
software simulation uses the Xilinx slice (``COREJACK_SIM_XILINX_SRAM``):

=================================== ============ ============ ================
\                                   one at a     bound 8      **bound 10**
                                    time
=================================== ============ ============ ================
copy                                27906 cycles 3616 cycles  **3244 cycles**
bandwidth                           0.88 B/cycle 6.80 B/cycle **7.58 B/cycle**
per 64-bit word                     9.08 cycles  1.18 cycles  **1.06 cycles**
CPU/DMA overlap (1000 = serialized) 1114         1853         **1849**
=================================== ============ ============ ================

The CPU-side figures depend on the benchmark's code layout, because Ibex's
instruction fetch is sensitive to loop alignment. A 2-byte code shift, from
changing the simulated UART baud constant, moved the CPU loop alone from 3164 to
3605 cycles and with it the overlap from 1849 to 1956; the copy moved only from
3244 to 3258. Compare runs of the same build rather than against these figures.

The bound-10 copy is ~95% of the one-word-per-cycle ceiling. At a bound of 8, a waveform put
384 of the 544 cycles above the ideal on the bound itself: admit-to-response
takes eight cycles on the Xilinx slice, so each engine stalled one cycle in
nine. Of the remaining 172, 135 are the CSR launch and ``DONE_ID`` polling
inside the timed window, and the rest is pipeline latency and burst-boundary
jitter. ``soc_mem_ss`` never held up the copy: bank arbitration granted every
request on both iDMA ports. On CVA6, which simulates the model slice, the same
copy went from 3334 to 3312 cycles. The crossbar leg is given
``MaxOutstanding = MaxMstTrans`` instead, since the crossbar never presents more
than that to one master port; the iDMA, CVA6 and accelerator legs are not behind the
crossbar and size theirs as above.

Acceptance
----------

Run the focused adapter regression:

.. code:: bash

   make axi-adapter-sim

Run the full AXI fabric smoke:

.. code:: bash

   make axi-smoke

``make axi-smoke`` checks:

-  AXI decode windows do not overlap
-  OBI-to-AXI, AXI-to-memory, AXI-to-APB, AXI-to-DM, the ``axi_xbar`` system
   crossbar (including cross-target concurrency and same-target arbitration), AXI
   protocol-checker, and 32-to-64-bit lane behavior through ``axi-adapter-sim``
-  debug-window and SBA behavior through ``debug-sim``
-  ``hello_world`` simulation on each supported core

The default supported-core simulation set is controlled by ``AXI_SMOKE_CORES``
in the Makefile and currently covers ``ibex``, ``cv32e40p``, ``cv32e40s``,
``cv32e40x``, ``cva6``, ``serv``, ``picorv32``, ``cvw``, and ``veer_el2``.

Unsupported cores are not part of the default AXI smoke target and their
optional RTL dependencies are not required for the default ``debug-sim`` gate.

FPGA acceptance is a separate hardware gate:

.. code:: bash

   make fpga-accept BOARD=<board> UART_DEV=/dev/ttyUSBx

Debug-capable cores use OpenOCD/GDB in that gate. Supported cores without a
RISC-V debug interface use the UART SRAM loader. The crossbar fabric, with every
core's RAM traffic on direct ``soc_mem_ss`` ports (including CVA6's ``axi_demux``
leg), has passed this gate on both boards (AXKU5 and Arty A7-100T) across all
supported cores, and closes timing at the 25 MHz default on both. Vivado
reports no LUTLP-1 combinational loop on the CVA6 leg, which has no spill
registers.

Future Work
-----------

The AXI fabric baseline is complete for the currently supported cores
(RV32 OBI sockets, native AXI for CVA6 and VeeR EL2, and the small adapters used by
SERV, PicoRV32, and CVW/Wally). Future work is separate from the migration
closure:

-  stress debug SBA and memory contention more heavily (the ``axi-adapter-sim``
   concurrency tests are a first step)
-  add burst support (target adapters and the single-beat protocol checker) when
   an AXI-native burst initiator is integrated; the crossbar itself already
   forwards multiple outstanding requests
-  raise the crossbar's ``MaxMstTrans``/``MaxSlvTrans`` when a fabric-routed
   high-bandwidth initiator appears; it, rather than ``soc_axi_to_mem``, is now
   what bounds the crossbar's RAM legs
-  revisit ``MemNumBanks`` if a workload shows bank pressure; eleven ports now
   drive the subsystem against 8 banks, with at most nine active per core
   (the bank-count vs port-count coupling; see :doc:`roadmap`)

FPGA timing closure with the crossbar on the fabric path is validated at the
25 MHz default on both boards: all seventeen combinations in the default FPGA
acceptance set report ``DESIGN_TIMING_MET=1``. The meaningful figure is
``CORE_CLK_WNS_NS``, the SoC clock's intra-clock slack. The whole-design WNS
spans every path group and normally resolves to a lone JTAG/IO endpoint, so it
understates how much headroom the SoC logic actually has.

See :doc:`fpga_metrics` for the latest published comparison of resource
utilization and timing. The table below records the earlier crossbar baseline.

SoC-clock slack (``CORE_CLK_WNS_NS``) from the 2026-11-29 acceptance run of
the tree committed as ``89f3b82``, with ``mem_ss_pkg::MemNumBanksDefault`` = 8
and a 40 ns period:

============ ========== ==============
Core         AXKU5      Arty A7-100T
============ ========== ==============
ibex         +29.45 ns  +18.92 ns
cv32e40p     +31.63 ns  +19.25 ns
cv32e40x     +29.48 ns  +16.51 ns
cv32e40s     +29.14 ns  +14.61 ns
cva6         +26.36 ns  +14.92 ns
serv         +31.56 ns  +17.69 ns
picorv32     +30.75 ns  +13.95 ns
cvw          +16.33 ns  +10.31 ns
veer_el2     +19.22 ns  not supported
============ ========== ==============

VeeR EL2 does not reliably meet this clock on the Arty; see :doc:`veer_el2`.

CORE-V-Wally on the Arty has the tightest SoC-clock slack, which makes it the
combination that bounds any future clock increase. Its worst path runs from the
core reset synchronizer to the reset pins of Wally's register file, which is
clocked on the falling edge, so it is a half-cycle path whose delay is almost
all routing across that reset net's fan-out. Slack there varies by several ns
between builds of near-identical RTL (+6.5 ns on 2026-09-20, +3.3 ns on
2026-09-23), so shortening that net is the first step if the clock is raised.

``make fpga-bit`` writes these numbers to ``reports/timing_key.txt`` in the
board/core build directory (under the ignored ``build/`` tree, so they are not
checked in); ``bin/fpga_debug_acceptance.sh`` echoes them per combination and
exits non-zero when timing is unmet. If a future higher clock or a larger
initiator set regresses timing, the crossbar's ``LatencyMode`` is the first knob
to try: it is ``CUT_ALL_AX`` today, and ``CUT_ALL_PORTS`` cuts the remaining
channels.
