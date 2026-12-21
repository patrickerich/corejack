#include "dma.h"

static inline void mmio_write32(uintptr_t addr, uint32_t value) {
  *(volatile uint32_t *)addr = value;
}

static inline uint32_t mmio_read32(uintptr_t addr) {
  return *(volatile uint32_t *)addr;
}

uint32_t dma_memcpy_start(uintptr_t dst, uintptr_t src, uint32_t len) {
#if UINTPTR_MAX > UINT32_MAX
  /* The frontend has only low address registers. Never alias an RV64 pointer. */
  if (dst > UINT32_MAX || src > UINT32_MAX) {
    return DMA_INVALID_ID;
  }
#endif
  mmio_write32(DMA0_BASE + COREJACK_IDMA_DST_ADDR_LOW_OFFSET, (uint32_t)dst);
  mmio_write32(DMA0_BASE + COREJACK_IDMA_SRC_ADDR_LOW_OFFSET, (uint32_t)src);
  mmio_write32(DMA0_BASE + COREJACK_IDMA_LENGTH_LOW_OFFSET, len);
  /* CONF = 0: 1D transfer, AXI source and destination protocol. */
  mmio_write32(DMA0_BASE + COREJACK_IDMA_CONF_OFFSET, 0u);
  /* Reading NEXT_ID launches the transfer and returns its id. */
  return mmio_read32(DMA0_BASE + COREJACK_IDMA_NEXT_ID_OFFSET(0));
}

int dma_wait(uint32_t transfer_id) {
  if (transfer_id == DMA_INVALID_ID) {
    return -1;
  }
  /* Compare the signed difference to handle 32-bit transfer id wrap. */
  while ((int32_t)(mmio_read32(DMA0_BASE + COREJACK_IDMA_DONE_ID_OFFSET(0)) -
                   transfer_id) < 0) {
  }
  /* The DMA wrote memory behind the core's back; force the compiler to
   * reload any buffered values. */
  __asm__ volatile("" ::: "memory");
  return dma_error_pending() != 0u ? -1 : 0;
}

int dma_memcpy(uintptr_t dst, uintptr_t src, uint32_t len) {
  return dma_wait(dma_memcpy_start(dst, src, len));
}

uint32_t dma_error_pending(void) {
  return (mmio_read32(DMA0_BASE + COREJACK_IDMA_IRQ_STATUS_OFFSET) &
          COREJACK_IDMA_IRQ_STATUS_ERROR_MASK) != 0u ? 1u : 0u;
}

void dma_error_clear(void) {
  mmio_write32(DMA0_BASE + COREJACK_IDMA_IRQ_STATUS_OFFSET,
               COREJACK_IDMA_IRQ_STATUS_ERROR_MASK);
}

uint32_t dma_irq_pending(void) {
  return mmio_read32(DMA0_BASE + COREJACK_IDMA_IRQ_STATUS_OFFSET) &
         COREJACK_IDMA_IRQ_STATUS_DONE_MASK;
}

void dma_irq_ack(void) {
  mmio_write32(DMA0_BASE + COREJACK_IDMA_IRQ_STATUS_OFFSET,
               COREJACK_IDMA_IRQ_STATUS_DONE_MASK);
}
