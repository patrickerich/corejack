Zephyr Bring-Up
===============

CoreJack's Zephyr targets are the supported cores on both FPGA boards, AXKU5
and Arty A7-100T (VeeR EL2 on the AXKU5 only). The goal is to reuse the validated FPGA hardware path and add
a Zephyr software stack on top of it. Zephyr support is a per-core capability (see
the Core ISA Summary in :doc:`support_matrix`); a board only
needs to bring up and have enough RAM to hold the image.

Zephyr support is tracked in each core descriptor under
``software.zephyr.status``. The current supported cores are marked
``initial_supported``, meaning the Zephyr board target builds, the ELF can be
loaded through the accepted FPGA software loading flow for that core, and UART
prints the Zephyr/CoreJack timer-smoke output. Debug-capable cores use
OpenOCD/GDB. SERV uses the UART SRAM loader. This is intentionally not the same
as full RTOS platform support.

Initial Target
--------------

-  Zephyr release: ``v4.4.0``, pinned in ``sw/zephyr/west.yml`` by commit
   ``4f50f0ba8905f27b2f60123d0ee0934fda6fe134``
-  Zephyr workspace: ``TOOLS_DIR/zephyrproject``; ``TOOLS_DIR`` defaults to ``.tools``
-  Zephyr app and platform files: ``sw/zephyr``
-  Zephyr boards: ``corejack_axku5`` and ``corejack_arty_a7_100t``, one per FPGA
   board. Each core is a Zephyr SoC, so a board target reads
   ``corejack_<board>/corejack_<core>``, for example
   ``corejack_axku5/corejack_ibex``. ``make zephyr-build`` derives it from
   ``CORE`` and ``BOARD``.
-  CoreJack core/board pairs: ``CORE=ibex``, ``cv32e40p``, ``cv32e40x``,
   ``cv32e40s``, ``cva6``, or ``serv``, each with ``BOARD=axku5`` or
   ``BOARD=arty_a7_100t``, and ``CORE=veer_el2`` with ``BOARD=axku5``
-  SERV is loaded through the UART SRAM loader rather than OpenOCD/GDB
-  AXKU5 executable image region: ``0x80000000`` to ``0x8003ffff``
-  AXKU5 Zephyr RAM region: ``0x80040000`` to ``0x800fffff``
-  Arty A7-100T (256 KiB): executable region ``0x80000000`` to ``0x8002ffff``,
   Zephyr RAM region ``0x80030000`` to ``0x8003ffff``
-  UART: ``0x10000000``, ``115200`` baud, ``25 MHz``; NS16550-compatible register
   layout with ``reg-shift = 2``
-  CLINT: ``0x02000000``, with ``mtime`` at ``0x0200bff8`` and hart 0
   ``mtimecmp`` at ``0x02004000``
-  Zephyr timer frequency: ``12.5 MHz``
-  PLIC: ``0x0C000000`` (``sifive,plic-1.0.0``, machine external interrupt 11),
   sources 1 = UART, 2 = iDMA completion, 3 = GPIO, 4 = SPI, 5 = accelerator,
   6 = I2C and 7 to 10 = timers (the drivers for 4 to 6 do not use it); the console UART is
   interrupt-driven through it. SERV has no external interrupt
   input, so its devicetree disables the PLIC and its UART stays polled.

The Zephyr app uses out-of-tree board and SoC definitions. This follows
Zephyr's current hardware model, where board and SoC metadata are kept in
explicit ``board.yml``, devicetree, and Kconfig files. The RV32 targets share the
same CoreJack RV32 SoC, memory, and UART definitions, with small per-core
devicetree files for CPU ISA details. CVA6 uses a separate CoreJack RV64 SoC.
Every core sets ``CONFIG_ROM_START_OFFSET=0x80`` so the ELF entry point matches
the platform boot address ``0x80000080``.

There is one board folder per FPGA board under ``sw/zephyr/boards/corejack``.
It holds what the cores share on that board, plus a two-line devicetree file
per core, which Zephyr requires. Settings that belong to a core, and the
console defaults a board's defconfig would normally carry, are in
``sw/zephyr/soc/corejack``, so they exist once rather than once per core and
board.

