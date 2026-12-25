#ifndef COREJACK_GPIO_H_
#define COREJACK_GPIO_H_

#include <stdint.h>

#include "corejack_regs.h"

#define GPIO0_BASE COREJACK_GPIO_BASE_ADDR

/* The boards have 8 general-purpose header pins as pins 0-7, followed by their
 * buttons, switches and LEDs. Bit n of a pin mask is pin n. */
#define GPIO_HEADER_PINS 0xffu

/* Interrupt triggers, to be combined with |. */
#define GPIO_TRIGGER_NONE 0u
#define GPIO_TRIGGER_RISE (1u << 0)
#define GPIO_TRIGGER_FALL (1u << 1)
#define GPIO_TRIGGER_HIGH (1u << 2)
#define GPIO_TRIGGER_LOW  (1u << 3)

/* gpio_set, gpio_clear and gpio_intr_clear change only the given pins in a
 * single write, so interrupt handlers may call them at any time. The functions
 * marked "read-modify-write" must not be interrupted by a handler that uses
 * the same function. */

/* Return the number of pins, 1 to 32. Bits of other pins read 0. */
uint32_t gpio_num_pins(void);

/* Drive the given pins (read-modify-write). Set their level first. */
void gpio_output_enable(uint32_t pins);

/* Stop driving the given pins, which makes them inputs (read-modify-write). */
void gpio_output_disable(uint32_t pins);

/* Set the output level of the given pins high or low. */
void gpio_set(uint32_t pins);
void gpio_clear(uint32_t pins);

/* Return the level of every pin. A change takes two clock cycles to appear. */
uint32_t gpio_read(void);

/* Choose which events (GPIO_TRIGGER_*) set the interrupt flag of the given
 * pins, replacing their earlier choice (read-modify-write). */
void gpio_set_trigger(uint32_t pins, uint32_t triggers);

/* Let the flags of the given pins raise PLIC source PLIC_SRC_GPIO0, or stop
 * them from doing so (read-modify-write). */
void gpio_intr_enable(uint32_t pins);
void gpio_intr_disable(uint32_t pins);

/* Return the pins whose interrupt flag is set, enabled or not. */
uint32_t gpio_intr_pending(void);

/* Clear the interrupt flag of the given pins. A pin whose level trigger is
 * still active sets its flag again at once. */
void gpio_intr_clear(uint32_t pins);

#endif
