/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Zephyr CRC driver for the CoreJack CRC-32 accelerator (rtl/platform/soc_crc.sv,
 * registers in rdl/platform/crc.rdl). It calculates CRC32_IEEE only.
 *
 * The CRC so far is kept in the caller's context, not in the accelerator. Several
 * calculations can therefore be under way, and one that is never finished blocks
 * nobody: Zephyr's crc32_ieee() skips crc_finish() after an error.
 *
 * An update polls. The accelerator reads up to 8 bytes per cycle, so most runs end
 * sooner than an interrupt would be handled.
 */

#define DT_DRV_COMPAT corejack_crc

#include <zephyr/device.h>
#include <zephyr/drivers/crc.h>
#include <zephyr/kernel.h>
#include <zephyr/sys/sys_io.h>
#include <zephyr/sys/util.h>

#include "corejack_regs.h"

#define INTR_MASK (COREJACK_CRC_INTR_STATE_DONE_MASK | COREJACK_CRC_INTR_STATE_ERROR_MASK)

struct crc_corejack_config {
	uintptr_t base;
};

struct crc_corejack_data {
	struct k_mutex lock;
};

static inline uint32_t crc_corejack_read(const struct device *dev, uint32_t reg)
{
	const struct crc_corejack_config *cfg = dev->config;

	return sys_read32(cfg->base + reg);
}

static inline void crc_corejack_write(const struct device *dev, uint32_t reg, uint32_t value)
{
	const struct crc_corejack_config *cfg = dev->config;

	sys_write32(value, cfg->base + reg);
}

static int crc_corejack_begin(const struct device *dev, struct crc_ctx *ctx)
{
	ARG_UNUSED(dev);

	if (ctx->state != CRC_STATE_IDLE) {
		return -EINVAL;
	}
	if (ctx->type != CRC32_IEEE ||
	    ctx->reversed != (CRC_FLAG_REVERSE_INPUT | CRC_FLAG_REVERSE_OUTPUT)) {
		return -ENOTSUP;
	}
	if (ctx->polynomial != CRC32_IEEE_POLY) {
		return -EINVAL;
	}

	/* The accelerator's register holds the CRC itself, the inverted seed. */
	ctx->result = ~ctx->seed;
	ctx->state = CRC_STATE_IN_PROGRESS;
	return 0;
}

/* An error ends the calculation. */
static int crc_corejack_update(const struct device *dev, struct crc_ctx *ctx, const void *buffer,
			       size_t bufsize)
{
	struct crc_corejack_data *data = dev->data;
	uint64_t src = (uintptr_t)buffer;
	uint32_t state;
	int ret = 0;

	if (ctx->state != CRC_STATE_IN_PROGRESS) {
		return -EINVAL;
	}
	if (bufsize == 0U) {
		return 0;
	}
	/* The registers have 32 bits. Never use part of an RV64 address or size. */
	if (src > UINT32_MAX || bufsize > UINT32_MAX) {
		ctx->state = CRC_STATE_IDLE;
		return -EINVAL;
	}

	k_mutex_lock(&data->lock, K_FOREVER);
	crc_corejack_write(dev, COREJACK_CRC_INTR_STATE_OFFSET, INTR_MASK);
	crc_corejack_write(dev, COREJACK_CRC_CRC_OFFSET, ctx->result);
	crc_corejack_write(dev, COREJACK_CRC_SRC_OFFSET, (uint32_t)src);
	crc_corejack_write(dev, COREJACK_CRC_LENGTH_OFFSET, (uint32_t)bufsize);
	/* The accelerator has its own path to the RAM: the buffer has to be there before
	 * it starts. Zephyr's barriers do not order RAM and register accesses. */
	__asm__ volatile("fence" : : : "memory");
	crc_corejack_write(dev, COREJACK_CRC_CTRL_OFFSET, COREJACK_CRC_CTRL_START_MASK);

	do {
		state = crc_corejack_read(dev, COREJACK_CRC_INTR_STATE_OFFSET) & INTR_MASK;
	} while (state == 0U);

	if ((state & COREJACK_CRC_INTR_STATE_ERROR_MASK) != 0U) {
		ctx->state = CRC_STATE_IDLE;
		ret = -EIO;
	} else {
		ctx->result = crc_corejack_read(dev, COREJACK_CRC_CRC_OFFSET);
	}
	k_mutex_unlock(&data->lock);
	return ret;
}

static int crc_corejack_finish(const struct device *dev, struct crc_ctx *ctx)
{
	ARG_UNUSED(dev);

	if (ctx->state != CRC_STATE_IN_PROGRESS) {
		return -EINVAL;
	}
	ctx->state = CRC_STATE_IDLE;
	return 0;
}

static int crc_corejack_init(const struct device *dev)
{
	struct crc_corejack_data *data = dev->data;

	/* A program that ran before this one may have left the interrupt enabled, or
	 * a run that ignores register writes until it ends. */
	crc_corejack_write(dev, COREJACK_CRC_INTR_ENABLE_OFFSET, 0U);
	while (crc_corejack_read(dev, COREJACK_CRC_STATUS_OFFSET) != 0U) {
	}
	return k_mutex_init(&data->lock);
}

static DEVICE_API(crc, crc_corejack_api) = {
	.begin = crc_corejack_begin,
	.update = crc_corejack_update,
	.finish = crc_corejack_finish,
};

#define CRC_COREJACK_INIT(inst)                                                                    \
	static const struct crc_corejack_config crc_corejack_config_##inst = {                     \
		.base = DT_INST_REG_ADDR(inst),                                                    \
	};                                                                                         \
	static struct crc_corejack_data crc_corejack_data_##inst;                                  \
	DEVICE_DT_INST_DEFINE(inst, crc_corejack_init, NULL, &crc_corejack_data_##inst,            \
			      &crc_corejack_config_##inst, POST_KERNEL,                            \
			      CONFIG_CRC_DRIVER_INIT_PRIORITY, &crc_corejack_api);

DT_INST_FOREACH_STATUS_OKAY(CRC_COREJACK_INIT)
