"""Summarize public runtime functions in the compiler's stdlib law inventory."""

import argparse
import json
import os
from collections import Counter, defaultdict
from pathlib import Path
import subprocess
import tempfile

import operation_laws


ROOT = Path(__file__).resolve().parents[1]


def inventory(*, core=False):
    compiler = Path(os.environ.get("MARCH_BIN", ROOT / "_build/default/bin/main.exe")).resolve()
    with tempfile.TemporaryDirectory() as directory:
        entry = Path(directory) / "inventory.march"
        entry.write_text("mod Inventory do fn probe() : Int do 0 end end\n")
        flag = "--law-coverage-core" if core else "--law-coverage-json"
        command = [compiler, "--check", "--law-coverage-stdlib", flag, entry]
        # Stream the typed trees rather than retaining all modules at once.
        with subprocess.Popen(command, cwd=directory, text=True, stdout=subprocess.PIPE) as proc:
            for line in proc.stdout:
                row = json.loads(line)
                if row["kind"] == "law-coverage" and row["public"] and row["impl"] is None:
                    yield row
            if proc.wait():
                raise SystemExit(f"Compiler inventory failed ({proc.returncode})")


def feasibility(counts, blockers):
    total = sum(counts.values())
    first_order = total - counts["not-reflected"] - counts["higher-order"]
    candidates = first_order + counts["higher-order"]
    target = (4 * total + 4) // 5
    print(f"First-order inventory {first_order}/{total} ({first_order / total:.2%})")
    print(f"Including higher-order candidates {candidates}/{total} ({candidates / total:.2%})")
    print(f"Outside reflection needed for 80% at least {max(0, target - candidates)}")
    print("First reflection blocker\tFunctions")
    for rule, count in blockers.most_common():
        print(rule, count, sep="\t")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feasibility", action="store_true",
                        help="show reflection limits and first blockers instead of the module table")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--lemmas-only", action="store_true", help="only check March lemmas (default)")
    mode.add_argument("--check-operations", action="store_true",
                      help="also check independent operation specifications, excluded from coverage")
    parser.add_argument("--json", action="store_true", help="emit an attributed inventory as JSON lines")
    parser.add_argument("--minimum", type=int, choices=range(101), metavar="PERCENT",
                        help="fail below this percentage, using exact counts")
    parser.add_argument("--minimum-direct", type=int, metavar="COUNT",
                        help="minimum number of public functions covered by general March lemmas")
    args = parser.parse_args()
    bridges = operation_laws.contracts() if args.check_operations else {}
    report = []
    failures = []
    operation_count = 0
    closed_only = 0
    reflection = Counter()
    blockers = Counter()
    modules = defaultdict(Counter)
    seen = set()
    for row in inventory(core=args.check_operations):
        key = (row["module"], row["fn"])
        if key in seen:
            raise SystemExit(f"Duplicate public function {key}")
        seen.add(key)
        contract = bridges.pop(key, None)
        if contract is not None:
            try:
                operation_laws.prove(row, contract)
            except (operation_laws.Unsupported, operation_laws.Mismatch) as error:
                failures.append(str(error))
                contract = None
            if contract:
                operation_count += 1
        route = row.get("reflection", row["status"])
        covered = bool(row["general_by"]) and row["status"] == "covered"
        if not covered and row["status"] == "covered":
            closed_only += 1
            row["status"] = "uncovered"
        if args.json:
            row.pop("core", None)
            row["all_lemmas"] = row["covered_by"]
            row["covered_by"] = row["general_by"] if covered else []
            row["operation_law"] = contract
            report.append(row)
        modules[row["module"]][row["status"]] += 1
        reflection[route] += 1
        if route == "not-reflected":
            blocker = row.get("blocker")
            blockers[blocker["rule"] if blocker else "No verdict"] += 1
    if bridges:
        failures.append(f"Operation laws missing public implementations: {sorted(bridges)}")
    if failures:
        raise SystemExit("\n".join(failures))
    if not seen:
        raise SystemExit("No public stdlib functions reported")

    total = len(seen)
    counts = sum(modules.values(), Counter())
    covered = counts["covered"]
    if args.json:
        for row in report:
            print(json.dumps(row))
    else:
        print(f"Public functions with general March lemmas {covered}/{total} ({covered / total:.2%})")
        print(f"Closed or restricted-input proofs only (excluded) {closed_only}")
        if args.check_operations:
            print(f"Separate operation checks (excluded) {operation_count}")
        halfway = (total + 1) // 2
        print(f"50% requires {halfway} covered functions ({max(halfway - covered, 0)} more)")
        target = (4 * total + 4) // 5
        print(f"80% requires {target} covered functions ({max(target - covered, 0)} more)")
        if args.feasibility:
            feasibility(reflection, blockers)
        else:
            print("Module\tLemmas\tRemaining\tTotal")
            for name, group in [("All", counts), *sorted(modules.items())]:
                size = sum(group.values())
                direct_here = group["covered"]
                print(name or "(prelude)", direct_here, size - direct_here, size, sep="\t")
    if args.minimum_direct is not None and covered < args.minimum_direct:
        raise SystemExit(f"Expected at least {args.minimum_direct} functions with general lemma proofs, got {covered}.")
    if args.minimum is not None and 100 * covered < args.minimum * total:
        raise SystemExit(f"Below {args.minimum}% with {covered}/{total} public functions.")


if __name__ == "__main__":
    main()
