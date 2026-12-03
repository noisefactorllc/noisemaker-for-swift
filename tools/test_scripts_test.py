"""Unit tests for scripts/test changed-path selection and shard partitioning."""
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts" / "test"


class ScriptsTestSelectionAndShardingTests(unittest.TestCase):
    def _run_with_shims(self, extra_env):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            log_file = tmp_path / "calls.log"
            for tool in ("node", "python3", "swift"):
                shim = bin_dir / tool
                shim.write_text(
                    f"#!/bin/sh\nprintf '%s %s\\n' '{tool}' \"$*\" >> '{log_file}'\n",
                    encoding="utf-8",
                )
                shim.chmod(shim.stat().st_mode | stat.S_IXUSR)
            env = {
                k: v for k, v in os.environ.items()
                if k not in ("NM_CHANGED_FILES", "NM_SHARD_INDEX", "NM_SHARD_COUNT")
            }
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env.update(extra_env)
            res = subprocess.run(
                ["/bin/sh", str(SCRIPT)],
                cwd=str(REPO),
                env=env,
                capture_output=True,
                text=True,
            )
            calls = log_file.read_text(encoding="utf-8").splitlines() if log_file.exists() else []
            oracle_calls = [c for c in calls if c.startswith(("node ", "python3 "))]
            swift_calls = [c for c in calls if c.startswith("swift ")]
            return res, oracle_calls, swift_calls

    def test_unmapped_paths_fall_back_to_both_suites(self):
        for changed in ("README.md", ".github/workflows/ci.yml"):
            with self.subTest(changed=changed):
                res, oracle, swift = self._run_with_shims({"NM_CHANGED_FILES": changed})
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertGreater(len(oracle), 0)
                self.assertEqual(len(swift), 1)

    def test_scripts_changes_run_both_oracle_and_swift(self):
        res, oracle, swift = self._run_with_shims({"NM_CHANGED_FILES": "scripts/test"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertGreater(len(oracle), 0)
        self.assertEqual(len(swift), 1)

    def test_paths_with_spaces_are_read_line_by_line(self):
        # A path containing spaces must not be word-split into a separate Sources/* token.
        res, oracle, swift = self._run_with_shims({"NM_CHANGED_FILES": "tools/a Sources/b.swift\n"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertGreater(len(oracle), 0)
        self.assertEqual(len(swift), 0)

    def test_full_mode_sharding_partitions_oracle_and_swift(self):
        res0, oracle0, swift0 = self._run_with_shims({"NM_SHARD_INDEX": "0", "NM_SHARD_COUNT": "2"})
        self.assertEqual(res0.returncode, 0, res0.stderr)
        self.assertGreater(len(oracle0), 0)
        self.assertEqual(len(swift0), 0)

        res1, oracle1, swift1 = self._run_with_shims({"NM_SHARD_INDEX": "1", "NM_SHARD_COUNT": "2"})
        self.assertEqual(res1.returncode, 0, res1.stderr)
        self.assertEqual(len(oracle1), 0)
        self.assertEqual(len(swift1), 1)

    def test_invalid_or_partial_shards_exit_nonzero(self):
        bad_envs = [
            {"NM_SHARD_INDEX": "0"},
            {"NM_SHARD_COUNT": "2"},
            {"NM_CHANGED_FILES": "parity/corpus.json", "NM_SHARD_INDEX": "0"},
            {"NM_CHANGED_FILES": "parity/corpus.json", "NM_SHARD_INDEX": "2", "NM_SHARD_COUNT": "2"},
            {"NM_SHARD_INDEX": "00", "NM_SHARD_COUNT": "2"},
            {"NM_SHARD_INDEX": "01", "NM_SHARD_COUNT": "2"},
            {"NM_SHARD_INDEX": "0", "NM_SHARD_COUNT": "02"},
            {"NM_SHARD_INDEX": "2", "NM_SHARD_COUNT": "3"},
            {"NM_SHARD_INDEX": "0", "NM_SHARD_COUNT": "3"},
            {"NM_SHARD_INDEX": "0", "NM_SHARD_COUNT": "1"},
            {"NM_SHARD_INDEX": "abc", "NM_SHARD_COUNT": "2"},
            {"NM_SHARD_INDEX": "-1", "NM_SHARD_COUNT": "2"},
        ]
        for extra in bad_envs:
            with self.subTest(extra=extra):
                res, oracle, swift = self._run_with_shims(extra)
                self.assertNotEqual(res.returncode, 0, f"expected failure for {extra}")
                self.assertEqual(len(oracle), 0)
                self.assertEqual(len(swift), 0)


class ScriptsTestWithoutSwift(unittest.TestCase):
    """A run that needs the Swift tests fails when swift is not on PATH, and a run
    that leaves them out says so in its log."""

    def setUp(self):
        # A PATH that holds a copy of dirname, which scripts/test calls, and no swift.
        # Bytes and the execute bit only: copying a system binary's file flags is not permitted.
        tmp = tempfile.TemporaryDirectory(prefix="nm-no-swift-")
        self.addCleanup(tmp.cleanup)
        self.bin = tmp.name
        dirname = shutil.which("dirname")
        self.assertIsNotNone(dirname, "dirname is on PATH")
        target = os.path.join(self.bin, "dirname")
        with open(dirname, "rb") as source, open(target, "wb") as copy:
            copy.write(source.read())
        os.chmod(target, 0o755)
        self.assertIsNone(shutil.which("swift", path=self.bin))

    def run_script(self, **variables):
        env = {"PATH": self.bin, "HOME": os.environ.get("HOME", "/"), **variables}
        return subprocess.run(["/bin/sh", str(SCRIPT)], cwd=str(REPO), env=env,
                              capture_output=True, text=True, timeout=60)

    def test_a_run_that_needs_the_swift_tests_fails_without_swift(self):
        result = self.run_script(NM_CHANGED_FILES="Sources/Noisemaker/Compiler/Validator.swift")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("swift is not on PATH", result.stderr)
        self.assertNotIn("skipping", result.stdout + result.stderr)

    def test_the_swift_shard_fails_without_swift(self):
        # An unmapped path selects both suites, and this shard keeps the Swift tests.
        result = self.run_script(NM_CHANGED_FILES="README.md\n", NM_SHARD_COUNT="2", NM_SHARD_INDEX="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("swift is not on PATH", result.stderr)

    def test_the_oracle_shard_names_its_mode_and_needs_no_swift(self):
        result = self.run_script(NM_CHANGED_FILES="Sources/Noisemaker/Compiler/Validator.swift",
                                 NM_SHARD_COUNT="2", NM_SHARD_INDEX="0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("NM_SHARD_INDEX=0", result.stdout)

    def test_a_focused_run_that_needs_no_swift_says_so(self):
        # A tools path selects the oracle only, and this shard leaves the oracle out.
        result = self.run_script(NM_CHANGED_FILES="tools/export-lexer.mjs", NM_SHARD_COUNT="2", NM_SHARD_INDEX="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("the Swift tests cover; they are not run", result.stdout)


if __name__ == "__main__":
    unittest.main()