CVA6 uses the platform ``rv64imc/lp64`` profile. The project-local RISC-V
toolchain must therefore include an ``rv64imc-lp64`` multilib; older local
toolchain builds may need to be rebuilt with ``make toolchain-riscv``.

The FPGA SRAM window is board-specific: 1 MiB on AXKU5, 256 KiB on the Arty
A7-100T (set by ``memory.ram_bytes``). For Zephyr, CoreJack models that window as
two regions: an XIP-style ``zephyr,flash`` region followed by a writable
``zephyr,sram`` region. On AXKU5 these sit at ``0x80000000`` and ``0x80040000``; the
Arty board's devicetree overrides them to fit 256 KiB. Both are physically SRAM
in the current FPGA design. This split keeps executable sections out of writable
RAM and avoids RWX LOAD segments while still using the same SRAM image layout for
both OpenOCD/GDB and UART-loader flows.

The platform includes a shared CLINT block outside the cores. Zephyr uses its
standard ``riscv,machine-timer`` driver with the CLINT ``mtime``/``mtimecmp``
registers described in devicetree. The current FPGA CLINT RTC input toggles
from the ``25 MHz`` system clock, so the machine timer increments on a ``12.5 MHz``
timebase.

The west manifest fetches the Zephyr repository and one module, ``fatfs``, for FAT
file systems, at the revision that the Zephyr release pins. Add other modules to
the ``name-allowlist`` in ``sw/zephyr/west.yml`` only when a concrete subsystem
requires them. Run ``make zephyr-init`` again after a change to the manifest.

Commands
--------

Create or update the local Zephyr workspace:

.. code:: bash

   source sourceme.sh
   make zephyr-init
   make zephyr-python-deps

Check the workspace and toolchain:

.. code:: bash

   make zephyr-check

Build the initial Zephyr application for any of those pairs, for example:

.. code:: bash

   make zephyr-build CORE=ibex BOARD=axku5
   make zephyr-build CORE=cva6 BOARD=arty_a7_100t

The build passes ``BOARD_ROOT``, ``SOC_ROOT``, and ``DTS_ROOT`` to point Zephyr at
the out-of-tree CoreJack platform files in ``sw/zephyr``.

Expected ELF:

.. code:: text

   sw/build/zephyr/corejack_<core>_<board>/corejack_hello/zephyr/zephyr.elf

The build produces an RV32 ELF with entry point ``0x80000080``, the address the
core starts at.

SERV has an out-of-tree Zephyr board and boots the CoreJack timer-smoke sample
through the UART SRAM loader:

.. code:: bash

   make fpga-uart-load-zephyr \
     CORE=serv \
     BOARD=axku5 \
     UART_DEV=/dev/serial/by-id/<uart-device> \
     UART_LOADER_EXPECT="Machine timer interrupt path is alive."

SERV uses its own idle override to avoid Zephyr's default RISC-V
``wfi`` idle instruction. The upstream SERV Zephyr support uses the same approach
because SERV can trap or lock up on ``wfi``.

Zephyr also needs the interrupt patch under ``patches/serv/``, which ``make deps``
applies.
Without it, reading ``mhartid`` turns the timer interrupt off, so ``k_sleep`` may
never return, and threads can start with interrupts masked. A SERV bitstream
built before this patch was added has both problems. ``irq_state_smoke`` checks
the patch, see :doc:`fpga_sw_flow`.

SERV is too slow for Zephyr's default of 10000 ticks per second: on the Arty a
one-second ``k_sleep`` took 7 ms too long, and a time slice of 1 ms leaves no time
for the threads. With ``CONFIG_SYS_CLOCK_TICKS_PER_SEC=100``, Zephyr's ``sleep``,
``timer_api``, ``preempt``, ``schedule_api`` and ``common`` kernel tests pass. In
its ``context`` test, ``test_cpu_idle`` and ``test_cpu_idle_atomic`` fail at any
tick rate, because without ``wfi`` ``k_cpu_idle`` returns at once.

VeeR EL2 needs two settings before the first peripheral access, which a
reset hook makes; see :doc:`veer_el2`.

PicoRV32 is not a supported Zephyr runtime target in the current CoreJack
integration. Zephyr's normal RISC-V port uses the standard privileged reset and
trap path, including CSR instructions such as ``csrw mtvec,t0``. Upstream PicoRV32
uses a custom IRQ instruction interface instead of the standard privileged
CSR/trap model. Keep PicoRV32 Zephyr status unsupported unless a dedicated
PicoRV32 Zephyr port or a different core configuration provides the expected
trap/CSR behavior.

