/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Zephyr SPI driver for the CoreJack SPI controller (rtl/platform/soc_spi.sv,
 * registers in rdl/platform/spi.rdl).
 *
 * The registers are SiFive's, but Zephyr's driver for those keeps more frames
 * under way than the receive FIFO holds. An interrupt during a transfer then
 * loses frames, and the driver waits for them forever. It also rounds the clock
 * up and ignores SPI_HOLD_ON_CS and SPI_CS_ACTIVE_HIGH, which SD cards need.
 *
 * A transfer polls the controller and keeps the calling thread busy. Words have
 * 8 bits, and there are no asynchronous transfers.
 */

#define DT_DRV_COMPAT corejack_spi

#include <zephyr/device.h>
#include <zephyr/drivers/spi.h>
#include <zephyr/drivers/spi/rtio.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/sys_io.h>
#include <zephyr/sys/util.h>

LOG_MODULE_REGISTER(spi_corejack, CONFIG_SPI_LOG_LEVEL);

#include "corejack_regs.h"
#include "spi_context.h"

#define FIFO_DEPTH  8U
#define CSMODE_HOLD 2U
#define CSMODE_OFF  3U

struct spi_corejack_config {
	uintptr_t base;
	uint32_t clock_frequency;
};

struct spi_corejack_data {
	struct spi_context ctx;
	/* Configuration that keeps its chip select asserted after a transfer. */
	const struct spi_config *held;
	/* One bit per chip select that this bitstream has. */
	uint32_t cs_mask;
	/* CSDEF: the inactive level of each chip select. */
	uint32_t cs_inactive;
};

static inline uint32_t spi_corejack_read(const struct device *dev, uint32_t reg)
{
	const struct spi_corejack_config *cfg = dev->config;

	return sys_read32(cfg->base + reg);
}

static inline void spi_corejack_write(const struct device *dev, uint32_t reg, uint32_t value)
{
	const struct spi_corejack_config *cfg = dev->config;

	sys_write32(value, cfg->base + reg);
}

/* Check a configuration and write it to the controller. */
static int spi_corejack_configure(const struct device *dev, const struct spi_config *config)
{
	const struct spi_corejack_config *cfg = dev->config;
	struct spi_corejack_data *data = dev->data;
	const uint32_t unsupported = SPI_OP_MODE_SLAVE | SPI_MODE_LOOP | SPI_HALF_DUPLEX |
				     SPI_FRAME_FORMAT_TI;
	uint32_t operation = config->operation;
	uint32_t sckdiv;

	if ((operation & unsupported) != 0U || SPI_WORD_SIZE_GET(operation) != 8U) {
		return -ENOTSUP;
	}
	if (IS_ENABLED(CONFIG_SPI_EXTENDED_MODES) &&
	    (operation & SPI_LINES_MASK) != SPI_LINES_SINGLE) {
		return -ENOTSUP;
	}
	if (config->frequency == 0U) {
		return -EINVAL;
	}
	/* Round the divider up, so that SCK is never faster than requested. */
	sckdiv = DIV_ROUND_UP(cfg->clock_frequency / 2U, config->frequency) - 1U;
	if (sckdiv > COREJACK_SPI_SCKDIV_DIV_MASK) {
		return -EINVAL;
	}

	if (!spi_cs_is_gpio(config)) {
		if (config->slave >= 8U || (data->cs_mask & BIT(config->slave)) == 0U) {
			return -EINVAL;
		}
		WRITE_BIT(data->cs_inactive, config->slave,
			  (operation & SPI_CS_ACTIVE_HIGH) == 0U);
	}

	/* The controller takes over a new clock mode only while no chip select is
	 * asserted, so end the hold of another configuration first. */
	if (data->held != config) {
		spi_corejack_write(dev, COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);
		data->held = NULL;
	}
	if (!spi_cs_is_gpio(config)) {
		spi_corejack_write(dev, COREJACK_SPI_CSID_OFFSET, config->slave);
		spi_corejack_write(dev, COREJACK_SPI_CSDEF_OFFSET, data->cs_inactive);
	}
	spi_corejack_write(dev, COREJACK_SPI_SCKDIV_OFFSET, sckdiv);
	spi_corejack_write(
		dev, COREJACK_SPI_SCKMODE_OFFSET,
		((operation & SPI_MODE_CPHA) != 0U ? COREJACK_SPI_SCKMODE_PHA_MASK : 0U) |
			((operation & SPI_MODE_CPOL) != 0U ? COREJACK_SPI_SCKMODE_POL_MASK : 0U));
	spi_corejack_write(
		dev, COREJACK_SPI_FMT_OFFSET,
		(8U << COREJACK_SPI_FMT_LEN_SHIFT) |
			((operation & SPI_TRANSFER_LSB) != 0U ? COREJACK_SPI_FMT_ENDIAN_MASK : 0U));
	return 0;
}

