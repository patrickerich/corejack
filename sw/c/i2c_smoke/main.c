#include <stdint.h>

#include "gpio.h"
#include "i2c.h"
#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "uart.h"

/* Checks the I2C controller. The simulation has a memory on the bus, which is
 * written and read back. The AXKU5 has a temperature sensor and an EEPROM; the
 * EEPROM is only read. On the Arty, two wires from the I2C pins to GPIO 0 and 1
 * let this app play the device itself. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

#define ABSENT_ADDR 0x23u
#define MEMORY_ADDR 0x50u
#define TEST_BYTES  4u

/* Devices on the AXKU5. The sensor's hysteresis register is volatile. */
#define SENSOR_ADDR        0x48u
#define SENSOR_TEMPERATURE 0u
#define SENSOR_HYSTERESIS  2u
#define SENSOR_TEST_VALUE  0x2a80u
#define EEPROM_ADDR        0x50u
#define EEPROM_BYTES       16u

/* The device that this app plays: slow enough for every core to follow. */
#define SCL_PIN     (1u << 0)
#define SDA_PIN     (1u << 1)
#define WIRES_ADDR  0x2au
#define WIRES_SPEED 1000u
#define LINE_LIMIT  20000u  /* polls of a line, longer than one SCL period */

static const uint32_t speeds[] = {100000u, 400000u};

static int str_eq(const char *lhs, const char *rhs) {
  while (*lhs != '\0' && *rhs != '\0') {
    if (*lhs != *rhs) {
      return 0;
    }
    lhs++;
    rhs++;
  }

  return *lhs == *rhs;
}

/* Without a device at the address, nobody acknowledges it. */
static int run_case_absent(void) {
  static const uint8_t data = 0u;
  i2c_result_t write_result;
  i2c_result_t read_result;
  uint8_t received;

  i2c_init(100000u);
  write_result = i2c_write(ABSENT_ADDR, &data, 1u);
  read_result = i2c_read(ABSENT_ADDR, &received, 1u);
  if (write_result != I2C_NACK || read_result != I2C_NACK) {
    printf("I2C FAIL [absent]: results %d and %d, expected %d\n", write_result,
           read_result, I2C_NACK);
    return 1;
  }
  printf("I2C case absent: OK (no answer from 0x%02x)\n", ABSENT_ADDR);
  return 0;
}

/* Free a device that was left in the middle of a read: nine clocks and a STOP.
 * This also works when nothing is stuck. Runs after a NACK, which must not show
 * up in the results. */
static int run_case_recovery(void) {
  i2c_result_t read_result;
  i2c_result_t stop_result;

  i2c_command(COREJACK_I2C_COMMAND_READ_MASK | COREJACK_I2C_COMMAND_NACK_MASK, 0u);
  read_result = i2c_wait();
  i2c_command(COREJACK_I2C_COMMAND_STOP_MASK, 0u);
  stop_result = i2c_wait();
  if (read_result != I2C_OK || stop_result != I2C_OK) {
    printf("I2C FAIL [recovery]: results %d and %d, expected %d\n", read_result,
           stop_result, I2C_OK);
    return 1;
  }
  printf("I2C case recovery: OK\n");
  return 0;
}

/* Write a few bytes and read them back, at both speeds. */
static int run_case_memory(void) {
  uint8_t tx[1u + TEST_BYTES];
  uint8_t rx[TEST_BYTES];
  i2c_result_t write_result;
  i2c_result_t read_result;

  for (uint32_t speed = 0u; speed < 2u; speed++) {
    i2c_init(speeds[speed]);
    tx[0] = (uint8_t)(3u + 5u * speed);  /* address within the memory */
    for (uint32_t i = 0u; i < TEST_BYTES; i++) {
      tx[1u + i] = (uint8_t)(0x35u + 0x4bu * i + 0x1du * speed);
      rx[i] = 0u;
    }
    write_result = i2c_write(MEMORY_ADDR, tx, sizeof(tx));
    read_result = i2c_write_read(MEMORY_ADDR, tx, 1u, rx, TEST_BYTES);
    if (write_result != I2C_OK || read_result != I2C_OK) {
      printf("I2C FAIL [memory]: results %d and %d at %u Hz\n", write_result,
             read_result, speeds[speed]);
      return 1;
    }
    for (uint32_t i = 0u; i < TEST_BYTES; i++) {
      if (rx[i] != tx[1u + i]) {
        printf("I2C FAIL [memory]: byte %u is 0x%02x, expected 0x%02x\n", i, rx[i],
               tx[1u + i]);
        return 1;
      }
    }
  }
  printf("I2C case memory: OK (%u bytes at 2 speeds)\n", TEST_BYTES);
  return 0;
}

