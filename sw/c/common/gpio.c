#include "gpio.h"

static inline uint32_t reg_read(uint32_t offset) {
  return *(volatile uint32_t *)(uintptr_t)(GPIO0_BASE + offset);
}

static inline void reg_write(uint32_t offset, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)(GPIO0_BASE + offset) = value;
}

/* Read-modify-write: make the bits in mask equal to those in value. */
static void reg_update(uint32_t offset, uint32_t mask, uint32_t value) {
  reg_write(offset, (reg_read(offset) & ~mask) | (value & mask));
}

uint32_t gpio_num_pins(void) {
  return reg_read(COREJACK_GPIO_NUM_PINS_OFFSET);
}

void gpio_output_enable(uint32_t pins) {
  reg_update(COREJACK_GPIO_OUT_ENABLE_OFFSET, pins, pins);
}

void gpio_output_disable(uint32_t pins) {
  reg_update(COREJACK_GPIO_OUT_ENABLE_OFFSET, pins, 0u);
}

void gpio_set(uint32_t pins) {
  reg_write(COREJACK_GPIO_DATA_OUT_SET_OFFSET, pins);
}

void gpio_clear(uint32_t pins) {
  reg_write(COREJACK_GPIO_DATA_OUT_CLEAR_OFFSET, pins);
}

uint32_t gpio_read(void) {
  return reg_read(COREJACK_GPIO_DATA_IN_OFFSET);
}

void gpio_set_trigger(uint32_t pins, uint32_t triggers) {
  reg_update(COREJACK_GPIO_INTR_RISE_OFFSET, pins,
             (triggers & GPIO_TRIGGER_RISE) != 0u ? pins : 0u);
  reg_update(COREJACK_GPIO_INTR_FALL_OFFSET, pins,
             (triggers & GPIO_TRIGGER_FALL) != 0u ? pins : 0u);
  reg_update(COREJACK_GPIO_INTR_HIGH_OFFSET, pins,
             (triggers & GPIO_TRIGGER_HIGH) != 0u ? pins : 0u);
  reg_update(COREJACK_GPIO_INTR_LOW_OFFSET, pins,
             (triggers & GPIO_TRIGGER_LOW) != 0u ? pins : 0u);
}

void gpio_intr_enable(uint32_t pins) {
  reg_update(COREJACK_GPIO_INTR_ENABLE_OFFSET, pins, pins);
}

void gpio_intr_disable(uint32_t pins) {
  reg_update(COREJACK_GPIO_INTR_ENABLE_OFFSET, pins, 0u);
}

uint32_t gpio_intr_pending(void) {
  return reg_read(COREJACK_GPIO_INTR_STATE_OFFSET);
}

void gpio_intr_clear(uint32_t pins) {
  reg_write(COREJACK_GPIO_INTR_STATE_OFFSET, pins);
}
