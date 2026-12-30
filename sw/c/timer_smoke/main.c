#include <stdint.h>

#include "gpio.h"
#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "timer.h"
#include "uart.h"

/* Checks the timers against the CLINT's clock, and their interrupts. It measures
 * a PWM signal through GPIO 2, which the simulation connects to the PWM output of
 * timer 0. On a board this takes a wire, and the case is skipped without it. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

#define MTIME_LO              (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)
#define CYCLES_PER_MTIME_TICK 2u

/* Long enough for the slowest core to follow each event. */
#define TEST_PERIOD  20000u
#define TEST_PERIODS 4u
#define TOLERANCE    (TEST_PERIOD / 5u)

#define PWM_TIMER 0u
#define PWM_PIN   (1u << 2)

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

/* Return the low half of the CLINT's clock in core clock cycles. */
static uint32_t cycles_now(void) {
  return *(volatile const uint32_t *)(uintptr_t)MTIME_LO * CYCLES_PER_MTIME_TICK;
}

/* Wait for the event of a counter and clear it. Returns 0 on a timeout. */
static int wait_event(uint32_t timer, uint32_t counter) {
  for (uint32_t i = 0u; i < SPIN_LIMIT; i++) {
    if (timer_event(timer, counter)) {
      timer_clear(timer, counter);
      return 1;
    }
  }
  return 0;
}

static int near(uint32_t value, uint32_t expected) {
  return value + TOLERANCE >= expected && value <= expected + TOLERANCE;
}

/* A periodic counter and a single event, timed with the CLINT. */
static int run_case_time(void) {
  uint32_t start = cycles_now();
  uint32_t periodic;
  uint32_t once;
  int events = 1;

  timer_start_periodic(0u, 0u, TEST_PERIOD);
  for (uint32_t i = 0u; i < TEST_PERIODS; i++) {
    events &= wait_event(0u, 0u);
  }
  periodic = cycles_now() - start;
  timer_stop(0u, 0u);

  start = cycles_now();
  timer_start_once(0u, 1u, TEST_PERIOD);
  events &= wait_event(0u, 1u);
  once = cycles_now() - start;
  while (cycles_now() - start < 2u * TEST_PERIOD + TOLERANCE) {
  }
  if (!events || !near(periodic, TEST_PERIODS * TEST_PERIOD) || !near(once, TEST_PERIOD) ||
      timer_event(0u, 1u) || timer_remaining(0u, 1u) != 0u) {
    printf("Timer FAIL [time]: %u and %u cycles, expected %u and %u, once\n", periodic, once,
           TEST_PERIODS * TEST_PERIOD, TEST_PERIOD);
    return 1;
  }
  timer_stop(0u, 1u);
  printf("Timer case time: OK (%u and %u cycles)\n", periodic, once);
  return 0;
}

/* Both counters of every timer have to reach the PLIC, on their own source. The
 * core's interrupts are still disabled. */
static int run_case_events(void) {
  int failures = 0;

  for (uint32_t timer = 0u; timer < TIMER_COUNT; timer++) {
    for (uint32_t counter = 0u; counter < 2u; counter++) {
      uint32_t id = 0u;
      uint32_t late;

      timer_intr_enable(timer, counter);
      timer_start_once(timer, counter, 100u);
      for (uint32_t i = 0u; i < SPIN_LIMIT && id == 0u; i++) {
        id = plic_claim();
      }
      timer_clear(timer, counter);
      timer_intr_disable(timer, counter);
      timer_stop(timer, counter);
      if (id != 0u) {
        plic_complete(id);
      }
      late = plic_claim();
      if (late != 0u) {
        plic_complete(late);
      }
      if (id != PLIC_SRC_TIMER(timer) || late != 0u) {
        printf("Timer FAIL [events]: timer %u counter %u: claimed source %u and then %u,"
               " expected %u and 0\n",
               timer, counter, id, late, PLIC_SRC_TIMER(timer));
        failures++;
      }
    }
  }
  if (failures == 0) {
    printf("Timer case events: OK (%u timers)\n", TIMER_COUNT);
  }
  return failures;
}

/* Return whether the PWM pin has the given level all through two periods. */
static int pin_stays(uint32_t level) {
  const uint32_t start = cycles_now();
  int stays = 1;

  while (cycles_now() - start < 2u * TEST_PERIOD) {
    stays &= (gpio_read() & PWM_PIN) == level;
  }
  return stays;
}

/* Wait for an edge that the GPIO block has seen, and return its time. */
static uint32_t wait_edge(uint32_t trigger) {
  gpio_set_trigger(PWM_PIN, trigger);
  gpio_intr_clear(PWM_PIN);
  for (uint32_t i = 0u; i < SPIN_LIMIT; i++) {
    if ((gpio_intr_pending() & PWM_PIN) != 0u) {
      break;
    }
  }
  return cycles_now();
}

