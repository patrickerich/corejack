// SPDX-License-Identifier: Apache-2.0
//
// The timers of the SoC: NumTimers times soc_timer_unit behind one APB port,
// 0x100 apart. Each has its own PWM output and interrupt. Accesses to a timer
// that the build does not have return an error.

module soc_timer #(
  parameter int unsigned NumTimers = 4,  // 1 to 4
  parameter type apb_req_t = soc_bus_pkg::soc_apb_req_t,
  parameter type apb_rsp_t = soc_bus_pkg::soc_apb_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  apb_req_t apb_req_i,  // byte address in a 4 KiB window
  output apb_rsp_t apb_rsp_o,

  output logic [NumTimers-1:0] pwm_o,
  output logic [NumTimers-1:0] pwm_oe_o,  // high while the timer is in PWM mode
  output logic [NumTimers-1:0] irq_o
);
  // Bits 11 to 8 of the address select the timer, bits 7 to 0 its register.
  localparam int unsigned UnitAddrWidth = 8;
  localparam int unsigned IndexWidth = 4;

  if (NumTimers < 1 || NumTimers > 4) begin : gen_bad_num_timers
    $error("NumTimers must be 1 to 4");
  end

  logic     [IndexWidth-1:0] index;
  apb_req_t [NumTimers-1:0]  unit_req;
  apb_rsp_t [NumTimers-1:0]  unit_rsp;

  assign index = apb_req_i.paddr[UnitAddrWidth+:IndexWidth];

  for (genvar i = 0; i < NumTimers; i++) begin : gen_timers
    always_comb begin
      unit_req[i]       = apb_req_i;
      unit_req[i].psel  = apb_req_i.psel && (index == IndexWidth'(i));
      unit_req[i].paddr = 32'(apb_req_i.paddr[UnitAddrWidth-1:0]);
    end

    soc_timer_unit #(
      .apb_req_t (apb_req_t),
      .apb_rsp_t (apb_rsp_t)
    ) i_unit (
      .clk_i,
      .rst_ni,
      .apb_req_i (unit_req[i]),
      .apb_rsp_o (unit_rsp[i]),
      .pwm_o     (pwm_o[i]),
      .pwm_oe_o  (pwm_oe_o[i]),
      .irq_o     (irq_o[i])
    );
  end

  always_comb begin
    apb_rsp_o         = '0;
    apb_rsp_o.pready  = 1'b1;
    apb_rsp_o.pslverr = 1'b1;
    for (int unsigned i = 0; i < NumTimers; i++) begin
      if (index == IndexWidth'(i)) apb_rsp_o = unit_rsp[i];
    end
  end
endmodule
