#!/usr/bin/env python3
"""Cheating-fixture and honest-vector tests for scripts/check_golden_vectors.py."""
import copy
import json
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import check_golden_vectors as cgv

ROOT = pathlib.Path(__file__).resolve().parent.parent


class CheckGoldenVectorsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads((ROOT / "golden-vectors.json").read_text(encoding="utf-8"))
        cls.golden_sol = (ROOT / "test" / "SweepFactoryGolden.t.sol").read_text(encoding="utf-8")
        cls.factory_sol = (ROOT / "src" / "SweepFactory.sol").read_text(encoding="utf-8")

    def test_honest_repo_vectors_pass(self):
        self.assertEqual(cgv.check_golden_vectors(self.data, self.golden_sol, self.factory_sol), [])

    def test_cheating_comment_only_value_fails(self):
        salt = self.data["golden_vector"]["salt"]
        cheating_golden = self.golden_sol.replace(salt, "0x" + "00" * 32)
        cheating_golden += f"\n// {salt}\n"
        errors = cgv.check_golden_vectors(self.data, cheating_golden, self.factory_sol)
        self.assertTrue(any("salt:" in e for e in errors), errors)

    def test_cheating_string_only_value_fails(self):
        import re
        dep = self.data["golden_vector"]["deposit_address"]
        cheating_golden = re.sub(re.escape(dep), "0x" + "11" * 20, self.golden_sol, flags=re.IGNORECASE)
        cheating_golden += f'\nstring constant FAKE = "{dep}";\n'
        errors = cgv.check_golden_vectors(self.data, cheating_golden, self.factory_sol)
        self.assertTrue(any("deposit_address:" in e for e in errors), errors)

    def test_cheating_prefix_cap_without_word_boundary_fails(self):
        cheating_factory = self.factory_sol.replace("MAX_PLATFORM_FEE_BPS", "FAKE_MAX_PLATFORM_FEE_BPS")
        errors = cgv.check_golden_vectors(self.data, self.golden_sol, cheating_factory)
        self.assertTrue(any("constant MAX_PLATFORM_FEE_BPS" in e for e in errors), errors)

    def test_cheating_bad_audited_rev_fails(self):
        bad_data = copy.deepcopy(self.data)
        bad_data["contracts_rev_audited"] = "not-a-sha"
        errors = cgv.check_golden_vectors(bad_data, self.golden_sol, self.factory_sol)
        self.assertTrue(any("contracts_rev_audited" in e for e in errors), errors)

    def test_cheating_corrupted_calldata_abi_word_fails(self):
        bad_data = copy.deepcopy(self.data)
        bad_data["golden_vector"]["terms"]["min_net_amount"] = 999
        errors = cgv.check_golden_vectors(bad_data, self.golden_sol, self.factory_sol)
        self.assertTrue(any("sweep_many_calldata: min_net_amount" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
