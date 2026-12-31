Simulation
==========

CoreJack's pre-silicon verification runs as `cocotb <https://www.cocotb.org/>`__
tests driving `Verilator <https://www.veripool.org/verilator/>`__-built models,
orchestrated by FuseSoC. The same generic ``soc_top`` is simulated across cores;
small testbench wrappers select the device under test for each flow.

Overview
--------

-  **Verilator** compiles the RTL into a cycle-accurate C++ model.
-  **cocotb** provides the Python testbench that stimulates and checks the
   model. The test logic lives under ``tb/``.
-  **FuseSoC** resolves the filesets and Verilator options for each simulation
   target and invokes the tool. Targets and their flags are defined in
   ``corejack.core``.
-  **Bender** provides the external HDL dependencies that FuseSoC consumes; the
   ``make`` simulation targets fetch the needed subset first (``deps-base`` or
   ``deps-core``).

The ``smoke`` flow exercises the ``EnablePlatform=0`` stub of ``soc_top`` and is pure
SystemVerilog/cocotb, so it needs **no RISC-V toolchain**. The software-driven
flows compile a bare-metal application and run it on the full platform, so they
additionally need a RISC-V GNU toolchain.

Simulation outputs are written under the ignored ``build/`` tree: the FuseSoC work
root is ``build/sim/fusesoc/<core>/<target>/``, cocotb results files land in
``build/sim/results/``, and optional waveforms land in ``build/waves/``.

``sim-run-sw`` keeps that work root between runs, because the software only
reaches the model at run time. Running another app, or the same one again, on a
core therefore reuses its compiled model; FuseSoC and Verilator rebuild it only
when a source, flag, or parameter changed. This saves about 20 s per run. A file
whose content changed without a newer timestamp (copied with ``cp -p`` or
unpacked from an archive) is not noticed; ``make clean`` forces a full rebuild.

cocotb exits with status 0 even when a test fails; it records the outcome in its
results file instead. Each cocotb target therefore checks that file after the run
and fails if any test failed or the file is missing, so ``make`` (and CI) fails
whenever a simulation does.

Prerequisites
-------------

-  **Always needed:** Verilator and Bender, plus the project virtual environment
   (``source sourceme.sh``) that provides FuseSoC, cocotb, and pytest. See
   :doc:`tooling` for pinned versions and the optional repo-local
   Verilator install (``make tool-verilator``). ``make check-tools FLOW=sim`` reports
   what is missing.
-  **Software-driven sims** (``make sim-run-sw``, ``make axi-smoke``): additionally a
   RISC-V GNU toolchain (default prefix ``riscv64-unknown-elf-*`` with RV32/RV64
   multilib). ``make toolchain-riscv`` builds a project-local one.

Simulation Targets
------------------

