// SPDX-License-Identifier: Apache-2.0
//
module corejack_axku5_wrap #(
  parameter int unsigned CoreType = platform_pkg::CoreIbex,
  parameter bit EnableUartLoader = 1'b0,
  // Shared SRAM size in 32-bit words, derived from the single source of truth
  // (cfg/boards/axku5.yaml: memory.ram_bytes / 4) and driven in by the FPGA
  // build via the corejack.core RamWords vlogparam. The default matches the
  // soc_top default (262144 words = 1 MiB), which is also the AXKU5 size, so
  // standalone elaboration and the build agree.
  parameter int unsigned RamWords = 262144
) (
  input  logic       sys_clk_p,
  input  logic       sys_clk_n,
  input  logic       sys_rst_n,
  output logic [3:0] led,
  inout  wire  [7:0] gpio_header, // J8 pins 3-10; wire because it is bidirectional
  input  logic [2:0] key,         // KEY2-KEY4, low when pressed (KEY1 is the reset)
  output logic       spi_cs,      // SPI: J8 pins 11-14
  output logic       spi_mosi,
  input  logic       spi_miso,
  output logic       spi_sck,
  output logic       sd_cs,       // SPI: micro SD slot J4
  output logic       sd_mosi,
  input  logic       sd_miso,
  output logic       sd_sck,
  // I2C: 0 = J8 pins 15 and 16, 1 = EEPROM and clock, 2 = temperature sensor. Wires because
  // they are bidirectional.
  inout  wire  [2:0] i2c_scl,
  inout  wire  [2:0] i2c_sda,
  output logic [3:0] pwm_header,  // PWM: J8 pins 17-20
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

  // Core clock produced by the PLL below (200 MHz * 5 / 40). Passed to
  // soc_top so clock-derived dividers (UART loader baud) stay correct if the
  // PLL configuration ever changes.
  localparam int unsigned CoreClkHz = 25_000_000;
  // GPIO 0-7: header, 8-10: keys.
  localparam int unsigned NumGpio = 11;
  // SPI chip select 0: header, 1: micro SD slot.
  localparam int unsigned NumSpiCs = 2;
  // Pin pairs that together form the I2C bus.
  localparam int unsigned NumI2cPairs = 3;
  localparam int unsigned NumTimers = 4;

  logic clk_in_200;
  logic clk_in_200_buf;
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
  logic [NumI2cPairs-1:0] i2c_scl_in;
  logic [NumI2cPairs-1:0] i2c_sda_in;
  logic i2c_scl_oe;
  logic i2c_sda_oe;
  logic [NumTimers-1:0] pwm;
  logic [NumTimers-1:0] pwm_oe;
  logic [NumSpiCs-1:0] soc_spi_cs;
  logic soc_spi_sck;
  logic soc_spi_mosi;
  logic soc_spi_miso;
  soc_apb_req_t apb_req_unused;
  soc_apb_resp_t apb_rsp_unused;

  IBUFDS i_sys_clk_ibufds (
    .I (sys_clk_p),
    .IB(sys_clk_n),
    .O (clk_in_200)
  );

  BUFG i_sys_clk_bufg (
    .I(clk_in_200),
    .O(clk_in_200_buf)
  );

  PLLE2_BASE #(
    .BANDWIDTH("OPTIMIZED"),
    .CLKFBOUT_MULT(5),   // 200 MHz * 5 = 1000 MHz VCO
    .CLKIN1_PERIOD(5.0), // 200 MHz input
    .CLKOUT0_DIVIDE(40), // 1000 MHz / 40 = 25 MHz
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
    .CLKIN1(clk_in_200_buf),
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
    .NumSpiCs         (NumSpiCs),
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
    .spi_sck_o              (soc_spi_sck),
    .spi_cs_o               (soc_spi_cs),
    .spi_mosi_o             (soc_spi_mosi),
    .spi_miso_i             (soc_spi_miso),
    .i2c_scl_i              (&i2c_scl_in),
    .i2c_scl_oe_o           (i2c_scl_oe),
    .i2c_sda_i              (&i2c_sda_in),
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

  // The keys are inputs only: enabling them as outputs has no effect.
  assign gpio_in[10:8] = key;

  // The header and the SD slot have their own pins but share the controller. MISO
  // comes from the SD card while its chip select is low, and else from the header.
  assign {sd_cs, spi_cs} = soc_spi_cs;
  assign spi_sck      = soc_spi_sck;
  assign spi_mosi     = soc_spi_mosi;
  assign sd_sck       = soc_spi_sck;
  assign sd_mosi      = soc_spi_mosi;
  assign soc_spi_miso = soc_spi_cs[1] ? spi_miso : sd_miso;

  // I2C lines are open-drain: pull them low or let go. The pin pairs behave as one
  // bus: the controller pulls all of them low, and sees a line low if any pair is.
  for (genvar i = 0; i < NumI2cPairs; i++) begin : gen_i2c
    IOBUF i_scl_iobuf (
      .I  (1'b0),
      .O  (i2c_scl_in[i]),
      .T  (~i2c_scl_oe),
      .IO (i2c_scl[i])
    );
    IOBUF i_sda_iobuf (
      .I  (1'b0),
      .O  (i2c_sda_in[i]),
      .T  (~i2c_sda_oe),
      .IO (i2c_sda[i])
    );
  end

  // PWM header pins, driven only while the timer is in PWM mode.
  for (genvar i = 0; i < NumTimers; i++) begin : gen_pwm_header
    OBUFT i_obuft (
      .I (pwm[i]),
      .T (~pwm_oe[i]),
      .O (pwm_header[i])
    );
  end

  // Stable board status:
  // led[0]: SoC reset released,
  // led[1]: debug module active,
  // led[2]: live debug request,
  // led[3]: core sleep state.
  // A major bus alert overrides status with a pattern impossible in normal operation.
  assign led = alert_major_bus ? 4'b1110 : {core_sleep, debug_req, dmactive, rst_ni_raw};
endmodule
