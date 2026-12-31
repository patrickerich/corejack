Roadmap
=======

This document records the current direction for CoreJack across cores, boards,
software, and the SoC platform. For the descriptor-derived support table, see
:doc:`support_matrix`. For the validation gates used to
promote a core, see :doc:`core_acceptance_checklist`.

Current Baseline
----------------

Both FPGA board targets - ``axku5`` (ALINX AXKU5, Kintex UltraScale+) and
``arty_a7_100t`` (Arty A7-100T, Artix-7) - are hardware-validated across the
supported core set with the crossbar fabric: a full ``make fpga-accept``
regression builds a bitstream, programs the board, and runs bare-metal
``hello_world`` for every core the board supports (nine on the AXKU5, eight on
the Arty A7-100T, which does not carry VeeR EL2) - OpenOCD/GDB load/run for the
debug-capable cores (ibex, cv32e40p, cv32e40x, cv32e40s, cva6, veer_el2) and
the UART SRAM loader for the rest (serv, picorv32, cvw). Zephyr console/timer
smoke is validated for the seven Zephyr-capable cores, on both boards except
for VeeR EL2 (AXKU5 only).

Platform pieces:

-  The generic ``soc_top`` has a smoke-simulation target and a cocotb
   software-simulation flow that runs compiled C tests and boots Zephyr.
-  The central AXI4 fabric routes core instruction, core data, and debug SBA
   traffic to the APB UART, debug module, CLINT, PLIC, and DMA-configuration
   targets, plus SBA's RAM access. RAM traffic from the CPUs and the iDMA
   takes dedicated ``soc_mem_ss`` ports instead. See
   :doc:`axi4_fabric`.
-  The iDMA system DMA moves memory-to-memory data as the platform's first
   non-CPU initiator; ``dma_smoke`` validates it in simulation and on both
   boards' hardware. A Zephyr DMA driver drives it from Zephyr apps; see
   :doc:`zephyr_bringup`.
-  The ``soc_plic`` platform interrupt controller (standard RISC-V PLIC layout,
   M-mode, single context) aggregates peripheral interrupts onto every core's
   machine external interrupt line; ``plic-sim`` is its focused regression and
   ``plic_smoke`` validates poll, threshold-masked, and interrupt-driven
   delivery end to end. See :doc:`axi4_fabric`.
-  The banked, interleaved 64-bit SRAM (``soc_mem_ss``) uses per-bank fair
   round-robin arbitration and is port-owned: two native 32-bit CPU ports
   (data, instruction) plus nine 64-bit ports (xbar RAM read/write engines,
   UART SRAM loader, iDMA read/write, CVA6 read/write, accelerator read/write), each with loss-free,
   in-order, multi-outstanding access across 8 interleaved banks. The
   outstanding depths are sized so neither a port nor a bank caps below
   ~1 access/cycle (``mem-ss-bench``: 0.98 for one port, 3.91 across four). The
   simulation preload loads each bank's interleaved hex image via ``$readmemh``
   inside ``soc_mem_bank``.
-  ``riscv-dbg`` (``dmi_jtag`` + ``dm_top``) and CLINT are integrated in ``soc_top``.
-  All 17 supported configurations close timing at the default ``25 MHz``
   with the ``axi_xbar`` crossbar. See :doc:`fpga_metrics` for resource counts
   and the core-clock and whole-design slack for each build.
-  OpenOCD enumerates and examines the RISC-V target over external JTAG;
   GDB loads an ELF into SRAM through the debug module SBA path.
-  ``hello_world`` runs from SRAM and prints through the platform APB UART at
   ``115200`` baud on every supported core.
-  Zephyr ``initial_supported`` smoke runs on the Zephyr-capable supported
   cores; see :doc:`zephyr_bringup`.

The known-good ``hello_world`` UART output for debug-capable cores is:

.. code:: text

   === CoreJack SoC Demo ===
   Target: fpga
   Core: <core>
   Board: axku5
   UART base: 0x10000000
   Clock: 25000000 Hz, baud: 115200
   UART and JTAG debug path are alive.

