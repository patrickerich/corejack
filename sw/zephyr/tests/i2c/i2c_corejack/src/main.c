/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tests the CoreJack I2C driver with what is on the bus. A test without its device
 * is skipped.
 *
 * - AXKU5: the temperature sensor and the EEPROM. The EEPROM is only read.
 * - Simulation: a 16-byte memory in place of the EEPROM, which is also written.
 * - Arty A7-100T: no devices. With wires from SCL to GPIO 0 and from SDA to GPIO 1,
 *   the test holds the lines low like a device that hangs.
 */

#include <string.h>

#include <zephyr/drivers/eeprom.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/i2c.h>
#include <zephyr/drivers/sensor.h>
#include <zephyr/kernel.h>
#include <zephyr/ztest.h>

#define I2C_NODE    DT_NODELABEL(i2c0)
#define EEPROM_NODE DT_NODELABEL(eeprom0)
#define SENSOR_NODE DT_NODELABEL(temp0)

#define HAS_EEPROM DT_NODE_HAS_STATUS_OKAY(EEPROM_NODE)
#define HAS_SENSOR DT_NODE_HAS_STATUS_OKAY(SENSOR_NODE)
/* sw/zephyr/sim.overlay gives the memory of the simulation this size. */
#define IS_SIMULATION (DT_PROP_OR(EEPROM_NODE, size, 0) == 16)

#define ABSENT_ADDR 0x23
#define LENGTH      16U
#define SCL_PIN     0
#define SDA_PIN     1
#define STACK_SIZE  1024

static const struct device *const i2c = DEVICE_DT_GET(I2C_NODE);
static const struct device *const gpio = DEVICE_DT_GET(DT_NODELABEL(gpio0));
static const uint32_t speeds[] = {I2C_SPEED_STANDARD, I2C_SPEED_FAST};

static int set_speed(uint32_t speed)
{
	return i2c_configure(i2c, I2C_MODE_CONTROLLER | I2C_SPEED_SET(speed));
}

/* An absent device is an error for every kind of transfer, and blocks nothing. */
ZTEST(i2c_corejack, test_no_device)
{
	uint8_t byte = 0U;

	for (size_t i = 0U; i < ARRAY_SIZE(speeds); i++) {
		zassert_ok(set_speed(speeds[i]));
		zassert_equal(i2c_write(i2c, &byte, 1U, ABSENT_ADDR), -EIO);
		zassert_equal(i2c_write(i2c, &byte, 0U, ABSENT_ADDR), -EIO);
		zassert_equal(i2c_read(i2c, &byte, 1U, ABSENT_ADDR), -EIO);
		zassert_equal(i2c_write_read(i2c, ABSENT_ADDR, &byte, 1U, &byte, 1U), -EIO);
	}
}

ZTEST(i2c_corejack, test_refused)
{
	uint8_t byte = 0U;
	uint32_t before;
	uint32_t after;
	struct i2c_msg msg = {.buf = &byte, .len = 1U, .flags = I2C_MSG_ADDR_10_BITS};

	zassert_equal(i2c_transfer(i2c, &msg, 1U, ABSENT_ADDR), -ENOTSUP);
	zassert_equal(i2c_write(i2c, &byte, 1U, 0x80), -EINVAL);
	zassert_equal(i2c_read(i2c, &byte, 0U, ABSENT_ADDR), -EINVAL);

	zassert_ok(i2c_get_config(i2c, &before));
	zassert_equal(set_speed(I2C_SPEED_FAST_PLUS), -ENOTSUP);
	zassert_equal(i2c_configure(i2c, I2C_SPEED_SET(I2C_SPEED_STANDARD)), -ENOTSUP);
	zassert_ok(i2c_get_config(i2c, &after));
	zassert_equal(before, after);
}

ZTEST(i2c_corejack, test_recover_idle_bus)
{
	zassert_ok(i2c_recover_bus(i2c));
}

#if HAS_EEPROM

#define EEPROM_ADDR DT_REG_ADDR(EEPROM_NODE)

static const struct device *const eeprom = DEVICE_DT_GET(EEPROM_NODE);
static uint8_t expected[LENGTH];

/* Read with the address and the data split over several messages. */
static int read_split(uint8_t *buf)
{
	uint8_t offset = 0U;
	struct i2c_msg msgs[] = {
		{.buf = &offset, .len = 1U, .flags = I2C_MSG_WRITE},
		{.buf = buf, .len = 3U, .flags = I2C_MSG_READ | I2C_MSG_RESTART},
		{.buf = &buf[3], .len = LENGTH - 3U, .flags = I2C_MSG_READ | I2C_MSG_STOP},
	};

	return i2c_transfer(i2c, msgs, ARRAY_SIZE(msgs), EEPROM_ADDR);
}

