/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Writes, reads, renames and deletes a file on the SD card's FAT file system. It
 * writes to the card, but only to its own two file names, and never formats it.
 */
#include <errno.h>
#include <ff.h>
#include <string.h>
#include <zephyr/fs/fs.h>
#include <zephyr/kernel.h>
#include <zephyr/ztest.h>

BUILD_ASSERT(!IS_ENABLED(CONFIG_FS_FATFS_MOUNT_MKFS), "mounting must not format the card");

#define MOUNT_POINT "/SD:"
/* Longer than 8.3, so these also test long file names. */
#define FILE_NAME   MOUNT_POINT "/corejack_sd_files_test.bin"
#define FILE_NAME2  MOUNT_POINT "/corejack_sd_files_test_renamed.bin"

/* An odd size, so that writes start and end in the middle of sectors. */
#define CHUNK_SIZE  1237U
#define NUM_CHUNKS  60U
#define FILE_SIZE   (NUM_CHUNKS * CHUNK_SIZE)

static FATFS fat;
static struct fs_mount_t mount = {
	.type = FS_FATFS,
	.fs_data = &fat,
	.mnt_point = MOUNT_POINT,
	.flags = FS_MOUNT_FLAG_NO_FORMAT,
};
static uint8_t expected[CHUNK_SIZE];
static uint8_t chunk[CHUNK_SIZE];

/* Every chunk differs, so a swapped, repeated or lost sector is noticed. */
static void fill_expected(uint32_t index)
{
	uint32_t value = index + 1U;

	for (uint32_t i = 0U; i < CHUNK_SIZE; i++) {
		value = value * 1103515245U + 12345U;
		expected[i] = (uint8_t)(value >> 16);
	}
}

/* Append chunks first to last - 1 to the file, which is created if needed. */
static void append_chunks(uint32_t first, uint32_t last)
{
	struct fs_file_t file;

	fs_file_t_init(&file);
	zassert_ok(fs_open(&file, FILE_NAME, FS_O_CREATE | FS_O_WRITE | FS_O_APPEND));
	for (uint32_t i = first; i < last; i++) {
		fill_expected(i);
		zassert_equal(fs_write(&file, expected, CHUNK_SIZE), CHUNK_SIZE, "chunk %u", i);
	}
	zassert_ok(fs_close(&file));
}

/* Check that the file consists of the given number of chunks. */
static void check_file(const char *name, uint32_t num_chunks)
{
	struct fs_file_t file;
	struct fs_dirent entry;

	zassert_ok(fs_stat(name, &entry));
	zassert_equal(entry.type, FS_DIR_ENTRY_FILE);
	zassert_equal(entry.size, num_chunks * CHUNK_SIZE);

	fs_file_t_init(&file);
	zassert_ok(fs_open(&file, name, FS_O_READ));
	for (uint32_t i = 0U; i < num_chunks; i++) {
		fill_expected(i);
		zassert_equal(fs_read(&file, chunk, CHUNK_SIZE), CHUNK_SIZE, "chunk %u", i);
		zassert_mem_equal(chunk, expected, CHUNK_SIZE, "chunk %u", i);
	}
	zassert_equal(fs_read(&file, chunk, CHUNK_SIZE), 0, "data after the end");
	zassert_ok(fs_close(&file));
}

/* A card that was reset in the middle of a transfer may refuse the first attempts. */
static int mount_card(void)
{
	int ret = -EIO;

	for (int i = 0; i < 5 && ret != 0; i++) {
		ret = fs_mount(&mount);
	}
	return ret;
}

/* Without this, a check could read what is still in memory. */
static void remount(void)
{
	zassert_ok(fs_unmount(&mount));
	zassert_ok(fs_mount(&mount));
}

