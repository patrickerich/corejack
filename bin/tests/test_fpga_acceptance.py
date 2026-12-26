# SPDX-License-Identifier: Apache-2.0
"""Exercise the Make entry points and acceptance loop without FPGA hardware."""

import csv
import os
import pty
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
skip_build=
if [[ $1 == -o ]]; then
  skip_build=$2
  shift 2
fi
target=$1
if [[ $target == fpga-pgm && -n ${REAL_MAKE:-} ]]; then
  exec "$REAL_MAKE" -n MAKE=echo "$@"
fi
shift
export "$@"
echo "$target ${SW_APP:-}" >> calls
if [[ ${SW_APP:-} == bench_smoke || ${SW_APP:-} == coremark ]] &&
   [[ $target == sim-run-sw || $target == fpga-uart-load-sw ]]; then
  if [[ $target == sim-run-sw ]]; then
    if [[ $SW_APP == coremark ]]; then
      test "${SIM_TIMEOUT_CYCLES:-}" = "${EXPECTED_TIMEOUT:-60000000}"
    else
      test "$SIM_TIMEOUT_CYCLES" = 8000000
    fi
    exec > "$SIM_BENCH_LOG.log"
    if [[ $SW_APP == coremark ]]; then
      sed '$d; s/^/INFO cocotb.soc_dut SW: /' sim.txt
      echo 'INFO cocotb.soc_dut SW emitted expected UART text: coremark done'
    else
      sed 's/^/INFO cocotb.soc_dut SW: /' sim.txt
      echo 'SW reported PASS with status 0x00000001'
    fi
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
  openocd)
    echo "Examination succeed"
    echo "Listening on port 3333 for gdb connections"
    exec sleep 20
    ;;
  sw-build | zephyr-build) sleep "${BUILD_SECONDS:-0}" ;;
  fpga-run-sw | fpga-run-zephyr)
    # Like the real targets, build first unless told not to.
    build=sw-build firmware=baremetal
    if [[ $target == fpga-run-zephyr ]]; then
      build=zephyr-build firmware=zephyr
    fi
    if [[ $skip_build != "$build" ]]; then
      sleep "${BUILD_SECONDS:-0}"
    fi
    "$PYTHON" bin/validate_target.py --core "$CORE" --board "$BOARD" --uart-banner \\
      --firmware "$firmware" --variant debug >&"$UART_FD"
    sleep 0.3
    ;;
