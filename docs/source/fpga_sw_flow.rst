FPGA And Software Flow
======================

This repo keeps the FPGA and software flow shaped around a generic CoreJack
platform:

-  board-specific logic stays under ``rtl/platform/fpga/boards/<board>/``
-  reusable SoC hardware stays in ``rtl/top/`` and below
-  RISC-V core-specific adaptation stays under ``rtl/cores/``
-  software tests live under ``sw/c/<app>/``

The first concrete target is:

-  board: AXKU5
-  core adapter: ``corejack_ibex_socket_adapter``
-  debug: ``riscv-dbg`` over external JTAG
-  UART: APB UART at ``0x10000000``
-  RAM: banked SRAM at ``0x80000000``
-  clock: ``25 MHz``
-  UART baud: ``115200``

For every core listed in :doc:`support_matrix` as
FPGA-supported, this baseline has been validated on hardware: OpenOCD can
examine the target (for debug-capable cores) or the UART SRAM loader can
release the hart (for non-debug cores), software loads into SRAM, and
``hello_world`` prints over UART. The interactive halt, register-read, and
single-step flow has been validated for the cores marked as
OpenOCD/GDB-supported in the same table.

Build The Bitstream
-------------------

Generate the FuseSoC/Vivado build tree:

.. code:: bash

   make fpga-setup

Build the bitstream:

.. code:: bash

   make fpga-bit

FPGA targets whose descriptor status is ``planned`` are intentionally blocked
unless the command opts in:

.. code:: bash

   make fpga-bit CORE=<planned-core> BOARD=<board> ALLOW_PLANNED=1

Use this only for experimental synthesis/bring-up. A target should be promoted
to ``supported`` only after FPGA programming, software loading/running, and any
claimed debug flow have been validated.

The default target is derived from:

.. code:: text

   CORE=ibex
   BOARD=axku5
   FPGA_TOP=corejack_$(BOARD)_wrap

That gives the current top ``corejack_axku5_wrap``. Core selection is handled
below the board wrapper by the generic ``soc_top`` / core-region parameter path,
so adding another FPGA-capable core should not require a second AXKU5 wrapper.
The ``CORE_TYPE`` value comes from the selected core descriptor and is passed to
Vivado as the ``CoreType`` Verilog top-level parameter.

The Vivado project and bitstream are written under:

.. code:: text

   build/fpga/<board>/<core>/fusesoc-fpga/

For the default target this resolves to:

.. code:: text

   build/fpga/axku5/ibex/fusesoc-fpga/

For a single board and core, set ``FPGA_WORK_ROOT`` to select a different
build directory. A Make command-line value takes precedence over the
environment. Leave it unset for multi-core sweeps so each core gets its
own directory. FuseSoC cleans the selected directory when rebuilding.

``make fpga-bit`` also writes ``.corejack_bitstream_manifest`` in the work root.
The manifest records the selected core/board, bitstream path, bitstream
timestamp and SHA-256, git commit information, dirty-tree status, a hash of the
tracked design inputs, and the Vivado version visible during manifest creation.
This lets later acceptance runs distinguish a current bitstream from a stale or
wrong-core bitstream before programming the FPGA.

``GIT_DESCRIBE_AT_MANIFEST`` in the manifest carries the output of
``git describe --always --dirty --broken``. Once the repository has a release
tag (for example ``vX.Y.Z``), this field gives a human-readable build identity
such as ``vX.Y.Z`` for a clean tagged build or ``vX.Y.Z-3-gabc1234-dirty`` for a
post-tag work-in-progress build. It is the recommended way to identify which
build of CoreJack produced a given bitstream.

To backfill provenance for an existing bitstream without rebuilding it, run:

.. code:: bash

   make fpga-manifest CORE=<core> BOARD=<board>

Backfilled manifests use the bitstream modification time to choose a
best-effort git commit. Fresh ``make fpga-bit`` manifests use the exact current
``HEAD``.

Program the bitstream through the generated Vivado Makefile:

.. code:: bash

   make fpga-pgm

Equivalently, after ``make fpga-setup`` or ``make fpga-bit``, you can run the
generated target directly:

.. code:: bash

   make -C build/fpga/axku5/ibex/fusesoc-fpga pgm

.. _compare-fpga-builds:

Compare FPGA Builds
-------------------

See :doc:`fpga_metrics` for the published comparison and downloadable tables.

