#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Collect checked benchmark runs from cocotb and FPGA UART logs."""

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


# Seed, list, matrix and state CRCs from upstream core_main.c (2K data set).
COREMARK_CRCS = {
    "performance": ("0xe9f5", "0xe714", "0x1fd7", "0x8e3a"),
    "validation": ("0x18f2", "0xe3c1", "0x0747", "0x8d84"),
}


def coremark_values(log: Path, block: list[str], settings: list[str]) -> dict[str, int | str]:
    """Require the full integer-port report, including upstream's duration check."""
    match = re.fullmatch(
        r"clock_hz: (?P<hz>[1-9]\d*)\n"
        r"2K (?P<run>performance|validation) run parameters for coremark\.\n"
        r"CoreMark Size +: 666\nTotal ticks +: (?P<ticks>[1-9]\d*)\n"
        r"Total time \(secs\): (?P<seconds>\d+)\n"
        r"(?:Iterations/Sec +: (?P<rate>\d+)\n)?"
        r"(?P<warning>ERROR! Must execute for at least 10 secs for a valid result!\n)?"
        r"Iterations +: (?P<iters>[1-9]\d*)\nCompiler version : .+\nCompiler flags +: .+\n"
        r"Memory location +: Stack \(SRAM\)\n"
        r"seedcrc +: (?P<seedcrc>0x[0-9a-f]{4})\n"
        r"\[0\]crclist +: (?P<crclist>0x[0-9a-f]{4})\n"
        r"\[0\]crcmatrix +: (?P<crcmatrix>0x[0-9a-f]{4})\n"
        r"\[0\]crcstate +: (?P<crcstate>0x[0-9a-f]{4})\n"
        r"\[0\]crcfinal +: (?P<crcfinal>0x[0-9a-f]{4})\n"
        r"(?P<status>Errors detected|Correct operation validated\. See README\.md for run "
        r"and reporting rules\.)",
        "\n".join(block),
    )
    if not match:
        raise ValueError(f"{log}: incomplete or unexpected CoreMark output")
    run = match["run"]
    hz, ticks, iters = (int(match[k]) for k in ("hz", "ticks", "iters"))
    if f"COREMARK_RUN:STRING={run}" not in settings or not any(
        f"COREMARK_ITERATIONS:STRING={count}" in settings for count in (0, iters)
    ):
        raise ValueError(f"{log}: CoreMark parameters do not match firmware")
    crcs = {key: match[key] for key in ("seedcrc", "crclist", "crcmatrix", "crcstate")}
    if tuple(crcs.values()) != COREMARK_CRCS[run] or (
        iters == 1 and match["crcfinal"] != crcs["crclist"]
    ):
        raise ValueError(f"{log}: wrong CoreMark checksum")
    seconds = ticks * 2 // hz
    short = seconds < 10
    if (
        ticks > 0xffffffff or int(match["seconds"]) != seconds
        or match["rate"] != (str(iters // seconds) if seconds else None)
        or bool(match["warning"]) != short or (match["status"] == "Errors detected") != short
        or (short and "COREMARK_ITERATIONS:STRING=0" in settings)
    ):
        raise ValueError(f"{log}: inconsistent CoreMark timing or validation failed")
    return {
        "run": run, "status": "short" if short else "validated",
        "iters": iters, "clock_hz": hz, "cycles": ticks * 2,
        **crcs, "crcfinal": match["crcfinal"],
    }


def measurements(
    log: Path, target: str, board: str, core: str, app: str, settings: list[str]
) -> dict[str, int | str]:
    """Accept exactly one complete benchmark, ignoring loader and build chatter."""
    text = log.read_text(encoding="utf-8", errors="replace")
    variant = "sim" if target == "sim" else "debug"
    start, *checks, end = targets.resolve_uart_banner("baremetal", variant, core, board, app)
    if target == "sim":
        # The UART-based test ends as soon as the last marker is seen, before
        # cocotb logs its newline. Other apps signal success through sim_ctrl.
        if app == "coremark":
            text = text.replace(f" SW emitted expected UART text: {end}", f" SW: {end}")
        elif "SW reported PASS" not in text:
            raise ValueError(f"{log}: missing software PASS")
        if "TESTS=1 PASS=1 FAIL=0 SKIP=0" not in text:
            raise ValueError(f"{log}: missing cocotb PASS")
        lines = [line.split(" SW: ", 1)[1] for line in text.splitlines() if " SW: " in line]
    else:
        lines = text.splitlines()
    if lines.count(start) != 1 or lines.count(end) != 1 or f"{app} FAIL" in text:
        raise ValueError(f"{log}: expected one complete {app} run")
    block = lines[lines.index(start) + 1:lines.index(end)]
    if app == "coremark":
        return coremark_values(log, block, settings)
    state, accum = checks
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


def collect(board: str, core: str, target: str, log: Path, app: str) -> dict[str, object]:
    config = targets.target_config(core, board, *targets.load_descriptors(core, board))
    build = Path("sw/build") / target / core / config["TOOLCHAIN"] / app
    cache_file = build / "cmake/CMakeCache.txt"
    settings = cache_file.read_text(encoding="utf-8").splitlines()
    for key, value in (("BOARD", board), ("CORE", core), ("TARGET", target)):
        if f"COREJACK_{key}:STRING={value}" not in settings:
            raise ValueError(f"{cache_file}: firmware does not match {key}={value}")
    values = measurements(log, target, board, core, app, settings)
    hz, cycles, iters = (int(values[k]) for k in ("clock_hz", "cycles", "iters"))
    if hz != int(config["SOC_CLK_HZ"]):
        raise ValueError(f"{log}: clock_hz does not match BOARD={board}")

    image = build / f"{app}.bin"
    info = image.stat()
    if not info.st_size or info.st_mtime_ns > log.stat().st_mtime_ns:
        raise ValueError(f"{image}: empty or newer than {log}")

    luts = soc_luts(board, core, config)
    rate = iters * hz / cycles if values.get("status") != "short" else None
    return {
        "board": board, "core": core, "target": target, **values,
        "cycles_per_iter": f"{cycles / iters:.5f}",
        "elapsed_ms": f"{1000 * cycles / hz:.5f}",
        "iters_per_s": f"{rate:.3f}" if rate else "",
        "soc_luts": luts,
        "iters_per_s_per_1000_luts": f"{rate * 1000 / luts:.3f}" if luts and rate else "",
        "bin_bytes": info.st_size,
        "log": str(log),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", choices=("bench_smoke", "coremark"), default="bench_smoke")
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
                rows.append(collect(args.board, core, target, Path(log), args.app))
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("w", encoding="utf-8", newline="") as output:
            writer = csv.DictWriter(output, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Error collecting {args.app}: {exc}", file=sys.stderr)
        return 1
    print(f"{args.app}: wrote {len(rows)} rows to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