ZTEST(sd_files, test_write_and_read_back)
{
	uint32_t start = k_uptime_get_32();
	uint32_t write_ms;

	append_chunks(0U, NUM_CHUNKS);
	write_ms = k_uptime_get_32() - start;
	remount();

	start = k_uptime_get_32();
	check_file(FILE_NAME, NUM_CHUNKS);
	TC_PRINT("%u bytes: written in %u ms, read and checked in %u ms\n", FILE_SIZE, write_ms,
		 k_uptime_get_32() - start);
}

ZTEST(sd_files, test_append)
{
	append_chunks(0U, 1U);
	remount();
	append_chunks(1U, 3U);
	remount();
	check_file(FILE_NAME, 3U);
}

ZTEST(sd_files, test_seek_and_overwrite)
{
	struct fs_file_t file;

	append_chunks(0U, 2U);
	fs_file_t_init(&file);
	zassert_ok(fs_open(&file, FILE_NAME, FS_O_RDWR));
	/* Break the second chunk, then write it again. */
	(void)memset(chunk, 0, CHUNK_SIZE);
	zassert_ok(fs_seek(&file, CHUNK_SIZE, FS_SEEK_SET));
	zassert_equal(fs_write(&file, chunk, CHUNK_SIZE), CHUNK_SIZE);
	zassert_ok(fs_seek(&file, CHUNK_SIZE, FS_SEEK_SET));
	fill_expected(1U);
	zassert_equal(fs_write(&file, expected, CHUNK_SIZE), CHUNK_SIZE);
	zassert_ok(fs_close(&file));
	remount();
	check_file(FILE_NAME, 2U);
}

ZTEST(sd_files, test_truncate)
{
	struct fs_file_t file;

	append_chunks(0U, 3U);
	fs_file_t_init(&file);
	zassert_ok(fs_open(&file, FILE_NAME, FS_O_WRITE));
	zassert_ok(fs_truncate(&file, CHUNK_SIZE));
	zassert_ok(fs_close(&file));
	remount();
	check_file(FILE_NAME, 1U);
}

ZTEST(sd_files, test_rename)
{
	struct fs_dirent entry;

	append_chunks(0U, 1U);
	zassert_ok(fs_rename(FILE_NAME, FILE_NAME2));
	remount();
	zassert_equal(fs_stat(FILE_NAME, &entry), -ENOENT);
	check_file(FILE_NAME2, 1U);
}

ZTEST(sd_files, test_deleted_file_gives_its_space_back)
{
	struct fs_statvfs before;
	struct fs_statvfs during;
	struct fs_statvfs after;
	struct fs_dirent entry;

	zassert_ok(fs_statvfs(MOUNT_POINT, &before));
	append_chunks(0U, 1U);
	zassert_ok(fs_statvfs(MOUNT_POINT, &during));
	zassert_equal(during.f_bfree, before.f_bfree - 1U);
	zassert_ok(fs_unlink(FILE_NAME));
	remount();
	zassert_equal(fs_stat(FILE_NAME, &entry), -ENOENT);
	zassert_ok(fs_statvfs(MOUNT_POINT, &after));
	zassert_equal(after.f_bfree, before.f_bfree);
}

static void remove_file(const char *name)
{
	struct fs_dirent entry;
	int ret = fs_stat(name, &entry);

	if (ret == 0) {
		ret = fs_unlink(name);
	} else if (ret == -ENOENT) {
		ret = 0;
	}
	zassert_ok(ret);
}

/* Also removes files that an interrupted run left behind. */
static void remove_test_files(void *fixture)
{
	ARG_UNUSED(fixture);
	remove_file(FILE_NAME);
	remove_file(FILE_NAME2);
}

static void *setup(void)
{
	zassert_ok(mount_card(), "no card, or no FAT file system on it");
	return NULL;
}

static void teardown(void *fixture)
{
	ARG_UNUSED(fixture);
	(void)fs_unmount(&mount);
}

ZTEST_SUITE(sd_files, NULL, setup, remove_test_files, remove_test_files, teardown);
