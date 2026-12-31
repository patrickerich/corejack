#!/usr/bin/env python3
"""Check the SystemRDL register map in rdl/ against the RTL and the devicetree.

Compares block base addresses with soc_top and the Zephyr devicetree, and register
offsets with the constants in the RTL of each block. Also compares each board's
number of GPIO pins with its devicetree. Field layouts, the debug window and the
VeeR EL2 interrupt controller are not checked.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from systemrdl import RDLCompiler
from systemrdl.node import AddrmapNode, RegNode

from check_axi_addr_map import parse_soc_top

ROOT = Path(__file__).resolve().parents[1]

# RDL block -> soc_top window parameter prefix.
WINDOWS = {
    "debug_mem": "Debug",
    "idma": "Dma",
    "crc": "Accel",
    "clint": "Clint",
    "plic": "Plic",
    "uart": "Uart",
    "gpio": "Gpio",
    "spi": "Spi",
    "i2c": "I2c",
    "timer": "Timer",
}
# Devicetree node name -> RDL block and register at the node's address.
DTS_NODES = {
    "serial": ("uart", None),
    "interrupt-controller": ("plic", None),
    "dma-controller": ("idma", None),
    "timer": ("clint", "mtime_low"),
    "gpio": ("gpio", None),
    "spi": ("spi", None),
    "i2c": ("i2c", None),
    "crc": ("crc", None),
    "pwm": ("timer", None),
    "counter": ("timer", None),
}
# UART registers that share an address with another one and exist only while
# LCR.DLAB is set; SystemRDL cannot describe them.
UART_DIVISOR = {"dll", "dlm"}


def load_blocks() -> dict[str, AddrmapNode]:
    """Return the blocks by name; of an array of equal blocks, the first one."""
    compiler = RDLCompiler()
    compiler.compile_file(str(ROOT / "rdl/corejack.rdl"), incl_search_paths=[str(ROOT / "rdl")])
    top = compiler.elaborate().top
    blocks: dict[str, AddrmapNode] = {}
    for block in top.children(unroll=True):
        blocks.setdefault(block.inst_name, block)
    return blocks


def extent(block: AddrmapNode) -> int:
    """Return the bytes from the start of a block, or an array of blocks, to its end."""
    return block.size + ((block.n_elements - 1) * block.array_stride if block.is_array else 0)


def offsets(block: AddrmapNode) -> dict[str, int]:
    """Return every register's offset in its block, arrays as <name>_<index>."""
    result = {}
    for reg in block.children(unroll=True):
        if isinstance(reg, RegNode):
            suffix = f"_{reg.current_idx[0]}" if reg.is_array else ""
            result[reg.inst_name + suffix] = reg.address_offset
    return result


def compare(what: str, rdl: dict[str, int], rtl: dict[str, int]) -> list[str]:
    errors = []
    for name in sorted(rdl.keys() | rtl.keys()):
        if rdl.get(name) != rtl.get(name):
            shown = ["absent" if v is None else f"0x{v:x}" for v in (rdl.get(name), rtl.get(name))]
            errors.append(f"{what} {name}: RDL {shown[0]}, source {shown[1]}")
    return errors


def check_soc_top(blocks: dict[str, AddrmapNode], soc_top: Path) -> list[str]:
    values, _ = parse_soc_top(soc_top)
    errors = compare(
        "base address of",
        {name: blocks[name].absolute_address for name in WINDOWS},
        {name: values[f"{prefix}BaseAddr"] for name, prefix in WINDOWS.items()},
    )
    for name, prefix in WINDOWS.items():
        if extent(blocks[name]) > values[f"{prefix}Size"]:
            errors.append(f"{name}: registers do not fit the {prefix}Size window")
    sources = blocks["plic"].get_child_by_name("priority").n_elements - 1
    if sources != values["PlicNumSources"]:
        errors.append(f"plic: {sources} sources in RDL, {values['PlicNumSources']} in soc_top")
    return errors


