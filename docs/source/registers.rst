Register Map
============

Every memory-mapped register of the SoC, generated from the SystemRDL files in
``rdl/``. See :doc:`axi4_fabric` for the size of each address window and the
access widths the bus bridges allow.

Changing A Register
-------------------

:repofile:`rdl/corejack.rdl` places each block at its address. The blocks are in
``rdl/platform/`` if CoreJack owns the RTL and in ``rdl/external/`` if it comes
from a dependency. No RTL is generated from either: when a register changes in
the RTL, change its description to match and regenerate the C header:

.. code:: bash

   make registers
   make registers-check

Commit the header, ``sw/common/corejack_regs.h``, with the change. This page is
built from the same files, so it needs no separate step.

``make registers-check`` runs in CI. It fails if the header is out of date, if a
block's address differs from ``soc_top`` or the Zephyr devicetree, or if a
register offset differs from the RTL. It does not check:

-  field positions, access types and reset values;
-  the debug module window and the VeeR EL2 interrupt controller.

Compare those with the RTL by hand when a dependency is updated.

Using The Header
----------------

``corejack_regs.h`` has macros only, so C and assembly can both include it. For
every block it defines ``COREJACK_<BLOCK>_BASE_ADDR``. For every register it
defines an ``_OFFSET``, and for every field a ``_MASK`` and a ``_SHIFT``. The
offset of a register array takes the index as an argument.

PeakRDL can also generate a header with C structs. CoreJack does not use it,
because the structs are packed: GCC then splits a 32-bit access through a pointer
into byte accesses, and several of these registers need whole-word accesses.

Registers
---------

In the access column, ``ruser`` marks a read with a side effect, ``wuser`` a write
with one, and ``woclr`` a flag that is cleared by writing 1.

.. rdl:doctree:: corejack
