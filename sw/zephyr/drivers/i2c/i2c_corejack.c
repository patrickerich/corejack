/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Zephyr I2C driver for the CoreJack I2C controller (rtl/platform/soc_i2c.sv,
 * registers in rdl/platform/i2c.rdl).
 *
 * The registers are those of the OpenCores and SiFive controllers, but Zephyr's
 * driver for them waits forever if a device holds SCL low, does not send a STOP
 * after an error, and reads data from a device that did not answer.
 *
 * The controller carries out one command at a time: an address or data byte,
 * with the START before it and the STOP after it. A transfer polls for the end of
 * each command and keeps the calling thread busy: at 25 MHz, handling an interrupt
 * takes longer than a byte at 400 kHz. There is no target mode.
 */

#define DT_DRV_COMPAT corejack_i2c

#include <zephyr/device.h>
#include <zephyr/drivers/i2c.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/sys_io.h>
#include <zephyr/sys/util.h>

LOG_MODULE_REGISTER(i2c_corejack, CONFIG_I2C_LOG_LEVEL);

#include "corejack_regs.h"
#include "i2c-priv.h"

#define CMD_START COREJACK_I2C_COMMAND_START_MASK
#define CMD_STOP  COREJACK_I2C_COMMAND_STOP_MASK
#define CMD_WRITE COREJACK_I2C_COMMAND_WRITE_MASK
#define CMD_READ  COREJACK_I2C_COMMAND_READ_MASK
#define CMD_NACK  COREJACK_I2C_COMMAND_NACK_MASK

/* How long a transfer may take: a fixed part, in which another controller can
 * finish, and 1 ms per byte. A byte takes 0.1 ms at 100 kHz, so a device has
 * plenty of time to stretch the clock. */
#define TIMEOUT_BASE_MS     100U
#define TIMEOUT_RECOVERY_MS 10U
/* Reading the time takes much longer than reading the status. */
#define POLLS_PER_TIME_CHECK 256U

struct i2c_corejack_config {
	uintptr_t base;
	uint32_t input_clock;
	uint32_t bitrate;
};

struct i2c_corejack_data {
	struct k_sem lock; /* held during a transfer */
	uint32_t dev_config;
};

static inline uint32_t i2c_corejack_read(const struct device *dev, uint32_t reg)
{
	const struct i2c_corejack_config *cfg = dev->config;

	return sys_read32(cfg->base + reg);
}

static inline void i2c_corejack_write(const struct device *dev, uint32_t reg, uint32_t value)
{
	const struct i2c_corejack_config *cfg = dev->config;

	sys_write32(value, cfg->base + reg);
}

/* Enable the controller again without its interrupt. This ends a command under way
 * and releases both lines. */
static void i2c_corejack_restart(const struct device *dev)
{
	i2c_corejack_write(dev, COREJACK_I2C_CONTROL_OFFSET, 0U);
	i2c_corejack_write(dev, COREJACK_I2C_CONTROL_OFFSET, COREJACK_I2C_CONTROL_ENABLE_MASK);
}

/* Carry out one command. After an error, the bus is free again. */
static int i2c_corejack_command(const struct device *dev, uint32_t command, k_timepoint_t end)
{
	uint32_t polls = 0U;
	uint32_t status;

	i2c_corejack_write(dev, COREJACK_I2C_COMMAND_OFFSET, command);
	while (true) {
		/* Before the status: other threads may run for long in between. */
		bool expired = ++polls % POLLS_PER_TIME_CHECK == 0U && sys_timepoint_expired(end);

		status = i2c_corejack_read(dev, COREJACK_I2C_STATUS_OFFSET);
		if ((status & COREJACK_I2C_STATUS_IN_PROGRESS_MASK) == 0U) {
			break;
		}
		if (expired) {
			/* A device holds SCL low, or the bus did not become free. */
			i2c_corejack_restart(dev);
			return -ETIMEDOUT;
		}
	}

	if ((status & COREJACK_I2C_STATUS_ARBITRATION_LOST_MASK) != 0U) {
		return -EIO; /* the controller has already released the bus */
	}
	if ((command & CMD_WRITE) != 0U && (status & COREJACK_I2C_STATUS_NACK_MASK) != 0U) {
		if ((command & CMD_STOP) == 0U) {
			(void)i2c_corejack_command(dev, CMD_STOP, end);
		}
		return -EIO;
	}
	return 0;
}

