#!/usr/bin/env python3
"""Contract tests for quality_gate.py: production Solidity/Python duplication and docs/MODULES.md gate."""
import importlib.util
import json
import pathlib
import tempfile
import unittest

_SPEC = importlib.util.spec_from_file_location(
    "quality_gate", pathlib.Path(__file__).resolve().parent / "quality_gate.py"
)
quality_gate = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(quality_gate)


def _ten_line_block(marker: str) -> str:
    return "\n".join(f"let value_var_{marker}_{i} = compute_something({i});" for i in range(12)) + "\n"


def _py_block(marker: str) -> str:
    return "\n".join(f"value_var_{marker}_{i} = compute_something({i})" for i in range(12)) + "\n"


class QualityGateContractTest(unittest.TestCase):
    def _fixture(self, root: pathlib.Path) -> None:
        for name in ["rustfmt.toml", "clippy.toml", "rust-toolchain.toml", "deny.toml"]:
            (root / name).write_text("")
        (root / "quality-baseline.json").write_text(json.dumps({
            "production_counts": {"unwrap": 0, "expect": 0, "panic": 0, "todo": 0, "unsafe": 0},
            "file_line_caps": {},
            "duplicate_10line_windows": 0,
        }))

    def _write_modules(self, root: pathlib.Path, modules: list[str], text: str | None = None) -> None:
        (root / "docs").mkdir(exist_ok=True)
        if text is None:
            rows = "\n".join(f"| `{m}` | 10 | not deployed | C1 | stdlib | test |" for m in modules)
            text = (
                "# Module inventory\n\n"
                "Deployed contracts are immutable, so this repository has no runtime feature flag.\n\n"
                "| Module | Lines | Runtime size | Clause | Depends on | Role |\n"
                "| --- | ---: | ---: | --- | --- | --- |\n"
                f"{rows}\n"
            )
        (root / "docs/MODULES.md").write_text(text)

    def test_duplicate_solidity_production_windows_detected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            self._fixture(root)
            (root / "src").mkdir()
            block = _ten_line_block("sol")
            (root / "src/A.sol").write_text(block)
            (root / "src/B.sol").write_text(block)
            self._write_modules(root, ["src/A.sol", "src/B.sol"])
            errs = quality_gate.run_gate(root, verbose=False)
            joined = "\n".join(errs)
            self.assertIn("duplicated 10-line windows", joined, joined)

    def test_duplicate_production_python_windows_detected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            self._fixture(root)
            (root / "scripts").mkdir()
            (root / "relayer").mkdir()
            block = _py_block("py")
            (root / "scripts/a.py").write_text(block)
            (root / "relayer/b.py").write_text(block)
            self._write_modules(root, ["relayer/b.py"])
            errs = quality_gate.run_gate(root, verbose=False)
            joined = "\n".join(errs)
            self.assertIn("duplicated 10-line windows", joined, joined)

    def test_missing_modules_doc_errors(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            self._fixture(root)
            (root / "src").mkdir()
            (root / "src/A.sol").write_text("uint256 constant X = 1;\n")
            errs = quality_gate.run_gate(root, verbose=False)
            joined = "\n".join(errs)
            self.assertIn("docs/MODULES.md", joined, joined)

    def test_modules_doc_missing_production_module_errors(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            self._fixture(root)
            (root / "src").mkdir()
            (root / "src/A.sol").write_text("uint256 constant X = 1;\n")
            self._write_modules(root, ["src/Other.sol"])
            errs = quality_gate.run_gate(root, verbose=False)
            joined = "\n".join(errs)
            self.assertIn("docs/MODULES.md", joined, joined)
            self.assertIn("src/A.sol", joined, joined)

    def test_modules_doc_missing_required_statements_errors(self) -> None:
        for missing in ["immutable", "no runtime feature flag"]:
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                self._fixture(root)
                (root / "src").mkdir()
                (root / "src/A.sol").write_text("uint256 constant X = 1;\n")
                if missing == "immutable":
                    body = "Deployed contracts have no runtime feature flag.\n"
                else:
                    body = "Deployed contracts are immutable.\n"
                text = (
                    "# Module inventory\n\n" + body + "\n"
                    "| Module | Lines | Runtime size | Clause | Depends on | Role |\n"
                    "| --- | ---: | ---: | --- | --- | --- |\n"
                    "| `src/A.sol` | 1 | not deployed | C1 | stdlib | test |\n"
                )
                self._write_modules(root, ["src/A.sol"], text=text)
                errs = quality_gate.run_gate(root, verbose=False)
                joined = "\n".join(errs)
                self.assertIn("docs/MODULES.md", joined, joined)

    def test_clean_fixture_has_no_errors(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            self._fixture(root)
            (root / "src").mkdir()
            (root / "script").mkdir()
            (root / "scripts").mkdir()
            (root / "relayer").mkdir()
            (root / "src/A.sol").write_text("uint256 constant A = 1;\n")
            (root / "script/Deploy.s.sol").write_text("uint256 constant D = 2;\n")
            (root / "scripts/prod.py").write_text("VALUE = 3\n")
            (root / "relayer/prod.py").write_text("OTHER = 4\n")
            # Tests are out of scope for duplication and the module inventory.
            (root / "scripts/test_dup.py").write_text(_py_block("t1"))
            (root / "relayer/test_dup.py").write_text(_py_block("t1"))
            self._write_modules(
                root,
                ["src/A.sol", "script/Deploy.s.sol", "relayer/prod.py"],
            )
            errs = quality_gate.run_gate(root, verbose=False)
            self.assertEqual(errs, [])


if __name__ == "__main__":
    unittest.main()