.. list-table::
   :header-rows: 1

   * - Target
     - Purpose
     - DUT / cocotb test
     - RISC-V toolchain
     - Deeper doc
   * - ``make smoke``
     - cocotb smoke against the ``EnablePlatform=0`` stub of ``soc_top``
     - ``smoke_dut`` / ``test_smoke``
     - no
     - —
   * - ``make sim-run-sw SW_APP=<app>``
     - build a bare-metal app and run it on the full platform
     - ``soc_dut`` / ``test_soc_sw``
     - yes
     - :doc:`fpga_sw_flow`
   * - ``make sim-run-zephyr``
     - build CoreJack's Zephyr app, or a Zephyr test, and boot it on the full platform,
       on a Zephyr-capable ``CORE``
     - ``soc_dut`` / ``test_soc_sw``
     - yes, and the Zephyr workspace
     - :doc:`zephyr_bringup`
   * - ``make debug-sim``
     - debug ROM and system-bus-access (SBA) regression
     - ``soc_dut`` / ``test_debug_integration``
     - no
     - :doc:`riscv_dbg_integration`
   * - ``make axi-adapter-sim``
     - AXI adapters, the ``axi_xbar`` system crossbar (incl. cross-target concurrency and same-target arbitration), protocol checker, and 32-to-64-bit lane behavior
     - ``axi_adapter_dut`` / ``test_axi_adapters``
     - no
     - :doc:`axi4_fabric`
   * - ``make uart-loader-sim``
     - UART SRAM loader protocol regression
     - ``uart_sram_loader_dut`` / ``test_uart_sram_loader``
     - no
     - :doc:`uart_sram_loader`
   * - ``make plic-sim``
     - ``soc_plic`` claim/complete, gateway, threshold and partial-write regression
     - ``plic_dut`` / ``test_plic``
     - no
     - :doc:`axi4_fabric`
   * - ``make gpio-sim``
     - ``soc_gpio`` outputs, input synchronization, edge and level interrupts, and a random run against a model, for each pin count in ``GPIO_SIM_PINS`` (default 2, 20 and 32)
     - ``gpio_dut`` / ``test_gpio``
     - no
     - :doc:`axi4_fabric`
   * - ``make spi-sim``
     - ``soc_spi`` against a model of an SPI device: clock modes, frame formats, chip select timing, FIFO limits, interrupts and random transfers, for each chip select count in ``SPI_SIM_CS`` (default 1, 3 and 8)
     - ``spi_dut`` / ``test_spi``
     - no
     - :doc:`axi4_fabric`
   * - ``make crc-sim``
     - ``soc_crc`` against a memory model with random delays: every alignment, random and split buffers, read errors, register writes while busy, reset during a run, interrupts and throughput
     - ``crc_dut`` / ``test_crc``
     - no
     - :doc:`axi4_fabric`
   * - ``make i2c-sim``
     - ``soc_i2c`` against a model of the bus with targets and a second controller: the times of the I2C specification at 100 and 400 kHz, clock stretching, glitches, arbitration, a stuck or disturbed bus, reset, interrupts, the register accesses of the Linux and Zephyr drivers and random transfers
     - ``i2c_dut`` / ``test_i2c``
     - no
     - :doc:`axi4_fabric`
   * - ``make timer-sim``
     - ``soc_timer`` for each timer count in ``TIMER_SIM_COUNTS`` (default 1, 3 and 4): exact periods and high times, 0 and 100 %, changes while running, interrupts, reset, and the register accesses of the Linux and Zephyr drivers
     - ``timer_dut`` / ``test_timer``
     - no
     - :doc:`axi4_fabric`
   * - ``make mem-ss-bench``
     - ``soc_mem_ss`` words/cycle against active ports and banks
     - ``mem_ss_bench_dut`` / ``test_mem_ss_bench``
     - no
     - :doc:`mem_ss_redesign`
   * - ``make mem-bw-bench``
     - system CPU + iDMA memory bandwidth, timed with the ``mcycle`` CSR
     - ``soc_dut`` / ``mem_bw_smoke`` app
     - yes
     - :doc:`axi4_fabric`
   * - ``make sv-tb TB=<bench>``
     - a self-checking SystemVerilog bench, no cocotb: ``tb_mem_ss`` (``soc_mem_ss`` guarantees) or ``tb_axi_to_mem`` (``soc_axi_to_mem`` against ``soc_mem_ss``); ``SV_TB_XILINX_SRAM=1`` selects the Xilinx SRAM slice, ``SV_TB_SINGLE_PORT=1`` gives ``tb_mem_ss`` a single port
     - ``tb_mem_ss`` / ``tb_axi_to_mem`` (no cocotb)
     - no
     - :doc:`mem_ss_redesign`, :doc:`axi4_fabric`
   * - ``make sv-tb-smoke``
     - the ``sv-tb`` runs in ``axi-smoke``: ``tb_mem_ss`` with four ports and with one, and ``tb_axi_to_mem`` on both SRAM slices
     - (composite)
     - no
     - —
   * - ``make cva6-reset-sim``
     - CVA6 AXI behaviour across an ``ndmreset`` and sticky read/write bus alerts
     - ``soc_dut`` / ``test_cva6_reset_isolation``
     - no
     - :doc:`riscv_dbg_integration`
   * - ``make core-reset-sim``
     - Ibex, CV32E40P, SERV and PicoRV32 drain outstanding OBI accesses across
       ``ndmreset`` and restart at the boot instruction. The last three and
       CVW fetch, load and store at unmapped addresses to check that
       ``alert_major_bus_o`` stays high until reset. This target and
       ``cva6-reset-sim`` define ``COREJACK_TEST_BUS_ALERT`` to let those
       errors reach the test. Other simulations stop on the
       first unsupported error response. PicoRV32 also stores its reset
       stack pointer before startup code runs. It must point 16 bytes below
       the end of the selected board's RAM. CI uses ``BOARD=arty_a7_100t``.
     - ``soc_dut`` / ``test_core_reset``
     - no
     - :doc:`riscv_dbg_integration`
   * - ``make veer-debug-sim``
     - VeeR EL2 debug through the JTAG pins: halt, registers, memory, a loaded program, ``ndmreset``
     - ``soc_dut`` / ``test_veer_el2_debug``
     - no
     - :doc:`veer_el2`
   * - ``make axi-smoke``
     - aggregate gate: address-map check, every focused sim above, then ``hello_world`` on each supported core
     - (composite)
     - yes
     - :doc:`axi4_fabric`
   * - ``make sim-sweep``
     - the selected apps on every core in ``AXI_SMOKE_CORES``, one ``sim-run-sw`` at a time, or ``SIM_SWEEP_JOBS`` cores at once; local only, not run in CI
     - ``soc_dut`` / ``test_soc_sw``
     - yes
     - :doc:`fpga_sw_flow`

