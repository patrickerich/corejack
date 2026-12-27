/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Reads the SD card through Zephyr's disk API. It never writes, so the card keeps
 * its data. The driver checks the CRC of every block that the card sends.
 */
#include <errno.h>
#include <zephyr/kernel.h>
#include <zephyr/storage/disk_access.h>
#include <zephyr/sys/byteorder.h>
#include <zephyr/ztest.h>

#define DISK        "SD"
#define SECTOR_SIZE 512U
#define NUM_SECTORS 32U

static uint8_t blocks[NUM_SECTORS * SECTOR_SIZE];
static uint8_t block[SECTOR_SIZE];
static uint32_t sector_count;

ZTEST(sd_read, test_card_size)
{
	uint32_t sector_size = 0U;

	zassert_ok(disk_access_ioctl(DISK, DISK_IOCTL_GET_SECTOR_SIZE, &sector_size));
	zassert_equal(sector_size, SECTOR_SIZE);
	zassert_true(sector_count > 0U);
	TC_PRINT("%u sectors, %u MB\n", sector_count,
		 (uint32_t)((uint64_t)sector_count * SECTOR_SIZE / 1000000U));
}

ZTEST(sd_read, test_first_sector_has_a_signature)
{
	/* A partition table and a FAT boot sector both end with 55 AA. */
	zassert_ok(disk_access_read(DISK, block, 0U, 1U));
	zassert_equal(block[510], 0x55);
	zassert_equal(block[511], 0xAA);
	TC_PRINT("first partition: type 0x%02x, starts at sector %u\n", block[450],
		 sys_get_le32(&block[454]));
}

ZTEST(sd_read, test_multiple_sectors_match_single_ones)
{
	uint32_t start = k_cycle_get_32();
	uint32_t time_us;

	zassert_ok(disk_access_read(DISK, blocks, 0U, NUM_SECTORS));
	time_us = k_cyc_to_us_ceil32(k_cycle_get_32() - start);
	TC_PRINT("%u bytes in %u us\n", (uint32_t)sizeof(blocks), time_us);

	for (uint32_t i = 0U; i < NUM_SECTORS; i++) {
		zassert_ok(disk_access_read(DISK, block, i, 1U));
		zassert_mem_equal(block, &blocks[i * SECTOR_SIZE], SECTOR_SIZE, "sector %u", i);
	}
}

ZTEST(sd_read, test_end_of_card)
{
	zassert_ok(disk_access_read(DISK, block, sector_count - 1U, 1U));
	zassert_not_ok(disk_access_read(DISK, block, sector_count, 1U));
	/* The card still works after the refused read. */
	zassert_ok(disk_access_read(DISK, block, 0U, 1U));
}

static void *setup(void)
{
	int ret = -EIO;

	/* A card that was reset in the middle of a transfer may refuse the first attempts. */
	for (int i = 0; i < 5 && ret != 0; i++) {
		ret = disk_access_init(DISK);
	}
	zassert_ok(ret, "no card, or it does not answer");
	zassert_ok(disk_access_ioctl(DISK, DISK_IOCTL_GET_SECTOR_COUNT, &sector_count));
	return NULL;
}

ZTEST_SUITE(sd_read, NULL, setup, NULL, NULL, NULL);
