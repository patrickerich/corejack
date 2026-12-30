FPGA Resource Utilization and Timing
====================================

All **17 supported builds** routed successfully and met timing at **25 MHz**
in the 30 December 2026 snapshot. The SERV configurations used the fewest LUTs
and flip-flops on both boards. The smallest core-clock setup margin was
**5.571 ns** for CORE-V-Wally (``cvw``) on the Arty A7-100T.

Each row measures the **complete SoC** after routing, including the board
wrapper, memory, interconnect, peripherals and selected core. The ``cvw``,
``picorv32`` and ``serv`` builds include the :doc:`UART SRAM loader
<uart_sram_loader>`. The other builds use JTAG for software loading. Compare
rows on the same board to see how changing the core and its integration
affects the design. The :doc:`bench_smoke <fpga_performance>` and
:doc:`CoreMark <fpga_coremark>` reports pair these LUT counts with measured
throughput for each build.

Device capacity
---------------

Block RAM takes the largest share of device capacity on both boards. The
AXKU5 configuration has four times the SoC SRAM of the Arty. With CVA6,
the AXKU5 uses 273 of 480 block RAM tiles (56.9%), while the Arty uses
81 of 135 (60.0%).

.. figure:: media/fpga_utilization.svg
   :alt: Peak BRAM, LUT, flip-flop and DSP use is 60.0%, 48.1%, 19.5% and 6.7%
         on the Arty, and 56.9%, 21.2%, 8.0% and 0.9% on the AXKU5.

   Each bar shows the highest usage among supported builds as a fraction of
   the device total. The label names the core in that build. On the AXKU5,
   VeeR EL2 uses the most logic while CVA6 uses the most block RAM and DSPs.

The tables are sorted by LUT count. **BRAM36** counts each RAMB36 as one
block and each RAMB18 as half a block. **Core WNS** is the worst setup slack
between endpoints clocked by ``core_clk_raw``. **Design WNS** covers every
path group, including JTAG and I/O. Both are in nanoseconds. Larger positive
values mean more timing margin.

Digilent Arty A7-100T
---------------------

The ``xc7a100tcsg324-1`` provides 63,400 LUTs, 126,800 flip-flops, 135 BRAM36
tiles and 240 DSPs. The SoC has 256 KiB of SRAM. :doc:`VeeR EL2 <veer_el2>`
is supported only on the AXKU5.

.. csv-table::
   :file: media/fpga_arty_a7_100t.csv
   :header-rows: 1
   :widths: auto

:download:`Download Arty A7-100T results (CSV) <media/fpga_arty_a7_100t.csv>`

ALINX AXKU5
-----------

The ``xcku5p-ffvb676-2-e`` provides 216,960 LUTs, 433,920 flip-flops, 480
BRAM36 tiles and 1,824 DSPs. The SoC has 1 MiB of SRAM. All nine builds
leave the device's 64 UltraRAM blocks unused.

.. csv-table::
   :file: media/fpga_axku5.csv
   :header-rows: 1
   :widths: auto

:download:`Download AXKU5 results (CSV) <media/fpga_axku5.csv>`

Reading the timing results
--------------------------

CVW has the smallest core-clock margin on each board. Its worst path goes
from the core reset register on the rising edge to a register-file reset pin
on the falling edge. That allows **20 ns** of the 40 ns clock period. On the
Arty, routing alone accounts for 12.946 ns of the 13.618 ns data path delay.
Subtracting the slack from a full period would give a misleading estimate of
maximum frequency.

The smallest **design** margins are 5.018 ns for CV32E40P on the Arty and
6.108 ns for VeeR EL2 on the AXKU5. The first path ends at the ``jtag_tdo``
output, which has a 20 ns delay limit. The second runs from the ``sd_miso``
input pin to its synchronizer, which has a limit of 10 ns. The same builds
have 15.286 ns and 18.631 ns of **core** margin. Use Core WNS to compare SoC
clock paths and Design WNS to check the tightest setup constraint anywhere
in the design.

Build provenance and reproduction
---------------------------------

Vivado 2025.2.1 produced these results. All 17 manifests record commit
``a4a6d52`` without local changes and the same hash of tracked design inputs,
computed by :repofile:`bin/design_input_hash.sh`.

.. code-block:: text

   645a3754a3244c9afd616677cf17c5c6e8b5ee951a491f28e502d0f7bbce559e

To reproduce a row, build the selected configuration and extract its routed
reports. For example, the Arty CVW build uses the loader.

.. code-block:: bash

   make fpga-bit BOARD=arty_a7_100t CORE=cvw UART_LOADER=1
   make fpga-metrics

With existing reports, only ``make fpga-metrics`` is needed. It writes
``build/fpga/metrics.csv``. See :ref:`compare-fpga-builds` for filters and
manifest checks. The published tables and figure are a fixed snapshot.
When refreshing them, check coverage against the :doc:`support_matrix`,
verify the ``inputs`` column reads ``match`` throughout, and use the device
totals from Vivado's placed utilization reports for the percentages.

These are implementation results. The separate :doc:`fpga_hardware_smoke`
flow verifies software execution on the boards.