/* Whether a message begins with a START and the address, or continues prev. */
static bool i2c_corejack_needs_start(const struct i2c_msg *prev, const struct i2c_msg *msg)
{
	return (msg->flags & I2C_MSG_RESTART) != 0U || (prev->flags & I2C_MSG_STOP) != 0U ||
	       ((prev->flags ^ msg->flags) & I2C_MSG_RW_MASK) != 0U;
}

/* Send START and the address. */
static int i2c_corejack_address(const struct device *dev, const struct i2c_msg *msg, uint16_t addr,
				k_timepoint_t end)
{
	bool stop = msg->len == 0U && (msg->flags & I2C_MSG_STOP) != 0U;

	i2c_corejack_write(dev, COREJACK_I2C_TXDATA_OFFSET,
			   (uint32_t)addr << 1 | (i2c_is_read_op(msg) ? 1U : 0U));
	return i2c_corejack_command(dev, CMD_START | CMD_WRITE | (stop ? CMD_STOP : 0U), end);
}

/* Send or receive the data of a message. The device has to stop sending after the
 * last byte unless the next message continues the read. */
static int i2c_corejack_data(const struct device *dev, const struct i2c_msg *msg, bool continues,
			     k_timepoint_t end)
{
	int ret = 0;

	for (uint32_t i = 0U; i < msg->len && ret == 0; i++) {
		bool last = i == msg->len - 1U;
		uint32_t stop = last && (msg->flags & I2C_MSG_STOP) != 0U ? CMD_STOP : 0U;

		if (i2c_is_read_op(msg)) {
			ret = i2c_corejack_command(
				dev, CMD_READ | stop | (last && !continues ? CMD_NACK : 0U), end);
			msg->buf[i] = (uint8_t)i2c_corejack_read(dev, COREJACK_I2C_RXDATA_OFFSET);
		} else {
			i2c_corejack_write(dev, COREJACK_I2C_TXDATA_OFFSET, msg->buf[i]);
			ret = i2c_corejack_command(dev, CMD_WRITE | stop, end);
		}
	}
	return ret;
}

static int i2c_corejack_transfer(const struct device *dev, struct i2c_msg *msgs, uint8_t num_msgs,
				 uint16_t addr)
{
	struct i2c_corejack_data *data = dev->data;
	uint32_t timeout_ms = TIMEOUT_BASE_MS;
	k_timepoint_t end;
	int ret = 0;

	if (addr > 0x7FU) {
		return -EINVAL;
	}
	for (uint8_t i = 0U; i < num_msgs; i++) {
		if ((msgs[i].flags & I2C_MSG_ADDR_10_BITS) != 0U) {
			return -ENOTSUP;
		}
		/* Without data, there is only the address: a device that answers a read
		 * would already drive SDA, and could block the STOP. */
		if (msgs[i].len == 0U &&
		    (i2c_is_read_op(&msgs[i]) ||
		     (i > 0U && !i2c_corejack_needs_start(&msgs[i - 1U], &msgs[i])))) {
			return -EINVAL;
		}
		timeout_ms += msgs[i].len;
	}

	k_sem_take(&data->lock, K_FOREVER);
	end = sys_timepoint_calc(K_MSEC(timeout_ms));
	for (uint8_t i = 0U; i < num_msgs && ret == 0; i++) {
		bool continues = i + 1U < num_msgs &&
				 !i2c_corejack_needs_start(&msgs[i], &msgs[i + 1U]);

		if (i == 0U || i2c_corejack_needs_start(&msgs[i - 1U], &msgs[i])) {
			ret = i2c_corejack_address(dev, &msgs[i], addr, end);
		}
		if (ret == 0) {
			ret = i2c_corejack_data(dev, &msgs[i], continues, end);
		}
	}
	k_sem_give(&data->lock);
	return ret;
}

