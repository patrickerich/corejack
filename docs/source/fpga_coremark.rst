CoreMark Performance and Resource Efficiency
============================================

**Ibex** led both boards at **12.253 iterations/s** on CoreMark 1.0 at
25 MHz. It also delivered the most work per 1,000 LUTs. **CV32E40X** came
within 1.7% of its throughput. **SERV** used the fewest LUTs on both boards
and completed 0.530 iterations/s.

All **17 supported FPGA configurations** passed both the performance and
validation runs on 30 December 2026. The comparison uses the performance
seeds only. The CSV includes the timing and CRCs for both runs and a
``report`` field with the compiler flags and memory placement for each
performance result.

:download:`Download all 34 FPGA measurements (CSV) <media/coremark.csv>`

Throughput and logic use
------------------------

On the AXKU5, **CVA6** completed 14% more iterations per second than
**PicoRV32**, but used 30,433 LUTs to PicoRV32's 19,000. That gave PicoRV32
**40% more throughput per 1,000 LUTs**. On the simpler :doc:`bench_smoke
integer loop <fpga_performance>`, the same two builds differed by about 3% on
that measure.

.. figure:: media/coremark.svg
   :alt: AXKU5 CoreMark throughput and throughput per 1,000 SoC LUTs.
         Ibex leads both measures. PicoRV32 ranks seventh in throughput
         and fifth in throughput per 1,000 LUTs.

   AXKU5 results in descending order of throughput. Each scale starts at
   zero. Longer bars indicate more work per second on the left and more
   work per second for the same LUT budget on the right.

The eight shared cores achieved the same **iterations/s** to three decimal
places on the Digilent Arty A7-100T and ALINX AXKU5. :doc:`VeeR EL2 <veer_el2>`
runs only on the AXKU5. Each **per 1k** column gives iterations/s per
1,000 routed LUTs on that board.

.. csv-table::
   :header: Core, Iterations/s, Arty LUTs, Arty per 1k, AXKU5 LUTs, AXKU5 per 1k
   :widths: auto

   ibex, 12.253, "20,377", 0.601, "20,285", 0.604
   cv32e40x, 12.047, "20,624", 0.584, "20,414", 0.590
   cv32e40p, 11.496, "20,785", 0.553, "20,549", 0.559
   cv32e40s, 10.413, "20,942", 0.497, "20,766", 0.501
   veer_el2, 8.543, —, —, "45,996", 0.186
   cva6, 6.935, "30,476", 0.228, "30,433", 0.228
   picorv32, 6.060, "19,255", 0.315, "19,000", 0.319
   cvw, 4.617, "21,214", 0.218, "20,969", 0.220
   serv, 0.530, "17,675", 0.030, "17,526", 0.030

The LUT counts cover the **complete SoC**, including the board wrapper,
memory subsystem, interconnect, peripherals and the UART SRAM loader where
present. Compare efficiency within a board because the FPGA families differ.
The ratio leaves out flip-flops, block RAM and DSPs. See :doc:`fpga_metrics`
for those resources and the timing margins of the Vivado 2025.2.1 builds.

Measurement and validation
--------------------------

Each build ran one bare-metal context with code in SRAM and a 2,000-byte
workload on the SRAM stack. The :ref:`CoreMark port <coremark>` uses the
upstream revision ``96a71e47`` pinned in :repofile:`mk/sw.mk`. All five
benchmark sources and ``coremark.h`` passed the upstream checksum check.
GCC 16.1.0 compiled the workload with ``-O3`` and each core's configured
instruction set and ABI.

CoreMark calibrated the iteration count separately for each run. Both
seed sets passed the list, matrix and state CRC checks. Performance used
``0, 0, 0x66`` and validation used ``0x3415, 0x3415, 0x66``. Timed intervals
ranged from 12.88 to 20.29 seconds, above the ten-second minimum. The
single-iteration simulation checks were too short to supply scores.

The collector uses the full CLINT ``mtime`` count because the integer UART
report truncates elapsed seconds. Each tick spans two SoC cycles. The
timed interval excludes calibration and UART output. The collector computes
``iterations × 25,000,000 / cycles``, then multiplies the unrounded rate by
1,000 and divides by the board's SoC LUT count.

Of the 16 paired runs across boards, 12 matched exactly in cycles. The
other four, two with PicoRV32 and one each with CVW and SERV, differed by one
timer tick (80 ns) over an interval of 13 to 20 seconds. Each result comes from a single run per seed set, so small
gaps warrant repeated measurements.

Reproducing the comparison
--------------------------

After :doc:`tool setup <tooling>`, select the board and its UART device.
This example **programs the board** once per supported core using existing
matching bitstreams. Omit ``--skip-bit`` to build them first.

.. code-block:: bash

   board=arty_a7_100t
   COREMARK_ITERATIONS=0 COREMARK_RUN=performance \
     bin/fpga_debug_acceptance.sh --board "$board" --uart "$UART_DEV" \
       --app coremark --skip-bit --skip-sim --skip-step \
       --gdb-timeout 48 --uart-timeout 60

Save the UART logs and ``logs/fpga_acceptance/coremark_<board>.csv``
before repeating with ``COREMARK_RUN=validation``. The next run reuses
the same filenames. Repeat both runs with ``board=axku5`` and its UART
device. Check the :doc:`support_matrix` and both sets of CRCs before
refreshing the table, chart and CSV together.