UART-loader cores end with ``UART path is alive.`` instead.

Per-Core Notes
--------------

The authoritative descriptor-derived matrix lives in
:doc:`support_matrix`. Notes per core:

-  **Ibex** - reference baseline: simulation, FPGA, OpenOCD/GDB debug, Zephyr
   initial smoke.
-  **CV32E40P** - simulation, FPGA, OpenOCD/GDB load/run with
   halt/breakpoint/step debug validated. Zephyr initial.
-  **CV32E40S** - simulation, FPGA, OpenOCD/GDB load/run with single-step
   validated. The adapter ties ``dm_top.unavailable_i`` low and does not forward
   the core's sticky ``debug_havereset_o``; see
   :doc:`core_acceptance_checklist`. Zephyr
   initial.
-  **CVA6** - native AXI core path with the same dual-port memory integration
   as the RV32 cores (RAM window on dedicated ``soc_mem_ss`` ports, everything
   else via the crossbar); simulation, FPGA, and OpenOCD/GDB
   load/run/single-step validated on both boards with the dedicated RAM path.
   Zephyr initial (RV64).
-  **CV32E40X** - simulation, FPGA, and OpenOCD/GDB load/run/single-step
   validated on both boards. The instruction-fetch offset that demoted it was
   a CoreJack clock-gate bug, now fixed; see :doc:`cv32e40x_boot_issue`.
   Zephyr initial.
-  **SERV** - bit-serial low-area core. Bare-metal ``hello_world`` runs in
   simulation through a local socket adapter and on FPGA through the UART
   SRAM loader. Zephyr boots through the same loader path with a
   board-specific idle override to avoid ``wfi``. OpenOCD/GDB debug is
   unsupported.
-  **PicoRV32** - bare-metal ``hello_world`` runs in simulation through a local
   socket adapter and on FPGA through the UART SRAM loader. OpenOCD/GDB debug
   is unsupported. Zephyr is unsupported because PicoRV32's custom IRQ
   instruction interface does not match Zephyr's standard RISC-V trap/CSR
   model.
-  **CVW/Wally** - bare-metal ``hello_world`` runs in simulation through a
   local AHB-Lite adapter and on FPGA through the UART SRAM loader.
   OpenOCD/GDB debug is unsupported.
-  **VeeR EL2** - native AXI core with a debug module of its own behind the
   shared JTAG front end. Simulation, FPGA, and OpenOCD/GDB
   load/run/single-step validated on the AXKU5, the one board it supports: it
   does not reliably meet the 25 MHz clock on the Arty A7-100T. Zephyr
   initial. See :doc:`veer_el2`.

Near-Term Priorities
--------------------

Hardware regression and stability:

-  Keep at least one known-good core/board target as the stable regression
   baseline.
-  Keep the debug ROM fetch and SBA simulation checks in the regression
   baseline.
-  Keep board LED mappings as simple status; add richer probes only when a
   specific debug investigation needs them.
-  Keep ``25 MHz`` as the conservative FPGA default and treat higher clocks as
   a later timing-closure task. The bound is CORE-V-Wally on the Arty A7-100T,
   whose SoC-clock slack has ranged from ``+3.3 ns`` to ``+10.3 ns`` between
   builds; any clock increase has to clear that combination first.

Software and validation flow:

-  Keep the generic cocotb software test flow as the main pre-silicon
   validation path for bare-metal C tests.

-  Keep Zephyr timer-smoke coverage as the initial software-stack regression
   for the supported core/board pairs.

-  Keep the UART SRAM loader path as the supported FPGA load flow for the
   non-debug cores (SERV, PicoRV32, CVW/Wally).

-  **Extend software coverage in CI.** The fast smoke workflow guards every
   PR. The :doc:`simulation` regression covers the full ``make axi-smoke`` set
   plus ``plic_smoke``, ``irq_state_smoke``, ``self_check``, ``timer_uart_smoke``,
   ``gpio_smoke``, ``spi_smoke``, ``crc_smoke``, ``i2c_smoke``, ``timer_smoke`` and
   ``dma_smoke`` on all nine cores. That brings the software sweep to 99 runs using the
   prebuilt ``toolchain-v2`` toolchain. Zephyr boots on Ibex, CVA6 and SERV. Vivado builds and
   hardware acceptance still run locally.