``make axi-smoke`` runs ``axi-addr-map-check``, ``axi-adapter-sim``,
``uart-loader-sim``, ``plic-sim``, ``gpio-sim``, ``spi-sim``, ``crc-sim``, ``i2c-sim``,
``timer-sim``, ``mem-ss-bench``, ``sv-tb-smoke``, ``mem-bw-bench``, ``debug-sim``,
``cva6-reset-sim``, ``core-reset-sim`` and ``veer-debug-sim``, then ``sim-run-sw`` for each core in ``AXI_SMOKE_CORES`` (default
``ibex cv32e40p cv32e40s cv32e40x cva6 serv picorv32 cvw veer_el2``). Unsupported cores are intentionally excluded;
see :doc:`support_matrix`.

The :repofile:`.github/workflows/regression.yml` workflow covers the
``axi-smoke`` set and adds ten software simulations per core. The simulations
before the core sweep run in four parallel ``focused`` jobs: ``blocks``,
``memory``, ``debug`` and ``reset``. Each core has its own runner, which
reuses the Verilator model built for ``hello_world`` to run ``plic_smoke``,
``irq_state_smoke``, ``self_check``, ``timer_uart_smoke``, ``gpio_smoke``,
``spi_smoke``, ``crc_smoke``, ``i2c_smoke``, ``timer_smoke`` and then ``dma_smoke`` in separate
steps. GPIO, SPI, CRC, the timers and DMA get eight million cycles to accommodate SERV and CVW;
the other apps use the default limit of one million. These commands reproduce the eleven checks
for SERV.

.. code:: bash

   make sim-run-sw CORE=serv SW_APP=hello_world
   make sim-run-sw CORE=serv SW_APP=plic_smoke
   make sim-run-sw CORE=serv SW_APP=irq_state_smoke
   make sim-run-sw CORE=serv SW_APP=self_check
   make sim-run-sw CORE=serv SW_APP=timer_uart_smoke
   make sim-run-sw CORE=serv SW_APP=gpio_smoke SIM_TIMEOUT_CYCLES=8000000
   make sim-run-sw CORE=serv SW_APP=spi_smoke SIM_TIMEOUT_CYCLES=8000000
   make sim-run-sw CORE=serv SW_APP=crc_smoke SIM_TIMEOUT_CYCLES=8000000
   make sim-run-sw CORE=serv SW_APP=i2c_smoke
   make sim-run-sw CORE=serv SW_APP=timer_smoke SIM_TIMEOUT_CYCLES=8000000
   make sim-run-sw CORE=serv SW_APP=dma_smoke SIM_TIMEOUT_CYCLES=8000000

