#include "spi.h"

#define CSMODE_HOLD 2u
#define CSMODE_OFF  3u

static uint32_t reg_read(uint32_t offset) {
  return *(volatile uint32_t *)(uintptr_t)(SPI0_BASE + offset);
}

static void reg_write(uint32_t offset, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)(SPI0_BASE + offset) = value;
}

void spi_init(uint32_t divider, uint32_t mode) {
  reg_write(COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);
  reg_write(COREJACK_SPI_SCKDIV_OFFSET, divider);
  reg_write(COREJACK_SPI_SCKMODE_OFFSET, mode);
  reg_write(COREJACK_SPI_FMT_OFFSET, 8u << COREJACK_SPI_FMT_LEN_SHIFT);
}

void spi_select(uint32_t cs) {
  reg_write(COREJACK_SPI_CSID_OFFSET, cs);
  reg_write(COREJACK_SPI_CSMODE_OFFSET, CSMODE_HOLD);
}

void spi_release(void) {
  reg_write(COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);
}

int spi_try_send(uint8_t data) {
  if ((reg_read(COREJACK_SPI_TXDATA_OFFSET) & COREJACK_SPI_TXDATA_FULL_MASK) != 0u) {
    return 0;
  }
  reg_write(COREJACK_SPI_TXDATA_OFFSET, data);
  return 1;
}

int spi_try_receive(uint8_t *data) {
  uint32_t value = reg_read(COREJACK_SPI_RXDATA_OFFSET);

  if ((value & COREJACK_SPI_RXDATA_EMPTY_MASK) != 0u) {
    return 0;
  }
  *data = (uint8_t)(value & COREJACK_SPI_RXDATA_DATA_MASK);
  return 1;
}

void spi_transfer(const uint8_t *tx, uint8_t *rx, uint32_t len) {
  uint32_t sent = 0u;
  uint32_t received = 0u;

  while (received < len) {
    /* Never have more bytes under way than the receive FIFO can hold. */
    if (sent < len && sent - received < SPI_FIFO_DEPTH && spi_try_send(tx[sent])) {
      sent++;
    }
    if (spi_try_receive(&rx[received])) {
      received++;
    }
  }
}

void spi_receive_intr_enable(uint32_t level) {
  reg_write(COREJACK_SPI_RXMARK_OFFSET, level);
  reg_write(COREJACK_SPI_IE_OFFSET, COREJACK_SPI_IE_RXWM_MASK);
}

void spi_receive_intr_disable(void) {
  reg_write(COREJACK_SPI_IE_OFFSET, 0u);
}
