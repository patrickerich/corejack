/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Zephyr GPIO driver for the CoreJack GPIO (rtl/platform/soc_gpio.sv, registers
 * in rdl/platform/gpio.rdl).
 *
 * An output can always be read back. The hardware has no open-drain or
 * open-source outputs and no pull resistors that software can change. Pins that
 * a board wrapper connects as inputs only, such as buttons, accept an output
 * configuration but do not drive anything.
 */

#define DT_DRV_COMPAT corejack_gpio

#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/gpio/gpio_utils.h>
#include <zephyr/irq.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/spinlock.h>
#include <zephyr/sys/sys_io.h>
#include <zephyr/sys/util.h>

#include "corejack_regs.h"

LOG_MODULE_REGISTER(gpio_corejack, CONFIG_GPIO_LOG_LEVEL);

struct gpio_corejack_config {
	/* First member: the GPIO API reads it through dev->config. */
	struct gpio_driver_config common;
	uintptr_t base;
	uint32_t ngpios;
	/* NULL if the GPIO interrupt does not reach the core. */
	void (*irq_configure)(void);
};

struct gpio_corejack_data {
	/* First member: the GPIO API reads it through dev->data. */
	struct gpio_driver_data common;
	sys_slist_t callbacks;
	/* Held for every read-modify-write of a register. */
	struct k_spinlock lock;
};

static inline uint32_t gpio_corejack_read(const struct device *dev, uint32_t reg)
{
	const struct gpio_corejack_config *cfg = dev->config;

	return sys_read32(cfg->base + reg);
}

static inline void gpio_corejack_write(const struct device *dev, uint32_t reg, uint32_t value)
{
	const struct gpio_corejack_config *cfg = dev->config;

	sys_write32(value, cfg->base + reg);
}

/* Set or clear one pin's bit in a register. Call with the lock held. */
static void gpio_corejack_write_pin(const struct device *dev, uint32_t reg, gpio_pin_t pin,
				    bool set)
{
	uint32_t value = gpio_corejack_read(dev, reg);

	WRITE_BIT(value, pin, set);
	gpio_corejack_write(dev, reg, value);
}

static int gpio_corejack_pin_configure(const struct device *dev, gpio_pin_t pin,
				       gpio_flags_t flags)
{
	struct gpio_corejack_data *data = dev->data;
	k_spinlock_key_t key;

	if ((flags & (GPIO_SINGLE_ENDED | GPIO_PULL_UP | GPIO_PULL_DOWN)) != 0U) {
		return -ENOTSUP;
	}

	/* The level first, so that the pin never drives the wrong one. */
	if ((flags & GPIO_OUTPUT_INIT_HIGH) != 0U) {
		gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_SET_OFFSET, BIT(pin));
	} else if ((flags & GPIO_OUTPUT_INIT_LOW) != 0U) {
		gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_CLEAR_OFFSET, BIT(pin));
	}

	key = k_spin_lock(&data->lock);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_OUT_ENABLE_OFFSET, pin,
				(flags & GPIO_OUTPUT) != 0U);
	k_spin_unlock(&data->lock, key);
	return 0;
}

static int gpio_corejack_port_get_raw(const struct device *dev, gpio_port_value_t *value)
{
	*value = gpio_corejack_read(dev, COREJACK_GPIO_DATA_IN_OFFSET);
	return 0;
}

static int gpio_corejack_port_set_masked_raw(const struct device *dev, gpio_port_pins_t mask,
					     gpio_port_value_t value)
{
	struct gpio_corejack_data *data = dev->data;
	k_spinlock_key_t key = k_spin_lock(&data->lock);
	uint32_t out = gpio_corejack_read(dev, COREJACK_GPIO_DATA_OUT_OFFSET);

	/* One write, so that all pins change together. */
	gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_OFFSET, (out & ~mask) | (value & mask));
	k_spin_unlock(&data->lock, key);
	return 0;
}

/* The set and clear registers change single pins without the lock. That cannot
 * disturb a read-modify-write of DATA_OUT: CoreJack has one core, and the lock
 * masks its interrupts. */
static int gpio_corejack_port_set_bits_raw(const struct device *dev, gpio_port_pins_t pins)
{
	gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_SET_OFFSET, pins);
	return 0;
}

static int gpio_corejack_port_clear_bits_raw(const struct device *dev, gpio_port_pins_t pins)
{
	gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_CLEAR_OFFSET, pins);
	return 0;
}

static int gpio_corejack_port_toggle_bits(const struct device *dev, gpio_port_pins_t pins)
{
	struct gpio_corejack_data *data = dev->data;
	k_spinlock_key_t key = k_spin_lock(&data->lock);
	uint32_t out = gpio_corejack_read(dev, COREJACK_GPIO_DATA_OUT_OFFSET);

	gpio_corejack_write(dev, COREJACK_GPIO_DATA_OUT_OFFSET, out ^ pins);
	k_spin_unlock(&data->lock, key);
	return 0;
}

static int gpio_corejack_pin_interrupt_configure(const struct device *dev, gpio_pin_t pin,
						 enum gpio_int_mode mode, enum gpio_int_trig trig)
{
	const struct gpio_corejack_config *cfg = dev->config;
	struct gpio_corejack_data *data = dev->data;
	bool edge = mode == GPIO_INT_MODE_EDGE;
	bool level = mode == GPIO_INT_MODE_LEVEL;
	bool low = (trig & GPIO_INT_TRIG_LOW) != 0;
	bool high = (trig & GPIO_INT_TRIG_HIGH) != 0;
	k_spinlock_key_t key;