Expected Console Output
-----------------------

The first Zephyr smoke app should print:

.. code:: text

   === CoreJack Zephyr Demo ===
   Target: zephyr
   Core: <core>
   Board: <board>
   UART and Zephyr console path are alive.
   Machine timer interrupt path is alive.
   PLIC external interrupt path is alive.

The last line is printed on every core except SERV: the app enables the UART's
transmitter-empty interrupt and waits for it to arrive through the PLIC, the
same event ``sw/c/plic_smoke`` uses. A missing interrupt prints a ``FAILED``
line instead, which the acceptance check catches.

Simulation
----------

``make sim-run-zephyr`` builds the demo app and boots it in the same Verilator
model as ``make sim-run-sw`` (see :doc:`simulation`). It needs no board:

.. code:: bash

   make sim-run-zephyr CORE=ibex

The run passes once the UART has printed all the lines above, in that order
(on SERV without the last one). It fails if they have not appeared within
``SIM_TIMEOUT_CYCLES``, for example because the kernel stopped.

The image differs from the FPGA's only in the UART baud, which
:repofile:`sw/zephyr/sim.overlay` raises to the fastest one the UART can send. It
has its own build directory, ``corejack_hello-sim``, so the image for the board
stays as it was.

A run takes about 0.55 million cycles, or 1.15 million on SERV: 7 to 18 seconds
of simulation on a busy workstation, plus the Zephyr build and, the first time,
the model build. On Ibex the 10 ms ``k_sleep`` accounts for 425,000 of the 532,000
cycles, because the app runs at 100 ticks per second and a sleep ends on a tick.
At the board's 115200 baud, Ibex needs 942,000 cycles.

CI runs it on Ibex, CVA6 and SERV. Its workspace holds only the pinned commits:

.. code:: bash

   make zephyr-init ZEPHYR_UPDATE_ARGS="--narrow --fetch-opt=--depth=1"

With ``ZEPHYR_APP`` and ``ZEPHYR_APP_DIR`` the same command runs a Zephyr test that
needs nothing outside the SoC, such as the one for the `CRC <#crc>`__ driver. It
passes when the test prints ``PROJECT EXECUTION SUCCESSFUL``.

Zephyr Shell
------------

With the console UART interrupt-driven through the PLIC, Zephyr's shell runs
on the board UART. ``make fpga-zephyr-shell`` builds Zephyr's own shell sample
(``samples/subsys/shell/shell_module``) for the selected core and board, loads
it over JTAG like ``fpga-run-zephyr``, and leaves it running for
``ZEPHYR_SHELL_TIMEOUT`` seconds (default 3600). It needs a core with a JTAG
debug path, so not SERV. :doc:`Zephyr shell on an FPGA board <zephyr_shell>`
walks through the whole setup on the Arty A7-100T with Ibex.

``zephyr-build`` and ``fpga-run-zephyr`` build CoreJack's demo app by default.
To build any other Zephyr app for a CoreJack board, set ``ZEPHYR_APP_DIR`` to
its directory and ``ZEPHYR_APP`` to a name for its build directory:

.. code:: bash

   make zephyr-build CORE=ibex BOARD=arty_a7_100t \
     ZEPHYR_APP=hello ZEPHYR_APP_DIR=.tools/zephyrproject/zephyr/samples/hello_world

``ZEPHYR_EXTRA_ARGS`` adds CMake arguments to the build, such as an extra
devicetree overlay or Kconfig fragment
(``-DEXTRA_DTC_OVERLAY_FILE=...``, ``-DEXTRA_CONF_FILE=...``).

DMA
---

The iDMA is the devicetree node ``dma0`` (``corejack,idma``, PLIC source 2),
driven by CoreJack's Zephyr DMA driver
:repofile:`sw/zephyr/drivers/dma/dma_corejack_idma.c`. The driver is built
only into apps that set ``CONFIG_DMA=y``, so the demo app and the shell are
unchanged. SERV's devicetree disables ``dma0``, because the driver relies on
the completion interrupt.

