#!/usr/bin/env python3
"""Check the approval project in independent March and Z3 runs."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import time


def check_seed(work, compiler, solver, stdlib, seed, limit):
    work.mkdir()
    shutil.copytree(Path(__file__).resolve().parent / "src", work / "src",
                    ignore=shutil.ignore_patterns("*.ll"))
    cache = work / "cache"
    cache.mkdir()
    wrapper = work / "z3"
    command = [solver, f"smt.random_seed={seed}", f"sat.random_seed={seed}"]
    wrapper.write_text(f'#!/bin/sh\nexec {shlex.join(command)} "$@"\n')
    wrapper.chmod(0o700)
    resources = work / "resources.tsv"
    env = {
        **os.environ,
        "HOME": str(cache),
        "XDG_CACHE_HOME": str(cache / ".cache"),
        "MARCH_STDLIB": str(stdlib),
        "MARCH_VC_GLOBAL": "0",
        "MARCH_Z3": str(wrapper),
        "MARCH_REFINE_RLIMIT_LOG": str(resources),
    }
    start = time.monotonic()
    result = subprocess.run(
        [compiler, "--check", "--refine-report-sites=all", "--refine-rlimit", str(limit),
         "src/main.march"],
        cwd=work, env=env, capture_output=True, text=True, timeout=120, check=False,
    )
    report = result.stderr.splitlines()
    if result.returncode:
        relevant = "\n".join(row for row in report if "\tstdlib\t" not in row)
        raise RuntimeError(f"seed {seed} failed:\n{relevant}")
    rows = sorted(row.replace(f"{work}/", "").split("\tuses: ", 1)[0]
                  for row in report if row.startswith("proved\tuser\t"))
    costs = {}
    if resources.is_file():
        for row in resources.read_text().splitlines():
            count, stage, _ = row.split("\t")
            costs[stage] = max(costs.get(stage, 0), int(count))
    if not rows or not any(costs.values()):
        raise RuntimeError(f"seed {seed} produced no proof or solver measurements")
    return rows, costs, time.monotonic() - start


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stability", type=int, default=10, metavar="N")
    parser.add_argument("--rlimit", type=int, default=3_000_000)
    root = Path(__file__).resolve().parents[2]
    default_compiler = root / "_build/default/bin/main.exe"
    parser.add_argument("--compiler", type=Path, default=default_compiler)
    args = parser.parse_args()
    if args.stability < 1 or args.rlimit < 1:
        parser.error("--stability and --rlimit must be positive")
    compiler = args.compiler.resolve()
    if not os.access(compiler, os.X_OK):
        parser.error(f"compiler is unavailable at {compiler}")
    solver = os.environ.get("MARCH_Z3") or shutil.which("z3")
    if not solver:
        parser.error("Z3 is unavailable. Set MARCH_Z3 or install z3 on PATH.")
    solver = str(Path(solver).resolve())
    version = subprocess.check_output([solver, "--version"], text=True).strip()
    print(f"{version}, main rlimit {args.rlimit}", flush=True)
    print("seed\tproved user rows\tmax main resources\tmax reflection resources\tseconds", flush=True)
    expected_rows = None
    with tempfile.TemporaryDirectory(prefix="march-approval-stability-") as scratch:
        for seed in range(args.stability):
            rows, costs, seconds = check_seed(
                Path(scratch) / f"seed-{seed}", compiler, solver, root / "stdlib", seed, args.rlimit
            )
            if expected_rows is not None and rows != expected_rows:
                raise RuntimeError(f"seed {seed} changed the proved user obligations")
            expected_rows = rows
            print(f"{seed}\t{len(rows)}\t{costs.get('main', 0)}\t{costs.get('stage2', 0)}\t{seconds:.2f}",
                  flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
