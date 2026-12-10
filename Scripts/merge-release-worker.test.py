"""Exercise release discovery, recovery and replay against a local Git remote."""
import importlib.util
import json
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

    def test_trigger_retries_failure_but_never_republishes_completed_release(self):
        target = self.commit("app change", {"Sources/A.swift": "let a = 1"})
        (self.state / "fail").touch()
        with self.assertRaises(subprocess.CalledProcessError):
            worker.run(self.state)
        (self.state / "fail").unlink()
        for stage in ("published", "caught up"):
            (self.state / "trigger").touch()
            worker.run(self.state)
            self.assertEqual(json.loads((self.state / "status.json").read_text())["stage"], stage)
            self.assertFalse((self.state / "trigger").exists())
        self.assertEqual(self.attempts(), [target, target])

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
    def test_release_keeps_system_tmpdir_for_swift_manifest(self):
        with tempfile.TemporaryDirectory() as folder, \
                patch.dict(release_mac.os.environ, {"TMPDIR": "/private/tmp"}), \
                patch.object(release_mac, "read", side_effect=["abc", "v0.81.0-alpha.853", ""]), \
                patch.object(release_mac, "release_info", return_value=None), \
                patch.object(release_mac, "package", side_effect=RuntimeError("package gate")) as package:
            with self.assertRaisesRegex(RuntimeError, "package gate"):
                release_mac.main(Path(folder), "v0.81.0-alpha.853")
            self.assertEqual(release_mac.os.environ["TMPDIR"], "/private/tmp")
            package.assert_called_once_with(Path(folder), "v0.81.0-alpha.853", Path(folder) / "jobs/abc")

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

    def test_release_info_falls_back_to_graphql_when_rest_omits_draft(self):
        tag = "v0.59.1-alpha.750"
        draft = {"id": 466607968, "tag_name": tag, "draft": True, "assets": []}
        for page_size in (2, 30):
            first_page = [{"id": i + 1, "tag_name": f"v0.59.0-alpha.{i + 1}", "draft": False} for i in range(page_size)]
            calls = []

            def fake_read(*args):
                calls.append(args)
                if args == ("gh", "api", f"repos/{release_mac.REPO}/releases?per_page=30"):
                    return json.dumps(first_page)
                if args == ("gh", "api", "--paginate", "--slurp", f"repos/{release_mac.REPO}/releases?per_page=100"):
                    return json.dumps([first_page])
                if args[:5] == ("gh", "api", "graphql", "--paginate", "--slurp"):
                    return json.dumps([
                        {"data": {"repository": {"releases": {"nodes": [{"databaseId": 1, "tagName": "v0.59.0-alpha.749"}]}}}},
                        {"data": {"repository": {"releases": {"nodes": [{"databaseId": 466607968, "tagName": tag}]}}}},
                    ])
                if args == ("gh", "api", f"repos/{release_mac.REPO}/releases/466607968"):
                    return json.dumps(draft)
                raise AssertionError(f"Unexpected read call: {args}")

            not_found = subprocess.CompletedProcess(["gh"], returncode=1, stdout="", stderr="")
            with patch.object(release_mac, "read", side_effect=fake_read), \
                 patch.object(release_mac.subprocess, "run", return_value=not_found):
                self.assertEqual(release_mac.release_info(tag, has_remote_tag=True), draft)
            self.assertEqual(any(c[:3] == ("gh", "api", "graphql") for c in calls), True)
            self.assertEqual(any(c == ("gh", "api", f"repos/{release_mac.REPO}/releases/466607968") for c in calls), True)
            self.assertEqual(any("--paginate" in c and f"repos/{release_mac.REPO}/releases?per_page=100" in c for c in calls), page_size >= 30)

    def test_release_info_graphql_handles_missing_ambiguous_invalid_and_malformed_responses(self):
        tag = "v0.59.1-alpha.750"
        page = lambda nodes: {"data": {"repository": {"releases": {"nodes": nodes}}}}

        with patch.object(release_mac, "read", return_value=json.dumps([page([{"databaseId": 1, "tagName": "v0.59.0-alpha.749"}])])):
            self.assertIsNone(release_mac.release_info_graphql(tag))

        for duplicate in (
            [page([{"databaseId": 1, "tagName": tag}]), page([{"databaseId": 2, "tagName": tag}])],
            [page([{"databaseId": 1, "tagName": tag}, {"databaseId": 1, "tagName": tag}])],
        ):
            with patch.object(release_mac, "read", return_value=json.dumps(duplicate)):
                with self.assertRaisesRegex(RuntimeError, "Ambiguous"):
                    release_mac.release_info_graphql(tag)

        for bad_id in (None, 0, -1, True, "466607968"):
            with patch.object(release_mac, "read", return_value=json.dumps([page([{"databaseId": bad_id, "tagName": tag}])])):
                with self.assertRaisesRegex(RuntimeError, "invalid release ID"):
                    release_mac.release_info_graphql(tag)

        for malformed in (
            {},
            [None],
            [{"errors": [{"message": "outage"}], "data": {"repository": {"releases": {"nodes": []}}}}],
            [{"data": None}],
            [{"data": "unexpected"}],
            [page([None])],
            [page([{"databaseId": 466607968}])],
        ):
            with patch.object(release_mac, "read", return_value=json.dumps(malformed)):
                with self.assertRaisesRegex(RuntimeError, "malformed"):
                    release_mac.release_info_graphql(tag)

        def mismatched_lookup(*args):
            if args[:3] == ("gh", "api", "graphql"):
                return json.dumps([page([{"databaseId": 466607968, "tagName": tag}])])
            return json.dumps({"id": 999, "tag_name": tag, "draft": True})

        with patch.object(release_mac, "read", side_effect=mismatched_lookup):
            with self.assertRaisesRegex(RuntimeError, "did not match"):
                release_mac.release_info_graphql(tag)


if __name__ == "__main__":
    unittest.main()
