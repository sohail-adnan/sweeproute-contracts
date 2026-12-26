#!/usr/bin/env python3
"""Cross-check golden-vectors.json against the Solidity source of truth.

STD-2/STD-3 (docs/STANDARD.md): contracts is the single source for
constants and golden values; core mirrors them; node/cloud consume core.
This probe fails if golden-vectors.json drifts from
test/SweepFactoryGolden.t.sol or the caps in src/SweepFactory.sol.
No network, no shell. Exit 1 on any mismatch, naming the exact value.
"""
import copy
import json
import pathlib
import re
import shutil
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent


def check_golden_vectors(root: pathlib.Path) -> list[str]:
    data = json.loads((root / "golden-vectors.json").read_text(encoding="utf-8"))
    golden_sol = (root / "test" / "SweepFactoryGolden.t.sol").read_text(encoding="utf-8")
    factory_sol = (root / "src" / "SweepFactory.sol").read_text(encoding="utf-8")
    errors = []

    def check(label, needle, haystack):
        if needle.lower() not in haystack.lower():
            errors.append(f"{label}: {needle} not found in Solidity source")

    check("init_code_hash", data["init_code_hash"], golden_sol)
    gv = data["golden_vector"]
    check("salt", gv["salt"], golden_sol)
    check("deposit_address", gv["deposit_address"], golden_sol)
    check("sweep_many_calldata", gv["sweep_many_calldata"][2:], golden_sol)
    if len(gv["sweep_many_calldata"]) != 2 + 388 * 2:
        errors.append("sweep_many_calldata: expected 388 bytes")
    if data["stale_init_code_hash_forbidden"].lower() in golden_sol.lower():
        errors.append("stale init-code hash present in golden test")

    caps = {
        "BPS_DENOMINATOR": data["constants"]["bps_denominator"],
        "USD_MICROS_SCALE": data["constants"]["usd_micros_scale"],
        "MAX_PLATFORM_FLAT_USD_MICROS": data["constants"]["max_platform_flat_usd_micros"],
        "MAX_PLATFORM_FEE_BPS": data["constants"]["max_platform_fee_bps"],
        "MAX_OPERATOR_FEE_BPS": data["constants"]["max_operator_fee_bps"],
        "MAX_BATCH_SIZE": data["constants"]["max_batch_size"],
        "MAX_TOKEN_DECIMALS": data["constants"]["max_token_decimals"],
    }
    for name, expected in caps.items():
        m = re.search(rf"{name}\s*=\s*([0-9_]+)", factory_sol)
        if not m or int(m.group(1).replace("_", "")) != expected:
            errors.append(f"constant {name}: json={expected} solidity={m.group(1) if m else 'missing'}")
    for code, name in data["sweep_item_status_codes"].items():
        m = re.search(rf"{name}\s*=\s*(\d+)", factory_sol)
        if not m or int(m.group(1)) != int(code):
            errors.append(f"status {name}: json={code} solidity={m.group(1) if m else 'missing'}")

    return errors


def self_test() -> None:
    """Prove check_golden_vectors rejects tampered golden-vectors.json fixtures."""
    base_data = json.loads((ROOT / "golden-vectors.json").read_text(encoding="utf-8"))

    def expect_rejected(label: str, mutate_fn, expected_substr: str) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "src").mkdir()
            (root / "test").mkdir()
            shutil.copy2(ROOT / "src" / "SweepFactory.sol", root / "src" / "SweepFactory.sol")
            shutil.copy2(ROOT / "test" / "SweepFactoryGolden.t.sol", root / "test" / "SweepFactoryGolden.t.sol")
            tampered = copy.deepcopy(base_data)
            mutate_fn(tampered)
            (root / "golden-vectors.json").write_text(json.dumps(tampered), encoding="utf-8")
            errs = check_golden_vectors(root)
            joined = "\n".join(errs)
            assert errs, f"{label}: expected rejection, got 0 errors"
            assert expected_substr in joined, f"{label}: expected {expected_substr!r} in {joined!r}"

    expect_rejected(
        "tampered init_code_hash",
        lambda d: d.__setitem__("init_code_hash", "0x" + "00" * 32),
        "init_code_hash",
    )
    expect_rejected(
        "tampered salt",
        lambda d: d["golden_vector"].__setitem__("salt", "0x" + "11" * 32),
        "salt",
    )
    expect_rejected(
        "tampered deposit_address",
        lambda d: d["golden_vector"].__setitem__("deposit_address", "0x000000000000000000000000000000000000dead"),
        "deposit_address",
    )
    expect_rejected(
        "tampered sweep_many_calldata bytes",
        lambda d: d["golden_vector"].__setitem__("sweep_many_calldata", d["golden_vector"]["sweep_many_calldata"][:-2] + "ff"),
        "sweep_many_calldata",
    )
    expect_rejected(
        "tampered sweep_many_calldata length",
        lambda d: d["golden_vector"].__setitem__("sweep_many_calldata", d["golden_vector"]["sweep_many_calldata"][:-4]),
        "expected 388 bytes",
    )
    expect_rejected(
        "stale init_code_hash present in golden test",
        lambda d: d.__setitem__("stale_init_code_hash_forbidden", d["init_code_hash"]),
        "stale init-code hash",
    )
    expect_rejected(
        "tampered constant",
        lambda d: d["constants"].__setitem__("max_batch_size", 51),
        "constant MAX_BATCH_SIZE",
    )
    expect_rejected(
        "tampered status code",
        lambda d: d["sweep_item_status_codes"].__setitem__("0", "STATUS_EMPTY"),
        "status STATUS_EMPTY",
    )
    print("[PASS] check_golden_vectors.py --self-test (all tampered golden-vectors.json fixtures rejected)")


def main() -> int:
    if "--self-test" in sys.argv:
        self_test()
        return 0
    errors = check_golden_vectors(ROOT)
    if errors:
        print("FAIL golden-vector cross-check (STD-3):")
        for e in errors:
            print(f"  - {e}")
        return 1
    print("OK: golden-vectors.json matches Solidity source (hash, salt, "
          "deposit, 388-byte calldata, caps, status codes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
