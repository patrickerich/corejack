# Third-Party Notices

CoreJack-authored code is licensed under the Apache License, Version 2.0,
unless a file explicitly says otherwise.

This repository also uses third-party code and hardware IP. Third-party files
remain under their original licenses and are not relicensed by the CoreJack
license.

## Vendored Code

### Ibex

Files under `rtl/cores/vendored/corejack_ibex/` are derived from Ibex and
OpenTitan/lowRISC source files. These files carry Apache-2.0 SPDX headers and
copyright notices from their original authors.

### CORE-V-Wally renamed overrides

Files `rtl/cores/cvw_lzc.sv`, `rtl/cores/cvw_cnt.sv`, `rtl/cores/cvw_fmalza.sv`,
`rtl/cores/cvw_fcvt.sv`, and `rtl/cores/cvw_fdivsqrtpreproc.sv` are verbatim
copies of the corresponding CORE-V-Wally (`openhwgroup/cvw`) source files with
only the leading-zero-counter module renamed `lzc` -> `cvw_lzc` to avoid a name
collision with the PULP `common_cells` `lzc` used by the system AXI crossbar.
They retain their upstream Apache-2.0 WITH SHL-2.1 headers and copyright notices
and are used in place of the upstream files via `corejack_core_cvw.core`.

### Tiny printf

Files under `sw/c/common/printf.*` are based on the MIT-licensed tiny printf
implementation by Marco Paland. The local files retain this attribution in
their file headers.

## Optional software dependencies

### CoreMark

The `coremark` app downloads [EEMBC CoreMark](https://github.com/eembc/coremark)
at revision `96a71e474305e2ba177bcc5427a46f5429582bc8` into `.tools/`.
The unmodified benchmark sources carry the 2018 EEMBC copyright notice and
Apache-2.0 license headers. See upstream
[LICENSE.md](https://github.com/eembc/coremark/blob/96a71e474305e2ba177bcc5427a46f5429582bc8/LICENSE.md)
for the CoreMark acceptable use agreement. The CoreJack port lives in
`sw/c/coremark/`.

### Zephyr and FatFs

`make zephyr-init` downloads Zephyr (Apache-2.0) and its `fatfs` module into
`.tools/`, at the revisions pinned through `sw/zephyr/west.yml`. The module is
FatFs by ChaN, under its own BSD-style license; see the header of its `ff.c`.
Apps contain FatFs only when they enable `CONFIG_FAT_FILESYSTEM_ELM`.

## Bender-Managed Dependencies

RTL dependencies listed in `Bender.yml` are fetched into local, gitignored
checkout directories by the dependency flow. Their license files and SPDX
headers are provided by the corresponding upstream projects.

Current Bender-managed dependency families include:

- `pulp-platform/axi`
- `pulp-platform/riscv-dbg`
- `pulp-platform/apb`
- `pulp-platform/apb_uart`
- `pulp-platform/obi`
- `openhwgroup/cv32e40p` (optional checkout via Bender `vendor_package`)
- `olofk/serv` (optional checkout via Bender `vendor_package`; `patches/serv/`
  is applied to the checkout, not committed as modified source)
- `chipsalliance/Cores-VeeR-EL2` (optional pinned checkout via
  `make deps-veer_el2`, Apache-2.0; `patches/veer_el2/` is applied to the
  checkout, not committed as modified source)

These dependencies include permissive hardware/software licenses such as
Apache-2.0 and Solderpad Hardware License variants. Consult each fetched
dependency checkout for the exact license terms that apply to that package.
