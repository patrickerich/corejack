VeeR EL2 Integration Notes
==========================

VeeR EL2 (`chipsalliance/Cores-VeeR-EL2
<https://github.com/chipsalliance/Cores-VeeR-EL2>`__) is a 32-bit core with a
four-stage pipeline: RV32IMC plus the Zba, Zbb, Zbc and Zbs bit-manipulation
extensions, machine mode only in the configuration used here. It differs from
the other cores in four ways that this page records: how it is configured, how
it attaches to the bus, what its startup code has to do, and how it is debugged.

Status
------

-  **Simulation: supported.** Every bare-metal application runs in
   ``make sim-sweep``, including the timer interrupt and the PLIC external
   interrupt.
-  **FPGA: supported on the AXKU5.** The Arty A7-100T is not supported: VeeR
   does not reliably meet the 25 MHz SoC clock there. See
   `Timing on the Arty A7-100T`_.
-  **Debug: supported.** Through the JTAG front end the other cores use and
   VeeR's own debug module. See `Debug`_.
-  **Zephyr: initial support on the AXKU5.** Console, machine timer and PLIC
   interrupt, as for the other Zephyr cores. See `Zephyr`_.

Source and Configuration
------------------------

The pin is the ``dependency`` block of :repofile:`cfg/cores/veer_el2.yaml`: the
upstream 2.0 release. VeeR is not configured through module parameters set by
the instantiating code. Its own Perl script, ``configs/veer.config``, writes
the headers that every VeeR module includes, so fetching the core has one step
more than for the other cores:

.. code:: bash

   make deps-veer_el2

fetches the pinned commit into ``.bender/vendor/veer_el2``, applies the patch
under ``patches/veer_el2/``, and runs the config script with the options in
``VEER_EL2_CONFIG`` (:repofile:`Makefile`). The headers land in
``.bender/vendor/veer_el2/snapshots/corejack/``, next to the checkout; nothing
generated is committed. ``make deps-core CORE=veer_el2`` and every target that
depends on it do the same.

The script needs Perl and nothing beyond a stock installation (the one JSON
module it uses ships with VeeR). The patch removes an import of the
``Bit::Vector`` module, which the 2.0 script loads but never uses and which a
stock Perl does not have; upstream removed the same line after the release.

``VEER_EL2_CONFIG`` selects:

-  no closely coupled memories (ICCM, DCCM) and no instruction cache, so all
   code and data sit in the SoC RAM, as for the other cores;
-  one external interrupt source, fed by the PLIC.

Everything else is VeeR's default. The few macros VeeR's RTL reads directly
are passed as defines by the ``corejack.core`` targets instead of through the
generated ``common_defines.vh``:

-  ``RV_BUILD_AXI4`` selects the AXI4 bus ports.
-  ``RV_FPGA_OPTIMIZE`` puts enable flops in place of gated clocks. With it
   set, VeeR has no gated clock left, in simulation and on FPGA alike, so it
   needs no clock-gate replacement of the kind CV32E40P and CV32E40X have.
-  ``TECH_SPECIFIC_EC_RV_ICG`` leaves out VeeR's behavioural clock-gate cell (a
   latch and an AND gate), which the option above leaves without a user.

Bus
---

VeeR is an AXI4 initiator with a 64-bit data bus, like CVA6, and takes the
same path through ``soc_top``: reset bridge, isolation, then the router that
sends RAM traffic to ``soc_mem_ss`` and everything else to the crossbar. See
:doc:`axi4_fabric`.

Unlike CVA6, VeeR has two initiator ports, one for instruction fetch
(read-only) and one for loads and stores. Both are single-beat.
:repofile:`rtl/cores/corejack_veer_el2_axi_adapter.sv` joins them into the one
port the platform provides:

-  Writes come from the load/store port alone and pass straight through. VeeR
   raises the write address and the write data together, which the reset
   bridge relies on.
-  The read addresses of the two ports are arbitrated round-robin. The top bit
   of the AXI ID records the port, so read data finds its way back.