Run ``make fpga-metrics`` to print a summary and write ``build/fpga/metrics.csv``.
It reads the routed reports already produced by ``make fpga-bit`` or
``make fpga-report``. It needs neither Vivado nor a connected board.

By default the command scans all supported board and core combinations in
their descriptor-defined work directories. Set ``BOARD``, ``CORE``, or both to
filter the results. Each run replaces the output CSV. Set ``FPGA_METRICS_CSV``
to keep a separate snapshot.

.. code:: bash

   make fpga-metrics
   make fpga-metrics BOARD=arty_a7_100t FPGA_METRICS_CSV=build/fpga/arty.csv
   make fpga-metrics CORE=ibex FPGA_METRICS_CSV=build/fpga/ibex.csv

For a single board and core, you can also pass ``FPGA_REPORT_DIR`` to read an
experimental build. Scans skip missing report directories with a warning.
A missing explicitly selected build, an incomplete report pair, or a malformed
report fails the command before it replaces the CSV.

* Resource counts come from the inclusive top-level row in
  ``utilization_hier.rpt``. BRAM36 equivalents count each RAMB18 as half a RAMB36.
  The CSV also records the individual counts and leaves URAM blank on devices
  whose reports omit that column.
* ``timing_key.txt`` gives the constrained core clock period and worst setup
  slack (WNS) in ns. Core WNS covers paths within ``core_clk_raw``. Design WNS
  includes other groups such as JTAG and I/O. A negative design WNS gives
  ``Met=0`` and stays in the results. MHz is the configured frequency.
  Half-cycle paths make a maximum frequency estimate from WNS unreliable.
* ``Inputs`` compares the bitstream manifest's design input hash with this
  checkout (``match`` or ``different``). Missing hashes and backfilled manifests
  give ``unknown``. Check this field before comparing builds across revisions.
  The CSV includes the Vivado version, device, report directory and available
  manifest details, including the commit and dirty-tree flag.

Add A Software Test
-------------------

Create a directory with a ``main.c``:

.. code:: text

   sw/c/my_test/main.c

Use the common runtime helpers:

.. code:: c

   #include "printf.h"
   #include "sim_ctrl.h"

   int main(void) {
     printf("my_test\n");
     sim_ctrl_pass();
     return 0;
   }

The CMake project auto-discovers app directories with ``main.c``.

Build Software
--------------

.. code:: bash

   make sw-build SW_APP=my_test TARGET=fpga

This produces, under ``sw/build/fpga/<core>/<toolchain>/my_test/``:

.. code:: text

   cmake/my_test/my_test
   my_test.bin
   my_test.dis
   bank_0.hex
   ...
   bank_7.hex

For the default ``CORE=ibex`` and ``TOOLCHAIN=riscv-multilib`` selection this
resolves to ``sw/build/fpga/ibex/riscv-multilib/my_test/``. The simulation
target writes to ``sw/build/sim/<core>/<toolchain>/<app>/`` instead.

The ``bank_N.hex`` files match the current interleaved SRAM layout. Each line
contains one 64-bit SRAM word:

.. code:: text

   bank = word64_index % NUM_BANKS

``NUM_BANKS`` (``mk/sw.mk``) is not written down twice: it is read from
``mem_ss_pkg::MemNumBanksDefault`` — the same constant ``soc_top``'s ``MemNumBanks``
defaults to — via ``bin/validate_target.py --mem-num-banks``.

Run In Simulation
-----------------

.. code:: bash

   make sim-run-sw SW_APP=my_test

The simulation target rebuilds the selected app, passes the app build directory
as ``+MEM_PATH=sw/build/sim/<core>/<toolchain>/<app>``, watches UART output, and uses
``sim_ctrl_pass()`` / ``sim_ctrl_fail(code)`` as the completion signal.

``bench_smoke`` runs 4,096 iterations of an integer loop with a volatile state
in RAM. It checks the final state and accumulator and fails if the timer did
not advance. Run it on the default core or across all supported cores with
the sweep's eight-million-cycle budget.

.. code:: bash

   make sim-run-sw SW_APP=bench_smoke
   make sim-sweep BOARD=axku5 SIM_SWEEP_APPS=bench_smoke

The firmware reads the low word of CLINT ``mtime`` immediately before and
after the loop. Each tick spans two SoC cycles, including on SERV and
PicoRV32, which lack ``mcycle``. The cycle count includes timer access
overhead and excludes UART printing and result checks.

