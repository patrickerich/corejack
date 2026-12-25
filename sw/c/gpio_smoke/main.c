#include <stdint.h>

#include "gpio.h"
#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "uart.h"

/* Checks the GPIO block through its own pins: the header pins are driven and
 * read back, so nothing may be connected to them while this runs. The other
 * pins are only inputs here, so buttons and switches can have any state. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

#define TEST_PINS GPIO_HEADER_PINS
#define EDGE_PIN  (1u << 0)
#define LEVEL_PIN (1u << 5)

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

/* Wait until the test pins have the expected level. Returns 0 on a timeout. */
static int wait_pins(uint32_t expected) {
  for (uint32_t i = 0; i < SPIN_LIMIT; i++) {
    if ((gpio_read() & TEST_PINS) == expected) {
      return 1;
    }
  }
  return 0;
}

/* Drive each pin alone, then all of them, and read the levels back. */
static int run_case_loopback(void) {
  gpio_clear(TEST_PINS);
  gpio_output_enable(TEST_PINS);

  for (uint32_t pin = 1u; (pin & TEST_PINS) != 0u; pin <<= 1) {
    gpio_set(pin);
    if (!wait_pins(pin)) {
      printf("GPIO FAIL [loopback]: pins read 0x%08x, expected 0x%08x\n",
             gpio_read() & TEST_PINS, pin);
      return 1;
    }
    gpio_clear(pin);
  }

  gpio_set(TEST_PINS);
  if (!wait_pins(TEST_PINS)) {
    printf("GPIO FAIL [loopback]: pins read 0x%08x, expected 0x%08x\n",
           gpio_read() & TEST_PINS, TEST_PINS);
    return 1;
  }
  gpio_clear(TEST_PINS);
  if (!wait_pins(0u)) {
    printf("GPIO FAIL [loopback]: pins read 0x%08x, expected 0\n",
           gpio_read() & TEST_PINS);
    return 1;
  }

  printf("GPIO case loopback: OK (pins 0x%08x)\n", TEST_PINS);
  return 0;
}

/* Expect exactly these interrupt flags, then clear them. */
static int expect_flags(const char *what, uint32_t expected) {
  uint32_t pending = gpio_intr_pending();

  if (pending != expected) {
    printf("GPIO FAIL [events]: %s: flags 0x%08x, expected 0x%08x\n", what,
           pending, expected);
    return 1;
  }
  gpio_intr_clear(pending);
  return 0;
}

/* Each trigger sets the flag of its own pin only, and the PLIC sees the
 * interrupt. The core's interrupts are still disabled. */
static int run_case_events(void) {
  int failures = 0;
  uint32_t id = 0u;

  gpio_set_trigger(EDGE_PIN, GPIO_TRIGGER_RISE);
  gpio_set(TEST_PINS);
  (void)wait_pins(TEST_PINS);
  failures += expect_flags("rise", EDGE_PIN);

  gpio_set_trigger(EDGE_PIN, GPIO_TRIGGER_FALL);
  gpio_clear(TEST_PINS);
  (void)wait_pins(0u);
  failures += expect_flags("fall", EDGE_PIN);

  /* A level sets its flag again until the level is gone. */
  gpio_set_trigger(EDGE_PIN, GPIO_TRIGGER_NONE);
  gpio_set_trigger(LEVEL_PIN, GPIO_TRIGGER_HIGH);
  gpio_set(LEVEL_PIN);
  (void)wait_pins(LEVEL_PIN);
  failures += expect_flags("high", LEVEL_PIN);
  failures += expect_flags("still high", LEVEL_PIN);

  gpio_intr_enable(LEVEL_PIN);
  for (uint32_t i = 0; i < SPIN_LIMIT && id == 0u; i++) {
    id = plic_claim();
  }
  gpio_intr_disable(LEVEL_PIN);
  if (id != PLIC_SRC_GPIO0) {
    printf("GPIO FAIL [events]: claimed source %u, expected %u\n", id,
           PLIC_SRC_GPIO0);
    failures++;
  }
  if (id != 0u) {
    plic_complete(id);
  }

  gpio_clear(LEVEL_PIN);
  (void)wait_pins(0u);
  gpio_intr_clear(LEVEL_PIN);
  failures += expect_flags("after the level", 0u);
  gpio_set_trigger(LEVEL_PIN, GPIO_TRIGGER_NONE);

  if (failures == 0) {
    printf("GPIO case events: OK (claimed source %u)\n", id);
  }
  return failures;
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
static volatile uint32_t irq_pins;

/* crt0.S vector table, used in vectored mode as in plic_smoke. */
extern const char _vectors[];

/* External-interrupt slot of the crt0 vector table. Clear the flag before
 * completing: a source that is still asserted would pend again. */
void corejack_external_vector(void) __attribute__((interrupt("machine")));
void corejack_external_vector(void) {
  uint32_t id = plic_claim();

  if (id == PLIC_SRC_GPIO0) {
    uint32_t pins = gpio_intr_pending();

    gpio_intr_clear(pins);
    irq_pins = pins;
  }
  plic_complete(id);

  irq_claimed_id = id;
  irq_count++;
}

/* Wait for the given number of interrupts. Returns 0 on a timeout. */
static int wait_irqs(uint32_t count) {
  for (uint32_t i = 0; i < SPIN_LIMIT; i++) {
    if (irq_count == count) {
      return 1;
    }
  }
  return 0;
}

/* Both edges of a pulse on one pin interrupt the core, once each. */
static int run_case_interrupt(void) {
  int ok;

  gpio_set_trigger(EDGE_PIN, GPIO_TRIGGER_RISE | GPIO_TRIGGER_FALL);
  gpio_intr_enable(EDGE_PIN);
  csr_write_mtvec((uintptr_t)_vectors | 1u);  /* vectored mode */
  csr_set_mie(MIE_MEIE);
  csr_set_mstatus(MSTATUS_MIE);

  gpio_set(EDGE_PIN);
  ok = wait_irqs(1u);
  gpio_clear(EDGE_PIN);
  ok = wait_irqs(2u) && ok;

  csr_clear_mstatus(MSTATUS_MIE);
  gpio_intr_disable(EDGE_PIN);
  gpio_set_trigger(EDGE_PIN, GPIO_TRIGGER_NONE);

  if (!ok || irq_claimed_id != PLIC_SRC_GPIO0 || irq_pins != EDGE_PIN) {
    printf("GPIO FAIL [interrupt]: %u interrupts, source %u, pins 0x%08x\n",
           irq_count, irq_claimed_id, irq_pins);
    return 1;
  }

  printf("GPIO case interrupt: OK (%u edges)\n", irq_count);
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
  printf("GPIO base: 0x%08x, %u pins\n", GPIO0_BASE, gpio_num_pins());

  plic_set_priority(PLIC_SRC_GPIO0, 1u);
  plic_set_threshold(0u);
  plic_enable(PLIC_SRC_GPIO0);

  failures += run_case_loopback();
  failures += run_case_events();
#if COREJACK_HAS_EXT_IRQ
  failures += run_case_interrupt();
#else
  printf("GPIO case interrupt: skipped (no external interrupt input)\n");
#endif

  plic_disable(PLIC_SRC_GPIO0);
  gpio_output_disable(TEST_PINS);

  if (failures != 0) {
    printf("GPIO smoke FAILED (%d error%s)\n", failures, failures == 1 ? "" : "s");
    sim_ctrl_fail(1u);
  } else {
    printf("GPIO path is alive.\n");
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
