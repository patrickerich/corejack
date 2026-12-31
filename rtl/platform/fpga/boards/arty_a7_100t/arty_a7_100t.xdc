# Digilent Arty A7-100T constraints for the CoreJack FPGA wrapper.
# Pin assignments follow the Digilent Arty-A7-100 master XDC. The external
# JTAG signals are routed to Pmod JD; see docs/source/jtag_wiring.rst.

# Artix-7 bitstream configuration bank voltage (required to clear config DRCs).
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

# 100 MHz single-ended system clock (CLK100MHZ).
create_clock -period 10.000 -name sys_clk_pin [get_ports sys_clk]
set_property PACKAGE_PIN E3 [get_ports sys_clk]
set_property IOSTANDARD LVCMOS33 [get_ports sys_clk]

# Active-low reset button (ck_rst).
set_property PACKAGE_PIN C2 [get_ports sys_rst_n]
set_property IOSTANDARD LVCMOS33 [get_ports sys_rst_n]
set_false_path -from [get_ports sys_rst_n]
set_property PULLTYPE PULLUP [get_ports sys_rst_n]
set_switching_activity -static_probability 1.0 -toggle_rate 0.0 [get_ports sys_rst_n]
# The reset input is board-static outside explicit button presses. Vivado's
# vectorless power analysis may still infer excessive reset assertion on
# high-fanout synchronized reset nets; this activity constraint records the
# board-level intent for power analysis.

