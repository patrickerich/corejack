/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tests the CoreJack SPI driver (sw/zephyr/drivers/spi/spi_corejack.c) where
 * Zephyr's spi_loopback does not reach: frames that a previous program left in the
 * controller, long interrupts during a transfer, the rounding of the clock, refused
 * settings and a GPIO as chip select. It needs a wire between MOSI and MISO. It
 * drives header pin GPIO 0, so nothing may be connected to that pin.
 */
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/spi.h>
#include <zephyr/init.h>
#include <zephyr/kernel.h>
#include <zephyr/sys/sys_io.h>
#include <zephyr/ztest.h>

#include "corejack_regs.h"

#define LENGTH    1000
#define MODE      (SPI_OP_MODE_MASTER | SPI_WORD_SET(8))
#define MAX_CLOCK 12500000U

static const struct device *const spi = DEVICE_DT_GET(DT_NODELABEL(spi0));
static const struct gpio_dt_spec cs_pin = GPIO_DT_SPEC_GET(DT_NODELABEL(spi0), cs_gpios);

static uint8_t sent[LENGTH];
static uint8_t received[LENGTH];
static uint32_t transfer_us;

static int transfer(const struct spi_config *config, size_t length)
{
	const struct spi_buf tx_buf = {.buf = sent, .len = length};
	const struct spi_buf rx_buf = {.buf = received, .len = length};
	const struct spi_buf_set tx = {.buffers = &tx_buf, .count = 1};
	const struct spi_buf_set rx = {.buffers = &rx_buf, .count = 1};
	uint32_t start;
	int ret;

	memset(received, 0, sizeof(received));
	start = k_cycle_get_32();
	ret = spi_transceive(spi, config, &tx, &rx);
	transfer_us = k_cyc_to_us_floor32(k_cycle_get_32() - start);
	return ret;
}

static void expect_transfer(const struct spi_config *config, size_t length)
{
	zassert_ok(transfer(config, length));
	zassert_mem_equal(received, sent, length);
}

/* Before the driver starts, do what a program does that is stopped halfway: leave
 * four received frames, one that is being sent and three that wait. */
static int leave_frames(void)
{
	const uintptr_t base = DT_REG_ADDR(DT_NODELABEL(spi0));

	sys_write32(3U, base + COREJACK_SPI_RXMARK_OFFSET);
	sys_write32(0U, base + COREJACK_SPI_SCKDIV_OFFSET);
	for (int i = 0; i < 4; i++) {
		sys_write32(0xA5U, base + COREJACK_SPI_TXDATA_OFFSET);
	}
	while ((sys_read32(base + COREJACK_SPI_IP_OFFSET) & COREJACK_SPI_IP_RXWM_MASK) == 0U) {
	}
	sys_write32(COREJACK_SPI_SCKDIV_DIV_MASK, base + COREJACK_SPI_SCKDIV_OFFSET);
	for (int i = 0; i < 4; i++) {
		sys_write32(0x5AU, base + COREJACK_SPI_TXDATA_OFFSET);
	}
	return 0;
}

SYS_INIT(leave_frames, PRE_KERNEL_1, 0);

ZTEST(spi_corejack, test_frames_left_by_previous_program)
{
	const struct spi_config config = {.frequency = 1000000, .operation = MODE};

	expect_transfer(&config, 4);
}

static void long_interrupt(struct k_timer *timer)
{
	/* 18 frames at 500 kHz, more than both FIFOs hold. */
	k_busy_wait(300);
}

ZTEST(spi_corejack, test_interrupts_during_transfer)
{
	const struct spi_config config = {.frequency = 500000, .operation = MODE};
	struct k_timer timer;

	k_timer_init(&timer, long_interrupt, NULL);
	k_timer_start(&timer, K_MSEC(1), K_MSEC(1));
	expect_transfer(&config, LENGTH);
	k_timer_stop(&timer);
	zassert_true(k_timer_status_get(&timer) > 5, "too few interrupts");
}

