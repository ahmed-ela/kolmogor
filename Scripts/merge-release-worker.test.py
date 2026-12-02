"""Exercise release discovery, recovery and replay against a local Git remote."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("worker", Path(__file__).with_name("merge-release-worker.py"))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)

release_spec = importlib.util.spec_from_file_location("release_mac", Path(__file__).with_name("release-merged-mac.py"))
release_mac = importlib.util.module_from_spec(release_spec)
release_spec.loader.exec_module(release_mac)


class MergeQueueTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.origin = root / "repository"
        self.origin.mkdir()
        self.git("init", "-q", "-b", worker.BRANCH)
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "commit.gpgsign", "false")
        scripts = self.origin / "Scripts"
        scripts.mkdir()
        (scripts / "release-merged-mac.py").write_text(
            "from pathlib import Path\nimport sys\nstate = Path(sys.argv[1])\n"
            "with (state / 'attempts').open('a') as f: f.write(sys.argv[2] + '\\n')\n"
            "sys.exit((state / 'fail').exists())\n")
        self.git("add", ".")
        anchor = self.commit("baseline")
        self.state = root / "service"
        self.state.mkdir(mode=0o700)
        (self.state / "release-service").touch()
        real_output = worker.output

        def output(*args, cwd=None):
            if args[0] == "bun":
                return real_output("git", "rev-parse", "HEAD", cwd=cwd)
            return real_output(*args, cwd=cwd)

        for key, value in (("REMOTE", str(self.origin)), ("ANCHOR", anchor), ("output", output)):
            patcher = patch.object(worker, key, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = patch.object(worker, "report")
        self.report = patcher.start()
        self.addCleanup(patcher.stop)

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.origin, text=True).strip()

    def commit(self, title, files=None):
        if files:
            for rel_path, content in files.items():
                path = self.origin / rel_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)
            self.git("add", ".")
            self.git("commit", "-q", "-m", title)
        else:
            self.git("commit", "-q", "--allow-empty", "-m", title)
        return self.git("rev-parse", "HEAD")

    def attempts(self):
        path = self.state / "attempts"
        return path.read_text().splitlines() if path.exists() else []

    def test_offline_catchup_coalesces_queue_skips_unmerged_and_does_not_republish(self):
        first = self.commit("first", {"Sources/A.swift": "let a = 1\n"})
        self.git("switch", "-q", "-c", "open-pr")
        self.commit("unmerged", {"Sources/Unmerged.swift": "let u = 1\n"})
        self.git("switch", "-q", worker.BRANCH)
        second = self.commit("second", {"Sources/B.swift": "let b = 2\n"})
        worker.run(self.state)
        worker.run(self.state)
        self.assertEqual(self.attempts(), [second])
        self.assertEqual([(call.args[0], call.args[1]) for call in self.report.call_args_list],
                         [(second, "pending"), (second, "success"), (first, "success")])
        self.assertIn("Superseded by", self.report.call_args_list[2].args[2])

    def test_docs_only_commits_skip_release_but_mixed_queue_builds(self):
        docs_commit = self.commit("update docs", {"TODO.md": "- item\n", "docs/note.md": "hi\n"})
        worker.run(self.state)
        self.assertEqual(self.attempts(), [])
        self.assertEqual([(call.args[0], call.args[1]) for call in self.report.call_args_list],
                         [(docs_commit, "success")])
        self.assertIn("Skipped macOS release", self.report.call_args_list[0].args[2])

        self.report.reset_mock()
        app_commit = self.commit("app change", {"Sources/App.swift": "let v = 1\n"})
        trailing_docs = self.commit("trailing docs", {"TODO.md": "- item 2\n"})
        worker.run(self.state)
        self.assertEqual(self.attempts(), [trailing_docs])
        self.assertEqual([(call.args[0], call.args[1]) for call in self.report.call_args_list],
                         [(trailing_docs, "pending"), (trailing_docs, "success"), (app_commit, "success")])

    def test_failure_backs_off_and_later_merge_builds_latest_without_retrying_failed(self):
        failed = self.commit("broken build", {"Sources/Broken.swift": "bad\n"})
        (self.state / "fail").touch()
        with self.assertRaises(subprocess.CalledProcessError):
            worker.run(self.state)
        worker.run(self.state)
        self.assertEqual(self.attempts(), [failed])
        self.assertEqual(self.report.call_args.args[1], "failure")
        (self.state / "fail").unlink()
        self.report.reset_mock()
        fixed = self.commit("fix", {"Sources/Broken.swift": "let ok = 1\n"})
        worker.run(self.state)
        self.assertEqual(self.attempts(), [failed, fixed])
        self.assertEqual([(call.args[0], call.args[1]) for call in self.report.call_args_list],
                         [(fixed, "pending"), (fixed, "success")])

    def test_non_release_path_classification(self):
        for skipped in ("TODO.md", "README.md", "AGENTS.md", "docs/VERSIONING.md",
                        "Design/mock.png", "Benchmarks/run.py", ".github/workflows/ci.yml",
                        "Mobile/App.swift"):
            self.assertTrue(worker.is_non_release_path(skipped), skipped)
        for built in ("Sources/Computa/App.swift", "WebUI/src/App.tsx", "Config/Version.xcconfig",
                      "Scripts/release-merged-mac.py", "crates/computa-contracts/src/lib.rs",
                      "Cargo.toml", "project.yml", "Website/download-worker.ts", "Tests/ComputaTests/T.swift"):
            self.assertFalse(worker.is_non_release_path(built), built)

    def test_unmarked_directory_is_untouched(self):
        (self.state / "release-service").unlink()
        with self.assertRaises(RuntimeError):
            worker.run(self.state)
        self.assertEqual(list(self.state.iterdir()), [])


class ReleaseScriptHelpersTests(unittest.TestCase):
    def test_build_jobs_bounds(self):
        with patch.object(release_mac.os, "cpu_count", return_value=10):
            self.assertEqual(release_mac.build_jobs(), "8")
        with patch.object(release_mac.os, "cpu_count", return_value=4):
            self.assertEqual(release_mac.build_jobs(), "4")
        with patch.object(release_mac.os, "cpu_count", return_value=24):
            self.assertEqual(release_mac.build_jobs(), "8")

    def test_release_info_avoids_pagination_for_new_and_recent_releases(self):
        recent = [{"id": 1, "tag_name": "v0.50.0-alpha.590", "draft": True}]
        with patch.object(release_mac, "read", return_value='[{"id": 1, "tag_name": "v0.50.0-alpha.590", "draft": true}]') as mock_read:
            self.assertEqual(release_mac.release_info("v0.50.0-alpha.590", has_remote_tag=True), recent[0])
            self.assertEqual(mock_read.call_count, 1)
            self.assertEqual(release_mac.release_info("v0.50.0-alpha.591", has_remote_tag=False), None)
            self.assertEqual(mock_read.call_count, 2)


if __name__ == "__main__":
    unittest.main()
