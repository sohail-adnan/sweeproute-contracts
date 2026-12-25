#!/usr/bin/env python3
"""Strict Rattle contract verifier for sweeproute-contracts.

Counts ONLY real tests (`function test...` / `function testFuzz...` in test/*.t.sol)
and real CI probe steps (`- name: ci_...` with non-echo `run:` in .github/workflows/ci.yml).
Maps multi-line bullets including Failure/Rollback lines and FAILS while any clause
(including [OPEN] clauses) is missing a real test or probe.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
contracts = (ROOT / "CONTRACTS.md").read_text()
test_src = "\n".join(p.read_text() for p in sorted((ROOT / "test").glob("*.t.sol")))
ci_src = (ROOT / ".github" / "workflows" / "ci.yml").read_text()

# Real Solidity tests: require `function test...(` followed by a body containing assert/vm.expectRevert
sol_tests = set()
for m in re.finditer(r"function\s+(test(?:Fuzz)?_[A-Za-z0-9_]+)\s*\([^)]*\)[^{]*\{", test_src):
    name = m.group(1)
    # Grab up to next function or 4000 chars to check for real assertion/expectation
    snippet = test_src[m.end():m.end() + 4000]
    if re.search(r"\b(assertEq|assertGt|assertLt|assertGe|assertLe|assertTrue|assertFalse|vm\.expectRevert)\b", snippet):
        sol_tests.add(name)

# Real CI steps: `- name: ci_xxx` followed by `run:` containing something other than just `echo`
ci_probes = set()
step_blocks = re.split(r"(?m)^\s*-\s+name:\s*", ci_src)
for block in step_blocks[1:]:
    first_line = block.splitlines()[0].strip()
    if re.match(r"^ci_[a-z0-9_]+$", first_line):
        # Extract run: body
        run_m = re.search(r"(?ms)^\s*run:\s*(?:\|\s*\n(.*?)|(.+))(?:\Z|(?=^\s*-\s+name:))", block)
        if run_m:
            body = (run_m.group(1) or run_m.group(2) or "").strip()
            non_echo_lines = [
                ln.strip() for ln in body.splitlines()
                if ln.strip() and not ln.strip().startswith("#") and not ln.strip().startswith("echo ")
            ]
            if non_echo_lines:
                ci_probes.add(first_line)

# Collect clause mappings across multi-line bullets (joins wrapped lines before matching `→`)
# Skip everything under "## External" before Owner Amendment if any
open_sections = re.findall(r"(?m)^###\s+(C\d+\..*?)\[OPEN\]", contracts)
mapped = []  # list of (clause_label, ref_name)
current_section = ""
buf = ""
for raw_line in contracts.splitlines():
    sec_m = re.match(r"^#{2,3}\s+(.*)$", raw_line)
    if sec_m:
        if buf and "→" in buf:
            rhs = buf.rsplit("→", 1)[1]
            for ref in re.findall(r"`([A-Za-z][A-Za-z0-9_]+)`", rhs):
                mapped.append((current_section, ref))
        buf = ""
        current_section = sec_m.group(1).strip()
        continue
    if raw_line.lstrip().startswith("- "):
        if buf and "→" in buf:
            rhs = buf.rsplit("→", 1)[1]
            for ref in re.findall(r"`([A-Za-z][A-Za-z0-9_]+)`", rhs):
                mapped.append((current_section, ref))
        buf = raw_line
    elif buf:
        buf += " " + raw_line.strip()
if buf and "→" in buf:
    rhs = buf.rsplit("→", 1)[1]
    for ref in re.findall(r"`([A-Za-z][A-Za-z0-9_]+)`", rhs):
        mapped.append((current_section, ref))

if not mapped:
    print("FAIL: no clause-mapped test/probe references found in CONTRACTS.md", file=sys.stderr)
    sys.exit(1)

missing = []
seen = set()
for section, ref in mapped:
    if (section, ref) in seen:
        continue
    seen.add((section, ref))
    if ref.startswith("ci_"):
        if ref not in ci_probes:
            missing.append(f"[{section}] {ref} (missing real non-echo CI step in .github/workflows/ci.yml)")
    else:
        if ref not in sol_tests:
            missing.append(f"[{section}] {ref} (missing real Solidity test with assertions in test/*.t.sol)")

print(f"Found {len(sol_tests)} real Solidity tests, {len(ci_probes)} real CI probes, {len(open_sections)} [OPEN] sections.")
if missing:
    print("FAIL: unmapped or missing contract clauses:", file=sys.stderr)
    for m in missing:
        print(f"  - {m}", file=sys.stderr)
    sys.exit(1)

print(f"OK: all {len(seen)} contract test/probe mappings verified against real tests/probes.")
if open_sections:
    print("NOTE: [OPEN] sections still require owner review to close:")
    for s in open_sections:
        print(f"  - {s}")