The driver offers the standard Zephyr DMA API for memory-to-memory copies
(``dma_config``, ``dma_start``, ``dma_reload``, ``dma_stop``,
``dma_get_status``), with these limits from the hardware:

-  Both ranges must fit in RAM. Any byte alignment and nonzero length
   are accepted. If hardware rejects a block after configuration,
   ``dma_start`` waits for any earlier blocks in the same transfer to
   finish and returns ``-EIO``. Those earlier writes remain in memory.
-  Four logical channels (``dma-channels``) share the iDMA's one transfer
   queue, so their copies run one after another in launch order.
-  A transfer is at most 16 blocks, each one queued copy. With
   ``complete_callback_en``, the callback reports each block
   (``DMA_STATUS_BLOCK``) before the final ``DMA_STATUS_COMPLETE``.
-  The iDMA cannot cancel a queued copy: ``dma_stop`` waits for the channel's
   copies to finish, without calling its callback.
-  No cyclic transfers, scatter/gather, fixed or decrementing addresses, or
   suspend/resume.
-  ``dma_start`` queues all of a transfer's blocks with interrupts masked, and
   the queue holds only a copy or two: once it is full, each further block
   waits for a queued copy to finish. A start of many large blocks therefore
   keeps interrupts masked for about as long as those copies take (about
   80 us for four 4 KiB blocks on the Arty A7-100T with Ibex), so prefer
   fewer, smaller blocks per transfer where interrupt latency matters.

Zephyr's own DMA tests ``tests/drivers/dma/chan_blen_transfer``,
``loop_transfer`` and ``scatter_gather`` run against it, with
:repofile:`sw/zephyr/tests/dma/corejack.overlay` naming ``dma0`` as their
``tst_dma0``. With ``make openocd`` running in another terminal and a terminal
open on the board UART:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=25 \
     ZEPHYR_APP=dma_chan_blen_transfer \
     ZEPHYR_APP_DIR=.tools/zephyrproject/zephyr/tests/drivers/dma/chan_blen_transfer \
     ZEPHYR_EXTRA_ARGS="-DEXTRA_DTC_OVERLAY_FILE=$PWD/sw/zephyr/tests/dma/corejack.overlay"

The UART shows ``PROJECT EXECUTION SUCCESSFUL`` when every test passes.
``loop_transfer`` skips its suspend/resume case, which the driver does not
support.

:repofile:`sw/zephyr/tests/dma/idma_stress` covers what those tests leave
out: two channels with several blocks each sharing the queue, per-block
callbacks, ``dma_get_status``, ``-EBUSY``, ``dma_stop``, and the rejected
configurations, over 40 rounds of odd lengths and unaligned addresses. It
uses ``dma0`` directly, so it needs no overlay, and ends with
``DMA STRESS PASS`` or ``DMA STRESS FAIL``:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=20 \
     ZEPHYR_APP=dma_stress ZEPHYR_APP_DIR=sw/zephyr/tests/dma/idma_stress

GPIO
----

The GPIO is the devicetree node ``gpio0`` (``corejack,gpio``, PLIC source 3),
driven by :repofile:`sw/zephyr/drivers/gpio/gpio_corejack.c`. The driver is
built only into apps that set ``CONFIG_GPIO=y``. It offers the standard Zephyr
GPIO API, with interrupts on edges and levels. :doc:`axi4_fabric` lists which
board pin each GPIO is.

The board devicetrees name the buttons and LEDs the way Zephyr's samples expect
them, so ``samples/basic/blinky`` (Arty) and ``samples/basic/button`` run
unchanged:

-  Arty A7-100T: ``led0`` to ``led3`` are the green parts of LD0-LD3, and ``sw0``
   to ``sw3`` are the buttons BTN0-BTN3. The switches SW0-SW3 have no alias; use
   GPIO 12-15.
-  AXKU5: ``sw0`` to ``sw2`` are KEY2-KEY4.

Limits:

-  No open-drain or open-source outputs, and no pull resistors that software can
   change: such flags return ``-ENOTSUP``. The header pins always have a
   pull-down.
-  Buttons, keys and switches are inputs in hardware. Configuring them as outputs
   succeeds but drives nothing.
-  SERV has no external interrupt input, so enabling a pin interrupt returns
   ``-ENOTSUP`` there. Zephyr's button sample therefore does not work on SERV.