/* Exchange a number of frames. Without data to send, MOSI sends zeros. */
static void spi_corejack_exchange(const struct device *dev, size_t frames)
{
	struct spi_corejack_data *data = dev->data;
	struct spi_context *ctx = &data->ctx;
	size_t under_way = 0U;

	while (frames > 0U || under_way > 0U) {
		/* Never have more frames under way than the receive FIFO holds: this
		 * loop may be interrupted at any point, for any time. The transmit
		 * FIFO is as deep, so it always has room as well. */
		if (frames > 0U && under_way < FIFO_DEPTH) {
			spi_corejack_write(dev, COREJACK_SPI_TXDATA_OFFSET,
					   spi_context_tx_buf_on(ctx) ? *ctx->tx_buf : 0U);
			spi_context_update_tx(ctx, 1, 1);
			frames--;
			under_way++;
		}

		uint32_t rxdata = spi_corejack_read(dev, COREJACK_SPI_RXDATA_OFFSET);

		if ((rxdata & COREJACK_SPI_RXDATA_EMPTY_MASK) == 0U) {
			if (spi_context_rx_buf_on(ctx)) {
				*ctx->rx_buf = (uint8_t)(rxdata & COREJACK_SPI_RXDATA_DATA_MASK);
			}
			spi_context_update_rx(ctx, 1, 1);
			under_way--;
		}
	}
}

static int spi_corejack_transceive(const struct device *dev, const struct spi_config *config,
				   const struct spi_buf_set *tx_bufs,
				   const struct spi_buf_set *rx_bufs)
{
	struct spi_corejack_data *data = dev->data;
	struct spi_context *ctx = &data->ctx;
	size_t frames;
	int ret;

	spi_context_lock(ctx, false, NULL, NULL, config);
	ctx->config = config;
	ret = spi_corejack_configure(dev, config);
	if (ret < 0) {
		goto release;
	}

	spi_context_buffers_setup(ctx, tx_bufs, rx_bufs, 1);
	frames = MAX(spi_context_total_tx_len(ctx), spi_context_total_rx_len(ctx));
	if (frames > 0U) {
		if (spi_cs_is_gpio(config)) {
			spi_context_cs_control(ctx, true);
		} else {
			spi_corejack_write(dev, COREJACK_SPI_CSMODE_OFFSET, CSMODE_HOLD);
		}
		spi_corejack_exchange(dev, frames);
		if (spi_cs_is_gpio(config)) {
			/* The last bit arrives in the middle of its SCK period. The
			 * controller waits for the end itself, but not for a GPIO. */
			k_busy_wait(DIV_ROUND_UP(USEC_PER_SEC / 2U, config->frequency));
		}
	}

	if ((config->operation & SPI_HOLD_ON_CS) != 0U) {
		data->held = config;
	} else {
		spi_corejack_write(dev, COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);
		data->held = NULL;
		spi_context_cs_control(ctx, false);
	}

release:
	spi_context_release(ctx, ret);
	return ret;
}

