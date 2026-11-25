#!/usr/bin/env python3
"""Mutation testing for the contracts: break one thing at a time and check that a test fails.

Each mutant changes one operator or one guard on one line of a contract (a comparison flipped or loosened, an
arithmetic sign swapped, a condition negated, a revert disabled), runs `forge test`, and counts it as killed if any
test fails. A mutant that survives points at behavior no test pins down. Standard library only; run it on a copy
of the repository, since it rewrites source files while it runs (each file is restored after its mutant).

  python3 tools/mutate.py src/TallyReactive.sol src/PaperVault.sol     # prints each mutant and a summary
  python3 tools/mutate.py --list src/PriceFeed.sol                     # only list the mutants
  DEX_FORK=1 python3 tools/mutate.py src/PoolReactive.sol src/DexVault.sol   # the pool loop: its tests run on a fork
"""
import argparse
import re
import shutil
import subprocess
import sys
from pathlib import Path

FORGE = shutil.which("forge") or str(Path.home() / ".foundry/bin/forge")
# (name, pattern, replacement): applied one occurrence at a time
OPERATORS = [
    ("< to <=", r"(?<![<=!])<(?![<=])", "<="),
    ("<= to <", r"<=", "<"),
    ("> to >=", r"(?<![>=-])>(?![>=])", ">="),
    (">= to >", r">=", ">"),
    ("== to !=", r"==", "!="),
    ("!= to ==", r"!=", "=="),
    ("&& to ||", r"&&", "||"),
    ("|| to &&", r"\|\|", "&&"),
    ("+ to -", r"(?<![+])\+(?![+=])", "-"),
    ("- to +", r"(?<![-])-(?![-=>])", "+"),
    ("revert disabled", r"if \((.+?)\) revert", r"if (false) revert"),
    ("condition negated", r"if \((?!false)(.+?)\) (?=revert|return|continue)", r"if (!(\1)) "),
]


def code_part(line: str) -> str:
    """The line without its comment or string literals, so mutants only touch code."""
    line = re.sub(r'"[^"]*"', lambda m: " " * len(m.group()), line)
    return line.split("//")[0]


def mutants(path: Path):
    lines = path.read_text().splitlines(keepends=True)
    in_block = False
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("/*") or stripped.startswith("/**"):
            in_block = "*/" not in stripped
            continue
        if in_block:
            in_block = "*/" not in stripped
            continue
        if stripped.startswith(("*", "//", "import", "pragma", "event ", "error ")):
            continue
        code = code_part(line)
        for name, pattern, repl in OPERATORS:
            for m in re.finditer(pattern, code):
                mutated = line[:m.start()] + re.sub(pattern, repl, line[m.start():], count=1)
                if mutated != line:
                    yield i, name, mutated


def run_tests(cwd: Path) -> bool:
    """True if the suite passes (the mutant survived)."""
    r = subprocess.run([FORGE, "test"], cwd=cwd, capture_output=True, text=True)
    return r.returncode == 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()
    root = Path.cwd()
    killed = survived = failed_build = 0
    survivors = []
    for f in args.files:
        path = root / f
        original = path.read_text()
        lines = original.splitlines(keepends=True)
        for i, name, mutated in mutants(path):
            label = f"{f}:{i + 1} {name}: {mutated.strip()}"
            if args.list:
                print(label)
                continue
            path.write_text("".join(lines[:i] + [mutated] + lines[i + 1:]))
            try:
                build = subprocess.run([FORGE, "build"], cwd=root, capture_output=True, text=True)
                if build.returncode != 0:
                    failed_build += 1
                    print(f"no build  {label}", flush=True)
                    continue
                if run_tests(root):
                    survived += 1
                    survivors.append(label)
                    print(f"SURVIVED  {label}", flush=True)
                else:
                    killed += 1
                    print(f"killed    {label}", flush=True)
            finally:
                path.write_text(original)
    if not args.list:
        total = killed + survived
        print(f"\n{total} mutants that compile: {killed} killed, {survived} survived ({failed_build} did not compile)")
        for s in survivors:
            print(f"  survived: {s}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