/* Measure one period of the PWM signal. */
static int check_pwm(uint32_t high) {
  uint32_t rise;
  uint32_t fall;
  uint32_t next;

  /* A new high time counts from the first rise. */
  (void)wait_edge(GPIO_TRIGGER_RISE);
  rise = wait_edge(GPIO_TRIGGER_RISE);
  fall = wait_edge(GPIO_TRIGGER_FALL);
  next = wait_edge(GPIO_TRIGGER_RISE);

  if (!near(fall - rise, high) || !near(next - rise, TEST_PERIOD)) {
    printf("Timer FAIL [pwm]: high for %u of %u cycles, expected %u of %u\n", fall - rise,
           next - rise, high, TEST_PERIOD);
    return 1;
  }
  return 0;
}

/* The PWM output at 100 %, 0 % and two values in between, changed while it runs. */
static int run_case_pwm(void) {
  int high;
  int low;
  int failures = 0;

  gpio_output_disable(PWM_PIN);
  timer_pwm_set(PWM_TIMER, TEST_PERIOD, TEST_PERIOD);
  high = pin_stays(PWM_PIN);
  timer_pwm_set(PWM_TIMER, TEST_PERIOD, 0u);
  (void)pin_stays(0u);  /* the change waits for the next period */
  low = pin_stays(0u);
  if (!str_eq(COREJACK_TARGET, "sim") && !high && low) {
    timer_pwm_stop(PWM_TIMER);
    printf("Timer case pwm: skipped (GPIO 2 is not wired to PWM 0)\n");
    return 0;
  }
  if (!high || !low) {
    printf("Timer FAIL [pwm]: high at 100 %%: %d, low at 0 %%: %d\n", high, low);
    failures++;
  }

  timer_pwm_set(PWM_TIMER, TEST_PERIOD, TEST_PERIOD / 4u);
  failures += check_pwm(TEST_PERIOD / 4u);
  timer_pwm_set(PWM_TIMER, TEST_PERIOD, 3u * TEST_PERIOD / 4u);
  failures += check_pwm(3u * TEST_PERIOD / 4u);
  gpio_set_trigger(PWM_PIN, GPIO_TRIGGER_NONE);

  timer_pwm_stop(PWM_TIMER);
  if (!pin_stays(0u)) {
    printf("Timer FAIL [pwm]: not low after the stop\n");
    failures++;
  }
  if (failures == 0) {
    printf("Timer case pwm: OK (0, 25, 75 and 100 %%)\n");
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

/* crt0.S vector table, used in vectored mode as in plic_smoke. */
extern const char _vectors[];

/* External-interrupt slot of the crt0 vector table. */
void corejack_external_vector(void) __attribute__((interrupt("machine")));
void corejack_external_vector(void) {
  uint32_t id = plic_claim();

  timer_clear(TIMER_COUNT - 1u, 0u);
  plic_complete(id);

  irq_claimed_id = id;
  irq_count++;
}

/* A periodic interrupt while the main program waits. */
static int run_case_interrupt(void) {
  const uint32_t timer = TIMER_COUNT - 1u;
  const uint32_t start = cycles_now();
  uint32_t elapsed;

  timer_intr_enable(timer, 0u);
  csr_write_mtvec((uintptr_t)_vectors | 1u);  /* vectored mode */
  csr_set_mie(MIE_MEIE);
  csr_set_mstatus(MSTATUS_MIE);

  timer_start_periodic(timer, 0u, TEST_PERIOD);
  for (uint32_t i = 0u; i < SPIN_LIMIT && irq_count < TEST_PERIODS; i++) {
    __asm__ volatile("");
  }
  elapsed = cycles_now() - start;

  csr_clear_mstatus(MSTATUS_MIE);
  timer_stop(timer, 0u);
  timer_intr_disable(timer, 0u);

  if (irq_count != TEST_PERIODS || irq_claimed_id != PLIC_SRC_TIMER(timer) ||
      !near(elapsed, TEST_PERIODS * TEST_PERIOD)) {
    printf("Timer FAIL [interrupt]: %u interrupts, source %u, %u cycles\n", irq_count,
           irq_claimed_id, elapsed);
    return 1;
  }
  printf("Timer case interrupt: OK (%u interrupts)\n", irq_count);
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
  printf("Timer base: 0x%08x\n", COREJACK_TIMER_BASE_ADDR(0u));

  plic_set_threshold(0u);
  for (uint32_t timer = 0u; timer < TIMER_COUNT; timer++) {
    plic_set_priority(PLIC_SRC_TIMER(timer), 1u);
    plic_enable(PLIC_SRC_TIMER(timer));
  }

  failures += run_case_time();
  failures += run_case_events();
  failures += run_case_pwm();
#if COREJACK_HAS_EXT_IRQ
  failures += run_case_interrupt();
#else
  printf("Timer case interrupt: skipped (no external interrupt input)\n");
#endif

  for (uint32_t timer = 0u; timer < TIMER_COUNT; timer++) {
    plic_disable(PLIC_SRC_TIMER(timer));
  }

  if (failures != 0) {
    printf("Timer smoke FAILED (%d error%s)\n", failures, failures == 1 ? "" : "s");
    sim_ctrl_fail(1u);
  } else {
    printf("Timers are alive.\n");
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