ZTEST(spi_corejack, test_clock_is_not_faster_than_requested)
{
	/* 450 kHz is between two speeds of the controller, and slow enough for the
	 * core to keep up. 20 MHz is more than the controller can do. */
	static const uint32_t requested[] = {450000, 20000000};

	ARRAY_FOR_EACH(requested, i) {
		const struct spi_config config = {.frequency = requested[i], .operation = MODE};
		uint32_t limit = MIN(requested[i], MAX_CLOCK);

		expect_transfer(&config, LENGTH);
		TC_PRINT("%u Hz: %u bytes in %u us\n", requested[i], LENGTH, transfer_us);
		zassert_true(transfer_us >= LENGTH * 8U * 1000U / (limit / 1000U),
			     "clock too fast");
		zassert_true(transfer_us < 200000U, "clock much too slow");
	}
}

ZTEST(spi_corejack, test_refused_settings)
{
	static const struct {
		struct spi_config config;
		int error;
	} cases[] = {
		{{.frequency = 1000000, .operation = SPI_WORD_SET(7)}, -ENOTSUP},
		{{.frequency = 1000000, .operation = SPI_WORD_SET(16)}, -ENOTSUP},
		{{.frequency = 1000000, .operation = MODE | SPI_OP_MODE_SLAVE}, -ENOTSUP},
		{{.frequency = 1000000, .operation = MODE | SPI_MODE_LOOP}, -ENOTSUP},
		{{.frequency = 1000000, .operation = MODE | SPI_HALF_DUPLEX}, -ENOTSUP},
		{{.frequency = 1000000, .operation = MODE | SPI_FRAME_FORMAT_TI}, -ENOTSUP},
		{{.frequency = 0, .operation = MODE}, -EINVAL},
		{{.frequency = 3000, .operation = MODE}, -EINVAL},
		{{.frequency = 1000000, .operation = MODE, .slave = 7}, -EINVAL},
	};
	const struct spi_config good = {.frequency = 1000000, .operation = MODE};

	ARRAY_FOR_EACH(cases, i) {
		zassert_equal(transfer(&cases[i].config, 4), cases[i].error, "case %zu", i);
	}
	/* A refused transfer must leave the bus free. */
	expect_transfer(&good, 4);
}

static volatile bool cs_was_asserted;

static void read_cs(struct k_timer *timer)
{
	if (gpio_pin_get_dt(&cs_pin) == 1) {
		cs_was_asserted = true;
	}
}

ZTEST(spi_corejack, test_gpio_chip_select)
{
	struct spi_config config = {
		.frequency = 500000,
		.operation = MODE,
		.cs = {.gpio = cs_pin, .cs_is_gpio = true},
	};
	struct k_timer timer;

	zassert_equal(gpio_pin_get_dt(&cs_pin), 0);

	cs_was_asserted = false;
	k_timer_init(&timer, read_cs, NULL);
	k_timer_start(&timer, K_MSEC(2), K_MSEC(2));
	expect_transfer(&config, LENGTH);
	k_timer_stop(&timer);
	zassert_true(cs_was_asserted);
	zassert_equal(gpio_pin_get_dt(&cs_pin), 0);

	config.operation |= SPI_HOLD_ON_CS | SPI_LOCK_ON;
	expect_transfer(&config, 4);
	zassert_equal(gpio_pin_get_dt(&cs_pin), 1);
	zassert_ok(spi_release(spi, &config));
	zassert_equal(gpio_pin_get_dt(&cs_pin), 0);
}

static void *setup(void)
{
	for (size_t i = 0; i < LENGTH; i++) {
		sent[i] = (uint8_t)(i * 7U + (i >> 8) + 1U);
	}
	return NULL;
}

ZTEST_SUITE(spi_corejack, NULL, setup, NULL, NULL, NULL);
