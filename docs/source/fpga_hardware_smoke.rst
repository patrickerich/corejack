FPGA Hardware Smoke Checklist
=============================

This checklist defines the minimum repeatable hardware validation flow for an
FPGA board target. It is intended for board bring-up and for confirming that a
known-good core/board combination still works after RTL, build-flow, or software
changes.

For the full core promotion criteria, including simulation and debug support
status, see :doc:`core_acceptance_checklist`.

The current validated reference is:

-  board: ``axku5``
-  core: ``ibex``
-  clock: ``25 MHz``
-  RAM base: ``0x80000000``
-  UART base: ``0x10000000``
-  UART baud: ``115200``
-  debug transport: external JTAG through ``riscv-dbg``

Prerequisites
-------------

Use a shell with the project environment active:

.. code:: bash

   source sourceme.sh

For UART monitoring, identify the board UART using stable device paths when
possible:

.. code:: bash

   ls -l /dev/serial/by-id/

Use the board UART device with ``picocom``:

.. code:: bash

   picocom -b 115200 /dev/ttyUSBx

The exact ``/dev/ttyUSBx`` name is host- and cable-order dependent.

Build And Program
-----------------

Build the selected FPGA target:

.. code:: bash

   make fpga-bit CORE=ibex BOARD=axku5

This also runs the Vivado warning and clock-domain-crossing gates. To re-check
an existing build without rebuilding the bitstream, run:

.. code:: bash

   make fpga-warning-check CORE=ibex BOARD=axku5
   make fpga-cdc-check CORE=ibex BOARD=axku5

The warning gate fails on warning IDs that are not listed in
``cfg/vivado_warning_allowlist.txt``; the CDC gate fails on crossings not
reviewed in ``cfg/vivado_cdc_allowlist.txt``.

Program the FPGA:

.. code:: bash

   make fpga-pgm CORE=ibex BOARD=axku5

Expected result:

-  Vivado programming completes without errors.
-  Board status LEDs match the AXKU5 board wrapper (``corejack_axku5_wrap``)
   status mapping:

   -  LED1: SoC reset released
   -  LED2: debug module active
   -  LED3: live debug request
   -  LED4: core sleep state

-  A major bus alert overrides these indicators on both boards with
   ``led[3:0] = 1110``. On the Arty, LD4 is off and LD5 through LD7 are on.
   CV32E40P, SERV and PicoRV32 latch this alert on an instruction or data
   error response until core reset. These cores cannot take a bus fault
   exception. Execution may continue with invalid data, so treat the run
   as failed even if the firmware still prints output.

-  No UART output is required immediately after programming.

OpenOCD Enumeration
-------------------

Start OpenOCD in a dedicated terminal:

.. code:: bash

   make openocd BOARD=axku5

Expected result:

-  OpenOCD finds the JTAG TAP.
-  OpenOCD examines the RISC-V target successfully.
-  OpenOCD starts the GDB server on port ``3333``.

For the current Ibex reference, useful success indicators include:

.. code:: text

   JTAG tap: riscv.cpu tap/device found
   [riscv.cpu] Examined RISC-V core
   [riscv.cpu] Examination succeed
   Listening on port 3333 for gdb connections

GDB Load And Run
----------------

In another terminal, load and run the selected software image:

.. code:: bash

   make fpga-run-sw SW_APP=hello_world GDB_TIMEOUT=10 CORE=ibex BOARD=axku5

Every other core whose descriptor reports OpenOCD/GDB debug as supported
uses the same flow. See :doc:`support_matrix` for the
current set; substitute the chosen core in ``CORE=...``, for example:

.. code:: bash

   make fpga-run-sw SW_APP=hello_world GDB_TIMEOUT=10 CORE=cv32e40p BOARD=axku5

Cores without a usable RISC-V debug interface use
``make fpga-uart-load-sw`` instead; see
:doc:`uart_sram_loader`.

Expected result:

-  GDB connects to OpenOCD.
-  The ELF loads into SRAM through the debug module SBA path.
-  Execution starts at the ELF ``_entry_point``.
-  The command exits by timeout or detach according to the selected run helper.

The expected ``hello_world`` UART output is:

.. code:: text

   === CoreJack SoC Demo ===
   Target: fpga
   Core: ibex
   Board: axku5
   UART base: 0x10000000
   Clock: 25000000 Hz, baud: 115200
   UART and JTAG debug path are alive.

The FPGA acceptance helper can capture and validate the same banner
automatically:

.. code:: bash

   bin/fpga_debug_acceptance.sh --cores "cv32e40p" --board axku5 --uart /dev/ttyUSBx

To exercise every FPGA-supported core for the selected board in one
sweep, prefer the descriptor-driven Make wrapper, which builds the core
list from the board descriptor:

.. code:: bash

   make fpga-accept BOARD=axku5 UART_DEV=/dev/ttyUSBx

The helper selects the correct software loading path per core. Debug-capable
cores use OpenOCD/GDB; non-debug cores use the UART SRAM loader.

The same capture path is available through Make:

.. code:: bash

   make fpga-debug-accept CORE=cv32e40p BOARD=axku5 UART_DEV=/dev/ttyUSBx

Interactive Debug Smoke
-----------------------

For interactive stepping, use:

.. code:: bash

   make fpga-load-sw SW_APP=hello_world CORE=<core> BOARD=axku5

The target loads the program and starts it, so the core is already running
when GDB hands over. Press Ctrl-C to halt it, then use GDB commands such as:

.. code:: gdb

   break main
   continue
   stepi
   info registers
   detach
   quit

Expected result:

-  Breakpoints can be placed in SRAM-resident code.
-  Single stepping advances the program counter as expected.
-  Register reads complete without OpenOCD reporting a halt failure.

For the current per-core validation status (including which cores have
been exercised through this interactive debug smoke), see
:doc:`support_matrix`.

See :doc:`fpga_debug_stepping` for the detailed
interactive workflow.

Failure Triage
--------------

If OpenOCD cannot examine the target:

-  verify the debug JTAG adapter and cable orientation
-  verify the programmed bitstream matches the selected board/core target
-  check that the board wrapper exposes the expected debug JTAG pins

If GDB cannot load SRAM:

-  verify OpenOCD is still running
-  verify the debug module SBA path is present for the selected core/SoC target
-  run ``make debug-sim`` to check the debug ROM and SBA simulation regressions

If UART output is missing:

-  verify the UART cable and ``/dev/serial/by-id/`` mapping
-  verify the UART terminal baud is ``115200``
-  verify the software was built with ``TARGET=fpga``
-  verify the board wrapper maps UART TX/RX to the expected pins

If UART output is garbled:

-  confirm the terminal baud matches the hardware baud
-  confirm the SoC clock used by software matches the actual FPGA clock
-  check for stale software built against a different clock configuration
