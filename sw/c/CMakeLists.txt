cmake_minimum_required(VERSION 3.13)

if(NOT DEFINED CMAKE_TOOLCHAIN_FILE)
  set(CMAKE_TOOLCHAIN_FILE "${CMAKE_CURRENT_SOURCE_DIR}/gcc_toolchain.cmake")
endif()

project(corejack_sw LANGUAGES C ASM)

if(CMAKE_BUILD_TYPE STREQUAL "")
  get_property(helpstring CACHE CMAKE_BUILD_TYPE PROPERTY HELPSTRING)
  set(CMAKE_BUILD_TYPE "Debug" CACHE STRING "${helpstring}" FORCE)
endif()

set(COREJACK_TARGET "fpga" CACHE STRING "Software target platform: fpga or sim")
set_property(CACHE COREJACK_TARGET PROPERTY STRINGS fpga sim)
set(COREJACK_CORE "ibex" CACHE STRING "Selected SoC core")
set(COREJACK_BOARD "axku5" CACHE STRING "Selected FPGA board")
set(COREJACK_MARCH "rv32imc" CACHE STRING "RISC-V -march value")
set(COREJACK_MABI "ilp32" CACHE STRING "RISC-V -mabi value")
set(COREJACK_CORE_CLK_HZ "25000000" CACHE STRING "Firmware-visible core clock in Hz")
set(COREJACK_UART_BAUD "115200" CACHE STRING "Firmware-visible UART baud rate")
set(COREJACK_RAM_BYTES "1048576" CACHE STRING "Total board SRAM in bytes (drives the linker RAM region)")

# Generate the linker script for the selected board's RAM size. The stack
# occupies the top COREJACK_STACK_BYTES of RAM; code/data use the remainder.
# Default 1 MiB reproduces the historical link.ld byte-for-byte.
set(COREJACK_STACK_BYTES_DEC 32768)
math(EXPR _ram_region_bytes "${COREJACK_RAM_BYTES} - ${COREJACK_STACK_BYTES_DEC}" OUTPUT_FORMAT HEXADECIMAL)
math(EXPR _stack_origin "2147483648 + (${COREJACK_RAM_BYTES} - ${COREJACK_STACK_BYTES_DEC})" OUTPUT_FORMAT HEXADECIMAL)
math(EXPR _stack_bytes "${COREJACK_STACK_BYTES_DEC}" OUTPUT_FORMAT HEXADECIMAL)
set(COREJACK_RAM_REGION_BYTES "${_ram_region_bytes}")
set(COREJACK_STACK_ORIGIN "${_stack_origin}")
set(COREJACK_STACK_BYTES "${_stack_bytes}")
set(COREJACK_LINKER_SCRIPT "${CMAKE_BINARY_DIR}/link.ld")
configure_file("${CMAKE_CURRENT_SOURCE_DIR}/../common/link.ld.in" "${COREJACK_LINKER_SCRIPT}" @ONLY)

set(COREJACK_RISCV_FLAGS
  "-march=${COREJACK_MARCH}"
  "-mabi=${COREJACK_MABI}"
  "-mcmodel=medany"
)

if(COREJACK_TARGET STREQUAL "sim")
  set(SIM_CTRL_ENABLE 1)
elseif(COREJACK_TARGET STREQUAL "fpga")
  set(SIM_CTRL_ENABLE 0)
else()
  message(FATAL_ERROR "Unsupported COREJACK_TARGET='${COREJACK_TARGET}'. Expected 'fpga' or 'sim'.")
endif()

# VeeR EL2 needs its memory-region and interrupt-controller setup in crt0.
if(COREJACK_CORE STREQUAL "veer_el2")
  set(COREJACK_VEER_EL2_SETUP 1)
else()
  set(COREJACK_VEER_EL2_SETUP 0)
endif()

if(COREJACK_CORE STREQUAL "serv" OR COREJACK_CORE STREQUAL "picorv32" OR COREJACK_CORE STREQUAL "cvw")
  set(COREJACK_HAS_JTAG_DEBUG 0)
else()
  set(COREJACK_HAS_JTAG_DEBUG 1)
endif()

# SERV and PicoRV32 have no machine-external-interrupt input in their socket
# adapters, so PLIC-routed interrupts cannot reach them; apps gate their
# interrupt-driven test cases on this.
if(COREJACK_CORE STREQUAL "serv" OR COREJACK_CORE STREQUAL "picorv32")
  set(COREJACK_HAS_EXT_IRQ 0)
else()
  set(COREJACK_HAS_EXT_IRQ 1)
endif()

# PicoRV32 is built without interrupts (ENABLE_IRQ=0 in its socket adapter) and
# has no machine-mode CSRs, so it halts on the first csrw mtvec; apps skip
# their timer-interrupt test cases on this.
if(COREJACK_CORE STREQUAL "picorv32")
  set(COREJACK_HAS_TIMER_IRQ 0)
else()
  set(COREJACK_HAS_TIMER_IRQ 1)
endif()

