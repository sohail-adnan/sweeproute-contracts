#!/usr/bin/env python3
"""Machine-enforced Solidity & Rust baseline quality ratchet (stdlib only; fails closed).

Fixes every defect noted on PR #21:
- Strips only balanced `#[cfg(test)]` blocks (never drops production code appearing after a test module).
- Strips block comments (`/* ... */`), line comments (`// ...`), and string literals safely.
- Enforces file-line caps on BOTH `.sol` and `.rs` files (excluding `lib/` and `target/`).
- Provides `--self-test` executed in CI to prove the gate can catch oversized files, production
  `unwrap`/`unsafe` (including after `#[cfg(test)]`), and duplicate 10-line windows.
"""
import hashlib
import json
import pathlib
import re
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent

PATTERNS = {
    "unwrap": r"\.unwrap\(",
    "expect": r"\.expect\(",
    "panic": r"\bpanic!\(",
    "todo": r"\b(?:todo|unimplemented)!\(",
    "unsafe": r"\bunsafe\s*(?:\{|fn\b|impl\b|trait\b)",
}


def strip_comments_and_strings(text: str) -> str:
    """State-machine stripper handling //, /* ... */, and double-quoted strings without dropping newlines."""
    out = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                i += 1
        elif ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
        elif ch == '"':
            out.append('""')
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                if text[i] == "\n":
                    out.append("\n")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def strip_cfg_test_blocks(code: str) -> str:
    """Removes balanced `#[cfg(test)] { ... }` blocks while preserving any production code after them."""
    out = []
    i, n = 0, len(code)
    marker = re.compile(r"#\[\s*cfg\s*\(\s*test\s*\)\s*\]")
    while i < n:
        m = marker.search(code, i)
        if not m:
            out.append(code[i:])
            break
        out.append(code[i : m.start()])
        j = m.end()
        brace = code.find("{", j)
        semi = code.find(";", j)
        if semi != -1 and (brace == -1 or semi < brace):
            # Attribute on a single item/mod declaration ending in `;`
            i = semi + 1
            continue
        if brace == -1:
            break
        depth = 1
        k = brace + 1
        while k < n and depth > 0:
            if code[k] == "{":
                depth += 1
            elif code[k] == "}":
                depth -= 1
            k += 1
        i = k
    return "".join(out)


def check_baseline_not_raised(old_base: dict, new_base: dict) -> list[str]:
    """Ensures no production count, duplicate window cap, or file-line cap was raised or deleted."""
    errs: list[str] = []
    old_pc = old_base.get("production_counts", {})
    new_pc = new_base.get("production_counts", {})
    for k, old_v in old_pc.items():
        if k not in new_pc:
            errs.append(f"baseline regression: production_counts.{k} removed (was {old_v})")
        elif new_pc[k] > old_v:
            errs.append(f"baseline regression: production_counts.{k} raised {old_v} -> {new_pc[k]}")
    old_dup = old_base.get("duplicate_10line_windows", 0)
    new_dup = new_base.get("duplicate_10line_windows", 0)
    if new_dup > old_dup:
        errs.append(f"baseline regression: duplicate_10line_windows raised {old_dup} -> {new_dup}")
    old_caps = old_base.get("file_line_caps", {})
    new_caps = new_base.get("file_line_caps", {})
    for fname, old_cap in old_caps.items():
        if fname not in new_caps:
            errs.append(f"baseline regression: file_line_caps[{fname}] removed (was {old_cap})")
        elif new_caps[fname] > old_cap:
            errs.append(f"baseline regression: file_line_caps[{fname}] raised {old_cap} -> {new_caps[fname]}")
    return errs


