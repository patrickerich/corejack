// SPDX-License-Identifier: Apache-2.0
//
// Testbench wrapper exposing soc_timer's APB port as flat signals for the
// cocotb regression (tb/test_timer.py).

module timer_dut #(
  parameter int unsigned NumTimers = 4
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  logic        psel_i,
  input  logic        penable_i,
  input  logic        pwrite_i,
  input  logic [31:0] paddr_i,
  input  logic [31:0] pwdata_i,
  input  logic [3:0]  pstrb_i,
  output logic        pready_o,
  output logic [31:0] prdata_o,
  output logic        pslverr_o,

  output logic [NumTimers-1:0] pwm_o,
  output logic [NumTimers-1:0] pwm_oe_o,
  output logic [NumTimers-1:0] irq_o
);
  soc_bus_pkg::soc_apb_req_t  apb_req;
  soc_bus_pkg::soc_apb_resp_t apb_rsp;

  assign apb_req = '{
    paddr:   paddr_i,
    pprot:   '0,
    psel:    psel_i,
    penable: penable_i,
    pwrite:  pwrite_i,
    pwdata:  pwdata_i,
    pstrb:   pstrb_i
  };

  assign pready_o  = apb_rsp.pready;
  assign prdata_o  = apb_rsp.prdata;
  assign pslverr_o = apb_rsp.pslverr;

  soc_timer #(
    .NumTimers (NumTimers)
  ) i_timer (
    .clk_i,
    .rst_ni,
    .apb_req_i (apb_req),
    .apb_rsp_o (apb_rsp),
    .pwm_o,
    .pwm_oe_o,
    .irq_o
  );
endmodule