esac
"""
    )
    make.chmod(0o755)
    return tmp_path


def run_acceptance(bench: Path, *args: str) -> subprocess.CompletedProcess[str]:
    make = shutil.which("make")
    assert make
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


@pytest.mark.parametrize("override", ["default", "empty", "environment", "command"])
def test_fpga_work_root_precedence(bench: Path, override: str) -> None:
    # Use the real Makefile. Even a dry run executes recursive Make commands.
    args = ["make", "BOARD=arty_a7_100t", "CORE=cvw"]
    env = {"PATH": os.environ["PATH"], "PYTHON": sys.executable}
    root = bench / "build/fpga/arty_a7_100t/cvw/fusesoc-fpga"
    if override == "empty":
        env["FPGA_WORK_ROOT"] = ""
    if override in ("environment", "command"):
        root = bench / "custom"
        env["FPGA_WORK_ROOT"] = str(root)
    if override == "command":
        root = bench / "explicit"
        args.append(f"FPGA_WORK_ROOT={root}")

    def run(*targets: str) -> str:
        return subprocess.run(
            [*args, *targets], cwd=bench, env=env, text=True, capture_output=True,
            check=True, timeout=20,
        ).stdout

    commands = run("-n", "-o", "deps-core", "MAKE=echo", "fpga-bit", "fpga-report", "fpga-pgm")
    assert f'--work-root "{root}"' in commands
    assert f'--manifest "{root}/.corejack_bitstream_manifest"' in commands
    assert f'"{root}/reports"' in commands
    assert f'-C "{root}" pgm' in commands
    assert f"FPGA_WORK_ROOT={root}" in run("target-config").splitlines()


@pytest.mark.parametrize("matching", [True, False])
def test_skip_bit_programs_only_verified_work_root(bench: Path, matching: bool) -> None:
    root = bench / "custom"
    root.mkdir()
    bit = root / "corejack_corejack_platform_1.0.bit"
    bit.touch()
    recorded = bit if matching else bench / bit.name
    recorded.touch()
    (root / ".corejack_bitstream_manifest").write_text(
        f"BOARD=arty_a7_100t\nCORE=cvw\nCORE_TYPE=7\nUART_LOADER=1\nBITSTREAM={recorded}\n"
    )
    # Keep the mock for firmware and use the real programming recipe with a dry run.
    make = shutil.which("make")
    assert make
    result = subprocess.run(
        [
            "bin/fpga_debug_acceptance.sh", "--board", "arty_a7_100t", "--cores", "cvw",
            "--skip-bit", "--skip-sim", "--skip-run",
        ],
        cwd=bench,
        env={
            "PATH": f"{bench / 'bin'}:{os.environ['PATH']}",
            "PYTHON": sys.executable,
            "REAL_MAKE": make,
            "FPGA_WORK_ROOT": "custom/",
        },
        text=True,
        capture_output=True,
        timeout=20,
    )
    if not matching:
        assert result.returncode != 0
        assert "stale or mismatched bitstream" in result.stderr
        assert " pgm" not in result.stdout
        return
    assert result.returncode == 0, result.stderr
    assert f'-C "{root}" pgm' in result.stdout
    assert f"work_root={root}" in result.stdout
    assert f"bitstream={bit}" in result.stdout


def test_sweep_reuses_build_and_keeps_each_capture(bench: Path) -> None:
    apps = ["hello_world", "dma_smoke", "plic_smoke"]
    reports = bench / "reports"
    reports.mkdir()
    (reports / "timing_key.txt").write_text("CORE_CLK_WNS_NS=2.5\nDESIGN_TIMING_MET=1\n")
    result = run_acceptance(
        bench, "fpga-accept", "FPGA_ACCEPT_CORES=cvw", f"FPGA_ACCEPT_APPS={' '.join(apps)}"
    )
    assert result.returncode == 0, result.stderr
    assert "core_clk_wns=2.5ns" in result.stdout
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


@pytest.mark.parametrize("firmware", ["baremetal", "zephyr"])
def test_slow_build_does_not_use_up_uart_capture(bench: Path, firmware: str) -> None:
    master, slave = pty.openpty()
    try:
        result = subprocess.run(
            [
                "bin/fpga_debug_acceptance.sh", "--board", "arty_a7_100t", "--cores", "ibex",
                "--firmware", firmware, "--uart", os.ttyname(slave), "--uart-timeout", "1",
                "--skip-sim", "--skip-bit", "--skip-pgm", "--skip-step",
            ],
            cwd=bench,
            env={
                "PATH": f"{bench / 'bin'}:{os.environ['PATH']}",
                "PYTHON": sys.executable,
                "FPGA_WORK_ROOT": str(bench),
                "BUILD_SECONDS": "2",
                "UART_FD": str(master),
            },
            pass_fds=(master,),
            text=True,
            capture_output=True,
            timeout=20,
        )
    finally:
        os.close(master)
        os.close(slave)
    assert result.returncode == 0, result.stderr
    assert f"UART capture matched expected {firmware} banner" in result.stdout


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
        (["SW_APP=coremark", "UART_DEV="], "requires --uart"),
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


COREMARK_SHORT = """coremark start
clock_hz: 25000000
2K performance run parameters for coremark.
CoreMark Size    : 666
Total ticks      : 123456
Total time (secs): 0
ERROR! Must execute for at least 10 secs for a valid result!
Iterations       : 1
Compiler version : GCC 16.1.0
Compiler flags   : -O3
Memory location  : Stack (SRAM)
seedcrc          : 0xe9f5
[0]crclist       : 0xe714
[0]crcmatrix     : 0x1fd7
[0]crcstate      : 0x8e3a
[0]crcfinal      : 0xe714
Errors detected
coremark done
"""


def prepare_coremark(bench: Path, run: str, iterations: int, report: str) -> None:
    for target in ("sim", "fpga"):
        build = bench / "sw/build" / target / "cvw/riscv-multilib/coremark"
        (build / "cmake").mkdir(parents=True)
        (build / "coremark.bin").write_bytes(b"same firmware")
        (build / "cmake/CMakeCache.txt").write_text(
            "COREJACK_CORE:STRING=cvw\nCOREJACK_BOARD:STRING=arty_a7_100t\n"
            f"COREJACK_TARGET:STRING={target}\nCOREMARK_RUN:STRING={run}\n"
            f"COREMARK_ITERATIONS:STRING={iterations}\n"
        )
        (bench / f"{target}.txt").write_text(report, newline="\r\n")


def test_coremark_short_run_has_no_score(bench: Path) -> None:
    prepare_coremark(bench, "performance", 1, COREMARK_SHORT)
    result = run_acceptance(bench, "fpga-debug-accept", "FPGA_ACCEPT_APPS=hello_world,coremark")
    assert result.returncode == 0, result.stderr
    with (bench / "logs/fpga_acceptance/coremark_arty_a7_100t.csv").open() as output:
        sim, fpga = csv.DictReader(output)
    assert (sim["target"], fpga["target"]) == ("sim", "fpga")
    for row in (sim, fpga):
        assert (row["status"], row["cycles"], row["crcfinal"]) == ("short", "246912", "0xe714")
        assert row["iters_per_s"] == row["iters_per_s_per_1000_luts"] == ""


def test_coremark_calibrated_validation_uses_ticks(bench: Path) -> None:
    report = COREMARK_SHORT.replace("performance", "validation").replace("123456", "131250000")
    report = report.replace("0xe9f5", "0x18f2").replace("0xe714", "0xe3c1")
    report = report.replace("0x1fd7", "0x0747").replace("0x8e3a", "0x8d84")
    report = report.replace(
        "0\nERROR! Must execute for at least 10 secs for a valid result!",
        "10\nIterations/Sec   : 21",
    ).replace("Iterations       : 1", "Iterations       : 210")
    report = report.replace(
        "Errors detected", "Correct operation validated. See README.md for run and reporting rules."
    )
    prepare_coremark(bench, "validation", 0, report)
    result = run_acceptance(bench, "fpga-debug-accept", "SW_APP=coremark")
    assert result.returncode == 0, result.stderr
    with (bench / "logs/fpga_acceptance/coremark_arty_a7_100t.csv").open() as output:
        sim, fpga = csv.DictReader(output)
    for row in (sim, fpga):
        assert (row["status"], row["run"]) == ("validated", "validation")
        assert row["iters_per_s"] == "20.000"


@pytest.mark.parametrize(
    ("before", "after"),
    [
        ("0x1fd7", "0xffff"),
        ("123456", "0"),
        ("123456", "125000000"),
        ("Errors detected", "Correct operation validated."),
        ("coremark done", ""),
        ("Iterations       : 1", "Iterations       : 2"),
        ("CoreMark Size", "ERROR! list crc\nCoreMark Size"),
    ],
)
def test_coremark_reject_bad_capture(bench: Path, before: str, after: str) -> None:
    prepare_coremark(bench, "performance", 1, COREMARK_SHORT)
    (bench / "fpga.txt").write_text(COREMARK_SHORT.replace(before, after))
    result = run_acceptance(bench, "fpga-debug-accept", "SW_APP=coremark")
    assert result.returncode != 0
    assert "Error collecting coremark" in result.stderr
    assert "==> PASS:" not in result.stdout


def test_coremark_sweep_requires_cocotb_and_matching_seed_set(bench: Path) -> None:
    prepare_coremark(bench, "performance", 1, COREMARK_SHORT)
    log = bench / "cvw-coremark.log"
    text = "".join(f"INFO cocotb.soc_dut SW: {line}\n" for line in COREMARK_SHORT.splitlines())
    text += "TESTS=1 PASS=1 FAIL=0 SKIP=0\n"
    log.write_text(text)
    args = (
        "sim-bench-csv", "SIM_BENCH_APP=coremark", "SIM_SWEEP_LOG_DIR=.",
        "SIM_SWEEP_CORES=ibex cvw", "SIM_SWEEP_SKIP=ibex/coremark",
    )
    result = run_acceptance(bench, *args)
    assert result.returncode == 0, result.stderr
    with (bench / "coremark.csv").open() as output:
        row, = csv.DictReader(output)
    assert row["core"] == "cvw" and row["status"] == "short"
    for bad in (
        text.replace("PASS=1 FAIL=0", "PASS=0 FAIL=1"),
        text.replace("performance", "validation"),
        text + text,
    ):
        log.write_text(bad)
        assert run_acceptance(bench, *args).returncode != 0


def test_coremark_acceptance_timeout_override(bench: Path) -> None:
    prepare_coremark(bench, "performance", 1, COREMARK_SHORT)
    result = run_acceptance(
        bench, "fpga-debug-accept", "SW_APP=coremark",
        "SIM_TIMEOUT_CYCLES=70000000", "EXPECTED_TIMEOUT=70000000",
    )
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize(
    ("app", "cycles"),
    [("coremark", 60000000), ("bench_smoke", 8000000), ("hello_world", 1000000)],
)
def test_single_simulation_timeout(bench: Path, app: str, cycles: int) -> None:
    result = run_acceptance(
        bench, "--eval=timeout-check:;@echo $(SIM_TIMEOUT_CYCLES)", "timeout-check", f"SW_APP={app}"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == str(cycles)


def test_mixed_sweep_timeout(bench: Path) -> None:
    # Echo the worker command so the real simulator never starts.
    args = (
        "sim-sweep-core", "MAKE=echo", "SIM_SWEEP_APPS=coremark hello_world",
        "SIM_SWEEP_LOG_DIR=.",
    )
    for extra, coremark, hello in (
        ([], 60000000, 8000000),
        (["SIM_SWEEP_TIMEOUT_CYCLES=70000000"], 70000000, 70000000),
    ):
        result = run_acceptance(bench, *args, *extra)
        assert result.returncode == 0, result.stderr
        for app, cycles in (("coremark", coremark), ("hello_world", hello)):
            command = (bench / f"cvw-{app}.log").read_text()
            assert f"SIM_TIMEOUT_CYCLES={cycles}" in command.split()
