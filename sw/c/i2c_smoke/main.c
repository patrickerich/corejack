#include <stdint.h>

#include "i2c.h"
#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "uart.h"

/* Checks the I2C controller. The simulation has a memory on the bus, which is
 * written and read back. On a board this app only addresses a device that is
 * not there, so it changes nothing and needs no device. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

#define ABSENT_ADDR 0x23u
#define MEMORY_ADDR 0x50u
#define TEST_BYTES  4u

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
  static const uint32_t speeds[] = {100000u, 400000u};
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
    printf("I2C case memory: skipped (only in simulation)\n");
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
