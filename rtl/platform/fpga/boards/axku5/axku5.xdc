# AXKU5 constraints for the CoreJack Ibex FPGA wrapper.

create_clock -period 5.000 -name sys_clk_pin [get_ports sys_clk_p]
set_property PACKAGE_PIN K22 [get_ports sys_clk_p]
set_property PACKAGE_PIN K23 [get_ports sys_clk_n]
set_property IOSTANDARD LVDS [get_ports sys_clk_p]
set_property IOSTANDARD LVDS [get_ports sys_clk_n]

set_property PACKAGE_PIN J14 [get_ports sys_rst_n]
set_property IOSTANDARD LVCMOS33 [get_ports sys_rst_n]
set_false_path -from [get_ports sys_rst_n]
set_property PULLTYPE PULLUP [get_ports sys_rst_n]
set_switching_activity -static_probability 1.0 -toggle_rate 0.0 [get_ports sys_rst_n]
# The reset input is board-static outside explicit button presses. Vivado's
# vectorless power analysis may still infer excessive reset assertion on
# high-fanout synchronized reset nets; this activity constraint records the
# board-level intent for power analysis.

set_property PACKAGE_PIN J12 [get_ports {led[0]}]
set_property PACKAGE_PIN H14 [get_ports {led[1]}]
set_property PACKAGE_PIN F13 [get_ports {led[2]}]
set_property PACKAGE_PIN H12 [get_ports {led[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {led[*]}]

# GPIO. The inputs are asynchronous and pass a synchronizer in soc_gpio, and
# nothing samples the outputs with the SoC clock, so the ports have no timing
# requirement. The pull-down makes an unconnected header pin read 0.
# GPIO 0-7: J8 pins 3-10.
set_property PACKAGE_PIN A10 [get_ports {gpio_header[0]}]
set_property PACKAGE_PIN B10 [get_ports {gpio_header[1]}]
set_property PACKAGE_PIN B11 [get_ports {gpio_header[2]}]
set_property PACKAGE_PIN C11 [get_ports {gpio_header[3]}]
set_property PACKAGE_PIN E10 [get_ports {gpio_header[4]}]
set_property PACKAGE_PIN E11 [get_ports {gpio_header[5]}]
set_property PACKAGE_PIN A9 [get_ports {gpio_header[6]}]
set_property PACKAGE_PIN B9 [get_ports {gpio_header[7]}]
# GPIO 8-10: KEY2-KEY4.
set_property PACKAGE_PIN J15 [get_ports {key[0]}]
set_property PACKAGE_PIN J13 [get_ports {key[1]}]
set_property PACKAGE_PIN H13 [get_ports {key[2]}]
set_property IOSTANDARD LVCMOS33 [get_ports {gpio_header[*] key[*]}]
set_property PULLTYPE PULLDOWN [get_ports {gpio_header[*]}]
set_false_path -from [get_ports {gpio_header[*] key[*]}]
set_false_path -to [get_ports {gpio_header[*]}]

# SPI. J8 pins 11 (CS), 12 (SCK), 13 (MOSI) and 14 (MISO).
set_property PACKAGE_PIN D10 [get_ports spi_cs]
set_property PACKAGE_PIN C9 [get_ports spi_mosi]
set_property PACKAGE_PIN D9 [get_ports spi_miso]
set_property PACKAGE_PIN D11 [get_ports spi_sck]
set_property IOSTANDARD LVCMOS33 [get_ports {spi_cs spi_mosi spi_miso spi_sck}]
set_property PULLTYPE PULLUP [get_ports spi_miso]
# Micro SD slot J4, as SPI chip select 1.
set_property PACKAGE_PIN AF14 [get_ports sd_cs]
set_property PACKAGE_PIN Y13 [get_ports sd_sck]
set_property PACKAGE_PIN AA13 [get_ports sd_mosi]
set_property PACKAGE_PIN W13 [get_ports sd_miso]
set_property IOSTANDARD LVCMOS33 [get_ports {sd_cs sd_mosi sd_miso sd_sck}]
set_property PULLTYPE PULLUP [get_ports sd_miso]
# The device's answer has to be back within half an SCK period: 40 ns at the
# highest speed, SoC clock / 2. The FPGA uses at most 15 ns of it on the way out
# and 10 ns on the way in, which leaves 15 ns for the device and the wires.
# -datapath_only leaves out the clock delay, which both ways have in common.
set_max_delay -datapath_only 15.000 \
  -from [get_clocks -include_generated_clocks sys_clk_pin] \
  -to   [get_ports {spi_cs spi_mosi spi_sck sd_cs sd_mosi sd_sck}]
set_max_delay -datapath_only 10.000 -from [get_ports {spi_miso sd_miso}]

# I2C. The controller synchronizes its inputs, and the bus is slow, so the ports
# have no timing requirement. The weak pull-ups keep an unconnected pair high.
# 0: J8 pins 15 (SCL) and 16 (SDA).
set_property PACKAGE_PIN F9 [get_ports {i2c_scl[0]}]
set_property PACKAGE_PIN F10 [get_ports {i2c_sda[0]}]
# 1: EEPROM and real-time clock, shared with the camera connector.
set_property PACKAGE_PIN AB14 [get_ports {i2c_scl[1]}]
set_property PACKAGE_PIN AA14 [get_ports {i2c_sda[1]}]
# 2: temperature sensor.
set_property PACKAGE_PIN Y15 [get_ports {i2c_scl[2]}]
set_property PACKAGE_PIN AA15 [get_ports {i2c_sda[2]}]
set_property IOSTANDARD LVCMOS33 [get_ports {i2c_scl[*] i2c_sda[*]}]
set_property PULLTYPE PULLUP [get_ports {i2c_scl[*] i2c_sda[*]}]
set_false_path -from [get_ports {i2c_scl[*] i2c_sda[*]}]
set_false_path -to [get_ports {i2c_scl[*] i2c_sda[*]}]

# PWM. The outputs come from flip-flops, and nothing samples them with the SoC
# clock, so the ports have no timing requirement. A pin is only driven while its
# timer is in PWM mode; until then the pull-down keeps it low.
# PWM 0-3: J8 pins 17-20.
set_property PACKAGE_PIN G9 [get_ports {pwm_header[0]}]
set_property PACKAGE_PIN G10 [get_ports {pwm_header[1]}]
set_property PACKAGE_PIN H9 [get_ports {pwm_header[2]}]
set_property PACKAGE_PIN J9 [get_ports {pwm_header[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {pwm_header[*]}]
set_property PULLTYPE PULLDOWN [get_ports {pwm_header[*]}]
set_false_path -to [get_ports {pwm_header[*]}]

set_property PACKAGE_PIN AD15 [get_ports uart_tx]
set_property PACKAGE_PIN AE15 [get_ports uart_rx]
set_property IOSTANDARD LVCMOS33 [get_ports uart_tx]
set_property IOSTANDARD LVCMOS33 [get_ports uart_rx]

set_property PACKAGE_PIN A13 [get_ports jtag_tck]
set_property PACKAGE_PIN G12 [get_ports jtag_tms]
set_property PACKAGE_PIN E13 [get_ports jtag_tdi]
set_property PACKAGE_PIN D14 [get_ports jtag_tdo]
set_property PACKAGE_PIN C12 [get_ports jtag_trst_n]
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
