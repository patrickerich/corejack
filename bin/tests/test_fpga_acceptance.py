# SPDX-License-Identifier: Apache-2.0
"""Exercise the Make entry points and acceptance loop without FPGA hardware."""

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def bench(tmp_path: Path) -> Path:
    for name in ("Makefile", "mk"):
        (tmp_path / name).symlink_to(ROOT / name)
    (tmp_path / "corejack.core").write_text("name: corejack:corejack:platform:1.0\n")
    tools = tmp_path / "bin"
    tools.mkdir()
    for name in ("fpga_debug_acceptance.sh", "validate_target.py"):
        (tools / name).symlink_to(ROOT / "bin" / name)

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
    ],
)
def test_bad_selection_fails_before_build(bench: Path, args: list[str], error: str) -> None:
    result = run_acceptance(bench, "fpga-debug-accept", *args)
    assert result.returncode != 0
    assert error in result.stderr
    assert not (bench / "calls").exists()
