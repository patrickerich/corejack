/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tests the timers with Zephyr's AXI Timer drivers, against the system clock: timer3 as a
 * counter and the PWM output of timer0; see docs/source/zephyr_bringup.rst.
 *
 * The PWM test measures the output through GPIO 2, which the simulation connects to it. On a
 * board this takes a wire, and the test is skipped without it. It polls the pin, so it also
 * works on SERV, which has no GPIO interrupts.
 */

#include <zephyr/device.h>
#include <zephyr/drivers/counter.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/pwm.h>
#include <zephyr/kernel.h>
#include <zephyr/ztest.h>

#define COUNTER_NODE DT_NODELABEL(timer3)
#define TOP_US       1000U
#define TOP_EVENTS   4U
#define ALARM_US     1500U

/* sw/zephyr/sim.overlay gives the memory of the simulation this size. */
#define IS_SIMULATION (DT_PROP_OR(DT_NODELABEL(eeprom0), size, 0) == 16)

#define PWM_PIN 2
/* SERV needs some 0.1 ms to read the pin once. */
#define PWM_MS  (IS_ENABLED(CONFIG_SOC_COREJACK_SERV) ? 20U : 2U)

/* What the software's own time may add or hide, in percent. */
#define TOLERANCE 10U

static const struct device *const gpio = DEVICE_DT_GET(DT_NODELABEL(gpio0));
static const struct device *const pwm = DEVICE_DT_GET(DT_NODELABEL(timer0));

static void check_time(const char *what, uint32_t cycles, uint32_t expected)
{
	const uint32_t measured = k_cyc_to_us_near32(cycles);

	TC_PRINT("%s: %u us, expected %u\n", what, measured, expected);
	zassert_within(measured, expected, expected * TOLERANCE / 100U, "%s", what);
}

#if DT_NODE_HAS_STATUS_OKAY(COUNTER_NODE)
static const struct device *const counter = DEVICE_DT_GET(COUNTER_NODE);

static K_SEM_DEFINE(top_sem, 0, K_SEM_MAX_LIMIT);
static K_SEM_DEFINE(alarm_sem, 0, K_SEM_MAX_LIMIT);
static volatile uint32_t event_time;

static void top_callback(const struct device *dev, void *user_data)
{
	event_time = k_cycle_get_32();
	k_sem_give(user_data);
}

static void alarm_callback(const struct device *dev, uint8_t channel, uint32_t ticks,
			   void *user_data)
{
	event_time = k_cycle_get_32();
	k_sem_give(user_data);
}

ZTEST(timer_corejack, test_counter_periodic)
{
	const struct counter_top_cfg top = {
		.ticks = counter_us_to_ticks(counter, TOP_US),
		.callback = top_callback,
		.user_data = &top_sem,
	};
	uint32_t start;

	zassert_true(device_is_ready(counter));
	zassert_ok(counter_set_top_value(counter, &top));
	start = k_cycle_get_32();
	zassert_ok(counter_start(counter));
	for (uint32_t i = 0U; i < TOP_EVENTS; i++) {
		zassert_ok(k_sem_take(&top_sem, K_USEC(3U * TOP_US)), "no event %u", i);
	}
	check_time("Periodic", event_time - start, TOP_EVENTS * TOP_US);

	zassert_ok(counter_stop(counter));
	k_sem_reset(&top_sem);
	zassert_equal(k_sem_take(&top_sem, K_USEC(3U * TOP_US)), -EAGAIN, "event after the stop");
}

