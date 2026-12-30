<%doc>
SPDX-License-Identifier: Apache-2.0

Template for sw/common/corejack_regs.h, rendered by PeakRDL-rawheader.

The header has macros only, so assembly can include it too. PeakRDL's own C
header generator emits packed structs instead. GCC splits a 32-bit access
through a pointer to one into byte accesses, which the peripherals reject or
act on more than once.
</%doc>\
<%
    # Registers are named [top, block, register]; get_reg_types() names the
    # matching bit layout block__register. Registers that share a layout have its
    # name and a number.
    layouts = {reg_type["name"]: reg_type for reg_type in reg_types}

    def layout(reg):
        name = "__".join(reg["name"][1:])
        return layouts[name if name in layouts else name.rstrip("0123456789")]

    top_blocks = [block for block in blocks if len(block["name"]) == 2]
%>\
/* SPDX-License-Identifier: Apache-2.0 */
/* Generated from rdl/ by `make registers` - do not edit by hand. */

#ifndef COREJACK_REGS_H_
#define COREJACK_REGS_H_
% for block in top_blocks:

/* ${block["name"][1]} */
% if block["array_info"]:
#define ${"_".join(block["name"]).upper()}_BASE_ADDR(i) (${f'0x{block["addr"]:08x}'} + (i) * ${f'0x{block["stride"]:x}'})
% else:
#define ${"_".join(block["name"]).upper()}_BASE_ADDR ${f'0x{block["addr"]:08x}'}
% endif
% for reg in registers:
<%
    if reg["name"][:2] != block["name"]:
        continue
    prefix = "_".join(reg["name"]).upper()
    offset = f'0x{reg["addr"] - block["addr"]:x}'
    array = reg["array_info"][len(block["array_info"]):]
%>\
% if array:
#define ${prefix}_OFFSET(i) (${offset} + (i) * ${f'0x{array[0]["stride"]:x}'})
% else:
#define ${prefix}_OFFSET ${offset}
% endif
% for field in layout(reg)["fields"]:
<%
    mask = f'0x{((1 << field["width"]) - 1) << field["lsb"]:x}'
%>\
#define ${prefix}_${field["name"].upper()}_MASK ${mask}
#define ${prefix}_${field["name"].upper()}_SHIFT ${field["lsb"]}
% endfor
% endfor
% endfor

#endif /* COREJACK_REGS_H_ */