def run_gate(root: pathlib.Path, verbose: bool = True, base_ref: str | None = None) -> list[str]:
    errors: list[str] = []
    base_path = root / "quality-baseline.json"
    if not base_path.is_file():
        return ["missing quality-baseline.json"]
    base = json.loads(base_path.read_text())

    for req in ["rustfmt.toml", "clippy.toml", "rust-toolchain.toml", "deny.toml", "quality-baseline.json"]:
        if not (root / req).is_file():
            errors.append(f"missing {req}")

    if base_ref:
        import subprocess
        res = subprocess.run(
            ["git", "show", f"{base_ref}:quality-baseline.json"],
            cwd=str(root),
            text=True,
            capture_output=True,
            timeout=15,
        )
        if res.returncode == 0 and res.stdout.strip():
            old_base = json.loads(res.stdout)
            errors.extend(check_baseline_not_raised(old_base, base))
        elif verbose:
            print(f"NOTE: no quality-baseline.json at {base_ref}; initial baseline accepted.")

    def in_excluded(p: pathlib.Path) -> bool:
        rel_parts = p.relative_to(root).parts
        return (
            not p.is_file()
            or "target" in rel_parts
            or (len(rel_parts) > 0 and rel_parts[0] in ("lib", "out", "cache", "broadcast"))
        )

    cargo_manifests = sorted(p for p in root.rglob("Cargo.toml") if not in_excluded(p))
    for manifest in cargo_manifests:
        mdir = manifest.parent
        for req in ["Cargo.lock"]:
            if not (mdir / req).is_file() and not (root / req).is_file():
                errors.append(f"missing Cargo.lock for {manifest.relative_to(root)}")
        cargo = manifest.read_text()
        if "rust-version" not in cargo:
            errors.append(f"MSRV rust-version missing in {manifest.relative_to(root)}")
        if 'unsafe_code = "forbid"' not in cargo:
            errors.append(f'unsafe_code = "forbid" lint missing in {manifest.relative_to(root)}')

    sol_files = sorted(p for p in root.rglob("*.sol") if not in_excluded(p))
    rs_files = sorted(p for p in root.rglob("*.rs") if not in_excluded(p))
    production_files: list[pathlib.Path] = []
    for prod_dir in ("src", "script"):
        if (root / prod_dir).is_dir():
            production_files.extend(p for p in (root / prod_dir).rglob("*.sol") if not in_excluded(p))
    for prod_dir in ("scripts", "relayer"):
        if (root / prod_dir).is_dir():
            production_files.extend(
                p
                for p in (root / prod_dir).rglob("*.py")
                if not in_excluded(p) and not p.name.startswith("test_")
            )
    production_files = sorted(set(production_files))

    file_caps = base.get("file_line_caps", {})
    for p in sol_files:
        rel = p.relative_to(root).as_posix()
        nlines = len(p.read_text(errors="replace").splitlines())
        cap = file_caps.get(rel, 800)
        if nlines > cap:
            errors.append(f"{rel}: {nlines} lines > cap {cap} (split contract/test; cap only ratchets down)")
        if verbose:
            print(f"sol: {rel} ({nlines}/{cap} lines)")

    tot = {k: 0 for k in PATTERNS}
    dup_windows: dict[str, int] = {}

    def record_dup_windows(text: str) -> None:
        cleaned = strip_comments_and_strings(text)
        norm = [re.sub(r"\s+", "", l) for l in cleaned.splitlines()]
        norm = [l for l in norm if len(l) > 12 and not l.startswith("//")]
        for i in range(max(0, len(norm) - 9)):
            h = hashlib.sha256("\n".join(norm[i : i + 10]).encode()).hexdigest()
            dup_windows[h] = dup_windows.get(h, 0) + 1

    for p in rs_files:
        rel = p.relative_to(root).as_posix()
        text = p.read_text(errors="replace")
        lines = text.splitlines()
        cap = file_caps.get(rel, 800)
        if len(lines) > cap:
            errors.append(f"{rel}: {len(lines)} lines > cap {cap} (split module; cap only ratchets down)")
        cleaned = strip_comments_and_strings(text)
        prod = strip_cfg_test_blocks(cleaned)
        for k, pat in PATTERNS.items():
            tot[k] += len(re.findall(pat, prod))
        record_dup_windows(text)

    for p in production_files:
        record_dup_windows(p.read_text(errors="replace"))

    docs_path = root / "docs/MODULES.md"
    if not docs_path.is_file():
        errors.append("missing docs/MODULES.md (C17.E3 production module inventory)")
    else:
        docs_text = docs_path.read_text(errors="replace")
        docs_lower = " ".join(docs_text.lower().split())
        for phrase in ("immutable", "no runtime feature flag"):
            if phrase not in docs_lower:
                errors.append(f"docs/MODULES.md missing required statement: {phrase!r}")
        doc_modules: list[pathlib.Path] = []
        for base_name in ("src", "script"):
            if (root / base_name).is_dir():
                doc_modules.extend(p for p in (root / base_name).rglob("*.sol") if not in_excluded(p))
        if (root / "relayer").is_dir():
            doc_modules.extend(
                p
                for p in (root / "relayer").rglob("*.py")
                if not in_excluded(p) and not p.name.startswith("test_")
            )
        for p in sorted(set(doc_modules)):
            rel = p.relative_to(root).as_posix()
            if rel not in docs_text:
                errors.append(f"docs/MODULES.md missing production module {rel} (C17.E3)")

    for k, v in tot.items():
        cap = base.get("production_counts", {}).get(k, 0)
        if v > cap:
            errors.append(f"production {k}: {v} > baseline {cap} (use Result/?, no new panic paths)")
        if verbose:
            print(f"{k}: {v} (baseline cap {cap})")

    dup = sum(v - 1 for v in dup_windows.values() if v > 1)
    dcap = base.get("duplicate_10line_windows", 0)
    if verbose:
        print(f"duplicate_10line_windows: {dup} (baseline cap {dcap})")
    if dup > dcap:
        errors.append(f"duplicated 10-line windows {dup} > baseline {dcap} (extract shared module)")

    if not rs_files and verbose:
        print("NOTE: 0 .rs files present; Python ratchet is sole enforcement today.")
    return errors


