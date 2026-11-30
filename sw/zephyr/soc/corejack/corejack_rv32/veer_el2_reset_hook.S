/* SPDX-License-Identifier: Apache-2.0 */

/*
 * What VeeR EL2 needs before the first peripheral access; sw/c/common/crt0.S
 * does the same for bare-metal software. __start calls this hook before a
 * stack exists, so it uses temporaries only.
 */

#include <zephyr/toolchain.h>
#include <zephyr/linker/sections.h>

GTEXT(soc_reset_hook)

SECTION_FUNC(TEXT, soc_reset_hook)
	/*
	 * VeeR reads and writes whole 64-bit words unless a 256 MiB region is
	 * marked as having side effects in its mrac CSR (0x7c0, bit 2n+1 for
	 * region n). Mark region 0 (iDMA, CLINT, PLIC) and region 1 (UART), or
	 * a register read also reads its neighbour.
	 */
	li t0, 0xa
	csrw 0x7c0, t0

	/*
	 * VeeR takes external interrupts only through its own interrupt
	 * controller, and the PLIC output is that controller's source 1. Give
	 * it priority 1 and enable it, so that mip.MEIP follows the PLIC as on
	 * the other cores.
	 */
	li t0, 0xf00c0000	/* priority of source 1 at +0x4 */
	li t1, 1
	sw t1, 4(t0)
	li t0, 0xf00c2000	/* enable of source 1 at +0x2004 */
	sw t1, 4(t0)
	ret
