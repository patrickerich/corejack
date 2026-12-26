#ifndef COREJACK_SPI_H_
#define COREJACK_SPI_H_

#include <stdint.h>

#include "corejack_regs.h"

#define SPI0_BASE COREJACK_SPI_BASE_ADDR

/* Frames that each of the two FIFOs holds. */
#define SPI_FIFO_DEPTH 8u

/* Set the speed and the SPI mode, for 8-bit frames with the most significant
 * bit first. No chip select is asserted afterwards.
 *   divider: SCK frequency = core clock / (2 * (divider + 1)), 0 to 4095
 *   mode:    SPI mode 0 to 3 (clock polarity * 2 + clock phase) */
void spi_init(uint32_t divider, uint32_t mode);

/* Assert a chip select with the next transfer and keep it asserted, until
 * spi_release or the selection of another one. */
void spi_select(uint32_t cs);
void spi_release(void);

/* Send len bytes and store the bytes that arrive meanwhile. Returns when the
 * last one has arrived. tx and rx may be the same buffer. */
void spi_transfer(const uint8_t *tx, uint8_t *rx, uint32_t len);

/* Add a byte to the transmit FIFO. Returns 0 if it is full. */
int spi_try_send(uint8_t data);

/* Take a byte from the receive FIFO. Returns 0 if it is empty. */
int spi_try_receive(uint8_t *data);

/* Raise PLIC source PLIC_SRC_SPI0 while the receive FIFO holds more than level
 * bytes (0 to 7), or stop doing so. */
void spi_receive_intr_enable(uint32_t level);
void spi_receive_intr_disable(void);

#endif