/* Print the addresses that answer. Only the address is sent, so this changes
 * nothing in the devices. */
static void scan(void) {
  uint32_t found = 0u;

  i2c_init(100000u);
  printf("I2C devices:");
  for (uint32_t addr = 0x08u; addr < 0x78u; addr++) {
    if (i2c_write((uint8_t)addr, 0, 0u) == I2C_OK) {
      printf(" 0x%02x", addr);
      found++;
    }
  }
  printf(found == 0u ? " none\n" : "\n");
}

static i2c_result_t sensor_read(uint8_t reg, uint32_t *value) {
  uint8_t data[2] = {0u, 0u};
  i2c_result_t result = i2c_write_read(SENSOR_ADDR, &reg, 1u, data, 2u);

  *value = (uint32_t)data[0] << 8 | data[1];
  return result;
}

static i2c_result_t sensor_write(uint8_t reg, uint32_t value) {
  uint8_t data[3] = {reg, (uint8_t)(value >> 8), (uint8_t)value};

  return i2c_write(SENSOR_ADDR, data, sizeof(data));
}

/* Read the temperature, and change a register of the sensor and restore it. */
static int run_case_sensor(void) {
  for (uint32_t speed = 0u; speed < 2u; speed++) {
    uint32_t temperature;
    uint32_t saved;
    uint32_t changed;
    uint32_t restored;
    int errors = 0;

    i2c_init(speeds[speed]);
    errors += sensor_read(SENSOR_TEMPERATURE, &temperature) != I2C_OK;
    errors += sensor_read(SENSOR_HYSTERESIS, &saved) != I2C_OK;
    if (errors == 0) {
      errors += sensor_write(SENSOR_HYSTERESIS, SENSOR_TEST_VALUE) != I2C_OK;
      errors += sensor_read(SENSOR_HYSTERESIS, &changed) != I2C_OK;
      errors += sensor_write(SENSOR_HYSTERESIS, saved) != I2C_OK;
      errors += sensor_read(SENSOR_HYSTERESIS, &restored) != I2C_OK;
    }
    if (errors != 0) {
      printf("I2C FAIL [sensor]: %d transfers failed at %u Hz\n", errors, speeds[speed]);
      return 1;
    }
    /* The high byte is in degrees Celsius. */
    if (temperature >> 8 == 0u || temperature >> 8 > 100u ||
        changed != SENSOR_TEST_VALUE || restored != saved) {
      printf("I2C FAIL [sensor]: temperature 0x%04x, register 0x%04x, 0x%04x, 0x%04x\n",
             temperature, saved, changed, restored);
      return 1;
    }
    printf("I2C case sensor: OK (%u degrees Celsius at %u Hz)\n", temperature >> 8,
           speeds[speed]);
  }
  return 0;
}

/* Read the start of the EEPROM in one transfer and byte by byte. */
static int run_case_eeprom(void) {
  uint8_t block[EEPROM_BYTES];
  uint8_t single;

  for (uint32_t speed = 0u; speed < 2u; speed++) {
    uint8_t addr = 0u;

    i2c_init(speeds[speed]);
    if (i2c_write_read(EEPROM_ADDR, &addr, 1u, block, EEPROM_BYTES) != I2C_OK) {
      printf("I2C FAIL [eeprom]: no answer at %u Hz\n", speeds[speed]);
      return 1;
    }
    for (; addr < EEPROM_BYTES; addr++) {
      if (i2c_write_read(EEPROM_ADDR, &addr, 1u, &single, 1u) != I2C_OK ||
          single != block[addr]) {
        printf("I2C FAIL [eeprom]: byte %u differs at %u Hz\n", addr, speeds[speed]);
        return 1;
      }
    }
  }
  printf("I2C case eeprom: OK (%u bytes at 2 speeds, starts with 0x%02x 0x%02x)\n",
         EEPROM_BYTES, block[0], block[1]);
  return 0;
}