The Ibex, CVA6 and SERV jobs then run ``sim-run-zephyr``. They cover RV32, RV64
and the polled UART of a core without an external interrupt input. They fetch only
the pinned Zephyr commits, not the history; see :doc:`zephyr_bringup`. Ibex and CVA6
also run the tests of the Zephyr CRC, I2C and timer drivers.

SERV and PicoRV32 exercise PLIC, GPIO, SPI, accelerator, I2C and timer polling and DMA
transfers. Cores with an external interrupt input also check interrupt masking and delivery.
See :doc:`fpga_sw_flow` for the individual software tests.

``make sim-sweep`` runs ``sim-run-sw`` on every core in ``AXI_SMOKE_CORES``.
It defaults to all apps from ``make list-apps`` except :ref:`coremark`, which
requires an upstream download. By default it runs one pair at a time, each
with a budget of 8 million cycles, or 60 million for CoreMark. Set
``SIM_SWEEP_TIMEOUT_CYCLES`` to override both defaults. It keeps going past
a failure, prints one ``PASS``, ``FAIL`` or ``SKIP`` line per run, writes each
run's output to ``build/sim/sweep/<core>-<app>.log``, and fails at the end if any
run failed, listing the failed pairs (also kept in ``build/sim/sweep/failed.txt``).
``SIM_SWEEP_SKIP`` lists the pairs it skips: ``mem_bw_smoke`` on
SERV and PicoRV32, which have no ``mcycle`` CSR. ``SIM_SWEEP_CORES`` and
``SIM_SWEEP_APPS`` narrow it, for example to one core after a change to its
adapter:

.. code:: bash

   make sim-sweep SIM_SWEEP_CORES=serv

A full sweep, one run at a time, took about 9 minutes on a 16-core workstation
with every core's model already built. SERV took about 2 of them and the other
cores about 1 each. If a core's model is not built yet, its first run builds it,
which adds that build time.

``SIM_SWEEP_JOBS`` (default ``1``) runs that many cores at once. A core's own
apps still run one at a time, because they share its model, so a full sweep
with ``SIM_SWEEP_JOBS=7`` took about 2 minutes on the same workstation: as
long as SERV's runs alone. The cores running at once split ``SIM_BUILD_JOBS``
between them for any model builds. The sweep fetches every core's dependencies
once before the first run (output in ``build/sim/sweep/deps.log``), so the runs
never fetch them at the same time. Lines print as runs finish, so with more
than one job the cores' lines mix. Cores start in ``SIM_SWEEP_CORES`` order, so
with fewer jobs than cores, list SERV first:

.. code:: bash

   make sim-sweep SIM_SWEEP_JOBS=7
   make sim-sweep SIM_SWEEP_JOBS=4 SIM_SWEEP_CORES="serv cvw cva6 ibex cv32e40p cv32e40s picorv32"

What a full ``axi-smoke`` actually costs
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

The unit of cost is the **simulation**, not the test. Each simulation builds its
own Verilator model; a model is never shared between simulations, because each
one differs in either its toplevel, its cocotb module, or its compile-time core
select (``-DCOREJACK_CORE_*``). The table lists each build in a full run.

.. list-table::
   :header-rows: 1

   * - Simulation
     - Testbench
     - Core in the DUT
     - cocotb tests
   * - ``axi-addr-map-check``
     - *(a Python script, not a simulation)*
     - -
     - -
   * - ``axi-adapter-sim``
     - ``test_axi_adapters``
     - none
     - 21
   * - ``uart-loader-sim``
     - ``test_uart_sram_loader``
     - none
     - 5
   * - ``plic-sim``
     - ``test_plic``
     - none
     - 6
   * - ``gpio-sim``, 3x
     - ``test_gpio``
     - none
     - 14
   * - ``spi-sim``, 3x
     - ``test_spi``
     - none
     - 56
   * - ``crc-sim``
     - ``test_crc``
     - none
     - 13
   * - ``i2c-sim``
     - ``test_i2c``
     - none
     - 37
   * - ``timer-sim``, 3x
     - ``test_timer``
     - none
     - 32
   * - ``mem-ss-bench``
     - ``test_mem_ss_bench``
     - none
     - 1
   * - ``sv-tb-smoke``, 4x
     - ``tb_mem_ss`` with four ports and with one; ``tb_axi_to_mem`` on the model and Xilinx slices
     - none
     - n/a (self-checking SystemVerilog)
   * - ``mem-bw-bench``
     - ``test_soc_sw`` (``mem_bw_smoke`` app)
     - ibex
     - 1
   * - ``debug-sim``
     - ``test_debug_integration``
     - ibex
     - 8
   * - ``cva6-reset-sim``
     - ``test_cva6_reset_isolation``
     - CVA6
     - 7
   * - ``core-reset-sim``, 5x
     - ``test_core_reset``
     - Ibex, SERV, PicoRV32, CV32E40P, CVW
     - 2, 5, 6, 5, 3
   * - ``veer-debug-sim``
     - ``test_veer_el2_debug``
     - VeeR EL2
     - 5
   * - core sweep, 9x
     - ``test_soc_sw`` (``hello_world``)
     - one per ``AXI_SMOKE_CORES`` entry
     - 1 each