#ifdef CONFIG_SPI_ASYNC
static int spi_corejack_transceive_async(const struct device *dev, const struct spi_config *config,
					 const struct spi_buf_set *tx_bufs,
					 const struct spi_buf_set *rx_bufs, spi_callback_t cb,
					 void *userdata)
{
	return -ENOTSUP;
}
#endif

static int spi_corejack_release(const struct device *dev, const struct spi_config *config)
{
	struct spi_corejack_data *data = dev->data;

	spi_corejack_write(dev, COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);
	data->held = NULL;
	spi_context_unlock_unconditionally(&data->ctx);
	return 0;
}

static int spi_corejack_init(const struct device *dev)
{
	const struct spi_corejack_config *cfg = dev->config;
	struct spi_corejack_data *data = dev->data;
	uint32_t old_sckdiv = spi_corejack_read(dev, COREJACK_SPI_SCKDIV_OFFSET);
	uint32_t cycles;
	int ret;

	/* A program that ran before this one may have left other settings. */
	spi_corejack_write(dev, COREJACK_SPI_IE_OFFSET, 0U);
	spi_corejack_write(dev, COREJACK_SPI_CSMODE_OFFSET, CSMODE_OFF);

	/* It may also have left frames. Their data would end up in the first transfer,
	 * and shift every later one. Send what is still waiting at full speed, without
	 * a chip select, and drop all that was received. That takes one frame at the
	 * old speed and a full FIFO at full speed, plus a frame for the chip select. A
	 * frame is 8 SCK periods of 2 * (sckdiv + 1) cycles. */
	spi_corejack_write(dev, COREJACK_SPI_SCKDIV_OFFSET, 0U);
	cycles = 16U * (old_sckdiv + 1U + FIFO_DEPTH + 1U);
	k_busy_wait(DIV_ROUND_UP(cycles, cfg->clock_frequency / USEC_PER_SEC));
	while ((spi_corejack_read(dev, COREJACK_SPI_RXDATA_OFFSET) &
		COREJACK_SPI_RXDATA_EMPTY_MASK) == 0U) {
	}

	/* Only the bits of chip selects that exist can be set. */
	spi_corejack_write(dev, COREJACK_SPI_CSDEF_OFFSET, COREJACK_SPI_CSDEF_PINS_MASK);
	data->cs_mask = spi_corejack_read(dev, COREJACK_SPI_CSDEF_OFFSET);
	data->cs_inactive = data->cs_mask;

	ret = spi_context_cs_configure_all(&data->ctx);
	if (ret < 0) {
		return ret;
	}
	spi_context_unlock_unconditionally(&data->ctx);
	return 0;
}

static DEVICE_API(spi, spi_corejack_api) = {
	.transceive = spi_corejack_transceive,
#ifdef CONFIG_SPI_ASYNC
	.transceive_async = spi_corejack_transceive_async,
#endif
#ifdef CONFIG_SPI_RTIO
	.iodev_submit = spi_rtio_iodev_default_submit,
#endif
	.release = spi_corejack_release,
};

#define SPI_COREJACK_INIT(inst)                                                                    \
	static const struct spi_corejack_config spi_corejack_config_##inst = {                     \
		.base = DT_INST_REG_ADDR(inst),                                                    \
		.clock_frequency = DT_INST_PROP(inst, clock_frequency),                            \
	};                                                                                         \
	static struct spi_corejack_data spi_corejack_data_##inst = {                               \
		SPI_CONTEXT_INIT_LOCK(spi_corejack_data_##inst, ctx),                              \
		SPI_CONTEXT_CS_GPIOS_INITIALIZE(DT_DRV_INST(inst), ctx)                            \
	};                                                                                         \
	SPI_DEVICE_DT_INST_DEFINE(inst, spi_corejack_init, NULL, &spi_corejack_data_##inst,        \
				  &spi_corejack_config_##inst, POST_KERNEL,                        \
				  CONFIG_SPI_INIT_PRIORITY, &spi_corejack_api);

DT_INST_FOREACH_STATUS_OKAY(SPI_COREJACK_INIT)
