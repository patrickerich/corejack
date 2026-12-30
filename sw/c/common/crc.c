#include "crc.h"

#define INTR_MASK (COREJACK_CRC_INTR_STATE_DONE_MASK | COREJACK_CRC_INTR_STATE_ERROR_MASK)

static uint32_t reg_read(uint32_t offset) {
  return *(volatile uint32_t *)(uintptr_t)(CRC0_BASE + offset);
}

static void reg_write(uint32_t offset, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)(CRC0_BASE + offset) = value;
}

int crc_start(uint32_t crc, uintptr_t src, uint32_t len) {
#if UINTPTR_MAX > UINT32_MAX
  /* The register holds 32 bits. Never alias an RV64 pointer. */
  if (src > UINT32_MAX) {
    return -1;
  }
#endif
  reg_write(COREJACK_CRC_INTR_STATE_OFFSET, INTR_MASK);
  reg_write(COREJACK_CRC_CRC_OFFSET, crc);
  reg_write(COREJACK_CRC_SRC_OFFSET, (uint32_t)src);
  reg_write(COREJACK_CRC_LENGTH_OFFSET, len);
  /* The accelerator has its own path to the RAM. Make sure that the buffer is
   * there before it starts. */
  __asm__ volatile("fence" : : : "memory");
  reg_write(COREJACK_CRC_CTRL_OFFSET, COREJACK_CRC_CTRL_START_MASK);
  return 0;
}

int crc_wait(uint32_t *crc) {
  uint32_t state;

  do {
    state = reg_read(COREJACK_CRC_INTR_STATE_OFFSET) & INTR_MASK;
  } while (state == 0u);

  if ((state & COREJACK_CRC_INTR_STATE_ERROR_MASK) != 0u) {
    return -1;
  }
  *crc = reg_read(COREJACK_CRC_CRC_OFFSET);
  return 0;
}

void crc_intr_enable(void) {
  reg_write(COREJACK_CRC_INTR_ENABLE_OFFSET, INTR_MASK);
}

void crc_intr_disable(void) {
  reg_write(COREJACK_CRC_INTR_ENABLE_OFFSET, 0u);
}
