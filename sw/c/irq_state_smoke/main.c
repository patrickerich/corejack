/* Checks that interrupt state survives what an RTOS does with it: reading
 * unrelated CSRs, setting mstatus.MPIE for a new thread, and taking the timer
 * interrupt on a CSR access or an ecall. */

#include <stdint.h>

#include "corejack_regs.h"
#include "printf.h"
#include "platform.h"
#include "sim_ctrl.h"
#include "uart.h"

#define CLINT_MTIMECMP_LO (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIMECMP_LOW0_OFFSET)
#define CLINT_MTIMECMP_HI (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIMECMP_HIGH0_OFFSET)
#define CLINT_MTIME_LO    (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)

#define MSTATUS_MIE  (1ul << 3)
#define MSTATUS_MPIE (1ul << 7)
#define MIE_MTIE     (1ul << 7)

#define CAUSE_TIMER ((1ul << (__riscv_xlen - 1)) | 7ul)
#define CAUSE_ECALL 11ul

/* The sweep moves the interrupt across the test sequence. SERV needs at least
 * 16 mtime ticks per instruction, so steps of 8 reach every instruction. */
#define SWEEP_FINE_END 24u
#define SWEEP_END      256u
#define SWEEP_STEP     8u

#define ZICSR_ASM(insns) ".option push\n.option arch,+zicsr\n" insns "\n.option pop"

#define CSR_READ(csr) \
  ({ unsigned long v_; __asm__ volatile(ZICSR_ASM("csrr %0, " #csr) : "=r"(v_)); v_; })
#define CSR_WRITE(csr, v) __asm__ volatile(ZICSR_ASM("csrw " #csr ", %0") : : "r"(v) : "memory")
#define CSR_SET(csr, v)   __asm__ volatile(ZICSR_ASM("csrs " #csr ", %0") : : "r"(v) : "memory")
#define CSR_CLEAR(csr, v) __asm__ volatile(ZICSR_ASM("csrc " #csr ", %0") : : "r"(v) : "memory")

#if COREJACK_HAS_TIMER_IRQ
static volatile uint32_t timer_count;
static volatile uint32_t ecall_count;
static volatile unsigned long bad_cause;

static inline uint32_t mmio_read32(uint32_t addr) {
  return *(volatile uint32_t *)(uintptr_t)addr;
}

static inline void mmio_write32(uint32_t addr, uint32_t value) {
  *(volatile uint32_t *)(uintptr_t)addr = value;
}

/* Every slot jumps to trap_handler, so vectored and direct mtvec both work. */
extern const char trap_vectors[];
__asm__(".section .text\n"
        ".balign 256\n"
        ".option push\n"
        ".option norvc\n"
        "trap_vectors:\n"
        ".rept 32\n"
        "j trap_handler\n"
        ".endr\n"
        ".option pop\n");

/* Count timer interrupts and ecalls, and record any other cause. */
void trap_handler(void) __attribute__((interrupt("machine"), used));
void trap_handler(void) {
  unsigned long cause = CSR_READ(mcause);

  if (cause == CAUSE_ECALL) {
    ecall_count++;
    CSR_WRITE(mepc, CSR_READ(mepc) + 4ul);
    return;
  }
  if (cause == CAUSE_TIMER) {
    timer_count++;
  } else {
    bad_cause = cause;
  }
  mmio_write32(CLINT_MTIMECMP_HI, 0xffffffffu);
}

/* Lock and unlock interrupts as an RTOS does, then ecall, with the timer set to
 * fire `delay` ticks from now. Returns 1 if all interrupt state is intact. */
static int run_sequence(uint32_t delay) {
  unsigned long key;

  timer_count = 0u;
  ecall_count = 0u;
  bad_cause = 0ul;
  CSR_SET(mstatus, MSTATUS_MIE);
  mmio_write32(CLINT_MTIMECMP_LO, mmio_read32(CLINT_MTIME_LO) + delay);
  mmio_write32(CLINT_MTIMECMP_HI, 0u);
  __asm__ volatile(ZICSR_ASM("csrrci %0, mstatus, 8\n"
                             "andi %0, %0, 8\n"
                             "csrs mstatus, %0\n"
                             "ecall") : "=&r"(key) : : "memory");
  for (uint32_t i = 0u; i < 1000u && timer_count == 0u && bad_cause == 0ul; i++) {
  }
  if (key == MSTATUS_MIE && (CSR_READ(mstatus) & MSTATUS_MIE) != 0ul &&
      timer_count == 1u && ecall_count == 1u && bad_cause == 0ul) {
    return 1;
  }
  printf("delay %u: key %x, mstatus %x, timer %u, ecall %u, cause %x\n", delay, (unsigned)key,
         (unsigned)CSR_READ(mstatus), timer_count, ecall_count, (unsigned)bad_cause);
  return 0;
}

static uint32_t report(const char *name, int ok) {
  printf("IRQ case %s: %s\n", name, ok ? "OK" : "FAIL");
  return ok ? 0u : 1u;
}
#endif

int main(void) {
  uint32_t failures = 0u;

  uart_init(UART0_BASE, COREJACK_CORE_CLK_HZ, COREJACK_UART_BAUD);
  printf("irq_state_smoke start\n");
  printf("Core: " COREJACK_CORE "\n");

#if COREJACK_HAS_TIMER_IRQ
  int ok;

  CSR_CLEAR(mstatus, MSTATUS_MIE);
  mmio_write32(CLINT_MTIMECMP_HI, 0xffffffffu);
#if COREJACK_HAS_VECTORED_MTVEC
  CSR_WRITE(mtvec, (unsigned long)trap_vectors | 1ul);
#else
  CSR_WRITE(mtvec, (unsigned long)trap_vectors);
#endif

  CSR_SET(mie, MIE_MTIE);
  ok = (CSR_READ(mie) & MIE_MTIE) != 0ul;
  failures += report("mie read", ok && (CSR_READ(mie) & MIE_MTIE) != 0ul);

  CSR_SET(mie, MIE_MTIE);
  (void)CSR_READ(mhartid);
  failures += report("mhartid read", (CSR_READ(mie) & MIE_MTIE) != 0ul);

  CSR_SET(mstatus, MSTATUS_MPIE);
  ok = (CSR_READ(mstatus) & MSTATUS_MPIE) != 0ul;
  CSR_CLEAR(mstatus, MSTATUS_MPIE);
  failures += report("mpie", ok && (CSR_READ(mstatus) & MSTATUS_MPIE) == 0ul);

  CSR_SET(mie, MIE_MTIE);
  ok = 1;
  for (uint32_t d = 0u; ok && d < SWEEP_END; d += (d < SWEEP_FINE_END) ? 1u : SWEEP_STEP) {
    ok = run_sequence(d);
  }
  failures += report("timer sweep", ok);

  CSR_CLEAR(mstatus, MSTATUS_MIE);
  CSR_CLEAR(mie, MIE_MTIE);
#else
  printf("IRQ cases skipped (core has no interrupts)\n");
#endif

  if (failures != 0u) {
    printf("irq_state_smoke FAIL\n");
    sim_ctrl_fail(failures);
  } else {
    printf("irq_state_smoke pass\n");
    sim_ctrl_pass();
  }

  while (1) {
  }

  return 0;
}