Platform Architecture Direction
-------------------------------

-  Treat AXI4 as the central SoC fabric. Core-native buses are allowed at
   the core adapter boundary but must reach UART, CLINT, PLIC, debug, and
   other shared peripherals through the shared AXI fabric; RAM-window
   traffic uses a direct ``soc_mem_ss`` port (see the platform rule in
   :doc:`axi4_fabric`).
-  Keep the memory subsystem modular and multi-initiator aware. The
   ``soc_mem_ss`` per-bank fair round-robin arbiter is generic in ``NumBanks``,
   ``NumPorts32``, and ``NumPorts64``, and ``soc_top.MemNumBanks`` is a parameter
   (default 8, against the eleven ports that can drive it - two native 32-bit and
   nine 64-bit) - so the platform can grow
   the bank count further when a workload warrants it.
-  Widen the AXI fabric. **Done (sim- and hardware-validated):** the
   single-outstanding ``soc_axi_arbiter`` + ``soc_axi_demux`` pair has been replaced
   by a PULP ``axi_xbar`` system crossbar, so the three initiators (core
   instruction, core data, debug SBA) decode per initiator and arbitrate per
   target with multiple outstanding requests, instead of serializing upstream of
   the banked memory. This paid off with the *existing* initiator set - it was
   not blocked on AXI-native burst initiators arriving. Validated by the full
   ``make axi-smoke`` simulation set and by full ``make fpga-accept`` regressions on
   both boards (AXKU5 and Arty A7-100T) across all supported cores; the
   crossbar closes timing at the 25 MHz default on both. See
   :doc:`axi4_fabric`.
-  Adopt a layered interconnect as the platform endpoint, structured as
   three named subsystems: a **memory subsystem** (``soc_mem_ss``, per-bank
   round-robin arbitration); a **system bus** (PULP ``axi_xbar`` - per-target
   arbitration, multiple outstanding requests; **this is now in place**,
   having replaced the ``soc_axi_arbiter`` + ``soc_axi_demux`` pair); and a
   **peripheral subsystem** (one ``soc_axi_to_apb`` bridge shared by UART,
   GPIO, SPI, I2C, the timers, the iDMA and the accelerator registers today, with CLINT, debug
   registers and timers planned). Memory-heavy initiators
   (the RV32 CPU instruction and data paths via their native ``soc_mem_ss``
   ports, CVA6, the iDMA and the accelerator via dedicated 64-bit ports, plus
   future caches) get **two ports**: one on the xbar side
   (an AXI master for a CPU, the APB registers for the iDMA and the accelerator),
   and a dedicated ``soc_mem_ss`` port for
   the data path that bypasses the xbar entirely. This is
   the canonical pattern at CoreJack's scale - Cheshire, Carfield, and
   similar PULP-based platforms use the same shape, and it is what
   ``accel_socket_if``'s split ``mem_axi_*`` / ``csr_apb_*`` ports already
   anticipate. The layered picture is documented in the
   *Multi-Initiator Architecture (planned)* tab of
   ```media/corejack_soc.drawio`` <media/corejack_soc.drawio>`__ and shown
   below:

.. image:: media/corejack_soc_multi_initiator_architecture_planned.svg
   :alt: Multi-Initiator Architecture (planned)

-  Keep ``soc_top`` board-agnostic. Board wrappers provide only clock/reset,
   FPGA primitives, constraints, and physical pin wiring.
-  Continue evolving the descriptor-driven ``CORE=<core>`` / ``BOARD=<board>``
   selection so new combinations do not require hand-editing scattered build
   logic.

Core And Board Expansion
------------------------

-  Add more cores under the same socket and AXI fabric contract using
   :doc:`core_porting` and the ``make new-core`` scaffold.
-  Add more FPGA boards behind thin board wrappers using
   :doc:`board_porting` and the ``make new-board`` scaffold.
