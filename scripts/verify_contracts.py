#!/usr/bin/env python3
"""Verify every clause test/probe named in CONTRACTS.md exists in test/*.t.sol or .github/workflows/ci.yml."""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
contracts = (ROOT / "CONTRACTS.md").read_text()
test_src = "\n".join(p.read_text() for p in sorted((ROOT / "test").glob("*.t.sol")))
ci_src = (ROOT / ".github" / "workflows" / "ci.yml").read_text()

sol_tests = set(re.findall(r"function\s+(test[A-Za-z0-9_]*)\s*\(", test_src))
refs = sorted(set(re.findall(r"`((?:test|testFuzz|ci)_[A-Za-z0-9_]+)`", contracts)))

if not refs:
    print("FAIL: no clause-mapped test/probe references found in CONTRACTS.md", file=sys.stderr)
    sys.exit(1)

missing = []
for ref in refs:
    if ref.startswith("ci_"):
        if ref not in ci_src:
            missing.append(f"{ref} (missing CI probe in .github/workflows/ci.yml)")
    else:
        if ref not in sol_tests:
            missing.append(f"{ref} (missing Solidity test in test/*.t.sol)")

if missing:
    print("FAIL: unmapped contract clauses:", file=sys.stderr)
    for m in missing:
        print(f"  - {m}", file=sys.stderr)
    sys.exit(1)

print(f"OK: {len(refs)} contract test/probe references verified 1:1 ({len(sol_tests)} Solidity tests found)")
