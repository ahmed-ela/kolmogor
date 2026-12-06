"""Exercise release discovery against local Git and retry behavior with fake Apple responses."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


worker = load("ios-merge-release-worker")
release = load("release-merged-ios")


class QueueTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.umask, os.umask(0o077))
        root = Path(tmp.name)
        self.origin = root / "origin"
        self.origin.mkdir()
        self.git("init", "-q", "-b", "kolmogor")
        self.git("config", "user.email", "test@example.org")
        self.git("config", "user.name", "Test")
        self.git("config", "commit.gpgsign", "false")
        self.state = root / "state"
        self.state.mkdir(mode=0o700)
        (self.state / "ios-release-service").touch()
        self.anchor = self.commit("Mobile/base")
        worker.save(self.state / "checkpoint.json", {"cursor": self.anchor})
        (root / "release-merged-ios.py").write_text("""
import json, subprocess, sys
from pathlib import Path
state = Path(sys.argv[1])
sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
with (state / "attempts").open("a") as f:
    print(sha, file=f)
if (state / "fail").exists():
    sys.exit(1)
(state / "status.json").write_text(json.dumps(dict(commit=sha, stage="verified", version="1.0.0",
                                                   build="9", url="https://example.org/")))
""")
        for name, value in [("REMOTE", str(self.origin)), ("HERE", root)]:
            mock = patch.object(worker, name, value)
            mock.start()
            self.addCleanup(mock.stop)
        mock = patch.object(worker, "report")
        self.report = mock.start()
        self.addCleanup(mock.stop)

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.origin, text=True).strip()

    def commit(self, name):
        path = self.origin / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(name)
        self.git("add", ".")
        self.git("commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def attempts(self):
        return (self.state / "attempts").read_text().splitlines()

    def test_skip_then_coalesce_only_mobile_and_recheck_tip_on_trigger(self):
        docs = self.commit("docs/guide")
        worker.run(self.state)
        self.assertEqual(self.report.call_args.args[:2], (docs, "success"))
        self.assertIn("Skipped", self.report.call_args.args[2])
        self.assertFalse((self.state / "attempts").exists())
        self.commit("Mobile/earlier")
        mobile = self.commit("Mobile/later")
        tip = self.commit("Sources/desktop")
        self.git("switch", "-qc", "unmerged")
        self.commit("Mobile/pr")
        worker.run(self.state)
        worker.run(self.state)
        self.assertEqual(self.attempts(), [mobile])
        (self.state / "trigger").touch()
        worker.run(self.state)
        worker.run(self.state)
        self.assertEqual(self.attempts(), [mobile, tip])
        self.assertFalse((self.state / "requested").exists())

    def test_backoff_and_manual_retry(self):
        target = self.commit("Mobile/broken")
        (self.state / "fail").touch()
        with self.assertRaises(subprocess.CalledProcessError):
            worker.run(self.state)
        self.assertEqual(self.report.call_args.args[:2], (target, "failure"))
        worker.run(self.state)
        self.assertEqual(self.attempts(), [target])
        (self.state / "fail").unlink()
        (self.state / "trigger").touch()
        worker.run(self.state)
        self.assertEqual(self.attempts(), [target, target])

    def test_refuse_unmarked_state(self):
        (self.state / "ios-release-service").unlink()
        with self.assertRaises(RuntimeError):
            worker.run(self.state)


class ReleaseTests(unittest.TestCase):
    verified = dict(highest=8, id="apple-id", processing="VALID", expired=False, group="Kolmogor Pilot",
                    notesVerified=True, internalBuildState="IN_BETA_TESTING", url="https://example.org/")

    def test_require_all_readbacks(self):
        self.assertTrue(release.ready(self.verified))
        for key in ("processing", "expired", "group", "notesVerified", "internalBuildState"):
            self.assertFalse(release.ready(dict(self.verified, **{key: None})))

    def test_refuse_stale_unknown_changed_or_invalid_build(self):
        for result, receipt in [({"highest": 9}, {}), (self.verified, {}), (self.verified, {"tree": "old"}),
                                (dict(self.verified, expired=True), {"tree": "tree"}),
                                (dict(self.verified, processing="INVALID"), {"tree": "tree"}),
                                (self.verified, {"tree": "tree", "id": "other"})]:
            with self.assertRaises(RuntimeError):
                release.check_build(result, receipt, "tree", "8")

    def test_retry_after_export_waits_and_never_reuploads(self):
        with tempfile.TemporaryDirectory() as root, patch.object(release, "build_and_upload") as upload, \
                patch.object(release, "read", side_effect=["sha", "tree", "Kolmogor iOS 0.7.0 (8)"]), \
                patch.object(release, "apple", side_effect=[{"highest": 7}, self.verified]):
            state = Path(root)
            release.save(state / "upload-0.7.0-8.json", {"tree": "tree", "uploaded": True})
            release.release(state, state / "config.json")
            upload.assert_not_called()
            self.assertEqual(json.loads((state / "status.json").read_text())["stage"], "verified")

    def test_failure_cleans_only_job(self):
        with tempfile.TemporaryDirectory() as root, patch.object(release, "build_and_upload", side_effect=RuntimeError), \
                patch.object(release, "read", side_effect=["sha", "tree", "Kolmogor iOS 0.7.0 (8)"]), \
                patch.object(release, "apple", return_value={"highest": 7}):
            state = Path(root)
            (state / "keep").touch()
            with self.assertRaises(RuntimeError):
                release.release(state, state / "config.json")
            self.assertTrue((state / "keep").is_file())
            self.assertFalse((state / "job").exists())


if __name__ == "__main__":
    unittest.main()
