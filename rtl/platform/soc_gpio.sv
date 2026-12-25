// SPDX-License-Identifier: Apache-2.0
//
// General-purpose I/O: per-pin output, output enable, input and interrupts.
//
// The bus interface, address decode and plain registers are generated from
// rdl/platform/gpio.rdl, which also describes every register. This module holds
// the rest: input synchronizers, event detection, the interrupt flags, and
// setting or clearing single output bits.
//
// The generated registers always have 32 bits. Bits from NumGpio upwards are
// written as 0 and their inputs are 0, so synthesis removes their flops.
//
// The pins may be asynchronous to clk_i. Each one passes a two-stage
// synchronizer, so a pulse shorter than a clock cycle can be missed, and pins
// that change together can arrive one cycle apart.

module soc_gpio #(
  parameter int unsigned NumGpio = 32,  // 1 to 32
  parameter type apb_req_t = soc_bus_pkg::soc_apb_req_t,
  parameter type apb_rsp_t = soc_bus_pkg::soc_apb_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  apb_req_t apb_req_i,
  output apb_rsp_t apb_rsp_o,

  input  logic [NumGpio-1:0] gpio_i,
  output logic [NumGpio-1:0] gpio_o,
  output logic [NumGpio-1:0] gpio_oe_o,

  output logic irq_o
);
  import soc_gpio_regs_pkg::*;

  localparam int unsigned RegAddrWidth = SOC_GPIO_REGS_MIN_ADDR_WIDTH;
  localparam int unsigned MaxPins = SOC_GPIO_REGS_DATA_WIDTH;
  localparam logic [MaxPins-1:0] PinMask = {MaxPins{1'b1}} >> (MaxPins - NumGpio);

  if (NumGpio < 1 || NumGpio > MaxPins) begin : gen_bad_num_gpio
    $error("NumGpio must be 1 to 32");
  end

  gpio__in_t  reg_in;
  gpio__out_t reg_out;

  logic [MaxPins-1:0] pin_q;
  logic [MaxPins-1:0] pin_q2;
  logic [MaxPins-1:0] intr_event;
  logic [MaxPins-1:0] intr_clear;
  logic [MaxPins-1:0] intr_state_q;
  logic [MaxPins-1:0] out_set;
  logic [MaxPins-1:0] out_clear;

  soc_gpio_regs i_regs (
    .clk           (clk_i),
    .arst_n        (rst_ni),
    .s_apb_psel    (apb_req_i.psel),
    .s_apb_penable (apb_req_i.penable),
    .s_apb_pwrite  (apb_req_i.pwrite),
    .s_apb_pprot   (apb_req_i.pprot),
    .s_apb_paddr   (apb_req_i.paddr[RegAddrWidth-1:0]),
    .s_apb_pwdata  (apb_req_i.pwdata & PinMask),
    .s_apb_pstrb   (apb_req_i.pstrb),
    .s_apb_pready  (apb_rsp_o.pready),
    .s_apb_prdata  (apb_rsp_o.prdata),
    .s_apb_pslverr (apb_rsp_o.pslverr),
    .hwif_in       (reg_in),
    .hwif_out      (reg_out)
  );

  for (genvar i = 0; i < MaxPins; i++) begin : gen_pins
    if (i < NumGpio) begin : gen_sync
      sync #(
        .STAGES (2)
      ) i_sync (
        .clk_i,
        .rst_ni,
        .serial_i (gpio_i[i]),
        .serial_o (pin_q[i])
      );
    end else begin : gen_no_pin
      assign pin_q[i] = 1'b0;
    end
  end

  assign intr_event = (reg_out.intr_rise.pins.value & pin_q  & ~pin_q2) |
                      (reg_out.intr_fall.pins.value & ~pin_q & pin_q2) |
                      (reg_out.intr_high.pins.value & pin_q) |
                      (reg_out.intr_low.pins.value  & ~pin_q);

  assign intr_clear = (reg_out.intr_state.req && reg_out.intr_state.req_is_wr) ?
                      (reg_out.intr_state.wr_data.pins & reg_out.intr_state.wr_biten.pins) : '0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pin_q2       <= '0;
      intr_state_q <= '0;
    end else begin
      pin_q2       <= pin_q;
      intr_state_q <= (intr_state_q & ~intr_clear) | intr_event;
    end
  end

  assign out_set   = reg_out.data_out_set.wr_data.pins & reg_out.data_out_set.wr_biten.pins;
  assign out_clear = reg_out.data_out_clear.wr_data.pins & reg_out.data_out_clear.wr_biten.pins;

  // Every external register answers in the cycle of its request.
  always_comb begin
    reg_in.data_in.pins.next   = pin_q;
    reg_in.num_pins.count.next = 6'(NumGpio);

    reg_in.data_out.pins.we   = reg_out.data_out_set.req || reg_out.data_out_clear.req;
    reg_in.data_out.pins.next = reg_out.data_out_set.req ?
                                (reg_out.data_out.pins.value | out_set) :
                                (reg_out.data_out.pins.value & ~out_clear);
    reg_in.data_out_set.wr_ack   = reg_out.data_out_set.req;
    reg_in.data_out_clear.wr_ack = reg_out.data_out_clear.req;

    reg_in.intr_state.rd_ack       = reg_out.intr_state.req && !reg_out.intr_state.req_is_wr;
    reg_in.intr_state.wr_ack       = reg_out.intr_state.req && reg_out.intr_state.req_is_wr;
    reg_in.intr_state.rd_data      = '0;
    reg_in.intr_state.rd_data.pins = intr_state_q;
  end

  assign gpio_o    = reg_out.data_out.pins.value[NumGpio-1:0];
  assign gpio_oe_o = reg_out.out_enable.pins.value[NumGpio-1:0];
  assign irq_o     = |(intr_state_q & reg_out.intr_enable.pins.value);
endmodule