VeeR's third initiator port belongs to its debug module; see `Debug`_. Its
DMA target port is unused.

The adapter instantiates ``el2_veer``, not ``el2_veer_wrapper``. The wrapper
puts VeeR's own JTAG TAP in front of the debug module and leaves no way around
it. What it adds besides are the closely coupled memories and the cache, which
are configured out here.

What the Startup Code Must Do
-----------------------------

``sw/c/common/crt0.S`` does two things for VeeR before any C code runs.
Zephyr does the same two in a reset hook; see `Zephyr`_.

**Mark the peripheral regions.** VeeR's load/store unit reads and writes whole
64-bit words, aligned to 8 bytes, unless the address lies in a region marked
as having side effects. Without the mark, reading one 32-bit peripheral
register also reads its neighbour: on the UART that pops a received byte when
the interrupt-enable register is read. The marks are in VeeR's ``mrac`` CSR
(``0x7c0``), two bits for each 256 MiB region. The startup code sets the
side-effect bit for region 0 (debug module, iDMA, CLINT, PLIC) and region 1
(UART).

**Enable the interrupt source.** VeeR has no plain machine-external-interrupt
input. External interrupts reach it only through its built-in interrupt
controller, whose registers sit at ``0xf00c_0000``. The PLIC output is wired to
that controller's source 1, and the startup code gives the source priority 1
and enables it. From then on ``mip.MEIP`` follows the PLIC as on the other
cores, and software claims and completes interrupts at the PLIC as usual.

The timer and software interrupts are plain inputs driven by the CLINT.

Bus Errors
----------

VeeR reports a bus error on a store, or on a load that it has already retired,
as a non-maskable interrupt instead of a precise exception. The adapter points
the NMI vector at the RAM base, where the bare-metal vector table has its
default handler.

Debug
-----

VeeR cannot be debugged through ``riscv-dbg``'s debug module. That module
works by execution: it raises a debug request, the core jumps to a debug ROM
and runs code there. VeeR has no debug ROM entry and no ``dret``. It halts in
place, and its own debug module (RISC-V debug specification 0.13) reads and
writes registers and memory directly. VeeR has no switch to leave that module
out, and no input a different one could use.

What is shared with the other cores is everything the debugger sees first: the
JTAG pins, the TAP and the DMI transport (``dmi_jtag``), so the same OpenOCD
configuration and the same ``make openocd`` / ``make fpga-run-sw`` flow serve
VeeR. Behind the transport, ``soc_top`` leaves ``dm_top`` out for VeeR
(``gen_no_dm_top``) and the adapter takes its place:

-  **Register access.** VeeR's debug module takes a register access as a
   one-cycle strobe and has the read data ready a cycle later. The adapter
   turns each DMI request into that strobe and answers it the cycle after.
-  **Memory access.** The debug module has a bus port of its own, an AXI
   initiator. It takes the crossbar port that ``riscv-dbg``'s system-bus access
   uses for the other cores, so it reaches all of memory and every
   peripheral, and it works while the core is in reset. Both ways OpenOCD has
   of reaching memory here, abstract commands and system-bus access, go out
   through this port. The fabric buffers one complete command at a time.
   An accepted write can still take effect after debug deactivation or
   core reset. The next command waits for the previous response to retire.
-  **Reset.** On ``ndmreset`` VeeR's debug module resets the core by itself.
   The adapter reports the reset the core actually sees, and ``soc_top`` uses
   that to isolate the core's AXI link exactly as it does for a CVA6 reset
   (:doc:`riscv_dbg_integration`).

Three things differ from the other cores and are worth knowing:

-  **No program buffer.** OpenOCD tries the program buffer first for memory
   access, finds none and falls back to abstract commands. It logs
   ``Unable to insert program into progbuf`` as an error each time; the access
   then succeeds.
-  **The debug window reads as zero.** The address range of ``riscv-dbg``'s
   debug ROM (``0x0000_0000``) stays in the address map, with nothing behind
   it.
