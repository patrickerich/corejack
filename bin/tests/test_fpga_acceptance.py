# SPDX-License-Identifier: Apache-2.0
"""Exercise the Make entry points and acceptance loop without FPGA hardware."""

import csv
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def bench(tmp_path: Path) -> Path:
    for name in ("Makefile", "mk", "cfg"):
        (tmp_path / name).symlink_to(ROOT / name)
    (tmp_path / "corejack.core").write_text("name: corejack:corejack:platform:1.0\n")
    tools = tmp_path / "bin"
    tools.mkdir()
    for name in (
        "fpga_debug_acceptance.sh", "validate_target.py", "bench_metrics.py", "fpga_metrics.py"
    ):
        shutil.copy2(ROOT / "bin" / name, tools / name)

    # Stand in for the nested Make invocations. Produce a matching manifest
    # and use the real banner resolver to emulate a UART-loader core.
    (tools / "write_bitstream_manifest.sh").symlink_to("/bin/true")
    make = tools / "make"
    make.write_text(
        """#!/bin/bash
set -eu
target=$1
shift
export "$@"
echo "$target ${SW_APP:-}" >> calls
if [[ ${SW_APP:-} == bench_smoke && ($target == sim-run-sw || $target == fpga-uart-load-sw) ]]; then
  if [[ $target == sim-run-sw ]]; then
    test "$SIM_TIMEOUT_CYCLES" = 8000000
    exec > "$SIM_BENCH_LOG.log"
    sed 's/^/INFO cocotb.soc_dut SW: /' sim.txt
    echo 'SW reported PASS with status 0x00000001'
    echo 'TESTS=1 PASS=1 FAIL=0 SKIP=0'
  else
    echo 'Released core'
    cat fpga.txt
  fi
  exit 0
fi
case "$target" in
  target-config) echo CORE_TYPE=7 ;;
  fpga-bit)
    if [[ "$FPGA_WORK_ROOT" != "$PWD" ]]; then
      echo "Refusing to write mock FPGA artifacts outside the test directory" >&2
      exit 1
    fi
    bit="$FPGA_WORK_ROOT/corejack_corejack_platform_1.0.bit"
    touch "$bit"
    printf '%s\\n' "BOARD=$BOARD" "CORE=$CORE" CORE_TYPE=7 UART_LOADER=1 BITSTREAM="$bit" \\
      > "$FPGA_WORK_ROOT/.corejack_bitstream_manifest"
    ;;
  fpga-uart-load-sw)
    "$PYTHON" bin/validate_target.py --core "$CORE" --board "$BOARD" --uart-banner \\
      --variant loader --uart-app "${FAKE_APP:-$SW_APP}"
    ;;
esac
"""
    )
    make.chmod(0o755)
    return tmp_path


def run_acceptance(bench: Path, *args: str) -> subprocess.CompletedProcess[str]:
    make = shutil.which("make")
    assert make
    # The board descriptor overrides environment variables in the real Makefile.
    return subprocess.run(
        [
            make,
            "BOARD=arty_a7_100t",
            "CORE=cvw",
            "UART_DEV=/dev/null",
            f"FPGA_WORK_ROOT={bench}",
            *args,
        ],
        cwd=bench,
        env={
            "PATH": f"{bench / 'bin'}:{os.environ['PATH']}",
            "PYTHON": sys.executable,
        },
        text=True,
        capture_output=True,
        timeout=20,
    )


def test_sweep_reuses_build_and_keeps_each_capture(bench: Path) -> None:
    apps = ["hello_world", "dma_smoke", "plic_smoke"]
    result = run_acceptance(
        bench, "fpga-accept", "FPGA_ACCEPT_CORES=cvw", f"FPGA_ACCEPT_APPS={' '.join(apps)}"
    )
    assert result.returncode == 0, result.stderr
    calls = (bench / "calls").read_text().splitlines()
    assert sum(line.startswith("fpga-bit ") for line in calls) == 1
    assert sum(line.startswith("fpga-pgm ") for line in calls) == len(apps)
    for target in ("sim-run-sw", "fpga-uart-load-sw"):
        assert [x for x in calls if x.startswith(target)] == [f"{target} {app}" for app in apps]
    logs = bench / "logs/fpga_acceptance"
    for app in apps:
        assert f"==> PASS: CORE=cvw BOARD=arty_a7_100t APP={app}" in result.stdout
        assert (logs / f"uart_loader_baremetal_arty_a7_100t_cvw_{app}.log").is_file()