ZTEST(i2c_corejack, test_eeprom_read)
{
	uint8_t data[LENGTH];

	for (size_t i = 0U; i < ARRAY_SIZE(speeds); i++) {
		zassert_ok(set_speed(speeds[i]));
		zassert_ok(i2c_write(i2c, data, 0U, EEPROM_ADDR), "only the address");
		zassert_ok(eeprom_read(eeprom, 0, expected, LENGTH));

		memset(data, 0x5A, LENGTH);
		zassert_ok(read_split(data));
		zassert_mem_equal(data, expected, LENGTH);

		for (uint8_t offset = 0U; offset < LENGTH; offset++) {
			zassert_ok(i2c_reg_read_byte(i2c, EEPROM_ADDR, offset, &data[offset]));
		}
		zassert_mem_equal(data, expected, LENGTH);
	}
}

/* The second message begins with a START again after a STOP, without I2C_MSG_RESTART. */
ZTEST(i2c_corejack, test_stop_between_messages)
{
	uint8_t offset = 2U;
	uint8_t data[2];
	struct i2c_msg msgs[] = {
		{.buf = &offset, .len = 1U, .flags = I2C_MSG_WRITE | I2C_MSG_STOP},
		{.buf = data, .len = 2U, .flags = I2C_MSG_READ | I2C_MSG_STOP},
	};

	zassert_ok(eeprom_read(eeprom, 0, expected, LENGTH));
	zassert_ok(i2c_transfer(i2c, msgs, ARRAY_SIZE(msgs), EEPROM_ADDR));
	zassert_mem_equal(data, &expected[2], sizeof(data));
}

ZTEST(i2c_corejack, test_memory_write)
{
#if IS_SIMULATION
	static const uint8_t pattern[LENGTH] = {0x00, 0xFF, 0xA5, 0x5A, 0x01, 0x80, 0x7F, 0xFE,
						0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0};
	uint8_t data[LENGTH];
	uint8_t offset = 4U;
	uint8_t parts[] = {0x11, 0x22, 0x33};
	struct i2c_msg msgs[] = {
		{.buf = &offset, .len = 1U, .flags = I2C_MSG_WRITE},
		{.buf = parts, .len = 1U, .flags = I2C_MSG_WRITE},
		{.buf = &parts[1], .len = 2U, .flags = I2C_MSG_WRITE | I2C_MSG_STOP},
	};

	zassert_ok(eeprom_write(eeprom, 0, pattern, LENGTH));
	zassert_ok(read_split(data));
	zassert_mem_equal(data, pattern, LENGTH);

	/* Three messages without a START in between are one write. */
	zassert_ok(i2c_transfer(i2c, msgs, ARRAY_SIZE(msgs), EEPROM_ADDR));
	zassert_ok(eeprom_read(eeprom, 0, data, LENGTH));
	zassert_mem_equal(data, pattern, 4U);
	zassert_mem_equal(&data[4], parts, 3U);
	zassert_mem_equal(&data[7], &pattern[7], LENGTH - 7U);
#else
	ztest_test_skip(); /* never write to the EEPROM of a board */
#endif
}

static K_THREAD_STACK_DEFINE(stack, STACK_SIZE);
static struct k_thread thread;
static volatile uint32_t rounds;
static volatile uint32_t errors;
static volatile bool finish;

static void read_loop(void *p1, void *p2, void *p3)
{
	uint8_t data[LENGTH];

	while (!finish) {
		if (read_split(data) != 0 || memcmp(data, expected, LENGTH) != 0) {
			errors++;
		}
		rounds++;
		k_sleep(K_MSEC(5)); /* long enough for the other thread to go on */
	}
}

/* A thread with a higher priority interrupts transfers and starts its own, which has
 * to wait until the bus is free. */