-  Use :doc:`core_acceptance_checklist` as the
   promotion gate for ``integration.sim``, ``integration.fpga``, and
   ``integration.debug``.

The second board, the **Digilent Arty A7-100T** (Xilinx Artix-7
``xc7a100tcsg324-1``), is done: a lower-cost reference target that validated
the generic ``soc_top`` integration on a smaller, non-UltraScale+ FPGA family
through the standard descriptor / wrapper / XDC / board FuseSoC core structure
documented in :doc:`board_porting`. No further board is
scheduled.

System IP And Accelerator Expansion
-----------------------------------

CoreJack defines an accelerator socket interface
(``rtl/interfaces/accel_socket_if.sv``) alongside the core socket, and
the socket is now a **validated contract**: the iDMA is its first
tenant. ``corejack_idma_socket_adapter`` wraps the unchanged ``soc_idma``
engine and presents exactly the socket boundary - clock/reset and the
power-intent pins (driven to the static active state until a platform
power controller exists, asserted in the adapter), the AXI memory
manager into its dedicated ``soc_mem_ss`` ports, the APB CSR leg (the engine-side
``apb_to_reg_v2`` conversion lives inside the adapter, so the iDMA's
register offsets are unchanged), and the completion interrupt on PLIC
source 2 (a sticky flag, W1C at DMA window offset ``0xF00``). The
"jack in an IP" pitch in :doc:`about` describes the intent;
the interrupt-driven ``dma_smoke`` case validates the full loop (start a
copy, take the external interrupt, claim/ack/complete in the ISR) on
the external-interrupt-capable cores.

A second socket is free for a user's accelerator. ``corejack_accel_region`` selects
the block in it, and a CRC-32 block is there by default; see
:doc:`axi4_fabric` and :doc:`adding_an_accelerator`.

The direction is to grow the set of integrated system IP that plugs
into the shared AXI fabric the same way cores do, so hobbyists and IP
developers can validate new blocks against a real CPU on real hardware
without rebuilding the integration layer.

The first system IP has landed:

-  **Platform interrupt controller - integrated**: ``soc_plic``
   (``rtl/platform/soc_plic.sv``), CoreJack-original RTL implementing the
   M-mode subset of the RISC-V PLIC specification with the standard
   (SiFive/QEMU ``virt``) register layout at ``PlicBaseAddr``, so stock
   Zephyr/Linux PLIC drivers work unmodified. It multiplexes platform
   interrupt sources (UART, the iDMA completion, GPIO, SPI, I2C, the timers and the
   accelerator) onto the one interrupt line every core contract provides - machine external -
   in place of the vendor-specific fast-IRQ inputs only the Ibex/CV32E40\* family has. A
   hand-written controller was chosen over vendoring ``pulp-platform/rv_plic`` because the
   standard layout decodes cleanly from parameters (no offline regmap generation step) and the
   IP is small; the spec-compliant layout is the part that matters for driver compatibility.
   Validated by the ``plic-sim`` cocotb regression and the ``plic_smoke`` app (ibex, cv32e40p,
   and cva6 in simulation).
-  **DMA engine - integrated, first socket tenant**: PULP ``iDMA``
   (``rtl/platform/soc_idma.sv``) - the ``idma_reg32_3d`` register frontend, ND
   midend, and ``idma_backend_rw_axi`` behind a burst splitter, with its data
   path on dedicated ``soc_mem_ss`` ports and a register window at ``DmaBaseAddr``
   reached through the crossbar. Cheshire integrates the same engine in the
   same shape. It plugs into the
   platform through ``accel_socket_if`` via ``corejack_idma_socket_adapter``
   (APB CSR leg, completion interrupt on PLIC source 2; see above). Software
   drives it through ``sw/c/common/dma.{c,h}`` and the ``dma_smoke`` app
   (including an interrupt-driven completion case), validated in simulation
   and on both boards' hardware. (The
   earlier candidate, the CORE-V MCU uDMA, was dropped: it is a peripheral
   DMA subsystem whose UART/I2C/QSPI/SDIO peripherals are integral to it,
   its memory side is not AXI, and its upstream ``udma_core`` repository is
   archived.)

