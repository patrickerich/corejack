// SPDX-License-Identifier: Apache-2.0
//
// The PULP CLINT top keeps mtime private. Use its register bank and RTC
// edge detector directly so MMIO, timer interrupts and time/timeh all see
// the same counter, including software writes to either half.
module soc_clint (
  input  logic                       clk_i,
  input  logic                       rst_ni,
  input  soc_bus_pkg::soc_reg_req_t  reg_req_i,
  output soc_bus_pkg::soc_reg_rsp_t  reg_rsp_o,
  input  logic                       rtc_i,
  output logic [63:0]                mtime_o,
  output logic [1:0]                 timer_irq_o,
  output logic [1:0]                 ipi_o
);
  clint_reg_pkg::clint_reg2hw_t regs;
  clint_reg_pkg::clint_hw2reg_t update;
  logic tick;

  clint_reg_top #(
    .reg_req_t (soc_bus_pkg::soc_reg_req_t),
    .reg_rsp_t (soc_bus_pkg::soc_reg_rsp_t)
  ) i_clint_reg_top (
    .clk_i,
    .rst_ni,
    .reg_req_i,
    .reg_rsp_o,
    .reg2hw    (regs),
    .hw2reg    (update),
    .devmode_i (1'b0)
  );

  clint_sync_wedge i_rtc_edge (
    .clk_i,
    .rst_ni,
    .serial_i (rtc_i),
    .r_edge_o (tick),
    .f_edge_o (),
    .serial_o ()
  );

  assign mtime_o = {regs.mtime_high.q, regs.mtime_low.q};
  assign {update.mtime_high.d, update.mtime_low.d} = mtime_o + 64'd1;
  assign update.mtime_high.de = tick;
  assign update.mtime_low.de  = tick;

  assign timer_irq_o[0] = mtime_o >= {regs.mtimecmp_high0.q, regs.mtimecmp_low0.q};
  assign timer_irq_o[1] = mtime_o >= {regs.mtimecmp_high1.q, regs.mtimecmp_low1.q};
  assign ipi_o = {regs.msip[1].p.q, regs.msip[0].p.q};
endmodule