# These RV32 adapters expose the CLINT counter through time and timeh.
if(COREJACK_CORE STREQUAL "cv32e40x" OR COREJACK_CORE STREQUAL "cvw")
  set(COREJACK_HAS_TIME_CSR 1)
else()
  set(COREJACK_HAS_TIME_CSR 0)
endif()

# SERV takes every trap at the mtvec base (no vectored mode). Apps that wait
# for an interrupt point mtvec straight at the handler when this is 0.
if(COREJACK_CORE STREQUAL "serv")
  set(COREJACK_HAS_VECTORED_MTVEC 0)
else()
  set(COREJACK_HAS_VECTORED_MTVEC 1)
endif()

# SERV decodes wfi as ebreak and PicoRV32 has no wfi (it halts on it as an
# illegal instruction). Apps spin instead of sleeping when this is 0.
if(COREJACK_CORE STREQUAL "serv" OR COREJACK_CORE STREQUAL "picorv32")
  set(COREJACK_HAS_WFI 0)
else()
  set(COREJACK_HAS_WFI 1)
endif()

if(COREMARK_DIR)
  # Use identical firmware for both targets. Completion is signalled over UART.
  set(SIM_CTRL_ENABLE 0)
  set(app_main_files coremark/core_portme.c)
else()
  file(GLOB app_main_files CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/main.c")
endif()
add_subdirectory(common)

foreach(app_main ${app_main_files})
  get_filename_component(app_dir "${app_main}" DIRECTORY)
  if(app_dir STREQUAL "common")
    continue()
  endif()

  add_executable("${app_dir}" "${app_main}")
  set_target_properties("${app_dir}" PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/${app_dir}"
  )
  target_compile_options("${app_dir}" PRIVATE ${COREJACK_RISCV_FLAGS})
  set_property(TARGET "${app_dir}" APPEND_STRING PROPERTY
    LINK_FLAGS " -march=${COREJACK_MARCH} -mabi=${COREJACK_MABI} -mcmodel=medany -T \"${COREJACK_LINKER_SCRIPT}\""
  )
  set_property(TARGET "${app_dir}" APPEND PROPERTY LINK_DEPENDS "${COREJACK_LINKER_SCRIPT}")
  target_link_libraries("${app_dir}" common gcc)
  target_compile_definitions("${app_dir}" PRIVATE
    COREJACK_TARGET="${COREJACK_TARGET}"
    COREJACK_CORE="${COREJACK_CORE}"
    COREJACK_BOARD="${COREJACK_BOARD}"
    COREJACK_CORE_CLK_HZ=${COREJACK_CORE_CLK_HZ}u
    COREJACK_UART_BAUD=${COREJACK_UART_BAUD}u
    COREJACK_HAS_JTAG_DEBUG=${COREJACK_HAS_JTAG_DEBUG}
    COREJACK_HAS_EXT_IRQ=${COREJACK_HAS_EXT_IRQ}
    COREJACK_HAS_TIMER_IRQ=${COREJACK_HAS_TIMER_IRQ}
    COREJACK_HAS_TIME_CSR=${COREJACK_HAS_TIME_CSR}
    COREJACK_HAS_VECTORED_MTVEC=${COREJACK_HAS_VECTORED_MTVEC}
    COREJACK_HAS_WFI=${COREJACK_HAS_WFI}
  )
endforeach()

if(COREMARK_DIR)
  set(COREMARK_ITERATIONS "1" CACHE STRING "Iterations (0 for auto-calibration)")
  set(COREMARK_RUN "performance" CACHE STRING "CoreMark seed set")
  if(NOT COREMARK_ITERATIONS MATCHES "^(0|[1-9][0-9]*)$" OR COREMARK_ITERATIONS GREATER 2147483647)
    message(FATAL_ERROR "COREMARK_ITERATIONS must be an integer from 0 to 2147483647")
  endif()
  if(COREMARK_RUN STREQUAL "performance")
    set(seed 0)
  elseif(COREMARK_RUN STREQUAL "validation")
    set(seed 0x3415)
  else()
    message(FATAL_ERROR "COREMARK_RUN must be performance or validation")
  endif()

  target_sources(coremark PRIVATE
    "${COREMARK_DIR}/core_main.c" "${COREMARK_DIR}/core_util.c"
    "${COREMARK_DIR}/core_list_join.c" "${COREMARK_DIR}/core_matrix.c"
    "${COREMARK_DIR}/core_state.c"
  )
  target_include_directories(coremark PRIVATE "${COREMARK_DIR}" coremark)
  target_compile_options(coremark PRIVATE -std=c11)
  string(REPLACE ";" " " flags "${COREJACK_RISCV_FLAGS}")
  target_compile_definitions(coremark PRIVATE
    COREMARK_SEED=${seed} COREMARK_ITERATIONS=${COREMARK_ITERATIONS}
    COMPILER_VERSION="GCC ${CMAKE_C_COMPILER_VERSION}"
    COMPILER_FLAGS="${CMAKE_C_FLAGS} ${CMAKE_C_FLAGS_RELEASE} -std=c11 ${flags}"
  )
endif()