def check_dts(blocks: dict[str, AddrmapNode], dts: Path) -> list[str]:
    rdl = {}
    for node, (block, reg) in DTS_NODES.items():
        rdl[node] = blocks[block].absolute_address + (offsets(blocks[block])[reg] if reg else 0)
    found: dict[str, int] = {}
    errors = []
    for name, digits in re.findall(r"([\w-]+)@([0-9a-f]+) \{", dts.read_text(encoding="utf-8")):
        if name not in DTS_NODES:
            continue
        address = int(digits, 16)
        block = blocks[DTS_NODES[name][0]]
        if block.is_array:
            # Each node of an array of equal blocks may be any of them.
            index, rest = divmod(address - rdl[name], block.array_stride)
            if rest == 0 and 0 <= index < block.n_elements:
                address = rdl[name]
            if name in found:
                errors += compare(f"{dts.name} node", {name: rdl[name]}, {name: address})
                continue
        found[name] = address
    return errors + compare(f"{dts.name} node", rdl, found)


def check_gpio_pins(board: str, dts: Path) -> list[str]:
    """Compare ngpios in a board's devicetree with NumGpio in its wrapper."""
    wrapper = ROOT / f"rtl/platform/fpga/boards/{board}/corejack_{board}_wrap.sv"
    counts = [
        re.findall(pattern, path.read_text(encoding="utf-8"))
        for pattern, path in ((r"\bNumGpio = (\d+);", wrapper), (r"\bngpios = <(\d+)>;", dts))
    ]
    if len(counts[0]) != 1 or counts[0] != counts[1]:
        return [f"{board}: NumGpio {counts[0]} in the wrapper, ngpios {counts[1]} in {dts.name}"]
    return []


def constants(path: str, pattern: str, base: int = 16) -> dict[str, int]:
    """Return the name -> value pairs that pattern finds in an RTL file."""
    text = (ROOT / path).read_text(encoding="utf-8")
    found = {
        name.lower(): int(value.replace("_", ""), base) for name, value in re.findall(pattern, text)
    }
    if not found:
        raise SystemExit(f"ERROR: no register constants found in {path}")
    return found


def check_offsets(blocks: dict[str, AddrmapNode]) -> list[str]:
    reggen = r"_(\w+)_OFFSET = \d+'h ?([0-9a-f]+)"
    clint = constants("deps/clint/src/clint_reg_pkg.sv", "CLINT" + reggen)
    idma = constants("deps/idma/target/rtl/idma_reg32_3d_reg_pkg.sv", "IDMA_REG32_3D" + reggen)
    idma |= constants(
        "rtl/platform/corejack_idma_socket_adapter.sv", r"(Irq)StatusOffset = 12'h([0-9A-F]+)"
    )
    idma["irq_status"] = idma.pop("irq")

    uart_index = constants(
        "deps/obi_peripherals/hw/obi_uart/obi_uart_pkg.sv",
        r"\n  localparam .* RegAddr(\w+) = 3'b([01]+)",
        base=2,
    )
    uart = {name: 4 * index for name, index in uart_index.items() if name not in UART_DIVISOR}

    plic_base = constants(
        "rtl/platform/soc_plic.sv", r"logic \[31:0\] (\w+?)(?:Base|Addr) += 32'h([0-9A-F_]+)"
    )
    plic_rdl = offsets(blocks["plic"])
    plic = {
        "priority_0": plic_base["prio"],
        "pending_0": plic_base["pending"],
        "enable_0": plic_base["enable"],
        "threshold": plic_base["threshold"],
        "claim": plic_base["claim"],
    }

    return (
        compare("clint", offsets(blocks["clint"]), clint)
        + compare("idma", offsets(blocks["idma"]), idma)
        + compare("uart", offsets(blocks["uart"]), uart)
        + compare("plic", {name: plic_rdl[name] for name in plic}, plic)
    )


def main() -> int:
    blocks = load_blocks()
    errors = check_soc_top(blocks, ROOT / "rtl/top/soc_top.sv") + check_offsets(blocks)
    for xlen in (32, 64):
        dts = ROOT / f"sw/zephyr/dts/riscv/corejack/corejack_rv{xlen}_common.dtsi"
        errors += check_dts(blocks, dts)
    for dts in sorted((ROOT / "sw/zephyr/boards/corejack").glob("*/corejack_*.dtsi")):
        errors += check_gpio_pins(dts.stem.removeprefix("corejack_"), dts)
    for error in errors:
        print(f"ERROR: {error}", file=sys.stderr)
    if errors:
        return 1
    print("Register map check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