-  **GPIO - integrated**: ``soc_gpio``
   (``rtl/platform/soc_gpio.sv``), up to 32 pins with per-pin edge and level
   interrupts on PLIC source 3, and the first block with generated register RTL.
   Validated by ``gpio-sim`` and the ``gpio_smoke`` app. Each board connects it to
   a header and its buttons, and a Zephyr driver drives it from Zephyr apps; see
   :doc:`zephyr_bringup`.
-  **SPI controller - integrated**: ``soc_spi`` (``rtl/platform/soc_spi.sv``)
   is in the SoC, on PLIC source 4, with a bare-metal and a Zephyr driver. It
   has SiFive's register layout, for which Linux has a driver. It was written
   for CoreJack because the available controllers with that layout depend on
   their own SoC, and the others need a new driver. Validated by ``spi-sim``
   and the ``spi_smoke`` app. Both boards connect it to header pins, and
   the AXKU5 also to its micro SD slot; see :doc:`zephyr_bringup` for Zephyr.
-  **I2C controller - integrated**: ``soc_i2c``
   (``rtl/platform/soc_i2c.sv``) is in the SoC, on PLIC source 6, with a bare-metal
   driver. It has the register layout of the OpenCores controller, for which Linux
   has a driver. It was written for CoreJack so that its timing follows
   the I2C specification at each speed and its lines are filtered. Validated by
   ``i2c-sim`` and the ``i2c_smoke`` app. The Arty connects it to header J3, and the
   AXKU5 to its EEPROM, real-time clock, temperature sensor and header J8; see
   :doc:`zephyr_bringup` for Zephyr.
-  **Timers and PWM - integrated**: ``soc_timer`` (``rtl/platform/soc_timer.sv``) has four timers
   with one PWM output each, on PLIC sources 7 to 10, with a bare-metal driver. It has
   the register layout of AMD's AXI Timer, for which Zephyr has a timer and a PWM
   driver and Linux a PWM driver. The outputs are on pins of both boards, and on
   the RGB LEDs of the Arty. Validated by ``timer-sim``, the ``timer_smoke`` app and
   Zephyr's own timer and PWM tests.
-  **Example accelerator - integrated**: ``soc_crc`` (``rtl/platform/soc_crc.sv``)
   calculates the CRC-32 of a buffer in RAM, on PLIC source 5 and its own
   ``soc_mem_ss`` ports. It shows what an accelerator needs in CoreJack and stays
   small enough to read in one sitting. Validated by ``crc-sim`` and the
   ``crc_smoke`` app. :doc:`adding_an_accelerator` uses it as the example. With
   the Zephyr driver, Zephyr's own ``crc32_ieee()`` uses it; see :doc:`zephyr_bringup`.

Adding a new system IP follows the same pattern as adding a core: a
small descriptor or FuseSoC plugin, a thin adapter into the AXI/APB
fabric, an address window declared in ``soc_top``, an optional cocotb
test under ``tb/``, and software headers under ``sw/c/common/``. The
descriptor and acceptance machinery already in place for cores and
boards will be extended to cover this class of IP as it lands.

Single-port vs dual-port integration
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

A new initiator integrates into the platform in one of two ways. Both
are first-class; the choice is workload-driven, not architectural.
(Note: this is about an *initiator's* integration cost - it is
**not** the same thing as the three architectural subsystems shown
in the *Multi-Initiator Architecture (planned)* tab of
```media/corejack_soc.drawio`` <media/corejack_soc.drawio>`__, which are
the layers of the interconnect itself.)

-  **Single-port (xbar-only)**: the initiator has one AXI master port
   that lands on ``axi_xbar`` (the system bus). Through the xbar's RAM,
   shared APB, debug and register bridges it reaches the **entire** memory map -
   RAM, UART, CLINT, PLIC, debug-module registers, accelerator CSR
   windows, and any future peripheral on the APB subsystem. Debug SBA is
   the current example. Future debug/trace controllers, security blocks,
   interrupt aggregators, and any other low-traffic master fit here
   too. The integration cost is just one AXI master port on the xbar.

