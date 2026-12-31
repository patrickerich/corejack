<!-- SPDX-License-Identifier: Apache-2.0 -->

# AGENTS.md

Guidance for AI coding agents working in this repository, and a quick
orientation for human contributors. It is intentionally short: it points into
the canonical docs rather than duplicating them. Start here, then follow the
links.

- Full doc index: [CoreJack documentation](https://patrickerich.github.io/corejack/)
- Contribution workflow: [`CONTRIBUTING.md`](CONTRIBUTING.md)
- Source-tree map: [Repository Layout](https://patrickerich.github.io/corejack/repository_layout.html)

## What CoreJack is

A starter SoC platform that treats the **RISC-V core as the variable**. One
generic `soc_top` (`rtl/top/soc_top.sv`) is reused across every supported core
through a thin per-core *adapter*, and across every supported FPGA board through
a thin board *wrapper*. The user-facing selection is just
`CORE=<core> BOARD=<board>`. The fabric is a production-style AXI4 crossbar with
APB peripherals, `riscv-dbg`, CLINT, PLIC, and banked SRAM — *ASIC-aware*, not
FPGA-only (but not silicon-validated). See [About CoreJack](https://patrickerich.github.io/corejack/about.html).

## Environment and setup

```bash
source sourceme.sh                 # creates .venv, sets tool paths under .tools/
make check-tools FLOW=sim          # report tools missing for a given flow
make bender && make deps           # fetch external HDL dependencies (do this first)
```

`sourceme.sh` activates a project-local `.venv` (Python 3.10+, default
`python3.13`) and prepends repo-local tools from `.tools/` (Verilator, Verible,
RISC-V toolchain) to `PATH` when present. Different flows need different host
tools — use `FLOW=sim|fpga|debug`. See [Tooling](https://patrickerich.github.io/corejack/tooling.html).

## Core / board selection model

The build is **descriptor-driven**. `cfg/cores/<core>.yaml` and
`cfg/boards/<board>.yaml` are the source of truth; `bin/validate_target.py`
resolves them into Make variables. Do not hand-edit scattered build logic to add
a combination — change the descriptor.

- Defaults: `CORE=ibex BOARD=axku5`.
- Cores: `ibex`, `cv32e40p`, `cv32e40s`, `cv32e40x`, `cva6` (RV64), `cvw`,
  `serv`, `picorv32`, `veer_el2` (AXKU5 only). Boards: `axku5`,
  `arty_a7_100t`.
- Scaffold new ones with `make new-core` / `make new-board` (they start as
  `planned`; the generated adapter/wrapper is a placeholder).

## Common commands

```bash
make smoke                         # cocotb+Verilator APB smoke; no RISC-V toolchain needed
make sim-run-sw SW_APP=hello_world # build a bare-metal app and run it in sim (needs toolchain)
make axi-smoke                     # full fabric/platform simulation regression set
make sw-build SW_APP=<app>         # build software only
make support-matrix                # regenerate docs/source/support_matrix.rst from descriptors
make registers                     # regenerate the C header and register RTL from rdl/

# FPGA / debug (needs Vivado; debug needs OpenOCD + riscv gdb)
make fpga-bit CORE=<core> BOARD=<board>
make fpga-pgm
make openocd                       # terminal 1
make fpga-run-sw SW_APP=hello_world  # terminal 2
```

Before opening a PR, run the cheapest relevant checks (see
[`CONTRIBUTING.md`](CONTRIBUTING.md)):

```bash
make python-tests
make support-matrix-check
make registers-check
make board-check BOARD=axku5 && make target-check BOARD=axku5
make smoke                         # and `make axi-smoke` for platform-path changes
```

Run `make help` for the full target list.

## Pinned toolchain

Versions are pinned in the `Makefile` and should match what CI uses; do not
silently bump them. Build toolchains from prebuilt packages, not from source.

- Bender `0.31.0`, Verilator `v5.052`, Verible `v0.0-4053-g89d4d98a`
- RISC-V GNU toolchain: prefix `riscv64-unknown-elf-`, RV32/RV64 multilib
- Vivado `2025.2.1` (observed validation version), Zephyr `v4.4.0`

Local/dev Verilator (`make tool-verilator`) and both CI workflows use
`v5.052`; bump them together. CI can only move to a version that has a
published prebuilt. The gate is not the `setup-verilator` action itself —
that action hosts no binaries, it downloads them from
`veryl-lang/verilator-package` releases, so check that repository (not
`setup-verilator`, and not upstream `verilator/verilator`) to see whether a
bump is possible. That repository also publishes one build per Ubuntu release,
which is why the CI jobs that install Verilator run on `ubuntu-24.04` rather
than `ubuntu-latest`.

## Conventions for changes

- **One Makefile, at the root**, is the only entry point; it includes per-area
  fragments `mk/<area>.mk`. Add targets to the right fragment with a ` ## `
  help text; no Makefiles in subdirectories and no `make -C`. See
  [`CONTRIBUTING.md`](CONTRIBUTING.md) (Makefile Layout).
- **RTL is hand-written SystemVerilog, with one exception:** the register blocks
  in `rtl/generated/` come from SystemRDL (`make registers`). Never edit those
  files by hand. Python under `bin/` is build glue, descriptor resolution,
  lint/check, scaffolding, and host runtime only — it **never** generates RTL.
- **Style:** CoreJack-owned RTL follows the lowRISC/OpenTitan SV style — see
  [Coding Style](https://patrickerich.github.io/corejack/coding_style.html). One module per file (filename
  matches the module name); `logic` over `wire`/`reg`; `always_ff`/`always_comb`
  (never plain `always`); `UpperCamelCase` for parameters/localparams/enum
  members; `ALL_CAPS_WITH_UNDERSCORES` reserved for `` `define `` macros only;
  2-space indent, ≤100-col lines (`.editorconfig`). CoreJack-owned files carry an
  `// SPDX-License-Identifier: Apache-2.0` header.
- **Do not reformat or refactor vendored, Bender-managed, or generated
  dependency code** to match local style. Keep edits scoped to CoreJack-owned
  wrappers, adapters, packages, tests, scripts, and docs.
- `make lint-rtl` (Verilator `-Wall` on `soc_top`, once per core) runs in CI
  and fails on any warning not waived in `cfg/verilator_lint_waivers.vlt`. Fix
  a new warning in CoreJack-owned RTL, or waive that one signal there with its
  reason. The simulation targets read the same file (plus
  `tb/verilator_sim_waivers.vlt` for testbench-caused warnings) and have no
  global `-Wno-*`, so a new warning fails the simulation build as well.
  Verible (`make tool-verible`) is the intended style tool, not yet enforced.
- Memory-mapped registers are described once, in SystemRDL under `rdl/`. Change the
  description with the RTL, run `make registers`, and commit the regenerated
  `sw/common/corejack_regs.h` and `rtl/generated/`; software uses the header's
  macros instead of its own addresses and offsets. See
  [Register Map](https://patrickerich.github.io/corejack/registers.html).
- Changing a descriptor's support status requires regenerating
  `docs/source/support_matrix.rst` and committing it with the change; promote status
  only after [Core Acceptance Checklist](https://patrickerich.github.io/corejack/core_acceptance_checklist.html)
  passes.
- Git, versioning (VLNV lockstep across `.core` files), and dependency policy
  are in [`CONTRIBUTING.md`](CONTRIBUTING.md). Update
  [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) when adding a vendored or
  externally fetched dependency.

## Architecture must-knows and gotchas

- System fabric is the PULP `axi_xbar` crossbar (48-bit addr / 64-bit data).
  RV32 cores reach it via split OBI → `soc_obi_to_axi`; CVA6 and VeeR EL2 are
  AXI-native and share one path (`gen_cva6_core_path` in `soc_top`).
  The crossbar carries non-RAM traffic plus debug SBA; every core's RAM-window
  traffic takes a direct `soc_mem_ss` port (RV32 via the instruction/data
  request routers, CVA6 via an `axi_demux`), and so do the data paths of the iDMA
  and the accelerator.
  See [AXI4 Fabric](https://patrickerich.github.io/corejack/axi4_fabric.html).
- **Single-beat AXI invariant:** all fabric traffic is `len == 0`, checked in
  simulation by `tb/soc_axi_protocol_checker.sv` — the checker is testbench
  code that `tb/soc_dut.sv` instantiates, so nothing enforces this in
  hardware. The iDMA backend sits behind a burst splitter. Keep new
  initiators/targets single-beat unless the fabric is reworked.
- **`soc_mem_ss` is port-owned and multi-outstanding.** Each port — two native
  32-bit CPU ports (data, instruction) plus nine 64-bit ports (xbar RAM
  read/write engines, UART SRAM loader, iDMA read/write, CVA6 read/write,
  accelerator read/write) —
  gets loss-free, in-order, multi-outstanding access with per-bank fair
  round-robin across
  `MemNumBanks = 8` banks, and the outstanding depths are sized so neither a port
  nor a bank caps below ~1 access/cycle. The bank count has one home,
  **`mem_ss_pkg::MemNumBanksDefault`** — `soc_top.MemNumBanks` defaults to it and
  `mk/sw.mk` reads it back via `validate_target.py --mem-num-banks` to split
  the `bank_<n>.hex` preload, so don't write the number anywhere else. See
  [Memory Subsystem Redesign](https://patrickerich.github.io/corejack/mem_ss_redesign.html).
- External IP is fetched, not vendored-in-tree: PULP `axi`, `apb`,
  `common_cells`, `idma`, `clint`, `obi`, `apb_uart`, `riscv-dbg` via Bender;
  cores `serv`/`picorv32`/`cvw`/`cv32e40p`/`cv32e40x`/`cv32e40s` via Bender
  vendor packages; CVA6 and VeeR EL2 fetched and patched by `mk/deps.mk`,
  which also runs VeeR's own Perl config script to generate its headers
  (see [VeeR EL2 Integration Notes](https://patrickerich.github.io/corejack/veer_el2.html)).
  Always `make bender && make deps` before building.

### Memory map

| Region | Base | Notes |
| --- | --- | --- |
| Debug module | `0x0000_0000` | `riscv-dbg`, JTAG/SBA |
| iDMA CSR | `0x0100_0000` | APB CSR leg; IRQ status W1C at `+0xF00` |
| Accelerator (APB) | `0x0100_1000` | the block `soc_top.AccelType` selects in `corejack_accel_region`; default `soc_crc` |
| CLINT | `0x0200_0000` | machine timer / software IRQ |
| PLIC | `0x0C00_0000` | standard layout; src 1 = UART, src 2 = iDMA done, src 3 = GPIO, src 4 = SPI, src 5 = accelerator, src 6 = I2C, src 7-10 = timers |
| UART (APB) | `0x1000_0000` | 16550, 115200 baud; sim_ctrl magic at `0x1000_2000` |
| GPIO (APB) | `0x1000_1000` | `soc_gpio`; the board wrapper sets `NumGpio`: Arty 20, AXKU5 11 |
| SPI (APB) | `0x1000_3000` | `soc_spi`, SiFive register layout; on Pmod JB (Arty), J8 pins 11-14 and the micro SD slot (AXKU5) |
| I2C (APB) | `0x1000_4000` | `soc_i2c`, OpenCores register layout; on header J3 (Arty), J8 pins 15-16 and the EEPROM, clock and temperature sensor (AXKU5) |
| Timers (APB) | `0x1000_5000` | `soc_timer`, AXI Timer register layout, `0x100` apart; `NumTimers` (default 4) timers with one PWM output each; on Pmod JC and the RGB LEDs (Arty), J8 pins 17-20 (AXKU5) |
| RAM | `0x8000_0000` | banked 64-bit SRAM (`soc_mem_ss`), board-sized |