That is **37 simulations and 440 cocotb tests**. The four ``sv-tb`` runs report
PASS or FAIL themselves. The counts differ because a testbench
file holds one or more ``@cocotb.test()`` functions and they all share the one
model that simulation built - ``test_axi_adapters.py`` alone contributes 21. Tests
are therefore nearly free to add; simulations are not.

Most of the time goes into building the models. Measured on four cores
(``taskset -c 0-3``, matching a GitHub-hosted runner), ``cva6-reset-sim`` takes
about 20 seconds and ``veer-debug-sim``, the slowest of these builds, about 70.
Building and running ``hello_world`` takes from 32s on Ibex to 109s on VeeR EL2.
With every signal accessible the models are much larger and slower; see ``SIM_INTERNALS`` under
`Other Knobs <#other-knobs>`__. On a workstation with more cores
the wall time falls, but not proportionally - see ``SIM_BUILD_JOBS`` under
`Other Knobs <#other-knobs>`__ for why.

A typical first run, with no RISC-V toolchain required:

.. code:: bash

   source sourceme.sh
   make bender
   make deps
   make smoke

Run a bare-metal app on the full platform (needs the RISC-V toolchain):

.. code:: bash

   make sim-run-sw SW_APP=hello_world

Test And DUT Structure
----------------------

The cocotb tests and testbench-only SystemVerilog live under ``tb/``:

-  **DUT wrappers** select the toplevel for each flow: ``smoke_dut.sv`` (stub),
   ``soc_dut.sv`` (full platform, used by the software, debug, and CVA6 reset
   flows), ``axi_adapter_dut.sv``, ``uart_sram_loader_dut.sv``, ``plic_dut.sv``,
   ``gpio_dut.sv``, ``spi_dut.sv``, ``crc_dut.sv``, ``i2c_dut.sv``, ``timer_dut.sv``, and
   ``mem_ss_bench_dut.sv``.
-  **Self-checking SystemVerilog benches** (``make sv-tb``): ``tb_mem_ss.sv`` for
   ``soc_mem_ss`` and ``tb_axi_to_mem.sv`` for ``soc_axi_to_mem`` driving
   ``soc_mem_ss``. They report PASS or FAIL themselves and exit nonzero on failure.
-  **cocotb tests:** ``test_smoke.py``, ``test_soc_sw.py``,
   ``test_debug_integration.py``, ``test_axi_adapters.py``,
   ``test_uart_sram_loader.py``, ``test_plic.py``, ``test_gpio.py``,
   ``test_spi.py``, ``test_crc.py``, ``test_i2c.py``, ``test_timer.py``,
   ``test_mem_ss_bench.py``, ``test_cva6_reset_isolation.py``, and ``test_core_reset.py``.
-  **TB-only monitors:** ``sim_ctrl_monitor.sv``, ``axi_sim_ctrl_monitor.sv``, and
   ``uart_apb_tx_monitor.sv``.
-  **TB-only models:** ``i2c_memory_model.sv``, the memory on the I2C bus of ``soc_dut.sv``.
-  **TB-only checkers:** ``obi_protocol_checker.sv``, instantiated in ``soc_dut.sv``
   on the core's instruction and data buses, and ``soc_axi_protocol_checker.sv``,
   instantiated in ``soc_dut.sv``, ``axi_adapter_dut.sv`` and ``tb_axi_to_mem.sv``
   on their AXI ports; see :doc:`axi4_fabric`.

