#ifndef COREJACK_TIMER_H_
#define COREJACK_TIMER_H_

#include <stdint.h>

#include "corejack_regs.h"

/* Every supported board has four timers. Each has two counters, 0 and 1, that
 * run at the core clock (COREJACK_CORE_CLK_HZ). They work independently, or
 * together as one PWM output. The CLINT has another timer, for the core's own
 * timer interrupt. */
#define TIMER_COUNT 4u

/* Raise an event every given number of clock cycles (at least 2), or once after
 * that time. This restarts a counter that is already running. An event sets the
 * counter's flag, which stays set until timer_clear(). */
void timer_start_periodic(uint32_t timer, uint32_t counter, uint32_t cycles);
void timer_start_once(uint32_t timer, uint32_t counter, uint32_t cycles);

/* Stop a counter. */
void timer_stop(uint32_t timer, uint32_t counter);

/* Return the number of clock cycles until about the next event. */
uint32_t timer_remaining(uint32_t timer, uint32_t counter);

/* Return whether the flag of a counter is set, and clear it. */
int timer_event(uint32_t timer, uint32_t counter);
void timer_clear(uint32_t timer, uint32_t counter);

/* Let the flag of a counter raise PLIC source PLIC_SRC_TIMER(timer), or stop it
 * from doing so. */
void timer_intr_enable(uint32_t timer, uint32_t counter);
void timer_intr_disable(uint32_t timer, uint32_t counter);

/* Make the PWM output of a timer high for the first cycles of every period. The
 * output stays low if high is 0, and stays high if it is at least the period.
 * The shortest high time is 2 cycles and the shortest period 3.
 *
 * On an output that is already running, the change takes effect at the start of a
 * period and no pulse is cut off. The two values are written one after the other:
 * if a period starts in between, that one has the new length and the old high
 * time. This cannot happen while the period stays the same. */
void timer_pwm_set(uint32_t timer, uint32_t period, uint32_t high);

/* Stop the PWM output. The pin goes low, and a board no longer drives it. */
void timer_pwm_stop(uint32_t timer);

#endif
