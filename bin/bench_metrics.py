#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Collect passing bench_smoke runs from cocotb and FPGA UART logs."""

import argparse
import csv
import os
import re
import subprocess
import sys
from functools import cache
from pathlib import Path

import fpga_metrics
import validate_target as targets


def measurements(log: Path, target: str, board: str, core: str) -> dict[str, int | str]:
    """Accept exactly one complete benchmark, ignoring loader and build chatter."""
    text = log.read_text(encoding="utf-8", errors="replace")
    variant = "sim" if target == "sim" else "debug"
    start, state, accum, end = targets.resolve_uart_banner(
        "baremetal", variant, core, board, "bench_smoke"
    )
    if target == "sim":
        if "SW reported PASS" not in text or "TESTS=1 PASS=1 FAIL=0 SKIP=0" not in text:
            raise ValueError(f"{log}: missing software or cocotb PASS")
        lines = [line.split(" SW: ", 1)[1] for line in text.splitlines() if " SW: " in line]
    else:
        lines = text.splitlines()
    if lines.count(start) != 1 or lines.count(end) != 1 or "bench_smoke FAIL" in text:
        raise ValueError(f"{log}: expected one passing bench_smoke run")
    block = lines[lines.index(start) + 1:lines.index(end)]
    if len(block) != 5 or block[1:3] != [state, accum]:
        raise ValueError(f"{log}: incomplete benchmark or wrong checksum")

    def number(key: str, line: str) -> int:
        match = re.fullmatch(rf"{key}: ([1-9][0-9]*)", line)
        if not match:
            raise ValueError(f"{log}: invalid {key} line {line!r}")
        return int(match[1])

    iters = number("iters", block[0])
    cycles = number("cycles", block[3])
    hz = number("clock_hz", block[4])
    if cycles % 2:
        raise ValueError(f"{log}: cycle count is not a whole number of CLINT ticks")
    return {
        "iters": iters, "clock_hz": hz, "cycles": cycles,
        "state": state.split()[-1], "accum": accum.split()[-1],
    }


@cache
def design_hash() -> str:
    return subprocess.check_output(["bin/design_input_hash.sh"], text=True).strip()


def soc_luts(board: str, core: str, config: dict[str, str]) -> int | None:
    """Only normalize with a routed report from matching design inputs."""
    root = Path(os.environ.get("FPGA_WORK_ROOT", config["FPGA_WORK_ROOT"]))
    reports = Path(os.environ.get("FPGA_REPORT_DIR", root / "reports"))
    report = reports / "utilization_hier.rpt"
    manifest = reports.parent / ".corejack_bitstream_manifest"
    if not report.is_file() or not manifest.is_file():
        return None
    if fpga_metrics.provenance(manifest, board, core, design_hash())["inputs"] != "match":
        return None
    return int(fpga_metrics.utilization(report, config["FPGA_TOP"])["luts"])


def collect(board: str, core: str, target: str, log: Path) -> dict[str, object]:
    config = targets.target_config(core, board, *targets.load_descriptors(core, board))
    values = measurements(log, target, board, core)
    hz, cycles, iters = (int(values[k]) for k in ("clock_hz", "cycles", "iters"))
    if hz != int(config["SOC_CLK_HZ"]):
        raise ValueError(f"{log}: clock_hz does not match BOARD={board}")

    build = Path("sw/build") / target / core / config["TOOLCHAIN"] / "bench_smoke"
    cache_file = build / "cmake/CMakeCache.txt"
    settings = cache_file.read_text(encoding="utf-8").splitlines()
    for key, value in (("BOARD", board), ("CORE", core), ("TARGET", target)):
        if f"COREJACK_{key}:STRING={value}" not in settings:
            raise ValueError(f"{cache_file}: firmware does not match {key}={value}")
    image = build / "bench_smoke.bin"
    info = image.stat()
    if not info.st_size or info.st_mtime_ns > log.stat().st_mtime_ns:
        raise ValueError(f"{image}: empty or newer than {log}")

    luts = soc_luts(board, core, config)
    rate = iters * hz / cycles
    return {
        "board": board, "core": core, "target": target, **values,
        "cycles_per_iter": f"{cycles / iters:.5f}",
        "elapsed_ms": f"{1000 * cycles / hz:.5f}",
        "iters_per_s": f"{rate:.3f}",
        "soc_luts": luts,
        "iters_per_s_per_1000_luts": f"{rate * 1000 / luts:.3f}" if luts else "",
        "bin_bytes": info.st_size,
        "log": str(log),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--board", required=True)
    parser.add_argument("--out", type=Path, required=True)
    for target in ("sim", "fpga"):
        parser.add_argument(
            f"--{target}", nargs=2, action="append", default=[], metavar=("CORE", "LOG")
        )
    args = parser.parse_args()
    if not (args.sim or args.fpga):
        parser.error("supply at least one --sim or --fpga CORE LOG")
    try:
        rows = []
        for target, runs in (("sim", args.sim), ("fpga", args.fpga)):
            if len({core for core, _ in runs}) != len(runs):
                raise ValueError(f"duplicate {target} core")
            for core, log in runs:
                rows.append(collect(args.board, core, target, Path(log)))
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("w", encoding="utf-8", newline="") as output:
            writer = csv.DictWriter(output, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Error collecting bench_smoke: {exc}", file=sys.stderr)
        return 1
    print(f"bench_smoke: wrote {len(rows)} rows to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
