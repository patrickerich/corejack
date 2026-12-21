#include "uart.h"

/* The divisor latch replaces these two registers while LCR.DLAB is set. */
#define UART_DLL_OFFSET COREJACK_UART_THR_OFFSET
#define UART_DLM_OFFSET COREJACK_UART_IER_OFFSET

/* Eight data bits, no parity, one stop bit. */
#define UART_LCR_8N1 (3u << COREJACK_UART_LCR_WORD_LENGTH_SHIFT)
/* Enable the FIFOs and clear both. */
#define UART_FCR_ENABLE                                                        \
  (COREJACK_UART_FCR_FIFO_ENABLE_MASK | COREJACK_UART_FCR_RX_FIFO_RESET_MASK | \
   COREJACK_UART_FCR_TX_FIFO_RESET_MASK)

static inline void mmio_write8(uintptr_t addr, uint8_t value) {
  *(volatile uint8_t *)addr = value;
}

static inline uint8_t mmio_read8(uintptr_t addr) {
  return *(volatile uint8_t *)addr;
}

void uart_init(uintptr_t uart_base, uint32_t core_clk_hz, uint32_t baud) {
  uint32_t divisor;

  divisor = (core_clk_hz + (8u * baud)) / (16u * baud);

  mmio_write8(uart_base + COREJACK_UART_LCR_OFFSET, COREJACK_UART_LCR_DLAB_MASK);
  mmio_write8(uart_base + UART_DLL_OFFSET, (uint8_t)(divisor & 0xffu));
  mmio_write8(uart_base + UART_DLM_OFFSET, (uint8_t)((divisor >> 8) & 0xffu));
  mmio_write8(uart_base + COREJACK_UART_LCR_OFFSET, UART_LCR_8N1);
  mmio_write8(uart_base + COREJACK_UART_FCR_OFFSET, UART_FCR_ENABLE);
}

void uart_putc(uintptr_t uart_base, char c) {
  while ((mmio_read8(uart_base + COREJACK_UART_LSR_OFFSET) &
          COREJACK_UART_LSR_THR_EMPTY_MASK) == 0u) {
  }

  mmio_write8(uart_base + COREJACK_UART_THR_OFFSET, (uint8_t)c);
}

void uart_puts(uintptr_t uart_base, const char *str) {
  while (*str != '\0') {
    if (*str == '\n') {
      uart_putc(uart_base, '\r');
    }
    uart_putc(uart_base, *str++);
  }
}
