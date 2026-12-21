// SPDX-License-Identifier: Apache-2.0
#ifndef COREJACK_CORE_PORTME_H_
#define COREJACK_CORE_PORTME_H_

#include <stddef.h>
#include <stdint.h>

#include "printf.h"

#define HAS_FLOAT 0
#define HAS_STDIO 0
#define HAS_PRINTF 1
#define MAIN_HAS_NOARGC 1
#define MAIN_HAS_NORETURN 0
#define MULTITHREAD 1
#define MEM_METHOD MEM_STACK
#define MEM_LOCATION "Stack (SRAM)"
#define SEED_METHOD SEED_VOLATILE

typedef uint8_t ee_u8;
typedef int16_t ee_s16;
typedef uint16_t ee_u16;
typedef int32_t ee_s32;
typedef uint32_t ee_u32;
typedef uintptr_t ee_ptr_int;
typedef size_t ee_size_t;
typedef uint32_t CORE_TICKS;

#define align_mem(x) ((void *)(((uintptr_t)(x) + 3u) & ~(uintptr_t)3u))

typedef struct {
  ee_u8 portable_id;
} core_portable;

extern ee_u32 default_num_contexts;
void portable_init(core_portable *port, int *argc, char *argv[]);
void portable_fini(core_portable *port);

#endif