See :ref:`bench-smoke-csv` for the CSV output and FPGA commands.

The ``dma_smoke`` app checks that an out-of-RAM source sets the iDMA error
flag and leaves the destination untouched. It clears the error and verifies
aligned, unaligned, 1 KiB and queued copies, plus interrupt delivery on cores
with external interrupts. The default simulation budget covers Ibex.
For slower cores such as CVW and SERV, use ``SIM_TIMEOUT_CYCLES=8000000``.

.. code:: bash

   make sim-run-sw SW_APP=dma_smoke

For the PLIC there is ``plic_smoke``, which validates poll-mode claim/complete,
threshold masking, and interrupt-driven delivery of the UART interrupt through
``sw/c/common/plic.h`` and the crt0 vector table. SERV and PicoRV32 have no
external interrupt input, so they run only the poll case. It fits the default
simulation budget on every core:

.. code:: bash

   make sim-run-sw SW_APP=plic_smoke

``gpio_smoke`` tests the GPIO outputs, the set and clear registers and the edge
and level flags on the header pins, which it drives and reads back. Disconnect
anything from Pmod JA (Arty) or J8 pins 3-10 (AXKU5) before running it on a board. On
cores with an external interrupt it also takes a GPIO interrupt through the PLIC;
the others poll:

.. code:: bash

   make sim-run-sw SW_APP=gpio_smoke

SERV needs ``SIM_TIMEOUT_CYCLES=8000000`` for it.

``spi_smoke`` sends data in all four SPI modes and expects it back. The simulation
connects the controller's output to its input. On a board, first connect MOSI to
MISO with a wire: Pmod JB pins 2 and 3 (Arty) or J8 pins 13 and 14 (AXKU5).
It also fills the receive FIFO above its watermark and checks that the PLIC sees
the interrupt. On cores with an external interrupt, the interrupt handler
receives a further transfer:

.. code:: bash

   make sim-run-sw SW_APP=spi_smoke

SERV needs ``SIM_TIMEOUT_CYCLES=8000000`` for this one too.

``crc_smoke`` compares the CRC accelerator with a CRC calculated in software: the
published check value, unaligned buffers, a large buffer in one run and in pieces,
and a buffer that runs past the end of the RAM. It prints how many cycles the
software and the accelerator took for the large buffer. The end of a run is checked
at the PLIC and, on cores with an external interrupt, with an interrupt handler:

.. code:: bash

   make sim-run-sw SW_APP=crc_smoke

SERV needs ``SIM_TIMEOUT_CYCLES=8000000`` here as well.

``i2c_smoke`` addresses an I2C device that is not there and expects no answer. Then it
sends the clock pulses that free a stuck device. The end of a command is checked at the
PLIC and, on cores with an external interrupt, with an interrupt handler:

.. code:: bash

   make sim-run-sw SW_APP=i2c_smoke

Its data transfers depend on what is on the bus:

-  In simulation, it writes to a small memory and reads it back at 100 and 400 kHz.
-  On a board, it first prints the addresses of all devices that answer.
-  On the AXKU5, it reads the temperature sensor and the EEPROM at both speeds. It
   also changes a volatile register of the sensor and restores it. The EEPROM is never
   written.
-  On the Arty, connect ``SCL`` of header J3 to Pmod JA pin 1 and ``SDA`` to JA pin 2. The
   app then plays an I2C device itself through GPIO 0 and 1, at 1 kHz. Without the
   wires it skips this part.

``timer_smoke`` compares the timers with the CLINT's clock, and checks that each one reaches its
own PLIC source. On cores with an external interrupt, it also takes periodic interrupts:

.. code:: bash

   make sim-run-sw SW_APP=timer_smoke

SERV needs ``SIM_TIMEOUT_CYCLES=8000000`` here as well. The app also measures the PWM output of
timer 0 through GPIO 2. The simulation connects the two. On a board this takes a wire: Pmod JC
pin 1 to Pmod JA pin 3 (Arty) or J8 pin 17 to J8 pin 5 (AXKU5). Without it, the app skips
this part. The wire can stay in place for the other apps, because the PWM pin is only
driven in PWM mode.

