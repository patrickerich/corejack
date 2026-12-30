#ifndef COREJACK_I2C_H_
#define COREJACK_I2C_H_

#include <stdint.h>

#include "corejack_regs.h"

#define I2C0_BASE COREJACK_I2C_BASE_ADDR

typedef enum {
  I2C_OK = 0,
  I2C_NACK,     /* no device at the address, or it refused a byte */
  I2C_LOST,     /* another device disturbed the transfer */
  I2C_TIMEOUT,  /* a line stayed low; the controller has released the bus */
} i2c_result_t;

/* Set the highest SCL frequency, 100000 or 400000 Hz, and enable the
 * controller. */
void i2c_init(uint32_t frequency);

/* Transfer len bytes (at least 1) to or from the device at a 7-bit address and
 * return when the transfer has ended. */
i2c_result_t i2c_write(uint8_t addr, const uint8_t *data, uint32_t len);
i2c_result_t i2c_read(uint8_t addr, uint8_t *data, uint32_t len);

/* Write and then read in one transfer, with a repeated START in between. Most
 * devices take a register or memory address in this way. */
i2c_result_t i2c_write_read(uint8_t addr, const uint8_t *tx, uint32_t tx_len,
                            uint8_t *rx, uint32_t rx_len);

/* Start one command without waiting for its end. The bits are those of the
 * COMMAND register; data is sent if they include a write. This also clears the
 * interrupt flag. */
void i2c_command(uint32_t command, uint8_t data);

/* Wait for the end of a command. It leaves the bus as the command left it,
 * except after a timeout. */
i2c_result_t i2c_wait(void);

/* Raise PLIC source PLIC_SRC_I2C0 when a command has ended, or stop doing so. */
void i2c_intr_enable(void);
void i2c_intr_disable(void);

/* Clear the interrupt flag. */
void i2c_intr_clear(void);

#endif
