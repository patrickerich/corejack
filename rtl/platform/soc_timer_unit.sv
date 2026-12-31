// SPDX-License-Identifier: Apache-2.0
//
// One timer: two 32-bit counters that work independently or together as a PWM
// output. Register-compatible with AMD's AXI Timer; rdl/platform/timer.rdl
// describes every register, and the bus interface, address decode and registers
// are generated from it. This module holds the counters and the output.
//
// A counter that runs from N to its end value takes N + 1 cycles to raise its
// interrupt flag, and restarts one cycle later, so its period is N + 2 cycles.
// The output is high for as many cycles as counter 1 would need for a period.
// pwm_oe_o is high in PWM mode only, so that a board can leave the pin of an
// unused output undriven.

module soc_timer_unit #(
  parameter type apb_req_t = soc_bus_pkg::soc_apb_req_t,
  parameter type apb_rsp_t = soc_bus_pkg::soc_apb_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  apb_req_t apb_req_i,
  output apb_rsp_t apb_rsp_o,

  output logic pwm_o,
  output logic pwm_oe_o,
  output logic irq_o
);
  import soc_timer_regs_pkg::*;

  localparam int unsigned RegAddrWidth = SOC_TIMER_REGS_MIN_ADDR_WIDTH;
  localparam int unsigned CountWidth = SOC_TIMER_REGS_DATA_WIDTH;

  timer__in_t  reg_in;
  timer__out_t reg_out;

  timer__control__out_t       control [2];
  logic [1:0][CountWidth-1:0] load_value;

  logic                       enable_all;
  logic                       pwm_mode;
  logic [1:0]                 active;       // enabled and not held at the load value
  logic [1:0]                 at_end;
  logic [1:0]                 expire;       // reaches the end of its run
  logic [1:0]                 reload;
  logic [1:0][CountWidth-1:0] count_q, count_d;
  logic [1:0]                 fresh_q, fresh_d;      // at its start value, not run yet
  logic [1:0]                 expired_q, expired_d;  // at its end value, run over
  logic                       pulse_end_q;
  logic                       pwm_q, pwm_d;
  logic                       pwm_oe_q;

  soc_timer_regs i_regs (
    .clk           (clk_i),
    .arst_n        (rst_ni),
    .s_apb_psel    (apb_req_i.psel),
    .s_apb_penable (apb_req_i.penable),
    .s_apb_pwrite  (apb_req_i.pwrite),
    .s_apb_pprot   (apb_req_i.pprot),
    .s_apb_paddr   (apb_req_i.paddr[RegAddrWidth-1:0]),
    .s_apb_pwdata  (apb_req_i.pwdata),
    .s_apb_pstrb   (apb_req_i.pstrb),
    .s_apb_pready  (apb_rsp_o.pready),
    .s_apb_prdata  (apb_rsp_o.prdata),
    .s_apb_pslverr (apb_rsp_o.pslverr),
    .hwif_in       (reg_in),
    .hwif_out      (reg_out)
  );

  assign control[0] = reg_out.control0;
  assign control[1] = reg_out.control1;
  assign load_value = {reg_out.load1.value.value, reg_out.load0.value.value};

  assign reg_in.control0.enable.hwset    = enable_all;
  assign reg_in.control1.enable.hwset    = enable_all;
  assign reg_in.control0.interrupt.hwset = expire[0];
  assign reg_in.control1.interrupt.hwset = expire[1];
  assign reg_in.count0.value.next        = count_q[0];
  assign reg_in.count1.value.next        = count_q[1];

  // enable_all is high for one cycle, in which the enable bits are not set yet.
  // It counts as an enable itself, so that both counters start together.
  assign enable_all = control[0].enable_all.value || control[1].enable_all.value;

  assign pwm_mode = control[0].pwm.value && control[1].pwm.value &&
                    control[0].output_enable.value && control[1].output_enable.value;

  // In PWM mode counter 1 waits for the next period.
  assign reload[0] = active[0] && expired_q[0] && control[0].auto_reload.value;
  assign reload[1] = pwm_mode ? reload[0] :
                     (active[1] && expired_q[1] && control[1].auto_reload.value);

  for (genvar i = 0; i < 2; i++) begin : gen_counters
    assign active[i] = (control[i].enable.value || enable_all) && !control[i].load.value;
    assign at_end[i] = count_q[i] == (control[i].count_down.value ? '0 : '1);
    assign expire[i] = active[i] && at_end[i] && !expired_q[i];

    always_comb begin
      count_d[i]   = count_q[i];
      fresh_d[i]   = fresh_q[i];
      expired_d[i] = expired_q[i];
      if (control[i].load.value || reload[i]) begin
        count_d[i]   = load_value[i];
        fresh_d[i]   = 1'b1;
        expired_d[i] = 1'b0;
      end else if (active[i] && !expired_q[i]) begin
        fresh_d[i]   = 1'b0;
        expired_d[i] = at_end[i];
        if (!at_end[i]) begin
          count_d[i] = control[i].count_down.value ? count_q[i] - 32'd1 : count_q[i] + 32'd1;
        end
      end
    end
  end

  // The output rises at the start of a period and falls when counter 1 is done.
  // Comparing the two start values keeps it low for a high time of a whole period,
  // which is how the Linux driver asks for 0 %. If counter 1 is stopped, the output
  // stays high, and if only counter 1 runs, it goes low: the Zephyr driver uses
  // this for 100 % and 0 %.
  always_comb begin
    pwm_d = pwm_q;
    if (!pwm_mode) begin
      pwm_d = 1'b0;
    end else if (active[0] && fresh_q[0]) begin
      pwm_d = !active[1] || (count_q[0] != count_q[1]);
    end else if (pulse_end_q) begin
      pwm_d = 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      count_q     <= '0;
      fresh_q     <= '0;
      expired_q   <= '0;
      pulse_end_q <= 1'b0;
      pwm_q       <= 1'b0;
      pwm_oe_q    <= 1'b0;
    end else begin
      count_q     <= count_d;
      fresh_q     <= fresh_d;
      expired_q   <= expired_d;
      pulse_end_q <= expired_q[1];
      pwm_q       <= pwm_d;
      // Drive a high output low for a cycle before letting go of the pin.
      pwm_oe_q    <= pwm_mode || pwm_q;
    end
  end

  assign pwm_o    = pwm_q;
  assign pwm_oe_o = pwm_oe_q;
  assign irq_o    = (control[0].interrupt.value && control[0].interrupt_enable.value) ||
                    (control[1].interrupt.value && control[1].interrupt_enable.value);
endmodule