-  ``ngpios`` in the board devicetree must match ``NumGpio`` in the board
   wrapper. ``make registers-check`` compares them, and the device is not ready if
   the bitstream has another number of pins.

Zephyr's own test ``tests/drivers/gpio/gpio_api_1pin`` uses ``led0``. With
:repofile:`sw/zephyr/tests/gpio/corejack.overlay` it uses header pin GPIO 0
instead, so it also runs on the AXKU5. Its test of single-ended outputs is
skipped, because it needs pull resistors that software can change.
``tests/drivers/gpio/gpio_basic_api`` uses the same overlay and needs a wire
between GPIO 0 and GPIO 1: Pmod JA pins 1 and 2 on the Arty, J8 pins 3 and 4 on
the AXKU5.

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=30 \
     ZEPHYR_APP=gpio_api_1pin \
     ZEPHYR_APP_DIR=.tools/zephyrproject/zephyr/tests/drivers/gpio/gpio_api_1pin \
     ZEPHYR_EXTRA_ARGS="-DEXTRA_DTC_OVERLAY_FILE=$PWD/sw/zephyr/tests/gpio/corejack.overlay"

:repofile:`sw/zephyr/tests/gpio/gpio_header` covers what those tests leave out:
all eight header pins, a callback that removes the level that called it, and an
edge during a callback. It needs no overlay, but nothing may be connected to the
header pins:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=20 \
     ZEPHYR_APP=gpio_header ZEPHYR_APP_DIR=sw/zephyr/tests/gpio/gpio_header

Each test ends with ``PROJECT EXECUTION SUCCESSFUL``.

SPI
---

The SPI controller is the devicetree node ``spi0`` (``corejack,spi``), driven by
:repofile:`sw/zephyr/drivers/spi/spi_corejack.c`. The driver is built only into
apps that set ``CONFIG_SPI=y``. It offers the standard Zephyr SPI API, including
the options that Zephyr's SD card driver uses: a chip select that stays asserted
between transfers, and one that is active high. :doc:`axi4_fabric` lists the
board pins. A device is a child node of ``spi0`` whose ``reg`` is the number of
its chip select. The boards have chip select 0 on a header, and the AXKU5
has its micro SD slot on chip select 1; ``cs-gpios`` adds GPIOs as further chip
selects.

The controller has SiFive's register layout, but Zephyr's driver for that layout
(``sifive,spi0``) is not used. It keeps more frames under way than the receive
FIFO holds, so an interrupt during a transfer can lose frames, and the driver then
waits for them forever.

Limits:

-  SCK is at most 12.5 MHz. A lower speed is rounded down to the next one that
   the controller has; the lowest is about 3.1 kHz.
-  The driver polls the controller, so a transfer keeps the calling thread busy.
   The core limits the rate at high speeds: Ibex reaches about 88 kB/s, SERV
   about 8 kB/s.
-  Words have 8 bits. Other sizes, half duplex, slave mode and asynchronous
   transfers return ``-ENOTSUP``.

Zephyr's own test ``tests/drivers/spi/spi_loopback`` runs with
:repofile:`sw/zephyr/tests/spi/corejack.overlay` and
:repofile:`sw/zephyr/tests/spi/corejack.conf`. It needs a wire between MOSI and
MISO: Pmod JB pins 2 and 3 on the Arty, J8 pins 13 and 14 on the AXKU5. It skips
the word sizes that the driver does not support.

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=25 \
     ZEPHYR_APP=spi_loopback \
     ZEPHYR_APP_DIR=.tools/zephyrproject/zephyr/tests/drivers/spi/spi_loopback \
     ZEPHYR_EXTRA_ARGS="-DEXTRA_DTC_OVERLAY_FILE=$PWD/sw/zephyr/tests/spi/corejack.overlay -DEXTRA_CONF_FILE=$PWD/sw/zephyr/tests/spi/corejack.conf"

With a second wire, between chip select 0 and GPIO 0, the test also checks the
chip select. Connect Pmod JB pin 1 to Pmod JA pin 1 on the Arty, or J8 pin 11 to
pin 3 on the AXKU5, and use
:repofile:`sw/zephyr/tests/spi/corejack_cs.overlay` instead of
``corejack.overlay``. This does not work on SERV, which has no GPIO interrupts.
Remove this wire before running an app that drives GPIO 0, such as
``spi_corejack`` below or ``gpio_smoke``.

