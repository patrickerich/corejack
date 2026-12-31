// SPDX-License-Identifier: Apache-2.0
//
module corejack_arty_a7_100t_wrap #(
  parameter int unsigned CoreType = platform_pkg::CoreIbex,
  parameter bit EnableUartLoader = 1'b0,
  // Shared SRAM size in 32-bit words, derived from the single source of truth
  // (cfg/boards/arty_a7_100t.yaml: memory.ram_bytes / 4) and driven in by the
  // FPGA build via the corejack.core RamWords vlogparam. The default matches
  // the soc_top default and is only used for standalone elaboration; the build
  // always overrides it with the descriptor value (65536 words = 256 KiB,
  // which fits the Artix-7 100T block-RAM budget of ~607 KB).
  parameter int unsigned RamWords = 262144
) (
  input  logic       sys_clk,     // 100 MHz single-ended oscillator (E3)
  input  logic       sys_rst_n,   // active-low reset button (ck_rst, C2)
  output logic [3:0] led,
  inout  wire  [7:0] gpio_header, // Pmod JA; wire because it is bidirectional
  input  logic [3:0] btn,
  input  logic [3:0] sw,
  output logic [3:0] rgb_led_g,   // green part of the RGB LEDs LD0-LD3
  output logic [1:0] rgb_led_r,   // red part of LD0 and LD1
  output logic       rgb_led_b,   // blue part of LD0
  output logic [3:0] pwm_header,  // PWM: Pmod JC pins 1-4
  output logic       spi_cs,      // SPI: Pmod JB pins 1-4
  output logic       spi_mosi,
  input  logic       spi_miso,
  output logic       spi_sck,
  inout  wire        i2c_scl,     // I2C: header J3; wire because they are bidirectional
  inout  wire        i2c_sda,
  output logic       i2c_scl_pup, // the board's I2C pull-ups connect to these pins
  output logic       i2c_sda_pup,
  output logic       uart_tx,
  input  logic       uart_rx,
  input  logic       jtag_tck,
  input  logic       jtag_tms,
  input  logic       jtag_trst_n,
  input  logic       jtag_tdi,
  output logic       jtag_tdo
);
  import dm::*;
  import soc_bus_pkg::*;

  // Core clock produced by the PLL below (100 MHz * 10 / 40). Passed to
  // soc_top so clock-derived dividers (UART loader baud) stay correct if the
  // PLL configuration ever changes.
  localparam int unsigned CoreClkHz = 25_000_000;
  // GPIO 0-7: header, 8-11: buttons, 12-15: switches, 16-19: RGB LEDs.
  localparam int unsigned NumGpio = 20;
  localparam int unsigned NumTimers = 4;

  logic clk_in_100;
  logic core_clk_raw;
  logic core_clk;
  logic pll_clkfb;
  logic pll_locked;
  // Reset synchronizer: keep the two flops together and out of retiming.
  (* ASYNC_REG = "TRUE" *) logic pll_locked_r;
  (* ASYNC_REG = "TRUE" *) logic rst_ni_raw;
  logic dmactive;
  logic debug_req;
  logic alert_minor;
  logic alert_major_internal;
  logic alert_major_bus;
  logic core_sleep;
  logic [NumGpio-1:0] gpio_in;
  logic [NumGpio-1:0] gpio_out;
  logic [NumGpio-1:0] gpio_oe;
  logic [NumTimers-1:0] pwm;
  logic [NumTimers-1:0] pwm_oe;
  logic i2c_scl_in;
  logic i2c_scl_oe;
  logic i2c_sda_in;
  logic i2c_sda_oe;
  soc_apb_req_t apb_req_unused;
  soc_apb_resp_t apb_rsp_unused;

  // Single-ended clock input (Artix-7), so IBUF rather than the AXKU5 IBUFDS.
  IBUF i_sys_clk_ibuf (
    .I(sys_clk),
    .O(clk_in_100)
  );

  PLLE2_BASE #(
    .BANDWIDTH("OPTIMIZED"),
    .CLKFBOUT_MULT(10),   // 100 MHz * 10 = 1000 MHz VCO
    .CLKIN1_PERIOD(10.0), // 100 MHz input
    .CLKOUT0_DIVIDE(40),  // 1000 MHz / 40 = 25 MHz
    .DIVCLK_DIVIDE(1),
    .STARTUP_WAIT("FALSE")
  ) i_pll (
    .CLKOUT0(core_clk_raw),
    .CLKOUT1(),
    .CLKOUT2(),
    .CLKOUT3(),
    .CLKOUT4(),
    .CLKOUT5(),
    .CLKFBOUT(pll_clkfb),
    .LOCKED(pll_locked),
    .CLKIN1(clk_in_100),
    .PWRDWN(1'b0),
    .RST(1'b0),
    .CLKFBIN(pll_clkfb)
  );

  BUFG i_core_clk_bufg (
    .I(core_clk_raw),
    .O(core_clk)
  );

  always_ff @(posedge core_clk or negedge sys_rst_n) begin
    if (!sys_rst_n) begin
      pll_locked_r <= 1'b0;
      rst_ni_raw   <= 1'b0;
    end else begin
      pll_locked_r <= pll_locked;
      rst_ni_raw   <= pll_locked_r;
    end
  end

  assign apb_req_unused = '0;

  soc_top #(
    .apb_req_t        (soc_apb_req_t),
    .apb_rsp_t        (soc_apb_resp_t),
    .CoreType         (CoreType),
    .EnablePlatform   (1'b1),
    .EnableUartLoader (EnableUartLoader),
    .UartLoaderClockHz(CoreClkHz),
    .RamWords         (RamWords),
    .NumGpio          (NumGpio),
    .NumTimers        (NumTimers),
    .MemImpl          (mem_ss_pkg::MemImplXilinx)
  ) i_soc_top (
    .clk_i                  (core_clk),
    .rst_ni                 (rst_ni_raw),
    .apb_req_i              (apb_req_unused),
    .apb_rsp_o              (apb_rsp_unused),
    .uart_rx_i              (uart_rx),
    .uart_tx_o              (uart_tx),
    .gpio_i                 (gpio_in),
    .gpio_o                 (gpio_out),
    .gpio_oe_o              (gpio_oe),
    .spi_sck_o              (spi_sck),
    .spi_cs_o               (spi_cs),
    .spi_mosi_o             (spi_mosi),
    .spi_miso_i             (spi_miso),
    .i2c_scl_i              (i2c_scl_in),
    .i2c_scl_oe_o           (i2c_scl_oe),
    .i2c_sda_i              (i2c_sda_in),
    .i2c_sda_oe_o           (i2c_sda_oe),
    .pwm_o                  (pwm),
    .pwm_oe_o               (pwm_oe),
    .jtag_tck_i             (jtag_tck),
    .jtag_tms_i             (jtag_tms),
    .jtag_trst_ni           (jtag_trst_n),
    .jtag_tdi_i             (jtag_tdi),
    .jtag_tdo_o             (jtag_tdo),
    .dmactive_o             (dmactive),
    .debug_req_o            (debug_req),
    .alert_minor_o          (alert_minor),
    .alert_major_internal_o (alert_major_internal),
    .alert_major_bus_o      (alert_major_bus),
    .core_sleep_o           (core_sleep)
  );

  // GPIO 0-7: header pins, driven only while enabled as outputs.
  for (genvar i = 0; i < 8; i++) begin : gen_gpio_header
    IOBUF i_iobuf (
      .I  (gpio_out[i]),
      .O  (gpio_in[i]),
      .T  (~gpio_oe[i]),
      .IO (gpio_header[i])
    );
  end

  // Buttons and switches are inputs only: enabling them as outputs has no effect.
  assign gpio_in[11:8]  = btn;
  assign gpio_in[15:12] = sw;

  // GPIO 16-19 are outputs only and read back their own level.
  assign gpio_in[19:16] = gpio_out[19:16] & gpio_oe[19:16];

  // LD0 shows PWM 0 (red), 1 (green) and 2 (blue), and the red part of LD1 PWM 3.
  // The green part of LD0 also lights for GPIO 16.
  assign rgb_led_r = {pwm[3], pwm[0]};
  assign rgb_led_g = gpio_in[19:16] | {3'b000, pwm[1]};
  assign rgb_led_b = pwm[2];

  // PWM header pins, driven only while the timer is in PWM mode.
  for (genvar i = 0; i < NumTimers; i++) begin : gen_pwm_header
    OBUFT i_obuft (
      .I (pwm[i]),
      .T (~pwm_oe[i]),
      .O (pwm_header[i])
    );
  end

  // I2C lines are open-drain: pull them low or let go.
  IOBUF i_i2c_scl_iobuf (
    .I  (1'b0),
    .O  (i2c_scl_in),
    .T  (~i2c_scl_oe),
    .IO (i2c_scl)
  );
  IOBUF i_i2c_sda_iobuf (
    .I  (1'b0),
    .O  (i2c_sda_in),
    .T  (~i2c_sda_oe),
    .IO (i2c_sda)
  );
  assign i2c_scl_pup = 1'b1;
  assign i2c_sda_pup = 1'b1;

  // Stable board status (matches the AXKU5 mapping):
  // led[0]: SoC reset released,
  // led[1]: debug module active,
  // led[2]: live debug request,
  // led[3]: core sleep state.
  // A major bus alert overrides status with a pattern impossible in normal operation.
  assign led = alert_major_bus ? 4'b1110 : {core_sleep, debug_req, dmactive, rst_ni_raw};
endmodule