``timer_uart_smoke`` takes one CLINT machine-timer interrupt. On CV32E40X
and CVW it first checks that ``rdtime`` and ``rdtimeh`` track the memory-mapped
counter, temporarily writing a nonzero high word and then restoring it.
PicoRV32 skips the test because it is built without interrupts.
SERV has no vectored ``mtvec`` mode and decodes
``wfi`` as ``ebreak``, so on SERV the app points ``mtvec`` straight at its
handler and spins instead of sleeping:

.. code:: bash

   make sim-run-sw SW_APP=timer_uart_smoke

``irq_state_smoke`` checks that reading ``mie`` or ``mhartid`` leaves the timer
interrupt enabled, that ``mstatus.MPIE`` can be written and read, and that a
timer interrupt during an interrupt lock or an ``ecall`` is handled correctly.
Unpatched SERV fails all four cases. PicoRV32 skips them because it is built
without interrupts:

.. code:: bash

   make sim-run-sw SW_APP=irq_state_smoke

Run On FPGA
-----------

Start OpenOCD:

.. code:: bash

   make openocd

In another terminal, monitor the UART. The exact ``/dev/ttyUSBx`` assignment is
host-dependent; prefer ``/dev/serial/by-id/`` when identifying the CP210x UART
bridge. On the validated setup it was ``/dev/ttyUSB1``:

.. code:: bash

   picocom -b 115200 /dev/ttyUSB1

In another terminal, load the selected ELF into RAM and stay in GDB:

.. code:: bash

   make fpga-load-sw SW_APP=my_test

For a one-command batch run with a timeout:

.. code:: bash

   make fpga-run-sw SW_APP=my_test GDB_TIMEOUT=10

The ELF load path uses the debug module's system bus access path, so RAM can be
programmed after the bitstream is already running.

For interactive breakpoints and stepping, see
:doc:`FPGA OpenOCD/GDB debugging <fpga_debug_stepping>`.

Known-good smoke sequence:

.. code:: bash

   source sourceme.sh
   make fpga-bit
   make fpga-pgm
   make openocd
   make fpga-run-sw SW_APP=hello_world GDB_TIMEOUT=10

For a repeatable board-level acceptance sweep across all cores listed in the
selected board descriptor:

.. code:: bash

   source sourceme.sh
   make deps
   make smoke
   make fpga-accept BOARD=axku5 UART_DEV=/dev/serial/by-id/<uart-device>

``make fpga-accept`` runs ``bin/fpga_debug_acceptance.sh`` with the descriptor
core list. The flow builds each core in its own FPGA work root and programs the
board. Debug-capable cores use the OpenOCD/GDB firmware load path and optional
GDB step smoke. Supported cores without debug support use the UART SRAM loader,
which requires ``UART_DEV``. The summary lists the work root, bitstream, UART
log and result for each core and application.

Multiple applications per bitstream
-----------------------------------

To run the seven bare-metal smoke applications on selected Arty cores, place the
wire that ``spi_smoke`` needs, set ``UART_DEV`` to the board's serial device and run
the following command.

.. code:: bash

   make fpga-accept BOARD=arty_a7_100t UART_DEV="$UART_DEV" \
     FPGA_ACCEPT_CORES="ibex cvw cva6" \
     FPGA_ACCEPT_APPS="hello_world dma_smoke plic_smoke gpio_smoke spi_smoke crc_smoke i2c_smoke timer_smoke"

Omit ``FPGA_ACCEPT_CORES`` for the board's full supported set. For one
core, ``make fpga-debug-accept CORE=ibex`` accepts the same application list.
Without ``FPGA_ACCEPT_APPS``, both targets use ``SW_APP``, which defaults to
``hello_world``. Zephyr continues to use ``ZEPHYR_APP`` alone.

For each core, the helper simulates the selected apps in order and builds
one bitstream. It checks the manifest and programs that bitstream before
each app to reset peripherals and return the UART loader to command mode.
Firmware is built before the UART capture starts, so ``--uart-timeout`` only
has to cover loading and running it.
Each debug-capable core also runs the GDB step check for every app.
Multiple apps get a default budget of 8 million simulation cycles each,
except CoreMark, which gets 60 million.
Set ``SIM_TIMEOUT_CYCLES`` to override it.

Multiple apps require ``UART_DEV`` on both load paths. Acceptance checks the
banner, app-specific markers and final success line from
``cfg/validation/uart_banners.yaml``. The first failure stops the sweep. UART, OpenOCD
and GDB step logs under ``logs/fpga_acceptance/`` include the app name during
a sweep. Single-app runs keep the original filenames.