:repofile:`sw/zephyr/tests/spi/spi_corejack` covers what that test leaves out:
frames that a previous program left in the controller, long interrupts during a
transfer, the rounding of the clock, refused settings and a GPIO as chip select.
It needs the wire between MOSI and MISO, and nothing may be connected to GPIO 0:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=20 \
     ZEPHYR_APP=spi_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/spi/spi_corejack

On SERV, run both tests with ``make fpga-uart-load-zephyr`` and add
``-DCONFIG_SYS_CLOCK_TICKS_PER_SEC=100`` to ``ZEPHYR_EXTRA_ARGS``.
``spi_loopback`` also needs ``-DCONFIG_SPI_IDEAL_TRANSFER_DURATION_SCALING=400``
there, because it checks how long a transfer takes.

I2C
---

The I2C controller is the devicetree node ``i2c0`` (``corejack,i2c``), driven by
:repofile:`sw/zephyr/drivers/i2c/i2c_corejack.c`. The driver is built only into apps
that set ``CONFIG_I2C=y``, and offers the standard Zephyr I2C API. A device is a child
node of ``i2c0`` whose ``reg`` is its address. :doc:`axi4_fabric` lists the board pins.

The Arty has no I2C device of its own, and ``i2c0`` runs at 100 kHz there. On the AXKU5
it runs at 400 kHz, with the board's temperature sensor (``temp0``, Zephyr's ``lm75``
driver) and EEPROM (``eeprom0``, ``atmel,at24``). The board's real-time clock is not
described, because Zephyr's driver for the similar DS1307 does not store the month in
the way these clocks need.

The registers are those of the OpenCores and SiFive controllers, but Zephyr's driver for
them (``sifive,i2c0``) is not used. It waits forever if a device holds SCL low, does not
send a STOP after an error, and reads data from a device that did not answer.

Limits:

-  The bus runs at 100 or 400 kHz. Other speeds, 10-bit addresses and target mode are not
   supported.
-  The driver polls the controller, so a transfer keeps the calling thread busy. At 25 MHz,
   handling an interrupt takes longer than a byte at 400 kHz. Reading 16 bytes from
   a register of a device takes about 0.9 ms at 400 kHz and 2.2 ms at 100 kHz on Ibex,
   and 4.2 and 5.7 ms on SERV.
-  A transfer ends with ``-ETIMEDOUT`` after 100 ms plus 1 ms per byte, for example because
   a device holds SCL low. If a device holds SDA low, ``i2c_recover_bus()`` sends the
   clock pulses that free it. The driver also does this when it starts.

:repofile:`sw/zephyr/tests/i2c/i2c_corejack` tests the driver, in simulation or on a
board:

.. code:: bash

   make sim-run-zephyr CORE=ibex SIM_TIMEOUT_CYCLES=8000000 \
     ZEPHYR_APP=i2c_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/i2c/i2c_corejack
   make fpga-run-zephyr CORE=ibex BOARD=axku5 GDB_TIMEOUT=15 \
     ZEPHYR_APP=i2c_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/i2c/i2c_corejack

The simulation has a small memory on the bus, which the test also writes. On the AXKU5
it reads the sensor and the EEPROM, and never writes the EEPROM. On the Arty, it can
hold each line low through GPIO: connect ``SCL`` on header J3 to Pmod JA pin 1 and ``SDA``
to Pmod JA pin 2. Without these wires, it skips that part. In simulation, SERV needs
``SIM_TIMEOUT_CYCLES=30000000``.

Timers and PWM
--------------

The timers are the devicetree nodes ``timer0`` to ``timer3``, driven by Zephyr's own drivers for
AMD's AXI Timer. The ``compatible`` of a node decides what the timer is:

-  ``xlnx,xps-timer-1.00.a-pwm``: a PWM output, for apps with ``CONFIG_PWM=y``. This is the
   setting of ``timer0`` to ``timer2``.
-  ``xlnx,xps-timer-1.00.a``: a counter with a periodic callback and one alarm, for apps with
   ``CONFIG_COUNTER=y``. This is the setting of ``timer3``.

