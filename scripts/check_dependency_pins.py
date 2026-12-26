#!/usr/bin/env python3
"""Check that Foundry dependencies are pinned and inventoried in docs/LICENCES.md."""

from __future__ import annotations

import argparse
import re
import shutil
import sys
import tempfile
from pathlib import Path

FLOATING_PATTERNS = (
    re.compile(r"^\s*\*"),
    re.compile(r"[\^~]"),
    re.compile(r"\b(latest|main|master)\b", re.IGNORECASE),
    re.compile(r">="),
)
EXACT_SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")


def _is_floating(value: str) -> bool:
    v = value.strip().strip('"').strip("'")
    return any(p.search(v) for p in FLOATING_PATTERNS)


def check_repo(root: Path) -> list[str]:
    """Return a list of error strings; empty list means all checks passed."""
    errors: list[str] = []

    foundry_toml = root / "foundry.toml"
    if not foundry_toml.is_file():
        errors.append("missing foundry.toml")
        return errors

    toml_text = foundry_toml.read_text(encoding="utf-8")
    solc_match = re.search(r'^\s*solc_version\s*=\s*"([^"]+)"', toml_text, re.MULTILINE)
    if not solc_match:
        errors.append("foundry.toml: missing solc_version pin")
    else:
        solc_ver = solc_match.group(1).strip()
        if _is_floating(solc_ver) or not EXACT_SEMVER_RE.match(solc_ver):
            errors.append(f"foundry.toml: solc_version '{solc_ver}' is not an exact semver pin")

    # Check [dependencies] section if present
    in_deps = False
    for line in toml_text.splitlines():
        stripped = line.strip()
        if stripped.startswith("["):
            in_deps = stripped == "[dependencies]"
            continue
        if in_deps and "=" in stripped and not stripped.startswith("#"):
            key, val = stripped.split("=", 1)
            if _is_floating(val):
                errors.append(f"foundry.toml [dependencies]: '{key.strip()}' has floating pin '{val.strip()}'")

    remappings_file = root / "remappings.txt"
    if not remappings_file.is_file():
        errors.append("missing remappings.txt")
    else:
        for line in remappings_file.read_text(encoding="utf-8").splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            if "=" not in s:
                errors.append(f"remappings.txt: invalid line '{s}'")
                continue
            _, target = s.split("=", 1)
            target_path = root / target.strip().rstrip("/")
            if not target_path.exists():
                errors.append(f"remappings.txt: target '{target.strip()}' does not exist")

    lib_dir = root / "lib"
    lib_deps: list[str] = []
    if not lib_dir.is_dir():
        errors.append("missing lib/ directory")
    else:
        for entry in sorted(lib_dir.iterdir()):
            if entry.is_dir():
                lib_deps.append(entry.name)
                if not any(entry.iterdir()):
                    errors.append(f"lib/{entry.name}: directory is empty")
                has_license = any(
                    p.is_file() and p.name.upper().startswith("LICENSE")
                    for p in entry.iterdir()
                )
                if not has_license:
                    errors.append(f"lib/{entry.name}: missing LICENSE* file")

    licences_md = root / "docs" / "LICENCES.md"
    if not licences_md.is_file():
        errors.append("missing docs/LICENCES.md")
    else:
        lic_text = licences_md.read_text(encoding="utf-8")
        for dep in lib_deps:
            if dep not in lic_text:
                errors.append(f"docs/LICENCES.md: missing inventory entry for '{dep}'")

    return errors


def run_self_test() -> None:
    """Run asserting self-test fixtures for pinning and licence inventory."""
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / "valid"
        (base / "lib" / "forge-std" / "src").mkdir(parents=True)
        (base / "lib" / "forge-std" / "LICENSE-MIT").write_text("MIT\n", encoding="utf-8")
        (base / "docs").mkdir()
        (base / "docs" / "LICENCES.md").write_text("| `forge-std` | rev | MIT | url |\n", encoding="utf-8")
        (base / "remappings.txt").write_text("forge-std/=lib/forge-std/src/\n", encoding="utf-8")
        (base / "foundry.toml").write_text('[profile.default]\nsolc_version = "0.8.24"\n', encoding="utf-8")

        assert check_repo(base) == [], f"expected valid fixture to pass, got: {check_repo(base)}"

        # Fixture 1: floating solc_version
        f1 = Path(tmp) / "floating_solc"
        shutil.copytree(base, f1)
        (f1 / "foundry.toml").write_text('[profile.default]\nsolc_version = "^0.8.24"\n', encoding="utf-8")
        errs1 = check_repo(f1)
        assert errs1 and any("solc_version" in e for e in errs1), f"expected floating solc failure, got: {errs1}"

        # Fixture 2: floating [dependencies]
        f2 = Path(tmp) / "floating_dep"
        shutil.copytree(base, f2)
        (f2 / "foundry.toml").write_text(
            '[profile.default]\nsolc_version = "0.8.24"\n[dependencies]\nfoo = "*"\n',
            encoding="utf-8",
        )
        errs2 = check_repo(f2)
        assert errs2 and any("floating pin" in e for e in errs2), f"expected floating dep failure, got: {errs2}"

        # Fixture 3: missing licence entry in docs/LICENCES.md
        f3 = Path(tmp) / "missing_licence_entry"
        shutil.copytree(base, f3)
        (f3 / "docs" / "LICENCES.md").write_text("# Licences\n", encoding="utf-8")
        errs3 = check_repo(f3)
        assert errs3 and any("missing inventory entry" in e for e in errs3), f"expected missing entry failure, got: {errs3}"

        # Fixture 4: missing LICENSE* file in lib/forge-std
        f4 = Path(tmp) / "missing_license_file"
        shutil.copytree(base, f4)
        (f4 / "lib" / "forge-std" / "LICENSE-MIT").unlink()
        errs4 = check_repo(f4)
        assert errs4 and any("missing LICENSE*" in e for e in errs4), f"expected missing LICENSE file failure, got: {errs4}"

    print("SELF-TEST OK: all 4 dependency pin & licence inventory fixtures passed")


def main() -> int:
    parser = argparse.ArgumentParser(description="Check Foundry dependency pins and licence inventory.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--self-test", action="store_true", help="Run asserting self-test fixtures and exit")
    args = parser.parse_args()

    if args.self_test:
        run_self_test()
        return 0

    errors = check_repo(args.root)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print("DEPENDENCY PINS & LICENCES OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
