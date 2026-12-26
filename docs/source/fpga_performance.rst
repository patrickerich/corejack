FPGA Performance Comparison
===========================

**Ibex** completed the 4,096 iterations of ``bench_smoke`` in **17.86 ms**
at 25 MHz. It delivered the highest throughput and the most iterations per
second per 1,000 LUTs on both boards. **SERV** used the fewest LUTs and took
267.56 ms. These results describe an integer loop that repeatedly reads and
writes one word in SRAM. See :doc:`fpga_coremark` for a workload that
exercises list processing, matrix operations and a state machine.

All **17 supported FPGA configurations** passed on 26 December 2026. The
eight cores shared by the Digilent Arty A7-100T and ALINX AXKU5 recorded
**identical cycle counts** on the two boards, except that Ibex took one more
timer tick (80 ns) on the Arty. :doc:`VeeR EL2 <veer_el2>` runs on the AXKU5
only.

:download:`Download all 17 hardware and nine simulation results (CSV) <media/bench_smoke.csv>`

Throughput and logic use
------------------------

The AXKU5 runs show how much work each system completed at the same clock
frequency and how much logic the complete design used. For example, CVA6
completed about 65% more iterations per second than PicoRV32 and used about
65% more LUTs. Their throughput per 1,000 LUTs was within 1% on this
workload.

.. figure:: media/bench_smoke.svg
   :alt: AXKU5 throughput and whole-SoC LUTs by core. Ibex leads at 229,348
         iterations per second with 18,139 LUTs. SERV uses 15,710 LUTs and
         VeeR EL2 uses 43,830, the smallest and largest designs respectively.

   AXKU5 builds in descending order of throughput. The two bar scales start
   at zero. Longer bars mean more work per second on the left and more LUTs
   used on the right.

Cycle count, time, throughput and image size come from the AXKU5 and apply
to both boards for each shared core, apart from Ibex's extra timer tick on
the Arty. The **Arty** and **AXKU5** columns give iterations per second
**per 1,000 LUTs**. The boards use different FPGA families and the routed
LUT counts differ even when the loop takes the same number of cycles.

.. csv-table::
   :header: Core, Cycles, Time (ms), Iterations/s, Image (B), Arty, AXKU5
   :widths: auto

   ibex, "446,484", 17.859, "229,348", "9,432", "12,468", "12,644"
   cv32e40p, "503,828", 20.153, "203,244", "9,500", "10,859", "11,020"
   cv32e40x, "512,022", 20.481, "199,991", "9,500", "10,753", "10,897"
   cv32e40s, "512,036", 20.481, "199,986", "9,500", "10,607", "10,727"
   veer_el2, "659,520", 26.381, "155,264", "9,528", —, "3,542"
   cva6, "737,376", 29.495, "138,871", "9,904", "4,898", "4,912"
   picorv32, "1,216,574", 48.663, "84,171", "9,468", "4,882", "4,917"
   cvw, "1,687,656", 67.506, "60,676", "9,500", "3,137", "3,160"
   serv, "6,689,110", 267.564, "15,308", "13,048", 970, 974

**Image** is the loadable ``bench_smoke.bin`` size in bytes, including
alignment padding and excluding the stack and BSS. For every shared core,
the two boards' images differed only in the initial stack pointer setup.
The Arty has 256 KiB of SRAM and the AXKU5 has 1 MiB. The instructions
between the timer reads were identical.

The LUT count includes the board wrapper, core, memory subsystem,
interconnect and peripherals. The CVW, PicoRV32 and SERV builds also
include the UART SRAM loader. The ratio counts LUTs alone. Consult
:doc:`fpga_metrics` for flip-flops, block RAM, DSPs and timing margins
when choosing a configuration.

Simulation and hardware
-----------------------

The default Verilator builds took fewer cycles than the hardware builds
for all nine cores. **Change** is the percentage increase in cycles from
the simulation build to the FPGA build, using the AXKU5 configuration
for both. Each row uses the same workload and expected checksum.

.. csv-table::
   :header: Core, Sim cycles, FPGA cycles, Change, Sim image (B)
   :widths: auto

   ibex, "438,308", "446,484", +1.87%, "9,460"
   cv32e40p, "454,680", "503,828", +10.81%, "9,528"
   cv32e40x, "438,296", "512,022", +16.82%, "9,528"
   cv32e40s, "438,314", "512,036", +16.82%, "9,528"
   veer_el2, "626,758", "659,520", +5.23%, "9,556"
   cva6, "675,928", "737,376", +9.09%, "9,936"
   picorv32, "1,130,554", "1,216,574", +7.61%, "9,496"
   cvw, "1,589,334", "1,687,656", +6.19%, "9,528"
   serv, "6,553,934", "6,689,110", +2.06%, "13,080"

The two targets compile different firmware. Simulation enables the
``sim_ctrl`` completion signal and uses a faster UART setting. These
differences can move the loop in memory and change instruction fetch
timing even though printing occurs outside the timed interval.

In a separate **Ibex** check, Verilator and the Arty both measured **446,484
cycles** when running the same FPGA firmware image. That is one timer tick
below the Arty's sweep result and equal to the AXKU5's. Use identical images
when investigating a simulation discrepancy. Only Ibex underwent this
additional check.

Measurement and reproduction
----------------------------

:repofile:`sw/c/bench_smoke/main.c` updates a volatile 32-bit word with
shifts and XORs and accumulates a checksum. Each row records a single passing run.
Small differences such as the 14 cycles between CV32E40X and CV32E40S
need repeated measurements before drawing conclusions.

The firmware samples CLINT ``mtime`` around the loop at two SoC cycles per
tick. Counts include timer access overhead and exclude startup, UART
printing and result checks. Each run ended with state ``0xf5efd121`` and
accumulator ``0x24ff9bbd``. The collector uses the configured 25 MHz clock
for both targets, giving ``4,096 × 25,000,000 / cycles`` iterations per second.
It multiplies that rate by 1,000 and divides by the routed SoC LUT count
to obtain each board's normalized result.

The snapshot uses the firmware in commit ``67f4e1d``, RISC-V GCC 16.1.0 with
``-O3``, Verilator 5.052 and the Vivado 2025.2.1 builds described in
:doc:`fpga_metrics`. All 17 bitstream manifests matched the tracked design
inputs. The CSV retains the collector's measurement fields and omits the
local log paths.

After :doc:`tool setup <tooling>`, run the simulation sweep. For hardware,
set the two UART variables to the corresponding serial devices and reuse
matching bitstreams. Each hardware command **programs the board** for
each supported core.

.. code-block:: bash

   make sim-sweep BOARD=axku5 SIM_SWEEP_APPS=bench_smoke
   bin/fpga_debug_acceptance.sh --board arty_a7_100t --uart "$ARTY_UART" \
     --app bench_smoke --skip-sim --skip-bit
   bin/fpga_debug_acceptance.sh --board axku5 --uart "$AXKU5_UART" \
     --app bench_smoke --skip-sim --skip-bit

See :ref:`bench-smoke-csv` for building fresh bitstreams and locating
the output files. When updating this snapshot, check coverage against
the :doc:`support_matrix` and refresh the CSV, tables and chart together.
