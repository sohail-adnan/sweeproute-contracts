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

_SOL_STRIP_RE = re.compile(
    r"//[^\n]*"
    r"|/\*[\s\S]*?\*/"
    r'|(hex"(?:\\.|[^"\\])*")'
    r'|"(?:\\.|[^"\\])*"'
    r"|'(?:\\.|[^'\\])*'"
)
_REV_RE = re.compile(r"^[0-9a-f]{40}$")
_HEX_RE = re.compile(r"^0x[0-9a-fA-F]+$")
_SWEEP_MANY_SELECTOR = "de7b4662"

def strip_solidity_comments_and_strings(src: str) -> str:
    """Remove Solidity comments and non-hex string literals."""
    return _SOL_STRIP_RE.sub(lambda m: m.group(1) or " ", src)


def _has_hex_token(needle: str, haystack: str) -> bool:
    return bool(
        re.search(
            rf"(?<![0-9a-fA-F]){re.escape(needle)}(?![0-9a-fA-F])",
            haystack,
            re.IGNORECASE,
        )
    )


def _parse_sweep_many_calldata(calldata: str, terms: dict) -> list[str]:
    """ABI-decode sweepMany(SweepItem[]) calldata and verify against terms."""
    errors = []
    if not isinstance(calldata, str) or not _HEX_RE.match(calldata):
        return ["sweep_many_calldata: must be a 0x-prefixed hex string"]
    raw = calldata[2:].lower()
    if len(raw) != 388 * 2:
        return [f"sweep_many_calldata: expected 388 bytes, got {len(raw) // 2}"]

    selector, body = raw[:8], raw[8:]
    if selector != _SWEEP_MANY_SELECTOR:
        errors.append(
            f"sweep_many_calldata: selector={selector} expected={_SWEEP_MANY_SELECTOR}"
        )

    words = [body[i * 64 : (i + 1) * 64] for i in range(12)]
    if int(words[0], 16) != 32:
        errors.append(f"sweep_many_calldata: array offset={int(words[0], 16)} expected=32")
    if int(words[1], 16) != 1:
        errors.append(f"sweep_many_calldata: array length={int(words[1], 16)} expected=1")

    def check_addr(word_idx: int, field: str):
        w = words[word_idx]
        if w[:24] != "0" * 24:
            errors.append(f"sweep_many_calldata: {field} has non-zero upper bytes")
        actual = "0x" + w[24:]
        expected = terms[field].lower()
        if actual != expected:
            errors.append(f"sweep_many_calldata: {field}={actual} expected={expected}")

    def check_uint(word_idx: int, field: str):
        actual = int(words[word_idx], 16)
        expected = terms[field]
        if actual != expected:
            errors.append(f"sweep_many_calldata: {field}={actual} expected={expected}")

    check_addr(2, "recipient")
    check_addr(3, "operator_collector")
    if "0x" + words[4] != terms["order_id"].lower():
        errors.append(
            f"sweep_many_calldata: order_id=0x{words[4]} expected={terms['order_id'].lower()}"
        )
    check_addr(5, "token")
    check_uint(6, "expected_decimals")
    check_uint(7, "flat_fee_usd_micros")
    check_uint(8, "platform_fee_bps")
    check_uint(9, "operator_fee_bps")
    check_uint(10, "min_gross_amount")
    check_uint(11, "min_net_amount")
    return errors


def check_golden_vectors(data: dict, golden_sol: str, factory_sol: str) -> list[str]:
    """Validate golden-vectors.json against Solidity sources, returning error strings."""
    errors = []
    clean_golden = strip_solidity_comments_and_strings(golden_sol)
    clean_factory = strip_solidity_comments_and_strings(factory_sol)

    rev = data.get("contracts_rev_audited")
    if not isinstance(rev, str) or not _REV_RE.match(rev):
        errors.append(
            f"contracts_rev_audited: invalid or missing 40-char lowercase hex SHA ({rev!r})"
        )
    if not data.get("schema") or not data.get("source_of_truth"):
        errors.append("metadata: schema and source_of_truth must be non-empty")

    def check(label: str, needle: str, haystack: str):
        if not _has_hex_token(needle, haystack):
            errors.append(f"{label}: {needle} not found in Solidity source")

    check("init_code_hash", data["init_code_hash"], clean_golden)
    gv = data["golden_vector"]
    check("salt", gv["salt"], clean_golden)
    check("deposit_address", gv["deposit_address"], clean_golden)
    check("sweep_many_calldata", gv["sweep_many_calldata"][2:], clean_golden)
    errors.extend(_parse_sweep_many_calldata(gv["sweep_many_calldata"], gv["terms"]))

    if _has_hex_token(data["stale_init_code_hash_forbidden"], clean_golden):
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
        matches = list(re.finditer(rf"\b{name}\b\s*=\s*([0-9_]+)", clean_factory))
        if len(matches) != 1:
            errors.append(f"constant {name}: expected one definition, found {len(matches)}")
        elif int(matches[0].group(1).replace("_", "")) != expected:
            errors.append(
                f"constant {name}: json={expected} solidity={matches[0].group(1)}"
            )
    for code, name in data["sweep_item_status_codes"].items():
        matches = list(re.finditer(rf"\b{name}\b\s*=\s*(\d+)", clean_factory))
        if len(matches) != 1:
            errors.append(f"status {name}: expected one definition, found {len(matches)}")
        elif int(matches[0].group(1)) != int(code):
            errors.append(
                f"status {name}: json={code} solidity={matches[0].group(1)}"
            )

    return errors


def self_test() -> None:
    """Prove check_golden_vectors rejects tampered golden-vectors.json fixtures."""
    base_data = json.loads((ROOT / "golden-vectors.json").read_text(encoding="utf-8"))
    golden_sol = (ROOT / "test" / "SweepFactoryGolden.t.sol").read_text(encoding="utf-8")
    factory_sol = (ROOT / "src" / "SweepFactory.sol").read_text(encoding="utf-8")

    def expect_rejected(label: str, mutate_fn, expected_substr: str) -> None:
        tampered = copy.deepcopy(base_data)
        mutate_fn(tampered)
        errs = check_golden_vectors(tampered, golden_sol, factory_sol)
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
    data = json.loads((ROOT / "golden-vectors.json").read_text(encoding="utf-8"))
    golden_sol = (ROOT / "test" / "SweepFactoryGolden.t.sol").read_text(encoding="utf-8")
    factory_sol = (ROOT / "src" / "SweepFactory.sol").read_text(encoding="utf-8")
    errors = check_golden_vectors(data, golden_sol, factory_sol)
    if errors:
        print("FAIL golden-vector cross-check (STD-3):")
        for e in errors:
            print(f"  - {e}")
        return 1
    print(
        "OK: golden-vectors.json matches Solidity source (hash, salt, "
        "deposit, 388-byte calldata, caps, status codes)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