/* The played device pulls a line low by driving its pin, whose output is 0. */
static void line_pull(uint32_t pin) {
  gpio_output_enable(pin);
}

static void line_release(uint32_t pin) {
  gpio_output_disable(pin);
}

/* Wait until a line is high (pin) or low (0). Returns 0 on a timeout. */
static int line_wait(uint32_t pin, uint32_t level) {
  for (uint32_t i = 0u; i < LINE_LIMIT; i++) {
    if ((gpio_read() & pin) == level) {
      return 1;
    }
  }
  return 0;
}

/* Wait for a START, which can be a repeated one. */
static void device_start(void) {
  (void)line_wait(SCL_PIN, SCL_PIN);
  (void)line_wait(SDA_PIN, 0u);
}

/* Receive a byte. Stretches the clock halfway if asked to. */
static uint32_t device_receive(int ack, int stretch) {
  uint32_t data = 0u;

  for (uint32_t i = 0u; i < 8u; i++) {
    (void)line_wait(SCL_PIN, 0u);
    if (stretch && i == 4u) {
      line_pull(SCL_PIN);
      (void)line_wait(SCL_PIN, SCL_PIN);  /* waits LINE_LIMIT polls */
      line_release(SCL_PIN);
    }
    (void)line_wait(SCL_PIN, SCL_PIN);
    data = data << 1 | ((gpio_read() & SDA_PIN) != 0u ? 1u : 0u);
  }
  (void)line_wait(SCL_PIN, 0u);
  if (ack) {
    line_pull(SDA_PIN);
  }
  (void)line_wait(SCL_PIN, SCL_PIN);
  (void)line_wait(SCL_PIN, 0u);
  line_release(SDA_PIN);
  return data;
}

/* Send a byte. Returns whether the controller acknowledged it. */
static uint32_t device_send(uint32_t data) {
  uint32_t ack;

  for (uint32_t i = 0u; i < 8u; i++) {
    (void)line_wait(SCL_PIN, 0u);
    if ((data << i & 0x80u) != 0u) {
      line_release(SDA_PIN);
    } else {
      line_pull(SDA_PIN);
    }
    (void)line_wait(SCL_PIN, SCL_PIN);
  }
  (void)line_wait(SCL_PIN, 0u);
  line_release(SDA_PIN);
  (void)line_wait(SCL_PIN, SCL_PIN);
  ack = (gpio_read() & SDA_PIN) == 0u ? 1u : 0u;
  (void)line_wait(SCL_PIN, 0u);
  return ack;
}

static int wires_expect(const char *what, uint32_t got, uint32_t expected) {
  if (got != expected) {
    printf("I2C FAIL [wires]: %s: 0x%02x, expected 0x%02x\n", what, got, expected);
    return 1;
  }
  return 0;
}

static uint32_t rxdata(void) {
  return *(volatile uint32_t *)(uintptr_t)(I2C0_BASE + COREJACK_I2C_RXDATA_OFFSET);
}

