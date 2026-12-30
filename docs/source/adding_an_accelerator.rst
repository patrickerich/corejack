Adding An Accelerator
=====================

``soc_top`` has a socket for one accelerator, and it is meant for yours. This guide
shows what your block has to do and which files to change. The CRC-32 block that
is in the socket by default serves as the example: for every step there is a
finished file to copy from.

You do not have to change the bus, the memory, the interrupt controller or the
board wrappers. See :doc:`axi4_fabric` for how the socket is connected.

What The Socket Provides
------------------------

.. list-table::
   :header-rows: 1

   * - Signals of ``accel_socket_if``
     - Purpose
   * - ``clk``, ``rst_n``
     - The SoC clock, and a reset that is active low
   * - ``csr_req``, ``csr_rsp``
     - An APB port for your registers: 4 KiB at ``0x0100_1000``. Your block sees
       addresses from 0
   * - ``mem_req``, ``mem_rsp``
     - A 64-bit AXI manager that reaches the RAM and nothing else
   * - ``irq_o``
     - One interrupt, on PLIC source 5
   * - ``power_en``, ``isolate``, ``retain``, ``clk_en``
     - Reserved. They always have their active values, so you can ignore them

Rules For Your Block
--------------------

Memory port:

-  Use single-beat transactions only: ``len`` is 0 and ``w.last`` is 1. If your block
   makes bursts, put an ``axi_burst_splitter`` behind it, as ``soc_idma`` does.
-  Keep ``valid`` and everything that belongs to it stable until ``ready``.
-  Raise ``w_valid`` without waiting for ``aw_ready``. The memory accepts an address
   and its data together, so a block that waits hangs. Still handle the two
   ``ready`` signals separately, because AXI does not promise that they come
   together.
-  Keep bits 47 to 32 of the address at 0. Nothing checks them.
-  Have several transactions in flight. The memory takes one read and one write per
   cycle, but the answer needs several cycles. ``MemOutstanding`` is the number of reads,
   and also of writes, that can be in flight.
-  Reads and writes are not ordered among each other. To read back what you wrote,
   wait for the write response first.
-  An address outside the RAM gives an error response. Report it to the software.

Ending a run:

-  Wait for all responses, also after an error. Only then report the end:
   software may reuse the buffer from that moment.
-  Keep the interrupt high until software clears it in a register.

A debugger that resets the core does not reset the accelerator. Software should
therefore not assume that the registers have their reset values.

Step 1: Registers
-----------------

Describe the registers in ``rdl/platform/<block>.rdl``; copy
:repofile:`rdl/platform/crc.rdl`. Then:

1. Include the file in :repofile:`rdl/corejack.rdl` and place the block at
   ``0x0100_1000``.
2. The CRC block has the same address, which SystemRDL normally rejects. Allow it
   with ``bridge;``, or remove the CRC block from the file if you delete it:

   .. code:: text

      addrmap corejack {
        bridge;  // The accelerators share a window: a build has only one of them.
        ...
        crc          crc          @ 0x0100_1000;
        <block>      <block>      @ 0x0100_1000;

   Overlaps between other blocks are still found: ``make registers-check`` compares
   the addresses with ``soc_top``, and ``make axi-addr-map-check`` checks the windows
   there.
3. Add the block to ``REGISTER_RTL_BLOCKS`` in :repofile:`mk/project.mk`, and to
   ``WINDOWS`` in :repofile:`bin/check_registers.py` with the value ``"Accel"``.
4. Run ``make registers``. It writes ``soc_<block>_regs.sv`` and its package to
   ``rtl/generated/``, and adds the ``COREJACK_<BLOCK>_`` macros to the C header.

See :doc:`registers` for details.

Step 2: RTL
-----------

1. Write ``rtl/platform/soc_<block>.sv`` with the ports of
   :repofile:`rtl/platform/soc_crc.sv`. The CRC block only reads. Your block may also
   write, or use the port in both directions at once.
2. Add a value to ``accel_type_e`` in :repofile:`rtl/pkg/platform_pkg.sv`.
3. Add a branch to :repofile:`rtl/platform/corejack_accel_region.sv`:

   .. code:: systemverilog

      end else if (AccelType == platform_pkg::Accel<Block>) begin : gen_<block>
        soc_<block> #(
          .MaxOutstanding (MemOutstanding)
        ) i_<block> (
          .clk_i       (sock.clk),
          .rst_ni      (sock.rst_n),
          .apb_req_i   (sock.csr_req),
          .apb_rsp_o   (sock.csr_rsp),
          .m_axi_req_o (sock.mem_req),
          .m_axi_rsp_i (sock.mem_rsp),
          .irq_o       (sock.irq_o)
        );