All four nodes have the properties for both, so an app can change one in a devicetree
overlay:

.. code:: dts

   &timer3 {
           compatible = "xlnx,xps-timer-1.00.a-pwm";
   };

:doc:`axi4_fabric` lists the board pins. On the Arty, the three colors of LD0 are PWM LEDs
with the names that Zephyr's samples expect, so ``samples/basic/blinky_pwm``,
``samples/basic/fade_led`` and ``samples/basic/rgb_led`` run unchanged. The green part of LD0 is
also ``led0``, and lights if either of them is on.

Limits, all from Zephyr's drivers:

-  The PWM driver restarts the output at every change, so one period is irregular. That is
   not visible on an LED, but a servo or motor driver gets one odd pulse. The bare-metal
   driver has no such pulse.
-  A pulse, or the pause between two pulses, of one clock cycle (40 ns) is refused.
-  Alarms are relative, for example 5 ms from now. Absolute ones return ``-ENOTSUP``.
-  The counter driver needs its interrupt, so ``timer3`` is disabled on SERV. PWM works there.

:repofile:`sw/zephyr/tests/timer/timer_corejack` tests the counter, its alarm and PWM 0, in
simulation or on a board:

.. code:: bash

   make sim-run-zephyr CORE=ibex SIM_TIMEOUT_CYCLES=5000000 \
     ZEPHYR_APP=timer_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/timer/timer_corejack
   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=15 \
     ZEPHYR_APP=timer_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/timer/timer_corejack

It measures PWM 0 through GPIO 2, which the simulation connects to it. On a board this takes a
wire: Pmod JC pin 1 to Pmod JA pin 3 on the Arty, J8 pin 17 to J8 pin 5 on the AXKU5. Without
it, the test skips this part. On SERV, add ``-DCONFIG_SYS_CLOCK_TICKS_PER_SEC=100`` to
``ZEPHYR_EXTRA_ARGS``. In simulation it also needs ``SIM_TIMEOUT_CYCLES=20000000``.

Zephyr's own test ``tests/drivers/counter/counter_basic_api`` finds the counter by itself. It
skips the cases that need more than one alarm or absolute ones. In simulation it takes 55
million cycles, so run it on a board. ``tests/drivers/pwm/pwm_gpio_loopback`` uses the same wire,
with :repofile:`sw/zephyr/tests/pwm/corejack.overlay` and
:repofile:`sw/zephyr/tests/pwm/corejack.conf`. It needs GPIO interrupts, so it does not work on
SERV:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=20 \
     ZEPHYR_APP=pwm_gpio_loopback \
     ZEPHYR_APP_DIR=.tools/zephyrproject/zephyr/tests/drivers/pwm/pwm_gpio_loopback \
     ZEPHYR_EXTRA_ARGS="-DEXTRA_DTC_OVERLAY_FILE=$PWD/sw/zephyr/tests/pwm/corejack.overlay -DEXTRA_CONF_FILE=$PWD/sw/zephyr/tests/pwm/corejack.conf"

CRC
---

The CRC-32 accelerator is the devicetree node ``crc0`` (``corejack,crc``), driven by
:repofile:`sw/zephyr/drivers/crc/crc_corejack.c`. It is also the chosen device
``zephyr,crc``. An app only has to set ``CONFIG_CRC=y``: Zephyr's own ``crc32_ieee()`` and
``crc32_ieee_update()`` then use the accelerator, and all other CRC functions stay
software.

A call has a fixed cost, mainly for the driver's lock, so the accelerator is faster
from about 16 bytes on Ibex and 24 bytes on CVA6. In simulation, 1024 bytes take
1,858 cycles instead of 93,408 on Ibex, and 2,514 instead of 124,124 on CVA6.

Limits:

-  The driver calculates ``CRC32_IEEE`` with both reverse flags, which is the CRC of
   Ethernet, gzip and zlib. Other settings return an error.
-  The buffer must be in RAM. Otherwise ``crc_update`` returns ``-EIO``, but
   ``crc32_ieee()`` cannot report an error and returns 0.
-  The driver waits for a mutex, so do not call these functions from an interrupt
   handler. Zephyr's software versions do allow that.
-  It polls, so a calculation keeps the calling thread busy.
-  For a bitstream with another accelerator, or none, disable ``crc0`` and delete the
   chosen ``zephyr,crc`` in a devicetree overlay.