The toplevel and cocotb module for each target are wired in ``corejack.core``; the
``sv-tb`` target selects its toplevel with a FuseSoC flag named after the bench. See
:doc:`repository_layout` for the full source-tree map.

Waveforms
---------

Waveform dumping is **off by default** and, when enabled, writes a single trace
file per run into the ``build/`` tree. The format defaults to **FST** (smaller
than VCD); VCD is available as an explicit opt-in.

.. list-table::
   :header-rows: 1

   * - Variable
     - Default
     - Meaning
   * - ``SIM_WAVES``
     - ``0``
     - set to ``1`` to dump a waveform
   * - ``SIM_WAVE_FORMAT``
     - ``fst``
     - ``fst`` or ``vcd``
   * - ``SIM_WAVE_DIR``
     - ``build/waves``
     - output directory
   * - ``SIM_WAVE_FILE``
     - (derived)
     - explicit output path override

When ``SIM_WAVES=1``, the build adds the matching Verilator flag (``--trace-fst``
for FST, ``--trace`` for VCD) and the run is directed to the trace file with
``--trace-file``. When ``SIM_WAVE_FILE`` is unset, the path is derived per target,
for example ``build/waves/sw-sim-<core>-<app>.fst`` or ``build/waves/smoke.fst``.

Traced builds also pass ``--trace-structs``, so packed structs are dumped as a
named hierarchy instead of one wide vector. Without it the platform's AXI
appears as an anonymous bit vector (``core_axi_req``, 747 bits) that is
impractical to read in a viewer and impossible to bind protocol tooling to;
with it the same signal becomes a scope per port with ``aw_valid``, ``ar_valid``
and the payload fields underneath. FST labels those scopes as structs, VCD as
modules, since VCD has no struct scope type. The size effect measured on
``cva6-reset-sim`` is small and goes in opposite directions per format: FST grew
from 147 KiB to 198 KiB, while VCD *shrank* from 18.5 MiB to 14.3 MiB, because
a flat wide vector has to be re-emitted in full whenever any single bit
changes.

FST dumping needs the lz4 and zlib development headers on the host, because
Verilator's FST writer is compiled into the model. A host without them fails
the traced build with ``fatal error: lz4.h: No such file or directory``; use
``SIM_WAVE_FORMAT=vcd`` in the meantime. ``make check-tools FLOW=sim`` reports
both headers, and
:ref:`waveform-tracing-prerequisites` has the per-platform
package names. Untraced runs are unaffected.

.. code:: bash

   # FST trace of the smoke run -> build/waves/smoke.fst
   make smoke SIM_WAVES=1

   # FST trace of a software run -> build/waves/sw-sim-<core>-<app>.fst
   make sim-run-sw SW_APP=hello_world SIM_WAVES=1

   # Opt into VCD instead, or choose an explicit path
   make smoke SIM_WAVES=1 SIM_WAVE_FORMAT=vcd
   make smoke SIM_WAVES=1 SIM_WAVE_FILE=build/waves/my_run.fst

All trace artifacts stay under ``build/`` and are covered by ``.gitignore``
(``*.fst``, ``*.vcd``, and ``build/``).

Other Knobs
-----------

-  ``SIM_ASSERTS`` (default ``1``) keeps the ``common_cells`` ``ASSERT`` macros
   enabled in every simulation target. Those macros carry the built-in checks
   of ``common_cells``, PULP ``axi``, ``idma`` and ``riscv-dbg``. ``SIM_ASSERTS=0``
   passes the FuseSoC ``asserts_off`` flag, which defines ``ASSERTS_OFF``. Plain
   SystemVerilog ``assert`` statements, including CoreJack's own, always run:
   Verilator executes them without ``--assert``.

