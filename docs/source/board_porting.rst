Board Porting Guide
===================

This document describes the minimum pieces needed to add a new FPGA board to
CoreJack. A board port should keep board-specific logic in the board wrapper
and descriptor; core selection should continue to happen through ``CORE=<core>``.

Files
-----

Add a board descriptor:

.. code:: text

   cfg/boards/<board>.yaml

Add a board wrapper:

.. code:: text

   rtl/platform/fpga/boards/<board>/corejack_<board>_wrap.sv

Add constraints:

.. code:: text

   rtl/platform/fpga/boards/<board>/<board>.xdc

Add or reuse an OpenOCD configuration:

.. code:: text

   rtl/platform/fpga/scripts/openocd-<adapter>.cfg

Add a board-local FuseSoC core at the repository root:

.. code:: text

   corejack_board_<board>.core

That core should include the board wrapper and constraints. The shared
``corejack.core`` ``fpga`` target should select the board core with a board flag,
for example ``board_myboard ? (board_myboard_rtl)``, rather than duplicating a
new FPGA target for every board/core combination.

Descriptor Template
-------------------

Use this as the starting point for ``cfg/boards/<board>.yaml``:

.. code:: yaml

   name: myboard
   display_name: My FPGA Board

   fpga:
     part: xc...
     top_template: corejack_{board}_wrap
     target: fpga
     work_root: build/fpga/{board}/{core}/fusesoc-fpga

   fusesoc:
     board_flag: board_myboard

   clock:
     input_hz: 100000000
     soc_hz: 25000000
     constraints_ports:
       p: sys_clk_p
       n: sys_clk_n        # omit for a single-ended clock input

   # Optional. Cap the shared SRAM for boards whose block RAM cannot hold the
   # 1 MiB default; unset keeps the soc_top default. This is the single source of
   # truth for the board's SRAM size: it is derived into the FPGA wrapper RamWords
   # (soc_top RamWords vlogparam), the bare-metal linker, and the Zephyr
   # devicetree (COREJACK_RAM_BYTES) - do not hardcode the size in those places.
   # Must divide evenly across the SRAM banks: a multiple of 8 x
   # mem_ss_pkg::MemNumBanksDefault (64 bytes at the current 8 banks), which
   # `make board-check` enforces.
   # Example for a 256 KiB board:
   # memory:
   #   ram_bytes: 262144

   reset:
     polarity: active_low
     constraints_port: sys_rst_n

   uart:
     baud: 115200
     tx_port: uart_tx
     rx_port: uart_rx

   debug:
     transport: jtag
     jtag_adapter: tigard

   constraints:
     xdc: rtl/platform/fpga/boards/myboard/myboard.xdc

   programming:
     flow: vivado
     bitstream_target: fpga-bit
     program_target: fpga-pgm

   validation:
     smoke_app: hello_world

   compatible_cores:
     - ibex

The expected smoke-test UART text is not a board field: it is shared by all
boards and lives in :repofile:`cfg/validation/uart_banners.yaml`.
A new board needs no entry there.

For each core that should build on the board, also add the board name to that
core descriptor's ``compatible_boards`` list.

FuseSoC Board Core
------------------

Use this shape for ``corejack_board_<board>.core``, where ``X.Y.Z`` is
CoreJack's current version - the one on ``corejack.core``'s ``name:`` line,
which ``make new-board`` fills in:

.. code:: yaml

   CAPI=2:

   name: corejack:boards:myboard:X.Y.Z
   description: My FPGA board wrapper and constraints for CoreJack

   filesets:
     board_rtl:
       files:
         - rtl/platform/fpga/boards/myboard/corejack_myboard_wrap.sv
         - rtl/platform/fpga/boards/myboard/myboard.xdc : {file_type: xdc}
       file_type: systemVerilogSource

   targets:
     default:
       filesets:
         - board_rtl

Then add one board-selection fileset to ``corejack.core``:

.. code:: yaml

   board_myboard_rtl:
     depend:
       - corejack:boards:myboard:X.Y.Z

The shared ``fpga`` target should conditionally select board-specific files,
top-level, and Vivado part:

.. code:: yaml

   flow_options:
     part: board_myboard ? (xc...)
   filesets_append:
     - board_myboard ? (board_myboard_rtl)
   toplevel: board_myboard ? (corejack_myboard_wrap)

For multiple boards, extend these conditional expressions instead of adding
per-board FPGA targets.

Add-A-Board Checklist
---------------------

The scaffold helper creates the descriptor, wrapper, XDC, board FuseSoC core,
and the minimal shared ``corejack.core`` board-selection hooks:

.. code:: bash

   make new-board BOARD=myboard FPGA_PART=xc...

Optionally set ``BOARD_DISPLAY_NAME="My Board"``. The scaffold intentionally
uses placeholder XDC pins and conservative wrapper clocking; review both before
attempting bitstream generation.

Manual checklist:

1. Add ``cfg/boards/<board>.yaml`` with ``fpga.target: fpga``,
   ``fpga.work_root: build/fpga/{board}/{core}/fusesoc-fpga``, and a unique
   ``fusesoc.board_flag``.
