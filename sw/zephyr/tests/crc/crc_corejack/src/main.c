/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Tests the CoreJack CRC driver (sw/zephyr/drivers/crc/crc_corejack.c), directly and
 * through Zephyr's crc32_ieee(). Zephyr's own test (tests/drivers/crc) calculates one
 * short CRC-32 and needs other CRC types for the rest.
 */
#include <zephyr/device.h>
#include <zephyr/drivers/crc.h>
#include <zephyr/kernel.h>
#include <zephyr/sys/crc.h>
#include <zephyr/ztest.h>

#define LENGTH 1024

/* Otherwise crc32_ieee() is software, and this test compares software with itself. */
BUILD_ASSERT(IS_ENABLED(CONFIG_CRC32_IEEE), "crc32_ieee() does not use the driver");

static const struct device *const crc = DEVICE_DT_GET(DT_CHOSEN(zephyr_crc));

static uint8_t data[LENGTH] __aligned(8);
/* The CRC of data in software, and the time that took. */
static uint32_t data_crc;
static uint32_t software_cycles;

static struct crc_ctx new_ctx(void)
{
	return (struct crc_ctx){
		.type = CRC32_IEEE,
		.polynomial = CRC32_IEEE_POLY,
		.seed = CRC32_IEEE_INIT_VAL,
		.reversed = CRC_FLAG_REVERSE_INPUT | CRC_FLAG_REVERSE_OUTPUT,
	};
}

/* Continue the CRC crc in software, like Zephyr's own crc32_ieee_update(), which the
 * driver replaces. */
static uint32_t software_crc(uint32_t crc, const uint8_t *src, size_t length)
{
	static const uint32_t table[16] = {
		0x00000000U, 0x1db71064U, 0x3b6e20c8U, 0x26d930acU, 0x76dc4190U, 0x6b6b51f4U,
		0x4db26158U, 0x5005713cU, 0xedb88320U, 0xf00f9344U, 0xd6d6a3e8U, 0xcb61b38cU,
		0x9b64c2b0U, 0x86d3d2d4U, 0xa00ae278U, 0xbdbdf21cU,
	};

	crc = ~crc;
	for (size_t i = 0; i < length; i++) {
		crc ^= src[i];
		crc = (crc >> 4) ^ table[crc & 0x0FU];
		crc = (crc >> 4) ^ table[crc & 0x0FU];
	}
	return ~crc;
}

static void *prepare(void)
{
	uint32_t start;

	for (size_t i = 0; i < LENGTH; i++) {
		data[i] = (uint8_t)(0x35U + 0x4BU * i + (i >> 8));
	}
	start = k_cycle_get_32();
	data_crc = software_crc(0U, data, LENGTH);
	software_cycles = k_cycle_get_32() - start;
	return NULL;
}

/* The published check value, of a constant in the executable region. */
ZTEST(crc_corejack, test_check_value)
{
	static const uint8_t digits[] = "123456789";

	zassert_equal(crc32_ieee(digits, 9), 0xCBF43926U);
}

/* make crc-sim covers all combinations of start and end. */
ZTEST(crc_corejack, test_unaligned)
{
	for (size_t offset = 0; offset < 8; offset++) {
		size_t length = 25 - 2 * offset;

		zassert_equal(crc32_ieee(&data[offset], length),
			      software_crc(0U, &data[offset], length), "offset %zu", offset);
	}
}

ZTEST(crc_corejack, test_buffer_in_pieces)
{
	uint32_t in_pieces;

	zassert_equal(crc32_ieee(data, LENGTH), data_crc);
	in_pieces = crc32_ieee_update(0U, data, 5);
	in_pieces = crc32_ieee_update(in_pieces, &data[5], 0);
	in_pieces = crc32_ieee_update(in_pieces, &data[5], 700);
	in_pieces = crc32_ieee_update(in_pieces, &data[705], LENGTH - 705);
	zassert_equal(in_pieces, data_crc);
}

