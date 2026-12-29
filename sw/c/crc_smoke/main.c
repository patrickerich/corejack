#include <stdint.h>

#include "crc.h"
#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "uart.h"

/* Checks the CRC-32 accelerator against software and measures the speed-up. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

#define TEST_BYTES 1024u

#define CLINT_MTIME_LO (COREJACK_CLINT_BASE_ADDR + COREJACK_CLINT_MTIME_LOW_OFFSET)
#define CYCLES_PER_MTIME_TICK 2u

static uint8_t data[TEST_BYTES] __attribute__((aligned(8)));

static uint32_t read_mtime_lo(void) {
  return *(volatile const uint32_t *)(uintptr_t)CLINT_MTIME_LO;
}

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

/* Continue the CRC-32 crc in software, four bits at a time. Entry i of the
 * table is the CRC state that the four bits i leave behind. */
static uint32_t software_crc(uint32_t crc, const uint8_t *src, uint32_t len) {
  static const uint32_t table[16] = {
    0x00000000u, 0x1db71064u, 0x3b6e20c8u, 0x26d930acu,
    0x76dc4190u, 0x6b6b51f4u, 0x4db26158u, 0x5005713cu,
    0xedb88320u, 0xf00f9344u, 0xd6d6a3e8u, 0xcb61b38cu,
    0x9b64c2b0u, 0x86d3d2d4u, 0xa00ae278u, 0xbdbdf21cu,
  };

  crc = ~crc;
  for (uint32_t i = 0; i < len; i++) {
    crc ^= src[i];
    crc = (crc >> 4) ^ table[crc & 0xfu];
    crc = (crc >> 4) ^ table[crc & 0xfu];
  }
  return ~crc;
}

/* Continue crc with the accelerator and compare the result. Returns the number
 * of errors. */
static int check(const char *name, uint32_t crc, const uint8_t *src, uint32_t len,
                 uint32_t expected) {
  uint32_t got = 0u;

  if (crc_start(crc, (uintptr_t)src, len) != 0 || crc_wait(&got) != 0) {
    printf("CRC FAIL [%s]: read error\n", name);
    return 1;
  }
  if (got != expected) {
    printf("CRC FAIL [%s]: got 0x%08x, expected 0x%08x\n", name, got, expected);
    return 1;
  }
  return 0;
}

/* The published check value of this CRC. */
static int run_case_check(void) {
  static const uint8_t digits[] = "123456789";
  int failures = check("check", 0u, digits, 9u, 0xcbf43926u);

  if (software_crc(0u, digits, 9u) != 0xcbf43926u) {
    printf("CRC FAIL [check]: software\n");
    failures++;
  }
  if (failures == 0) {
    printf("CRC case check: OK\n");
  }
  return failures;
}

/* Every alignment of the first and the last byte. */
static int run_case_unaligned(void) {
  int failures = 0;

  for (uint32_t i = 0; i < 8u; i++) {
    const uint8_t *src = &data[i];
    uint32_t len = 17u + 2u * i;
    failures += check("unaligned", 0u, src, len, software_crc(0u, src, len));
  }
  if (failures == 0) {
    printf("CRC case unaligned: OK\n");
  }
  return failures;
}

/* A large buffer at once, against software for the speed-up, and in pieces. */
static int run_case_large(void) {
  static const uint32_t cuts[] = {0u, 5u, 512u, 777u, TEST_BYTES};
  uint32_t expected;
  uint32_t hardware = 0u;
  uint32_t start;
  uint32_t software_ticks;
  uint32_t hardware_ticks;
  int failures;

  start = read_mtime_lo();
  expected = software_crc(0u, data, TEST_BYTES);
  software_ticks = read_mtime_lo() - start;

  start = read_mtime_lo();
  crc_start(0u, (uintptr_t)data, TEST_BYTES);
  failures = (crc_wait(&hardware) != 0) || (hardware != expected);
  hardware_ticks = read_mtime_lo() - start;
  if (failures != 0) {
    printf("CRC FAIL [large]: got 0x%08x, expected 0x%08x\n", hardware, expected);
  }

  hardware = 0u;
  for (uint32_t i = 0; i < 4u; i++) {
    crc_start(hardware, (uintptr_t)&data[cuts[i]], cuts[i + 1u] - cuts[i]);
    if (crc_wait(&hardware) != 0) {
      printf("CRC FAIL [pieces]: read error\n");
      return failures + 1;
    }
  }
  if (hardware != expected) {
    printf("CRC FAIL [pieces]: got 0x%08x, expected 0x%08x\n", hardware, expected);
    failures++;
  }

  if (failures == 0) {
    printf("CRC case large: OK (%u bytes: software %u cycles, accelerator %u)\n",
           TEST_BYTES, software_ticks * CYCLES_PER_MTIME_TICK,
           hardware_ticks * CYCLES_PER_MTIME_TICK);
  }
  return failures;
}