ZTEST(timer_corejack, test_counter_alarm)
{
	const struct counter_top_cfg top = {.ticks = counter_get_max_top_value(counter)};
	struct counter_alarm_cfg alarm = {
		.ticks = counter_us_to_ticks(counter, ALARM_US),
		.callback = alarm_callback,
		.user_data = &alarm_sem,
	};
	uint32_t start;

	zassert_ok(counter_set_top_value(counter, &top));
	zassert_ok(counter_start(counter));

	start = k_cycle_get_32();
	zassert_ok(counter_set_channel_alarm(counter, 0, &alarm));
	zassert_equal(counter_set_channel_alarm(counter, 0, &alarm), -EBUSY);
	zassert_ok(k_sem_take(&alarm_sem, K_USEC(3U * ALARM_US)), "no alarm");
	check_time("Alarm", event_time - start, ALARM_US);
	zassert_equal(k_sem_take(&alarm_sem, K_USEC(3U * ALARM_US)), -EAGAIN, "a second alarm");

	zassert_ok(counter_set_channel_alarm(counter, 0, &alarm));
	zassert_ok(counter_cancel_channel_alarm(counter, 0));
	zassert_equal(k_sem_take(&alarm_sem, K_USEC(3U * ALARM_US)), -EAGAIN, "cancelled alarm");

	alarm.flags = COUNTER_ALARM_CFG_ABSOLUTE;
	zassert_equal(counter_set_channel_alarm(counter, 0, &alarm), -ENOTSUP);
	zassert_ok(counter_stop(counter));
}
#endif

/* Return whether the pin has the given level all through two periods. */
static bool pin_stays(int level)
{
	const uint32_t limit = k_ms_to_cyc_ceil32(2U * PWM_MS);
	const uint32_t start = k_cycle_get_32();

	while (k_cycle_get_32() - start < limit) {
		if (gpio_pin_get(gpio, PWM_PIN) != level) {
			return false;
		}
	}
	return true;
}

/* Wait until the pin has the given level, and return the time. */
static uint32_t wait_level(int level)
{
	const uint32_t limit = k_ms_to_cyc_ceil32(2U * PWM_MS);
	const uint32_t start = k_cycle_get_32();

	while (gpio_pin_get(gpio, PWM_PIN) != level) {
		zassert_true(k_cycle_get_32() - start < limit, "the pin stays %d", !level);
	}
	return k_cycle_get_32();
}

static void check_pwm(uint32_t percent, pwm_flags_t flags, uint32_t high_percent)
{
	const uint32_t period_us = PWM_MS * USEC_PER_MSEC;
	uint32_t rise;
	uint32_t fall;
	uint32_t next;

	zassert_ok(pwm_set(pwm, 0, PWM_MSEC(PWM_MS), PWM_MSEC(PWM_MS) / 100U * percent, flags));
	(void)wait_level(0);
	rise = wait_level(1);
	fall = wait_level(0);
	next = wait_level(1);
	check_time("PWM high", fall - rise, period_us * high_percent / 100U);
	check_time("PWM period", next - rise, period_us);
}

ZTEST(timer_corejack, test_pwm)
{
	zassert_true(device_is_ready(pwm));
	zassert_true(device_is_ready(gpio));
	zassert_ok(gpio_pin_configure(gpio, PWM_PIN, GPIO_INPUT));

	zassert_ok(pwm_set(pwm, 0, PWM_MSEC(PWM_MS), PWM_MSEC(PWM_MS), PWM_POLARITY_NORMAL));
	if (!IS_SIMULATION && !pin_stays(1)) {
		TC_PRINT("GPIO 2 is not wired to PWM 0\n");
		ztest_test_skip();
	}
	zassert_true(pin_stays(1), "not high at 100 %%");
	zassert_ok(pwm_set(pwm, 0, PWM_MSEC(PWM_MS), 0U, PWM_POLARITY_NORMAL));
	zassert_true(pin_stays(0), "not low at 0 %%");

	check_pwm(25U, PWM_POLARITY_NORMAL, 25U);
	check_pwm(75U, PWM_POLARITY_NORMAL, 75U);
	check_pwm(25U, PWM_POLARITY_INVERTED, 75U);
}

ZTEST_SUITE(timer_corejack, NULL, NULL, NULL, NULL, NULL);
