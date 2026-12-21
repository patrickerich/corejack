#include <stdint.h>

#include "corejack_regs.h"
#include "printf.h"
#include "platform.h"
#include "sim_ctrl.h"
#include "uart.h"

#define CLINT_MTIMECMP_LO (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIMECMP_LOW0_OFFSET)
#define CLINT_MTIMECMP_HI (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIMECMP_HIGH0_OFFSET)
#define CLINT_MTIME_LO    (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)
#define CLINT_MTIME_HI    (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_HIGH_OFFSET)

#define MSTATUS_MIE (1u << 3)
#define MIE_MTIE    (1u << 7)

#if COREJACK_HAS_TIMER_IRQ
static volatile uint32_t timer_seen;

static inline uint32_t mmio_read32(uint32_t addr) {
  return *(volatile uint32_t *)(uintptr_t)addr;
}

static inline void mmio_write32(uint32_t addr, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)addr = value;
}

static inline void csr_write_mtvec(uint32_t value) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrw mtvec, %0\n"
                   ".option pop" : : "r"(value));
}

static inline void csr_set_mie(uint32_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrs mie, %0\n"
                   ".option pop" : : "r"(mask));
}

static inline void csr_clear_mie(uint32_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrc mie, %0\n"
                   ".option pop" : : "r"(mask));
}

static inline void csr_set_mstatus(uint32_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrs mstatus, %0\n"
                   ".option pop" : : "r"(mask));
}

static inline void csr_clear_mstatus(uint32_t mask) {
  __asm__ volatile(".option push\n"
                   ".option arch,+zicsr\n"
                   "csrc mstatus, %0\n"
                   ".option pop" : : "r"(mask));
}

static uint64_t read_mtime(void) {
  uint32_t hi0;
  uint32_t lo;
  uint32_t hi1;

  do {
    hi0 = mmio_read32(CLINT_MTIME_HI);
    lo = mmio_read32(CLINT_MTIME_LO);
    hi1 = mmio_read32(CLINT_MTIME_HI);
  } while (hi0 != hi1);

  return ((uint64_t)hi0 << 32) | lo;
}

#if COREJACK_HAS_TIME_CSR
/* Return a coherent RV32 time CSR sample even if the low word rolls over. */
static uint64_t read_time_csr(void) {
  uint32_t hi0;
  uint32_t lo;
  uint32_t hi1;
  do {
    __asm__ volatile(".option push\n"
                     ".option arch,+zicsr\n"
                     "rdtimeh %0\n"
                     "rdtime %1\n"
                     "rdtimeh %2\n"
                     ".option pop" : "=r"(hi0), "=r"(lo), "=r"(hi1) : : "memory");
  } while (hi0 != hi1);
  return ((uint64_t)hi0 << 32) | lo;
}

/* Return 1 if both CSR halves track the writable CLINT counter, else 0. */
static int time_csr_matches_mtime(void) {
  /* Exercise timeh without waiting for a natural rollover. Interrupts are off. */
  uint32_t saved_hi = mmio_read32(CLINT_MTIME_HI);
  mmio_write32(CLINT_MTIME_HI, 0x1234u);
  uint64_t before = read_mtime();
  uint64_t first = read_time_csr();
  uint64_t second = read_time_csr();
  uint64_t after = read_mtime();
  mmio_write32(CLINT_MTIME_HI, saved_hi);
  return (before >> 32) == 0x1234u && before <= first && first < second && second <= after;
}
#endif

static void write_mtimecmp(uint64_t value) {
  mmio_write32(CLINT_MTIMECMP_HI, 0xffffffffu);
  mmio_write32(CLINT_MTIMECMP_LO, (uint32_t)value);
  mmio_write32(CLINT_MTIMECMP_HI, (uint32_t)(value >> 32));
}

/* crt0.S vector table; mtvec points here in vectored mode, which is what
 * the vectored-only cores (Ibex, CV32E40*) require. SERV has no vectored
 * mode, so there mtvec points straight at the handler instead. */
extern const char _vectors[];

/* Timer slot of the crt0 vector table (overrides the weak default). */
void corejack_timer_vector(void) __attribute__((interrupt("machine")));
void corejack_timer_vector(void) {
  timer_seen = 1u;
  write_mtimecmp(UINT64_MAX);
}
#endif

int main(void) {
  uart_init(UART0_BASE, COREJACK_CORE_CLK_HZ, COREJACK_UART_BAUD);
  printf("timer_uart_smoke start\n");
  printf("Core: " COREJACK_CORE "\n");

#if COREJACK_HAS_TIMER_IRQ
  uint64_t now;

  timer_seen = 0u;
#if COREJACK_HAS_VECTORED_MTVEC
  csr_write_mtvec((uint32_t)(uintptr_t)_vectors | 1u);  /* vectored mode */
#else
  csr_write_mtvec((uint32_t)(uintptr_t)corejack_timer_vector);  /* direct mode */
#endif

#if COREJACK_HAS_TIME_CSR
  if (!time_csr_matches_mtime()) {
    printf("timer_uart_smoke FAIL time CSR mismatch\n");
    sim_ctrl_fail(1u);
    return 1;
  }
  printf("timer_uart_smoke time CSRs match mtime\n");
#endif

  now = read_mtime();
  write_mtimecmp(now + 1000u);

  csr_set_mie(MIE_MTIE);
  csr_set_mstatus(MSTATUS_MIE);

  while (timer_seen == 0u) {
#if COREJACK_HAS_WFI
    __asm__ volatile("wfi");
#endif
  }

  csr_clear_mstatus(MSTATUS_MIE);
  csr_clear_mie(MIE_MTIE);

  printf("timer_uart_smoke timer interrupt observed\n");
#else
  printf("timer_uart_smoke timer interrupt skipped (core has no interrupts)\n");
#endif
  printf("timer_uart_smoke pass\n");
  sim_ctrl_pass();

  while (1) {
#if COREJACK_HAS_WFI
    __asm__ volatile("wfi");
#endif
  }

  return 0;
}
