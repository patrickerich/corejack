#ifndef COREJACK_CRC_H_
#define COREJACK_CRC_H_

#include <stdint.h>

#include "corejack_regs.h"

/* CRC-32 accelerator (rtl/platform/soc_crc.sv), the example block in the
 * accelerator socket. Calculates the CRC of Ethernet, gzip and zlib. */
#define CRC0_BASE COREJACK_CRC_BASE_ADDR

/* Continue the CRC crc with the len bytes at src and return at once. Pass 0 as
 * crc for the first buffer. src may have any alignment. The buffer must be in
 * RAM and must not change before the end. Do not call it during another run.
 * Returns -1 and starts nothing if src does not fit in 32 bits, otherwise 0. */
int crc_start(uint32_t crc, uintptr_t src, uint32_t len);

/* Wait for the end of the run and store the CRC. Returns -1 and stores nothing
 * if the buffer could not be read, otherwise 0. */
int crc_wait(uint32_t *crc);

/* Raise PLIC source PLIC_SRC_ACCEL0 at the end of a run, or stop doing so. Enable
 * it after crc_start: before, the end of the previous run raises it at once. An
 * interrupt handler calls crc_intr_disable before it completes the interrupt at
 * the PLIC; crc_wait then returns the result. */
void crc_intr_enable(void);
void crc_intr_disable(void);

#endif