-  ``SIM_INTERNALS`` (default ``0``) controls whether a cocotb testbench can
   access every signal in the design. FuseSoC's Verilator backend always asks
   for that, which makes the model larger and many times slower:
   ``bench_smoke`` on SERV takes about 15 minutes instead of 45 seconds. So
   :repofile:`bin/verilator_launcher.sh` turns it off, and two files list the
   signals the tests need: :repofile:`tb/sw_sim_public.vlt` for ``sim-run-sw``
   and :repofile:`tb/sim_public.vlt` for the other cocotb targets. A test that
   reads another internal signal stops with "contains no child object named ..."
   until the signal is added there. ``SIM_INTERNALS=1`` makes every signal
   accessible again, for the debug settings below or while writing a test. Checks
   in the design and waveforms work the same either way.

-  ``SIM_TIMEOUT_CYCLES`` defaults to ``60000000`` for :ref:`coremark`,
   ``8000000`` for :ref:`bench_smoke <bench-smoke-csv>` and ``1000000``
   for other single-app simulations. Make passes it to the
   testbench as the ``COREJACK_TIMEOUT_CYCLES`` cocotb
   environment variable. The slower cores (CVW, SERV) need more for
   ``dma_smoke`` (the FPGA acceptance script accepts the same variable).
-  ``SIM_UART_BAUD`` (default ``SOC_CLK_HZ / 32``, 781250 at 25 MHz) replaces the
   board's UART baud in ``TARGET=sim`` builds except :ref:`coremark`, which keeps
   the same image on both targets. ``uart_init`` rounds
   it to divisor 2, the fastest the vendored UART runs: its baud generator treats
   divisor 1 as unset and never sends. ``uart_putc`` waits for each character to
   go out, so a printed character costs ~320 cycles instead of ~2240 at 115200
   baud; ``hello_world`` on Ibex passes in ~55k cycles instead of ~351k. The
   testbench takes UART output from the APB write, so capture does not depend
   on the baud. The image does change: the different constant moves code, so
   cycle-timed output such as ``mem-bw-bench``'s figures can shift. Set
   ``SIM_UART_BAUD=115200`` to simulate at the board's baud.
-  ``SW_APP`` selects the bare-metal application for ``sim-run-sw``; ``make list-apps``
   lists the available apps under ``sw/c/``.
-  ``CORE`` / ``BOARD`` select the descriptor-driven target; ``AXI_SMOKE_CORES``
   overrides the core set covered by ``make axi-smoke``.
-  ``SIM_BUILD_JOBS`` (default ``nproc``) sets the ``-j`` passed to the Verilator
   model build, via fusesoc's ``--make_options``. Edalize otherwise compiles the
   generated C++ with a plain serial ``make``: before this was wired up, one core's
   ``sim-run-sw`` took the same 148s on 4 CPUs as on 16, because nothing was ever
   parallel. With ``-j4`` that drops to 120s. The gain is bounded at roughly 20%
   because Verilator's own SystemVerilog elaboration and the simulation run are
   both single-threaded and unaffected.

The ``test_soc_sw.py`` flow also honours optional cocotb environment variables for
focused, in-test logging and expectations. The general-purpose ones are:

.. list-table::
   :header-rows: 1

   * - Environment variable
     - Effect
   * - ``COREJACK_EXPECT_UART``
     - fail the test unless the given text appears on UART
   * - ``COREJACK_TRACE_BUS``
     - log fabric bus transactions
   * - ``COREJACK_TRACE_UART``
     - log UART byte traffic
   * - ``COREJACK_TRACE_AFTER_CYCLE``
     - arm tracing only after the given cycle
   * - ``COREJACK_TRACE_AFTER_UART``
     - arm tracing only after the given UART text appears
   * - ``COREJACK_TRACE_LIMIT``
     - cap the number of trace lines emitted

The bus and UART traces need ``SIM_INTERNALS=1``, for example:

.. code:: bash

   COREJACK_TRACE_BUS=1 make sim-run-sw SW_APP=hello_world SIM_INTERNALS=1

Additional ``COREJACK_*`` variables exist for core-specific investigation (for
example the CV32E40X instruction-fetch contract checks and PC/memory
watchpoints). They need ``SIM_INTERNALS=1`` too; see ``tb/test_soc_sw.py`` for the
full list.