To repeat just the hardware checks with an existing matching bitstream,
use the helper directly. Its ``--app`` option also accepts comma-separated names.

.. code:: bash

   bin/fpga_debug_acceptance.sh --board arty_a7_100t --cores ibex --uart "$UART_DEV" \
     --app hello_world,dma_smoke,plic_smoke,gpio_smoke,spi_smoke,crc_smoke,i2c_smoke,timer_smoke \
     --skip-sim --skip-bit

For an existing build in a custom directory, pass the same work root
to the helper. It checks the manifest, programs the FPGA and reports
the bitstream path using that directory.

.. code:: bash

   FPGA_WORK_ROOT="$PWD/build/custom/arty_a7_100t/ibex" \
     bin/fpga_debug_acceptance.sh --board arty_a7_100t --cores ibex \
       --uart "$UART_DEV" \
       --app hello_world,dma_smoke,plic_smoke,gpio_smoke,spi_smoke,crc_smoke,i2c_smoke,timer_smoke \
       --skip-sim --skip-bit

.. _bench-smoke-csv:

Collect benchmark results
-------------------------

See the :doc:`FPGA performance comparison <fpga_performance>` for the
hardware and simulation results and a downloadable CSV.

Select ``bench_smoke`` alone or alongside other bare-metal apps. The
benchmark defaults to eight million simulation cycles and requires UART
capture on either FPGA load path. A single simulation writes its log and
CSV beside the JUnit file under ``build/sim/results/``. A successful
``sim-sweep`` also writes ``build/sim/sweep/bench_smoke.csv`` after all
workers finish. Only selected, unskipped benchmark runs contribute rows.

.. code:: bash

   make sim-sweep BOARD=axku5 SIM_SWEEP_APPS=bench_smoke SIM_SWEEP_JOBS=4
   make fpga-accept BOARD=arty_a7_100t FPGA_ACCEPT_CORES="ibex serv" \
     FPGA_ACCEPT_APPS="hello_world bench_smoke" UART_DEV="$UART_DEV"

FPGA acceptance writes ``logs/fpga_acceptance/bench_smoke_<board>.csv``
with separate ``sim`` and ``fpga`` rows for each core. The helper's
``--skip-sim`` and ``--skip-run`` omit the corresponding measurements.
For example, reuse matching bitstreams and collect hardware results only.

.. code:: bash

   bin/fpga_debug_acceptance.sh --board arty_a7_100t --uart "$UART_DEV" \
     --app bench_smoke --skip-bit --skip-sim

Each row includes the clock, iteration and cycle counts, checksum values,
source log, cycles per iteration, elapsed milliseconds and iterations per
second (``iters * clock_hz / cycles``). The calculation uses the board clock
(normally 25 MHz). The testbench itself uses a 20 ns clock period.
``bin_bytes`` counts the target's loadable image, including alignment padding
and excluding the stack and BSS. Simulation and FPGA builds can differ in
code placement and cycle count even for the same source.

When a matching bitstream manifest and routed utilization report are
available, the collector includes the :doc:`whole-SoC LUT count <fpga_metrics>`
and iterations per second per 1,000 LUTs. These cells stay empty for absent,
stale or backfilled builds.

To regenerate a simulation CSV from existing sweep logs, reuse the same
board and core selection. The collector checks the firmware build's target,
core and board and rejects a binary newer than its log. Save the CSV before
rebuilding the same core for a different board.

.. code:: bash

   make sim-bench-csv BOARD=axku5 SIM_BENCH_CSV=build/sim/baseline.csv

.. _coremark:

CoreMark
--------

See :doc:`fpga_coremark` for measured throughput, efficiency and the
results of both seed sets across all supported FPGA configurations.

Select ``SW_APP=coremark`` to run the upstream 2,000-byte workload on one
core. The first build downloads the revision pinned in ``mk/sw.mk`` with
``curl``, checks its SHA-256 digest and unpacks it under ``.tools/``. The
port in ``sw/c/coremark/`` uses stack storage, volatile seeds, CLINT
``mtime`` and the existing UART driver. The five benchmark sources and
``coremark.h`` are unchanged.

