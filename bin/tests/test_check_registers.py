from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "bin"))

import check_registers  # noqa: E402

SOC_TOP = ROOT / "rtl/top/soc_top.sv"
DTS = ROOT / "sw/zephyr/dts/riscv/corejack/corejack_rv32_common.dtsi"


def edited(source: Path, tmp_path: Path, old: str, new: str) -> Path:
    text = source.read_text(encoding="utf-8")
    assert old in text
    copy = tmp_path / source.name
    copy.write_text(text.replace(old, new), encoding="utf-8")
    return copy


def test_register_map_matches_soc_top_and_devicetree() -> None:
    blocks = check_registers.load_blocks()
    assert check_registers.check_soc_top(blocks, SOC_TOP) == []
    assert check_registers.check_dts(blocks, DTS) == []


def test_moved_block_is_reported(tmp_path: Path) -> None:
    soc_top = edited(SOC_TOP, tmp_path, "UartBaseAddr = 32'h1000_0000", "UartBaseAddr = 32'h1100_0000")
    errors = check_registers.check_soc_top(check_registers.load_blocks(), soc_top)
    assert errors == ["base address of uart: RDL 0x10000000, source 0x11000000"]


def test_too_small_window_is_reported(tmp_path: Path) -> None:
    soc_top = edited(SOC_TOP, tmp_path, "TimerSize = 32'h0000_1000", "TimerSize = 32'h0000_0100")
    errors = check_registers.check_soc_top(check_registers.load_blocks(), soc_top)
    assert errors == ["timer: registers do not fit the TimerSize window"]


def test_new_plic_source_is_reported(tmp_path: Path) -> None:
    soc_top = edited(SOC_TOP, tmp_path, "PlicNumSources = 10", "PlicNumSources = 11")
    errors = check_registers.check_soc_top(check_registers.load_blocks(), soc_top)
    assert errors == ["plic: 10 sources in RDL, 11 in soc_top"]


def test_moved_devicetree_node_is_reported(tmp_path: Path) -> None:
    dts = edited(DTS, tmp_path, "timer@200bff8", "timer@2004000")
    errors = check_registers.check_dts(check_registers.load_blocks(), dts)
    assert errors == [f"{dts.name} node timer: RDL 0x200bff8, source 0x2004000"]


def test_misplaced_timer_node(tmp_path: Path) -> None:
    blocks = check_registers.load_blocks()
    # The timers are equal, so one node may have the address of another timer.
    assert check_registers.check_dts(blocks, edited(DTS, tmp_path, "5300 {", "5200 {")) == []
    dts = edited(DTS, tmp_path, "pwm@10005100", "pwm@10005400")
    errors = check_registers.check_dts(blocks, dts)
    assert errors == [f"{dts.name} node pwm: RDL 0x10005000, source 0x10005400"]


def test_gpio_pin_count_mismatch_is_reported(tmp_path: Path) -> None:
    dts = ROOT / "sw/zephyr/boards/corejack/corejack_axku5/corejack_axku5.dtsi"
    assert check_registers.check_gpio_pins("axku5", dts) == []
    dts = edited(dts, tmp_path, "ngpios = <11>;", "ngpios = <20>;")
    errors = check_registers.check_gpio_pins("axku5", dts)
    assert errors == [f"axku5: NumGpio ['11'] in the wrapper, ngpios ['20'] in {dts.name}"]


def test_missing_and_moved_registers_are_reported() -> None:
    errors = check_registers.compare("uart", {"lcr": 0xC, "spr": 0x1C}, {"lcr": 0x10})
    assert errors == ["uart lcr: RDL 0xc, source 0x10", "uart spr: RDL 0x1c, source absent"]
