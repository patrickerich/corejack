#ifndef COREJACK_UART_H_
#define COREJACK_UART_H_

#include <stdint.h>

#include "corejack_regs.h"

#define UART0_BASE COREJACK_UART_BASE_ADDR

void uart_init(uintptr_t uart_base, uint32_t core_clk_hz, uint32_t baud);
void uart_putc(uintptr_t uart_base, char c);
void uart_puts(uintptr_t uart_base, const char *str);

#endif