/* Two calculations take turns, and each keeps its own CRC. */
ZTEST(crc_corejack, test_two_contexts)
{
	struct crc_ctx first = new_ctx();
	struct crc_ctx second = new_ctx();

	zassert_ok(crc_begin(crc, &first));
	zassert_ok(crc_update(crc, &first, data, 100));
	zassert_ok(crc_begin(crc, &second));
	zassert_ok(crc_update(crc, &second, &data[300], 33));
	zassert_ok(crc_update(crc, &first, &data[100], 51));
	zassert_equal(crc_verify(&first, 0U), -EBUSY);
	zassert_ok(crc_finish(crc, &first));
	zassert_ok(crc_update(crc, &second, &data[333], 8));
	zassert_ok(crc_finish(crc, &second));
	zassert_ok(crc_verify(&first, software_crc(0U, data, 151)));
	zassert_ok(crc_verify(&second, software_crc(0U, &data[300], 41)));
}

/* A timer lets a thread with a higher priority interrupt the test thread. */
#define ROUNDS 10

static K_THREAD_STACK_DEFINE(other_stack, 1024);
static struct k_thread other_thread;
static uint32_t other_wrong;

static void other_entry(void *expected, void *unused1, void *unused2)
{
	for (int i = 0; i < ROUNDS; i++) {
		if (crc32_ieee(&data[3], 500) != (uint32_t)(uintptr_t)expected) {
			other_wrong++;
		}
		k_sleep(K_TICKS(1));
	}
}

ZTEST(crc_corejack, test_two_threads)
{
	uint32_t runs = 0U;

	/* Zephyr's test threads are cooperative: nothing interrupts them. */
	k_thread_priority_set(k_current_get(), 1);
	k_thread_create(&other_thread, other_stack, K_THREAD_STACK_SIZEOF(other_stack), other_entry,
			(void *)(uintptr_t)software_crc(0U, &data[3], 500), NULL, NULL,
			0, 0, K_NO_WAIT);
	while (k_thread_join(&other_thread, K_NO_WAIT) != 0) {
		zassert_equal(crc32_ieee(data, LENGTH), data_crc);
		runs++;
	}
	zassert_equal(other_wrong, 0U);
	zassert_true(runs > 0U, "the threads did not run at the same time");
}

ZTEST(crc_corejack, test_refused_settings)
{
	struct crc_ctx ctx = new_ctx();

	zassert_equal(crc_update(crc, &ctx, data, 8), -EINVAL, "update without begin");
	zassert_equal(crc_finish(crc, &ctx), -EINVAL, "finish without begin");
	ctx.type = CRC32_C;
	zassert_equal(crc_begin(crc, &ctx), -ENOTSUP);
	ctx = new_ctx();
	ctx.reversed = CRC_FLAG_REVERSE_INPUT;
	zassert_equal(crc_begin(crc, &ctx), -ENOTSUP);
	ctx = new_ctx();
	ctx.polynomial = CRC32C_POLY;
	zassert_equal(crc_begin(crc, &ctx), -EINVAL);
	ctx = new_ctx();
	zassert_ok(crc_begin(crc, &ctx));
	zassert_equal(crc_begin(crc, &ctx), -EINVAL, "begin twice");
	zassert_ok(crc_finish(crc, &ctx));
	zassert_ok(crc_verify(&ctx, 0U), "the CRC of no data");
}

/* A buffer outside the RAM ends that calculation, and only that one. */
ZTEST(crc_corejack, test_buffer_outside_ram)
{
	struct crc_ctx ctx = new_ctx();

	zassert_ok(crc_begin(crc, &ctx));
	zassert_equal(crc_update(crc, &ctx, (const void *)(uintptr_t)0xFFFFFF00U, 64), -EIO);
	zassert_equal(crc_finish(crc, &ctx), -EINVAL);
#ifdef CONFIG_64BIT
	zassert_ok(crc_begin(crc, &ctx));
	zassert_equal(crc_update(crc, &ctx, (const void *)((uintptr_t)data + BIT64(32)), 64),
		      -EINVAL);
#endif
	zassert_equal(crc32_ieee(data, 64), software_crc(0U, data, 64));
}

ZTEST(crc_corejack, test_speed)
{
	uint32_t start = k_cycle_get_32();
	uint32_t result = crc32_ieee(data, LENGTH);
	uint32_t cycles = k_cycle_get_32() - start;

	zassert_equal(result, data_crc);
	TC_PRINT("%u bytes: accelerator %u us, software %u us\n", LENGTH,
		 k_cyc_to_us_ceil32(cycles), k_cyc_to_us_ceil32(software_cycles));
	zassert_true(cycles < software_cycles);
}

ZTEST_SUITE(crc_corejack, NULL, prepare, NULL, NULL, NULL);