/* Play a device through the GPIO pins, over two wires. */
static int run_case_wires(void) {
  const uint32_t start_write = COREJACK_I2C_COMMAND_START_MASK | COREJACK_I2C_COMMAND_WRITE_MASK;
  int failures = 0;
  int connected;
  uint32_t data;

  i2c_init(WIRES_SPEED);
  gpio_output_disable(SCL_PIN | SDA_PIN);
  gpio_clear(SCL_PIN | SDA_PIN);

  /* Drive the pins only if they follow the I2C lines: both high, and both low
   * once a START has been sent. The header pins read 0 without wires. */
  connected = (gpio_read() & (SCL_PIN | SDA_PIN)) == (SCL_PIN | SDA_PIN);
  i2c_command(start_write, WIRES_ADDR << 1);
  if (connected) {
    connected = line_wait(SDA_PIN, 0u) && line_wait(SCL_PIN, 0u);
  }
  if (!connected) {
    (void)i2c_wait();
    i2c_command(COREJACK_I2C_COMMAND_STOP_MASK, 0u);
    (void)i2c_wait();
    printf("I2C case wires: skipped (GPIO 0 and 1 are not wired to SCL and SDA)\n");
    return 0;
  }

  data = device_receive(1, 0);
  failures += wires_expect("address", data, WIRES_ADDR << 1);
  failures += wires_expect("address result", (uint32_t)i2c_wait(), I2C_OK);

  i2c_command(COREJACK_I2C_COMMAND_WRITE_MASK, 0xa5u);
  data = device_receive(1, 1);
  failures += wires_expect("stretched byte", data, 0xa5u);
  failures += wires_expect("stretched result", (uint32_t)i2c_wait(), I2C_OK);

  i2c_command(COREJACK_I2C_COMMAND_WRITE_MASK, 0x5au);
  data = device_receive(0, 0);
  failures += wires_expect("refused byte", data, 0x5au);
  failures += wires_expect("refused result", (uint32_t)i2c_wait(), I2C_NACK);

  i2c_command(start_write, WIRES_ADDR << 1 | 1u);
  device_start();
  data = device_receive(1, 0);
  failures += wires_expect("read address", data, WIRES_ADDR << 1 | 1u);
  failures += wires_expect("read address result", (uint32_t)i2c_wait(), I2C_OK);

  i2c_command(COREJACK_I2C_COMMAND_READ_MASK, 0u);
  data = device_send(0x3cu);
  failures += wires_expect("first ACK", data, 1u);
  failures += wires_expect("first read result", (uint32_t)i2c_wait(), I2C_OK);
  failures += wires_expect("first read byte", rxdata(), 0x3cu);

  i2c_command(COREJACK_I2C_COMMAND_READ_MASK | COREJACK_I2C_COMMAND_NACK_MASK, 0u);
  data = device_send(0xc3u);
  failures += wires_expect("last ACK", data, 0u);
  failures += wires_expect("last read result", (uint32_t)i2c_wait(), I2C_OK);
  failures += wires_expect("last read byte", rxdata(), 0xc3u);

  /* STOP: SDA rises while SCL is high. */
  i2c_command(COREJACK_I2C_COMMAND_STOP_MASK, 0u);
  (void)line_wait(SCL_PIN, SCL_PIN);
  failures += wires_expect("SDA before STOP", gpio_read() & SDA_PIN, 0u);
  failures += wires_expect("STOP result", (uint32_t)i2c_wait(), I2C_OK);
  failures += wires_expect("lines after STOP", gpio_read() & (SCL_PIN | SDA_PIN),
                           SCL_PIN | SDA_PIN);

  /* A device that never releases SCL: the driver gives up and lets go. */
  i2c_command(start_write, WIRES_ADDR << 1);
  device_start();
  (void)line_wait(SCL_PIN, 0u);
  line_pull(SCL_PIN);
  failures += wires_expect("endless stretch result", (uint32_t)i2c_wait(), I2C_TIMEOUT);
  line_release(SCL_PIN);
  failures += wires_expect("lines after a timeout",
                           (uint32_t)(line_wait(SCL_PIN, SCL_PIN) && line_wait(SDA_PIN, SDA_PIN)),
                           1u);

  if (failures == 0) {
    printf("I2C case wires: OK (5 bytes, stretching, NACK, timeout)\n");
  }
  return failures;
}

/* The end of a command has to reach the PLIC. The core's interrupts are still
 * disabled. */
static int run_case_events(void) {
  uint32_t early;
  uint32_t id = 0u;

  i2c_init(400000u);
  i2c_intr_enable();
  early = plic_claim();
  i2c_command(COREJACK_I2C_COMMAND_START_MASK | COREJACK_I2C_COMMAND_WRITE_MASK |
                  COREJACK_I2C_COMMAND_STOP_MASK,
              ABSENT_ADDR << 1);
  for (uint32_t i = 0u; i < SPIN_LIMIT && id == 0u; i++) {
    id = plic_claim();
  }
  i2c_intr_disable();
  i2c_intr_clear();
  if (id != 0u) {
    plic_complete(id);
  }
  if (early != 0u || id != PLIC_SRC_I2C0) {
    printf("I2C FAIL [events]: claimed source %u and then %u, expected 0 and %u\n",
           early, id, PLIC_SRC_I2C0);
    return 1;
  }
  printf("I2C case events: OK (claimed source %u)\n", id);
  return 0;
}

#if COREJACK_HAS_EXT_IRQ
static inline void csr_write_mtvec(uintptr_t value) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrw mtvec, %0\n"
                   ".option pop" : : "r"(value));
}

static inline void csr_set_mie(uintptr_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrs mie, %0\n"
                   ".option pop" : : "r"(mask));
}

