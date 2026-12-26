#!/usr/bin/env python3
"""Strict Rattle contract verifier for sweeproute-contracts.

What this checker does
-----------------------
* Parses every numbered clause definition in CONTRACTS.md (e.g. `C1.R1`:)
  and every Failure/Rollback bullet. A clause with no mapping arrow to a
  test/probe is UNMAPPED and fails. Unnumbered mapped bullets (e.g.
  Forbidden Outcomes sub-bullets) are also verified.
* Any [OPEN] clause section heading or [OPEN] bullet fails, unless the
  local-only --allow-open flag is given. --allow-open is refused when a CI
  environment is detected, and a CI workflow that invokes this script with
  --allow-open is itself a failure. --allow-open never excuses a missing
  or unmapped clause.
* A Solidity test counts only if, after stripping comments and string
  literals, it is a `function test_...` / `function testFuzz_...` declared
  public or external (not internal/private), with a brace-matched body
  containing at least one non-trivial assertion (assertEq/assertGt/.../
  assertTrue/assertFalse/assert/vm.expectRevert/vm.expectEmit).
  assertTrue(true), assertEq(1, 1), assertEq(x, x) and other assertions
  over literals only do not count. Assertions in a neighbouring function
  do not count.
* A CI probe counts only if a workflow has a step whose name is exactly
  the probe name (anchored `- name: ci_...`, not a comment or substring),
  with a real `run:` body containing at least one command that is not
  echo/printf/true/:/exit 0/a comment. Steps disabled with `if: false`
  or masked with `continue-on-error: true` do not count.
* Clause deletion: clause IDs are compared against a base CONTRACTS.md
  (--base-contracts PATH, or --base-ref REF read via `git show`, or by
  default HEAD~1 when a git checkout with a parent commit is available).
  A clause ID present in the base but absent now fails, unless the
  current CONTRACTS.md carries an explicit marker line
  `owner-approved-removal: C1.R1` naming it. LIMIT: with no base
  available (shallow clone, root commit, non-git tree) deletion cannot
  be checked; the checker says so in its output instead of pretending.
  The default HEAD~1 base only catches a deletion in the latest commit;
  pass --base-ref with a PR base / merge-base for a wider check.

This checker proves only that each clause names a real, asserting test
or a real CI probe. It does NOT prove the test asserts the clause's
semantics, and it never claims "1:1 verified" in that stronger sense.

Safety: no shell, no network, no secret access. The only subprocess is
an argv-form `git show <ref>:CONTRACTS.md` (no shell) for --base-ref /
the HEAD~1 default, with the ref charset validated. Unreadable or
non-UTF-8 input fails closed with a clear message and exit 1.
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys

CLAUSE_DEF_RE = re.compile(r"`(C\d+\.[A-Z]\d+)`\s*:|(?<![\w`.])(C\d+\.[A-Z]\d+)\s*:")
REF_RE = re.compile(r"`((?:test|testFuzz)_[A-Za-z0-9_]+|ci_[a-z0-9_]+)`"
                    r"|\b((?:test|testFuzz)_[A-Za-z0-9_]+|ci_[a-z0-9_]+)\b")
FAILURE_RE = re.compile(r"Failure\s*/\s*Rollback")
ASSERT_NAMES = (
    "assertEq", "assertGt", "assertLt", "assertGe", "assertLe",
    "assertTrue", "assertFalse", "assertApproxEqAbs", "assertApproxEqRel",
    "vm.expectRevert", "vm.expectEmit", "vm.expectCall", "assert",
)
TRIVIAL_CMD_RE = re.compile(
    r"^(echo|printf|true|:|exit\s+0|set\s+[-+][a-z]*\s*)$")


def fail_closed(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def read_text(path):
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        fail_closed(f"required file not found: {path}")
    except UnicodeDecodeError as e:
        fail_closed(f"file is not valid UTF-8: {path} ({e})")
    except OSError as e:
        fail_closed(f"cannot read {path}: {e}")


# ---------------------------------------------------------------- Solidity

def strip_sol_comments_strings(src):
    """Blank out // and /* */ comments and string literals, preserving
    length and newlines so offsets/brace matching stay meaningful."""
    out = list(src)
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if c == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out[i] = " "
                i += 1
        elif c == "/" and nxt == "*":
            out[i] = out[i + 1] = " "
            i += 2
            while i < n and not (src[i] == "*" and i + 1 < n and src[i + 1] == "/"):
                if src[i] != "\n":
                    out[i] = " "
                i += 1
            if i < n:
                out[i] = " "
                if i + 1 < n:
                    out[i + 1] = " "
                i += 2
        elif c in "\"'":
            quote = c
            out[i] = " "
            i += 1
            while i < n and src[i] != quote:
                if src[i] == "\\" and i + 1 < n:
                    out[i] = " "
                    if src[i + 1] != "\n":
                        out[i + 1] = " "
                    i += 2
                    continue
                if src[i] != "\n":
                    out[i] = " "
                i += 1
            if i < n:
                out[i] = " "
                i += 1
        else:
            i += 1
    return "".join(out)


def match_delim(src, start, open_c, close_c):
    """Index of the delimiter matching src[start], or -1."""
    depth = 0
    for i in range(start, len(src)):
        if src[i] == open_c:
            depth += 1
        elif src[i] == close_c:
            depth -= 1
            if depth == 0:
                return i
    return -1


def split_top_level(args):
    parts, depth, cur = [], 0, ""
    for ch in args:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
        else:
            cur += ch
    parts.append(cur)
    return [p.strip() for p in parts]


def is_trivial_assertion(name, args):
    norm = re.sub(r"\s+", "", args)
    if not norm:
        return True
    # Assertion over literals only (no identifier besides true/false).
    idents = [t for t in re.findall(r"[A-Za-z_][A-Za-z0-9_]*", args)
              if t not in ("true", "false")]
    if not idents:
        return True
    if name in ("assertTrue", "assertFalse") and norm in ("true", "false"):
        return True
    parts = split_top_level(args)
    if name.startswith("assert") and len(parts) >= 2:
        a = re.sub(r"\s+", "", parts[0])
        b = re.sub(r"\s+", "", parts[1])
        if a and a == b:
            return True
    # assertTrue(x == x) / assert(x == x)
    m = re.fullmatch(r"(.+)==(.+)", norm)
    if m and m.group(1) == m.group(2):
        return True
    return False


def body_has_real_assertion(body):
    for name in ASSERT_NAMES:
        for m in re.finditer(r"(?<![\w.])" + re.escape(name) + r"\s*\(", body):
            open_idx = body.index("(", m.start())
            close_idx = match_delim(body, open_idx, "(", ")")
            if close_idx == -1:
                continue
            args = body[open_idx + 1:close_idx]
            if not is_trivial_assertion(name, args):
                return True
    return False


def find_sol_tests(test_dir):
    """Return (real_tests, rejected) where rejected maps name -> reason."""
    real, rejected = set(), {}
    if not test_dir.is_dir():
        fail_closed(f"test directory not found: {test_dir}")
    files = sorted(test_dir.rglob("*.sol"))
    if not files:
        fail_closed(f"no Solidity test sources under {test_dir}")
    for path in files:
        src = strip_sol_comments_strings(read_text(path))
        for m in re.finditer(r"\bfunction\s+((?:test|testFuzz)_[A-Za-z0-9_]+)\s*\(", src):
            name = m.group(1)
            open_idx = src.index("(", m.start())
            close_idx = match_delim(src, open_idx, "(", ")")
            if close_idx == -1:
                rejected.setdefault(name, "unbalanced parameter list")
                continue
            # Attributes between ')' and '{' (or ';' for no body).
            j = close_idx + 1
            while j < len(src) and src[j] not in "{;":
                j += 1
            if j >= len(src) or src[j] == ";":
                rejected.setdefault(name, "declaration without a body")
                continue
            attrs = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", src[close_idx + 1:j])
            body_end = match_delim(src, j, "{", "}")
            if body_end == -1:
                rejected.setdefault(name, "unbalanced body braces")
                continue
            body = src[j + 1:body_end]
            if "internal" in attrs or "private" in attrs:
                rejected.setdefault(name, "internal/private, not a runnable test")
            elif "public" not in attrs and "external" not in attrs:
                rejected.setdefault(name, "not public/external")
            elif not body.strip():
                rejected.setdefault(name, "empty body")
            elif not body_has_real_assertion(body):
                rejected.setdefault(name, "no non-trivial assertion in its own body")
            else:
                real.add(name)
                rejected.pop(name, None)
    return real, rejected


# ---------------------------------------------------------------- CI probes

def parse_ci_probes(workflows_dir):
    """Return (real_probes, rejected, problems)."""
    real, rejected, problems = set(), {}, []
    if not workflows_dir.is_dir():
        fail_closed(f"CI workflows directory not found: {workflows_dir}")
    files = sorted(list(workflows_dir.glob("*.yml")) + list(workflows_dir.glob("*.yaml")))
    if not files:
        fail_closed(f"no CI workflow files under {workflows_dir}")
    for path in files:
        lines = read_text(path).splitlines()
        if re.search(r"verify_contracts\.py[^\n]*--allow-open", "\n".join(lines)):
            problems.append(f"{path.name}: CI invokes verify_contracts.py with "
                            "--allow-open (forbidden; --allow-open is local-only)")
        i = 0
        while i < len(lines):
            m = re.match(r"^(\s*)-\s+name:\s*(ci_[a-z0-9_]+)\s*$", lines[i])
            if not m:
                i += 1
                continue
            indent, name = len(m.group(1)), m.group(2)
            # Step block: following lines more indented than the '-'.
            block, j = [], i + 1
            while j < len(lines):
                ln = lines[j]
                if ln.strip() and (len(ln) - len(ln.lstrip())) <= indent:
                    break
                block.append(ln)
                j += 1
            reason = ci_step_reject_reason(block)
            if reason is None:
                real.add(name)
                rejected.pop(name, None)
            else:
                rejected.setdefault(name, reason)
            i = j
    return real, rejected, problems


def ci_step_reject_reason(block):
    text = "\n".join(block)
    if re.search(r"(?m)^\s*if:\s*(\$\{\{\s*)?false\b", text):
        return "step disabled with if: false"
    if re.search(r"(?m)^\s*continue-on-error:\s*true\b", text):
        return "step masked with continue-on-error: true"
    run_lines = None
    for idx, ln in enumerate(block):
        m = re.match(r"^(\s*)run:\s*(.*)$", ln)
        if not m:
            continue
        run_indent, rest = len(m.group(1)), m.group(2).strip()
        if rest in ("|", ">", "|-", ">-", "|+", ">+"):
            run_lines = []
            for ln2 in block[idx + 1:]:
                if ln2.strip() and (len(ln2) - len(ln2.lstrip())) <= run_indent:
                    break
                run_lines.append(ln2.strip())
        elif rest:
            run_lines = [rest]
        else:
            run_lines = []
        break
    if run_lines is None:
        return "no run: body (uses:-only or name-only step)"
    real_cmds = []
    for ln in run_lines:
        cmd = ln.strip()
        if not cmd or cmd.startswith("#"):
            continue
        # Strip leading VAR=value assignments to see the actual command.
        bare = re.sub(r"^([A-Za-z_][A-Za-z0-9_]*=\S+\s+)+", "", cmd)
        if TRIVIAL_CMD_RE.match(bare) or TRIVIAL_CMD_RE.match(cmd):
            continue
        if re.match(r"^(echo|printf)\b", bare):
            continue
        real_cmds.append(cmd)
    if not real_cmds:
        return "run: body is only echo/printf/true/:/exit 0/comments"
    return None


# ---------------------------------------------------------------- CONTRACTS

def clause_ids_in(text):
    ids = set()
    for m in CLAUSE_DEF_RE.finditer(text):
        ids.add(m.group(1) or m.group(2))
    return ids


def parse_contracts(text):
    """Return (clauses, open_items, duplicates).

    clauses: list of dicts {id, refs, failure_line, section}
    open_items: list of strings describing [OPEN] headings/bullets
    """
    clauses, open_items, duplicates = [], [], []
    seen_ids = set()
    section = None          # e.g. "C7"
    section_title = ""
    counters = {}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        hm = re.match(r"^#{2,3}\s+(.*)$", line)
        if hm:
            section_title = hm.group(1).strip()
            sm = re.match(r"(C\d+)\b", section_title)
            section = sm.group(1) if sm else None
            if "[OPEN]" in line:
                open_items.append(f"section heading: {section_title}")
            i += 1
            continue
        bm = re.match(r"^(\s*)-\s+(.*)$", line)
        if not bm:
            i += 1
            continue
        # Collect bullet block incl. indented continuation lines.
        block = [bm.group(2)]
        j = i + 1
        while j < len(lines):
            ln = lines[j]
            if not ln.strip():
                break
            if re.match(r"^#{1,6}\s", ln) or re.match(r"^\s*-\s+", ln):
                break
            if ln.startswith((" ", "\t")):
                block.append(ln.strip())
                j += 1
            else:
                break
        i = j
        joined = " ".join(block)
        if "[OPEN]" in joined:
            open_items.append(f"bullet in {section_title or 'unknown section'}: "
                              f"{joined[:120]}")
        ids = []
        for m in CLAUSE_DEF_RE.finditer(joined):
            cid = m.group(1) or m.group(2)
            if cid not in ids:
                ids.append(cid)
        refs = []
        arrow = re.search(r"→|->", joined)
        if arrow:
            rhs = joined[arrow.end():]
            for m in REF_RE.finditer(rhs):
                ref = m.group(1) or m.group(2)
                if ref not in refs:
                    refs.append(ref)
        is_failure = bool(FAILURE_RE.search(joined))
        if ids:
            for cid in ids:
                if cid in seen_ids:
                    duplicates.append(cid)
                seen_ids.add(cid)
                clauses.append({"id": cid, "refs": refs,
                                "failure_line": is_failure,
                                "section": section_title})
        elif is_failure or refs:
            kind = "FR" if is_failure else "X"
            key = (section, kind)
            counters[key] = counters.get(key, 0) + 1
            synth = f"{section or 'C?'}.{kind}{counters[key]}"
            clauses.append({"id": synth, "refs": refs,
                            "failure_line": is_failure,
                            "section": section_title})
    return clauses, open_items, duplicates


def approved_removals(text):
    approved = set()
    for m in re.finditer(r"owner-approved-removal:\s*((?:C\d+\.[A-Z]\d+[\s,]*)+)",
                         text, re.I):
        approved.update(re.findall(r"C\d+\.[A-Z]\d+", m.group(1)))
    return approved


def load_base(root, args):
    """Return (base_text_or_None, label). Explicit base fails closed;
    the HEAD~1 default degrades to a stated limit."""
    if args.base_contracts:
        return read_text(pathlib.Path(args.base_contracts)), \
            f"--base-contracts {args.base_contracts}"
    ref = args.base_ref
    if ref is not None and (not ref or set(ref) == {"0"}):
        ref = None
    explicit = ref is not None
    if ref is None:
        ref = "HEAD~1"
    if not re.fullmatch(r"[A-Za-z0-9._/@{}~^-]+", ref) or ref.startswith("-"):
        fail_closed(f"refusing unsafe --base-ref value: {ref!r}")
    try:
        proc = subprocess.run(
            ["git", "-C", str(root), "show", f"{ref}:CONTRACTS.md"],
            capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        if explicit:
            fail_closed(f"cannot read base CONTRACTS.md at {ref}: {e}")
        return None, f"no base available ({e}); clause deletion NOT checked"
    if proc.returncode != 0:
        if explicit:
            fail_closed(f"cannot read base CONTRACTS.md at {ref}: "
                        f"{proc.stderr.decode('utf-8', 'replace').strip()[:200]}")
        return None, (f"no base available (git show {ref}:CONTRACTS.md failed; "
                      "shallow clone or root commit?); clause deletion NOT checked")
    try:
        return proc.stdout.decode("utf-8"), f"git {ref}:CONTRACTS.md"
    except UnicodeDecodeError:
        fail_closed(f"base CONTRACTS.md at {ref} is not valid UTF-8")


def natural_key(cid):
    return [int(p) if p.isdigit() else p for p in re.split(r"(\d+)", cid)]


# --- Verifier gate split: PR gate vs Done gate (owner-approved 2026-12-26) ---
# PR gate (--gate pr, required CI check): OPEN clauses are reported, not
# failing, so a PR can go green while work remains; weakening, orphan
# (unmapped/missing proof) and regression checks still fail the PR.
# Done gate (--gate done, separate done-gate workflow on main/schedule/
# manual, never a PR trigger): red while any OPEN clause remains.
GATE_ID_RE = re.compile(r"\b(?:C\d+\.[A-Z]\d+|STD-\d+|CORE-\d+(?:\.[A-Z]\d+)?)\b")
GATE_REF_RE = re.compile(r"`([A-Za-z][A-Za-z0-9_]+)`")
GATE_SECTION_RE = re.compile(r"^#{2,3}\s+(C\d+|STD|CORE-\d+)\b(.*)$")


def gate_clause_map(text):
    """First-id-per-bullet map: id -> {refs, words, open}; plus section opens."""
    clauses, sections, section_open, cur = {}, {}, False, None
    bullets = []
    for line in text.splitlines():
        hm = GATE_SECTION_RE.match(line)
        if hm:
            section_open = "[OPEN]" in line
            sections.setdefault(hm.group(1), section_open)
            cur = None
            continue
        if re.match(r"^#{1,6}\s", line):
            section_open, cur = False, None
            continue
        if re.match(r"^\s*-\s+", line):
            cur = ([line], section_open)
            bullets.append(cur)
        elif cur is not None and line.strip() and line[0] in " \t":
            cur[0].append(line)
        elif not line.strip():
            cur = None
    for lines, sec_open in bullets:
        joined = " ".join(x.strip() for x in lines)
        head = re.split(r"→|->", joined)[0] if "→" not in joined and "->" not in joined else joined.rsplit("→", 1)[0].rsplit("->", 1)[0] if joined.rfind("→") > joined.rfind("->") else joined.rsplit("->", 1)[0]
        ids = GATE_ID_RE.findall(head)
        if not ids:
            continue
        refs = set()
        tail = joined.rsplit("→", 1)[-1].rsplit("->", 1)[-1] if ("→" in joined or "->" in joined) else ""
        if tail:
            refs = set(GATE_REF_RE.findall(tail))
        entry = {"refs": refs, "words": len(head.split()),
                 "open": sec_open or "[OPEN]" in joined}
        if ids[0] not in clauses or (not clauses[ids[0]]["refs"] and refs):
            clauses[ids[0]] = entry
    return clauses, sections


def gate_approved(text):
    approved = set()
    for m in re.finditer(r"owner-approved-(?:removal|weakening):\s*([A-Za-z0-9.,\s-]+)", text, re.I):
        approved.update(GATE_ID_RE.findall(m.group(1)))
    return approved


def gate_regressions(base_text, current_text, approved=()):
    """Weakening/regression vs base: deletion, proof-ref drop, normative
    text shrink >20% (>=8 words), or a closed clause/section reopening.
    Owner-approved removal/weakening markers exempt the named clause."""
    approved = set(approved) | gate_approved(current_text)
    base, base_sec = gate_clause_map(base_text)
    cur, cur_sec = gate_clause_map(current_text)
    failures = []
    for cid, b in sorted(base.items()):
        if cid in approved:
            continue
        c = cur.get(cid)
        if c is None:
            failures.append(f"{cid}: clause deleted/renamed vs base (weakening)")
            continue
        dropped = sorted(b["refs"] - c["refs"])
        if dropped:
            failures.append(f"{cid}: proof ref(s) dropped vs base {dropped} (weakening)")
        if b["words"] - c["words"] >= 8 and c["words"] < 0.8 * b["words"]:
            failures.append(f"{cid}: clause text shrank {b['words']}->{c['words']} words vs base (weakening)")
        if c["open"] and not b["open"]:
            failures.append(f"{cid}: closed clause reopened vs base (regression)")
    for sec, was_open in sorted(base_sec.items()):
        if sec in cur_sec and cur_sec[sec] and not was_open:
            failures.append(f"section {sec}: closed section reopened vs base (regression)")
    return failures


def gate_orphan_ids(text):
    clauses, _ = gate_clause_map(text)
    return sorted(cid for cid, c in clauses.items() if not c["refs"])


def gate_open_fails(open_count, gate):
    return gate == "done" and open_count > 0


def gate_workflow_failures(root):
    """The split itself is gated: PR CI must run the PR gate; the Done gate
    must exist, run the done gate, and never trigger on pull_request."""
    failures = []
    wf = pathlib.Path(root) / ".github" / "workflows"
    ci_path, done_path = wf / "ci.yml", wf / "done-gate.yml"
    ci = ci_path.read_text(encoding="utf-8") if ci_path.is_file() else ""
    if not re.search(r"(?m)^\s*(?:-\s+)?(?:run:\s*)?python3\s+scripts/verify_contracts\.py[^\n]*--gate pr\b", ci):
        failures.append("ci.yml does not run verify_contracts.py --gate pr (PR gate missing)")
    if "--allow-open" in ci:
        failures.append("ci.yml invokes verify_contracts.py with --allow-open (forbidden)")
    if not done_path.is_file():
        failures.append(".github/workflows/done-gate.yml missing (Done gate deleted = weakening)")
        return failures
    done = done_path.read_text(encoding="utf-8")
    if re.search(r"\bpull_request(_target)?\b", done):
        failures.append("done-gate.yml mentions a pull-request trigger (must not block PR merge)")
    if not re.search(r"(?m)^\s*push\s*:|^on:.*\bpush\b", done):
        failures.append("done-gate.yml lacks a push trigger")
    push_m = re.search(r"(?m)^\s*push\s*:(.*)$", done)
    push_block = done[push_m.start():push_m.start() + 300] if push_m else ""
    if not re.search(r"branches:\s*(\[\s*main\s*\]|\n\s*-\s*main\b)", push_block):
        failures.append("done-gate.yml push trigger is not restricted to main")
    if not re.search(r"(?m)^\s*(?:-\s+)?(?:run:\s*)?python3\s+scripts/verify_contracts\.py[^\n]*--gate done\b", done) or "--gate pr" in done or "--allow-open" in done:
        failures.append("done-gate.yml does not run verify_contracts.py --gate done exclusively")
    if "workflow_dispatch" not in done or "schedule" not in done:
        failures.append("done-gate.yml lacks schedule/workflow_dispatch triggers")
    return failures


def gate_base_text(root, base_ref):
    ref = base_ref or "HEAD~1"
    if not ref or set(ref) == {"0"}:
        return None
    try:
        proc = subprocess.run(["git", "-C", str(root), "show", f"{ref}:CONTRACTS.md"],
                              capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return proc.stdout.decode("utf-8", "replace") if proc.returncode == 0 else None


def gate_self_test():
    base = ("### C1. Closed thing\n"
            "- **Ensures:** `C1.E1`: the widget always pays the merchant in full "
            "and never redirects funds to any other address at any time "
            "→ `test_widget_pays`, `ci_widget_probe`\n"
            "### C2. Unfinished thing `[OPEN]`\n"
            "- **Ensures:** `C2.E1`: the unfinished thing works end to end "
            "→ `test_unfinished`\n")
    checks = []
    checks.append(("pr gate passes with OPEN present",
                   not gate_open_fails(1, "pr") and gate_regressions(base, base) == []))
    checks.append(("done gate fails with OPEN present", gate_open_fails(1, "done")))
    checks.append(("done gate passes with no OPEN", not gate_open_fails(0, "done")))
    checks.append(("weakening: proof ref dropped fails",
                   bool(gate_regressions(base, base.replace(", `ci_widget_probe`", "")))))
    checks.append(("weakening: clause deleted fails",
                   bool(gate_regressions(base, base.split("### C2")[0]))))
    checks.append(("weakening: clause text gutted fails",
                   bool(gate_regressions(base, base.replace(
                       "the widget always pays the merchant in full and never "
                       "redirects funds to any other address at any time", "it pays")))))
    checks.append(("regression: closed section reopened fails",
                   bool(gate_regressions(base, base.replace("### C1. Closed thing",
                                                            "### C1. Closed thing `[OPEN]`")))))
    checks.append(("orphan clause fixture is rejected as orphan",
                   gate_orphan_ids("- **Ensures:** `C9.E1`: no proof named here at all\n") == ["C9.E1"]
                   and gate_orphan_ids(base) == []))
    failed = [name for name, ok in checks if not ok]
    for name, ok in checks:
        print(f"  self-test {'ok' if ok else 'FAIL'}: {name}")
    if failed:
        print(f"FAIL: verify_contracts self-test: {failed}", file=sys.stderr)
        return 1
    print("verify_contracts self-test OK: PR gate green-able with OPEN, "
          "Done gate red with OPEN, weakening/regression/orphan fixtures fail.")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=None,
                    help="repo root (default: parent of this script's directory)")
    ap.add_argument("--base-ref", default=None,
                    help="git ref whose CONTRACTS.md is the deletion-check base")
    ap.add_argument("--base-contracts", default=None,
                    help="path to a base CONTRACTS.md file for the deletion check")
    ap.add_argument("--gate", choices=("pr", "done"), default="done",
                    help="pr: OPEN clauses reported, not failing (required PR check); "
                         "done: OPEN clauses fail (Done gate, default)")
    ap.add_argument("--self-test", action="store_true",
                    help="run gate-split fixtures and exit")
    ap.add_argument("--allow-open", action="store_true",
                    help="local only: do not fail on [OPEN] clauses/sections "
                         "(missing/unmapped clauses still fail; refused in CI)")
    args = ap.parse_args()
    if args.self_test:
        return gate_self_test()

    if args.allow_open and (os.environ.get("CI") or os.environ.get("GITHUB_ACTIONS")):
        fail_closed("--allow-open is local-only and is refused in CI")

    root = pathlib.Path(args.root).resolve() if args.root else \
        pathlib.Path(__file__).resolve().parent.parent
    contracts_text = read_text(root / "CONTRACTS.md")
    sol_tests, sol_rejected = find_sol_tests(root / "test")
    ci_probes, ci_rejected, ci_problems = parse_ci_probes(
        root / ".github" / "workflows")
    clauses, open_items, duplicates = parse_contracts(contracts_text)

    failures = list(ci_problems) + gate_workflow_failures(root)
    for cid in sorted(set(duplicates)):
        failures.append(f"duplicate clause definition: {cid}")
    if not clauses:
        failures.append("no clauses found in CONTRACTS.md")

    print(f"Real Solidity tests: {len(sol_tests)}; real CI probes: "
          f"{len(ci_probes)}; clauses parsed: {len(clauses)}")
    print("Clause -> test/probe report "
          "(existence + non-trivial assertion only; semantics not proven):")
    n_ok = n_missing = n_unmapped = 0
    for clause in sorted(clauses, key=lambda c: natural_key(c["id"])):
        cid, refs = clause["id"], clause["refs"]
        tag = " [Failure/Rollback]" if clause["failure_line"] else ""
        if not refs:
            n_unmapped += 1
            print(f"  {cid}{tag} -> UNMAPPED (no test/probe named)")
            failures.append(f"{cid}{tag} is unmapped: no test/probe named "
                            f"after a mapping arrow")
            continue
        statuses = []
        for ref in refs:
            if ref.startswith("ci_"):
                if ref in ci_probes:
                    statuses.append(f"{ref} OK")
                else:
                    why = ci_rejected.get(ref, "no such named CI step")
                    statuses.append(f"{ref} MISSING ({why})")
                    failures.append(f"{cid} -> {ref}: {why}")
            else:
                if ref in sol_tests:
                    statuses.append(f"{ref} OK")
                else:
                    why = sol_rejected.get(
                        ref, "no such public/external test function")
                    statuses.append(f"{ref} MISSING ({why})")
                    failures.append(f"{cid} -> {ref}: {why}")
        if all(s.endswith(" OK") for s in statuses):
            n_ok += 1
        else:
            n_missing += 1
        print(f"  {cid}{tag} -> {'; '.join(statuses)}")

    # Clause deletion vs base.
    base_text, base_label = load_base(root, args)
    deleted = []
    if base_text is None:
        print(f"Base check: {base_label}.")
    else:
        current_ids = clause_ids_in(contracts_text)
        deleted = sorted(clause_ids_in(base_text) - current_ids
                         - approved_removals(contracts_text),
                         key=natural_key)
        print(f"Base check: compared clause IDs against {base_label}.")
        for cid in deleted:
            failures.append(f"clause {cid} present in base ({base_label}) but "
                            "deleted/renamed without an "
                            "'owner-approved-removal:' marker")
            print(f"  DELETED clause: {cid}")
        failures.extend(gate_regressions(base_text, contracts_text,
                                         approved_removals(contracts_text)))

    if open_items:
        print(f"[OPEN] items: {len(open_items)}")
        for item in open_items:
            print(f"  [OPEN] {item}")
        if args.allow_open:
            print("NOTE: --allow-open given (local only); [OPEN] items above "
                  "do not fail this run.")
        elif gate_open_fails(len(open_items), args.gate):
            failures.append(f"{len(open_items)} [OPEN] clause(s)/section(s) "
                            "remain; Done is blocked")
        else:
            print("NOTE: PR gate: [OPEN] items above block Done (done-gate "
                  "workflow), not this PR check.")

    print(f"Summary: {n_ok} clause(s) mapped to real tests/probes, "
          f"{n_missing} with missing test/probe, {n_unmapped} unmapped, "
          f"{len(open_items)} [OPEN] item(s), {len(deleted)} deleted clause(s).")
    if failures:
        print("FAIL:", file=sys.stderr)
        for f in failures:
            print(f"  - {f}", file=sys.stderr)
        return 1
    print("OK: every clause names a real asserting test or real CI probe, "
          "no [OPEN] items, no deleted clauses vs base. "
          "(Semantics of each test are not proven by this checker.)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
