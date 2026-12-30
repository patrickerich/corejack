zephyr_sources(
  ${ZEPHYR_BASE}/soc/common/riscv-privileged/soc_irq.S
  ${ZEPHYR_BASE}/soc/common/riscv-privileged/vector.S
)
zephyr_sources_ifdef(CONFIG_SOC_COREJACK_SERV spin_cpu_idle.c)
zephyr_sources_ifdef(CONFIG_SOC_COREJACK_VEER_EL2 veer_el2_reset_hook.S)

# sw/common holds the generated register header, shared with bare-metal software.
zephyr_include_directories(. ../../../../common)

# CoreJack's iDMA driver, built when the app enables DMA and the devicetree has
# the iDMA (every board except SERV's).
if(CONFIG_DMA AND CONFIG_DT_HAS_COREJACK_IDMA_ENABLED)
  zephyr_sources(${CMAKE_CURRENT_LIST_DIR}/../../../drivers/dma/dma_corejack_idma.c)
endif()

# CoreJack's GPIO driver, built when the app enables GPIO.
if(CONFIG_GPIO AND CONFIG_DT_HAS_COREJACK_GPIO_ENABLED)
  zephyr_sources(${CMAKE_CURRENT_LIST_DIR}/../../../drivers/gpio/gpio_corejack.c)
endif()

# CoreJack's SPI driver, built when the app enables SPI. Like Zephyr's own SPI
# drivers, it uses the spi_context.h that is private to them.
if(CONFIG_SPI AND CONFIG_DT_HAS_COREJACK_SPI_ENABLED)
  zephyr_sources(${CMAKE_CURRENT_LIST_DIR}/../../../drivers/spi/spi_corejack.c)
  zephyr_include_directories(${ZEPHYR_BASE}/drivers/spi)
endif()

# CoreJack's I2C driver, built when the app enables I2C. It uses the i2c-priv.h that
# is private to Zephyr's own drivers.
if(CONFIG_I2C AND CONFIG_DT_HAS_COREJACK_I2C_ENABLED)
  zephyr_sources(${CMAKE_CURRENT_LIST_DIR}/../../../drivers/i2c/i2c_corejack.c)
  zephyr_include_directories(${ZEPHYR_BASE}/drivers/i2c)
endif()

# CoreJack's CRC driver, built when the app enables CRC.
if(CONFIG_CRC_DRIVER AND CONFIG_DT_HAS_COREJACK_CRC_ENABLED)
  zephyr_sources(${CMAKE_CURRENT_LIST_DIR}/../../../drivers/crc/crc_corejack.c)
endif()

set(SOC_LINKER_SCRIPT ${ZEPHYR_BASE}/include/zephyr/arch/riscv/common/linker.ld CACHE INTERNAL "")