-  **Dual-port**: the initiator has both a fabric port (CSR/control,
   lands on the xbar) and a dedicated ``soc_mem_ss`` port (data,
   bypasses the xbar). A small **request router** at the initiator side -
   an address decode on the initiator's outbound request - picks which
   port to use per transaction, based on the target address. (We avoid
   calling this *egress*: in memory-subsystem usage ingress/egress are
   framed from the memory's side - ingress entering the memory subsystem,
   egress leaving it - which is the opposite end from this initiator-side
   decode.) Worth doing when the initiator's data bandwidth would
   saturate the xbar's RAM-fallback path: the RV32 CPU instruction and data
   paths already use this pattern (native 32-bit ports), CVA6, the iDMA and the
   accelerator use dedicated 64-bit ports. ``accel_socket_if`` has this shape, with
   its split memory and register ports.

The dual-port pattern is an **optimization**, not a requirement. The
default is single-port; you only upgrade an initiator to dual-port
when a measured workload shows the xbar's RAM path is the bottleneck.
This is what gives the platform a clean ramp: the cheap integration
already buys full reachability, and the data-path optimization is
local and incremental when an initiator earns it.

Two safety nets keep this honest. Each ``soc_mem_port`` checks its access
against the subsystem's ``BaseAddr`` and size, so an accidentally misrouted
non-RAM access on a direct mem port gets a clean error response rather than
corrupting state. The xbar's address map is exclusive, so any AXI
transaction with an address outside any declared slave window also
errors cleanly. The dual-port request router doesn't have to be
perfect - it has to be *mostly* right, and the boundaries catch
mistakes.

Memory subsystem follow-up
~~~~~~~~~~~~~~~~~~~~~~~~~~

**Done.** ``MemNumBanks`` is now **8** against the eleven ports that drive the
subsystem (CPU instruction + CPU data native 32-bit ports, the xbar RAM read +
write engines, the UART loader, the iDMA read + write, the CVA6 read +
write and the accelerator read + write; at most nine are active for any one core), and the outstanding depths
were raised so neither a port nor a bank is the throughput limiter.

The bank count followed the **``MemNumBanks ≈ port count``** target rather than the
textbook ``B ≈ 2·N`` heuristic, because that heuristic assumes pathologically
random independent address streams (DRAM-style or NoC-style worst-case), which is
not what CoreJack carries: CPU instruction fetch, CPU data, DMA, and most
accelerators have highly structured sequential or strided access patterns. Under
round-robin arbitration, sequential streams self-align within a handful of cycles
even at ``B = N``. Total SRAM bit count is unchanged; only per-bank capacity
changed (both boards stay on the same BRAM count). Bumping beyond that (12 or 16
banks) remains a future option to revisit only if a measured workload — a
worst-case all-accelerators-streaming benchmark, for example — shows real bank
pressure.

Two things are intentionally **not** done:

-  **Per-board bank counts.** The count is a single constant
   (``mem_ss_pkg::MemNumBanksDefault``, which ``soc_top.MemNumBanks`` defaults to and
   the software build reads back), so there is no longer a pair of values to keep
   in step. Making it *vary* per board is the part still outstanding: that needs
   the value threaded through the FPGA wrapper as a vlogparam, the simulation
   DUT, the Zephyr devicetree, and the bitstream manifest. Best designed when
   there is a second value worth supporting (for example, one board staying at 8
   while a benchmark configuration opts into 16).
-  **Initiator-side outstanding requests.** The fabric side of this is done:
   ``soc_axi_to_mem`` is pipelined and its in-flight bound is derived from the
   SRAM read latency, so the iDMA reaches ~95% of the one-word-per-cycle ceiling
   (see :doc:`axi4_fabric`). What remains is the **CPU** side, and it
   is a core limit rather than a fabric one: Ibex's instruction-fetch unit has a
   lower-level outstanding-fetch option its top-level parameter list does not
   expose. Worth measuring before assuming it pays — in ``mem-bw-bench`` the CPU
   streaming loop costs ~25-28 cycles per memory operation on Ibex (the figure
   moves with code alignment), which is the core's execution rate, not memory
   latency. Raising it means editing vendored
   core RTL and needs to be a deliberate, separately validated change.

