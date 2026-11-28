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
-  **FPGA: planned.** Not built yet. See `Open Points`_.
-  **Debug: planned.** VeeR's debug module is not connected. See `Debug`_.
-  **Zephyr: planned.**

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
generated ``common_defines.vh``: ``RV_BUILD_AXI4``, ``RV_FPGA_OPTIMIZE`` (enable
flops in place of most gated clocks) and ``TEC_RV_ICG`` (the name of its
clock-gate cell).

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

VeeR's third initiator port (debug system bus) and its DMA target port are
unused.

What the Startup Code Must Do
-----------------------------

``sw/c/common/crt0.S`` does two things for VeeR before any C code runs.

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
writes registers and memory directly.

The plan is to keep the JTAG front end shared with the other cores
(``dmi_jtag``) and connect it to VeeR's debug module in place of ``dm_top``.
Until then the adapter holds VeeR's JTAG TAP in reset and reports the core as
unavailable for debug.

Open Points
-----------

-  **FPGA.** The remaining gated clocks use VeeR's default clock-gate cell, a
   latch and an AND gate, which needs an FPGA replacement like the one the
   CV32E40P and CV32E40X integrations have. The defines above also have to
   reach Vivado. Until the debug module is connected, software would be
   loaded through the :doc:`UART SRAM loader <uart_sram_loader>`.
-  **Debug.** As described above.
-  **Performance.** Without an instruction cache every fetch is a bus read.
   Enabling the cache means providing its memories through VeeR's memory
   export interface.
-  **Lint waivers.** One VeeR source file, ``el2_dec_tlu_ctl.sv``, is waived
   rule by rule in :repofile:`cfg/verilator_lint_waivers.vlt`, because the
   file-wide waiver for imported code does not take effect for it.
