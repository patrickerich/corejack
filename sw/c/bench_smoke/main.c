#include <stdint.h>

#include "corejack_regs.h"
#include "printf.h"
#include "platform.h"
#include "sim_ctrl.h"
#include "uart.h"

#define BENCH_SMOKE_ITERS 4096u
#define BENCH_SMOKE_EXPECT_STATE 0xf5efd121u
#define BENCH_SMOKE_EXPECT_ACCUM 0x24ff9bbdu

#define CLINT_MTIME_LO (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)
#define CYCLES_PER_MTIME_TICK 2u

/* Read the shared timer on every core, including those without mcycle.
 * Takes no arguments and returns the low 32 bits of CLINT mtime. */
static inline uint32_t read_mtime_lo(void) {
  return *(volatile const uint32_t *)(uintptr_t)CLINT_MTIME_LO;
}

static uint32_t rotl32(uint32_t value, unsigned int shift) {
  return (value << shift) | (value >> (32u - shift));
}

static void fail_u32(const char *name, uint32_t got, uint32_t expected,
                     uint32_t code) {
  if (got != expected) {
    printf("bench_smoke FAIL: %s got 0x%08x expected 0x%08x\n", name, got,
           expected);
    sim_ctrl_fail(code);
    while (1) {
#if COREJACK_HAS_WFI
      __asm__ volatile("wfi");
#endif
    }
  }
}

int main(void) {
  volatile uint32_t state = 0x6d2b79f5u;
  uint32_t accum = 0u;

  uart_init(UART0_BASE, COREJACK_CORE_CLK_HZ, COREJACK_UART_BAUD);
  printf("bench_smoke start\n");
  printf("iters: %u\n", BENCH_SMOKE_ITERS);

  const uint32_t start = read_mtime_lo();
  for (uint32_t i = 0; i < BENCH_SMOKE_ITERS; ++i) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    accum = rotl32(accum, 7) ^ (state + (i * 0x9e3779b9u));
  }
  /* Unsigned subtraction tolerates rollover. This short run fits in 32-bit cycles. */
  const uint32_t ticks = read_mtime_lo() - start;

  printf("state: 0x%08x\n", state);
  printf("accum: 0x%08x\n", accum);

  fail_u32("state", state, BENCH_SMOKE_EXPECT_STATE, 0x20u);
  fail_u32("accum", accum, BENCH_SMOKE_EXPECT_ACCUM, 0x21u);
  fail_u32("timer advanced", ticks != 0u ? 1u : 0u, 1u, 0x22u);

  printf("cycles: %u\n", ticks * CYCLES_PER_MTIME_TICK);
  printf("clock_hz: %u\n", COREJACK_CORE_CLK_HZ);
  printf("bench_smoke pass\n");
  sim_ctrl_pass();

  while (1) {
#if COREJACK_HAS_WFI
    __asm__ volatile("wfi");
#endif
  }

  return 0;
}