# User LEDs (LD4-LD7).
set_property PACKAGE_PIN H5 [get_ports {led[0]}]
set_property PACKAGE_PIN J5 [get_ports {led[1]}]
set_property PACKAGE_PIN T9 [get_ports {led[2]}]
set_property PACKAGE_PIN T10 [get_ports {led[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {led[*]}]

# GPIO. The inputs are asynchronous and pass a synchronizer in soc_gpio, and
# nothing samples the outputs with the SoC clock, so the ports have no timing
# requirement. The pull-down makes an unconnected header pin read 0.
# GPIO 0-7: Pmod JA pins 1-4 and 7-10.
set_property PACKAGE_PIN G13 [get_ports {gpio_header[0]}]
set_property PACKAGE_PIN B11 [get_ports {gpio_header[1]}]
set_property PACKAGE_PIN A11 [get_ports {gpio_header[2]}]
set_property PACKAGE_PIN D12 [get_ports {gpio_header[3]}]
set_property PACKAGE_PIN D13 [get_ports {gpio_header[4]}]
set_property PACKAGE_PIN B18 [get_ports {gpio_header[5]}]
set_property PACKAGE_PIN A18 [get_ports {gpio_header[6]}]
set_property PACKAGE_PIN K16 [get_ports {gpio_header[7]}]
# GPIO 8-11: BTN0-BTN3.
set_property PACKAGE_PIN D9 [get_ports {btn[0]}]
set_property PACKAGE_PIN C9 [get_ports {btn[1]}]
set_property PACKAGE_PIN B9 [get_ports {btn[2]}]
set_property PACKAGE_PIN B8 [get_ports {btn[3]}]
# GPIO 12-15: SW0-SW3.
set_property PACKAGE_PIN A8 [get_ports {sw[0]}]
set_property PACKAGE_PIN C11 [get_ports {sw[1]}]
set_property PACKAGE_PIN C10 [get_ports {sw[2]}]
set_property PACKAGE_PIN A10 [get_ports {sw[3]}]
# GPIO 16-19: green part of the RGB LEDs LD0-LD3.
set_property PACKAGE_PIN F6 [get_ports {rgb_led_g[0]}]
set_property PACKAGE_PIN J4 [get_ports {rgb_led_g[1]}]
set_property PACKAGE_PIN J2 [get_ports {rgb_led_g[2]}]
set_property PACKAGE_PIN H6 [get_ports {rgb_led_g[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {gpio_header[*] btn[*] sw[*] rgb_led_g[*]}]
set_property PULLTYPE PULLDOWN [get_ports {gpio_header[*]}]
set_false_path -from [get_ports {gpio_header[*] btn[*] sw[*]}]
set_false_path -to [get_ports {gpio_header[*] rgb_led_g[*]}]

# SPI. Pmod JB pins 1-4, in the order of the Pmod SPI interface.
set_property PACKAGE_PIN E15 [get_ports spi_cs]
set_property PACKAGE_PIN E16 [get_ports spi_mosi]
set_property PACKAGE_PIN D15 [get_ports spi_miso]
set_property PACKAGE_PIN C15 [get_ports spi_sck]
set_property IOSTANDARD LVCMOS33 [get_ports {spi_cs spi_mosi spi_miso spi_sck}]
set_property PULLTYPE PULLUP [get_ports spi_miso]
# The device's answer has to be back within half an SCK period: 40 ns at the
# highest speed, SoC clock / 2. The FPGA uses at most 15 ns of it on the way out
# and 10 ns on the way in, which leaves 15 ns for the device and the wires.
# -datapath_only leaves out the clock delay, which both ways have in common.
set_max_delay -datapath_only 15.000 \
  -from [get_clocks -include_generated_clocks sys_clk_pin] \
  -to   [get_ports {spi_cs spi_mosi spi_sck}]
set_max_delay -datapath_only 10.000 -from [get_ports spi_miso]

# I2C. Header J3, marked SCL and SDA. The pull-ups on the board connect to
# two FPGA pins, which the wrapper drives high. The controller synchronizes its
# inputs, and the bus is slow, so the ports have no timing requirement.
set_property PACKAGE_PIN L18 [get_ports i2c_scl]
set_property PACKAGE_PIN M18 [get_ports i2c_sda]
set_property PACKAGE_PIN A14 [get_ports i2c_scl_pup]
set_property PACKAGE_PIN A13 [get_ports i2c_sda_pup]
set_property IOSTANDARD LVCMOS33 [get_ports {i2c_scl i2c_sda i2c_scl_pup i2c_sda_pup}]
set_false_path -from [get_ports {i2c_scl i2c_sda}]
set_false_path -to [get_ports {i2c_scl i2c_sda i2c_scl_pup i2c_sda_pup}]

# PWM. The outputs come from flip-flops, and nothing samples them with the SoC
# clock, so the ports have no timing requirement. A pin is only driven while its
# timer is in PWM mode; until then the pull-down keeps it low.
# PWM 0-3: Pmod JC pins 1-4.
set_property PACKAGE_PIN U12 [get_ports {pwm_header[0]}]
set_property PACKAGE_PIN V12 [get_ports {pwm_header[1]}]
set_property PACKAGE_PIN V10 [get_ports {pwm_header[2]}]
set_property PACKAGE_PIN V11 [get_ports {pwm_header[3]}]
# PWM 0, 2 and 3 on the RGB LEDs: red and blue part of LD0, red part of LD1. PWM 1
# shares the green part of LD0 with GPIO 16.
set_property PACKAGE_PIN G6 [get_ports {rgb_led_r[0]}]
set_property PACKAGE_PIN G3 [get_ports {rgb_led_r[1]}]
set_property PACKAGE_PIN E1 [get_ports rgb_led_b]
set_property IOSTANDARD LVCMOS33 [get_ports {pwm_header[*] rgb_led_r[*] rgb_led_b}]
set_property PULLTYPE PULLDOWN [get_ports {pwm_header[*]}]
set_false_path -to [get_ports {pwm_header[*] rgb_led_r[*] rgb_led_b}]

# USB-UART bridge. uart_rxd_out is the FPGA TX; uart_txd_in is the FPGA RX.
set_property PACKAGE_PIN D10 [get_ports uart_tx]
set_property PACKAGE_PIN A9 [get_ports uart_rx]
set_property IOSTANDARD LVCMOS33 [get_ports uart_tx]
set_property IOSTANDARD LVCMOS33 [get_ports uart_rx]

# External JTAG on Pmod JD (Arty uses Olimex ARM-USB-TINY; see docs/source/jtag_wiring.rst):
#   JD1=D4 -> jtag_tck   JD2=D3 -> jtag_tms
#   JD3=F4 -> jtag_tdo   JD4=F3 -> jtag_tdi   JD7=E2 -> jtag_trst_n
# Connect the probe GND to a Pmod JD GND pin (5/11) and the probe reference
# voltage to 3V3 (6/12).
set_property PACKAGE_PIN D4 [get_ports jtag_tck]
set_property PACKAGE_PIN D3 [get_ports jtag_tms]
set_property PACKAGE_PIN F4 [get_ports jtag_tdo]
set_property PACKAGE_PIN F3 [get_ports jtag_tdi]
set_property PACKAGE_PIN E2 [get_ports jtag_trst_n]
set_property IOSTANDARD LVCMOS33 [get_ports {jtag_tck jtag_tms jtag_trst_n jtag_tdi jtag_tdo}]
set_property PULLTYPE PULLUP [get_ports {jtag_tms jtag_trst_n}]

create_clock -period 100.000 -name jtag_tck_pin [get_ports jtag_tck]
# TCK is asynchronous to the SoC clock. The crossing is riscv-dbg's DMI
# handshake (dmi_cdc, common_cells cdc_2phase_clearable), which needs its
# request, acknowledge and data paths bounded by the shorter of the two clock
# periods: the 40 ns SoC clock. -datapath_only leaves clock skew out of the
# check, as befits an asynchronous pair, but still bounds the paths, which
# set_clock_groups -asynchronous would not.
set_max_delay -datapath_only 40.000 \
  -from [get_clocks jtag_tck_pin] \
  -to   [get_clocks -include_generated_clocks sys_clk_pin]
set_max_delay -datapath_only 40.000 \
  -from [get_clocks -include_generated_clocks sys_clk_pin] \
  -to   [get_clocks jtag_tck_pin]

set_max_delay -to   [get_ports {jtag_tdo}] 20
set_max_delay -from [get_ports {jtag_tms}] 20
set_max_delay -from [get_ports {jtag_tdi}] 20
# TRST is an asynchronous reset by the JTAG standard.
set_false_path -from [get_ports {jtag_trst_n}]

set_property CLOCK_BUFFER_TYPE NONE [get_ports jtag_tck]
