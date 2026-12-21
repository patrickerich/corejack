# SPDX-License-Identifier: Apache-2.0
"""Exercise the reporting target without Vivado or existing FPGA builds."""

import csv
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    for name in ("Makefile", "mk", "corejack.core", "cfg"):
        (tmp_path / name).symlink_to(ROOT / name)
    tools = tmp_path / "bin"
    tools.mkdir()
    for name in ("fpga_metrics.py", "validate_target.py"):
        shutil.copy2(ROOT / "bin" / name, tools / name)
    hasher = tools / "design_input_hash.sh"
    hasher.write_text("#!/bin/sh\necho current\n")
    hasher.chmod(0o755)
    return tmp_path


def run_metrics(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["make", "fpga-metrics", *args],
        cwd=repo,
        env={"PATH": os.environ["PATH"], "PYTHON": sys.executable},
        text=True,
        capture_output=True,
        timeout=20,
    )


def write_reports(repo: Path, board: str) -> Path:
    reports = repo / "build" / "fpga" / board / "ibex" / "fusesoc-fpga" / "reports"
    reports.mkdir(parents=True)
    top = f"corejack_{board}_wrap"
    header, count = ("URAM |", "2 |") if board == "axku5" else ("", "")
    (reports / "utilization_hier.rpt").write_text(
        f"""| Tool Version : Vivado v.2025.2.1
| Design : {top}
| Device : test-part
| Design State : Routed
| Instance | Module | Total LUTs | FFs | RAMB36 | RAMB18 | {header} DSP Blocks |
| {top} | (top) | 150 | 120 | 4 | 3 | {count} 7 |
|   ({top}) | (top) | 10 | 10 | 0 | 0 | {count} 0 |
|   i_soc_top | soc_top | 140 | 110 | 4 | 3 | {count} 7 |
"""
    )
    (reports / "timing_key.txt").write_text(
        "# Slack in ns\nCORE_CLK_PERIOD_NS=40.000\nCORE_CLK_WNS_NS=2.345\n"
        "DESIGN_WNS_NS=-0.125\nDESIGN_TIMING_MET=0\n"
    )
    return reports


def test_collect_available_builds(repo: Path) -> None:
    write_reports(repo, "arty_a7_100t")
    reports = write_reports(repo, "axku5")
    (reports.parent / ".corejack_bitstream_manifest").write_text(
        "BOARD=axku5\nCORE=ibex\nDESIGN_INPUT_HASH=current\nUART_LOADER=0\n"
    )
    result = run_metrics(repo)
    assert result.returncode == 0, result.stderr
    assert "Skipping" in result.stderr
    with (repo / "build/fpga/metrics.csv").open(newline="") as output:
        arty, axku5 = csv.DictReader(output)
    assert (arty["board"], arty["uram"], arty["inputs"]) == ("arty_a7_100t", "", "unknown")
    assert (axku5["board"], axku5["uram"], axku5["inputs"]) == ("axku5", "2", "match")
    for row in (arty, axku5):
        assert (row["luts"], row["ffs"], row["dsps"]) == ("150", "120", "7")
        assert (row["ramb36"], row["ramb18"], row["bram36_equiv"]) == ("4", "3", "5.5")
        assert (row["clock_mhz"], row["core_clk_wns_ns"]) == ("25.000", "2.345")
        assert (row["design_wns_ns"], row["design_timing_met"]) == ("-0.125", "0")


@pytest.mark.parametrize(
    ("mode", "expected"),
    [("exact_current_head", "different"), ("best_effort_bitstream_timestamp", "unknown")],
)
def test_selected_build(repo: Path, mode: str, expected: str) -> None:
    reports = write_reports(repo / "experiment", "axku5")
    (reports.parent / ".corejack_bitstream_manifest").write_text(
        f"BOARD=axku5\nCORE=ibex\nDESIGN_INPUT_HASH=old\nGIT_COMMIT_MODE={mode}\n"
    )
    result = run_metrics(
        repo, "BOARD=axku5", "CORE=ibex", f"FPGA_REPORT_DIR={reports}", "FPGA_METRICS_CSV=one.csv"
    )
    assert result.returncode == 0, result.stderr
    with (repo / "one.csv").open(newline="") as output:
        row, = csv.DictReader(output)
    assert row["inputs"] == expected


@pytest.mark.parametrize(
    ("filename", "before", "after", "error"),
    [
        ("timing_key.txt", "", "", "timing_key.txt"),
        ("timing_key.txt", "2.345", "NaN", "CORE_CLK_WNS_NS"),
        ("timing_key.txt", "MET=0", "MET=1", "DESIGN_TIMING_MET"),
        ("utilization_hier.rpt", "150", "-", "Total LUTs"),
        ("utilization_hier.rpt", "Routed", "Placed", "routed design"),
        ("../.corejack_bitstream_manifest", "", "BOARD=axku5\nCORE=cvw\n", "manifest"),
    ],
)
def test_invalid_build(repo: Path, filename: str, before: str, after: str, error: str) -> None:
    report = write_reports(repo, "axku5") / filename
    if before:
        report.write_text(report.read_text().replace(before, after))
    elif after:
        report.write_text(after)
    else:
        report.unlink()
    result = run_metrics(repo, "BOARD=axku5", "CORE=ibex")
    assert result.returncode != 0
    assert error in result.stderr
    assert not (repo / "build/fpga/metrics.csv").exists()