def self_test() -> None:
    """Proves quality_gate.py actually catches violations AND baseline self-raising."""
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        for name in ["rustfmt.toml", "clippy.toml", "rust-toolchain.toml", "deny.toml"]:
            (root / name).write_text("")
        (root / "quality-baseline.json").write_text(json.dumps({
            "production_counts": {"unwrap": 0, "expect": 0, "panic": 0, "todo": 0, "unsafe": 0},
            "file_line_caps": {"src/Big.sol": 5},
            "duplicate_10line_windows": 0,
        }))
        (root / "src").mkdir()
        (root / "src/Big.sol").write_text("line\n" * 6)
        (root / "src/after_test.rs").write_text(
            "#[cfg(test)]\nmod t { fn ok() { let _ = Some(1).unwrap(); } }\n"
            "pub fn prod_after() -> i32 { Some(1).unwrap() }\n"
            "pub fn bad_unsafe() { unsafe { let _ = 1; } }\n"
        )
        # Nested Cargo.toml must be caught recursively
        (root / "sub").mkdir()
        (root / "sub/Cargo.toml").write_text("[package]\nname = 'sub'\n")
        dup_block = "\n".join([f"let value_var_{i} = compute_something({i});" for i in range(12)])
        (root / "src/a.rs").write_text(dup_block + "\n")
        (root / "src/b.rs").write_text(dup_block + "\n")
        (root / "docs").mkdir()
        (root / "docs/MODULES.md").write_text(
            "Deployed contracts are immutable and have no runtime feature flag.\n"
            "| `src/Big.sol` | 6 | not deployed | C1 | stdlib | test |\n"
        )

        errs = run_gate(root, verbose=False)
        joined = "\n".join(errs)
        assert "src/Big.sol: 6 lines > cap 5" in joined, f"missed oversized .sol: {joined}"
        assert "production unwrap: 1 > baseline 0" in joined, f"missed unwrap after #[cfg(test)]: {joined}"
        assert "production unsafe: 1 > baseline 0" in joined, f"missed unsafe: {joined}"
        assert "duplicated 10-line windows" in joined, f"missed duplicate window: {joined}"
        assert "sub/Cargo.toml" in joined, f"missed nested Cargo.toml: {joined}"

    # Verify duplicated production Solidity is caught by the extended duplication gate
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        for name in ["rustfmt.toml", "clippy.toml", "rust-toolchain.toml", "deny.toml"]:
            (root / name).write_text("")
        (root / "quality-baseline.json").write_text(json.dumps({
            "production_counts": {"unwrap": 0, "expect": 0, "panic": 0, "todo": 0, "unsafe": 0},
            "file_line_caps": {},
            "duplicate_10line_windows": 0,
        }))
        (root / "src").mkdir()
        sol_dup = "\n".join([f"uint256 value_{i} = computeSomething({i});" for i in range(12)]) + "\n"
        (root / "src/a.sol").write_text(sol_dup)
        (root / "src/b.sol").write_text(sol_dup)
        (root / "docs").mkdir()
        (root / "docs/MODULES.md").write_text(
            "Deployed contracts are immutable and have no runtime feature flag.\n"
            "`src/a.sol`\n`src/b.sol`\n"
        )
        serrs = "\n".join(run_gate(root, verbose=False))
        assert "duplicated 10-line windows" in serrs, f"missed duplicated .sol window: {serrs}"

    # Verify baseline base-diff catches raised caps, raised counts, and removed entries
    old = {"production_counts": {"unwrap": 0}, "file_line_caps": {"src/A.sol": 100}, "duplicate_10line_windows": 0}
    raised = {"production_counts": {"unwrap": 1}, "file_line_caps": {"src/A.sol": 101}, "duplicate_10line_windows": 1}
    rerrs = "\n".join(check_baseline_not_raised(old, raised))
    assert "production_counts.unwrap raised" in rerrs, rerrs
    assert "file_line_caps[src/A.sol] raised" in rerrs, rerrs
    assert "duplicate_10line_windows raised" in rerrs, rerrs
    removed = {"production_counts": {}, "file_line_caps": {}, "duplicate_10line_windows": 0}
    derrs = "\n".join(check_baseline_not_raised(old, removed))
    assert "removed" in derrs, derrs
    print("[PASS] quality_gate.py --self-test (oversized .sol, nested Cargo.toml, post-#[cfg(test)] unwrap, unsafe, dup window, baseline base-diff all caught)")


def main() -> None:
    if "--self-test" in sys.argv:
        self_test()
        return
    base_ref = None
    if "--base-ref" in sys.argv:
        idx = sys.argv.index("--base-ref")
        if idx + 1 >= len(sys.argv):
            raise SystemExit("--base-ref requires a git ref argument")
        base_ref = sys.argv[idx + 1]
    errors = run_gate(ROOT, verbose=True, base_ref=base_ref)
    if errors:
        print("QUALITY GATE FAILED:")
        for e in errors:
            print(" -", e)
        sys.exit(1)
    print("QUALITY GATE OK")


if __name__ == "__main__":
    main()
