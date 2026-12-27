#include <stdint.h>

#include "platform.h"
#include "plic.h"
#include "printf.h"
#include "sim_ctrl.h"
#include "spi.h"
#include "uart.h"

/* Checks the SPI controller with MOSI connected to MISO, so that every byte
 * sent comes back. A board needs a wire between the two pins. */

#define MSTATUS_MIE (1u << 3)
#define MIE_MEIE    (1u << 11)

#define SPIN_LIMIT 200000u

/* More than both FIFOs hold together. */
#define TEST_BYTES 24u
/* The interrupt comes when more bytes than this have been received. */
#define INTR_LEVEL 3u

static uint8_t tx_data[TEST_BYTES];
static uint8_t rx_data[TEST_BYTES];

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

/* Fill the transmit buffer with bytes that differ for every seed. */
static void prepare(uint32_t seed) {
  for (uint32_t i = 0; i < TEST_BYTES; i++) {
    tx_data[i] = (uint8_t)(0x35u + 0x4bu * i + 0x1du * seed);
    rx_data[i] = 0u;
  }
}

/* Compare the first len bytes of the buffers. Returns the number of errors. */
static int check(const char *name, uint32_t len) {
  for (uint32_t i = 0; i < len; i++) {
    if (rx_data[i] != tx_data[i]) {
      printf("SPI FAIL [%s]: byte %u is 0x%02x, expected 0x%02x\n", name, i,
             rx_data[i], tx_data[i]);
      return 1;
    }
  }
  return 0;
}

/* Send bytes in every SPI mode, each at another speed. */
static int run_case_loopback(void) {
  int failures = 0;

  for (uint32_t mode = 0u; mode < 4u; mode++) {
    prepare(mode);
    spi_init(mode, mode);
    spi_select(0u);
    spi_transfer(tx_data, rx_data, TEST_BYTES);
    spi_release();
    failures += check("loopback", TEST_BYTES);
  }

  if (failures == 0) {
    printf("SPI case loopback: OK (%u bytes in 4 modes)\n", TEST_BYTES);
  }
  return failures;
}

/* Send bytes without reading any. Exactly one more than INTR_LEVEL has to make
 * the PLIC see the interrupt. The core's interrupts are still disabled. */
static int run_case_events(void) {
  int failures = 0;
  uint32_t early;
  uint32_t id = 0u;

  prepare(4u);
  spi_init(0u, 0u);
  spi_receive_intr_enable(INTR_LEVEL);
  for (uint32_t i = 0; i < INTR_LEVEL; i++) {
    (void)spi_try_send(tx_data[i]);
  }
  /* Far longer than these bytes take. */
  for (uint32_t i = 0; i < 100u; i++) {
    __asm__ volatile("");
  }
  early = plic_claim();
  if (early != 0u) {
    printf("SPI FAIL [events]: source %u with %u bytes\n", early, INTR_LEVEL);
    plic_complete(early);
    failures++;
  }

  (void)spi_try_send(tx_data[INTR_LEVEL]);
  for (uint32_t i = 0; i < SPIN_LIMIT && id == 0u; i++) {
    id = plic_claim();
  }
  spi_receive_intr_disable();
  if (id != PLIC_SRC_SPI0) {
    printf("SPI FAIL [events]: claimed source %u, expected %u\n", id,
           PLIC_SRC_SPI0);
    failures++;
  }
  if (id != 0u) {
    plic_complete(id);
  }

  for (uint32_t i = 0; i <= INTR_LEVEL; i++) {
    if (!spi_try_receive(&rx_data[i])) {
      printf("SPI FAIL [events]: only %u bytes received\n", i);
      return failures + 1;
    }
  }
  failures += check("events", INTR_LEVEL + 1u);

  if (failures == 0) {
    printf("SPI case events: OK (claimed source %u)\n", id);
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
static volatile uint32_t irq_received;

/* crt0.S vector table, used in vectored mode as in plic_smoke. */
extern const char _vectors[];

/* External-interrupt slot of the crt0 vector table. Empty the FIFO before
 * completing: a source that is still asserted would pend again. */
void corejack_external_vector(void) __attribute__((interrupt("machine")));
void corejack_external_vector(void) {
  uint32_t id = plic_claim();
  uint32_t received = irq_received;

  if (id == PLIC_SRC_SPI0) {
    while (received < TEST_BYTES && spi_try_receive(&rx_data[received])) {
      received++;
    }
    irq_received = received;
  }
  plic_complete(id);

  irq_claimed_id = id;
  irq_count++;
}

/* The interrupt handler receives what the main program sends. */
static int run_case_interrupt(void) {
  uint32_t sent = 0u;
  int failures;

  prepare(5u);
  spi_init(1u, 0u);
  spi_select(0u);
  spi_receive_intr_enable(0u);
  csr_write_mtvec((uintptr_t)_vectors | 1u);  /* vectored mode */
  csr_set_mie(MIE_MEIE);
  csr_set_mstatus(MSTATUS_MIE);

  for (uint32_t i = 0; i < SPIN_LIMIT && irq_received < TEST_BYTES; i++) {
    if (sent < TEST_BYTES && sent - irq_received < SPI_FIFO_DEPTH &&
        spi_try_send(tx_data[sent])) {
      sent++;
    }
  }

  csr_clear_mstatus(MSTATUS_MIE);
  spi_receive_intr_disable();
  spi_release();

  if (irq_received != TEST_BYTES || irq_claimed_id != PLIC_SRC_SPI0) {
    printf("SPI FAIL [interrupt]: %u bytes, %u interrupts, source %u\n",
           irq_received, irq_count, irq_claimed_id);
    return 1;
  }
  failures = check("interrupt", TEST_BYTES);
  if (failures == 0) {
    printf("SPI case interrupt: OK (%u bytes)\n", TEST_BYTES);
  }
  return failures;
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
  printf("SPI base: 0x%08x\n", SPI0_BASE);

  plic_set_priority(PLIC_SRC_SPI0, 1u);
  plic_set_threshold(0u);
  plic_enable(PLIC_SRC_SPI0);

  failures += run_case_loopback();
  failures += run_case_events();
#if COREJACK_HAS_EXT_IRQ
  failures += run_case_interrupt();
#else
  printf("SPI case interrupt: skipped (no external interrupt input)\n");
#endif

  plic_disable(PLIC_SRC_SPI0);

  if (failures != 0) {
    printf("SPI smoke FAILED (%d error%s)\n", failures, failures == 1 ? "" : "s");
    sim_ctrl_fail(1u);
  } else {
    printf("SPI path is alive.\n");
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