-  **An inactive debug module.** While its ``dmactive`` bit is clear, VeeR's
   debug module answers every read with zero, ``dmstatus`` included. A board
   reset clears the bit, and a debugger attached at that moment would no
   longer recognise the module. This showed on the Arty A7, where merely
   opening the serial port resets the board. The adapter therefore answers
   ``dmstatus`` itself while the module is inactive, as ``riscv-dbg``'s module
   does: the version, the state of the core, and the ``havereset`` flag from
   which the debugger learns of the reset and activates the module again. The
   ``dmactive`` output of ``soc_top`` (an LED on the boards) stays low for
   VeeR, because VeeR does not bring the bit out.

``make veer-debug-sim`` runs this path in simulation through the JTAG pins:
halt, register access, memory access both ways, a program loaded and run by
the debugger, ``ndmreset``, deactivation during a stalled write and sparse
peripheral writes before MRAC setup.

Zephyr
------

VeeR is one more Zephyr SoC, ``corejack_veer_el2``, on the shared CoreJack
RV32 platform (:doc:`zephyr_bringup`), with one board target,
``corejack_axku5/corejack_veer_el2``. It differs from the other cores in three
points:

-  **Reset hook.** Zephyr's start code calls ``soc_reset_hook`` before
   anything else when a SoC asks for it. VeeR's hook,
   :repofile:`sw/zephyr/soc/corejack/corejack_rv32/veer_el2_reset_hook.S`,
   marks the peripheral regions in ``mrac`` and enables source 1 of VeeR's
   interrupt controller, as described under `What the Startup Code Must Do`_.
   After that Zephyr's standard PLIC, timer and UART drivers work unchanged.
-  **Instruction set.** The Zephyr build uses RV32IMC, like the bare-metal
   build (``isa.march`` in :repofile:`cfg/cores/veer_el2.yaml`). The
   bit-manipulation extensions are not used.
-  **Bus errors.** Zephyr keeps no handler at VeeR's NMI vector (the RAM
   base), so a bus error on a store is not reported the way Zephyr reports
   other faults.

On the AXKU5 the demo app passes FPGA acceptance, and Zephyr's shell and the
DMA tests described in :doc:`zephyr_bringup` run as on the other cores.

Timing on the Arty A7-100T
--------------------------

VeeR resolves a branch, checks the new fetch address against the PMP entries
and forms the next fetch request within one clock cycle. On the Arty's Artix-7
(speed grade -1) that loop is about 56 logic levels and 40 ns long, the whole
period of the 25 MHz SoC clock. Builds with Vivado 2025.2.1 gave:

.. list-table::
   :header-rows: 1

   -  -  VeeR configuration
      -  Worst slack
   -  -  As used here
      -  -0.41 ns
   -  -  As used here, Vivado strategy ``Performance_ExplorePostRoutePhysOpt``
      -  +0.03 ns
   -  -  Without the bit-manipulation extensions
      -  +0.04 ns
   -  -  Branch target buffer and history table reduced from 512 entries each
         to 32 and 128
      -  -1.54 ns
   -  -  Both reductions
      -  -0.07 ns

No configuration leaves a margin, and the differences are mostly place-and-route
variation. A build that passes would fail again after an unrelated change, so
:repofile:`cfg/cores/veer_el2.yaml` lists the AXKU5 as the only compatible
board. There the same design has 18 ns of slack on the same clock.

VeeR cannot be built without PMP entries in release 2.0 (``pmp_entries=0`` is
accepted by the config script but does not elaborate), so that part of the loop
cannot be configured away.

Open Points
-----------

-  **Arty A7-100T.** Supporting it needs a lower SoC clock on that board or a
   shorter fetch loop in VeeR.
-  **Performance.** Without an instruction cache every fetch is a bus read.
   Enabling the cache means providing its memories through VeeR's memory
   export interface.
-  **Lint waivers.** One VeeR source file, ``el2_dec_tlu_ctl.sv``, is waived
   rule by rule in :repofile:`cfg/verilator_lint_waivers.vlt`, because the
   file-wide waiver for imported code does not take effect for it.