def test_wrong_app_fails_even_with_a_success_banner(bench: Path) -> None:
    result = run_acceptance(
        bench, "fpga-debug-accept", "FPGA_ACCEPT_APPS=dma_smoke,plic_smoke", "FAKE_APP=hello_world"
    )
    assert result.returncode != 0
    assert "UART capture missing expected text for CORE=cvw APP=dma_smoke" in result.stderr
    assert "==> PASS:" not in result.stdout
    assert "fpga-uart-load-sw plic_smoke" not in (bench / "calls").read_text()


def test_single_app_keeps_original_log_path(bench: Path) -> None:
    result = run_acceptance(bench, "fpga-debug-accept", "SW_APP=dma_smoke")
    assert result.returncode == 0, result.stderr
    assert "fpga-uart-load-sw dma_smoke" in (bench / "calls").read_text()
    assert (bench / "logs/fpga_acceptance/uart_loader_baremetal_arty_a7_100t_cvw.log").is_file()


@pytest.mark.parametrize(
    ("args", "error"),
    [
        (["FPGA_ACCEPT_APPS=hello_world missing"], "no UART marker"),
        (["FPGA_ACCEPT_APPS=dma_smoke,dma_smoke"], "duplicate application"),
        (["FPGA_ACCEPT_APPS=hello_world dma_smoke", "FW=zephyr"], "require baremetal"),
        (["FPGA_ACCEPT_APPS=hello_world dma_smoke", "UART_DEV="], "require --uart"),
        (["SW_APP=bench_smoke", "UART_DEV="], "requires --uart"),
    ],
)
def test_bad_selection_fails_before_build(bench: Path, args: list[str], error: str) -> None:
    result = run_acceptance(bench, "fpga-debug-accept", *args)
    assert result.returncode != 0
    assert error in result.stderr
    assert not (bench / "calls").exists()


def prepare_benchmark(bench: Path) -> None:
    for target, cycles in (("sim", 200), ("fpga", 250)):
        build = bench / "sw/build" / target / "cvw/riscv-multilib/bench_smoke"
        (build / "cmake").mkdir(parents=True)
        (build / "bench_smoke.bin").write_bytes(target.encode())
        (build / "cmake/CMakeCache.txt").write_text(
            "COREJACK_CORE:STRING=cvw\nCOREJACK_BOARD:STRING=arty_a7_100t\n"
            f"COREJACK_TARGET:STRING={target}\n"
        )
        (bench / f"{target}.txt").write_text(
            "bench_smoke start\niters: 4096\nstate: 0xf5efd121\naccum: 0x24ff9bbd\n"
            f"cycles: {cycles}\nclock_hz: 25000000\nbench_smoke pass\n",
            newline="\r\n",
        )


@pytest.mark.parametrize("apps", ["bench_smoke", "hello_world,bench_smoke"])
def test_collect_both_targets(bench: Path, apps: str) -> None:
    prepare_benchmark(bench)
    result = run_acceptance(bench, "fpga-debug-accept", f"FPGA_ACCEPT_APPS={apps}")
    assert result.returncode == 0, result.stderr
    with (bench / "logs/fpga_acceptance/bench_smoke_arty_a7_100t.csv").open() as output:
        sim, fpga = csv.DictReader(output)
    assert (sim["target"], sim["cycles"], sim["bin_bytes"]) == ("sim", "200", "3")
    assert (fpga["target"], fpga["cycles"], fpga["bin_bytes"]) == ("fpga", "250", "4")
    assert float(fpga["elapsed_ms"]) == 0.01
    assert float(fpga["iters_per_s"]) == 409600000
    assert fpga["soc_luts"] == fpga["iters_per_s_per_1000_luts"] == ""


