Register Map
============

Every memory-mapped register of the SoC, generated from the SystemRDL files in
``rdl/``. See :doc:`axi4_fabric` for the size of each address window and the
access widths the bus bridges allow.

Changing A Register
-------------------

:repofile:`rdl/corejack.rdl` places each block at its address. The blocks are in
``rdl/platform/`` if CoreJack owns the RTL and in ``rdl/external/`` if it comes
from a dependency. When a register changes, change its description and
regenerate the files made from it:

.. code:: bash

   make registers
   make registers-check

Commit the C header ``sw/common/corejack_regs.h`` and the files in
``rtl/generated/`` with the change. This page is built from the same files, so
it needs no separate step.

``make registers-check`` runs in CI. It fails if a generated file is out of date, if a
block's address differs from ``soc_top`` or the Zephyr devicetree, if a register
offset differs from the RTL, or if a board has another number of GPIO pins in its
Zephyr devicetree than in its wrapper. It does not check:

-  field positions, access types and reset values;
-  the debug module window and the VeeR EL2 interrupt controller.

Compare those with the RTL by hand when a dependency is updated.

Generated Register RTL
----------------------

The GPIO, SPI, I2C, timer and CRC registers in ``rtl/generated/`` are generated from
:repofile:`rdl/platform/gpio.rdl`, :repofile:`rdl/platform/spi.rdl`,
:repofile:`rdl/platform/i2c.rdl`, :repofile:`rdl/platform/timer.rdl` and
:repofile:`rdl/platform/crc.rdl` with PeakRDL-regblock. New CoreJack-owned
peripherals start this way. All other blocks keep their own RTL, so their
description has to be changed together with it. Add a new block to
``REGISTER_RTL_BLOCKS`` in :repofile:`mk/project.mk`.

The generated module holds the address decoding, the APB port and the plain
read/write registers. The behavior around it is hand-written, in
:repofile:`rtl/platform/soc_gpio.sv`, :repofile:`rtl/platform/soc_spi.sv`,
:repofile:`rtl/platform/soc_i2c.sv`, :repofile:`rtl/platform/soc_timer_unit.sv` and
:repofile:`rtl/platform/soc_crc.sv`.
Do not edit the generated files.

Describe a register as ``external`` if hardware and software can change it in
the same cycle and each bit has to be handled separately, such as interrupt
flags. PeakRDL-regblock decides between hardware and software for the field as a
whole: an event on one pin would then discard the clear of another. The GPIO
interrupt flags are ``external`` for this reason, and ``soc_gpio`` holds them. So
are registers whose access has a side effect, such as the SPI FIFOs or the I2C command. Flags that are
separate one-bit fields, such as those of the CRC block and the timers, do not need it.

Using The Header
----------------

``corejack_regs.h`` has macros only, so C and assembly can both include it. For
every block it defines ``COREJACK_<BLOCK>_BASE_ADDR``. For every register it
defines an ``_OFFSET``, and for every field a ``_MASK`` and a ``_SHIFT``. The
offset of a register array takes the index as an argument, and so does the base address
of a block that exists several times, such as the timers.

PeakRDL can also generate a header with C structs. CoreJack does not use it,
because the structs are packed: GCC then splits a 32-bit access through a pointer
into byte accesses, and several of these registers need whole-word accesses.

Registers
---------

In the access column, ``ruser`` marks a read with a side effect, ``wuser`` a write
with one, and ``woclr`` a flag that is cleared by writing 1.

.. rdl:doctree:: corejack