Unlike Zephyr's other CRC drivers, this one does not stay locked between ``crc_begin``
and ``crc_finish``. Several calculations can be under way at the same time.

:repofile:`sw/zephyr/tests/crc/crc_corejack` tests the driver and ``crc32_ieee()``, in
simulation or on a board:

.. code:: bash

   make sim-run-zephyr CORE=ibex SIM_TIMEOUT_CYCLES=5000000 \
     ZEPHYR_APP=crc_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/crc/crc_corejack
   make fpga-run-zephyr CORE=ibex BOARD=arty_a7_100t GDB_TIMEOUT=20 \
     ZEPHYR_APP=crc_corejack ZEPHYR_APP_DIR=sw/zephyr/tests/crc/crc_corejack

On SERV, add ``-DCONFIG_SYS_CLOCK_TICKS_PER_SEC=100`` to ``ZEPHYR_EXTRA_ARGS``. In
simulation it also needs ``SIM_TIMEOUT_CYCLES=30000000``.

Of Zephyr's own ``tests/drivers/crc``, only ``test_crc_32_ieee`` fits this driver: the others are
skipped, or need CRC-32C and fail.

SD card (AXKU5)
---------------

The micro SD slot is the disk ``SD``, through Zephyr's own SD card driver on
``spi0``. :repofile:`sw/zephyr/tests/sd` reads a card and never writes to it. Ibex
reads about 60 kB/s. The card must hold a partition table or a FAT file system:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=axku5 GDB_TIMEOUT=20 \
     ZEPHYR_APP=sd_read ZEPHYR_APP_DIR=sw/zephyr/tests/sd

Zephyr's own test ``tests/subsys/sd/sdmmc`` overwrites the start of the card.

Apps can also open files by name, through Zephyr's file system API and its
``fatfs`` module. Mount the card at ``/SD:`` as ``FS_FATFS``, with
``CONFIG_FILE_SYSTEM=y`` and ``CONFIG_FAT_FILESYSTEM_ELM=y``. Without
``CONFIG_FS_FATFS_LFN=y``, file names have at most 8 characters and a 3-character
extension.

:repofile:`sw/zephyr/tests/sd_files` creates, reads, appends to, overwrites,
truncates, renames and deletes a file. **It writes to the card**, but only to files
that start with ``corejack_sd_files_test``, and deletes them again. Ibex reaches about
35 kB/s this way, both writing and reading:

.. code:: bash

   make fpga-run-zephyr CORE=ibex BOARD=axku5 GDB_TIMEOUT=20 \
     ZEPHYR_APP=sd_files ZEPHYR_APP_DIR=sw/zephyr/tests/sd_files

Limits:

-  The card must have a FAT12, FAT16 or FAT32 file system. New cards over 32 GB
   normally have exFAT, which needs ``CONFIG_FS_FATFS_EXFAT=y`` (not tested).
-  Mounting never formats a card. Zephyr's default is to format a card that has no
   FAT file system, which would erase a new exFAT card, so the AXKU5 board files turn
   ``CONFIG_FS_FATFS_MOUNT_MKFS`` off.
-  The slot's power is always on, so a reset of the core does not reset the card. If
   a program stops in the middle of a transfer, the next program may need two or
   three attempts to start the card, as both tests do. In rare cases the card stops
   answering altogether, until the board's power is switched off and on.
-  A thread that uses files needs a larger stack than the default of 2 KiB for
   ``main``: the test uses up to 1.7 KiB on Ibex and 2.2 KiB on CVA6. It sets
   ``CONFIG_MAIN_STACK_SIZE=4096``.
-  Files get a fixed date, because there is no real-time clock.

Current Bring-Up Limits
-----------------------

This is not yet a complete RTOS platform. Before promoting Zephyr support, the
following platform services must be validated or explicitly ruled out:

-  automated FPGA timer-smoke acceptance coverage for every supported loading
   path
-  Zephyr flash/debug runner integration
-  broader FPGA OpenOCD/GDB load/run acceptance path

Debug-capable cores use the existing FPGA debug flow to load ``zephyr.elf`` into
SRAM and observe UART output. SERV uses the UART SRAM loader to load
``zephyr.bin``.
