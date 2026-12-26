#!/usr/bin/env python3
"""Cross-check golden-vectors.json against the Solidity source of truth.

STD-2/STD-3 (docs/STANDARD.md): contracts is the single source for
constants and golden values; core mirrors them; node/cloud consume core.
This probe fails if golden-vectors.json drifts from
test/SweepFactoryGolden.t.sol or the caps in src/SweepFactory.sol.
No network, no shell. Exit 1 on any mismatch, naming the exact value.
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def main() -> int:
    data = json.loads((ROOT / "golden-vectors.json").read_text(encoding="utf-8"))
    golden_sol = (ROOT / "test" / "SweepFactoryGolden.t.sol").read_text(encoding="utf-8")
    factory_sol = (ROOT / "src" / "SweepFactory.sol").read_text(encoding="utf-8")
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
