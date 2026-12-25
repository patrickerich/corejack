/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tests the CoreJack GPIO driver (sw/zephyr/drivers/gpio/gpio_corejack.c) where
 * Zephyr's own GPIO tests do not reach: all header pins at once, a callback
 * that removes the level that called it, and an edge during a callback. It
 * drives header pins 0-7 and reads them back, so nothing may be connected.
 */
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/kernel.h>
#include <zephyr/ztest.h>

#define HEADER_PINS 8
#define HEADER_MASK 0xffU
#define SETTLE_US   10

static const struct device *const gpio = DEVICE_DT_GET(DT_NODELABEL(gpio0));

static struct gpio_callback callback;
static volatile uint32_t calls;
static volatile uint32_t called_pins;

static void expect_pins(gpio_port_value_t expected)
{
	gpio_port_value_t value;

	k_busy_wait(SETTLE_US);
	zassert_ok(gpio_port_get_raw(gpio, &value));
	zassert_equal(value & HEADER_MASK, expected, "pins 0x%02x, expected 0x%02x",
		      value & HEADER_MASK, expected);
}

/* Enable an interrupt, or skip the test on a core without external interrupts. */
static void enable_interrupt(gpio_pin_t pin, gpio_flags_t flags)
{
	int ret = gpio_pin_interrupt_configure(gpio, pin, flags);

	if (ret == -ENOTSUP) {
		ztest_test_skip();
	}
	zassert_ok(ret);
}

static void add_callback(gpio_callback_handler_t handler)
{
	gpio_init_callback(&callback, handler, HEADER_MASK);
	zassert_ok(gpio_add_callback(gpio, &callback));
}

static void count_call(const struct device *dev, struct gpio_callback *cb, gpio_port_pins_t pins)
{
	calls++;
	called_pins = pins;
}

static void drive_low(const struct device *dev, struct gpio_callback *cb, gpio_port_pins_t pins)
{
	calls++;
	(void)gpio_port_clear_bits_raw(dev, pins);
	/* Let the pin change reach the interrupt logic before the callback ends. */
	k_busy_wait(SETTLE_US);
}

static void *setup(void)
{
	zassert_true(device_is_ready(gpio));
	return NULL;
}

static void before(void *fixture)
{
	for (gpio_pin_t pin = 0; pin < HEADER_PINS; pin++) {
		zassert_ok(gpio_pin_configure(gpio, pin, GPIO_INPUT | GPIO_OUTPUT_LOW));
	}
	k_busy_wait(SETTLE_US);
	calls = 0;
	called_pins = 0;
}

static void after(void *fixture)
{
	(void)gpio_remove_callback(gpio, &callback);
	for (gpio_pin_t pin = 0; pin < HEADER_PINS; pin++) {
		(void)gpio_pin_interrupt_configure(gpio, pin, GPIO_INT_DISABLE);
		(void)gpio_pin_configure(gpio, pin, GPIO_INPUT);
	}
}

ZTEST(gpio_header, test_port_operations)
{
	expect_pins(0x00);
	zassert_ok(gpio_port_set_masked_raw(gpio, HEADER_MASK, 0xa5));
	expect_pins(0xa5);
	zassert_ok(gpio_port_set_masked_raw(gpio, 0x0f, 0xfa));
	expect_pins(0xaa);
	zassert_ok(gpio_port_toggle_bits(gpio, 0x3c));
	expect_pins(0x96);
	zassert_ok(gpio_port_set_bits_raw(gpio, 0x01));
	zassert_ok(gpio_port_clear_bits_raw(gpio, 0x80));
	expect_pins(0x17);

	/* The FPGA pulls a header pin low once nothing drives it. */
	zassert_ok(gpio_pin_configure(gpio, 0, GPIO_INPUT));
	k_busy_wait(100);
	expect_pins(0x16);
}

ZTEST(gpio_header, test_each_pin_interrupts_alone)
{
	add_callback(count_call);
	for (gpio_pin_t pin = 0; pin < HEADER_PINS; pin++) {
		enable_interrupt(pin, GPIO_INT_EDGE_RISING);
	}

	for (gpio_pin_t pin = 0; pin < HEADER_PINS; pin++) {
		zassert_ok(gpio_pin_set_raw(gpio, pin, 1));
		k_busy_wait(SETTLE_US);
		zassert_equal(calls, pin + 1U, "pin %u: %u calls", pin, calls);
		zassert_equal(called_pins, BIT(pin), "pin %u: called for 0x%02x", pin, called_pins);
	}
}

/* A callback that removes the level is called once, not again for a flag that
 * was set while it ran. */
ZTEST(gpio_header, test_level_removed_by_callback)
{
	add_callback(drive_low);
	enable_interrupt(3, GPIO_INT_LEVEL_HIGH);
	zassert_ok(gpio_pin_set_raw(gpio, 3, 1));
	k_busy_wait(100);
	zassert_equal(calls, 1, "%u calls", calls);
	expect_pins(0x00);
}

/* The callback for the rising edge causes a falling edge, which must call it
 * again. */
ZTEST(gpio_header, test_edge_during_callback)
{
	add_callback(drive_low);
	enable_interrupt(5, GPIO_INT_EDGE_BOTH);
	zassert_ok(gpio_pin_set_raw(gpio, 5, 1));
	k_busy_wait(100);
	zassert_equal(calls, 2, "%u calls", calls);
}

/* An edge that was not handled before the interrupt was disabled is forgotten. */
ZTEST(gpio_header, test_old_edge_is_ignored)
{
	unsigned int key;

	add_callback(count_call);
	enable_interrupt(2, GPIO_INT_EDGE_RISING);

	key = irq_lock();
	(void)gpio_pin_set_raw(gpio, 2, 1);
	k_busy_wait(SETTLE_US);
	(void)gpio_pin_interrupt_configure(gpio, 2, GPIO_INT_DISABLE);
	irq_unlock(key);

	enable_interrupt(2, GPIO_INT_EDGE_RISING);
	k_busy_wait(100);
	zassert_equal(calls, 0, "%u calls", calls);
}

/* What the hardware cannot do is refused. */
ZTEST(gpio_header, test_unsupported_flags)
{
	zassert_equal(gpio_pin_configure(gpio, 0, GPIO_INPUT | GPIO_PULL_UP), -ENOTSUP);
	zassert_equal(gpio_pin_configure(gpio, 0, GPIO_INPUT | GPIO_PULL_DOWN), -ENOTSUP);
	zassert_equal(gpio_pin_configure(gpio, 0, GPIO_OUTPUT | GPIO_OPEN_DRAIN), -ENOTSUP);
}

ZTEST_SUITE(gpio_header, NULL, setup, before, after, NULL);