2. Add ``rtl/platform/fpga/boards/<board>/corejack_<board>_wrap.sv``.
3. Add ``rtl/platform/fpga/boards/<board>/<board>.xdc``.
4. Add ``corejack_board_<board>.core``.
5. Add the board fileset dependency and board-flag conditionals to the shared
   ``fpga`` target in ``corejack.core``.
6. Add the board name to each compatible core descriptor.
7. Run ``make board-check BOARD=<board>`` and
   ``make target-check BOARD=<board>``.
8. Validate at least one supported core on hardware before promoting support.

Board Wrapper Checklist
-----------------------

The board wrapper should provide only board-specific adaptation:

-  FPGA clock input buffers and clock generation
-  reset synchronization and board reset polarity handling. The SoC reset
   (``rst_ni`` into ``soc_top``) must deassert synchronously to the SoC clock and
   stay asserted across at least one rising edge of a *running* SoC clock:
   the logic driving the SRAM control pins in ``soc_mem_ss`` resets
   synchronously (see :doc:`mem_ss_redesign`), so a reset asserted only while
   the SoC clock is stopped or gated never reaches it. Both existing wrappers
   release reset through two flops clocked by the PLL output, which keeps it
   asserted for two running clock edges after lock.
-  UART pin wiring
-  JTAG/debug pin wiring or connection to the debug transport used by OpenOCD
-  GPIO pin wiring: set ``NumGpio``, and put 8 free header pins on GPIO 0-7,
   where ``gpio_smoke`` expects them. A button that connects its pin to ground
   or 3.3 V should be an input only, so that software cannot drive against it. If
   the board has a Zephyr devicetree, set ``ngpios`` there to the same number
-  SPI pin wiring: chip select, MOSI, MISO and SCK. ``spi_smoke`` needs a wire
   between MOSI and MISO
-  I2C pin wiring: an open-drain pad for SCL and for SDA, which pulls the line low while
   its output enable is set. Without I2C pins, tie each input to the inverse of its
   output enable, so that the controller sees an empty bus
-  PWM pin wiring, if the board has pins for it: ``pwm_o`` has one output per timer.
   Drive a header pin only while ``pwm_oe_o`` is high. Set ``NumTimers`` if the board
   needs fewer than four. The bare-metal driver and ``timer_smoke`` expect four
-  instantiation of the generic CoreJack SoC top
-  pass-through of the ``CoreType`` parameter into the generic SoC

The wrapper should not encode a fixed core choice in the top-level module name.
Core selection is descriptor-driven through ``CORE=<core>``.

Constraints Checklist
---------------------

The XDC should define:

-  clock input pins and I/O standards
-  reset pin and I/O standard
-  UART TX/RX pins and I/O standards
-  GPIO pins and I/O standards, a pull-down on the header pins, and a false path
   to and from the GPIO ports
-  SPI pins and I/O standards, a pull-up on MISO, and a maximum delay to and from
   the SPI ports
-  I2C pins and I/O standards, a pull-up unless the board has resistors, and a false
   path to and from the I2C ports
-  any board-specific clock constraints not generated by the wrapper
-  the JTAG pins, a clock on TCK, and a false path from TRST
-  ``set_max_delay -datapath_only`` between TCK and the SoC clock, in both
   directions, at the SoC clock period. Do not use
   ``set_clock_groups -asynchronous`` for this pair: it leaves the debug
   module's clock-domain crossing without any delay bound.

Keep board-local generated Vivado project files out of version control.

Validation
----------

Check the descriptor and referenced local files:

.. code:: bash

   make board-check BOARD=<board>

Check the board/core descriptor matrix:

.. code:: bash

   make target-check BOARD=<board>

The checker validates:

-  required descriptor fields
-  FPGA wrapper file and top module name
-  XDC path
-  OpenOCD config path
-  FuseSoC target name
-  FuseSoC board flag
-  Make programming targets
-  clock, UART, reset, debug, and programming sanity
-  compatible core names and reciprocal core compatibility
-  isolated ``{board}`` and ``{core}`` placeholders in ``fpga.work_root``

The board target normally names the shared generic ``fpga`` FuseSoC target. Board
source selection is supplied separately through ``fusesoc.board_flag``; selected
core source selection comes from the core descriptor's ``fusesoc.core_flag`` plus
any descriptor-derived integration flags. A new board should add a board-local
``.core`` file and board flag, not duplicate every core selection in another FPGA
target.

Use ``{core}`` and ``{board}`` placeholders in board-level expected UART fragments
when the expected text is core- or board-specific. This keeps the board
descriptor reusable across all compatible cores.

After the descriptor check passes, run the usual FPGA flow:

.. code:: bash

   source sourceme.sh
   make deps
   make fpga-bit BOARD=<board> CORE=ibex
   make fpga-pgm BOARD=<board> CORE=ibex
   make openocd BOARD=<board> CORE=ibex
   make fpga-run-sw BOARD=<board> CORE=ibex SW_APP=hello_world GDB_TIMEOUT=10

For a board-level acceptance sweep:

.. code:: bash

   make fpga-accept BOARD=<board> UART_DEV=/dev/serial/by-id/<uart-device>

Promote a board/core combination only after bitstream generation, programming,
OpenOCD/GDB load/run, and UART output have all been validated on hardware.