.. code:: bash

   make sim-run-sw CORE=ibex BOARD=axku5 SW_APP=coremark
   make sw-build TARGET=fpga CORE=ibex BOARD=axku5 SW_APP=coremark
   cmp sw/build/{sim,fpga}/ibex/riscv-multilib/coremark/coremark.bin

Both targets use the board baud rate and finish with the same UART marker.
The simulator stops on that marker. The collector then checks the full
report, including the seed, list, matrix and state CRCs, iteration count,
elapsed ticks and upstream validation result. It writes the log and CSV to
``build/sim/results/``. A missing or malformed report fails the command.

The default ``COREMARK_ITERATIONS=1`` is a functional check. For a run
shorter than ten seconds, upstream prints a minimum-duration error and
``Errors detected``. The collector accepts only that specific error with
matching CRCs, labels the row ``short`` and leaves both throughput fields
empty. A short run cannot supply a CoreMark score.

For longer runs, set a fixed iteration count or use
``COREMARK_ITERATIONS=0`` for upstream calibration. Run both
``COREMARK_RUN=performance`` (default) and ``COREMARK_RUN=validation``.
The integer-only UART report truncates elapsed seconds. The collector
uses the full tick count, at two SoC cycles per tick, to compute the
rate. The port rejects intervals above 32 bits of ticks (about 344 s
at 25 MHz). A ``validated`` row covers one seed set. Follow the
`upstream run and reporting rules <https://github.com/eembc/coremark#run-rules>`__
before publishing results.

CoreMark is opt-in for sweeps. Set ``SIM_SWEEP_APPS=coremark`` to select it.
The default budget of 60 million cycles covers one iteration on SERV,
including UART output. Set ``SIM_SWEEP_TIMEOUT_CYCLES`` to override the
budget for every app in the sweep. The aggregate CSV goes to
``build/sim/sweep/coremark.csv``. Recollect it from matching logs and
firmware with ``make sim-bench-csv SIM_BENCH_APP=coremark`` and the same
board and core selection.

FPGA acceptance requires UART capture. For calibrated runs, skip simulation
and allow enough time for calibration and measurement on the selected core.
This example reuses an existing matching bitstream. Save the logs and
``logs/fpga_acceptance/coremark_<board>.csv`` before changing the seed set,
as the next invocation reuses those paths.

.. code:: bash

   COREMARK_ITERATIONS=0 COREMARK_RUN=performance \
     bin/fpga_debug_acceptance.sh --board axku5 --cores ibex --app coremark \
       --uart "$UART_DEV" --skip-bit --skip-sim --gdb-timeout 60 --uart-timeout 75

Expected hello_world UART output
--------------------------------

.. code:: text

   === CoreJack SoC Demo ===
   Target: fpga
   Core: ibex
   Board: axku5
   UART base: 0x10000000
   Clock: 25000000 Hz, baud: 115200
   UART and JTAG debug path are alive.

For UART-loader cores, the final line is:

.. code:: text

   UART path is alive.

Core Swapping Intent
--------------------

The long-term core boundary is the ``rtl/cores/`` adapter layer, not the board
wrapper. A core adapter should translate from a concrete core's native ports to
the platform-visible instruction/data/debug/interrupt contract. The board wrapper
should remain limited to clock/reset, FPGA primitives, constraints, and physical
pin wiring. Each board wrapper exposes a ``CoreType`` parameter and passes it into
``soc_top``; the FPGA build sets it from the selected core descriptor.

The user-facing Make variables are ``CORE`` and ``BOARD``. The Makefile
validates those selections and derives the FPGA build settings from the
descriptor files: ``FPGA_TOP``, ``FPGA_TARGET``, ``FPGA_WORK_ROOT``, and
``OPENOCD_CFG``. It also derives ``CORE_TYPE``, which drives the FPGA top-level
``CoreType`` parameter. The descriptor resolver also exposes ``MARCH``, ``MABI``,
``TOOLCHAIN``, ``SOC_CLK_HZ``, and ``UART_BAUD``; these are visible through
``make target-config``. The software build consumes ``TOOLCHAIN``, ``MARCH``,
``MABI``, ``SOC_CLK_HZ``, and ``UART_BAUD`` so toolchain selection, compiler ISA
flags, and firmware-visible clock/UART defaults come from the selected
core/board descriptors.

The FPGA build path is the FuseSoC/Vivado flow behind ``make fpga-bit``.

See :doc:`Core and board descriptors <core_board_descriptors>` for the
descriptor direction.