Register Descriptions (SystemRDL)
---------------------------------

Every memory-mapped register is described once, in `SystemRDL
<https://www.accellera.org/downloads/standards/systemrdl>`__ under ``rdl/``, and
other representations are generated from it with `PeakRDL
<https://peakrdl.readthedocs.io/>`__. The descriptions are hierarchical: a
top-level SoC address map instantiates one file per block.

-  **CoreJack-owned blocks** may also generate their register RTL. New
   peripherals start this way; GPIO, SPI, I2C, the timers and the CRC accelerator do. The block's
   behavior stays hand-written around the generated registers. Existing
   blocks such as ``soc_plic`` keep their RTL unless there is a reason to change
   it.
-  **External blocks** (UART, iDMA, CLINT, the debug module window, and
   memory-mapped registers inside cores, such as the VeeR EL2 interrupt
   controller) are description-only and never generate RTL.

Order of work:

1. **Done:** describe the existing registers, generate the C header and the
   :doc:`register map page <registers>` from them, and move the bare-metal and
   Zephyr code to that header. ``make registers-check`` compares the addresses
   with the RTL in CI.
2. **Done:** generate the register RTL for the first new CoreJack-owned
   peripheral, the GPIO. The generated RTL is committed, so what reaches the gates
   stays readable in the repository, and CI fails if it is out of date. Register
   blocks are the one exception to the rule that all RTL is hand-written.
3. Add the UVM register model once a UVM testbench exists to use it. The current
   testbenches are cocotb, so nothing would exercise it before then.

Software Ecosystem
------------------

-  Continue improving the generic bare-metal software flow under ``sw/c/``.
-  Expand Zephyr beyond the current ``initial_supported`` timer-smoke level
   for the supported core/board pairs.
-  Define the missing RTOS-facing platform services explicitly before
   promoting any core to ``software.zephyr.status: supported``. This includes
   automated FPGA timer-smoke acceptance, Zephyr flash/debug runner
   integration, and broader regression coverage. ``make sim-run-zephyr`` is
   the simulation acceptance path.

Longer-Term Direction
---------------------

-  Evaluate AXI vs. TileLink vs. other fabrics for the long-term SoC
   integration boundary while keeping that choice orthogonal to board and
   core selection.
-  Stress the debug SBA and memory contention paths beyond the current
   single-beat regression set as more AXI-native initiators are added.
-  **Caches: TBD.** Some upstream cores already include caches (CVA6 has
   full L1 instruction and data caches by design; Ibex has an optional L1
   instruction cache; CV32E40P/S/X, SERV, PicoRV32, and CVW do not bring
   any). Adding caches at the CoreJack *platform* layer - for example,
   small shared L1 instruction and/or data caches sitting in front of the
   CPU's native ``soc_mem_ss`` 32-bit mem ports - could reduce CPU
   memory pressure for cores that don't bring their own and would give
   the platform meaningful cache-aware behavior for workloads that benefit.
   Open questions, all currently TBD: (1) **where** the caches would sit
   (inside ``corejack_core_region`` per-core, or as a shared block on the
   memory path between the CPU direct ports and ``soc_mem_ss``); (2)
   **which** cores would actually benefit (most embedded cores tolerate
   uncached SRAM at the AXKU5 baseline clock just fine); (3) **how** they
   interact with debug-SBA visibility (cache-coherent access through the
   same caches, vs cache bypass on SBA, vs cache flush on debug entry);
   and (4) **whether** the area cost is justified for hobbyist /
   educational workloads where the uncached path is rarely the bottleneck.
   Revisit when there is workload evidence that the uncached CPU access
   pattern is the limiting factor. This belongs alongside any conversation
   about widening the system bus and reshaping ``accel_socket_if`` for
   cache-coherent accelerators.
-  Add an optional LLVM/Clang software toolchain alongside the current
   GCC/Newlib default once it has matching compile, simulation, ELF loading,
   and debug validation for the relevant cores.