ZTEST(i2c_corejack, test_two_threads)
{
	int priority = k_thread_priority_get(k_current_get());
	uint8_t data[LENGTH];

	zassert_ok(eeprom_read(eeprom, 0, expected, LENGTH));
	rounds = 0U;
	errors = 0U;
	finish = false;
	k_thread_priority_set(k_current_get(), K_PRIO_PREEMPT(2));
	k_thread_create(&thread, stack, STACK_SIZE, read_loop, NULL, NULL, NULL, K_PRIO_PREEMPT(1),
			0, K_NO_WAIT);
	for (int i = 0; i < 50 && rounds < 5U; i++) {
		zexpect_ok(read_split(data));
		zexpect_mem_equal(data, expected, LENGTH);
	}
	finish = true;
	zexpect_ok(k_thread_join(&thread, K_SECONDS(5)));
	k_thread_priority_set(k_current_get(), priority);
	zassert_true(rounds >= 5U, "%u rounds", rounds);
	zassert_equal(errors, 0U);
}

#endif /* HAS_EEPROM */

#if HAS_SENSOR

/* The hysteresis register is volatile, and is restored. */
ZTEST(i2c_corejack, test_sensor)
{
	const struct device *sensor = DEVICE_DT_GET(SENSOR_NODE);
	const struct sensor_value changed = {.val1 = 42, .val2 = 500000};
	struct sensor_value temperature;
	struct sensor_value saved;
	struct sensor_value value;

	for (size_t i = 0U; i < ARRAY_SIZE(speeds); i++) {
		zassert_ok(set_speed(speeds[i]));
		zassert_ok(sensor_sample_fetch(sensor));
		zassert_ok(sensor_channel_get(sensor, SENSOR_CHAN_AMBIENT_TEMP, &temperature));
		TC_PRINT("%d.%06d degrees Celsius\n", temperature.val1, temperature.val2);
		zassert_between_inclusive(temperature.val1, 1, 100);

		zassert_ok(sensor_attr_get(sensor, SENSOR_CHAN_AMBIENT_TEMP,
					   SENSOR_ATTR_HYSTERESIS, &saved));
		zassert_ok(sensor_attr_set(sensor, SENSOR_CHAN_AMBIENT_TEMP,
					   SENSOR_ATTR_HYSTERESIS, &changed));
		zassert_ok(sensor_attr_get(sensor, SENSOR_CHAN_AMBIENT_TEMP,
					   SENSOR_ATTR_HYSTERESIS, &value));
		zassert_ok(sensor_attr_set(sensor, SENSOR_CHAN_AMBIENT_TEMP,
					   SENSOR_ATTR_HYSTERESIS, &saved));
		zassert_equal(value.val1, changed.val1);
		zassert_equal(value.val2, changed.val2);
	}
}

#endif /* HAS_SENSOR */

/* The wires let the pull-ups of the I2C lines pull the GPIO pins high; without them
 * the pins read low. */
static void need_wires(void)
{
	/* Not ready in simulation, whose number of pins differs from the AXKU5's. */
	if (!device_is_ready(gpio)) {
		ztest_test_skip();
	}
	zassert_ok(gpio_pin_configure(gpio, SCL_PIN, GPIO_INPUT));
	zassert_ok(gpio_pin_configure(gpio, SDA_PIN, GPIO_INPUT));
	k_busy_wait(10);
	if (gpio_pin_get(gpio, SCL_PIN) != 1 || gpio_pin_get(gpio, SDA_PIN) != 1) {
		ztest_test_skip();
	}
}

/* A line that stays low ends a transfer and a recovery with an error, and the bus
 * works again once the line is free. */
static void hold_line(gpio_pin_t pin)
{
	uint8_t byte = 0U;

	zassert_ok(gpio_pin_configure(gpio, pin, GPIO_OUTPUT_LOW));
	zassert_equal(i2c_write(i2c, &byte, 1U, ABSENT_ADDR), -ETIMEDOUT);
	zassert_equal(i2c_recover_bus(i2c), -EBUSY);
	zassert_ok(gpio_pin_configure(gpio, pin, GPIO_INPUT));
	k_busy_wait(10);
	zassert_equal(gpio_pin_get(gpio, SCL_PIN), 1);
	zassert_equal(gpio_pin_get(gpio, SDA_PIN), 1);
	zassert_ok(i2c_recover_bus(i2c));
	zassert_equal(i2c_write(i2c, &byte, 1U, ABSENT_ADDR), -EIO);
}

ZTEST(i2c_corejack, test_scl_held_low)
{
	need_wires();
	hold_line(SCL_PIN);
}

ZTEST(i2c_corejack, test_sda_held_low)
{
	need_wires();
	hold_line(SDA_PIN);
}

static void *setup(void)
{
	zassert_true(device_is_ready(i2c));
	return NULL;
}

ZTEST_SUITE(i2c_corejack, NULL, setup, NULL, NULL, NULL);
