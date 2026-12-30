#include "i2c.h"

#include "platform.h"

#define CMD_START COREJACK_I2C_COMMAND_START_MASK
#define CMD_STOP  COREJACK_I2C_COMMAND_STOP_MASK
#define CMD_WRITE COREJACK_I2C_COMMAND_WRITE_MASK
#define CMD_READ  COREJACK_I2C_COMMAND_READ_MASK
#define CMD_NACK  COREJACK_I2C_COMMAND_NACK_MASK
#define CMD_CLEAR COREJACK_I2C_COMMAND_CLEAR_INTERRUPT_MASK

/* Reads of the status register. A command takes fewer than 3000 clock cycles at
 * 100 kHz, so this leaves a device plenty of time to stretch the clock. */
#define WAIT_LIMIT 100000u

/* Whether the last command sent a byte. Only then the NACK flag is about it. */
static volatile uint32_t byte_sent;

static uint32_t reg_read(uint32_t offset) {
  return *(volatile uint32_t *)(uintptr_t)(I2C0_BASE + offset);
}

static void reg_write(uint32_t offset, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)(I2C0_BASE + offset) = value;
}

void i2c_init(uint32_t frequency) {
  /* Rounded up, so that SCL is never too fast. */
  uint32_t prescale = (COREJACK_CORE_CLK_HZ + 5u * frequency - 1u) / (5u * frequency) - 1u;

  reg_write(COREJACK_I2C_CONTROL_OFFSET, 0u);
  reg_write(COREJACK_I2C_PRESCALE_LOW_OFFSET, prescale & 0xffu);
  reg_write(COREJACK_I2C_PRESCALE_HIGH_OFFSET, prescale >> 8);
  reg_write(COREJACK_I2C_COMMAND_OFFSET, CMD_CLEAR);
  reg_write(COREJACK_I2C_CONTROL_OFFSET, COREJACK_I2C_CONTROL_ENABLE_MASK);
}

void i2c_command(uint32_t command, uint8_t data) {
  byte_sent = command & CMD_WRITE;
  if (byte_sent != 0u) {
    reg_write(COREJACK_I2C_TXDATA_OFFSET, data);
  }
  reg_write(COREJACK_I2C_COMMAND_OFFSET, command | CMD_CLEAR);
}

i2c_result_t i2c_wait(void) {
  uint32_t control;
  uint32_t status;

  for (uint32_t i = 0u; i < WAIT_LIMIT; i++) {
    status = reg_read(COREJACK_I2C_STATUS_OFFSET);
    if ((status & COREJACK_I2C_STATUS_IN_PROGRESS_MASK) == 0u) {
      if ((status & COREJACK_I2C_STATUS_ARBITRATION_LOST_MASK) != 0u) {
        return I2C_LOST;
      }
      return byte_sent != 0u && (status & COREJACK_I2C_STATUS_NACK_MASK) != 0u ? I2C_NACK
                                                                              : I2C_OK;
    }
  }

  /* Disabling the controller ends the command and releases both lines. */
  control = reg_read(COREJACK_I2C_CONTROL_OFFSET);
  reg_write(COREJACK_I2C_CONTROL_OFFSET, 0u);
  reg_write(COREJACK_I2C_CONTROL_OFFSET, control);
  return I2C_TIMEOUT;
}

/* Send START and the address, followed by bytes to write. */
static i2c_result_t send(uint8_t addr, uint32_t read, const uint8_t *data, uint32_t len) {
  i2c_result_t result;

  i2c_command(CMD_START | CMD_WRITE, (uint8_t)((uint32_t)addr << 1 | read));
  result = i2c_wait();
  for (uint32_t i = 0u; i < len && result == I2C_OK; i++) {
    i2c_command(CMD_WRITE, data[i]);
    result = i2c_wait();
  }
  return result;
}

/* End a transfer with a STOP, unless the controller has already lost the bus.
 * Returns the first error. */
static i2c_result_t finish(i2c_result_t result) {
  i2c_result_t stop_result;

  if (result == I2C_LOST || result == I2C_TIMEOUT) {
    return result;
  }
  i2c_command(CMD_STOP, 0u);
  stop_result = i2c_wait();
  return result == I2C_OK ? stop_result : result;
}

i2c_result_t i2c_write(uint8_t addr, const uint8_t *data, uint32_t len) {
  return finish(send(addr, 0u, data, len));
}

i2c_result_t i2c_read(uint8_t addr, uint8_t *data, uint32_t len) {
  i2c_result_t result = send(addr, 1u, 0, 0u);

  for (uint32_t i = 0u; i < len && result == I2C_OK; i++) {
    /* NACK tells the device that this is the last byte. */
    i2c_command(i == len - 1u ? CMD_READ | CMD_NACK : CMD_READ, 0u);
    result = i2c_wait();
    data[i] = (uint8_t)reg_read(COREJACK_I2C_RXDATA_OFFSET);
  }
  return finish(result);
}

i2c_result_t i2c_write_read(uint8_t addr, const uint8_t *tx, uint32_t tx_len,
                            uint8_t *rx, uint32_t rx_len) {
  i2c_result_t result = send(addr, 0u, tx, tx_len);

  /* Without a STOP, the START of the read is a repeated one. */
  return result == I2C_OK ? i2c_read(addr, rx, rx_len) : finish(result);
}

void i2c_intr_enable(void) {
  reg_write(COREJACK_I2C_CONTROL_OFFSET, COREJACK_I2C_CONTROL_ENABLE_MASK |
                                             COREJACK_I2C_CONTROL_INTERRUPT_ENABLE_MASK);
}

void i2c_intr_disable(void) {
  reg_write(COREJACK_I2C_CONTROL_OFFSET, COREJACK_I2C_CONTROL_ENABLE_MASK);
}

void i2c_intr_clear(void) {
  reg_write(COREJACK_I2C_COMMAND_OFFSET, CMD_CLEAR);
}
