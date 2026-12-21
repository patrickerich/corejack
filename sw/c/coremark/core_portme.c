// SPDX-License-Identifier: Apache-2.0
#include "corejack_regs.h"
#include "coremark.h"
#include "platform.h"
#include "uart.h"

#define CLINT_MTIME_LO (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)
#define CLINT_MTIME_HI (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_HIGH_OFFSET)
#define MTIME_HZ (COREJACK_CORE_CLK_HZ / 2u)

volatile ee_s32 seed1_volatile = COREMARK_SEED;
volatile ee_s32 seed2_volatile = COREMARK_SEED;
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = COREMARK_ITERATIONS;
volatile ee_s32 seed5_volatile = 0;
ee_u32 default_num_contexts = 1u;

static uint64_t start_ticks;
static CORE_TICKS elapsed_ticks;

/* Read the shared CLINT timer without tearing on RV32. No arguments. */
static uint64_t read_mtime(void) {
  uint32_t hi, lo, check;
  do {
    hi = *(volatile const uint32_t *)(uintptr_t)CLINT_MTIME_HI;
    lo = *(volatile const uint32_t *)(uintptr_t)CLINT_MTIME_LO;
    check = *(volatile const uint32_t *)(uintptr_t)CLINT_MTIME_HI;
  } while (hi != check);
  return ((uint64_t)hi << 32) | (uint64_t)lo;
}

/* Start a timed interval. No arguments or return value. */
void start_time(void) {
  start_ticks = read_mtime();
}

/* End a timed interval. Reject values that cannot fit upstream's RV32
 * tick report. No arguments or return value. */
void stop_time(void) {
  const uint64_t ticks = read_mtime() - start_ticks;
  if (ticks > UINT32_MAX) {
    printf("ERROR: CoreMark timer overflow\ncoremark done\n");
    while (1) {}
  }
  elapsed_ticks = (CORE_TICKS)ticks;
}

/* Return the previous interval in CLINT ticks. No arguments. */
CORE_TICKS get_time(void) {
  return elapsed_ticks;
}

/* Convert ticks to whole seconds for CoreMark's integer-only port. */
secs_ret time_in_secs(CORE_TICKS ticks) {
  return ticks / MTIME_HZ;
}

/* Initialize port and UART. Bare-metal startup supplies no arguments.
 * The argc and argv placeholders are unused. Returns nothing. */
void portable_init(core_portable *port, int *argc, char *argv[]) {
  (void)argc;
  (void)argv;
  port->portable_id = 1u;
  uart_init(UART0_BASE, COREJACK_CORE_CLK_HZ, COREJACK_UART_BAUD);
  printf("coremark start\nclock_hz: %u\n", COREJACK_CORE_CLK_HZ);
}

/* Close port and signal completion on UART. The host checks the results.
 * Never return to crt0's wfi on cores that lack it. */
void portable_fini(core_portable *port) {
  port->portable_id = 0u;
  printf("coremark done\n");
  while (1) {}
}