4. List the new files in :repofile:`corejack.core` and :repofile:`Bender.yml`, next to
   those of the CRC block: the generated package, the generated registers and then your
   module.

If the RTL comes from another project, fetch it as :doc:`dependency_management`
describes. Convert its ports in a small module of your own and leave the original
unchanged.

Step 3: Select It
-----------------

Change the default of ``AccelType`` in :repofile:`rtl/top/soc_top.sv`. The simulation
and the board wrappers all use this default.

``crc_smoke`` now fails, because its block is no longer there. If you commit the new
default, replace ``crc_smoke`` in :repofile:`.github/workflows/regression.yml` by your
own test.

Step 4: Software
----------------

Copy ``sw/c/common/crc.c`` and ``crc.h`` for a driver, and add the new C file to
:repofile:`sw/c/common/CMakeLists.txt`. Use the macros of ``corejack_regs.h`` instead of
your own addresses. Points to watch:

-  Execute a ``fence`` before you start the accelerator, so that the core's writes
   have reached the RAM. If the accelerator writes to the RAM, execute another one
   after the end of the run, before you read the result.
-  No supported core caches data from this RAM, so there is no cache to flush. If you
   enable a data cache, you have to solve this first.
-  Pointers have 64 bits on the RV64 cores. Reject an address that does not fit your
   register.
-  In an interrupt handler, clear or disable the interrupt in your block before
   ``plic_complete``. Otherwise it comes again at once.

Zephyr expects the CRC block in the socket. Disable it in a devicetree overlay:

.. code:: dts

   &crc0 {
     status = "disabled";
   };

   / {
     chosen {
       /delete-property/ zephyr,crc;
     };
   };

For a Zephyr driver of your own, copy ``sw/zephyr/drivers/crc/crc_corejack.c``, its
binding and its node; :doc:`zephyr_bringup` describes it.

A test program is a directory ``sw/c/<block>_smoke/`` with a ``main.c``; there is no list
to add it to. Compare the result with software, include an error case, and
call ``sim_ctrl_pass`` or ``sim_ctrl_fail`` at the end. To use it with the FPGA acceptance
script, add its success line to :repofile:`cfg/validation/uart_banners.yaml`.

Step 5: Test
------------

Test the block on its own first. Failures are easier to find there, and you can
make the memory slow, irregular or faulty. Copy these parts of the CRC block:

-  ``tb/crc_dut.sv`` and ``tb/test_crc.py``. The test plays the memory, and
   ``soc_axi_protocol_checker`` watches the bus. For a block that writes, accept
   the address and the data at different times.
-  the filesets ``tb_crc_sv`` and ``tb_crc_cocotb`` and the target ``crc-sim`` in
   :repofile:`corejack.core`.
-  the target ``crc-sim`` in :repofile:`mk/sim.mk`, and its name in the three lists there.

Then run everything. ``LINT_ACCEL_TYPE`` is the number from ``accel_type_e``:

.. code:: bash

   make registers-check
   make <block>-sim
   make lint-rtl LINT_ACCEL_TYPE=2
   make sim-run-sw CORE=ibex SW_APP=<block>_smoke
   make sim-run-sw CORE=cva6 SW_APP=<block>_smoke
   make sim-run-sw CORE=serv SW_APP=<block>_smoke

These three cores cover RV32, RV64 and a core without an external interrupt
input. SERV is slow: raise ``SIM_TIMEOUT_CYCLES`` if the program does not finish.

To have CI run the block test and the program, add them to
:repofile:`.github/workflows/regression.yml`.

Step 6: FPGA
------------

.. code:: bash

   make fpga-bit CORE=ibex BOARD=arty_a7_100t

The build fails if a clock domain crossing is not reviewed. A block that uses only
the socket's clock adds none. Check the timing and the size in the reports, then load the
test program as :doc:`fpga_sw_flow` describes.