/* A buffer that runs past the end of the RAM is reported, and the accelerator
 * works again afterwards. */
static int run_case_error(void) {
  /* As in dma_smoke: soc_dut's RAM can be larger than the linker's. */
  extern const char _stack_start[];
  uintptr_t end = str_eq(COREJACK_TARGET, "fpga") ? (uintptr_t)_stack_start : 0xfffffff0u;
  uint32_t crc = 0u;

  crc_start(0u, end - 8u, 64u);
  if (crc_wait(&crc) == 0) {
    printf("CRC FAIL [error]: no error outside the RAM\n");
    return 1;
  }
#if UINTPTR_MAX > UINT32_MAX
  if (crc_start(0u, (uintptr_t)data + ((uintptr_t)1u << 32), 8u) == 0) {
    printf("CRC FAIL [error]: accepted an address above 4 GiB\n");
    return 1;
  }
#endif
  if (check("error", 0u, data, 16u, software_crc(0u, data, 16u)) != 0) {
    return 1;
  }
  printf("CRC case error: OK\n");
  return 0;
}

/* The end of a run at the PLIC. The core's interrupts are still disabled. */
static int run_case_events(void) {
  uint32_t id = 0u;
  uint32_t crc = 0u;

  plic_set_priority(PLIC_SRC_ACCEL0, 1u);
  plic_set_threshold(0u);
  plic_enable(PLIC_SRC_ACCEL0);
  crc_start(0u, (uintptr_t)data, 64u);
  crc_intr_enable();
  for (uint32_t i = 0; i < SPIN_LIMIT && id == 0u; i++) {
    id = plic_claim();
  }
  crc_intr_disable();
  if (id != 0u) {
    plic_complete(id);
  }
  if (id != PLIC_SRC_ACCEL0 || crc_wait(&crc) != 0 || plic_claim() != 0u) {
    printf("CRC FAIL [events]: claimed source %u, expected %u\n", id, PLIC_SRC_ACCEL0);
    return 1;
  }
  printf("CRC case events: OK (claimed source %u)\n", id);
  return 0;
}

#if COREJACK_HAS_EXT_IRQ
static volatile uint32_t irq_seen;
static volatile uint32_t irq_claimed_id;

/* crt0.S vector table; mtvec points here in vectored mode. */
extern const char _vectors[];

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

/* External-interrupt slot of the crt0 vector table. Release the interrupt
 * before completing it, or it pends again. */
void corejack_external_vector(void) __attribute__((interrupt("machine")));
void corejack_external_vector(void) {
  uint32_t id = plic_claim();

  if (id == PLIC_SRC_ACCEL0) {
    crc_intr_disable();
  }
  plic_complete(id);

  irq_claimed_id = id;
  irq_seen++;
}

/* The core gets exactly one interrupt per run. */
static int run_case_interrupt(void) {
  uint32_t crc = 0u;

  csr_write_mtvec((uintptr_t)_vectors | 1u);  /* vectored mode */
  csr_set_mie(MIE_MEIE);
  csr_set_mstatus(MSTATUS_MIE);
  crc_start(0u, (uintptr_t)data, 100u);
  crc_intr_enable();
  for (uint32_t i = 0; i < SPIN_LIMIT && irq_seen == 0u; i++) {
  }
  csr_clear_mstatus(MSTATUS_MIE);
  plic_disable(PLIC_SRC_ACCEL0);

  if (irq_seen != 1u || irq_claimed_id != PLIC_SRC_ACCEL0) {
    printf("CRC FAIL [interrupt]: %u interrupts, source %u\n", irq_seen, irq_claimed_id);
    return 1;
  }
  if (crc_wait(&crc) != 0 || crc != software_crc(0u, data, 100u)) {
    printf("CRC FAIL [interrupt]: wrong CRC 0x%08x\n", crc);
    return 1;
  }
  printf("CRC case interrupt: OK\n");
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
  printf("CRC base: 0x%08x\n", CRC0_BASE);

  for (uint32_t i = 0; i < TEST_BYTES; i++) {
    data[i] = (uint8_t)(0x35u + 0x4bu * i + (i >> 8));
  }

  failures += run_case_check();
  failures += run_case_unaligned();
  failures += run_case_large();
  failures += run_case_error();
  failures += run_case_events();
#if COREJACK_HAS_EXT_IRQ
  failures += run_case_interrupt();
#endif

  if (failures != 0) {
    printf("CRC smoke FAILED (%d case%s)\n", failures, failures == 1 ? "" : "s");
    sim_ctrl_fail(1u);
  } else {
    printf("CRC accelerator is alive.\n");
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