	if (!edge && !level && mode != GPIO_INT_MODE_DISABLED) {
		return -ENOTSUP;
	}
	if ((edge || level) && (cfg->irq_configure == NULL || (trig & GPIO_INT_TRIG_WAKE) != 0)) {
		return -ENOTSUP;
	}

	key = k_spin_lock(&data->lock);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_ENABLE_OFFSET, pin, false);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_RISE_OFFSET, pin, edge && high);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_FALL_OFFSET, pin, edge && low);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_HIGH_OFFSET, pin, level && high);
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_LOW_OFFSET, pin, level && low);
	/* Forget events from before this call. An active level sets its flag again. */
	gpio_corejack_write(dev, COREJACK_GPIO_INTR_STATE_OFFSET, BIT(pin));
	gpio_corejack_write_pin(dev, COREJACK_GPIO_INTR_ENABLE_OFFSET, pin, edge || level);
	k_spin_unlock(&data->lock, key);
	return 0;
}

static int gpio_corejack_manage_callback(const struct device *dev, struct gpio_callback *callback,
					 bool set)
{
	struct gpio_corejack_data *data = dev->data;

	return gpio_manage_callback(&data->callbacks, callback, set);
}

static uint32_t gpio_corejack_get_pending_int(const struct device *dev)
{
	return gpio_corejack_read(dev, COREJACK_GPIO_INTR_STATE_OFFSET) &
	       gpio_corejack_read(dev, COREJACK_GPIO_INTR_ENABLE_OFFSET);
}

static __maybe_unused void gpio_corejack_isr(const struct device *dev)
{
	struct gpio_corejack_data *data = dev->data;
	uint32_t pending = gpio_corejack_get_pending_int(dev);
	uint32_t level;

	/* Clear before the callbacks: an edge that comes while they run sets the
	 * flag again and is handled by the next interrupt. */
	gpio_corejack_write(dev, COREJACK_GPIO_INTR_STATE_OFFSET, pending);
	gpio_fire_callbacks(&data->callbacks, dev, pending);

	/* A level that was still active has set its flag again. If a callback has
	 * removed the level, the flag must go too, or it causes one more interrupt.
	 * Read the triggers here, because a callback may have changed them. */
	level = gpio_corejack_read(dev, COREJACK_GPIO_INTR_HIGH_OFFSET) |
		gpio_corejack_read(dev, COREJACK_GPIO_INTR_LOW_OFFSET);
	gpio_corejack_write(dev, COREJACK_GPIO_INTR_STATE_OFFSET, pending & level);
}

static int gpio_corejack_init(const struct device *dev)
{
	const struct gpio_corejack_config *cfg = dev->config;
	uint32_t count = gpio_corejack_read(dev, COREJACK_GPIO_NUM_PINS_OFFSET);

	if (count != cfg->ngpios) {
		LOG_ERR("the bitstream has %u pins, the devicetree %u", count, cfg->ngpios);
		return -ENODEV;
	}

	/* A program that ran before this one may have left interrupts enabled. */
	gpio_corejack_write(dev, COREJACK_GPIO_INTR_ENABLE_OFFSET, 0U);
	if (cfg->irq_configure != NULL) {
		cfg->irq_configure();
	}
	return 0;
}

static DEVICE_API(gpio, gpio_corejack_api) = {
	.pin_configure = gpio_corejack_pin_configure,
	.port_get_raw = gpio_corejack_port_get_raw,
	.port_set_masked_raw = gpio_corejack_port_set_masked_raw,
	.port_set_bits_raw = gpio_corejack_port_set_bits_raw,
	.port_clear_bits_raw = gpio_corejack_port_clear_bits_raw,
	.port_toggle_bits = gpio_corejack_port_toggle_bits,
	.pin_interrupt_configure = gpio_corejack_pin_interrupt_configure,
	.manage_callback = gpio_corejack_manage_callback,
	.get_pending_int = gpio_corejack_get_pending_int,
};

#define GPIO_COREJACK_IRQ_CONFIGURE(inst)                                                          \
	static void gpio_corejack_irq_configure_##inst(void)                                       \
	{                                                                                          \
		IRQ_CONNECT(DT_INST_IRQN(inst), DT_INST_IRQ(inst, priority), gpio_corejack_isr,    \
			    DEVICE_DT_INST_GET(inst), 0);                                          \
		irq_enable(DT_INST_IRQN(inst));                                                    \
	}

#define GPIO_COREJACK_INIT(inst)                                                                   \
	IF_ENABLED(DT_INST_IRQ_HAS_IDX(inst, 0), (GPIO_COREJACK_IRQ_CONFIGURE(inst)))              \
	static const struct gpio_corejack_config gpio_corejack_config_##inst = {                   \
		.common = GPIO_COMMON_CONFIG_FROM_DT_INST(inst),                                   \
		.base = DT_INST_REG_ADDR(inst),                                                    \
		.ngpios = DT_INST_PROP(inst, ngpios),                                              \
		.irq_configure = COND_CODE_1(DT_INST_IRQ_HAS_IDX(inst, 0),                         \
					     (gpio_corejack_irq_configure_##inst), (NULL)),        \
	};                                                                                         \
	static struct gpio_corejack_data gpio_corejack_data_##inst;                                \
	DEVICE_DT_INST_DEFINE(inst, gpio_corejack_init, NULL, &gpio_corejack_data_##inst,          \
			      &gpio_corejack_config_##inst, POST_KERNEL,                           \
			      CONFIG_GPIO_INIT_PRIORITY, &gpio_corejack_api);

DT_INST_FOREACH_STATUS_OKAY(GPIO_COREJACK_INIT)
