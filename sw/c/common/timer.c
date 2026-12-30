#include "timer.h"

/* The registers of counter 1 have the same layout as those of counter 0. */
#define COUNTER_STRIDE (COREJACK_TIMER_CONTROL1_OFFSET - COREJACK_TIMER_CONTROL0_OFFSET)

#define CONTROL COREJACK_TIMER_CONTROL0_OFFSET
#define LOAD    COREJACK_TIMER_LOAD0_OFFSET
#define COUNT   COREJACK_TIMER_COUNT0_OFFSET

#define COUNT_DOWN    COREJACK_TIMER_CONTROL0_COUNT_DOWN_MASK
#define OUTPUT_ENABLE COREJACK_TIMER_CONTROL0_OUTPUT_ENABLE_MASK
#define AUTO_RELOAD   COREJACK_TIMER_CONTROL0_AUTO_RELOAD_MASK
#define HOLD          COREJACK_TIMER_CONTROL0_LOAD_MASK
#define INTR_ENABLE   COREJACK_TIMER_CONTROL0_INTERRUPT_ENABLE_MASK
#define ENABLE        COREJACK_TIMER_CONTROL0_ENABLE_MASK
#define INTR          COREJACK_TIMER_CONTROL0_INTERRUPT_MASK
#define PWM           COREJACK_TIMER_CONTROL0_PWM_MASK
#define ENABLE_ALL    COREJACK_TIMER_CONTROL0_ENABLE_ALL_MASK

#define PWM_CONTROL (COUNT_DOWN | OUTPUT_ENABLE | AUTO_RELOAD | PWM)

/* A counter restarts this many cycles after the number that was loaded. */
#define RELOAD_CYCLES 2u

static inline volatile uint32_t *reg(uint32_t timer, uint32_t counter, uint32_t offset) {
  return (volatile uint32_t *)(uintptr_t)(COREJACK_TIMER_BASE_ADDR(timer) +
                                          counter * COUNTER_STRIDE + offset);
}

/* Read the control register so that writing it back leaves the flag alone. */
static uint32_t control_read(uint32_t timer, uint32_t counter) {
  return *reg(timer, counter, CONTROL) & ~INTR;
}

static void start(uint32_t timer, uint32_t counter, uint32_t load, uint32_t mode) {
  uint32_t control = (control_read(timer, counter) & INTR_ENABLE) | COUNT_DOWN | mode;

  *reg(timer, counter, LOAD) = load;
  *reg(timer, counter, CONTROL) = control | HOLD | INTR;
  *reg(timer, counter, CONTROL) = control | ENABLE;
}

void timer_start_periodic(uint32_t timer, uint32_t counter, uint32_t cycles) {
  start(timer, counter, cycles > RELOAD_CYCLES ? cycles - RELOAD_CYCLES : 0u, AUTO_RELOAD);
}

void timer_start_once(uint32_t timer, uint32_t counter, uint32_t cycles) {
  start(timer, counter, cycles > 1u ? cycles - 1u : 0u, 0u);
}

void timer_stop(uint32_t timer, uint32_t counter) {
  *reg(timer, counter, CONTROL) = control_read(timer, counter) & ~ENABLE;
}

uint32_t timer_remaining(uint32_t timer, uint32_t counter) {
  return *reg(timer, counter, COUNT);
}

int timer_event(uint32_t timer, uint32_t counter) {
  return (*reg(timer, counter, CONTROL) & INTR) != 0u;
}

void timer_clear(uint32_t timer, uint32_t counter) {
  *reg(timer, counter, CONTROL) = control_read(timer, counter) | INTR;
}

void timer_intr_enable(uint32_t timer, uint32_t counter) {
  *reg(timer, counter, CONTROL) = control_read(timer, counter) | INTR_ENABLE;
}

void timer_intr_disable(uint32_t timer, uint32_t counter) {
  *reg(timer, counter, CONTROL) = control_read(timer, counter) & ~INTR_ENABLE;
}

void timer_pwm_set(uint32_t timer, uint32_t period, uint32_t high) {
  const uint32_t running = PWM_CONTROL | ENABLE;
  uint32_t period_load = period > RELOAD_CYCLES + 1u ? period - RELOAD_CYCLES : 1u;
  uint32_t high_load;

  if (high == 0u) {
    high_load = period_load;  /* equal values keep the output low */
  } else if (high >= period) {
    high_load = period_load + 1u;
  } else {
    high_load = high > RELOAD_CYCLES ? high - RELOAD_CYCLES : 0u;
  }

  *reg(timer, 0u, LOAD) = period_load;
  *reg(timer, 1u, LOAD) = high_load;
  if ((control_read(timer, 0u) & running) == running &&
      (control_read(timer, 1u) & running) == running) {
    return;
  }

  for (uint32_t counter = 0u; counter < 2u; counter++) {
    uint32_t control = (control_read(timer, counter) & INTR_ENABLE) | PWM_CONTROL;

    *reg(timer, counter, CONTROL) = control | HOLD | INTR;
    *reg(timer, counter, CONTROL) = control;
  }
  *reg(timer, 1u, CONTROL) = control_read(timer, 1u) | ENABLE_ALL;
}

void timer_pwm_stop(uint32_t timer) {
  for (uint32_t counter = 0u; counter < 2u; counter++) {
    *reg(timer, counter, CONTROL) = control_read(timer, counter) & ~(PWM | ENABLE);
  }
}