static inline void csr_set_mstatus(uintptr_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrs mstatus, %0\n"
                   ".option pop" : : "r"(mask));
}

static inline void csr_clear_mstatus(uintptr_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrc mstatus, %0\n"
                   ".option pop" : : "r"(mask));
}

static volatile uint32_t irq_count;
static volatile uint32_t irq_claimed_id;
static volatile i2c_result_t irq_address_result;

/* crt0.S vector table, used in vectored mode as in plic_smoke. */
extern const char _vectors[];

/* External-interrupt slot of the crt0 vector table. The first interrupt follows
 * the address: send the STOP. The second one follows the STOP. */
void corejack_external_vector(void) __attribute__((interrupt("machine")));
void corejack_external_vector(void) {
  uint32_t id = plic_claim();

  if (id == PLIC_SRC_I2C0) {
    if (irq_count == 0u) {
      irq_address_result = i2c_wait();
      i2c_command(COREJACK_I2C_COMMAND_STOP_MASK, 0u);
    } else {
      i2c_intr_clear();
    }
  }
  plic_complete(id);

  irq_claimed_id = id;
  irq_count++;
}

/* The interrupt handler finishes what the main program starts. */
static int run_case_interrupt(void) {
  i2c_init(400000u);
  i2c_intr_enable();
  csr_write_mtvec((uintptr_t)_vectors | 1u);  /* vectored mode */
  csr_set_mie(MIE_MEIE);
  csr_set_mstatus(MSTATUS_MIE);

  i2c_command(COREJACK_I2C_COMMAND_START_MASK | COREJACK_I2C_COMMAND_WRITE_MASK,
              ABSENT_ADDR << 1);
  for (uint32_t i = 0u; i < SPIN_LIMIT && irq_count < 2u; i++) {
    __asm__ volatile("");
  }

  csr_clear_mstatus(MSTATUS_MIE);
  i2c_intr_disable();

  if (irq_count != 2u || irq_claimed_id != PLIC_SRC_I2C0 ||
      irq_address_result != I2C_NACK) {
    printf("I2C FAIL [interrupt]: %u interrupts, source %u, result %d\n", irq_count,
           irq_claimed_id, irq_address_result);
    return 1;
  }
  printf("I2C case interrupt: OK (%u interrupts)\n", irq_count);
  return 0;
}
#endif

int main(void) {
  int failures = 0;

  uart_init(UART0_BASE, COREJACK_CORE_CLK_HZ, COREJACK_UART_BAUD);
  printf("=== CoreJack SoC Demo ===\n");
  printf("Target: %s\n", COREJACK_TARGET);
  printf("Core: %s\n", COREJACK_CORE);
  if (str_eq(COREJACK_TARGET, "fpga")) {
    printf("Board: %s\n", COREJACK_BOARD);
  }
  printf("I2C base: 0x%08x\n", I2C0_BASE);

  plic_set_priority(PLIC_SRC_I2C0, 1u);
  plic_set_threshold(0u);
  plic_enable(PLIC_SRC_I2C0);

  failures += run_case_absent();
  failures += run_case_recovery();
  if (str_eq(COREJACK_TARGET, "sim")) {
    failures += run_case_memory();
  } else {
    scan();
    if (str_eq(COREJACK_BOARD, "axku5")) {
      failures += run_case_sensor();
      failures += run_case_eeprom();
    }
    failures += run_case_wires();
  }
  failures += run_case_events();
#if COREJACK_HAS_EXT_IRQ
  failures += run_case_interrupt();
#else
  printf("I2C case interrupt: skipped (no external interrupt input)\n");
#endif

  plic_disable(PLIC_SRC_I2C0);

  if (failures != 0) {
    printf("I2C smoke FAILED (%d error%s)\n", failures, failures == 1 ? "" : "s");
    sim_ctrl_fail(1u);
  } else {
    printf("I2C controller is alive.\n");
    if (str_eq(COREJACK_TARGET, "sim")) {
      printf("UART and sim_ctrl path are alive.\n");
    } else if (COREJACK_HAS_JTAG_DEBUG) {
      printf("UART and JTAG debug path are alive.\n");
    } else {
      printf("UART path is alive.\n");
    }
    sim_ctrl_pass();
  }

  while (1) {
#if COREJACK_HAS_WFI
    __asm__ volatile("wfi");
#else
    __asm__ volatile("");
#endif
  }

  return 0;
}
