#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Summarize existing CoreJack routed utilization and timing reports."""

import argparse
import csv
import math
import subprocess
import sys
from pathlib import Path

import validate_target as targets


def read_values(path: Path) -> dict[str, str]:
    """Read the plain key/value fields without executing the manifest as shell code."""
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith("#"):
            key, sep, value = line.partition("=")
            if not sep or key in values:
                raise ValueError(f"{path}: invalid or repeated field {key!r}")
            values[key] = value
    return values


def utilization(path: Path, top: str) -> dict[str, str]:
    """Read the inclusive wrapper row. Summing hierarchy rows double-counts resources."""
    info = {}
    columns = []
    with path.open(encoding="utf-8") as report:
        for line in report:
            if not line.startswith("|"):
                continue
            cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(cells) == 1:
                key, _, value = cells[0].partition(":")
                info[key.strip()] = value.strip()
            elif cells[:2] == ["Instance", "Module"]:
                columns = cells
            elif cells[:2] == [top, "(top)"]:
                row = dict(zip(columns, cells, strict=True))
                break
        else:
            raise ValueError(f"{path}: missing top-level utilization for {top}")

    if info.get("Design State") != "Routed" or info.get("Design") != top:
        raise ValueError(f"{path}: expected a routed design for {top}")
    for column in ("Total LUTs", "FFs", "RAMB36", "RAMB18", "DSP Blocks", "URAM"):
        if column == "URAM" and column not in row:
            continue
        if not row[column].isdigit():
            raise ValueError(f"{path}: invalid {column} count {row[column]!r}")
    bram = int(row["RAMB36"]) + int(row["RAMB18"]) / 2
    return {
        "part": info["Device"],
        "luts": row["Total LUTs"],
        "ffs": row["FFs"],
        "ramb36": row["RAMB36"],
        "ramb18": row["RAMB18"],
        "bram36_equiv": f"{bram:g}",
        "uram": row.get("URAM", ""),
        "dsps": row["DSP Blocks"],
        "tool_version": info["Tool Version"],
    }


def timing(path: Path) -> dict[str, str]:
    values = read_values(path)
    for key in ("CORE_CLK_PERIOD_NS", "CORE_CLK_WNS_NS", "DESIGN_WNS_NS"):
        try:
            value = float(values[key])
        except ValueError as exc:
            raise ValueError(f"{path}: invalid {key} {values[key]!r}") from exc
        if not math.isfinite(value):
            raise ValueError(f"{path}: invalid {key}")
    period = float(values["CORE_CLK_PERIOD_NS"])
    if period <= 0:
        raise ValueError(f"{path}: CORE_CLK_PERIOD_NS must be positive")
    expected = "1" if float(values["DESIGN_WNS_NS"]) >= 0 else "0"
    if values["DESIGN_TIMING_MET"] != expected:
        raise ValueError(f"{path}: DESIGN_TIMING_MET disagrees with DESIGN_WNS_NS")
    return {
        "clock_mhz": f"{1000 / period:.3f}",
        "core_clk_period_ns": values["CORE_CLK_PERIOD_NS"],
        "core_clk_wns_ns": values["CORE_CLK_WNS_NS"],
        "design_wns_ns": values["DESIGN_WNS_NS"],
        "design_timing_met": values["DESIGN_TIMING_MET"],
    }


def provenance(path: Path, board: str, core: str, current_hash: str) -> dict[str, str]:
    manifest = read_values(path) if path.exists() else {}
    if manifest and (manifest["BOARD"], manifest["CORE"]) != (board, core):
        raise ValueError(f"{path}: manifest does not describe {board}/{core}")
    recorded = manifest.get("DESIGN_INPUT_HASH", "")
    status = "unknown"
    # Backfilled manifests hash the checkout at backfill time, not at build time.
    backfilled = manifest.get("GIT_COMMIT_MODE") == "best_effort_bitstream_timestamp"
    if recorded and recorded != "unknown" and not backfilled:
        status = "match" if recorded == current_hash else "different"
    return {
        "inputs": status,
        "design_input_hash": recorded,
        "git_commit": manifest.get("GIT_COMMIT", ""),
        "git_commit_mode": manifest.get("GIT_COMMIT_MODE", ""),
        "git_dirty_at_manifest": manifest.get("GIT_DIRTY_AT_MANIFEST", ""),
        "uart_loader": manifest.get("UART_LOADER", ""),
    }


def collect(args: argparse.Namespace) -> list[dict[str, str]]:
    current_hash = subprocess.run(
        [targets.REPO_ROOT / "bin/design_input_hash.sh"],
        check=True, text=True, stdout=subprocess.PIPE,
    ).stdout.strip()
    rows = []
    boards = [args.board] if args.board else targets.descriptor_names(targets.BOARD_DIR)
    cores = [args.core] if args.core else targets.descriptor_names(targets.CORE_DIR)
    for board in boards:
        for core in cores:
            texts = targets.load_descriptors(core, board)
            compatible, reason = targets.is_compatible(core, board, *texts, flow="fpga")
            if not compatible:
                if args.board and args.core:
                    raise ValueError(f"{board}/{core}: {reason}")
                continue
            config = targets.target_config(core, board, *texts)
            reports = args.report_dir or Path(config["FPGA_WORK_ROOT"]) / "reports"
            if not reports.exists() and not (args.board and args.core):
                print(f"Skipping {board}/{core}: missing {reports}", file=sys.stderr)
                continue
            manifest = reports.parent / ".corejack_bitstream_manifest"
            try:
                rows.append({
                    "board": board,
                    "core": core,
                    **utilization(reports / "utilization_hier.rpt", config["FPGA_TOP"]),
                    **timing(reports / "timing_key.txt"),
                    **provenance(manifest, board, core, current_hash),
                    "report_dir": str(reports),
                })
            except (KeyError, ValueError) as exc:
                raise ValueError(f"{board}/{core} in {reports}: invalid field {exc}") from exc
    if not rows:
        raise ValueError("no FPGA reports found for this selection. Run make fpga-bit first.")
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--board", choices=targets.descriptor_names(targets.BOARD_DIR))
    parser.add_argument("--core", choices=targets.descriptor_names(targets.CORE_DIR))
    parser.add_argument("--report-dir", type=Path, help="Override reports for one board/core")
    parser.add_argument("--out", type=Path, required=True, help="Destination CSV")
    args = parser.parse_args()
    if args.report_dir and not (args.board and args.core):
        parser.error("--report-dir requires both --board and --core")

    try:
        rows = collect(args)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("w", encoding="utf-8", newline="") as output:
            writer = csv.DictWriter(output, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))

    print(
        "Board         Core         LUTs    FFs BRAM36eq DSPs     MHz"
        "  Core WNS Design WNS Met Inputs"
    )
    for row in rows:
        print(
            "{board:13} {core:10} {luts:>6} {ffs:>6} {bram36_equiv:>8} {dsps:>4} "
            "{clock_mhz:>7} {core_clk_wns_ns:>9} {design_wns_ns:>10} "
            "{design_timing_met:>3} {inputs}".format(**row)
        )
    print(f"WNS in ns. Wrote {len(rows)} rows to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