@pytest.mark.parametrize("line", ["cycles: 0", "cycles: 123", "cycles: 250\ncycles: 250"])
def test_reject_bad_timer_even_with_pass_marker(bench: Path, line: str) -> None:
    prepare_benchmark(bench)
    log = bench / "fpga.txt"
    log.write_text(log.read_text().replace("cycles: 250", line))
    result = run_acceptance(bench, "fpga-debug-accept", "SW_APP=bench_smoke")
    assert result.returncode != 0
    assert "Error collecting bench_smoke" in result.stderr
    assert "==> PASS:" not in result.stdout
    assert not (bench / "logs/fpga_acceptance/bench_smoke_arty_a7_100t.csv").exists()


def test_sweep_csv_uses_selected_logs_and_current_area(bench: Path) -> None:
    prepare_benchmark(bench)
    log = bench / "cvw-bench_smoke.log"
    uart = (bench / "sim.txt").read_text().splitlines()
    text = "".join(f"INFO cocotb.soc_dut SW: {line}\n" for line in uart)
    text += "SW reported PASS with status 0x00000001\nTESTS=1 PASS=1 FAIL=0 SKIP=0\n"
    log.write_text(text)
    (bench / "ibex-bench_smoke.log").write_text("stale")
    hasher = bench / "bin/design_input_hash.sh"
    hasher.write_text("#!/bin/sh\necho current\n")
    hasher.chmod(0o755)
    reports = bench / "reports"
    reports.mkdir()
    manifest = bench / ".corejack_bitstream_manifest"
    manifest.write_text("BOARD=arty_a7_100t\nCORE=cvw\nDESIGN_INPUT_HASH=current\n")
    (reports / "utilization_hier.rpt").write_text(
        """| Tool Version : Vivado v.2025.2.1
| Design : corejack_arty_a7_100t_wrap
| Device : test-part
| Design State : Routed
| Instance | Module | Total LUTs | FFs | RAMB36 | RAMB18 | DSP Blocks |
| corejack_arty_a7_100t_wrap | (top) | 2000 | 120 | 4 | 3 | 7 |
"""
    )
    args = (
        "sim-bench-csv", "SIM_SWEEP_CORES=ibex cvw", "SIM_SWEEP_SKIP=ibex/bench_smoke",
        "SIM_SWEEP_LOG_DIR=.",
    )
    result = run_acceptance(bench, *args)
    assert result.returncode == 0, result.stderr
    csv_file = bench / "bench_smoke.csv"
    with csv_file.open() as output:
        row, = csv.DictReader(output)
    assert row["core"] == "cvw" and row["soc_luts"] == "2000"
    assert float(row["iters_per_s_per_1000_luts"]) == float(row["iters_per_s"]) / 2

    manifest.write_text(manifest.read_text().replace("current", "old"))
    assert run_acceptance(bench, *args).returncode == 0
    with csv_file.open() as output:
        row, = csv.DictReader(output)
    assert row["soc_luts"] == row["iters_per_s_per_1000_luts"] == ""

    original = csv_file.read_bytes()
    for before, after in (
        ("PASS=1 FAIL=0", "PASS=0 FAIL=1"),
        ("SW reported PASS", "SW reported FAIL"),
        ("state: 0xf5efd121", "state: 0x00000000"),
        ("clock_hz: 25000000", "clock_hz: 1"),
        ("bench_smoke pass", ""),
    ):
        log.write_text(text.replace(before, after))
        assert run_acceptance(bench, *args).returncode != 0
        assert csv_file.read_bytes() == original
    log.write_text(text)
    assert "does not match BOARD" in run_acceptance(bench, *args, "BOARD=axku5").stderr
    os.utime(log, (1, 1))
    assert "newer than" in run_acceptance(bench, *args).stderr