static int i2c_corejack_configure(const struct device *dev, uint32_t dev_config)
{
	const struct i2c_corejack_config *cfg = dev->config;
	struct i2c_corejack_data *data = dev->data;
	uint32_t bitrate;
	uint32_t prescale;

	if ((dev_config & I2C_MODE_CONTROLLER) == 0U || (dev_config & I2C_ADDR_10_BITS) != 0U) {
		return -ENOTSUP;
	}
	switch (I2C_SPEED_GET(dev_config)) {
	case I2C_SPEED_STANDARD:
		bitrate = I2C_BITRATE_STANDARD;
		break;
	case I2C_SPEED_FAST:
		bitrate = I2C_BITRATE_FAST;
		break;
	default:
		return -ENOTSUP;
	}
	/* Rounded up, so that SCL is never too fast. */
	prescale = DIV_ROUND_UP(cfg->input_clock, 5U * bitrate) - 1U;

	k_sem_take(&data->lock, K_FOREVER);
	/* The prescaler may only change while the controller is disabled. */
	i2c_corejack_write(dev, COREJACK_I2C_CONTROL_OFFSET, 0U);
	i2c_corejack_write(dev, COREJACK_I2C_PRESCALE_LOW_OFFSET, prescale & 0xFFU);
	i2c_corejack_write(dev, COREJACK_I2C_PRESCALE_HIGH_OFFSET, prescale >> 8);
	i2c_corejack_restart(dev);
	data->dev_config = dev_config;
	k_sem_give(&data->lock);
	return 0;
}

static int i2c_corejack_get_config(const struct device *dev, uint32_t *dev_config)
{
	struct i2c_corejack_data *data = dev->data;

	*dev_config = data->dev_config;
	return 0;
}

/* Free a device that was interrupted while it sent data and still holds SDA low:
 * nine SCL pulses without a START, and a STOP. */
static int i2c_corejack_recover_bus(const struct device *dev)
{
	struct i2c_corejack_data *data = dev->data;
	k_timepoint_t end;
	int ret;

	k_sem_take(&data->lock, K_FOREVER);
	i2c_corejack_restart(dev);
	end = sys_timepoint_calc(K_MSEC(TIMEOUT_RECOVERY_MS));
	ret = i2c_corejack_command(dev, CMD_READ | CMD_NACK, end);
	if (ret == 0) {
		ret = i2c_corejack_command(dev, CMD_STOP, end);
	}
	k_sem_give(&data->lock);
	return ret == 0 ? 0 : -EBUSY;
}

static int i2c_corejack_init(const struct device *dev)
{
	const struct i2c_corejack_config *cfg = dev->config;
	struct i2c_corejack_data *data = dev->data;
	int ret;

	k_sem_init(&data->lock, 1, 1);
	ret = i2c_corejack_configure(dev, I2C_MODE_CONTROLLER | i2c_map_dt_bitrate(cfg->bitrate));
	if (ret < 0) {
		return ret;
	}
	/* The program before this one may have ended in the middle of a transfer. */
	if (i2c_corejack_recover_bus(dev) < 0) {
		LOG_WRN("%s: a device holds the bus", dev->name);
	}
	return 0;
}

static DEVICE_API(i2c, i2c_corejack_api) = {
	.configure = i2c_corejack_configure,
	.get_config = i2c_corejack_get_config,
	.transfer = i2c_corejack_transfer,
#ifdef CONFIG_I2C_RTIO
	.iodev_submit = i2c_iodev_submit_fallback,
#endif
	.recover_bus = i2c_corejack_recover_bus,
};

#define I2C_COREJACK_INIT(inst)                                                                    \
	static const struct i2c_corejack_config i2c_corejack_config_##inst = {                     \
		.base = DT_INST_REG_ADDR(inst),                                                    \
		.input_clock = DT_INST_PROP(inst, input_clock_frequency),                          \
		.bitrate = DT_INST_PROP(inst, clock_frequency),                                    \
	};                                                                                         \
	static struct i2c_corejack_data i2c_corejack_data_##inst;                                  \
	I2C_DEVICE_DT_INST_DEFINE(inst, i2c_corejack_init, NULL, &i2c_corejack_data_##inst,        \
				  &i2c_corejack_config_##inst, POST_KERNEL,                        \
				  CONFIG_I2C_INIT_PRIORITY, &i2c_corejack_api);

DT_INST_FOREACH_STATUS_OKAY(I2C_COREJACK_INIT)
