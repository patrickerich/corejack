#ifndef COREJACK_DMA_H_
#define COREJACK_DMA_H_

#include <stdint.h>

#include "corejack_regs.h"

/* iDMA system DMA (rtl/platform/soc_idma.sv): PULP iDMA behind the
 * idma_reg32_3d register frontend. Register window declared in soc_top
 * (DmaBaseAddr). */
#define DMA0_BASE COREJACK_IDMA_BASE_ADDR

#define DMA_INVALID_ID 0u

/* Start a nonempty copy of len bytes from src to dst in SRAM. Returns a
 * transfer id or DMA_INVALID_ID on rejection (no completion interrupt). */
uint32_t dma_memcpy_start(uintptr_t dst, uintptr_t src, uint32_t len);

/* Wait for transfer_id to retire. Returns -1 for an invalid id or a sticky
 * queue error, otherwise 0. Check and clear errors before retrying. */
int dma_wait(uint32_t transfer_id);

/* Copy len bytes from src to dst and return the result of dma_wait. */
int dma_memcpy(uintptr_t dst, uintptr_t src, uint32_t len);

/* Return 1 if any hardware error has occurred since the last clear, else 0. */
uint32_t dma_error_pending(void);

/* Clear the sticky error flag without acknowledging a completion. */
void dma_error_clear(void);

/* Completion-interrupt helpers (PLIC source 2). Interrupt handlers must
 * acknowledge here before completing the claim at the PLIC, or the still-high
 * level pends again immediately. */
uint32_t dma_irq_pending(void);
void dma_irq_ack(void);

#endif
